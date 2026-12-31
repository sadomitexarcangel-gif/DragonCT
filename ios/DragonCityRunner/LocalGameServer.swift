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
      var responses: [[String: Any]] = []
      if !cmds.isEmpty {
        stateQueue.sync {
          responses = applyCommands(cmds)
          Self.savePlayerState(playerState, to: saveFileURL)
        }
      }
      let now = Int(Date().timeIntervalSince1970)
      let payloadObj: [String: Any] = [
        "result": "ok",
        "timestamp": now,
        "response": responses,
      ]
      let jsonData = (try? JSONSerialization.data(withJSONObject: payloadObj))
        ?? Data(#"{"result":"ok","timestamp":\#(now),"response":[]}"#.utf8)
      addLog(method, reqPath, queryStr, 200, "Processed \(cmds.count) command(s)")
      sendResponse(on: connection, status: 200, contentType: "text/plain; charset=utf-8", body: signResponseData(jsonData))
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

      let hatcheryIds: Set<Int> = [1, 55, 56, 57, 288]
      let hatcheryUid: Int = ((playerState["items"] as? [[String: Any]])?
        .first(where: { hatcheryIds.contains(asInt($0["item_id"]) ?? 0) })
        .flatMap { asInt($0["id"]) }) ?? 1
      var hatcherySlotIdx = 0

      let dragonNicknames: [Int: String] = [
        1000: "Leaf", 1003: "Gummy", 1010: "Star", 1011: "Rocky",
        1012: "Flaming Rock", 1013: "Armadillo", 1014: "Cloud", 1015: "Laser",
        1016: "Mud", 1017: "Nenufar", 1020: "Blaze", 1021: "Neon",
        1023: "Cool Fire", 1024: "Medieval", 1025: "Penguin", 1026: "Ice",
        1029: "Fluorescent", 1031: "Sparky", 1032: "Battery", 1033: "Splash",
        1039: "Metal", 1040: "Dark", 1046: "Blizzard", 1049: "Soccer",
        1059: "Storm",
      ]

      let dragonsList: [[String: Any]]
      if let stateDragons = playerState["dragons"] as? [[String: Any]], !stateDragons.isEmpty {
        dragonsList = stateDragons.compactMap { d in
          guard let id = asInt(d["id"]),
                let itemId = asInt(d["item_id"]) else {
            return nil
          }
          let name = dragonNicknames[itemId] ?? "Dragon"
          let habId = asInt(d["in_habitat"]) ?? 0
          let isEgg = habId == 0
          let slot = isEgg ? hatcherySlotIdx : 0
          if isEgg { hatcherySlotIdx += 1 }
          return [
            "id": id,
            "type": itemId,
            "item_id": itemId,
            "level": asInt(d["level"]) ?? 1,
            "xp": asInt(d["xp"]) ?? max(0, ((asInt(d["level"]) ?? 1) - 1) * 4),
            "habitatId": habId,
            "in_habitat": habId,
            "hatcheryUid": isEgg ? hatcheryUid : 0,
            "hatcherySlot": slot,
            "name": name,
            "skin": 0,
          ]
        }
      } else {
        dragonsList = [
          ["id": 1, "type": 1011, "item_id": 1011, "level": 4, "xp": 12, "habitatId": 5, "in_habitat": 5, "hatcheryUid": 0, "hatcherySlot": 0, "name": "Rocky", "skin": 0],
          ["id": 2, "type": 1020, "item_id": 1020, "level": 4, "xp": 12, "habitatId": 6, "in_habitat": 6, "hatcheryUid": 0, "hatcherySlot": 0, "name": "Blaze", "skin": 0],
          ["id": 3, "type": 1033, "item_id": 1033, "level": 4, "xp": 12, "habitatId": 7, "in_habitat": 7, "hatcheryUid": 0, "hatcherySlot": 0, "name": "Splash", "skin": 0],
          ["id": 4, "type": 1031, "item_id": 1031, "level": 4, "xp": 12, "habitatId": 8, "in_habitat": 8, "hatcheryUid": 0, "hatcherySlot": 0, "name": "Sparky", "skin": 0],
        ]
      }
      payload["dragons"] = dragonsList
      payload["nextUid"] = ["building": 1000]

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
        map["nextUid"] = 1000
        map["expansions"] = playerState["expansions"] ?? Array(1...25)
        map["dragons"] = dragonsList
        map["eggs"] = []
        map["work"] = playerState["work"] ?? [:]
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
          // Inject Island 1 3x3 expansion tile markers (item_id 54, category_id 8) at (gx*10+9, gy*10+9)
          for gy in 3...5 {
            for gx in 3...5 {
              let expId = (gy - 3) * 3 + (gx - 3) + 1
              mappedItems[String(500 + expId)] = [54, gx * 10 + 9, gy * 10 + 9, 0, 0, [], [:], 1]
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

  private func asInt(_ value: Any?) -> Int? {
    if let i = value as? Int { return i }
    if let d = value as? Double { return Int(d) }
    if let n = value as? NSNumber { return n.intValue }
    if let s = value as? String { return Int(s) }
    return nil
  }

  private func resolveBreedingOffspring(_ parent1ItemId: Int, _ parent2ItemId: Int) -> Int {
    let dragonPrimaryElements: [Int: [String]] = [
      1000: ["p"], 1003: ["p", "el"], 1010: ["e", "el"], 1011: ["e"],
      1012: ["e", "f"], 1013: ["e", "m"], 1014: ["f", "w"], 1015: ["el", "f"],
      1016: ["e", "w"], 1017: ["w", "p"], 1020: ["f"], 1021: ["el", "d"],
      1023: ["f", "i"], 1024: ["f", "m"], 1025: ["w", "i"], 1026: ["i"],
      1029: ["el", "i"], 1031: ["el"], 1032: ["el", "m"], 1033: ["w"],
      1039: ["m"], 1040: ["d"], 1045: ["e", "f"], 1046: ["w", "f"],
      1049: ["f", "i"], 1059: ["w", "el"],
    ]
    let pairOutcomes: [String: Int] = [
      "e+f": 1012, "f+w": 1014, "el+f": 1015, "e+w": 1016,
      "e+el": 1010, "el+w": 1059, "e+m": 1013, "f+i": 1023,
      "f+m": 1024, "d+el": 1021, "el+i": 1029, "el+m": 1032,
      "p+w": 1017, "el+p": 1003, "i+w": 1025,
      "e+e": 1011, "f+f": 1020, "w+w": 1033, "el+el": 1031,
    ]
    let e1 = dragonPrimaryElements[parent1ItemId] ?? ["e"]
    let e2 = dragonPrimaryElements[parent2ItemId] ?? ["f"]
    for a in e1 {
      for b in e2 where a != b {
        let key = [a, b].sorted().joined(separator: "+")
        if let outcome = pairOutcomes[key] { return outcome }
      }
    }
    if e1[0] == e2[0], let same = pairOutcomes["\(e1[0])+\(e1[0])"] {
      return same
    }
    return 1012
  }

  private func applyCommands(_ commands: [[String: Any]]) -> [[String: Any]] {
    let now = Int(Date().timeIntervalSince1970)
    var responses: [[String: Any]] = []
    let foodValues = [50, 150, 300, 1500, 7500, 15000, 30000, 75000, 150000]
    let foodXp = [25, 100, 250, 1000, 5000, 12500, 25000, 60000, 150000]
    let foodPrices = [50, 250, 500, 1000, 5000, 20000, 50000, 100000, 250000]
    let expansionCoins: [Int] = [
      1000, 1500, 2000, 2500, 3500, 4500, 6000, 7500,
      10000, 12500, 15000, 20000, 25000, 30000, 40000, 50000,
    ] + (0..<16).map { 60000 + $0 * 15000 }
    let expansionCash: [Int] = [
      5, 6, 8, 10, 12, 14, 16, 18,
      20, 22, 25, 28, 30, 35, 40, 45,
    ] + (0..<16).map { 50 + $0 * 5 }
    let dragonFeedCosts = [
      5, 10, 20, 40, 80, 140, 220, 320, 450, 620,
      850, 1150, 1500, 1950, 2500, 3200, 4000, 5000, 6200, 7600,
      9200, 11000, 13000, 15500, 18500, 22000, 26000, 30500, 35500, 41000,
      47500, 55000, 63500, 73000, 84000, 96000, 110000, 126000, 144000, 165000,
    ]
    let hatcheryIds: Set<Int> = [1, 55, 56, 57, 288]
    let upgradeMap: [Int: Int] = [
      1: 55, 55: 56, 56: 57, 57: 288,
      16: 17, 17: 18,
      26: 27, 28: 29, 30: 31, 34: 35,
    ]

    func currentDragons() -> [[String: Any]] {
      if let list = playerState["dragons"] as? [[String: Any]] { return list }
      return [
        ["id": 1, "item_id": 1011, "level": 4, "xp": 12, "in_habitat": 5],
        ["id": 2, "item_id": 1020, "level": 4, "xp": 12, "in_habitat": 6],
        ["id": 3, "item_id": 1033, "level": 4, "xp": 12, "in_habitat": 7],
        ["id": 4, "item_id": 1031, "level": 4, "xp": 12, "in_habitat": 8],
      ]
    }

    for (cmdIndex, entry) in commands.enumerated() {
      let cmd = ((entry["cmd"] as? String) ?? (entry["command"] as? String) ?? "").lowercased()
      let cmdNumber = asInt(entry["number"]) ?? (cmdIndex + 1)
      let args = (entry["args"] as? [Any]) ?? []
      if cmd.isEmpty { continue }
      var cmdResult: Any = "ok"

      if cmd == "activate" || cmd == "start_farm" || cmd == "grow_food" || cmd == "plant" || cmd == "farm_grow" {
        let targetId = asInt(entry["id"]) ?? (args.count > 0 ? asInt(args[0]) : nil)
        let rawCp = (args.count > 1 ? asInt(args[1]) : nil) ?? asInt(entry["amount"]) ?? 1
        let cp = max(1, min(foodValues.count, rawCp))
        let cost = foodPrices[cp - 1]
        var items = (playerState["items"] as? [[String: Any]]) ?? []
        if let tid = targetId, let idx = items.firstIndex(where: { asInt($0["id"]) == tid }) {
          let gold = asInt(playerState["gold"]) ?? 0
          if gold >= cost { playerState["gold"] = gold - cost }
          items[idx]["collected_at"] = now
          var attrs = (items[idx]["attrs"] as? [String: Any]) ?? [:]
          attrs["cp"] = cp
          attrs["al"] = 0
          items[idx]["attrs"] = attrs
          playerState["items"] = items
        }
      } else if cmd == "collect_farm" || cmd.contains("harvest") || cmd.contains("collect_food") {
        let targetId = asInt(entry["id"]) ?? (args.count > 0 ? asInt(args[0]) : nil)
        var items = (playerState["items"] as? [[String: Any]]) ?? []
        var attrCp = 0
        if let tid = targetId, let idx = items.firstIndex(where: { asInt($0["id"]) == tid }) {
          if let attrs = items[idx]["attrs"] as? [String: Any] {
            attrCp = asInt(attrs["cp"]) ?? 0
          }
          items[idx]["collected_at"] = now
          var attrs = (items[idx]["attrs"] as? [String: Any]) ?? [:]
          attrs["cp"] = 0
          attrs["al"] = 0
          items[idx]["attrs"] = attrs
          playerState["items"] = items
        }
        let rawCp = attrCp >= 1 ? attrCp : ((args.count > 1 ? asInt(args[1]) : nil) ?? 1)
        let cp = max(1, min(foodValues.count, rawCp))
        let amount = asInt(entry["amount"]) ?? foodValues[cp - 1]
        playerState["food"] = (asInt(playerState["food"]) ?? 0) + max(1, amount)
        playerState["xp"] = (asInt(playerState["xp"]) ?? 0) + foodXp[cp - 1]
      } else if cmd.contains("collect_obstacle") {
        let targetId = asInt(entry["id"]) ?? (args.count > 0 ? asInt(args[0]) : nil)
        playerState["xp"] = (asInt(playerState["xp"]) ?? 0) + 25
        playerState["gold"] = (asInt(playerState["gold"]) ?? 0) + 50
        if let tid = targetId {
          var items = (playerState["items"] as? [[String: Any]]) ?? []
          if let idx = items.firstIndex(where: { asInt($0["id"]) == tid }) {
            items[idx]["collected_at"] = now
            playerState["items"] = items
          }
        }
      } else if cmd.contains("collect") || cmd == "collect_gold" || cmd == "collect_habitat" {
        let targetId = asInt(entry["id"]) ?? (args.count > 0 ? asInt(args[0]) : nil)
        let amt = asInt(entry["amount"]) ?? (args.count > 1 ? asInt(args[1]) : nil) ?? 120
        playerState["gold"] = (asInt(playerState["gold"]) ?? 0) + max(1, amt)
        if let tid = targetId {
          var items = (playerState["items"] as? [[String: Any]]) ?? []
          if let idx = items.firstIndex(where: { asInt($0["id"]) == tid }) {
            items[idx]["collected_at"] = now
            playerState["items"] = items
          }
        }
      } else if cmd == "expand_cash" {
        var exps = (playerState["expansions"] as? [Int]) ?? Array(1...25)
        let req = asInt(entry["id"]) ?? (args.count > 0 ? asInt(args[0]) : nil) ?? 0
        if req >= 1 && req <= 32 && !exps.contains(req) {
          let cashCost = expansionCash[req - 1]
          let curCash = asInt(playerState["cash"]) ?? 0
          if curCash >= cashCost { playerState["cash"] = curCash - cashCost }
          exps.append(req)
          exps.sort()
          playerState["expansions"] = exps
          playerState["xp"] = (asInt(playerState["xp"]) ?? 0) + 100
        }
      } else if cmd.contains("expand") {
        var exps = (playerState["expansions"] as? [Int]) ?? Array(1...25)
        var expId = asInt(entry["id"]) ?? (args.count > 0 ? asInt(args[0]) : nil) ?? 0
        if expId < 1 || expId > 32 {
          expId = (1...32).first(where: { !exps.contains($0) }) ?? 0
        }
        if expId >= 1 && expId <= 32 && !exps.contains(expId) {
          let cost = expansionCoins[expId - 1]
          let curGold = asInt(playerState["gold"]) ?? 0
          if cost > 0 && curGold >= cost { playerState["gold"] = curGold - cost }
          exps.append(expId)
          exps.sort()
          playerState["expansions"] = exps
          playerState["xp"] = (asInt(playerState["xp"]) ?? 0) + 100
        }
      } else if cmd == "buy_egg" {
        var dragons = currentDragons()
        let rawInstId = (args.count > 0 ? asInt(args[0]) : nil) ?? asInt(entry["id"])
        let rawItemId = asInt(entry["item_id"]) ?? (args.count > 1 ? asInt(args[1]) : nil) ?? 1011
        let nextDragonId = (rawInstId != nil && rawInstId! > 0)
          ? rawInstId!
          : ((dragons.compactMap { asInt($0["id"]) }.max() ?? 0) + 1)
        let itemId = rawItemId > 0 ? rawItemId : 1011
        if !dragons.contains(where: { asInt($0["id"]) == nextDragonId }) {
          dragons.append(["id": nextDragonId, "item_id": itemId, "level": 1, "xp": 0, "in_habitat": 0])
        }
        playerState["dragons"] = dragons
        var items = (playerState["items"] as? [[String: Any]]) ?? []
        if let hIdx = items.firstIndex(where: { hatcheryIds.contains(asInt($0["item_id"]) ?? 0) }) {
          var units = (items[hIdx]["units"] as? [Int]) ?? []
          if !units.contains(itemId) { units.append(itemId) }
          items[hIdx]["units"] = units
          items[hIdx]["collected_at"] = now
          playerState["items"] = items
        }
        playerState["xp"] = (asInt(playerState["xp"]) ?? 0) + 20
      } else if cmd == "hatch_egg" || cmd == "place_stored_egg" || cmd == "place_stored_dragon" {
        var dragons = currentDragons()
        let dragonId = (args.count > 0 ? asInt(args[0]) : nil) ?? asInt(entry["id"]) ?? 0
        let habitatId = (args.count > 1 ? asInt(args[1]) : nil) ?? 0
        if let dIdx = dragons.firstIndex(where: { asInt($0["id"]) == dragonId }), habitatId > 0 {
          let dragonItemId = asInt(dragons[dIdx]["item_id"]) ?? 1011
          dragons[dIdx]["in_habitat"] = habitatId
          playerState["dragons"] = dragons
          var items = (playerState["items"] as? [[String: Any]]) ?? []
          if let habIdx = items.firstIndex(where: { asInt($0["id"]) == habitatId }) {
            var units = (items[habIdx]["units"] as? [Int]) ?? []
            units.append(dragonItemId)
            items[habIdx]["units"] = units
            var attrs = (items[habIdx]["attrs"] as? [String: Any]) ?? [:]
            attrs["d"] = units
            items[habIdx]["attrs"] = attrs
          }
          if let hIdx = items.firstIndex(where: { hatcheryIds.contains(asInt($0["item_id"]) ?? 0) }),
             var hUnits = items[hIdx]["units"] as? [Int],
             let rmIdx = hUnits.firstIndex(of: dragonItemId) {
            hUnits.remove(at: rmIdx)
            items[hIdx]["units"] = hUnits
          }
          playerState["items"] = items
          playerState["xp"] = (asInt(playerState["xp"]) ?? 0) + 40
        }
      } else if cmd == "move_dragon" {
        var dragons = currentDragons()
        let dragonId = (args.count > 0 ? asInt(args[0]) : nil) ?? asInt(entry["id"]) ?? 0
        let targetHabId = (args.count > 1 ? asInt(args[1]) : nil) ?? 0
        if let dIdx = dragons.firstIndex(where: { asInt($0["id"]) == dragonId }), targetHabId > 0 {
          let dragonItemId = asInt(dragons[dIdx]["item_id"]) ?? 1011
          let oldHabId = asInt(dragons[dIdx]["in_habitat"]) ?? 0
          var items = (playerState["items"] as? [[String: Any]]) ?? []
          if let oldIdx = items.firstIndex(where: { asInt($0["id"]) == oldHabId }),
             var oldUnits = items[oldIdx]["units"] as? [Int],
             let rmIdx = oldUnits.firstIndex(of: dragonItemId) {
            oldUnits.remove(at: rmIdx)
            items[oldIdx]["units"] = oldUnits
          }
          dragons[dIdx]["in_habitat"] = targetHabId
          playerState["dragons"] = dragons
          if let newIdx = items.firstIndex(where: { asInt($0["id"]) == targetHabId }) {
            var units = (items[newIdx]["units"] as? [Int]) ?? []
            units.append(dragonItemId)
            items[newIdx]["units"] = units
            var attrs = (items[newIdx]["attrs"] as? [String: Any]) ?? [:]
            attrs["d"] = units
            items[newIdx]["attrs"] = attrs
          }
          playerState["items"] = items
        }
      } else if cmd == "sell_dragon" || cmd == "sell_egg" {
        var dragons = currentDragons()
        let dragonId = (args.count > 0 ? asInt(args[0]) : nil) ?? asInt(entry["id"]) ?? 0
        if let dIdx = dragons.firstIndex(where: { asInt($0["id"]) == dragonId }) {
          let removed = dragons.remove(at: dIdx)
          playerState["dragons"] = dragons
          let ownerId = asInt(removed["in_habitat"]) ?? 0
          let itemId = asInt(removed["item_id"]) ?? 0
          var items = (playerState["items"] as? [[String: Any]]) ?? []
          if let oIdx = items.firstIndex(where: { asInt($0["id"]) == ownerId }),
             var oUnits = items[oIdx]["units"] as? [Int],
             let rmIdx = oUnits.firstIndex(of: itemId) {
            oUnits.remove(at: rmIdx)
            items[oIdx]["units"] = oUnits
            playerState["items"] = items
          }
          playerState["gold"] = (asInt(playerState["gold"]) ?? 0) + 100
        }
      } else if cmd == "feed_dragon" || cmd.contains("feed") {
        var dragons = currentDragons()
        let targetId = asInt(entry["id"]) ?? (args.count > 0 ? asInt(args[0]) : nil) ?? 0
        let dIdx = targetId > 0
          ? dragons.firstIndex(where: { asInt($0["id"]) == targetId })
          : (dragons.isEmpty ? nil : 0)
        let currentLevel = dIdx != nil ? (asInt(dragons[dIdx!]["level"]) ?? 1) : 1
        let costIdx = max(0, min(dragonFeedCosts.count - 1, currentLevel - 1))
        let feedCost = dragonFeedCosts[costIdx]
        let food = asInt(playerState["food"]) ?? 0
        if food >= feedCost {
          playerState["food"] = food - feedCost
          playerState["xp"] = (asInt(playerState["xp"]) ?? 0) + 25
          if let idx = dIdx {
            let baseXp = max(0, (currentLevel - 1) * 4)
            let newXp = (asInt(dragons[idx]["xp"]) ?? baseXp) + 1
            dragons[idx]["xp"] = newXp
            dragons[idx]["level"] = min(40, (newXp / 4) + 1)
            playerState["dragons"] = dragons
          }
        }
      } else if cmd.contains("buy") || cmd.contains("build") || cmd == "add_item" {
        var items = (playerState["items"] as? [[String: Any]]) ?? []
        var itemId = 1000
        var nextId = (items.compactMap { asInt($0["id"]) }.max() ?? 0) + 1
        var x = 50
        var y = 50
        if let eItemId = asInt(entry["item_id"]) {
          itemId = eItemId
          if let eId = asInt(entry["id"]) { nextId = eId }
          x = asInt(entry["x"]) ?? (args.count > 1 ? asInt(args[1]) : nil) ?? 50
          y = asInt(entry["y"]) ?? (args.count > 2 ? asInt(args[2]) : nil) ?? 50
        } else if args.count >= 4 {
          nextId = asInt(args[0]) ?? nextId
          itemId = asInt(args[1]) ?? 1000
          x = asInt(args[2]) ?? 50
          y = asInt(args[3]) ?? 50
        } else {
          itemId = (args.count > 0 ? asInt(args[0]) : nil) ?? 1000
          x = asInt(entry["x"]) ?? (args.count > 1 ? asInt(args[1]) : nil) ?? 50
          y = asInt(entry["y"]) ?? (args.count > 2 ? asInt(args[2]) : nil) ?? 50
        }
        if nextId <= 0 || items.contains(where: { asInt($0["id"]) == nextId }) {
          nextId = (items.compactMap { asInt($0["id"]) }.max() ?? 0) + 1
        }
        let attrs: [String: Any] = (itemId == 16 || itemId == 17 || itemId == 18) ? ["cp": 0, "al": 0] : [:]
        items.append([
          "id": nextId,
          "item_id": itemId,
          "x": x,
          "y": y,
          "orientation": 0,
          "level": 1,
          "collected_at": now,
          "units": [],
          "attrs": attrs,
        ])
        playerState["items"] = items
        playerState["xp"] = (asInt(playerState["xp"]) ?? 0) + 15
      } else if cmd.contains("upgrade") {
        let targetId = asInt(entry["id"]) ?? (args.count > 0 ? asInt(args[0]) : nil)
        var items = (playerState["items"] as? [[String: Any]]) ?? []
        if let tid = targetId,
           let idx = items.firstIndex(where: { asInt($0["id"]) == tid }),
           let currentItemId = asInt(items[idx]["item_id"]),
           let nextItemId = upgradeMap[currentItemId] {
          items[idx]["item_id"] = nextItemId
          items[idx]["level"] = (asInt(items[idx]["level"]) ?? 1) + 1
          items[idx]["collected_at"] = now
          playerState["items"] = items
          playerState["xp"] = (asInt(playerState["xp"]) ?? 0) + 50
        }
      } else if cmd == "dragon_obstacles_start_clear" {
        let targetId = asInt(entry["id"]) ?? (args.count > 0 ? asInt(args[0]) : nil)
        var items = (playerState["items"] as? [[String: Any]]) ?? []
        if let tid = targetId, let idx = items.firstIndex(where: { asInt($0["id"]) == tid }) {
          items[idx]["collected_at"] = now
          playerState["items"] = items
        }
      } else if cmd == "dragon_obstacles_end_clear" || cmd.contains("clean") || cmd.contains("clear") {
        let targetId = asInt(entry["id"]) ?? (args.count > 0 ? asInt(args[0]) : nil)
        if let tid = targetId {
          var items = (playerState["items"] as? [[String: Any]]) ?? []
          items.removeAll { asInt($0["id"]) == tid }
          playerState["items"] = items
        }
        playerState["gold"] = (asInt(playerState["gold"]) ?? 0) + 50
        playerState["xp"] = (asInt(playerState["xp"]) ?? 0) + 25
      } else if cmd == "breed_dragon" {
        let caveIsoId = (args.count > 0 ? asInt(args[0]) : nil) ?? asInt(entry["id"]) ?? 2
        let d1Id = (args.count > 1 ? asInt(args[1]) : nil) ?? 0
        let d2Id = (args.count > 2 ? asInt(args[2]) : nil) ?? 0
        let dragons = currentDragons()
        let d1ItemId = dragons.first(where: { asInt($0["id"]) == d1Id }).flatMap { asInt($0["item_id"]) } ?? 1011
        let d2ItemId = dragons.first(where: { asInt($0["id"]) == d2Id }).flatMap { asInt($0["item_id"]) } ?? 1020
        let offspringItemId = resolveBreedingOffspring(d1ItemId, d2ItemId)
        var work = (playerState["work"] as? [String: [Any]]) ?? [:]
        work[String(caveIsoId)] = [d1Id, d2Id, now, 0, offspringItemId]
        playerState["work"] = work
        cmdResult = offspringItemId
        playerState["xp"] = (asInt(playerState["xp"]) ?? 0) + 15
      } else if cmd == "finish_breeding2" {
        let caveIsoId = (args.count > 0 ? asInt(args[0]) : nil) ?? 2
        let rawInstId = (args.count > 1 ? asInt(args[1]) : nil) ?? 0
        let hatcheryIsoId = (args.count > 2 ? asInt(args[2]) : nil) ?? 0
        var work = (playerState["work"] as? [String: [Any]]) ?? [:]
        let workEntry = work[String(caveIsoId)]
        let offspringItemId = (workEntry != nil && workEntry!.count > 4 ? asInt(workEntry![4]) : nil) ?? 1012
        work.removeValue(forKey: String(caveIsoId))
        playerState["work"] = work
        var dragons = currentDragons()
        let nextDragonId = rawInstId > 0 ? rawInstId : ((dragons.compactMap { asInt($0["id"]) }.max() ?? 0) + 1)
        if !dragons.contains(where: { asInt($0["id"]) == nextDragonId }) {
          dragons.append(["id": nextDragonId, "item_id": offspringItemId, "level": 1, "xp": 0, "in_habitat": 0])
        }
        playerState["dragons"] = dragons
        var items = (playerState["items"] as? [[String: Any]]) ?? []
        let hIdxOpt = (hatcheryIsoId > 0 ? items.firstIndex(where: { asInt($0["id"]) == hatcheryIsoId }) : nil)
          ?? items.firstIndex(where: { hatcheryIds.contains(asInt($0["item_id"]) ?? 0) })
        if let hIdx = hIdxOpt {
          var units = (items[hIdx]["units"] as? [Int]) ?? []
          units.append(offspringItemId)
          items[hIdx]["units"] = units
          items[hIdx]["collected_at"] = now
          playerState["items"] = items
        }
        playerState["xp"] = (asInt(playerState["xp"]) ?? 0) + 30
      } else if cmd == "finish_breeding_store_egg" {
        let caveIsoId = (args.count > 0 ? asInt(args[0]) : nil) ?? 2
        var work = (playerState["work"] as? [String: [Any]]) ?? [:]
        work.removeValue(forKey: String(caveIsoId))
        playerState["work"] = work
        playerState["xp"] = (asInt(playerState["xp"]) ?? 0) + 30
      } else if cmd == "speed_breeding" {
        let caveIsoId = asInt(entry["id"]) ?? (args.count > 0 ? asInt(args[0]) : nil) ?? 2
        var work = (playerState["work"] as? [String: [Any]]) ?? [:]
        if var cur = work[String(caveIsoId)], cur.count >= 3 {
          cur[2] = now - 86400
          work[String(caveIsoId)] = cur
          playerState["work"] = work
        }
        let cash = asInt(playerState["cash"]) ?? 0
        if cash > 0 { playerState["cash"] = cash - 1 }
      } else if cmd == "dragon_obstacles_speed_up_clear" || cmd == "speed_hatch" || cmd.contains("speed_up") || cmd == "finish" {
        let targetId = asInt(entry["id"]) ?? (args.count > 0 ? asInt(args[0]) : nil)
        var items = (playerState["items"] as? [[String: Any]]) ?? []
        if let tid = targetId, let idx = items.firstIndex(where: { asInt($0["id"]) == tid }) {
          items[idx]["collected_at"] = now - 86400
          playerState["items"] = items
          let cash = asInt(playerState["cash"]) ?? 0
          if cash > 0 { playerState["cash"] = cash - 1 }
        }
      } else if cmd.contains("claim_goal") || cmd.contains("claim_mission") {
        let goalId = asInt(entry["id"]) ?? (args.count > 0 ? asInt(args[0]) : nil) ?? 1
        var goals = (playerState["completedGoals"] as? [Int]) ?? []
        if !goals.contains(goalId) {
          goals.append(goalId)
          playerState["completedGoals"] = goals
          playerState["gold"] = (asInt(playerState["gold"]) ?? 0) + 500
          playerState["xp"] = (asInt(playerState["xp"]) ?? 0) + 100
        }
      } else if cmd.contains("move") {
        let targetId = asInt(entry["id"]) ?? (args.count > 0 ? asInt(args[0]) : nil)
        var items = (playerState["items"] as? [[String: Any]]) ?? []
        if let tid = targetId, let idx = items.firstIndex(where: { asInt($0["id"]) == tid }) {
          if let x = entry["x"] ?? (args.count > 1 ? args[1] : nil) { items[idx]["x"] = x }
          if let y = entry["y"] ?? (args.count > 2 ? args[2] : nil) { items[idx]["y"] = y }
          playerState["items"] = items
        }
      } else if cmd.contains("sell") {
        let targetId = asInt(entry["id"]) ?? (args.count > 0 ? asInt(args[0]) : nil)
        if let tid = targetId {
          var items = (playerState["items"] as? [[String: Any]]) ?? []
          items.removeAll { asInt($0["id"]) == tid }
          playerState["items"] = items
        }
        playerState["gold"] = (asInt(playerState["gold"]) ?? 0) + 100
      }
      responses.append(["number": cmdNumber, "cmd": cmd, "result": cmdResult])
    }
    playerState["updatedAt"] = now
    return responses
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
      "expansions": Array(1...25),
      "items": [
        ["id": 1, "item_id": 1, "x": 46, "y": 35, "orientation": 0, "level": 1, "collected_at": 0, "units": [], "attrs": [:]],
        ["id": 2, "item_id": 19, "x": 41, "y": 35, "orientation": 0, "level": 1, "collected_at": 0],
        ["id": 3, "item_id": 16, "x": 47, "y": 41, "orientation": 0, "level": 1, "collected_at": 0, "attrs": ["cp": 0, "al": 0]],
        ["id": 4, "item_id": 17, "x": 47, "y": 45, "orientation": 0, "level": 2, "collected_at": 0, "attrs": ["cp": 2, "al": 0]],
        ["id": 5, "item_id": 26, "x": 37, "y": 41, "orientation": 0, "level": 1, "collected_at": 0, "units": [1011], "attrs": ["d": [1011]]],
        ["id": 6, "item_id": 28, "x": 43, "y": 41, "orientation": 0, "level": 1, "collected_at": 0, "units": [1020], "attrs": ["d": [1020]]],
        ["id": 7, "item_id": 30, "x": 37, "y": 46, "orientation": 0, "level": 1, "collected_at": 0, "units": [1033], "attrs": ["d": [1033]]],
        ["id": 8, "item_id": 34, "x": 43, "y": 46, "orientation": 0, "level": 1, "collected_at": 0, "units": [1031], "attrs": ["d": [1031]]],
        ["id": 9, "item_id": 21, "x": 36, "y": 35, "orientation": 0, "level": 1, "collected_at": 0],
        ["id": 10, "item_id": 130, "x": 47, "y": 48, "orientation": 0, "level": 1, "collected_at": 0],
        ["id": 11, "item_id": 805, "x": 38, "y": 37, "orientation": 0, "level": 1, "collected_at": 0],
        ["id": 12, "item_id": 736, "x": 32, "y": 32, "orientation": 0, "level": 1, "collected_at": 0],
        ["id": 13, "item_id": 734, "x": 38, "y": 42, "orientation": 0, "level": 1, "collected_at": 0],
        ["id": 14, "item_id": 735, "x": 38, "y": 44, "orientation": 0, "level": 1, "collected_at": 0],
        ["id": 15, "item_id": 729, "x": 48, "y": 31, "orientation": 0, "level": 1, "collected_at": 0],
        ["id": 16, "item_id": 737, "x": 32, "y": 36, "orientation": 0, "level": 1, "collected_at": 0],
        ["id": 17, "item_id": 789, "x": 32, "y": 41, "orientation": 0, "level": 1, "collected_at": 0],
        ["id": 18, "item_id": 730, "x": 32, "y": 46, "orientation": 0, "level": 1, "collected_at": 0],
        ["id": 19, "item_id": 731, "x": 36, "y": 48, "orientation": 0, "level": 1, "collected_at": 0],
        ["id": 20, "item_id": 734, "x": 40, "y": 37, "orientation": 0, "level": 1, "collected_at": 0],
        ["id": 21, "item_id": 735, "x": 44, "y": 37, "orientation": 0, "level": 1, "collected_at": 0],
        ["id": 22, "item_id": 736, "x": 48, "y": 37, "orientation": 0, "level": 1, "collected_at": 0],
        ["id": 23, "item_id": 790, "x": 41, "y": 48, "orientation": 0, "level": 1, "collected_at": 0],
        ["id": 24, "item_id": 737, "x": 43, "y": 48, "orientation": 0, "level": 1, "collected_at": 0],
        ["id": 25, "item_id": 736, "x": 36, "y": 31, "orientation": 0, "level": 1, "collected_at": 0],
        ["id": 26, "item_id": 729, "x": 40, "y": 31, "orientation": 0, "level": 1, "collected_at": 0],
        ["id": 27, "item_id": 791, "x": 44, "y": 31, "orientation": 0, "level": 1, "collected_at": 0],
        ["id": 28, "item_id": 735, "x": 48, "y": 42, "orientation": 0, "level": 1, "collected_at": 0],
        ["id": 29, "item_id": 730, "x": 31, "y": 48, "orientation": 0, "level": 1, "collected_at": 0],
        ["id": 30, "item_id": 737, "x": 33, "y": 48, "orientation": 0, "level": 1, "collected_at": 0],
      ],
      "dragons": [
        ["id": 1, "item_id": 1011, "level": 4, "xp": 12, "in_habitat": 5],
        ["id": 2, "item_id": 1020, "level": 4, "xp": 12, "in_habitat": 6],
        ["id": 3, "item_id": 1033, "level": 4, "xp": 12, "in_habitat": 7],
        ["id": 4, "item_id": 1031, "level": 4, "xp": 12, "in_habitat": 8],
      ],
      "work": [:],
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
