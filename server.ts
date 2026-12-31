import express from 'express';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  ALL_EXPANSION_IDS,
  applyPacketCommandsWithResults,
  applyTranslationOverrides,
  buildActiveGoals,
  buildGameConfigPayload,
  buildPlayerInfoPayload,
  compareVersionsDesc,
  createInitialPlayerState,
  parseSwfVersionMeta,
  signDragonCityResponse,
  type PacketCommand,
  type PlayerState,
  type SwfVersionMeta,
} from './src/game/dragonCityProtocol.ts';
import {
  convertPngToRawTexture,
  patchDragonCity511Swf,
} from './src/game/swfTexturePatch.ts';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);

const PORT = 3000;
const FLASH_DIR = path.resolve(
  __dirname,
  'assets/dragon-city/dci-static-s1.socialpointgames.com/static/dragoncity/flash',
);
const STATIC_CACHE_DIR = path.resolve(__dirname, '.cache/dc-static');
const RAW_TEX_CACHE_DIR = path.resolve(__dirname, '.cache/dc-static-raw');
const SAVE_FILE = path.resolve(__dirname, '.cache/player-save.json');
const RUFFLE_DIR = path.resolve(__dirname, 'node_modules/@ruffle-rs/ruffle');

fs.mkdirSync(STATIC_CACHE_DIR, { recursive: true });
fs.mkdirSync(RAW_TEX_CACHE_DIR, { recursive: true });

let patched511Swf: Buffer | null = null;

interface RequestLogEntry {
  id: number;
  ts: string;
  method: string;
  path: string;
  query: string;
  status: number;
  note?: string;
}

const requestLogs: RequestLogEntry[] = [];
let nextLogId = 1;

function addLog(method: string, reqPath: string, query: string, status: number, note?: string) {
  requestLogs.unshift({
    id: nextLogId++,
    ts: new Date().toISOString(),
    method,
    path: reqPath,
    query,
    status,
    note,
  });
  if (requestLogs.length > 100) {
    requestLogs.length = 100;
  }
}

function loadPlayerState(): PlayerState {
  try {
    if (fs.existsSync(SAVE_FILE)) {
      const raw = fs.readFileSync(SAVE_FILE, 'utf8');
      const parsed = JSON.parse(raw) as PlayerState;
      const validIds = new Set(
        ((buildGameConfigPayload('5.1.1').items as Array<{ id: number }>) ?? []).map((i) => i.id),
      );
      if (
        parsed &&
        typeof parsed.gold === 'number' &&
        Array.isArray(parsed.items) &&
        parsed.items.length > 0 &&
        parsed.items.every(
          (item) =>
            validIds.has(item.item_id) &&
            (item.units ?? []).every((unitId) => validIds.has(unitId)),
        ) &&
        (parsed.dragons ?? []).every((dragon) => validIds.has(dragon.item_id))
      ) {
        const mergedExpansions = new Set<number>(Array.isArray(parsed.expansions) ? parsed.expansions : []);
        for (const id of ALL_EXPANSION_IDS) {
          mergedExpansions.add(id);
        }
        parsed.expansions = [...mergedExpansions].sort((a, b) => a - b);
        if (Array.isArray(parsed.dragons)) {
          parsed.dragons = parsed.dragons.map((d) => {
            const level = Math.max(1, d.level ?? 1);
            const expectedBaseXp = (level - 1) * 4;
            const currentXp = typeof d.xp === 'number' ? d.xp : expectedBaseXp;
            return currentXp > level * 4 ? { ...d, xp: expectedBaseXp } : { ...d, xp: currentXp };
          });
        }
        return parsed;
      }
    }
  } catch {
    // Fall back to fresh profile if cache file is unreadable
  }
  return createInitialPlayerState();
}

function savePlayerState(state: PlayerState) {
  try {
    fs.writeFileSync(SAVE_FILE, JSON.stringify(state, null, 2), 'utf8');
  } catch {
    // Ignore disk write failures
  }
}

let playerState: PlayerState = loadPlayerState();

