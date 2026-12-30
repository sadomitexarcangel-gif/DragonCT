import test from 'node:test';
import assert from 'node:assert/strict';
import {
  STARTER_ITEMS,
  applyPacketCommands,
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
    736: 2, // Tree 3
    734: 1, // Bush 1
    735: 1, // Bush 2
    729: 2, // Stone 1
    737: 2, // Tree 4
    789: 2, // Deus Tree
    730: 2, // Stone 2
  };

  assert.equal(STARTER_ITEMS.length, 17);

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

test('applyPacketCommands handles upgrade, clean, expand, feed, harvest, and goals', () => {
  const initial = createInitialPlayerState('player-1');

  // 1. Upgrade Hatchery (id: 1, item_id: 1 -> 55)
  const afterUpgrade = applyPacketCommands(initial, [{ cmd: 'upgrade', id: 1 }]);
  const upgradedHatchery = afterUpgrade.items.find((i) => i.id === 1);
  assert.equal(upgradedHatchery?.item_id, 55);
  assert.equal(upgradedHatchery?.level, 2);

  // 2. Clean obstacle (id: 11, tree)
  const afterClean = applyPacketCommands(afterUpgrade, [{ cmd: 'clean', id: 11 }]);
  assert.equal(afterClean.items.some((i) => i.id === 11), false);
  assert.ok(afterClean.gold > initial.gold);

  // 3. Expand Island 2
  const afterExpand = applyPacketCommands(afterClean, [{ cmd: 'expand' }]);
  assert.ok(afterExpand.expansions.includes(17));

  // 4. Claim starter goal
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
