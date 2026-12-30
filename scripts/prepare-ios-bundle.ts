import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  applyTranslationOverrides,
  buildGameConfigPayload,
  buildPlayerInfoPayload,
  compareVersionsDesc,
  createInitialPlayerState,
  parseSwfVersionMeta,
  type SwfVersionMeta,
} from '../src/game/dragonCityProtocol.ts';
import {
  convertPngToRawTexture,
  patchDragonCity511Swf,
} from '../src/game/swfTexturePatch.ts';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const ROOT = path.resolve(__dirname, '..');

const DIST_DIR = path.join(ROOT, 'dist');
const RUFFLE_SRC = path.join(ROOT, 'node_modules/@ruffle-rs/ruffle');
const FLASH_DIR = path.join(
  ROOT,
  'assets/dragon-city/dci-static-s1.socialpointgames.com/static/dragoncity/flash',
);
const STATIC_CACHE_DIR = path.join(ROOT, '.cache/dc-static');
const RAW_TEX_CACHE_DIR = path.join(ROOT, '.cache/dc-static-raw');
const WEBAPP_DIR = path.join(ROOT, 'ios/DragonCityRunner/WebApp');

const CDN_BASE = 'https://dci-static-s1.socialpointgames.com/static/dragoncity/';
const TRANSLATIONS_BASE = 'https://sp-translations.socialpointgames.com/';

const STARTER_RAW_TEXTURES = [
  'assets/images/starling/parallax-bgd1.atf',
  'assets/images/starling/parallax-bgd2.atf',
  'assets/images/starling/tiled_islands_a_01.atf',
  'assets/images/starling/tiled_islands_a_02.atf',
  'assets/images/starling/tiled_islands_a_03.atf',
  'assets/images/starling/tiled_islands_b_01.atf',
  'assets/images/starling/tiled_islands_b_02.atf',
  'assets/spritesheets/buildings/0001_incubator/0001_incubator_ss0.atf',
  'assets/spritesheets/buildings/0016_farm_1/0016_farm_1_ss0.atf',
  'assets/spritesheets/buildings/0017_farm_2/0017_farm_2_ss0.atf',
  'assets/spritesheets/buildings/0019_breeding_cave/0019_breeding_cave_ss0.atf',
  'assets/spritesheets/buildings/0021_deus_statue/0021_deus_statue_ss0.atf',
  'assets/spritesheets/buildings/0026_habitat_earth_1/0026_habitat_earth_1_ss0.atf',
  'assets/spritesheets/buildings/0027_habitat_earth_2/0027_habitat_earth_2_ss0.atf',
  'assets/spritesheets/buildings/0028_habitat_fire_a_1/0028_habitat_fire_a_1_ss0.atf',
  'assets/spritesheets/buildings/0029_habitat_fire_a_2/0029_habitat_fire_a_2_ss0.atf',
  'assets/spritesheets/buildings/0030_habitat_water_a_1/0030_habitat_water_a_1_ss0.atf',
  'assets/spritesheets/buildings/0031_habitat_water_b_2/0031_habitat_water_b_2_ss0.atf',
  'assets/spritesheets/buildings/0034_habitat_electric_a_1/0034_habitat_electric_a_1_ss0.atf',
  'assets/spritesheets/buildings/0035_habitat_electric_b_2/0035_habitat_electric_b_2_ss0.atf',
  'assets/spritesheets/buildings/0059_fountain/0059_fountain_ss0.atf',
  'assets/spritesheets/buildings/0130_dragonarium/0130_dragonarium_ss0.atf',
  'assets/spritesheets/buildings/0729_stone1reskinart_building/0729_stone1reskinart_building_ss0.atf',
  'assets/spritesheets/buildings/0730_stone2reskinart_building/0730_stone2reskinart_building_ss0.atf',
  'assets/spritesheets/buildings/0731_stone3reskinart_building/0731_stone3reskinart_building_ss0.atf',
  'assets/spritesheets/buildings/0732_stone4reskinart_building/0732_stone4reskinart_building_ss0.atf',
  'assets/spritesheets/buildings/0733_stone5reskinart_building/0733_stone5reskinart_building_ss0.atf',
  'assets/spritesheets/buildings/0734_treebush1reskinart_building/0734_treebush1reskinart_building_ss0.atf',
  'assets/spritesheets/buildings/0735_treebush2reskinart_building/0735_treebush2reskinart_building_ss0.atf',
  'assets/spritesheets/buildings/0736_tree3reskinart_building/0736_tree3reskinart_building_ss0.atf',
  'assets/spritesheets/buildings/0737_tree4reskinart_building/0737_tree4reskinart_building_ss0.atf',
  'assets/spritesheets/buildings/0789_treedeus1reskinart_building/0789_treedeus1reskinart_building_ss0.atf',
  'assets/spritesheets/buildings/0790_treedeus2reskinart_building/0790_treedeus2reskinart_building_ss0.atf',
];