function listSwfVersions(): SwfVersionMeta[] {
  if (!fs.existsSync(FLASH_DIR)) {
    return [];
  }
  const files = fs.readdirSync(FLASH_DIR);
  const list: SwfVersionMeta[] = [];
  for (const file of files) {
    const full = path.join(FLASH_DIR, file);
    const stat = fs.statSync(full);
    if (!stat.isFile()) continue;
    const meta = parseSwfVersionMeta(file, stat.size);
    if (meta) {
      list.push(meta);
    }
  }
  return list.sort(compareVersionsDesc);
}

function parseCommandsFromBody(body: unknown): PacketCommand[] {
  if (!body || typeof body !== 'object') return [];
  const obj = body as Record<string, unknown>;
  const rawData = obj.data ?? obj.commands ?? obj.packet;
  if (Array.isArray(rawData)) {
    return rawData as PacketCommand[];
  }
  if (typeof rawData === 'string') {
    const trimmed = rawData.trim();
    const jsonPart = trimmed.includes(';') ? trimmed.slice(trimmed.indexOf(';') + 1) : trimmed;
    try {
      const decoded = JSON.parse(jsonPart) as unknown;
      if (Array.isArray(decoded)) return decoded as PacketCommand[];
      if (decoded && typeof decoded === 'object' && Array.isArray((decoded as Record<string, unknown>).commands)) {
        return (decoded as Record<string, unknown>).commands as PacketCommand[];
      }
    } catch {
      return [];
    }
  }
  return [];
}

