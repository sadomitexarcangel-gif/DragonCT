import Compression
import CoreGraphics
import CryptoKit
import Foundation
import Network
import UIKit

final class LocalGameServer {
  private struct RequestLogEntry {
    let id: Int
    let ts: String
    let method: String
    let path: String
    let query: String
    let status: Int
    let note: String
  }

  private let serverSecret = "RGhXbiy4xEeDnSNX1oBG"
  private let cdnBase = "https://dci-static-s1.socialpointgames.com/static/dragoncity/"
  private let translationsBase = "https://sp-translations.socialpointgames.com/"

  private let networkQueue = DispatchQueue(label: "com.dragoncity.server.net", qos: .userInitiated)
  private let workQueue = DispatchQueue(label: "com.dragoncity.server.work", qos: .userInitiated, attributes: .concurrent)
  private let stateQueue = DispatchQueue(label: "com.dragoncity.server.state")

  private var listener: NWListener?
  private(set) var port: UInt16 = 0

  private let webAppRoot: URL?
  private let staticCacheDir: URL
  private let rawTexCacheDir: URL
  private let saveFileURL: URL

  private var playerState: [String: Any]
  private var requestLogs: [RequestLogEntry] = []
  private var nextLogId = 1

  private lazy var urlSession: URLSession = {
    let config = URLSessionConfiguration.default
    config.timeoutIntervalForRequest = 30
    config.timeoutIntervalForResource = 60
    return URLSession(configuration: config)
  }()

  private let isoFormatter: ISO8601DateFormatter = {
    let fmt = ISO8601DateFormatter()
    fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return fmt
  }()

