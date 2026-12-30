import test from 'node:test';
import assert from 'node:assert/strict';
import {
  EXPANSION_PRICES,
  STARTER_ITEMS,
  applyPacketCommands,
  applyTranslationOverrides,
  buildActiveGoals,
  buildFlashVars,
  buildGameConfigPayload,
  buildPlayerInfoPayload,
  compareVersionsDesc,
  createInitialPlayerState,
  parseSwfVersionMeta,
  signDragonCityResponse,
  verifyDragonCitySignature,
} from './dragonCityProtocol';

test('signDragonCityResponse produces valid hmac;json signature verifiable with RGhXbiy4xEeDnSNX1oBG', () => {
  const payload = { result: 'ok', version: '5.1.1', gold: 25000 };
  const signed = signDragonCityResponse(payload);
  const parts = signed.split(';');
  assert.equal(parts.length, 2);
  assert.equal(parts[0].length, 64);

  const check = verifyDragonCitySignature(signed);
  assert.equal(check.valid, true);
  assert.deepEqual(JSON.parse(check.json), payload);

  const tampered = signed.replace('25000', '99999');
  assert.equal(verifyDragonCitySignature(tampered).valid, false);
});

test('parseSwfVersionMeta classifies Stage3D vs DisplayList builds and sorts latest first', () => {
  const v511 = parseSwfVersionMeta('Base_sec_5.1.1.swf', 6922306);
  const v266 = parseSwfVersionMeta('Base_sec_2.6.6.swf', 10083120);
  const v073 = parseSwfVersionMeta('Base_sec_0.7.3.swf', 5489915);
  const invalid = parseSwfVersionMeta('readme.txt', 100);

  assert.equal(invalid, null);
  assert.ok(v511 && v266 && v073);
  assert.equal(v511.engine, 'Stage3D (Starling)');
  assert.equal(v511.isLatest, true);
  assert.equal(v266.engine, 'DisplayList (2D)');
  assert.equal(v073.engine, 'DisplayList (2D)');

  const sorted = [v073, v511, v266].sort(compareVersionsDesc);
  assert.deepEqual(
    sorted.map((item) => item.version),
    ['5.1.1', '2.6.6', '0.7.3'],
  );
});

test('buildFlashVars constructs local servicesBaseURL and staticUrl paths', () => {
  const vars = buildFlashVars({
    origin: 'http://localhost:3000/',
    version: '5.1.1',
    skipHash: false,
  });
  assert.equal(vars.urlServicesBase, 'http://localhost:3000/');
  assert.equal(vars.servicesBaseURL, 'http://localhost:3000/');
  assert.equal(vars.fb_sig_user, '100000000000001');
  assert.equal(vars.staticUrl, 'http://localhost:3000/dc-static-v2/assets/');
  assert.equal(vars.clientVersion, '5.1.1');
  assert.equal(vars.shortClientVersion, '5.1');
  assert.equal(vars.skiphash12341, undefined);
});