async function startServer() {
  const app = express();
  app.use(express.json({ limit: '4mb' }));
  app.use(express.urlencoded({ extended: true, limit: '4mb' }));

  app.get('/crossdomain.xml', (_req, res) => {
    res.type('application/xml').send(
      `<?xml version="1.0"?>
<!DOCTYPE cross-domain-policy SYSTEM "http://www.adobe.com/xml/dtds/cross-domain-policy.dtd">
<cross-domain-policy>
  <allow-access-from domain="*" secure="false" />
  <allow-http-request-headers-from domain="*" headers="*" secure="false" />
</cross-domain-policy>`,
    );
  });

  app.use('/ruffle', (req, res, next) => {
    const cleanRel = req.path.replace(/^\/+/, '');
    if (!cleanRel || cleanRel.includes('..')) {
      return next();
    }
    const target = path.join(RUFFLE_DIR, cleanRel);
    if (!fs.existsSync(target) || !fs.statSync(target).isFile()) {
      return next();
    }
    if (cleanRel.endsWith('.wasm')) {
      res.setHeader('Content-Type', 'application/wasm');
    } else if (cleanRel.endsWith('.js')) {
      res.setHeader('Content-Type', 'application/javascript; charset=utf-8');
    }
    res.setHeader('Cache-Control', 'public, max-age=86400');
    return res.sendFile(target);
  });

  app.get('/swf/:filename', async (req, res) => {
    const filename = path.basename(req.params.filename);
    const full = path.join(FLASH_DIR, filename);
    if (!fs.existsSync(full)) {
      addLog(req.method, req.path, '', 404, 'SWF not found');
      return res.status(404).send('SWF not found');
    }
    res.setHeader('Content-Type', 'application/x-shockwave-flash');
    res.setHeader('Cache-Control', 'no-store, no-cache, must-revalidate');
    if (filename === 'Base_sec_5.1.1.swf') {
      try {
        if (!patched511Swf) {
          const map1RawCache = path.join(RAW_TEX_CACHE_DIR, 'assets/images/starling/map1V6.raw');
          let map1Raw: Buffer | undefined;
          if (fs.existsSync(map1RawCache) && fs.statSync(map1RawCache).isFile()) {
            map1Raw = fs.readFileSync(map1RawCache);
          } else {
            const map1PngCache = path.join(STATIC_CACHE_DIR, 'assets/images/starling/map1V6.png');
            let map1Png: Buffer | null = null;
            if (fs.existsSync(map1PngCache) && fs.statSync(map1PngCache).isFile()) {
              map1Png = fs.readFileSync(map1PngCache);
            } else {
              const pngRes = await fetch(
                'https://dci-static-s1.socialpointgames.com/static/dragoncity/assets/images/starling/map1V6.png',
              );
              if (pngRes.ok) {
                map1Png = Buffer.from(await pngRes.arrayBuffer());
                fs.mkdirSync(path.dirname(map1PngCache), { recursive: true });
                fs.writeFileSync(map1PngCache, map1Png);
              }
            }
            if (map1Png) {
              map1Raw = convertPngToRawTexture(map1Png);
              fs.mkdirSync(path.dirname(map1RawCache), { recursive: true });
              fs.writeFileSync(map1RawCache, map1Raw);
            }
          }
          patched511Swf = patchDragonCity511Swf(fs.readFileSync(full), map1Raw);
          console.log(
            `[SWF] Patched Base_sec_5.1.1.swf for BGRA textures (${patched511Swf.length}B, embedded map1V6=${Boolean(map1Raw)})`,
          );
        }
        addLog(req.method, req.path, '', 200, `Served ${filename} (BGRA + embedded map1V6 patch)`);
        return res.send(patched511Swf);
      } catch (err) {
        console.error('[SWF] Failed to patch Base_sec_5.1.1.swf:', err);
      }
    }
    addLog(req.method, req.path, '', 200, `Served ${filename}`);
    return res.sendFile(full);
  });

  app.get('/api/versions', (_req, res) => {
    res.json({ versions: listSwfVersions() });
  });

  app.get('/api/state', (_req, res) => {
    res.json({
      player: playerState,
      logs: requestLogs.slice(0, 60),
    });
  });

  app.post('/api/reset-save', (_req, res) => {
    playerState = createInitialPlayerState();
    savePlayerState(playerState);
    addLog('POST', '/api/reset-save', '', 200, 'Reset player save');
    res.json({ player: playerState });
  });

  const handleSrv = (req: express.Request, res: express.Response) => {
    const endpoint = req.path.split('/').pop() ?? '';
    const queryStr = new URLSearchParams(req.query as Record<string, string>).toString();
    const version = String(req.query.clientVersion ?? req.body?.clientVersion ?? '5.1.1');

    if (endpoint === 'get_game_config.php') {
      const signed = signDragonCityResponse(buildGameConfigPayload(version));
      addLog(req.method, req.path, queryStr, 200, `Signed game config (${version})`);
      return res.type('text/plain; charset=utf-8').send(signed);
    }

    if (endpoint === 'get_player_info.php') {
      const signed = signDragonCityResponse(buildPlayerInfoPayload(playerState));
      addLog(req.method, req.path, queryStr, 200, `Signed player info (Lv ${playerState.level})`);
      return res.type('text/plain; charset=utf-8').send(signed);
    }

    if (endpoint === 'packet.php') {
      const cmds = parseCommandsFromBody(req.body);
      let responses: Array<{ number: number; cmd: string; result: unknown }> = [];
      if (cmds.length > 0) {
        console.log('[SRV:packet.php]', JSON.stringify(cmds).slice(0, 400));
        const applied = applyPacketCommandsWithResults(playerState, cmds);
        playerState = applied.state;
        responses = applied.responses;
        savePlayerState(playerState);
      } else if (req.body && Object.keys(req.body).length > 0) {
        console.log('[SRV:packet.php:raw]', JSON.stringify(req.body).slice(0, 400));
      }
      const signed = signDragonCityResponse({
        result: 'ok',
        timestamp: Math.floor(Date.now() / 1000),
        response: responses,
      });
      const summary = cmds.length > 0
        ? cmds.map((c) => c.cmd ?? c.command ?? '?').join(', ')
        : '0 command(s)';
      addLog(req.method, req.path, queryStr, 200, `Processed: ${summary}`);
      return res.type('text/plain; charset=utf-8').send(signed);
    }

    if (endpoint === 'get_game_goals.php') {
      const activeGoals = buildActiveGoals(playerState);
      const signed = signDragonCityResponse({ result: 'ok', goals: activeGoals });
      addLog(req.method, req.path, queryStr, 200, `Active goals (${activeGoals.length})`);
      return res.type('text/plain; charset=utf-8').send(signed);
    }

    if (endpoint === 'get_minigame_config.php') {
      const signed = signDragonCityResponse({ result: 'ok', minigame: {} });
      addLog(req.method, req.path, queryStr, 200, 'Minigame stub');
      return res.type('text/plain; charset=utf-8').send(signed);
    }

    if (endpoint === 'get_pvp_isle.php' || endpoint === 'get_pvp_isle_info.php') {
      const signed = signDragonCityResponse({ result: 'ok', islands: [] });
      addLog(req.method, req.path, queryStr, 200, 'PvP isle stub');
      return res.type('text/plain; charset=utf-8').send(signed);
    }

    if (
      endpoint === 'track_game_status.php' ||
      endpoint === 'report_error_init.php' ||
      endpoint === 'sync_error_track.php'
    ) {
      const merged = { ...(req.query as Record<string, unknown>), ...(req.body as Record<string, unknown>) };
      const statusDetail = String(
        merged.status ?? merged.error ?? merged.msg ?? JSON.stringify(merged),
      );
      console.log(`[SRV:${endpoint}]`, statusDetail.slice(0, 240));
      addLog(req.method, req.path, queryStr, 200, statusDetail.slice(0, 120));
      return res.type('text/plain; charset=utf-8').send(signDragonCityResponse({ result: 'ok' }));
    }

    console.log(`[SRV:${endpoint}]`, queryStr);
    addLog(req.method, req.path, queryStr, 200, `Generic stub: ${endpoint}`);
    return res.type('text/plain; charset=utf-8').send(signDragonCityResponse({ result: 'ok' }));
  };

  app.all(/^(?:\/.*)?\/srv\/([^/]+)$/, (req, res, next) => {
    const endpoint = String((req.params as Record<string, string>)[0] ?? '');
    if (!endpoint.endsWith('.php')) {
      return next();
    }
    return handleSrv(req, res);
  });

  // Relative SWF asset fallback (/swf/assets/* and /swf/assets_old/* -> /dc-static/*)
  app.get(/^\/swf\/(assets(?:_old)?\/.*)$/, (req, res) => {
    const rel = String((req.params as Record<string, string>)[0] ?? '');
    res.redirect(307, `/dc-static/${rel}`);
  });

  const getStaticMimeType = (filePath: string): string | null => {
    const ext = path.extname(filePath).toLowerCase();
    switch (ext) {
      case '.swf':
        return 'application/x-shockwave-flash';
      case '.xml':
        return 'application/xml; charset=utf-8';
      case '.json':
        return 'application/json; charset=utf-8';
      case '.png':
        return 'image/png';
      case '.jpg':
      case '.jpeg':
        return 'image/jpeg';
      case '.gif':
        return 'image/gif';
      case '.mp3':
        return 'audio/mpeg';
      case '.atf':
        return 'application/octet-stream';
      case '.wasm':
        return 'application/wasm';
      case '.js':
        return 'application/javascript; charset=utf-8';
      default:
        return null;
    }
  };

  // Local cache + upstream S3 proxy for Dragon City static assets (fonts, xmls, graphics, SWFs)
  app.get(/^\/dc-static(?:-v2)?\/(.*)$/, async (req, res) => {
    const relPath = String((req.params as Record<string, string>)[0] ?? '').replace(/^\/+/, '');
    if (!relPath || relPath.includes('..')) {
      return res.status(400).send('Invalid asset path');
    }

    const mimeType = getStaticMimeType(relPath);
    const applyHeaders = (cacheControl = 'public, max-age=86400') => {
      if (mimeType) res.setHeader('Content-Type', mimeType);
      res.setHeader('Cache-Control', cacheControl);
    };

    // Transcode .atf requests using sibling .png -> RAW premultiplied ARGB so devices
    // without TEXTURE_COMPRESSION_BC (mobile Safari / WebGL) never panic on Bc3RgbaUnorm.
    if (relPath.toLowerCase().endsWith('.atf')) {
      const normalizedRel = relPath.startsWith('assets/assets/')
        ? relPath.replace(/^assets\/assets\//, 'assets/')
        : relPath.startsWith('assets_old/')
          ? relPath.replace(/^assets_old\//, 'assets/')
          : relPath.startsWith('assets/')
            ? relPath
            : `assets/${relPath}`;
      const pngRel = normalizedRel.replace(/\.atf$/i, '.png');
      const rawCache = path.join(RAW_TEX_CACHE_DIR, normalizedRel.replace(/\.atf$/i, '.raw'));

      if (fs.existsSync(rawCache) && fs.statSync(rawCache).isFile()) {
        res.setHeader('Content-Type', 'application/octet-stream');
        res.setHeader('Cache-Control', 'no-cache');
        addLog('GET', `/dc-static/${relPath}`, '', 200, 'RAW BGRA cache');
        return res.sendFile(rawCache);
      }

      try {
        const pngCached = path.join(STATIC_CACHE_DIR, pngRel);
        let pngBuf: Buffer | null = null;
        if (fs.existsSync(pngCached) && fs.statSync(pngCached).isFile()) {
          pngBuf = fs.readFileSync(pngCached);
        } else {
          const pngRes = await fetch(
            `https://dci-static-s1.socialpointgames.com/static/dragoncity/${pngRel}`,
          );
          if (pngRes.ok) {
            pngBuf = Buffer.from(await pngRes.arrayBuffer());
            fs.mkdirSync(path.dirname(pngCached), { recursive: true });
            fs.writeFileSync(pngCached, pngBuf);
          }
        }
        if (pngBuf) {
          const rawTex = convertPngToRawTexture(pngBuf);
          fs.mkdirSync(path.dirname(rawCache), { recursive: true });
          fs.writeFileSync(rawCache, rawTex);
          res.setHeader('Content-Type', 'application/octet-stream');
          res.setHeader('Cache-Control', 'no-cache');
          addLog('GET', `/dc-static/${relPath}`, '', 200, `PNG->RAW BGRA (${rawTex.length}B)`);
          return res.send(rawTex);
        }
      } catch (err) {
        console.warn(`[ATF->RAW] Fallback to original ATF for ${relPath}:`, err);
      }
    }

    // Check bundled archive first
    const bundled = path.resolve(
      __dirname,
      'assets/dragon-city/dci-static-s1.socialpointgames.com/static/dragoncity',
      relPath,
    );
    if (fs.existsSync(bundled) && fs.statSync(bundled).isFile()) {
      applyHeaders();
      addLog('GET', `/dc-static/${relPath}`, '', 200, 'Local archive');
      return res.sendFile(bundled);
    }

    // Check disk cache
    const cached = path.join(STATIC_CACHE_DIR, relPath);
    if (fs.existsSync(cached) && fs.statSync(cached).isFile()) {
      applyHeaders();
      addLog('GET', `/dc-static/${relPath}`, '', 200, 'Disk cache');
      return res.sendFile(cached);
    }

    // Fetch from live SocialPoint S3 CDN
    const tryPaths = [relPath];
    if (relPath.startsWith('assets/assets/')) {
      tryPaths.push(relPath.replace(/^assets\/assets\//, 'assets/'));
    } else if (relPath.startsWith('assets_old/')) {
      tryPaths.push(relPath.replace(/^assets_old\//, 'assets/'));
    } else if (!relPath.startsWith('assets/')) {
      tryPaths.push(`assets/${relPath}`);
    }

    try {
      let upstream: Response | null = null;
      for (const candidate of tryPaths) {
        const resCandidate = await fetch(
          `https://dci-static-s1.socialpointgames.com/static/dragoncity/${candidate}`,
        );
        if (resCandidate.ok) {
          upstream = resCandidate;
          break;
        }
        upstream = resCandidate;
      }
      if (!upstream || !upstream.ok) {
        const status = upstream ? upstream.status : 404;
        addLog('GET', `/dc-static/${relPath}`, '', status, 'Upstream CDN miss');
        return res.status(status).send('Asset not found');
      }
      const arrayBuf = await upstream.arrayBuffer();
      const buf = Buffer.from(arrayBuf);
      fs.mkdirSync(path.dirname(cached), { recursive: true });
      fs.writeFileSync(cached, buf);
      const ctype = mimeType ?? upstream.headers.get('content-type');
      if (ctype) res.setHeader('Content-Type', ctype);
      res.setHeader('Cache-Control', 'public, max-age=86400');
      addLog('GET', `/dc-static/${relPath}`, '', 200, `Cached CDN (${buf.length}B)`);
      return res.send(buf);
    } catch (err) {
      addLog('GET', `/dc-static/${relPath}`, '', 502, String(err));
      return res.status(502).send('Upstream error');
    }
  });

  app.get(/^\/sp-translations\/(.*)$/, async (req, res) => {
    const relPath = String((req.params as Record<string, string>)[0] ?? '').replace(/^\/+/, '');
    if (!relPath || relPath.includes('..')) {
      return res.status(400).send('Invalid path');
    }
    const cached = path.join(STATIC_CACHE_DIR, 'translations', relPath);
    const sendWithOverrides = (buf: Buffer, note: string) => {
      try {
        const parsed = JSON.parse(buf.toString('utf8')) as unknown;
        const patched = applyTranslationOverrides(parsed);
        res.setHeader('Content-Type', 'application/json; charset=utf-8');
        res.setHeader('Cache-Control', 'no-cache');
        addLog('GET', `/sp-translations/${relPath}`, '', 200, note);
        return res.send(JSON.stringify(patched));
      } catch {
        addLog('GET', `/sp-translations/${relPath}`, '', 200, note);
        return res.send(buf);
      }
    };
    if (fs.existsSync(cached) && fs.statSync(cached).isFile()) {
      return sendWithOverrides(fs.readFileSync(cached), 'Disk cache (+labels)');
    }
    const upstreamUrl = `https://sp-translations.socialpointgames.com/${relPath}`;
    try {
      const upstream = await fetch(upstreamUrl);
      if (!upstream.ok) {
        addLog('GET', `/sp-translations/${relPath}`, '', upstream.status, 'Translation miss');
        return res.status(200).json({});
      }
      const arrayBuf = await upstream.arrayBuffer();
      const buf = Buffer.from(arrayBuf);
      fs.mkdirSync(path.dirname(cached), { recursive: true });
      fs.writeFileSync(cached, buf);
      return sendWithOverrides(buf, `Cached translation (${buf.length}B +labels)`);
    } catch {
      addLog('GET', `/sp-translations/${relPath}`, '', 200, 'Translation fallback');
      return res.status(200).json({});
    }
  });

  app.all(/^(?:\/.*)?\/feature-info\/?.*$/, (req, res) => {
    const featureData = {
      battlegrounds: {
        config: {
          parameters: [],
          battlegrounds: [],
          tracks: [],
          nodes: [],
          key_sources: [],
        },
        userData: {
          track_progress: [],
          keys: [],
        },
      },
      pvpArenas: {
        config: {},
        userData: { offline_attacks: [] },
      },
    };
    addLog(req.method, req.path, '', 200, 'Feature info stub');
    res.type('text/plain; charset=utf-8').send(
      signDragonCityResponse({
        result: 'ok',
        features: {},
        featureData,
        ...featureData,
      }),
    );
  });

  app.all(/^\/sp-generic\/(.*)$/, (req, res) => {
    addLog(req.method, req.path, '', 200, 'Generic SP stub');
    res.type('text/plain; charset=utf-8').send(signDragonCityResponse({ result: 'ok' }));
  });

  app.all(/^(?:\/.*)?\/game\/track\/.*$/, (req, res) => {
    addLog(req.method, req.path, '', 200, 'Game track stub');
    res.type('text/plain; charset=utf-8').send(signDragonCityResponse({ result: 'ok' }));
  });

  if (process.env.NODE_ENV !== 'production') {
    const { createServer: createViteServer } = await import('vite');
    const vite = await createViteServer({
      server: { middlewareMode: true },
      appType: 'spa',
    });
    app.use(vite.middlewares);
  } else {
    const distDir = path.resolve(__dirname, 'dist');
    app.use(express.static(distDir));
    app.get(/^\/(?!api\/|srv\/|swf\/|dc-static\/|ruffle\/).*$/, (_req, res) => {
      res.sendFile(path.join(distDir, 'index.html'));
    });
  }

  app.listen(PORT, '0.0.0.0', () => {
    console.log(`Dragon City Archive server listening on http://localhost:${PORT}`);
  });
}

startServer().catch((err) => {
  console.error('Failed to start server:', err);
  process.exit(1);
});