const STARTER_STATIC_FILES = [
  'assets/images/starling/parallax-bgd1.xml',
  'assets/images/starling/parallax-bgd2.xml',
  'assets/images/starling/tiled_islands_a_01.xml',
  'assets/images/starling/tiled_islands_a_02.xml',
  'assets/images/starling/tiled_islands_a_03.xml',
  'assets/images/starling/tiled_islands_b_01.xml',
  'assets/images/starling/tiled_islands_b_02.xml',
  'assets/spritesheets/buildings/0001_incubator/0001_incubator_ss0.xml',
  'assets/spritesheets/buildings/0016_farm_1/0016_farm_1_ss0.xml',
  'assets/spritesheets/buildings/0017_farm_2/0017_farm_2_ss0.xml',
  'assets/spritesheets/buildings/0019_breeding_cave/0019_breeding_cave_ss0.xml',
  'assets/spritesheets/buildings/0021_deus_statue/0021_deus_statue_ss0.xml',
  'assets/spritesheets/buildings/0026_habitat_earth_1/0026_habitat_earth_1_ss0.xml',
  'assets/spritesheets/buildings/0027_habitat_earth_2/0027_habitat_earth_2_ss0.xml',
  'assets/spritesheets/buildings/0028_habitat_fire_a_1/0028_habitat_fire_a_1_ss0.xml',
  'assets/spritesheets/buildings/0029_habitat_fire_a_2/0029_habitat_fire_a_2_ss0.xml',
  'assets/spritesheets/buildings/0030_habitat_water_a_1/0030_habitat_water_a_1_ss0.xml',
  'assets/spritesheets/buildings/0031_habitat_water_b_2/0031_habitat_water_b_2_ss0.xml',
  'assets/spritesheets/buildings/0034_habitat_electric_a_1/0034_habitat_electric_a_1_ss0.xml',
  'assets/spritesheets/buildings/0035_habitat_electric_b_2/0035_habitat_electric_b_2_ss0.xml',
  'assets/spritesheets/buildings/0059_fountain/0059_fountain_ss0.xml',
  'assets/spritesheets/buildings/0130_dragonarium/0130_dragonarium_ss0.xml',
  'assets/spritesheets/buildings/0729_stone1reskinart_building/0729_stone1reskinart_building_ss0.xml',
  'assets/spritesheets/buildings/0730_stone2reskinart_building/0730_stone2reskinart_building_ss0.xml',
  'assets/spritesheets/buildings/0731_stone3reskinart_building/0731_stone3reskinart_building_ss0.xml',
  'assets/spritesheets/buildings/0732_stone4reskinart_building/0732_stone4reskinart_building_ss0.xml',
  'assets/spritesheets/buildings/0733_stone5reskinart_building/0733_stone5reskinart_building_ss0.xml',
  'assets/spritesheets/buildings/0734_treebush1reskinart_building/0734_treebush1reskinart_building_ss0.xml',
  'assets/spritesheets/buildings/0735_treebush2reskinart_building/0735_treebush2reskinart_building_ss0.xml',
  'assets/spritesheets/buildings/0736_tree3reskinart_building/0736_tree3reskinart_building_ss0.xml',
  'assets/spritesheets/buildings/0737_tree4reskinart_building/0737_tree4reskinart_building_ss0.xml',
  'assets/spritesheets/buildings/0789_treedeus1reskinart_building/0789_treedeus1reskinart_building_ss0.xml',
  'assets/spritesheets/buildings/0790_treedeus2reskinart_building/0790_treedeus2reskinart_building_ss0.xml',
  'assets/fonts/en_CurseCasual3.swf',
  'assets/fonts/en_ArialRoundedBold.swf',
  'assets/sprites/islands/island_1_f.swf',
  'assets/sprites/islands/island_2_f.swf',
  'assets/images/en/bg_gui.png',
  'assets/images/en/bg_gui_recuadroinfo.png',
  'assets/images/en/bg_store.png',
  'assets/images/en/friend_btn.png',
  'assets/sounds/MAIN2.mp3',
];