test('STARTER_ITEMS layout has zero bounding-box collisions', () => {
  const ITEM_SIZES: Record<number, number> = {
    1: 4, // Hatchery
    19: 4, // Breeding Mountain
    16: 3, // Farm L1
    17: 3, // Farm L2
    26: 4, // Terra Habitat
    28: 4, // Flame Habitat
    30: 4, // Sea Habitat
    34: 4, // Electric Habitat
    21: 3, // Deus Statue
    130: 3, // Dragonarium
    805: 2, // Royal Fountain deco
    736: 2, // Tree 3
    734: 1, // Bush 1
    735: 1, // Bush 2
    729: 2, // Stone 1
    737: 2, // Tree 4
    789: 2, // Deus Tree
    730: 2, // Stone 2
    731: 2, // Stone 3
    732: 2, // Stone 4
    733: 2, // Stone 5
    790: 2, // Deus Emerald Tree
  };

  assert.equal(STARTER_ITEMS.length, 24);

  for (let i = 0; i < STARTER_ITEMS.length; i++) {
    for (let j = i + 1; j < STARTER_ITEMS.length; j++) {
      const a = STARTER_ITEMS[i];
      const b = STARTER_ITEMS[j];
      const sizeA = ITEM_SIZES[a.item_id] ?? 2;
      const sizeB = ITEM_SIZES[b.item_id] ?? 2;

      const aLeft = a.x;
      const aRight = a.x + sizeA - 1;
      const aTop = a.y;
      const aBottom = a.y + sizeA - 1;

      const bLeft = b.x;
      const bRight = b.x + sizeB - 1;
      const bTop = b.y;
      const bBottom = b.y + sizeB - 1;

      const noOverlap = aRight < bLeft || aLeft > bRight || aBottom < bTop || aTop > bBottom;
      assert.ok(
        noOverlap,
        `Collision between item ${a.id} (type ${a.item_id} at [${a.x},${a.y}] sz ${sizeA}) and item ${b.id} (type ${b.item_id} at [${b.x},${b.y}] sz ${sizeB})`,
      );
    }
  }
});

test('applyPacketCommands handles upgrade, clean, expand, feed, farm grow/harvest, and goals', () => {
  const initial = createInitialPlayerState('player-1');

  // 1. Upgrade Hatchery (id: 1, item_id: 1 -> 55)
  const afterUpgrade = applyPacketCommands(initial, [{ cmd: 'upgrade', id: 1 }]);
  const upgradedHatchery = afterUpgrade.items.find((i) => i.id === 1);
  assert.equal(upgradedHatchery?.item_id, 55);
  assert.equal(upgradedHatchery?.level, 2);

  // 2. Clean obstacle (id: 12, tree)
  const afterClean = applyPacketCommands(afterUpgrade, [{ cmd: 'clean', id: 12 }]);
  assert.equal(afterClean.items.some((i) => i.id === 12), false);
  assert.ok(afterClean.gold > initial.gold);

  // 3. Grow food in Farm (id: 3, crop tier 1 -> 150 food, 250 gold cost)
  const afterGrow = applyPacketCommands(afterClean, [{ cmd: 'activate', id: 3, args: [3, 1] }], 1000);
  const grownFarm = afterGrow.items.find((i) => i.id === 3);
  assert.equal(grownFarm?.attrs?.cp, 1);
  assert.equal(grownFarm?.attrs?.al, 1);
  assert.equal(grownFarm?.collected_at, 1000);
  assert.equal(afterGrow.gold, afterClean.gold - 250);

  // 4. Harvest food from Farm (collect_farm)
  const afterHarvest = applyPacketCommands(afterGrow, [{ cmd: 'collect_farm', id: 3 }], 1400);
  assert.equal(afterHarvest.food, afterGrow.food + 150);
  assert.equal(afterHarvest.xp, afterGrow.xp + 100);

  // 5. Expand next locked square plot on Island 1 (plot 4)
  const afterExpand = applyPacketCommands(afterHarvest, [{ cmd: 'expand' }]);
  assert.ok(afterExpand.expansions.includes(4));
  assert.equal(afterExpand.gold, afterHarvest.gold - EXPANSION_PRICES[3].coins);

  // 6. Claim starter goal
  const afterGoal = applyPacketCommands(afterExpand, [{ cmd: 'claim_goal', id: 1 }]);
  assert.ok(afterGoal.completedGoals?.includes(1));
});