  init() {
    self.webAppRoot = Bundle.main.resourceURL?.appendingPathComponent("WebApp", isDirectory: true)

    let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
      ?? URL(fileURLWithPath: NSTemporaryDirectory())
    self.staticCacheDir = caches.appendingPathComponent("dc-static", isDirectory: true)
    self.rawTexCacheDir = caches.appendingPathComponent("dc-static-raw", isDirectory: true)

    let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
      ?? caches
    self.saveFileURL = docs.appendingPathComponent("player-save.json")

    try? FileManager.default.createDirectory(at: staticCacheDir, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(at: rawTexCacheDir, withIntermediateDirectories: true)

    self.playerState = Self.loadPlayerState(
      saveFileURL: saveFileURL,
      initialBundleURL: webAppRoot?.appendingPathComponent("data/initial_player_state.json"),
      gameConfigURL: webAppRoot?.appendingPathComponent("data/game_config_5.1.1.json")
    )
  }

  func start(completion: @escaping (Result<UInt16, Error>) -> Void) {
    if let listener, case .ready = listener.state, port > 0 {
      completion(.success(port))
      return
    }

    do {
      let params = NWParameters.tcp
      params.allowLocalEndpointReuse = true
      let newListener = try NWListener(using: params)
      self.listener = newListener

      var didComplete = false
      let finish: (Result<UInt16, Error>) -> Void = { result in
        guard !didComplete else { return }
        didComplete = true
        DispatchQueue.main.async {
          completion(result)
        }
      }

      newListener.stateUpdateHandler = { [weak self] state in
        guard let self else { return }
        switch state {
        case .ready:
          if let p = newListener.port?.rawValue, p > 0 {
            self.port = p
            finish(.success(p))
          }
        case .failed(let err):
          finish(.failure(err))
        case .cancelled:
          finish(.failure(NSError(domain: "LocalGameServer", code: -1, userInfo: [NSLocalizedDescriptionKey: "Local server cancelled"])))
        default:
          break
        }
      }

      newListener.newConnectionHandler = { [weak self] conn in
        self?.handleConnection(conn)
      }

      newListener.start(queue: networkQueue)
    } catch {
      DispatchQueue.main.async {
        completion(.failure(error))
      }
    }
  }

  func ensureRunning() {
    if let listener, case .ready = listener.state {
      return
    }
    start { _ in }
  }

  // MARK: - HTTP Connection Framing

  private func handleConnection(_ connection: NWConnection) {
    connection.start(queue: workQueue)
    receiveHTTPRequest(on: connection, buffer: Data())
  }

  private func receiveHTTPRequest(on connection: NWConnection, buffer: Data) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
      guard let self else {
        connection.cancel()
        return
      }
      if error != nil {
        connection.cancel()
        return
      }

      var acc = buffer
      if let data, !data.isEmpty {
        acc.append(data)
      }

      let separator = Data([13, 10, 13, 10]) // \r\n\r\n
      if let headerRange = acc.range(of: separator) {
        let headerData = acc.subdata(in: 0..<headerRange.lowerBound)
        let bodyStart = headerRange.upperBound
        let contentLength = self.parseContentLength(from: headerData)

        if acc.count - bodyStart >= contentLength {
          let body = acc.subdata(in: bodyStart..<(bodyStart + contentLength))
          self.dispatchHTTPRequest(headerData: headerData, body: body, on: connection)
          return
        }
      }

      if isComplete {
        connection.cancel()
        return
      }

      self.receiveHTTPRequest(on: connection, buffer: acc)
    }
  }

  private func parseContentLength(from headerData: Data) -> Int {
    guard let headerStr = String(data: headerData, encoding: .utf8) ?? String(data: headerData, encoding: .ascii) else {
      return 0
    }
    for line in headerStr.split(separator: "\r\n").dropFirst() {
      let lower = line.lowercased()
      if lower.hasPrefix("content-length:") {
        let val = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
        return max(0, Int(val) ?? 0)
      }
    }
    return 0
  }

  private func dispatchHTTPRequest(headerData: Data, body: Data, on connection: NWConnection) {
    guard let headerStr = String(data: headerData, encoding: .utf8) ?? String(data: headerData, encoding: .ascii) else {
      sendResponse(on: connection, status: 400, contentType: "text/plain", body: Data("Bad Request".utf8))
      return
    }
    let lines = headerStr.components(separatedBy: "\r\n")
    guard let requestLine = lines.first else {
      sendResponse(on: connection, status: 400, contentType: "text/plain", body: Data("Bad Request".utf8))
      return
    }
    let parts = requestLine.split(separator: " ", maxSplits: 2)
    guard parts.count >= 2 else {
      sendResponse(on: connection, status: 400, contentType: "text/plain", body: Data("Bad Request".utf8))
      return
    }
    let method = String(parts[0]).uppercased()
    let rawTarget = String(parts[1])

    let components = URLComponents(string: "http://127.0.0.1" + rawTarget)
    let reqPath = components?.path ?? rawTarget
    let queryStr = components?.percentEncodedQuery ?? ""
    var queryParams: [String: String] = [:]
    for item in components?.queryItems ?? [] {
      queryParams[item.name] = item.value ?? ""
    }

    var contentTypeHeader = ""
    for line in lines.dropFirst() {
      if line.lowercased().hasPrefix("content-type:") {
        contentTypeHeader = line.dropFirst("content-type:".count).trimmingCharacters(in: .whitespaces).lowercased()
      }
    }

    routeRequest(
      method: method,
      path: reqPath,
      queryStr: queryStr,
      queryParams: queryParams,
      contentType: contentTypeHeader,
      body: body,
      on: connection
    )
  }

  private func sendResponse(
    on connection: NWConnection,
    status: Int,
    contentType: String,
    cacheControl: String = "no-cache",
    body: Data
  ) {
    let reason: String
    switch status {
    case 200: reason = "OK"
    case 307: reason = "Temporary Redirect"
    case 400: reason = "Bad Request"
    case 404: reason = "Not Found"
    case 500: reason = "Internal Server Error"
    case 502: reason = "Bad Gateway"
    default: reason = "OK"
    }

    var header = "HTTP/1.1 \(status) \(reason)\r\n"
    header += "Content-Type: \(contentType)\r\n"
    header += "Content-Length: \(body.count)\r\n"
    header += "Cache-Control: \(cacheControl)\r\n"
    header += "Access-Control-Allow-Origin: *\r\n"
    header += "Connection: close\r\n\r\n"

    var packet = Data(header.utf8)
    if !body.isEmpty {
      packet.append(body)
    }
    connection.send(content: packet, isComplete: true, completion: .contentProcessed { _ in
      connection.cancel()
    })
  }

  // MARK: - Router

  private func routeRequest(
    method: String,
    path reqPath: String,
    queryStr: String,
    queryParams: [String: String],
    contentType: String,
    body: Data,
    on connection: NWConnection
  ) {
    if method == "OPTIONS" {
      sendResponse(on: connection, status: 200, contentType: "text/plain", body: Data())
      return
    }

    if reqPath == "/crossdomain.xml" {
      let xml = """
      <?xml version="1.0"?>
      <!DOCTYPE cross-domain-policy SYSTEM "http://www.adobe.com/xml/dtds/cross-domain-policy.dtd">
      <cross-domain-policy>
        <allow-access-from domain="*" secure="false" />
        <allow-http-request-headers-from domain="*" headers="*" secure="false" />
      </cross-domain-policy>
      """
      sendResponse(on: connection, status: 200, contentType: "application/xml", body: Data(xml.utf8))
      return
    }

    if reqPath.hasPrefix("/ruffle/") {
      let rel = String(reqPath.dropFirst("/ruffle/".count))
      if !rel.contains(".."), let url = webAppRoot?.appendingPathComponent("ruffle/\(rel)"),
         let data = try? Data(contentsOf: url) {
        let mime = staticMimeType(for: rel) ?? "application/octet-stream"
        sendResponse(on: connection, status: 200, contentType: mime, cacheControl: "public, max-age=86400", body: data)
        return
      }
      sendResponse(on: connection, status: 404, contentType: "text/plain", body: Data("Ruffle file not found".utf8))
      return
    }

    if reqPath.hasPrefix("/swf/") {
      let tail = String(reqPath.dropFirst("/swf/".count))
      if tail.hasPrefix("assets/") || tail.hasPrefix("assets_old/") {
        serveDcStatic(relPath: tail, on: connection)
        return
      }
      let filename = (tail as NSString).lastPathComponent
      if let url = webAppRoot?.appendingPathComponent("swf/\(filename)"),
         let data = try? Data(contentsOf: url) {
        addLog(method, reqPath, "", 200, "Bundled \(filename) (BGRA patched)")
        sendResponse(on: connection, status: 200, contentType: "application/x-shockwave-flash", cacheControl: "no-store, no-cache", body: data)
        return
      }
      // Upstream fallback for archived flash versions
      guard let remoteURL = URL(string: "\(cdnBase)flash/\(filename)") else {
        addLog(method, reqPath, "", 404, "Invalid SWF filename")
        sendResponse(on: connection, status: 404, contentType: "text/plain", body: Data("SWF not found".utf8))
        return
      }
      fetchData(from: remoteURL) { [weak self] data in
        guard let self else { return }
        if let data {
          self.addLog(method, reqPath, "", 200, "Remote SWF \(filename)")
          self.sendResponse(on: connection, status: 200, contentType: "application/x-shockwave-flash", body: data)
        } else {
          self.addLog(method, reqPath, "", 404, "SWF not found")
          self.sendResponse(on: connection, status: 404, contentType: "text/plain", body: Data("SWF not found".utf8))
        }
      }
      return
    }

    if reqPath == "/api/versions" {
      if let url = webAppRoot?.appendingPathComponent("data/versions.json"),
         let data = try? Data(contentsOf: url) {
        sendResponse(on: connection, status: 200, contentType: "application/json; charset=utf-8", body: data)
        return
      }
      let fallback = Data(#"{"versions":[]}"#.utf8)
      sendResponse(on: connection, status: 200, contentType: "application/json; charset=utf-8", body: fallback)
      return
    }

    if reqPath == "/api/state" {
      let data = stateQueue.sync { () -> Data in
        let logsArr: [[String: Any]] = requestLogs.prefix(60).map { entry in
          [
            "id": entry.id,
            "ts": entry.ts,
            "method": entry.method,
            "path": entry.path,
            "query": entry.query,
            "status": entry.status,
            "note": entry.note,
          ]
        }
        let payload: [String: Any] = ["player": playerState, "logs": logsArr]
        return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
      }
      sendResponse(on: connection, status: 200, contentType: "application/json; charset=utf-8", body: data)
      return
    }

    if reqPath == "/api/reset-save" && method == "POST" {
      let data = stateQueue.sync { () -> Data in
        playerState = Self.loadPlayerState(
          saveFileURL: nil,
          initialBundleURL: webAppRoot?.appendingPathComponent("data/initial_player_state.json"),
          gameConfigURL: webAppRoot?.appendingPathComponent("data/game_config_5.1.1.json")
        )
        Self.savePlayerState(playerState, to: saveFileURL)
        return (try? JSONSerialization.data(withJSONObject: ["player": playerState])) ?? Data("{}".utf8)
      }
      addLog(method, reqPath, "", 200, "Reset player save")
      sendResponse(on: connection, status: 200, contentType: "application/json; charset=utf-8", body: data)
      return
    }

    if let phpEndpoint = matchSrvPhpEndpoint(reqPath) {
      handleSrvEndpoint(
        endpoint: phpEndpoint,
        method: method,
        reqPath: reqPath,
        queryStr: queryStr,
        queryParams: queryParams,
        contentType: contentType,
        body: body,
        on: connection
      )
      return
    }

    if reqPath.hasPrefix("/dc-static-v2/") {
      let rel = String(reqPath.dropFirst("/dc-static-v2/".count))
      serveDcStatic(relPath: rel, on: connection)
      return
    }

    if reqPath.hasPrefix("/dc-static/") {
      let rel = String(reqPath.dropFirst("/dc-static/".count))
      serveDcStatic(relPath: rel, on: connection)
      return
    }

    if reqPath.hasPrefix("/sp-translations/") {
      let rel = String(reqPath.dropFirst("/sp-translations/".count))
      serveTranslation(relPath: rel, on: connection)
      return
    }

    if reqPath.contains("/feature-info") {
      if let url = webAppRoot?.appendingPathComponent("data/feature_info.json"),
         let jsonData = try? Data(contentsOf: url) {
        addLog(method, reqPath, "", 200, "Feature info stub")
        let signed = signResponseData(jsonData)
        sendResponse(on: connection, status: 200, contentType: "text/plain; charset=utf-8", body: signed)
        return
      }
      let signed = signResponseString(#"{"result":"ok"}"#)
      sendResponse(on: connection, status: 200, contentType: "text/plain; charset=utf-8", body: signed)
      return
    }

    if reqPath.hasPrefix("/sp-generic/") || reqPath.contains("/game/track/") {
      addLog(method, reqPath, "", 200, "Stub ok")
      let signed = signResponseString(#"{"result":"ok"}"#)
      sendResponse(on: connection, status: 200, contentType: "text/plain; charset=utf-8", body: signed)
      return
    }

    // Serve Vite dist/ assets and index.html SPA fallback
    let cleanDistPath = reqPath == "/" ? "index.html" : String(reqPath.dropFirst(1))
    if !cleanDistPath.contains(".."),
       let distURL = webAppRoot?.appendingPathComponent("dist/\(cleanDistPath)"),
       FileManager.default.fileExists(atPath: distURL.path),
       let data = try? Data(contentsOf: distURL) {
      let mime = staticMimeType(for: cleanDistPath) ?? "application/octet-stream"
      sendResponse(on: connection, status: 200, contentType: mime, body: data)
      return
    }

    if let indexURL = webAppRoot?.appendingPathComponent("dist/index.html"),
       let data = try? Data(contentsOf: indexURL) {
      sendResponse(on: connection, status: 200, contentType: "text/html; charset=utf-8", body: data)
      return
    }

    sendResponse(on: connection, status: 404, contentType: "text/plain", body: Data("Not Found".utf8))
  }

  // MARK: - Protocol /srv/*.php Handlers

  private func matchSrvPhpEndpoint(_ reqPath: String) -> String? {
    guard let srvRange = reqPath.range(of: "/srv/") else { return nil }
    let after = String(reqPath[srvRange.upperBound...])
    if after.contains("/") || !after.hasSuffix(".php") { return nil }
    return after
  }

  private func handleSrvEndpoint(
    endpoint: String,
    method: String,
    reqPath: String,
    queryStr: String,
    queryParams: [String: String],
    contentType: String,
    body: Data,
    on connection: NWConnection
  ) {
    let bodyParams = parseBodyDictionary(body: body, contentType: contentType)
    let version = queryParams["clientVersion"] ?? (bodyParams["clientVersion"] as? String) ?? "5.1.1"

    if endpoint == "get_game_config.php" {
      if let url = webAppRoot?.appendingPathComponent("data/game_config_5.1.1.json"),
         let jsonData = try? Data(contentsOf: url) {
        addLog(method, reqPath, queryStr, 200, "Signed game config (\(version))")
        let signed = signResponseData(jsonData)
        sendResponse(on: connection, status: 200, contentType: "text/plain; charset=utf-8", body: signed)
        return
      }
    }

    if endpoint == "get_player_info.php" {
      let jsonData = buildCurrentPlayerInfoJSON()
      let lv = stateQueue.sync { (playerState["level"] as? Int) ?? 5 }
      addLog(method, reqPath, queryStr, 200, "Signed player info (Lv \(lv))")
      let signed = signResponseData(jsonData)
      sendResponse(on: connection, status: 200, contentType: "text/plain; charset=utf-8", body: signed)
      return
    }

    if endpoint == "packet.php" {
      let cmds = extractPacketCommands(from: bodyParams)
      if !cmds.isEmpty {
        stateQueue.sync {
          applyCommands(cmds)
          Self.savePlayerState(playerState, to: saveFileURL)
        }
      }
      let now = Int(Date().timeIntervalSince1970)
      let json = #"{"result":"ok","timestamp":\#(now)}"#
      addLog(method, reqPath, queryStr, 200, "Processed \(cmds.count) command(s)")
      sendResponse(on: connection, status: 200, contentType: "text/plain; charset=utf-8", body: signResponseString(json))
      return
    }

    if endpoint == "get_game_goals.php" {
      if let url = webAppRoot?.appendingPathComponent("data/game_goals.json"),
         let jsonData = try? Data(contentsOf: url) {
        addLog(method, reqPath, queryStr, 200, "Signed game goals")
        sendResponse(on: connection, status: 200, contentType: "text/plain; charset=utf-8", body: signResponseData(jsonData))
        return
      }
      addLog(method, reqPath, queryStr, 200, "Goals stub")
      sendResponse(on: connection, status: 200, contentType: "text/plain; charset=utf-8", body: signResponseString(#"{"result":"ok","goals":[]}"#))
      return
    }

    if endpoint == "get_minigame_config.php" {
      addLog(method, reqPath, queryStr, 200, "Minigame stub")
      sendResponse(on: connection, status: 200, contentType: "text/plain; charset=utf-8", body: signResponseString(#"{"result":"ok","minigame":{}}"#))
      return
    }

    if endpoint == "get_pvp_isle.php" || endpoint == "get_pvp_isle_info.php" {
      addLog(method, reqPath, queryStr, 200, "PvP isle stub")
      sendResponse(on: connection, status: 200, contentType: "text/plain; charset=utf-8", body: signResponseString(#"{"result":"ok","islands":[]}"#))
      return
    }

    let note = (queryParams["status"] ?? (bodyParams["status"] as? String) ?? endpoint)
    addLog(method, reqPath, queryStr, 200, String(note.prefix(120)))
    sendResponse(on: connection, status: 200, contentType: "text/plain; charset=utf-8", body: signResponseString(#"{"result":"ok"}"#))
  }

  // MARK: - Static Assets & PNG -> RAW BGRA Transcoding

  private func serveDcStatic(relPath: String, on connection: NWConnection) {
    if relPath.isEmpty || relPath.contains("..") {
      sendResponse(on: connection, status: 400, contentType: "text/plain", body: Data("Invalid asset path".utf8))
      return
    }

    if relPath.lowercased().hasSuffix(".atf") {
      let normalized: String
      if relPath.hasPrefix("assets/assets/") {
        normalized = "assets/" + String(relPath.dropFirst("assets/assets/".count))
      } else if relPath.hasPrefix("assets_old/") {
        normalized = "assets/" + String(relPath.dropFirst("assets_old/".count))
      } else if relPath.hasPrefix("assets/") {
        normalized = relPath
      } else {
        normalized = "assets/" + relPath
      }

      let rawRel = String(normalized.dropLast(4)) + ".raw"
      if let bundledRaw = webAppRoot?.appendingPathComponent("dc-static/\(rawRel)"),
         FileManager.default.fileExists(atPath: bundledRaw.path),
         let data = try? Data(contentsOf: bundledRaw) {
        addLog("GET", "/dc-static/\(relPath)", "", 200, "Bundled RAW BGRA")
        sendResponse(on: connection, status: 200, contentType: "application/octet-stream", cacheControl: "no-cache", body: data)
        return
      }

      let cachedRaw = rawTexCacheDir.appendingPathComponent(rawRel)
      if FileManager.default.fileExists(atPath: cachedRaw.path),
         let data = try? Data(contentsOf: cachedRaw) {
        addLog("GET", "/dc-static/\(relPath)", "", 200, "RAW BGRA cache")
        sendResponse(on: connection, status: 200, contentType: "application/octet-stream", cacheControl: "no-cache", body: data)
        return
      }

      let pngRel = String(normalized.dropLast(4)) + ".png"
      let pngCached = staticCacheDir.appendingPathComponent(pngRel)
      let convertAndSend: (Data) -> Void = { [weak self] pngData in
        guard let self else { return }
        if let rawTex = Self.convertPngToRawTexture(pngData) {
          try? FileManager.default.createDirectory(at: cachedRaw.deletingLastPathComponent(), withIntermediateDirectories: true)
          try? rawTex.write(to: cachedRaw)
          self.addLog("GET", "/dc-static/\(relPath)", "", 200, "PNG->RAW BGRA (\(rawTex.count)B)")
          self.sendResponse(on: connection, status: 200, contentType: "application/octet-stream", cacheControl: "no-cache", body: rawTex)
        } else {
          self.addLog("GET", "/dc-static/\(relPath)", "", 404, "PNG->RAW failed")
          self.sendResponse(on: connection, status: 404, contentType: "text/plain", body: Data("Texture conversion failed".utf8))
        }
      }

      if let bundledPng = webAppRoot?.appendingPathComponent("dc-static/\(pngRel)"),
         let pngData = try? Data(contentsOf: bundledPng) {
        convertAndSend(pngData)
        return
      }
      if let cachedPngData = try? Data(contentsOf: pngCached) {
        convertAndSend(cachedPngData)
        return
      }
      if let remoteURL = URL(string: "\(cdnBase)\(pngRel)") {
        fetchData(from: remoteURL) { [weak self] data in
          guard let self else { return }
          if let data {
            try? FileManager.default.createDirectory(at: pngCached.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: pngCached)
            convertAndSend(data)
          } else {
            self.addLog("GET", "/dc-static/\(relPath)", "", 404, "Upstream PNG miss")
            self.sendResponse(on: connection, status: 404, contentType: "text/plain", body: Data("Asset not found".utf8))
          }
        }
        return
      }
    }

    let mime = staticMimeType(for: relPath) ?? "application/octet-stream"
    if let bundled = webAppRoot?.appendingPathComponent("dc-static/\(relPath)"),
       FileManager.default.fileExists(atPath: bundled.path),
       let data = try? Data(contentsOf: bundled) {
      addLog("GET", "/dc-static/\(relPath)", "", 200, "Bundled asset")
      sendResponse(on: connection, status: 200, contentType: mime, cacheControl: "public, max-age=86400", body: data)
      return
    }

    let cached = staticCacheDir.appendingPathComponent(relPath)
    if FileManager.default.fileExists(atPath: cached.path),
       let data = try? Data(contentsOf: cached) {
      addLog("GET", "/dc-static/\(relPath)", "", 200, "Disk cache")
      sendResponse(on: connection, status: 200, contentType: mime, cacheControl: "public, max-age=86400", body: data)
      return
    }

    var candidates = [relPath]
    if relPath.hasPrefix("assets/assets/") {
      candidates.append("assets/" + String(relPath.dropFirst("assets/assets/".count)))
    } else if relPath.hasPrefix("assets_old/") {
      candidates.append("assets/" + String(relPath.dropFirst("assets_old/".count)))
    } else if !relPath.hasPrefix("assets/") {
      candidates.append("assets/" + relPath)
    }

    fetchFirstAvailable(candidates: candidates, index: 0) { [weak self] data in
      guard let self else { return }
      if let data {
        try? FileManager.default.createDirectory(at: cached.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: cached)
        self.addLog("GET", "/dc-static/\(relPath)", "", 200, "Cached CDN (\(data.count)B)")
        self.sendResponse(on: connection, status: 200, contentType: mime, cacheControl: "public, max-age=86400", body: data)
      } else {
        self.addLog("GET", "/dc-static/\(relPath)", "", 404, "Upstream CDN miss")
        self.sendResponse(on: connection, status: 404, contentType: "text/plain", body: Data("Asset not found".utf8))
      }
    }
  }

  private func serveTranslation(relPath: String, on connection: NWConnection) {
    if relPath.isEmpty || relPath.contains("..") {
      sendResponse(on: connection, status: 400, contentType: "text/plain", body: Data("Invalid path".utf8))
      return
    }
    if let bundled = webAppRoot?.appendingPathComponent("dc-static/translations/\(relPath)"),
       FileManager.default.fileExists(atPath: bundled.path),
       let data = try? Data(contentsOf: bundled) {
      addLog("GET", "/sp-translations/\(relPath)", "", 200, "Bundled translation")
      sendResponse(on: connection, status: 200, contentType: "application/json; charset=utf-8", body: data)
      return
    }
    let cached = staticCacheDir.appendingPathComponent("translations/\(relPath)")
    if FileManager.default.fileExists(atPath: cached.path),
       let data = try? Data(contentsOf: cached) {
      addLog("GET", "/sp-translations/\(relPath)", "", 200, "Disk cache")
      sendResponse(on: connection, status: 200, contentType: "application/json; charset=utf-8", body: data)
      return
    }
    guard let url = URL(string: "\(translationsBase)\(relPath)") else {
      sendResponse(on: connection, status: 200, contentType: "application/json; charset=utf-8", body: Data("{}".utf8))
      return
    }
    fetchData(from: url) { [weak self] data in
      guard let self else { return }
      if let data {
        try? FileManager.default.createDirectory(at: cached.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: cached)
        self.addLog("GET", "/sp-translations/\(relPath)", "", 200, "Cached translation")
        self.sendResponse(on: connection, status: 200, contentType: "application/json; charset=utf-8", body: data)
      } else {
        self.addLog("GET", "/sp-translations/\(relPath)", "", 200, "Translation fallback")
        self.sendResponse(on: connection, status: 200, contentType: "application/json; charset=utf-8", body: Data("{}".utf8))
      }
    }
  }

  private func fetchFirstAvailable(candidates: [String], index: Int, completion: @escaping (Data?) -> Void) {
    guard index < candidates.count, let url = URL(string: "\(cdnBase)\(candidates[index])") else {
      completion(nil)
      return
    }
    fetchData(from: url) { [weak self] data in
      if let data {
        completion(data)
      } else {
        self?.fetchFirstAvailable(candidates: candidates, index: index + 1, completion: completion)
      }
    }
  }

  private func fetchData(from url: URL, completion: @escaping (Data?) -> Void) {
    urlSession.dataTask(with: url) { data, response, _ in
      guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), let data else {
        completion(nil)
        return
      }
      completion(data)
    }.resume()
  }

  // MARK: - Native PNG -> RAW BGRA Texture Encoder

  static func convertPngToRawTexture(_ pngData: Data) -> Data? {
    guard let image = UIImage(data: pngData)?.cgImage else { return nil }
    let width = image.width
    let height = image.height
    guard width > 0, height > 0, width <= 4096, height <= 4096 else { return nil }

    let bytesPerRow = width * 4
    let byteCount = height * bytesPerRow
    var argb = Data(count: byteCount)
    let colorSpace = CGColorSpaceCreateDeviceRGB()

    var drewOk = false
    argb.withUnsafeMutableBytes { rawBuf in
      guard let base = rawBuf.baseAddress else { return }
      // Use universally supported iOS RGBA premultipliedLast | byteOrder32Big, then rotate to ARGB
      let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
      guard let ctx = CGContext(
        data: base,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: bytesPerRow,
        space: colorSpace,
        bitmapInfo: bitmapInfo
      ) else {
        return
      }
      ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
      ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
      let ptr = base.assumingMemoryBound(to: UInt8.self)
      var i = 0
      while i < byteCount {
        let r = ptr[i]
        let g = ptr[i + 1]
        let b = ptr[i + 2]
        let a = ptr[i + 3]
        ptr[i] = a
        ptr[i + 1] = r
        ptr[i + 2] = g
        ptr[i + 3] = b
        i += 4
      }
      drewOk = true
    }

    guard drewOk, let compressed = zlibCompress(argb) else { return nil }

    var out = Data(capacity: 8 + compressed.count)
    out.append(contentsOf: [0x52, 0x41, 0x57, 0x00]) // "RAW\x00"
    out.append(UInt8((width >> 8) & 0xff))
    out.append(UInt8(width & 0xff))
    out.append(UInt8((height >> 8) & 0xff))
    out.append(UInt8(height & 0xff))
    out.append(compressed)
    return out
  }

  private static func zlibCompress(_ input: Data) -> Data? {
    let dstCapacity = input.count + max(2048, input.count / 32)
    let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: dstCapacity)
    defer { dstBuffer.deallocate() }

    let compressedSize = input.withUnsafeBytes { srcBuf -> Int in
      guard let srcBase = srcBuf.bindMemory(to: UInt8.self).baseAddress else { return 0 }
      return compression_encode_buffer(dstBuffer, dstCapacity, srcBase, input.count, nil, COMPRESSION_ZLIB)
    }
    guard compressedSize > 0 else { return nil }

    // RFC 1950 zlib wrapper: 2-byte header (0x78, 0x9C) + raw deflate stream + 4-byte Adler-32 BE
    let checksum = adler32(input)
    var out = Data(capacity: 2 + compressedSize + 4)
    out.append(contentsOf: [0x78, 0x9c])
    out.append(dstBuffer, count: compressedSize)
    out.append(UInt8((checksum >> 24) & 0xff))
    out.append(UInt8((checksum >> 16) & 0xff))
    out.append(UInt8((checksum >> 8) & 0xff))
    out.append(UInt8(checksum & 0xff))
    return out
  }

  private static func adler32(_ data: Data) -> UInt32 {
    var s1: UInt32 = 1
    var s2: UInt32 = 0
    let mod: UInt32 = 65521
    data.withUnsafeBytes { rawBuf in
      guard let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
      var i = 0
      let len = data.count
      while i < len {
        let blockEnd = min(i + 5552, len)
        while i < blockEnd {
          s1 += UInt32(ptr[i])
          s2 += s1
          i += 1
        }
        s1 %= mod
        s2 %= mod
      }
    }
    return (s2 << 16) | s1
  }

  // MARK: - Helpers & State

  private func signResponseString(_ jsonString: String) -> Data {
    return signResponseData(Data(jsonString.utf8))
  }

  private func signResponseData(_ jsonData: Data) -> Data {
    let key = SymmetricKey(data: Data(serverSecret.utf8))
    let mac = HMAC<SHA256>.authenticationCode(for: jsonData, using: key)
    let hex = mac.map { String(format: "%02x", $0) }.joined()
    var out = Data(hex.utf8)
    out.append(0x3b) // ';'
    out.append(jsonData)
    return out
  }

  private func addLog(_ method: String, _ reqPath: String, _ query: String, _ status: Int, _ note: String) {
    let ts = isoFormatter.string(from: Date())
    stateQueue.async { [weak self] in
      guard let self else { return }
      let entry = RequestLogEntry(id: self.nextLogId, ts: ts, method: method, path: reqPath, query: query, status: status, note: note)
      self.nextLogId += 1
      self.requestLogs.insert(entry, at: 0)
      if self.requestLogs.count > 100 {
        self.requestLogs.removeLast(self.requestLogs.count - 100)
      }
    }
  }

  private func staticMimeType(for filePath: String) -> String? {
    switch (filePath as NSString).pathExtension.lowercased() {
    case "html": return "text/html; charset=utf-8"
    case "css": return "text/css; charset=utf-8"
    case "js": return "application/javascript; charset=utf-8"
    case "wasm": return "application/wasm"
    case "swf": return "application/x-shockwave-flash"
    case "xml": return "application/xml; charset=utf-8"
    case "json": return "application/json; charset=utf-8"
    case "png": return "image/png"
    case "jpg", "jpeg": return "image/jpeg"
    case "gif": return "image/gif"
    case "mp3": return "audio/mpeg"
    case "svg": return "image/svg+xml"
    case "atf", "raw": return "application/octet-stream"
    default: return nil
    }
  }

  private func parseBodyDictionary(body: Data, contentType: String) -> [String: Any] {
    guard !body.isEmpty else { return [:] }
    if contentType.contains("application/json") || body.first == 0x7b {
      if let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] {
        return obj
      }
    }
    guard let form = String(data: body, encoding: .utf8) else { return [:] }
    var dict: [String: Any] = [:]
    for pair in form.split(separator: "&") {
      let kv = pair.split(separator: "=", maxSplits: 1)
      guard !kv.isEmpty else { continue }
      let k = String(kv[0]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(kv[0])
      let v = kv.count > 1 ? (String(kv[1]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(kv[1])) : ""
      dict[k] = v
    }
    return dict
  }

  private func extractPacketCommands(from body: [String: Any]) -> [[String: Any]] {
    let raw = body["data"] ?? body["commands"] ?? body["packet"]
    if let arr = raw as? [[String: Any]] { return arr }
    if let str = raw as? String {
      let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
      let jsonPart: String
      if let semi = trimmed.firstIndex(of: ";") {
        jsonPart = String(trimmed[trimmed.index(after: semi)...])
      } else {
        jsonPart = trimmed
      }
      if let d = jsonPart.data(using: .utf8), let parsed = try? JSONSerialization.jsonObject(with: d) {
        if let arr = parsed as? [[String: Any]] { return arr }
        if let obj = parsed as? [String: Any], let arr = obj["commands"] as? [[String: Any]] { return arr }
      }
    }
    return []
  }

  private func buildCurrentPlayerInfoJSON() -> Data {
    guard let url = webAppRoot?.appendingPathComponent("data/player_info_template.json"),
          let templateData = try? Data(contentsOf: url),
          var payload = (try? JSONSerialization.jsonObject(with: templateData)) as? [String: Any] else {
      return Data(#"{"result":"ok"}"#.utf8)
    }

    stateQueue.sync {
      let now = Int(Date().timeIntervalSince1970)
      payload["timestamp"] = now

      let dragonsList: [[String: Any]]
      if let stateDragons = playerState["dragons"] as? [[String: Any]], !stateDragons.isEmpty {
        dragonsList = stateDragons.compactMap { d in
          guard let id = d["id"] as? Int,
                let itemId = d["item_id"] as? Int else {
            return nil
          }
          let name: String
          switch itemId {
          case 1011: name = "Rocky"
          case 1020: name = "Blaze"
          case 1033: name = "Splash"
          case 1026: name = "Sparky"
          default: name = "Dragon"
          }
          return [
            "id": id,
            "type": itemId,
            "item_id": itemId,
            "level": (d["level"] as? Int) ?? 1,
            "xp": (d["xp"] as? Int) ?? 100,
            "in_habitat": (d["in_habitat"] as? Int) ?? 0,
            "name": name,
            "skin": 0,
          ]
        }
      } else {
        dragonsList = [
          ["id": 1, "type": 1011, "item_id": 1011, "level": 4, "xp": 120, "in_habitat": 5, "name": "Rocky", "skin": 0],
          ["id": 2, "type": 1020, "item_id": 1020, "level": 4, "xp": 120, "in_habitat": 6, "name": "Blaze", "skin": 0],
          ["id": 3, "type": 1033, "item_id": 1033, "level": 3, "xp": 60, "in_habitat": 7, "name": "Splash", "skin": 0],
          ["id": 4, "type": 1026, "item_id": 1026, "level": 3, "xp": 60, "in_habitat": 8, "name": "Sparky", "skin": 0],
        ]
      }
      payload["dragons"] = dragonsList

      if var info = payload["playerInfo"] as? [String: Any] {
        info["name"] = playerState["name"]
        info["level"] = playerState["level"]
        info["xp"] = playerState["xp"]
        info["gold"] = playerState["gold"]
        info["cash"] = playerState["cash"]
        info["food"] = playerState["food"]
        info["dragons"] = dragonsList
        payload["playerInfo"] = info
        payload["me"] = info
      }

      if var map = payload["map"] as? [String: Any] {
        map["timestamp"] = now
        map["expansions"] = playerState["expansions"] ?? Array(1...16)
        map["ownedDragons"] = dragonsList
        if let items = playerState["items"] as? [[String: Any]] {
          var mappedItems: [String: [Any]] = [:]
          for item in items {
            if let id = item["id"] as? Int,
               let itemId = item["item_id"],
               let x = item["x"],
               let y = item["y"] {
              let ori = item["orientation"] ?? 0
              let collectedAt = item["collected_at"] ?? (now - 300)
              let units = item["units"] ?? []
              let attrs = item["attrs"] ?? [:]
              let level = item["level"] ?? 1
              mappedItems[String(id)] = [itemId, x, y, ori, collectedAt, units, attrs, level]
            }
          }
          map["items"] = mappedItems
        }
        payload["map"] = map
      }

      payload["goals"] = [
        "completedGoals": playerState["completedGoals"] ?? [],
        "readyToClaimGoals": [],
      ]
    }

    return (try? JSONSerialization.data(withJSONObject: payload)) ?? templateData
  }

  private func applyCommands(_ commands: [[String: Any]]) {
    let now = Int(Date().timeIntervalSince1970)
    let upgradeMap: [Int: Int] = [
      1: 55, 55: 56, 56: 57, 57: 288,
      16: 17, 17: 18,
      26: 27, 28: 29, 30: 31, 34: 35,
    ]

    for entry in commands {
      let cmd = ((entry["cmd"] as? String) ?? (entry["command"] as? String) ?? "").lowercased()
      if cmd.isEmpty { continue }

      if cmd.contains("collect") || cmd == "collect_gold" {
        let amt = (entry["amount"] as? Int) ?? 120
        let cur = (playerState["gold"] as? Int) ?? 0
        playerState["gold"] = cur + max(1, amt)
      } else if cmd.contains("harvest") || cmd.contains("collect_food") {
        let amt = (entry["amount"] as? Int) ?? 150
        let cur = (playerState["food"] as? Int) ?? 0
        playerState["food"] = cur + max(1, amt)
        playerState["xp"] = ((playerState["xp"] as? Int) ?? 0) + 10
      } else if cmd.contains("buy") || cmd.contains("build") || cmd == "add_item" {
        var items = (playerState["items"] as? [[String: Any]]) ?? []
        let nextId = items.compactMap { $0["id"] as? Int }.max().map { $0 + 1 } ?? 1
        items.append([
          "id": nextId,
          "item_id": entry["item_id"] ?? 1000,
          "x": entry["x"] ?? 50,
          "y": entry["y"] ?? 50,
          "orientation": 0,
          "level": 1,
          "collected_at": now,
        ])
        playerState["items"] = items
        playerState["xp"] = ((playerState["xp"] as? Int) ?? 0) + 15
      } else if cmd.contains("upgrade"), let targetId = entry["id"] as? Int {
        var items = (playerState["items"] as? [[String: Any]]) ?? []
        if let idx = items.firstIndex(where: { ($0["id"] as? Int) == targetId }),
           let currentItemId = items[idx]["item_id"] as? Int,
           let nextItemId = upgradeMap[currentItemId] {
          items[idx]["item_id"] = nextItemId
          items[idx]["level"] = ((items[idx]["level"] as? Int) ?? 1) + 1
          items[idx]["collected_at"] = now
          playerState["items"] = items
          playerState["xp"] = ((playerState["xp"] as? Int) ?? 0) + 50
        }
      } else if cmd.contains("clean") || cmd.contains("clear"), let targetId = entry["id"] as? Int {
        var items = (playerState["items"] as? [[String: Any]]) ?? []
        items.removeAll { ($0["id"] as? Int) == targetId }
        playerState["items"] = items
        playerState["gold"] = ((playerState["gold"] as? Int) ?? 0) + 50
        playerState["xp"] = ((playerState["xp"] as? Int) ?? 0) + 25
      } else if cmd.contains("expand") {
        var exps = (playerState["expansions"] as? [Int]) ?? Array(1...16)
        let nextExp = exps.count + 1
        if !exps.contains(nextExp) && nextExp <= 32 {
          exps.append(nextExp)
          playerState["expansions"] = exps
          playerState["xp"] = ((playerState["xp"] as? Int) ?? 0) + 100
        }
      } else if cmd.contains("feed") {
        let food = (playerState["food"] as? Int) ?? 0
        if food >= 50 {
          playerState["food"] = food - 50
          playerState["xp"] = ((playerState["xp"] as? Int) ?? 0) + 25
        }
      } else if cmd.contains("claim_goal") || cmd.contains("claim_mission"), let goalId = entry["id"] as? Int {
        var goals = (playerState["completedGoals"] as? [Int]) ?? []
        if !goals.contains(goalId) {
          goals.append(goalId)
          playerState["completedGoals"] = goals
          playerState["gold"] = ((playerState["gold"] as? Int) ?? 0) + 500
          playerState["xp"] = ((playerState["xp"] as? Int) ?? 0) + 100
        }
      } else if cmd.contains("move"), let targetId = entry["id"] as? Int {
        var items = (playerState["items"] as? [[String: Any]]) ?? []
        if let idx = items.firstIndex(where: { ($0["id"] as? Int) == targetId }) {
          if let x = entry["x"] { items[idx]["x"] = x }
          if let y = entry["y"] { items[idx]["y"] = y }
          playerState["items"] = items
        }
      } else if cmd.contains("sell"), let targetId = entry["id"] as? Int {
        var items = (playerState["items"] as? [[String: Any]]) ?? []
        items.removeAll { ($0["id"] as? Int) == targetId }
        playerState["items"] = items
        playerState["gold"] = ((playerState["gold"] as? Int) ?? 0) + 100
      }
    }
    playerState["updatedAt"] = now
  }

  private static func loadValidItemIds(from gameConfigURL: URL?) -> Set<Int> {
    guard let gameConfigURL,
          let data = try? Data(contentsOf: gameConfigURL),
          let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let items = obj["items"] as? [[String: Any]] else {
      return []
    }
    return Set(items.compactMap { $0["id"] as? Int })
  }

  private static func isValidPlayerState(_ state: [String: Any], validItemIds: Set<Int>) -> Bool {
    guard state["gold"] != nil,
          let items = state["items"] as? [[String: Any]],
          !items.isEmpty else {
      return false
    }
    if validItemIds.isEmpty {
      return true
    }
    for item in items {
      guard let itemId = item["item_id"] as? Int, validItemIds.contains(itemId) else {
        return false
      }
      if let units = item["units"] as? [Int] {
        for unitId in units where !validItemIds.contains(unitId) {
          return false
        }
      }
    }
    if let dragons = state["dragons"] as? [[String: Any]] {
      for dragon in dragons {
        guard let itemId = dragon["item_id"] as? Int, validItemIds.contains(itemId) else {
          return false
        }
      }
    }
    return true
  }

  private static func loadPlayerState(saveFileURL: URL?, initialBundleURL: URL?, gameConfigURL: URL? = nil) -> [String: Any] {
    let validItemIds = loadValidItemIds(from: gameConfigURL)
    if let saveFileURL,
       let data = try? Data(contentsOf: saveFileURL),
       let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
       isValidPlayerState(obj, validItemIds: validItemIds) {
      return obj
    }
    if let initialBundleURL,
       let data = try? Data(contentsOf: initialBundleURL),
       let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
      if let saveFileURL {
        savePlayerState(obj, to: saveFileURL)
      }
      return obj
    }
    return [
      "pid": "100000000000001",
      "name": "Dragon Master",
      "level": 5,
      "xp": 450,
      "gold": 25000,
      "cash": 150,
      "food": 5000,
      "pvpLevel": 1,
      "expansions": Array(1...16),
      "items": [
        ["id": 1, "item_id": 1, "x": 50, "y": 38, "orientation": 0, "level": 1, "collected_at": 0],
        ["id": 2, "item_id": 19, "x": 44, "y": 38, "orientation": 0, "level": 1, "collected_at": 0],
        ["id": 3, "item_id": 16, "x": 50, "y": 44, "orientation": 0, "level": 1, "collected_at": 0],
        ["id": 4, "item_id": 17, "x": 50, "y": 48, "orientation": 0, "level": 2, "collected_at": 0],
        ["id": 5, "item_id": 26, "x": 38, "y": 44, "orientation": 0, "level": 1, "collected_at": 0, "units": [1011], "attrs": ["d": [1011]]],
        ["id": 6, "item_id": 28, "x": 44, "y": 44, "orientation": 0, "level": 1, "collected_at": 0, "units": [1020], "attrs": ["d": [1020]]],
        ["id": 7, "item_id": 30, "x": 38, "y": 50, "orientation": 0, "level": 1, "collected_at": 0, "units": [1033], "attrs": ["d": [1033]]],
        ["id": 8, "item_id": 34, "x": 44, "y": 50, "orientation": 0, "level": 1, "collected_at": 0, "units": [1026], "attrs": ["d": [1026]]],
        ["id": 9, "item_id": 21, "x": 38, "y": 38, "orientation": 0, "level": 1, "collected_at": 0],
        ["id": 10, "item_id": 130, "x": 48, "y": 53, "orientation": 0, "level": 1, "collected_at": 0],
        ["id": 11, "item_id": 736, "x": 38, "y": 56, "orientation": 0, "level": 1, "collected_at": 0],
        ["id": 12, "item_id": 734, "x": 41, "y": 56, "orientation": 0, "level": 1, "collected_at": 0],
        ["id": 13, "item_id": 735, "x": 42, "y": 56, "orientation": 0, "level": 1, "collected_at": 0],
        ["id": 14, "item_id": 729, "x": 44, "y": 56, "orientation": 0, "level": 1, "collected_at": 0],
        ["id": 15, "item_id": 737, "x": 47, "y": 57, "orientation": 0, "level": 1, "collected_at": 0],
        ["id": 16, "item_id": 789, "x": 52, "y": 53, "orientation": 0, "level": 1, "collected_at": 0],
        ["id": 17, "item_id": 730, "x": 52, "y": 56, "orientation": 0, "level": 1, "collected_at": 0],
      ],
      "dragons": [
        ["id": 1, "item_id": 1011, "level": 4, "xp": 120, "in_habitat": 5],
        ["id": 2, "item_id": 1020, "level": 4, "xp": 120, "in_habitat": 6],
        ["id": 3, "item_id": 1033, "level": 3, "xp": 60, "in_habitat": 7],
        ["id": 4, "item_id": 1026, "level": 3, "xp": 60, "in_habitat": 8],
      ],
      "completedGoals": [],
      "gifts": [],
      "updatedAt": Int(Date().timeIntervalSince1970),
    ]
  }

  private static func savePlayerState(_ state: [String: Any], to url: URL) {
    guard let data = try? JSONSerialization.data(withJSONObject: state, options: [.prettyPrinted]) else { return }
    try? data.write(to: url)
  }
}