const STARTER_TRANSLATIONS = [
  'deploy/dc/canvas/prod/dc_canvas_en_prod_wetd46pWuR8J5CmS.json',
];

async function fetchOrReadCache(cacheFile: string, url: string): Promise<Buffer | null> {
  if (fs.existsSync(cacheFile) && fs.statSync(cacheFile).isFile()) {
    return fs.readFileSync(cacheFile);
  }
  try {
    const res = await fetch(url);
    if (!res.ok) {
      console.warn(`[prepare-ios] HTTP ${res.status} for ${url}`);
      return null;
    }
    const buf = Buffer.from(await res.arrayBuffer());
    fs.mkdirSync(path.dirname(cacheFile), { recursive: true });
    fs.writeFileSync(cacheFile, buf);
    return buf;
  } catch (err) {
    console.warn(`[prepare-ios] Fetch failed for ${url}:`, err);
    return null;
  }
}

function listVersions(): SwfVersionMeta[] {
  if (!fs.existsSync(FLASH_DIR)) return [];
  const out: SwfVersionMeta[] = [];
  for (const file of fs.readdirSync(FLASH_DIR)) {
    const full = path.join(FLASH_DIR, file);
    if (!fs.statSync(full).isFile()) continue;
    const meta = parseSwfVersionMeta(file, fs.statSync(full).size);
    if (meta) out.push(meta);
  }
  return out.sort(compareVersionsDesc);
}