test('buildGameConfigPayload includes all 8 islands, valid goals, and complete upgrade chains', () => {
  const config = buildGameConfigPayload('5.1.1');
  const islands = (config.expansions_config as { islands: Array<{ id: number }> }).islands;
  assert.equal(islands.length, 8);
  assert.deepEqual(
    islands.map((i) => i.id),
    [1, 2, 3, 4, 5, 6, 7, 8],
  );

  const items = config.items as Array<{ id: number; upgrades_to: number }>;
  const itemMap = new Map(items.map((i) => [i.id, i]));

  // Verify Hatchery upgrade chain targets exist
  assert.equal(itemMap.get(1)?.upgrades_to, 55);
  assert.ok(itemMap.has(55));
  assert.equal(itemMap.get(55)?.upgrades_to, 56);
  assert.ok(itemMap.has(56));
  assert.equal(itemMap.get(56)?.upgrades_to, 57);
  assert.ok(itemMap.has(57));
  assert.equal(itemMap.get(57)?.upgrades_to, 288);
  assert.ok(itemMap.has(288));

  // Verify Farm upgrade chain targets exist
  assert.equal(itemMap.get(16)?.upgrades_to, 17);
  assert.ok(itemMap.has(17));
  assert.equal(itemMap.get(17)?.upgrades_to, 18);
  assert.ok(itemMap.has(18));

  // Verify Habitat upgrade chains exist
  assert.equal(itemMap.get(26)?.upgrades_to, 27);
  assert.ok(itemMap.has(27));
  assert.equal(itemMap.get(28)?.upgrades_to, 29);
  assert.ok(itemMap.has(29));

  // Verify goals exist
  const goals = config.goals as Array<{ id: number }>;
  assert.ok(goals.length >= 6);

  // Verify food farm 9-tier tables & expansion prices are populated
  const globals = config.globals as Record<string, { value: unknown[] }>;
  assert.equal(globals.COLLECT_VALUES.value.length, 9);
  assert.equal(globals.COLLECT_XP.value.length, 9);
  assert.equal(globals.COLLECT_MINUTES.value.length, 9);
  assert.equal(globals.COLLECT_PRICE.value.length, 9);
  const expansionPrices = config.expansion_prices as Array<{ coins: number; cash: number; neighbors: number }>;
  assert.equal(expansionPrices.length, 32);
  assert.ok(expansionPrices.every((p) => p.coins > 0 && p.cash > 0 && p.neighbors === 0));

  // Verify Electric Dragon uses real ID 1031 with verified asset name
  const electricDragon = (config.items as Array<{ id: number; name: string; img_name: string }>).find((i) => i.id === 1031);
  assert.ok(electricDragon);
  assert.equal(electricDragon.name, 'Electric Dragon');
  assert.equal(electricDragon.img_name, '1031_dragon_electric_b');

  // Verify decorations exist across multiple levels with group_type DECO
  const decos = (config.items as Array<{ group_type: string; min_level: number }>).filter((i) => i.group_type === 'DECO');
  assert.ok(decos.length >= 15);
  assert.ok(new Set(decos.map((d) => d.min_level)).size >= 5);

  // Verify translation override replaces stale/missing decoration names
  const patchedTrans = applyTranslationOverrides([{ tid_building_805_name: 'Rock' }]) as Array<Record<string, string>>;
  const flatTrans = Object.assign({}, ...patchedTrans);
  assert.equal(flatTrans.tid_building_801_name, 'Garden Bush');
  assert.equal(flatTrans.tid_building_805_name, 'Royal Fountain');

  // Active goals helper
  const state = createInitialPlayerState();
  const active = buildActiveGoals(state);
  assert.ok(active.length >= 5);
});

test('buildPlayerInfoPayload serializes full tuples with live dragons', () => {
  const state = createInitialPlayerState();
  const payload = buildPlayerInfoPayload(state);
  const mapObj = payload.map as { items: Record<string, unknown[]>; ownedDragons: unknown[] };

  assert.ok(mapObj.items['1']);
  assert.ok(Array.isArray(mapObj.items['1']));
  assert.equal(mapObj.items['1'].length, 8); // [item_id, x, y, orientation, collected_at, units, attrs, level]

  assert.ok(mapObj.ownedDragons.length >= 4);
});