async function main() {
  if (!fs.existsSync(path.join(DIST_DIR, 'index.html'))) {
    throw new Error('dist/index.html not found. Run "npm run build" first.');
  }
  if (!fs.existsSync(path.join(RUFFLE_SRC, 'ruffle.js'))) {
    throw new Error('node_modules/@ruffle-rs/ruffle/ruffle.js not found.');
  }

  fs.rmSync(WEBAPP_DIR, { recursive: true, force: true });
  fs.mkdirSync(WEBAPP_DIR, { recursive: true });

  // 1. Copy compiled web app (dist/)
  const webDistOut = path.join(WEBAPP_DIR, 'dist');
  fs.cpSync(DIST_DIR, webDistOut, { recursive: true });
  console.log('[prepare-ios] Copied dist/');

  // 2. Copy Ruffle JS + WASM runtime (skip source maps & docs)
  const ruffleOut = path.join(WEBAPP_DIR, 'ruffle');
  fs.mkdirSync(ruffleOut, { recursive: true });
  for (const entry of fs.readdirSync(RUFFLE_SRC)) {
    if (entry.endsWith('.js') || entry.endsWith('.wasm')) {
      fs.copyFileSync(path.join(RUFFLE_SRC, entry), path.join(ruffleOut, entry));
    }
  }
  console.log('[prepare-ios] Copied Ruffle runtime JS + WASM');

  // 3. Patch Base_sec_5.1.1.swf (with embedded map1V6 RAW BGRA texture) into WebApp/swf/
  const swfOutDir = path.join(WEBAPP_DIR, 'swf');
  fs.mkdirSync(swfOutDir, { recursive: true });
  const base511Path = path.join(FLASH_DIR, 'Base_sec_5.1.1.swf');
  if (!fs.existsSync(base511Path)) {
    throw new Error(`Missing ${base511Path}`);
  }

  const map1RawCache = path.join(RAW_TEX_CACHE_DIR, 'assets/images/starling/map1V6.raw');
  let map1Raw: Buffer | undefined;
  if (fs.existsSync(map1RawCache) && fs.statSync(map1RawCache).isFile()) {
    map1Raw = fs.readFileSync(map1RawCache);
  } else {
    const map1Png = await fetchOrReadCache(
      path.join(STATIC_CACHE_DIR, 'assets/images/starling/map1V6.png'),
      `${CDN_BASE}assets/images/starling/map1V6.png`,
    );
    if (map1Png) {
      map1Raw = convertPngToRawTexture(map1Png);
      fs.mkdirSync(path.dirname(map1RawCache), { recursive: true });
      fs.writeFileSync(map1RawCache, map1Raw);
    }
  }

  const patchedSwf = patchDragonCity511Swf(fs.readFileSync(base511Path), map1Raw);
  fs.writeFileSync(path.join(swfOutDir, 'Base_sec_5.1.1.swf'), patchedSwf);
  console.log(
    `[prepare-ios] Wrote patched Base_sec_5.1.1.swf (${patchedSwf.length}B, embeddedMap1=${Boolean(map1Raw)})`,
  );

  // 4. Write protocol data snapshots generated directly from dragonCityProtocol.ts
  const dataOutDir = path.join(WEBAPP_DIR, 'data');
  fs.mkdirSync(dataOutDir, { recursive: true });
  const initialState = createInitialPlayerState();
  const gameConfig511 = buildGameConfigPayload('5.1.1');
  const playerInfoTemplate = buildPlayerInfoPayload(initialState);
  const versions = listVersions();

  fs.writeFileSync(path.join(dataOutDir, 'versions.json'), JSON.stringify({ versions }));
  fs.writeFileSync(path.join(dataOutDir, 'initial_player_state.json'), JSON.stringify(initialState));
  fs.writeFileSync(path.join(dataOutDir, 'game_config_5.1.1.json'), JSON.stringify(gameConfig511));
  fs.writeFileSync(path.join(dataOutDir, 'player_info_template.json'), JSON.stringify(playerInfoTemplate));
  fs.writeFileSync(path.join(dataOutDir, 'game_goals.json'), JSON.stringify({ result: 'ok', goals: gameConfig511.goals }));
  fs.writeFileSync(
    path.join(dataOutDir, 'feature_info.json'),
    JSON.stringify({
      result: 'ok',
      features: {},
      featureData: {
        battlegrounds: {
          config: { parameters: [], battlegrounds: [], tracks: [], nodes: [], key_sources: [] },
          userData: { track_progress: [], keys: [] },
        },
        pvpArenas: {
          config: {},
          userData: { offline_attacks: [] },
        },
      },
      battlegrounds: {
        config: { parameters: [], battlegrounds: [], tracks: [], nodes: [], key_sources: [] },
        userData: { track_progress: [], keys: [] },
      },
      pvpArenas: {
        config: {},
        userData: { offline_attacks: [] },
      },
    }),
  );
  console.log('[prepare-ios] Generated protocol data JSON payloads');

  // 5. Bundle starter Starling/building RAW BGRA textures + XML/fonts/sounds for fast boot
  const dcStaticOut = path.join(WEBAPP_DIR, 'dc-static');
  for (const atfRel of STARTER_RAW_TEXTURES) {
    const rawRel = atfRel.replace(/\.atf$/i, '.raw');
    const rawCache = path.join(RAW_TEX_CACHE_DIR, rawRel);
    let rawBuf: Buffer | null = null;
    if (fs.existsSync(rawCache) && fs.statSync(rawCache).isFile()) {
      rawBuf = fs.readFileSync(rawCache);
    } else {
      const pngRel = atfRel.replace(/\.atf$/i, '.png');
      const pngBuf = await fetchOrReadCache(
        path.join(STATIC_CACHE_DIR, pngRel),
        `${CDN_BASE}${pngRel}`,
      );
      if (pngBuf) {
        rawBuf = convertPngToRawTexture(pngBuf);
        fs.mkdirSync(path.dirname(rawCache), { recursive: true });
        fs.writeFileSync(rawCache, rawBuf);
      }
    }
    if (rawBuf) {
      const outPath = path.join(dcStaticOut, rawRel);
      fs.mkdirSync(path.dirname(outPath), { recursive: true });
      fs.writeFileSync(outPath, rawBuf);
    }
  }

  for (const rel of STARTER_STATIC_FILES) {
    const buf = await fetchOrReadCache(path.join(STATIC_CACHE_DIR, rel), `${CDN_BASE}${rel}`);
    if (buf) {
      const outPath = path.join(dcStaticOut, rel);
      fs.mkdirSync(path.dirname(outPath), { recursive: true });
      fs.writeFileSync(outPath, buf);
    }
  }

  for (const rel of STARTER_TRANSLATIONS) {
    const buf = await fetchOrReadCache(
      path.join(STATIC_CACHE_DIR, 'translations', rel),
      `${TRANSLATIONS_BASE}${rel}`,
    );
    if (buf) {
      const outPath = path.join(dcStaticOut, 'translations', rel);
      fs.mkdirSync(path.dirname(outPath), { recursive: true });
      try {
        const parsed = JSON.parse(buf.toString('utf8')) as unknown;
        const patched = applyTranslationOverrides(parsed);
        fs.writeFileSync(outPath, JSON.stringify(patched));
      } catch {
        fs.writeFileSync(outPath, buf);
      }
    }
  }

  console.log('[prepare-ios] Bundled starter static assets & RAW BGRA textures into WebApp/');
}

main().catch((err) => {
  console.error('[prepare-ios] Failed:', err);
  process.exit(1);
});
