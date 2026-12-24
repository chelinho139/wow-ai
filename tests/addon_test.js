// Runs the real addon Lua (Codec.lua + WoWAI.lua) in a Lua VM with a stub
// WoW API (wow_stub.lua) and drives it through a session: login, hello, a sent
// message read back off the pixel strip, a reply delivered through a slot, the
// bridge's default folder and agent, a chat that picks another agent, a
// permission denial with Allow, and a restore.
'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const path = require('path');
const fengari = require('fengari');
const { lua, lauxlib, lualib, to_luastring, to_jsstring } = fengari;

const ADDON = path.join(__dirname, '..', 'addon', 'WoWAI');
const CELLS_PER_ROW = 200;

function newVM() {
  const L = lauxlib.luaL_newstate();
  lualib.luaL_openlibs(L);
  const run = (code, arg) => {
    if (lauxlib.luaL_loadstring(L, to_luastring(code)) !== lua.LUA_OK) throw new Error('Lua load: ' + to_jsstring(lua.lua_tostring(L, -1)));
    let nargs = 0;
    if (arg !== undefined) { lua.lua_pushstring(L, to_luastring(arg)); nargs = 1; }
    if (lua.lua_pcall(L, nargs, 0, 0) !== lua.LUA_OK) throw new Error('Lua error: ' + to_jsstring(lua.lua_tostring(L, -1)));
  };
  // Evaluate an expression and bring it back as a string (or nil).
  const evaluate = (expr) => {
    run(`local v = (${expr}); if v == nil then RESULT = nil else RESULT = tostring(v) end`);
    lua.lua_getglobal(L, to_luastring('RESULT'));
    const isNil = lua.lua_isnil(L, -1);
    const s = isNil ? null : to_jsstring(lua.lua_tolstring(L, -1));
    lua.lua_pop(L, 1);
    return s;
  };
  const num = (expr) => Number(evaluate(expr));
  run(fs.readFileSync(path.join(__dirname, 'wow_stub.lua'), 'utf8'));
  for (const f of ['Codec.lua', 'Inbox.lua', 'Skin.lua', 'WoWAI.lua']) run(fs.readFileSync(path.join(ADDON, f), 'utf8'), 'WoWAI');
  return { run, evaluate, num };
}

// Read the strip the addon drew, exactly like capture.ps1: 3 bits per cell,
// [C7 1A] [id] [len] [payload] [fletcher]. Returns { id, text } or null.
function decodeStrip(vm) {
  if (vm.evaluate('WoWAIStrip and WoWAIStrip.shown') !== 'true') return null;
  vm.run(`
    local parts = {}
    for _, t in ipairs(WoWAIStrip.textures) do
      if t.shown and t.color then
        local c, r = math.floor(t.x / 4), math.floor(-t.y / 4)
        local v = (t.color[1] >= 0.5 and 4 or 0) + (t.color[2] >= 0.5 and 2 or 0) + (t.color[3] >= 0.5 and 1 or 0)
        parts[#parts + 1] = (r * ${CELLS_PER_ROW} + c) .. ":" .. v
      end
    end
    RESULT = table.concat(parts, ",")`);
  const cells = [];
  for (const p of vm.evaluate('RESULT').split(',')) { const [i, v] = p.split(':').map(Number); cells[i] = v; }
  const bytes = [];
  let acc = 0, nbits = 0;
  for (let i = 0; i < cells.length; i++) {
    acc = (acc << 3) | (cells[i] || 0); nbits += 3;
    while (nbits >= 8) { bytes.push((acc >> (nbits - 8)) & 0xff); nbits -= 8; acc &= (1 << nbits) - 1; }
  }
  assert.equal(bytes[0], 0xc7); assert.equal(bytes[1], 0x1a);
  const id = bytes[2] * 256 + bytes[3];
  const len = bytes[4] * 256 + bytes[5];
  let s1 = 0, s2 = 0;
  for (let k = 2; k < 6 + len; k++) { s1 = (s1 + bytes[k]) % 255; s2 = (s2 + s1) % 255; }
  assert.equal(bytes[6 + len], s1, 'fletcher s1'); assert.equal(bytes[7 + len], s2, 'fletcher s2');
  return { id, text: Buffer.from(bytes.slice(6, 6 + len)).toString('utf8') };
}

function stripRecords(vm) {
  const frame = decodeStrip(vm);
  if (!frame) return [];
  return frame.text.split('\x1E').map(r => {
    const p = r.split('\x1F');
    const withCtx = p[4].split(';').includes('c'); // a "c" flag means field 7 is the game context
    const rec = { session: p[0], chat: p[1], id: Number(p[2]), cwd: p[3], flags: p[4], name: p[5], text: p.slice(withCtx ? 7 : 6).join('\x1F') };
    if (withCtx) rec.ctx = p[6];
    return rec;
  });
}

// Make the next LoadAddOn deliver this slot data (a Lua table literal body).
function nextSlot(vm, luaBody) {
  vm.run(`STUB.onLoadAddOn = function(name) WoWAI_SlotData = ${luaBody} end`);
}

function login(vm) {
  vm.run('STUB.FireEvent("ADDON_LOADED", "WoWAI")');
  vm.run('STUB.FireEvent("PLAYER_LOGIN")');
}

// Let the bridge answer the login hello: its slot carries a fresh clock, which is
// what makes the addon consider itself connected (Send is gated on that).
function connect(vm) {
  vm.run('STUB.RunTimers()'); // C_Timer.After(3, SayHello)
  nextSlot(vm, '{ now = time(), cwd = "", replies = {} }');
  vm.run('STUB.now = STUB.now + 6; STUB.Tick()'); // hello poll 5 s later
  assert.equal(vm.evaluate('WoWAI.IsConnected()'), 'true', 'connected after the hello slot');
}

test('addon loads, builds its UI and creates a first chat', () => {
  const vm = newVM();
  login(vm);
  assert.equal(vm.num('#WoWAIDB.chats'), 1);
  assert.equal(vm.evaluate('WoWAIDB.chats[1].name'), 'Chat 1');
  assert.equal(vm.evaluate('WoWAIFrame ~= nil'), 'true');
  assert.equal(vm.evaluate('WoWAIMini ~= nil'), 'true');
  assert.equal(vm.num('#STUB.tickers'), 1);
  assert.equal(vm.evaluate('SlashCmdList.WOWAI ~= nil'), 'true');
  assert.deepEqual([1, 2, 3, 4, 5].map(i => vm.evaluate('SLASH_WOWAI' + i)), ['/wow-ai', '/wowai', '/wow-claude', '/ai', '/ask'], 'the old command name and the short forms are aliases');
  assert.equal(vm.evaluate('SlashCmdList.WOWAIASK'), null, '/ai is an alias of the one command, not a handler of its own');
});

test('hello goes out on the strip after login', () => {
  const vm = newVM();
  login(vm);
  vm.run('STUB.RunTimers()'); // C_Timer.After(3, SayHello)
  const recs = stripRecords(vm);
  assert.equal(recs.length, 1);
  assert.equal(recs[0].flags, 'h;c', 'a hello always carries the game context');
  assert.equal(recs[0].text, '');
  assert.equal(recs[0].session, vm.evaluate('WoWAIDB.session'));
});

test('trait talents (the Forever talent tree) replace the classic talent tabs in the context', () => {
  const vm = newVM();
  login(vm);
  vm.run(`
    local nodes = {
      [11] = { ranksPurchased = 3, activeRank = 3, maxRanks = 5, posX = 2, posY = 1, groupIDs = { 2 }, activeEntry = { entryID = 111 } },
      [10] = { ranksPurchased = 5, activeRank = 5, maxRanks = 5, posX = 1, posY = 1, groupIDs = { 2 }, activeEntry = { entryID = 110 } },
      [12] = { ranksPurchased = 1, activeRank = 1, maxRanks = 1, posX = 1, posY = 0, groupIDs = { 1 }, activeEntry = { entryID = 112 } },
      [13] = { ranksPurchased = 0, activeRank = 0, maxRanks = 3, posX = 1, posY = 2, groupIDs = { 2 } },
      [14] = { ranksPurchased = 0, activeRank = 1, maxRanks = 1, posX = 0, posY = 0, groupIDs = { 1 }, activeEntry = { entryID = 114 } },
    }
    local spells = { [110] = "Improved Frostbolt", [112] = "Arcane Subtlety", [114] = "Granted" }
    C_ClassTalents = { GetActiveConfigID = function() return 7 end }
    C_Traits = {
      GetConfigInfo = function(id) return { ID = id, treeIDs = { 50 } } end,
      GetGroupDisplayInfoByTreeID = function() return {
        { groupID = 2, displayName = "Frost", orderIndex = 2 },
        { groupID = 1, displayName = "Arcane", orderIndex = 0 },
        { groupID = 3, displayName = "Fire", orderIndex = 1 },
      } end,
      GetTreeNodes = function() return { 10, 11, 12, 13, 14 } end,
      GetNodeInfo = function(configID, nodeID) return nodes[nodeID] end,
      GetEntryInfo = function(configID, entryID) return { definitionID = entryID + 1000 } end,
      GetDefinitionInfo = function(defID) if defID == 1111 then return { overrideName = "Ice Shards" } end return { spellID = defID - 1000 } end,
    }
    C_Spell = { GetSpellName = function(id) return spells[id] end }`);
  assert.equal(vm.evaluate('WoWAI.TraitTalents()'),
    'Arcane 1 (Arcane Subtlety 1/1) / Fire 0 / Frost 8 (Improved Frostbolt 5/5, Ice Shards 3/5)',
    'trees in their order, points bought (granted ranks are not points), talents top to bottom');
  assert.ok(vm.evaluate('WoWAI.GameContext()').includes('\nTalents: Arcane 1 (Arcane Subtlety 1/1) / Fire 0 / Frost 8 '));
  vm.run('C_Traits.GetConfigInfo = function() end');
  assert.equal(vm.evaluate('WoWAI.TraitTalents()'), null, 'no config: the classic tabs are used');
  assert.ok(vm.evaluate('WoWAI.GameContext()').includes('\nTalents: Beast Mastery 10 / Marksmanship 5 / Survival 0\n'));
});

test('an empty realm name (the Forever client) leaves "on <realm>" out of the character line', () => {
  const vm = newVM();
  login(vm);
  vm.run('GetRealmName = function() return "" end');
  assert.ok(vm.evaluate('WoWAI.GameContext()').includes('\nCharacter: Testchar, level 23 '));
});

test('outbound records replace field separators inside user text', () => {
  const vm = newVM();
  login(vm);
  connect(vm);
  vm.run('WoWAI.Send("wire" .. string.char(30, 31) .. "safe")');
  const rec = stripRecords(vm).find(r => r.text === 'wire  safe');
  assert.ok(rec, 'the record keeps the full message as one wire field');
});

test('the game context describes the character and rides on the hello, then only when it changes or is turned off', () => {
  const vm = newVM();
  login(vm);
  vm.run('STUB.RunTimers()');
  const hello = stripRecords(vm)[0];
  assert.deepEqual(hello.ctx.split('\n'), [
    'Game: World of Warcraft: Forever (client 1.60.1.69913, interface 16001)',
    'Character: Testchar on Test Realm, level 23 Night Elf Hunter (Alliance), guild <Test Guild>',
    'Location: Duskwood - Darkshire',
    'Position: 45.2, 67.8 (map 1431)',
    'Money: 1g 23s 45c; XP: 1234/5000',
    'Talents: Beast Mastery 10 / Marksmanship 5 / Survival 0',
    'Professions: Skinning 75/75, First Aid 40/75',
  ]);
  // The bridge answers the hello: the context is now known to be on its side.
  nextSlot(vm, '{ now = time(), cwd = "", replies = {} }');
  vm.run('STUB.now = STUB.now + 6; STUB.Tick()');
  assert.equal(vm.evaluate('WoWAI.IsConnected()'), 'true');
  vm.run('WoWAI.Send("hello world")');
  let rec = stripRecords(vm).find(r => r.text === 'hello world');
  assert.equal(rec.flags, '', 'unchanged context is not repeated');
  assert.equal(rec.ctx, undefined);
  assert.equal(vm.evaluate('WoWAIDB.outbox.ctx'), null);
  // Moving to another zone changes it, so the next message (from another chat,
  // the first one is still waiting) carries the new version.
  vm.run('STUB.zone = "Elwynn Forest"; STUB.subzone = ""; STUB.posX = 0.1; WoWAI.NewChat("Second"); WoWAI.Send("where am I")');
  rec = stripRecords(vm).find(r => r.text === 'where am I');
  assert.equal(rec.flags, 'c');
  assert.ok(rec.ctx.includes('Location: Elwynn Forest\n'), rec.ctx);
  assert.ok(rec.ctx.includes('Position: 10.0, 67.8 on Duskwood (map 1431)'), 'the map name shows when it differs from the zone');
  assert.equal(Buffer.from(vm.evaluate('WoWAIDB.outbox.ctx'), 'hex').toString('utf8'), rec.ctx, 'the reload path carries it too');
  // Turning it off sends an empty context at once (a hello), so the bridge drops what it had.
  vm.run('SlashCmdList.WOWAI("context off")');
  assert.equal(vm.evaluate('WoWAIDB.settings.context'), 'false');
  const off = stripRecords(vm).filter(r => r.flags === 'h;c');
  assert.equal(off.length, 1);
  assert.equal(off[0].ctx, '');
  assert.ok(vm.evaluate('WoWAIDB.chats[2].history[#WoWAIDB.chats[2].history].text').includes('Game context is OFF'));
  // Back on: another hello, with the context again.
  vm.run('SlashCmdList.WOWAI("context on")');
  const on = stripRecords(vm).filter(r => r.flags === 'h;c');
  assert.ok(on.some(r => r.ctx.includes('Character: Testchar')));
  assert.ok(vm.evaluate('WoWAIDB.chats[2].history[#WoWAIDB.chats[2].history].text').includes('Game context is ON'));
});

const CAP = 1400; // CONTEXT_MAX in WoWAI.lua

// A character whose context overflows: `guildBytes` of 2-byte characters in the
// guild name and a quest log of `quests` entries (every third one ready to turn in).
// Returns the context as the exact bytes Lua produced, and as text.
function crowdedContext(guildBytes, quests = 40, lua = '') {
  const vm = newVM();
  login(vm);
  vm.run(`
    function GetGuildInfo() return string.rep("\\195\\169", ${Math.floor(guildBytes / 2)}) .. "${guildBytes % 2 ? 'x' : ''}", "Member", 1 end
    C_QuestLog = {
      GetNumQuestLogEntries = function() return ${quests} end,
      GetInfo = function(i) return { questID = 10000 + i * 111, isHeader = false } end,
      IsComplete = function(id) return (id - 10000) / 111 % 3 == 0 end,
    }
    ${lua}`);
  const hex = () => vm.evaluate('(WoWAI.GameContext():gsub(".", function(c) return string.format("%02x", c:byte()) end))');
  const bytes = Buffer.from(hex(), 'hex');
  assert.equal(hex(), bytes.toString('hex'), 'the same character gives the same text, so it is not resent');
  const text = new TextDecoder('utf-8', { fatal: true }).decode(bytes); // throws on a split character
  const ids = Array.from({ length: quests }, (_, k) => 10000 + (k + 1) * 111 + ((k + 1) % 3 === 0 ? '*' : ''));
  return { bytes: bytes.length, text, ids };
}

// The guild size that makes the context without a quest log `size` bytes long.
const guildFor = (size) => size - crowdedContext(2, 0).bytes + 2;

function questIds(text) {
  const line = text.split('\n').find(l => l.startsWith('Quest log'));
  return line ? line.slice(line.indexOf(': ') + 2).split(',') : [];
}

test('the game context stays within its byte cap and the quest log is cut after a whole quest id', () => {
  const { bytes, text, ids } = crowdedContext(guildFor(CAP - 100));
  assert.ok(bytes <= CAP && bytes > CAP - 100, `${bytes} bytes: within the cap, using the room it has`);
  const kept = questIds(text);
  assert.ok(kept.length > 0 && kept.length < ids.length, `${kept.length} of ${ids.length} quests kept`);
  assert.deepEqual(kept, ids.slice(0, kept.length), 'a prefix of the log: every id complete, none halved, ready marks intact');
  assert.ok(!text.endsWith(','), 'no dangling separator');
});

test('the game context keeps its higher-priority lines intact when the quest log has to give way', () => {
  const { text } = crowdedContext(guildFor(CAP - 100));
  assert.deepEqual(text.split('\n').slice(0, 7), [
    'Game: World of Warcraft: Forever (client 1.60.1.69913, interface 16001)',
    `Character: Testchar on Test Realm, level 23 Night Elf Hunter (Alliance), guild <${'é'.repeat(guildFor(CAP - 100) / 2)}>`,
    'Location: Duskwood - Darkshire',
    'Position: 45.2, 67.8 (map 1431)',
    'Money: 1g 23s 45c; XP: 1234/5000',
    'Talents: Beast Mastery 10 / Marksmanship 5 / Survival 0',
    'Professions: Skinning 75/75, First Aid 40/75',
  ]);
  // With a short guild the same lines come first and more of the quest log fits.
  const small = crowdedContext(10).text;
  assert.deepEqual(small.split('\n').slice(2, 7), text.split('\n').slice(2, 7));
  assert.ok(questIds(small).length > questIds(text).length);
});

test('multibyte names are never split by the byte cap', () => {
  // A guild longer than the whole cap takes its character line with it: lines are
  // kept whole or not at all, so no name is left half written.
  const huge = crowdedContext(CAP + 100);
  assert.ok(huge.bytes <= CAP);
  assert.deepEqual(huge.text.split('\n').map(l => l.split(':')[0]), ['Game']);
  // Even the first line, with nothing before it, is cut on a character boundary.
  for (const build of ['\\195\\169', '\\226\\130\\172', '\\240\\159\\144\\137']) {
    const one = crowdedContext(2, 0, `function GetBuildInfo() return "1.0" .. string.rep("${build}", 800), "1", "", 16001 end`);
    assert.ok(one.bytes <= CAP && one.bytes > CAP - 10, `${one.bytes} bytes`);
  }
  // The cut helper itself, at every offset inside 2-, 3- and 4-byte characters.
  const vm = newVM();
  for (const [esc, width] of [['\\195\\169', 2], ['\\226\\130\\172', 3], ['\\240\\159\\144\\137', 4]]) {
    for (let max = 1; max <= width * 3; max++) {
      const kept = vm.num(`#WoWAI.Utf8CutBytes("a" .. string.rep("${esc}", 3), ${max})`);
      assert.equal(kept, 1 + Math.floor((max - 1) / width) * width, `${width}-byte character, max ${max}`);
    }
  }
});

test('a context one byte under the cap, or exactly at it, is sent whole; one byte over, only the last list gives way', () => {
  for (const size of [CAP - 1, CAP]) {
    const c = crowdedContext(guildFor(size), 0);
    assert.equal(c.bytes, size);
    assert.ok(c.text.endsWith('Professions: Skinning 75/75, First Aid 40/75'), `${size}: nothing was cut`);
  }
  const over = crowdedContext(guildFor(CAP + 1), 0);
  assert.ok(over.bytes <= CAP);
  assert.ok(over.text.endsWith('Professions: Skinning 75/75'), 'cut after a whole entry, not inside "First Aid"');
});

test('the quest log keeps the most complete entries that fit, and disappears when not even one does', () => {
  const header = 'Quest log (id, * = ready to turn in): '.length;
  // size: the context without a quest log; room is what is left after the joining newline.
  const fit = (ids, room) => {
    let n = 0;
    while (n < ids.length && header + ids.slice(0, n + 1).join(',').length <= room) n++;
    return n;
  };
  for (const size of [CAP - 200, CAP - 100, CAP - 44, CAP - 43, CAP - 42, CAP - 37, CAP - 36, CAP - 10]) {
    const { bytes, text, ids } = crowdedContext(guildFor(size));
    const room = CAP - size - 1;
    const kept = questIds(text);
    assert.ok(bytes <= CAP, `${size}: ${bytes} bytes`);
    assert.equal(kept.length, fit(ids, room), `${size}: as many whole entries as fit in ${room} bytes`);
    assert.deepEqual(kept, ids.slice(0, kept.length));
  }
  const exactlyOne = crowdedContext(guildFor(CAP - 44));
  assert.equal(questIds(exactlyOne.text).length, 1, 'room for the label and one id');
  const none = crowdedContext(guildFor(CAP - 43));
  assert.ok(!none.text.includes('Quest log'), 'the label alone is not kept');
  assert.ok(none.text.endsWith('Professions: Skinning 75/75, First Aid 40/75'));
  assert.ok(!none.text.endsWith('\n') && none.bytes <= CAP);
});

test('profession names with multibyte characters are cut only after a whole entry', () => {
  const lua = `function WoWAI.SkillLines() return {
    { name = "Professions", isHeader = true },
    { name = "Schm\\195\\164hen", isHeader = false, rank = 75, maxRank = 75 },
    { name = "\\226\\130\\172\\226\\130\\172\\226\\130\\172", isHeader = false, rank = 1, maxRank = 2 },
  } end`;
  const base = crowdedContext(2, 0, lua);
  assert.ok(base.text.endsWith('Professions: Schmähen 75/75, €€€ 1/2'));
  // Grow the guild (2 bytes in `base`) until the context is one byte over the cap.
  const over = crowdedContext(2 + (CAP + 1 - base.bytes), 0, lua);
  assert.ok(over.bytes <= CAP);
  assert.ok(over.text.endsWith('Professions: Schmähen 75/75'), 'the second profession is dropped whole');
});

test('over the cap, the talents shrink to tree totals before the quest log loses anything', () => {
  // A trait tree with 20 talents bought in Fire, two points each.
  const tree = `
    C_ClassTalents = { GetActiveConfigID = function() return 7 end }
    C_Traits = {
      GetConfigInfo = function(id) return { ID = id, treeIDs = { 50 } } end,
      GetGroupDisplayInfoByTreeID = function() return {
        { groupID = 1, displayName = "Fire", orderIndex = 0 }, { groupID = 2, displayName = "Frost", orderIndex = 1 },
      } end,
      GetTreeNodes = function() local t = {} for i = 1, 20 do t[i] = i end return t end,
      GetNodeInfo = function(configID, nodeID)
        return { ranksPurchased = 2, activeRank = 2, maxRanks = 2, posX = nodeID, posY = 0, groupIDs = { 1 }, activeEntry = { entryID = nodeID } }
      end,
      GetEntryInfo = function(configID, entryID) return { definitionID = entryID } end,
      GetDefinitionInfo = function(defID) return { overrideName = "Talent Number " .. defID } end,
    }`;
  const talents = (text) => text.split('\n').find(l => l.startsWith('Talents: '));
  const BRIEF = 'Talents: Fire 40 / Frost 0';

  // It all fits: every talent is named and every quest is there.
  const roomy = crowdedContext(2, 40, tree);
  assert.ok(roomy.bytes < CAP, `${roomy.bytes} bytes`);
  assert.ok(talents(roomy.text).startsWith('Talents: Fire 40 (Talent Number 1 2/2, Talent Number 2 2/2, '));
  assert.ok(talents(roomy.text).endsWith('Talent Number 20 2/2) / Frost 0'));
  assert.deepEqual(questIds(roomy.text), roomy.ids);

  // Exactly at the cap nothing changes.
  const exact = crowdedContext(2 + (CAP - roomy.bytes), 40, tree);
  assert.equal(exact.bytes, CAP);
  assert.equal(talents(exact.text), talents(roomy.text));

  // One byte over: the talent names go, and with that room the quest log stays whole.
  const over = crowdedContext(2 + (CAP + 1 - roomy.bytes), 40, tree);
  assert.equal(talents(over.text), BRIEF);
  assert.deepEqual(questIds(over.text), over.ids, 'all 40 quests');
  assert.ok(over.text.includes('\nProfessions: Skinning 75/75, First Aid 40/75\n'));

  // Still over with the totals: now the quest log is cut, after a whole id.
  const saved = talents(roomy.text).length - BRIEF.length;
  const crammed = crowdedContext(2 + (CAP + 1 - roomy.bytes) + saved + 10, 40, tree);
  assert.ok(crammed.bytes <= CAP, `${crammed.bytes} bytes`);
  assert.equal(talents(crammed.text), BRIEF);
  const kept = questIds(crammed.text);
  assert.ok(kept.length > 30 && kept.length < 40, `${kept.length} of 40 quests kept`);
  assert.deepEqual(kept, crammed.ids.slice(0, kept.length));
});

test('a shift-clicked link lands in the focused input and is sent as its name plus tooltip', () => {
  const vm = newVM();
  login(vm);
  connect(vm);
  const link = '|cff1eff00|Hitem:2140:0:0:0:0:0:0:0:60:0:0|h[Fine Longsword]|h|r';
  vm.run(`STUB.tooltips["item:2140:0:0:0:0:0:0:0:60:0:0"] = { "Fine Longsword", { "Main Hand", "Sword" }, { "17 - 33 Damage", "Speed 2.70" }, "Requires Level 14" }`);
  // Without focus the link is left alone (shift-click keeps its normal meaning).
  vm.run(`WoWAIInput:SetText("is this good for me? "); WoWAIInput:ClearFocus(); ChatFrameUtil.InsertLink("${link}")`);
  assert.equal(vm.evaluate('WoWAIInput:GetText()'), 'is this good for me? ');
  // The client's own path (bags, spellbook, quest log all end here): ChatFrameUtil.InsertLink.
  vm.run(`WoWAIInput:SetFocus(); ChatFrameUtil.InsertLink("${link}")`);
  assert.equal(vm.evaluate('WoWAIInput:GetText()'), 'is this good for me? ' + link);
  // The old global name is not hooked as well, so nothing is inserted twice.
  vm.run(`ChatEdit_InsertLink("${link}")`);
  assert.equal(vm.evaluate('WoWAIInput:GetText()'), 'is this good for me? ' + link + link, 'the alias reaches the one hook exactly once');
  vm.run(`WoWAIInput:SetText("is this good for me? ${link}")`);
  vm.run('WoWAI.SendFromInput()');
  const expected = [
    'is this good for me? [Fine Longsword]',
    '',
    '--- Linked from the game ---',
    '[Fine Longsword] item 2140 (Uncommon)',
    '  Fine Longsword',
    '  Main Hand  Sword',
    '  17 - 33 Damage  Speed 2.70',
    '  Requires Level 14',
  ].join('\n');
  const rec = stripRecords(vm).find(r => r.text.startsWith('is this good'));
  assert.equal(rec.text, expected);
  assert.equal(vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].text'), expected, 'the transcript shows what was sent');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].name'), 'Is this good for me');
  // Bare links (no colour) and repeated links: one block each, tooltip or not.
  vm.run('RESULT = (WoWAI.ExpandLinks("x |Hspell:1978|h[Serpent Sting]|h y |Hspell:1978|h[Serpent Sting]|h"))');
  assert.equal(vm.evaluate('RESULT'), 'x [Serpent Sting] y [Serpent Sting]\n\n--- Linked from the game ---\n[Serpent Sting] spell 1978');
  vm.run('RESULT, COUNT = WoWAI.ExpandLinks("plain text | with a pipe")');
  assert.equal(vm.evaluate('RESULT'), 'plain text | with a pipe');
  assert.equal(vm.evaluate('COUNT'), '0');
});

test('deleting a chat tells the bridge to forget it, and a restore never brings it back', () => {
  const vm = newVM();
  login(vm);
  connect(vm);
  vm.run('WoWAI.NewChat("Second")');
  assert.equal(vm.num('#WoWAIDB.chats'), 2);
  const gone = vm.evaluate('WoWAIDB.chats[2].id');
  vm.run(`WoWAI.DeleteChat("${gone}")`);
  assert.equal(vm.num('#WoWAIDB.chats'), 1);
  // A forget record for that chat is on the strip and remembered until acked.
  const rec = stripRecords(vm).find(r => r.flags === 'd');
  assert.ok(rec, 'forget record on the strip');
  assert.equal(rec.chat, gone);
  assert.equal(rec.text, '');
  assert.equal(vm.evaluate(`WoWAIDB.forget["${gone}"] ~= nil`), 'true');
  // A restore that still lists the chat is ignored for it.
  const token = vm.evaluate('WoWAIDB.session');
  nextSlot(vm, `{ now = time(), cwd = "", replies = {}, restore = { token = "${token}", chats = { { id = "${gone}", name = "Second", cwd = "", messages = { { role = "user", text = "old", id = 1, t = 1 } } } } } }`);
  vm.run('WoWAI.Connect(); STUB.now = STUB.now + 6; STUB.Tick()');
  assert.equal(vm.num('#WoWAIDB.chats'), 1, 'deleted chat not restored');
  // The bridge acks the forget record: it leaves the strip and the memory.
  const slot = String(rec.id).padStart(3, '0');
  vm.run(`STUB.sounds["Interface\\\\AddOns\\\\WoWAI\\\\ack\\\\${slot}.wav"] = true; STUB.Tick()`);
  assert.equal(vm.evaluate(`WoWAIDB.forget["${gone}"]`), null, 'forgotten once acked');
  assert.ok(!stripRecords(vm).find(r => r.flags === 'd'), 'forget record left the strip');
});

test('until the bridge answers, Connect replaces Send and a message stays in the box', () => {
  const vm = newVM();
  login(vm);
  vm.run('WoWAI.Toggle(true)');
  assert.equal(vm.evaluate('WoWAI.IsConnected()'), 'false');
  const texts = () => vm.evaluate('table.concat(STUB.texts, "|")');
  assert.ok(texts().includes('Not connected - start the bridge, then click Connect'));
  // Sending while disconnected puts the text back in the box and starts a connect attempt.
  vm.run('WoWAIInput:SetText("fix the bug"); WoWAI.SendFromInput()');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].pendingId'), null, 'nothing sent');
  assert.equal(vm.evaluate('WoWAIInput:GetText()'), 'fix the bug', 'message kept in the box');
  const hello = stripRecords(vm);
  assert.equal(hello.length, 1);
  assert.equal(hello[0].flags, 'h;c', 'a hello went out instead');
  assert.ok(texts().includes('Connecting...'));
  assert.ok(texts().includes('your message goes out as soon as it answers'));
  // No answer within CONNECT_WAIT: the attempt is reported as failed, Connect is back.
  vm.run('STUB.now = STUB.now + 20; STUB.Tick()');
  assert.equal(vm.evaluate('WoWAI.IsConnected()'), 'false');
  assert.ok(texts().includes('No answer from the bridge'));
  assert.equal(vm.evaluate('WoWAIInput:GetText()'), 'fix the bug', 'message still in the box after a failed attempt');
  // Click Connect again; this time the bridge answers the hello poll. Nothing was
  // queued by that click, so the message waits for the user.
  vm.run('WoWAI.Connect()');
  nextSlot(vm, '{ now = time(), cwd = "C:\\\\proj", replies = {} }');
  vm.run('STUB.now = STUB.now + 6; STUB.Tick()');
  assert.equal(vm.evaluate('WoWAI.IsConnected()'), 'true');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].pendingId'), null, 'a plain Connect sends nothing by itself');
  vm.run('WoWAI.SendFromInput()');
  assert.ok(vm.num('WoWAIDB.chats[1].pendingId') >= 1, 'the kept message goes out once connected');
  assert.ok(stripRecords(vm).find(r => r.text === 'fix the bug'));
});

test('a message sent while disconnected goes out by itself once the bridge answers', () => {
  const vm = newVM();
  login(vm);
  vm.run('WoWAI.Toggle(true)');
  vm.run('WoWAIInput:SetText("fix the bug"); WoWAI.SendFromInput()');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].pendingId'), null, 'nothing sent yet');
  // The bridge answers the hello poll: the queued message follows without a second click.
  nextSlot(vm, '{ now = time(), cwd = "C:\\\\proj", replies = {} }');
  vm.run('STUB.now = STUB.now + 6; STUB.Tick()');
  assert.equal(vm.evaluate('WoWAI.IsConnected()'), 'true');
  assert.ok(vm.num('WoWAIDB.chats[1].pendingId') >= 1, 'queued message went out on connect');
  assert.ok(stripRecords(vm).find(r => r.text === 'fix the bug'));
  assert.equal(vm.evaluate('WoWAIInput:GetText()'), '', 'box cleared after the auto-send');
  // Only once: a later reconnect sends nothing.
  vm.run('WoWAI.Connect()');
  nextSlot(vm, '{ now = time(), cwd = "C:\\\\proj", replies = {} }');
  vm.run('STUB.now = STUB.now + 6; STUB.Tick()');
  assert.equal(stripRecords(vm).filter(r => r.text === 'fix the bug').length, 1);
});

test('without the sound channel, the light stays green between idle slot polls', () => {
  // The stub has no ctl/valid.wav, so the login self-test disables the sound
  // channel: the addon is in "slot checks only" mode, like a client whose
  // PlaySoundFile reports every file as playable.
  const vm = newVM();
  login(vm);
  connect(vm);
  assert.equal(vm.evaluate('WoWAI.BridgeState()'), 'ok');
  // 90 s of silence used to mean "stale"; with no beats to hear that is normal.
  vm.run('STUB.now = STUB.now + 200; STUB.Tick()');
  assert.equal(vm.evaluate('WoWAI.BridgeState()'), 'ok', 'still green after 200 s');
  assert.equal(vm.evaluate('WoWAI.IsConnected()'), 'true');
  // 10 minutes in, the idle poll spends a slot; the bridge's clock in it keeps the light green.
  vm.run('STUB.loadCount = 0; STUB.onLoadAddOn = function(name) STUB.loadCount = STUB.loadCount + 1; WoWAI_SlotData = { now = time(), cwd = "", replies = {} } end');
  vm.run('STUB.now = STUB.now + 410; STUB.Tick()');
  assert.equal(vm.num('STUB.loadCount'), 1, 'one idle poll');
  assert.equal(vm.evaluate('WoWAI.BridgeState()'), 'ok', 'green again after the idle poll');
  // A bridge that really is gone still shows: no slot answers, and the light drops.
  vm.run('STUB.onLoadAddOn = function(name) WoWAI_SlotData = nil end');
  vm.run('STUB.now = STUB.now + 800; STUB.Tick()');
  assert.equal(vm.evaluate('WoWAI.BridgeState()'), 'stale');
  vm.run('STUB.now = STUB.now + 700; STUB.Tick()');
  assert.equal(vm.evaluate('WoWAI.BridgeState()'), 'down');
});

test('the Folder... menu item (right-click a chat) opens a prompt that sets the chat folder like /wow-ai cd', () => {
  const vm = newVM();
  login(vm);
  vm.run('WoWAI.FolderPrompt()');
  assert.equal(vm.evaluate('STUB.popup.which'), 'WOWAI_FOLDER');
  assert.equal(vm.evaluate('STUB.popup.data.cwd'), '');
  // Accept the dialog the way the game would: an edit box holding the new path.
  vm.run(`
    local dialog = { editBox = { GetText = function() return "  ..\\\\realms " end } }
    StaticPopupDialogs.WOWAI_FOLDER.OnAccept(dialog, STUB.popup.data)`);
  assert.equal(vm.evaluate('WoWAIDB.chats[1].cwd'), '..\\realms');
  assert.ok(vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].text').includes('relative to'));
  vm.run('WoWAI.FolderPrompt()');
  assert.equal(vm.evaluate('STUB.popup.data.cwd'), '..\\realms', 'prompt is prefilled with the current folder');
  // A full path gets no "relative to" note; empty goes back to the default.
  vm.run('WoWAI.SetFolder("C:\\\\other")');
  assert.ok(!vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].text').includes('relative to'));
  vm.run('WoWAI.SetFolder("")');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].cwd'), '');
});

test('a sent message is encoded on the strip with the chat folder, then a slot reply finishes it', () => {
  const vm = newVM();
  login(vm);
  connect(vm);
  vm.run('SlashCmdList.WOWAI("cd realms")');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].cwd'), 'realms');
  vm.run('WoWAI.Send("hello world")');
  const chatId = vm.evaluate('WoWAIDB.chats[1].id');
  const id = vm.num('WoWAIDB.chats[1].pendingId');
  assert.ok(id >= 1);
  const rec = stripRecords(vm).find(r => r.text === 'hello world');
  assert.ok(rec, 'message record on the strip');
  assert.equal(rec.chat, chatId);
  assert.equal(rec.id, id);
  assert.equal(rec.cwd, 'realms');
  assert.equal(rec.flags, '');
  // The chat took its title from the first message.
  assert.equal(vm.evaluate('WoWAIDB.chats[1].name'), 'Hello world');

  nextSlot(vm, `{ now = time(), cwd = "C:\\\\proj", replies = { { chat = "${chatId}", id = ${id}, status = "done", text = "hi back", cwd = "x", session = "s" } } }`);
  vm.run('STUB.now = STUB.now + 6; STUB.Tick()'); // first scheduled poll is 5 s after sending
  assert.equal(vm.evaluate('WoWAIDB.chats[1].pendingId'), null);
  assert.equal(vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].role'), 'assistant');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].text'), 'hi back');
  assert.ok(vm.evaluate('table.concat(STUB.prints, "\\n")').includes('hi back'), 'reply echoed to the game chat');
  assert.equal(vm.evaluate('WoWAIStrip.shown'), 'false', 'strip cleared once nothing is pending');

  // The bridge's default folder arrived with the slot and is what "/wow-ai cd" reports.
  vm.run('SlashCmdList.WOWAI("cd")');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].cwd'), '');
  assert.ok(vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].text').includes('C:\\proj'));
});

test('a denied reply shows Allow, and Allow resends with the rules as flags', () => {
  const vm = newVM();
  login(vm);
  connect(vm);
  vm.run('WoWAI.Send("search for it")');
  const chatId = vm.evaluate('WoWAIDB.chats[1].id');
  const id = vm.num('WoWAIDB.chats[1].pendingId');
  nextSlot(vm, `{ now = time(), cwd = "", replies = { { chat = "${chatId}", id = ${id}, status = "done", text = "need permission", denied = { "WebSearch", "Bash(cargo:*)" } } } }`);
  vm.run('STUB.now = STUB.now + 6; STUB.Tick()');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].denied[2]'), 'Bash(cargo:*)');
  vm.run(`WoWAI.Allow("${chatId}", { "WebSearch", "Bash(cargo:*)" })`);
  const rec = stripRecords(vm).find(r => r.flags.includes('allow='));
  assert.ok(rec, 'allow record on the strip');
  assert.equal(rec.flags, 'allow=WebSearch,Bash(cargo:*)');
  assert.equal(rec.id, id + 1);
});

test('a chat can pick its agent: the strip says so, replies are labelled by their writer, unknown names are refused', () => {
  const vm = newVM();
  login(vm);
  // The hello slot carries the bridge's default agent and the ones it knows.
  vm.run('STUB.RunTimers()');
  const slot = replies => `{ now = time(), cwd = "", agent = "claude", agents = { "claude", "codex", "grok" }, replies = { ${replies || ''} } }`;
  nextSlot(vm, slot());
  vm.run('STUB.now = STUB.now + 6; STUB.Tick()');
  assert.equal(vm.evaluate('WoWAI.IsConnected()'), 'true');
  const texts = () => vm.evaluate('table.concat(STUB.texts, "|")');
  assert.ok(texts().includes('|Claude (bridge default)  -  '), 'the line under the title names the bridge default');
  // Without an agent of its own the chat sends no agent flag, and the reply is labelled Claude.
  vm.run('WoWAI.Send("hello")');
  const chatId = vm.evaluate('WoWAIDB.chats[1].id');
  let rec = stripRecords(vm).find(r => r.text === 'hello');
  assert.equal(rec.flags, '');
  assert.equal(vm.evaluate('WoWAIDB.outbox.agent'), null);
  const id = vm.num('WoWAIDB.chats[1].pendingId');
  nextSlot(vm, slot(`{ chat = "${chatId}", id = ${id}, status = "done", text = "hi", agent = "claude" }`));
  vm.run('STUB.now = STUB.now + 6; STUB.Tick()');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].role'), 'assistant');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].agent'), 'claude');
  assert.ok(vm.evaluate('table.concat(STUB.prints, "\\n")').includes('[Claude · '), 'the game chat echo names the agent');
  // Switch this chat to Codex: the next message carries agent=codex, on both transports.
  vm.run('SlashCmdList.WOWAI("agent Codex")');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].agent'), 'codex');
  assert.ok(vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].text').includes('agent set to Codex'));
  vm.run('WoWAI.Send("now with codex")');
  rec = stripRecords(vm).find(r => r.text === 'now with codex');
  assert.equal(rec.flags, 'agent=codex');
  assert.equal(vm.evaluate('WoWAIDB.outbox.agent'), 'codex');
  assert.ok(texts().includes('|Codex  -  '), 'the line under the title names the agent this chat picked');
  const id2 = vm.num('WoWAIDB.chats[1].pendingId');
  nextSlot(vm, slot(`{ chat = "${chatId}", id = ${id2}, status = "done", text = "codex here", agent = "codex" }`));
  vm.run('STUB.now = STUB.now + 6; STUB.Tick()');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].agent'), 'codex');
  assert.ok(vm.evaluate('table.concat(STUB.prints, "\\n")').includes('[Codex · '));
  // Resend keeps the agent flag.
  vm.run('WoWAI.Send("again")');
  vm.run('WoWAI.Resend()');
  assert.equal(stripRecords(vm).find(r => r.text === 'again').flags, 'agent=codex');
  vm.run('SlashCmdList.WOWAI("cancel")');
  // A name the bridge did not list is refused; "default" goes back to the bridge's.
  vm.run('SlashCmdList.WOWAI("agent gemini")');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].agent'), 'codex');
  assert.ok(vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].text').includes('Unknown agent "gemini"'));
  vm.run('SlashCmdList.WOWAI("agent default")');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].agent'), '');
  assert.ok(vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].text').includes('agent reset to the bridge\'s default: Claude'));
  // The Agent... menu item opens a prompt prefilled with the chat's agent.
  vm.run('WoWAI.SetAgent("grok"); WoWAI.AgentPrompt()');
  assert.equal(vm.evaluate('STUB.popup.which'), 'WOWAI_AGENT');
  assert.equal(vm.evaluate('STUB.popup.data.agent'), 'grok');
  vm.run(`
    local dialog = { editBox = { GetText = function() return " codex " end } }
    StaticPopupDialogs.WOWAI_AGENT.OnAccept(dialog, STUB.popup.data)`);
  assert.equal(vm.evaluate('WoWAIDB.chats[1].agent'), 'codex');
  // A new chat inherits the agent, like the folder.
  vm.run('WoWAI.NewChat("Second")');
  assert.equal(vm.evaluate('WoWAIDB.chats[2].agent'), 'codex');
});

test('replies saved under the old "claude" role are read as assistant replies from Claude', () => {
  const vm = newVM();
  vm.run('WoWAIDB = { chats = { { id = "c1", name = "Old", cwd = "", history = { { role = "user", text = "q", id = 1, t = 1 }, { role = "claude", text = "a", id = 1, t = 2 } }, unread = 0, created = 1 } }, activeChat = "c1", settings = {} }');
  login(vm);
  assert.equal(vm.evaluate('WoWAIDB.chats[1].history[2].role'), 'assistant');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].history[2].agent'), 'claude');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].agent'), '');
  // Before the bridge has said which agent it runs, the label falls back to "AI".
  vm.run('WoWAI.Toggle(true)');
  assert.ok(vm.evaluate('table.concat(STUB.texts, "|")').includes('|cffffd100Claude|r   12:00|'), 'the old reply is labelled Claude');
});

test('free text that starts with a command word is sent as a message; exact commands still run', () => {
  const vm = newVM();
  login(vm);
  connect(vm);
  const sent = text => !!stripRecords(vm).find(r => r.text === text);
  const last = () => vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].text');
  // "delete the unused imports" is a message, not /wow-ai delete; "cancel" alone is the command.
  vm.run('SlashCmdList.WOWAI("delete the unused imports")');
  assert.equal(vm.num('#WoWAIDB.chats'), 1, 'no chat deleted');
  assert.ok(sent('delete the unused imports'));
  vm.run('SlashCmdList.WOWAI("cancel")');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].pendingId'), null, 'cancel ran as a command');
  // "help me with this macro" is a message; "help" alone prints the help.
  vm.run('SlashCmdList.WOWAI("help me with this macro")');
  assert.ok(sent('help me with this macro'));
  vm.run('SlashCmdList.WOWAI("cancel")');
  vm.run('SlashCmdList.WOWAI("help")');
  assert.ok(last().includes('/wow-ai cd'));
  // One-word arguments keep their command; more words make it a message.
  vm.run('SlashCmdList.WOWAI("agent codex")');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].agent'), 'codex');
  vm.run('SlashCmdList.WOWAI("agent smith says hi")');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].agent'), 'codex');
  assert.ok(sent('agent smith says hi'));
  vm.run('SlashCmdList.WOWAI("cancel")');
  // Enumerated arguments: "context off" is the command, "context matters here" a message.
  vm.run('SlashCmdList.WOWAI("context off")');
  assert.equal(vm.evaluate('WoWAIDB.settings.context'), 'false');
  vm.run('SlashCmdList.WOWAI("context matters here")');
  assert.ok(sent('context matters here'));
  vm.run('SlashCmdList.WOWAI("cancel")');
  // "reset the counter" and "clear the cache" are messages; the transcript survives.
  vm.run('SlashCmdList.WOWAI("clear the cache")');
  assert.ok(sent('clear the cache'));
  assert.ok(vm.num('#WoWAIDB.chats[1].history') > 1, 'clear did not run');
  vm.run('SlashCmdList.WOWAI("cancel")');
  vm.run('SlashCmdList.WOWAI("reset the counter")');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].resetNext'), null);
  assert.ok(sent('reset the counter'));
  vm.run('SlashCmdList.WOWAI("cancel")');
  // A chat can still be picked by number or name; "chat with me about it" is a message.
  vm.run('SlashCmdList.WOWAI("new Realms")');
  vm.run('SlashCmdList.WOWAI("chat 1")');
  assert.equal(vm.evaluate('WoWAIDB.activeChat'), vm.evaluate('WoWAIDB.chats[1].id'));
  vm.run('SlashCmdList.WOWAI("chat realms")');
  assert.equal(vm.evaluate('WoWAIDB.activeChat'), vm.evaluate('WoWAIDB.chats[2].id'));
  vm.run('SlashCmdList.WOWAI("chat with me about it")');
  assert.ok(sent('chat with me about it'));
  // /ai alone toggles the window.
  vm.run('WoWAI.Toggle(false); SlashCmdList.WOWAI("")');
  assert.equal(vm.evaluate('WoWAIFrame.shown'), 'true');
});

test('/wow-ai reset marks the next message as a new session', () => {
  const vm = newVM();
  login(vm);
  connect(vm);
  vm.run('SlashCmdList.WOWAI("reset")');
  vm.run('WoWAI.Send("start over")');
  const rec = stripRecords(vm).find(r => r.text === 'start over');
  assert.equal(rec.flags, 'n');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].resetNext'), null);
});

test('game chat echo: the summary by default, the first lines without one, the whole reply with "echo full"', () => {
  const vm = newVM();
  login(vm);
  connect(vm);
  assert.equal(vm.evaluate('WoWAIDB.settings.echo'), 'summary', 'summary echo is the default');
  const chatId = vm.evaluate('WoWAIDB.chats[1].id');
  const prints = () => vm.evaluate('table.concat(STUB.prints, "\\n")');
  const reply = (text, summary) => {
    vm.run('STUB.prints = {}');
    vm.run('WoWAI.Send("do it")');
    const id = vm.num('WoWAIDB.chats[1].pendingId');
    const sum = summary === undefined ? '' : `, summary = "${summary}"`;
    nextSlot(vm, `{ now = time(), cwd = "", replies = { { chat = "${chatId}", id = ${id}, status = "done", text = "${text}", agent = "claude"${sum} } } }`);
    vm.run('STUB.now = STUB.now + 6; STUB.Tick()');
    assert.equal(vm.evaluate('WoWAIDB.chats[1].pendingId'), null);
  };

  // With a summary only the summary is printed; the window keeps the whole reply.
  reply('Long line one\\nLong line two\\nLong line three\\n\\nTL;DR: Renamed foo.\\nTests pass.', 'Renamed foo.\\nTests pass.');
  let out = prints();
  assert.ok(out.includes('[Claude · ') && out.includes('Renamed foo.') && out.includes('Tests pass.'), 'summary lines printed: ' + out);
  assert.ok(!out.includes('Long line one'), 'the body stays out of the game chat');
  assert.ok(out.includes('[open]'), 'the open link is there');
  assert.ok(vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].text').includes('Long line three'), 'the window has the full reply');

  // Without a summary: the first two lines, then a hint that there is more.
  reply('Line one\\nLine two\\nLine three\\nLine four');
  out = prints();
  assert.ok(out.includes('Line one') && out.includes('Line two'), 'first two lines: ' + out);
  assert.ok(!out.includes('Line three'), 'third line held back');
  assert.ok(out.includes('click [open]'), 'hint to open the window');

  // A short reply without a summary needs no hint.
  reply('Just this');
  out = prints();
  assert.ok(out.includes('Just this') && !out.includes('click [open] to read'), out);

  // "echo full" prints everything, as before.
  vm.run('SlashCmdList.WOWAI("echo full")');
  assert.equal(vm.evaluate('WoWAIDB.settings.echo'), 'full');
  reply('Line one\\nLine two\\nLine three\\n\\nTL;DR: Short.', 'Short.');
  out = prints();
  assert.ok(out.includes('Line one') && out.includes('Line three') && out.includes('TL;DR: Short.'), out);
  vm.run('SlashCmdList.WOWAI("echo summary")');
  assert.equal(vm.evaluate('WoWAIDB.settings.echo'), 'summary');
  vm.run('SlashCmdList.WOWAI("echo bogus")');
  assert.equal(vm.evaluate('WoWAIDB.settings.echo'), 'summary', 'an unknown mode is ignored');

  // An install that still had the old default saved moves to summary once; a mode picked on purpose stays.
  const vm2 = newVM();
  vm2.run('WoWAIDB = { settings = { echo = "full" } }');
  login(vm2);
  assert.equal(vm2.evaluate('WoWAIDB.settings.echo'), 'summary');
  const vm3 = newVM();
  vm3.run('WoWAIDB = { settings = { echo = "short" } }');
  login(vm3);
  assert.equal(vm3.evaluate('WoWAIDB.settings.echo'), 'short');
  const vm4 = newVM();
  vm4.run('WoWAIDB = { settings = { echo = "full", echoV2 = true } }');
  login(vm4);
  assert.equal(vm4.evaluate('WoWAIDB.settings.echo'), 'full');
});

test('a restore bundle addressed to this session adds the missing chats once', () => {
  const vm = newVM();
  login(vm);
  connect(vm);
  vm.run('WoWAI.Send("hi")');
  const chatId = vm.evaluate('WoWAIDB.chats[1].id');
  const id = vm.num('WoWAIDB.chats[1].pendingId');
  const token = vm.evaluate('WoWAIDB.session');
  const bundle = `restore = { token = "${token}", chats = { { id = "old1", name = "Old work", cwd = "C:\\\\old", messages = { { role = "user", id = 1, t = 1, text = "q" }, { role = "claude", id = 1, t = 2, text = "a" } } } } }`;
  nextSlot(vm, `{ now = time(), cwd = "", replies = { { chat = "${chatId}", id = ${id}, status = "done", text = "ok" } }, ${bundle} }`);
  vm.run('STUB.now = STUB.now + 6; STUB.Tick()');
  assert.equal(vm.num('#WoWAIDB.chats'), 2);
  assert.equal(vm.evaluate('WoWAIDB.chats[1].id'), 'old1');
  assert.equal(vm.num('#WoWAIDB.chats[1].history'), 2);
  // An older bridge's transcript says "claude"; it is read as an assistant reply from Claude.
  assert.equal(vm.evaluate('WoWAIDB.chats[1].history[2].role'), 'assistant');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].history[2].agent'), 'claude');
  assert.equal(vm.evaluate('WoWAIDB.restored'), 'true');
  // A second bundle with the same token is ignored.
  vm.run('WoWAI.Send("again")');
  const id2 = vm.num('WoWAIDB.chats[2].pendingId');
  nextSlot(vm, `{ now = time(), cwd = "", replies = { { chat = "${chatId}", id = ${id2}, status = "done", text = "ok" } }, ${bundle.replace('old1', 'old2')} }`);
  vm.run('STUB.now = STUB.now + 6; STUB.Tick()');
  assert.equal(vm.num('#WoWAIDB.chats'), 2);
});

test('chat management commands: new, chat, rename, delete, clear, copy', () => {
  const vm = newVM();
  login(vm);
  vm.run('SlashCmdList.WOWAI("new Realms")');
  assert.equal(vm.num('#WoWAIDB.chats'), 2);
  assert.equal(vm.evaluate('WoWAIDB.chats[2].name'), 'Realms');
  assert.equal(vm.evaluate('WoWAIDB.activeChat'), vm.evaluate('WoWAIDB.chats[2].id'));
  vm.run('SlashCmdList.WOWAI("chat 1")');
  assert.equal(vm.evaluate('WoWAIDB.activeChat'), vm.evaluate('WoWAIDB.chats[1].id'));
  vm.run('SlashCmdList.WOWAI("rename Stuff")');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].name'), 'Stuff');
  vm.run('SlashCmdList.WOWAI("help")');
  assert.ok(vm.evaluate('WoWAIDB.chats[1].history[1].text').includes('/wow-ai cd'));
  vm.run('SlashCmdList.WOWAI("clear")');
  assert.equal(vm.num('#WoWAIDB.chats[1].history'), 0);
  vm.run('SlashCmdList.WOWAI("delete")');
  assert.equal(vm.num('#WoWAIDB.chats'), 1);
  assert.equal(vm.evaluate('WoWAIDB.chats[1].name'), 'Realms');
  // The copy box builds with a proper backdrop (the stub fails on SetBackdrop(nil)).
  vm.run('WoWAI.ShowCopy("some reply")');
  assert.equal(vm.evaluate('WoWAICopy.shown'), 'true');
  assert.equal(vm.evaluate('WoWAICopyBox.text'), 'some reply');
});

test('chat names in non-Latin scripts: no broken first letter, cut on a whole character', () => {
  const vm = newVM();
  login(vm);
  connect(vm);
  // The client's string.upper capitalizes a whole Cyrillic letter (/run print(("где"):upper())
  // prints "ГДЕ" on a ruRU client) but garbles its lone first byte (a chat was titled
  // "□де у меня"); the stub's upper is ASCII-only, so model both.
  vm.run(`
    local upper = string.upper
    string.upper = function(s)
      if #s == 1 and s:byte() >= 128 then return "\\239\\191\\189" end
      return (upper(s):gsub("г", "Г"):gsub("д", "Д"):gsub("е", "Е"))
    end`);
  vm.run('WoWAI.Send("где у меня медь")');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].name'), 'Где у меня медь');

  // Titles and names hold 24 characters, not 24 bytes, and never end inside one.
  const other = newVM();
  login(other);
  connect(other);
  other.run(`WoWAI.Send("${'Ж'.repeat(30)}")`);
  assert.equal(other.evaluate('WoWAIDB.chats[1].name'), 'Ж'.repeat(24));
  const rename = (name) => { other.run(`SlashCmdList.WOWAI("rename ${name}")`); return other.evaluate('WoWAIDB.chats[1].name'); };
  assert.equal(rename('中'.repeat(30)), '中'.repeat(24));
  assert.equal(rename('Ж'.repeat(24)), 'Ж'.repeat(24));
  assert.equal(rename('Ж'.repeat(23) + ' хвост'), 'Ж'.repeat(23), 'no trailing space left by the cut');
  // The Rename dialog takes 24 letters (maxLetters), so a Russian name that fits is kept whole.
  rename('x');
  other.run('WoWAI.RenamePrompt(WoWAIDB.chats[1].id)');
  other.run(`
    local dialog = { editBox = { GetText = function() return "Очень длинное имя чата" end } }
    StaticPopupDialogs.WOWAI_RENAME.OnAccept(dialog, STUB.popup.data)`);
  assert.equal(other.evaluate('WoWAIDB.chats[1].name'), 'Очень длинное имя чата');
});

test('byte budgets on shown text cut on a whole character: link tooltips and the short game-chat echo', () => {
  const vm = newVM();
  login(vm);
  connect(vm);
  // Three name lengths put the 900-byte cut at every offset inside a 3-byte character.
  vm.run(`STUB.tooltips["item:1"] = { "${'中'.repeat(400)}" }`);
  for (const name of ['A', 'AB', 'ABC']) {
    vm.run(`RESULT = (WoWAI.ExpandLinks("x |Hitem:1|h[${name}]|h"))`);
    assert.ok(vm.evaluate('RESULT').endsWith('中...'), name); // evaluate throws on a broken character
  }
  vm.run('SlashCmdList.WOWAI("echo short")');
  vm.run('STUB.prints = {}');
  vm.run('WoWAI.Send("do it")');
  const chatId = vm.evaluate('WoWAIDB.chats[1].id');
  const id = vm.num('WoWAIDB.chats[1].pendingId');
  nextSlot(vm, `{ now = time(), cwd = "", replies = { { chat = "${chatId}", id = ${id}, status = "done", text = "${'中'.repeat(100)}", agent = "codex" } } }`);
  vm.run('STUB.now = STUB.now + 6; STUB.Tick()');
  const out = vm.evaluate('table.concat(STUB.prints, "\\n")');
  assert.ok(out.includes(' ' + '中'.repeat(66) + ' ...'), out); // 200 bytes backs off to 198: 66 characters
});

test('chat rows: right-click opens a menu that renames or sets the folder of that chat, the trash can asks before deleting', () => {
  const vm = newVM();
  login(vm);
  vm.run('SlashCmdList.WOWAI("new Realms")');
  const first = vm.evaluate('WoWAIDB.chats[1].id');
  const second = vm.evaluate('WoWAIDB.chats[2].id');
  assert.equal(vm.evaluate('WoWAIDB.activeChat'), second);
  // The menu opens for the row's chat, not the active one, and toggles closed on a second open.
  vm.run(`WoWAI.ShowChatMenu("${first}", WoWAIFrame)`);
  assert.equal(vm.evaluate('WoWAIChatMenu.shown'), 'true');
  assert.equal(vm.evaluate('WoWAIChatMenu.chatId'), first);
  assert.equal(vm.evaluate('WoWAIChatMenu.title.text'), 'Chat 1');
  vm.run(`WoWAI.ShowChatMenu("${first}", WoWAIFrame)`);
  assert.equal(vm.evaluate('WoWAIChatMenu.shown'), 'false');
  // Rename and Folder prompts target the chat they were opened for.
  vm.run(`WoWAI.RenamePrompt("${first}")`);
  assert.equal(vm.evaluate('STUB.popup.which'), 'WOWAI_RENAME');
  assert.equal(vm.evaluate('STUB.popup.data.id'), first);
  vm.run(`
    local dialog = { editBox = { GetText = function() return "Old stuff" end } }
    StaticPopupDialogs.WOWAI_RENAME.OnAccept(dialog, STUB.popup.data)`);
  assert.equal(vm.evaluate('WoWAIDB.chats[1].name'), 'Old stuff');
  assert.equal(vm.evaluate('WoWAIDB.chats[2].name'), 'Realms');
  vm.run(`WoWAI.FolderPrompt("${first}")`);
  assert.equal(vm.evaluate('STUB.popup.which'), 'WOWAI_FOLDER');
  assert.equal(vm.evaluate('STUB.popup.data.id'), first);
  // The X asks first: nothing happens until OK, then only that chat goes and the active one stays.
  vm.run(`WoWAI.ConfirmDelete("${first}")`);
  assert.equal(vm.evaluate('STUB.popup.which'), 'WOWAI_DELETE');
  assert.equal(vm.num('#WoWAIDB.chats'), 2);
  vm.run('StaticPopupDialogs.WOWAI_DELETE.OnAccept({}, STUB.popup.data)');
  assert.equal(vm.num('#WoWAIDB.chats'), 1);
  assert.equal(vm.evaluate('WoWAIDB.chats[1].id'), second);
  assert.equal(vm.evaluate('WoWAIDB.activeChat'), second);
  // Deleting the last chat clears it instead of removing it.
  vm.run(`WoWAI.ConfirmDelete("${second}")`);
  vm.run('StaticPopupDialogs.WOWAI_DELETE.OnAccept({}, STUB.popup.data)');
  assert.equal(vm.num('#WoWAIDB.chats'), 1);
  assert.equal(vm.evaluate('WoWAIDB.chats[1].name'), 'Chat 1');
});

test('minimize collapses to the mini bar and back; the mini bar X hides everything', () => {
  const vm = newVM();
  login(vm);
  vm.run('WoWAI.Toggle(true)');
  assert.equal(vm.evaluate('WoWAIFrame.shown'), 'true');
  vm.run('WoWAI.Minimize(true)');
  assert.equal(vm.evaluate('WoWAIFrame.shown'), 'false');
  assert.equal(vm.evaluate('WoWAIMini.shown'), 'true');
  assert.equal(vm.evaluate('WoWAIDB.settings.minimized'), 'true');
  vm.run('WoWAI.Minimize(false)');
  assert.equal(vm.evaluate('WoWAIFrame.shown'), 'true');
  assert.equal(vm.evaluate('WoWAIMini.shown'), 'false');
  vm.run('WoWAI.Toggle(false)');
  assert.equal(vm.evaluate('WoWAIFrame.shown'), 'false');
  assert.equal(vm.evaluate('WoWAIMini.shown'), 'false');
  assert.equal(vm.evaluate('WoWAIDB.settings.shown'), 'false');
});

test('reload mode writes the outbox for the bridge instead of drawing the strip', () => {
  const vm = newVM();
  login(vm);
  vm.run('SlashCmdList.WOWAI("mode reload")');
  vm.run('SlashCmdList.WOWAI("reset")');
  vm.run('WoWAI.Send("via reload", { "WebSearch", "Bash(git:*)" })');
  assert.equal(vm.evaluate('STUB.reloaded'), 'true');
  assert.equal(vm.evaluate('WoWAIDB.outbox.newSession'), 'true');
  assert.equal(vm.evaluate('WoWAIDB.outbox.text'), Buffer.from('via reload').toString('hex'));
  assert.equal(Buffer.from(vm.evaluate('WoWAIDB.outbox.allow'), 'hex').toString('utf8'), 'WebSearch\x1fBash(git:*)');
  assert.equal(decodeStrip(vm), null);
});

test('/r to the agent is opt-in: the chat box is left alone until "reply on"', () => {
  const vm = newVM();
  // A chat edit box with the methods the hook replaces; remember the originals.
  vm.run(`
    ChatFrame1EditBox = CreateFrame("EditBox", "ChatFrame1EditBox")
    for _, m in ipairs({ "ProcessChatType", "SendMessage", "SendText", "UpdateHeader", "ClearChat" }) do
      ChatFrame1EditBox[m] = function() end
    end
    ORIG = {}
    for _, m in ipairs({ "ProcessChatType", "SendMessage", "SendText" }) do ORIG[m] = ChatFrame1EditBox[m] end`);
  const untouched = () => vm.evaluate('ORIG.ProcessChatType == ChatFrame1EditBox.ProcessChatType and ORIG.SendMessage == ChatFrame1EditBox.SendMessage and ORIG.SendText == ChatFrame1EditBox.SendText');
  login(vm);
  // Replacing these methods taints everything sent from the box (#29), so by default they stay the game's.
  assert.equal(untouched(), 'true', 'no hook by default');
  assert.equal(vm.evaluate('ChatFrame1EditBox.agentReplyHooked'), null);
  vm.run('SlashCmdList.WOWAI("reply on")');
  assert.equal(vm.evaluate('WoWAIDB.settings.replyHook'), 'true');
  assert.equal(untouched(), 'false', 'hooked right away');
  assert.equal(vm.evaluate('ChatFrame1EditBox.agentReplyHooked'), 'true');
  // Off is saved, but the methods can't be handed back untainted: it takes a reload.
  vm.run('SlashCmdList.WOWAI("reply off")');
  assert.equal(vm.evaluate('WoWAIDB.settings.replyHook'), 'false');
  assert.ok(vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].text').includes('/reload'), 'says a reload is needed');
  // "/ai reply to her nicely" is a message, not the command.
  connect(vm);
  vm.run('SlashCmdList.WOWAI("reply to her nicely")');
  assert.equal(vm.evaluate('WoWAIDB.settings.replyHook'), 'false');
  assert.ok(stripRecords(vm).find(r => r.text === 'reply to her nicely'), 'sent to the agent');
});

// A chat edit box as the game has it, counting the /r lines that reach the game's own handler.
const CHAT_BOX = `
  ChatFrame1EditBox = CreateFrame("EditBox", "ChatFrame1EditBox")
  for _, m in ipairs({ "SendMessage", "SendText", "UpdateHeader", "ClearChat" }) do
    ChatFrame1EditBox[m] = function() end
  end
  WHISPER_REPLIES = 0
  ChatFrame1EditBox.ProcessChatType = function(self, msg, index) if index == "REPLY" then WHISPER_REPLIES = WHISPER_REPLIES + 1 end end`;

// The agent answers the message that is waiting, which makes it the last to message the player.
function agentAnswers(vm, text) {
  const chatId = vm.evaluate('WoWAIDB.chats[1].id');
  const id = vm.num('WoWAIDB.chats[1].pendingId');
  nextSlot(vm, `{ now = time(), cwd = "", replies = { { chat = "${chatId}", id = ${id}, status = "done", text = "${text}", agent = "claude" } } }`);
  vm.run('STUB.now = STUB.now + 6; STUB.Tick()');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].pendingId'), null, 'the reply arrived');
}

function agentReplies(vm, text) {
  vm.run('WoWAI.Send("hi")');
  agentAnswers(vm, text);
}

test('"reply off" hands /r back to whispers at once, though the box stays hooked until a reload', () => {
  const vm = newVM();
  vm.run(CHAT_BOX);
  login(vm);
  connect(vm);
  vm.run('SlashCmdList.WOWAI("reply ON")');
  assert.equal(vm.evaluate('WoWAIDB.settings.replyHook'), 'true', 'on in any case');
  agentReplies(vm, 'First answer');
  // "/r thanks" + Enter: the agent was the last to message, so it gets the line.
  vm.run('ChatFrame1EditBox:ProcessChatType("thanks", "REPLY", 1)');
  assert.equal(vm.evaluate('WHISPER_REPLIES'), '0');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].text'), 'thanks', 'the agent got the line');
  agentAnswers(vm, 'Second answer');
  vm.run('SlashCmdList.WOWAI("reply off")');
  assert.equal(vm.evaluate('ChatFrame1EditBox.agentReplyHooked'), 'true', 'still hooked: the taint lasts until a reload');
  const lines = vm.num('#WoWAIDB.chats[1].history');
  vm.run('ChatFrame1EditBox:ProcessChatType("thanks again", "REPLY", 1)');
  assert.equal(vm.evaluate('WHISPER_REPLIES'), '1', 'the game handles /r again');
  assert.equal(vm.num('#WoWAIDB.chats[1].history'), lines, 'nothing more went to the agent');
});

test('an install from before /r became opt-in is told once, with its next reply; a new install is not', () => {
  const NOTICE = '/r no longer answers the agent';
  const prints = (vm) => vm.evaluate('table.concat(STUB.prints, "\\n")');

  const upgraded = newVM();
  upgraded.run('WoWAIDB = { settings = { echo = "summary", echoV2 = true } }'); // saved data, no replyHook yet
  upgraded.run(CHAT_BOX);
  login(upgraded);
  connect(upgraded);
  assert.equal(upgraded.evaluate('WoWAIDB.settings.replyHook'), 'false', 'off after the upgrade');
  assert.equal(upgraded.evaluate('ChatFrame1EditBox.agentReplyHooked'), null, 'and the chat box is left to the game');
  assert.ok(!prints(upgraded).includes(NOTICE), 'not at login, where it would scroll away');
  agentReplies(upgraded, 'First answer');
  assert.ok(prints(upgraded).includes(NOTICE), 'told with the first reply: ' + prints(upgraded));
  upgraded.run('STUB.prints = {}');
  agentReplies(upgraded, 'Second answer');
  assert.ok(!prints(upgraded).includes(NOTICE), 'only once');

  const fresh = newVM();
  login(fresh);
  connect(fresh);
  assert.equal(fresh.evaluate('WoWAIDB.settings.replyHook'), 'false');
  agentReplies(fresh, 'First answer');
  assert.ok(!prints(fresh).includes(NOTICE), 'a new install never had /r to the agent');

  // Turning it on before the first reply answers the notice.
  const optedIn = newVM();
  optedIn.run('WoWAIDB = { settings = {} }');
  login(optedIn);
  connect(optedIn);
  optedIn.run('SlashCmdList.WOWAI("reply on")');
  agentReplies(optedIn, 'First answer');
  assert.ok(!prints(optedIn).includes(NOTICE), 'no notice once /r is back on');
});

test('a chat takes an icon from its first message, keeps one picked by hand, and goes back to automatic', () => {
  const vm = newVM();
  login(vm);
  connect(vm);
  const icon = () => vm.evaluate('WoWAIDB.chats[1].icon');
  assert.equal(icon(), null, 'nothing settled before the first message');
  vm.run('WoWAI.Send("can you write me a macro for my trinkets?")');
  const fitted = icon();
  assert.ok(['INV_Misc_Note_02', 'INV_Scroll_05', 'Ability_Marksmanship'].includes(fitted), 'a macro icon: ' + fitted);
  assert.equal(vm.evaluate('WoWAIDB.chats[1].iconBy'), 'fit');
  // Spanish, with an accent, lands on the same kind as English.
  assert.equal(vm.evaluate('select(2, WoWAISkin.IconFor("dónde consigo oro rápido", "x")).key'), 'gold');
  assert.equal(vm.evaluate('select(2, WoWAISkin.IconFor("where do I farm gold", "x")).key'), 'gold');
  assert.equal(vm.evaluate('WoWAISkin.IconFor("carena", "x")'), null, 'a word counts only where it starts one');
  // The picker: every icon once, and a click settles it by hand.
  const chatId = vm.evaluate('WoWAIDB.chats[1].id');
  vm.run(`WoWAI.IconPrompt("${chatId}")`);
  assert.equal(vm.evaluate('WoWAIIconPicker.shown'), 'true');
  assert.equal(vm.num('#WoWAIIconPicker.cells'), vm.num('#WoWAISkin.ICON_LIST'));
  vm.run('WoWAIIconPicker.cells[5].scripts.OnClick(WoWAIIconPicker.cells[5])');
  assert.equal(icon(), vm.evaluate('WoWAISkin.ICON_LIST[5]'));
  assert.equal(vm.evaluate('WoWAIDB.chats[1].iconBy'), 'hand');
  assert.equal(vm.evaluate('WoWAIIconPicker.shown'), 'false');
  // A chat with no fitting word still wears something, the same every time.
  vm.run('WoWAI.NewChat()');
  const id2 = vm.evaluate('WoWAIDB.chats[2].id');
  assert.equal(vm.evaluate(`WoWAISkin.RandomIcon("${id2}")`), vm.evaluate(`WoWAISkin.RandomIcon("${id2}")`));
  assert.ok(vm.evaluate(`WoWAISkin.RandomIcon("${id2}")`).length > 3);
});

test('the settings panel opens from the gear, and its controls write the same settings as the slash commands', () => {
  const vm = newVM();
  login(vm);
  connect(vm);
  vm.run('SlashCmdList.WOWAI("settings")');
  assert.equal(vm.evaluate('WoWAISettings.shown'), 'true');
  assert.equal(vm.evaluate('WoWAIFrame.shown'), 'true');
  // Find a control by the label of its row, and work it.
  const control = (label) => `(function() for _, c in ipairs(WoWAISettings.controls) do if c.parent.label and c.parent.label.text == "${label}" then return c end end end)()`;
  assert.equal(vm.evaluate(`${control('Send game context')}.checked`), 'true', 'shows the saved value');
  vm.run(`local c = ${control('Send game context')}; c:SetChecked(false); c.scripts.OnClick(c)`);
  assert.equal(vm.evaluate('WoWAIDB.settings.context'), 'false');
  vm.run(`local c = ${control('Replies in the game chat')}; c.buttons[2].scripts.OnClick(c.buttons[2])`);
  assert.equal(vm.evaluate('WoWAIDB.settings.echo'), 'full');
  vm.run(`local c = ${control('Highlight colour')}; c.buttons[2].scripts.OnClick(c.buttons[2])`);
  assert.equal(vm.evaluate('WoWAIDB.settings.highlight'), 'blue');
  assert.equal(vm.evaluate('WoWAISkin.C.accent[3]'), '1.0', 'the colour is live');
  // Sizes are applied when the drag ends, so the window does not jump under the pointer.
  vm.run(`local c = ${control('Text size')}; c.slider.scripts.OnValueChanged(c.slider, 120); c.slider.scripts.OnMouseUp(c.slider)`);
  assert.equal(vm.evaluate('WoWAIDB.settings.textScale'), '1.2');
  assert.equal(vm.evaluate('WoWAISkin.textScale'), '1.2');
  vm.run(`local c = ${control('Chat icon size')}; c.slider.scripts.OnValueChanged(c.slider, 40); c.slider.scripts.OnMouseUp(c.slider)`);
  assert.equal(vm.evaluate('WoWAIDB.settings.iconSize'), '40');
  vm.run(`local c = ${control('/r answers the agent')}; c:SetChecked(true); c.scripts.OnClick(c)`);
  assert.equal(vm.evaluate('WoWAIDB.settings.replyHook'), 'true');
  // A slash command while the panel is closed shows up when it opens again.
  vm.run('WoWAI.ToggleSettings(false)');
  assert.equal(vm.evaluate('WoWAISettings.shown'), 'false');
  vm.run('SlashCmdList.WOWAI("context on")');
  vm.run('WoWAI.ToggleSettings(true)');
  assert.equal(vm.evaluate(`${control('Send game context')}.checked`), 'true');
});

test('on a client without the game\'s frame templates the window still builds, plain', () => {
  const vm = newVM();
  vm.run('STUB.templates = {}');
  login(vm);
  connect(vm);
  assert.equal(vm.evaluate('WoWAIFrame.template'), null);
  vm.run('WoWAI.Toggle(true); WoWAI.Send("hello there")');
  vm.run('WoWAI.ToggleSettings(true); WoWAI.ToggleSettings(false)');
  const chatId = vm.evaluate('WoWAIDB.chats[1].id');
  vm.run(`WoWAI.IconPrompt("${chatId}"); WoWAI.ShowCopy("text"); WoWAI.Minimize(true)`);
  assert.equal(vm.evaluate('WoWAIMini.shown'), 'true');
});

test('the agent names the chat\u2019s icon in its first reply; an icon picked by hand stays', () => {
  const vm = newVM();
  login(vm);
  connect(vm);
  const chatId = vm.evaluate('WoWAIDB.chats[1].id');
  const reply = (extra) => {
    vm.run('WoWAI.Send("help me out")');
    const id = vm.num('WoWAIDB.chats[1].pendingId');
    nextSlot(vm, `{ now = time(), cwd = "", replies = { { chat = "${chatId}", id = ${id}, status = "done", text = "ok", agent = "claude"${extra} } } }`);
    vm.run('STUB.now = STUB.now + 6; STUB.Tick()');
    assert.equal(vm.evaluate('WoWAIDB.chats[1].pendingId'), null);
  };
  reply(', icon = "fishing"');
  assert.ok(['Trade_Fishing', 'INV_Fishingpole_02', 'INV_Misc_Fish_02'].includes(vm.evaluate('WoWAIDB.chats[1].icon')));
  assert.equal(vm.evaluate('WoWAIDB.chats[1].iconBy'), 'agent');
  // A kind this addon does not know changes nothing.
  const before = vm.evaluate('WoWAIDB.chats[1].icon');
  reply(', icon = "spaceship"');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].icon'), before);
  // By hand outranks the agent.
  vm.run('WoWAIDB.chats[1].icon, WoWAIDB.chats[1].iconBy = "INV_Sword_04", "hand"');
  reply(', icon = "gold"');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].icon'), 'INV_Sword_04');
});

test('the bridge and the addon know the same icon kinds', () => {
  const P = require('../bridge/protocol.js');
  const vm = newVM();
  vm.run('local keys = {} for _, k in ipairs(WoWAISkin.ICON_KINDS) do keys[#keys + 1] = k.key end RESULT = table.concat(keys, ",")');
  assert.equal(vm.evaluate('RESULT'), P.ICON_KINDS.map(k => k[0]).join(','));
  // The line comes off the reply before the summary is split out of it.
  assert.deepEqual(P.splitIcon('Done.\n\nTL;DR: fixed.\nICON: code'), { text: 'Done.\n\nTL;DR: fixed.', icon: 'code' });
  assert.deepEqual(P.splitIcon('Done.\n**ICON: `Gold`**\n'), { text: 'Done.', icon: 'gold' });
  assert.equal(P.splitIcon('x\nICON: banana').icon, '', 'an unknown kind is dropped, with its line');
  assert.equal(P.splitIcon('The ICON: thing, mid text.\nMore.').text, 'The ICON: thing, mid text.\nMore.');
  assert.ok(P.systemPrompt('', '', { icon: true }).includes('ICON: <kind>'));
  assert.ok(!P.systemPrompt('', '').includes('ICON:'), 'a resumed session is not asked again');
});

test('a bridge older or newer than the addon is pointed out, with what to run', () => {
  // A game on addon 0.6.0 hears from a bridge of the given version ('' = one from before versions were sent).
  const heard = (version) => {
    const vm = newVM();
    vm.run('C_AddOns.GetAddOnMetadata = function(name, field) return "0.6.0" end');
    login(vm);
    const before = vm.evaluate('WoWAI.VersionNote()');
    vm.run('STUB.RunTimers()');
    nextSlot(vm, `{ now = time(), ${version ? 'version = "' + version + '", ' : ''}cwd = "", replies = {} }`);
    vm.run('STUB.now = STUB.now + 6; STUB.Tick()');
    assert.equal(vm.evaluate('WoWAI.IsConnected()'), 'true');
    return {
      before,
      short: vm.evaluate('WoWAI.VersionNote()'),
      long: vm.evaluate('WoWAI.VersionNote(true)'),
      prints: vm.evaluate('table.concat(STUB.prints, "\\n")') || '',
      texts: vm.evaluate('table.concat(STUB.texts, "|")'),
    };
  };
  const same = heard('0.6.0');
  assert.equal(same.before, null, 'nothing to say before the bridge is heard, whatever an old Inbox.lua holds');
  assert.equal(same.short, null, 'the same version');
  assert.ok(!same.prints.includes('git pull'));

  const older = heard('0.5.2');
  assert.ok(older.short.includes('The bridge is version 0.5.2, this addon is 0.6.0'), older.short);
  assert.ok(older.long.includes('git pull  then  node setup.js  then  npm start'));
  assert.ok(older.prints.includes('git pull'), 'said once in the game chat');
  assert.ok(older.texts.includes('update the bridge (Settings > Connection)'), 'and in the status line');

  assert.ok(heard('').short.includes('The bridge is an older version'), 'a bridge from before versions were sent');
  assert.ok(heard('0.7.0').long.includes('update WoW AI in CurseForge'), 'the addon is the old one');
});

test('while the bridge is away a card says how to start it; settings have a way back and are not where the window reopens', () => {
  const vm = newVM();
  login(vm);
  vm.run('WoWAI.Toggle(true)');
  // Not connected: the card stands where the transcript would.
  assert.equal(vm.evaluate('WoWAI.IsConnected()'), 'false');
  const card = () => vm.evaluate('(function() for _, f in ipairs(STUB.frames) do if f.children then for _, t in ipairs(f.children) do if t.text == "Not connected to the bridge" then return tostring(f.shown) end end end end end)()');
  assert.equal(card(), 'true');
  assert.equal(vm.evaluate('WoWAIScroll.shown'), 'false');
  assert.ok(vm.evaluate('table.concat(STUB.texts, "|")').includes('npm start'));
  connect(vm);
  assert.equal(card(), 'false');
  assert.equal(vm.evaluate('WoWAIScroll.shown'), 'true');

  // Settings: Back to chats, and a closed window reopens on the chats.
  vm.run('WoWAI.ToggleSettings(true)');
  assert.equal(vm.evaluate('WoWAISettings.shown'), 'true');
  vm.run('for _, f in ipairs(STUB.frames) do if f.text == "Back to chats" then f.scripts.OnClick(f) end end');
  assert.equal(vm.evaluate('WoWAISettings.shown'), 'false');
  vm.run('WoWAI.ToggleSettings(true); WoWAI.Minimize(true); WoWAI.Minimize(false)');
  assert.equal(vm.evaluate('WoWAIFrame.shown'), 'true');
  assert.equal(vm.evaluate('WoWAISettings.shown'), 'false', 'back on the chats after minimizing');
  vm.run('WoWAI.Toggle(false); SlashCmdList.WOWAI("settings")');
  assert.equal(vm.evaluate('WoWAISettings.shown'), 'true', 'the settings command still opens straight on them');
});

test('after an update the game chat points at What\u2019s new, and the settings open on it once', () => {
  const vm = newVM();
  vm.run('C_AddOns.GetAddOnMetadata = function() return "0.6.0" end');
  vm.run('WoWAIDB = { settings = { seenVersion = "0.5.2" } }');
  login(vm);
  assert.ok(vm.evaluate('table.concat(STUB.prints, "\\n")').includes('updated to 0.6.0'));
  vm.run('WoWAI.ToggleSettings(true)');
  assert.equal(vm.evaluate('WoWAISettings.page'), '5', 'the What\u2019s new page');
  assert.equal(vm.evaluate('WoWAIDB.settings.seenVersion'), '0.6.0');
  assert.ok(vm.evaluate('table.concat(STUB.texts, "|")').includes('Version 0.5.0'), 'back to 0.5.0');
  vm.run('WoWAI.ToggleSettings(false); WoWAI.ToggleSettings(true)');
  assert.equal(vm.evaluate('WoWAISettings.page'), '5', 'stays where it was left');
  // A first install has nothing to announce.
  const fresh = newVM();
  fresh.run('C_AddOns.GetAddOnMetadata = function() return "0.6.0" end');
  login(fresh);
  assert.ok(!fresh.evaluate('table.concat(STUB.prints, "\\n")').includes('updated to'));
});

// The sound-file channel (bridge/signals.js): the addon asks the client about no
// file until a slot written since this login says the bridge armed them, then
// runs its self-test on ctl/off.wav (must be off) and ctl/on-N.wav (must be on).
const SND = (rel) => `Interface\\\\AddOns\\\\WoWAI\\\\${rel.replace(/\//g, '\\\\')}`;
function watchSounds(vm) {
  vm.run('STUB.asked = {}; local play = PlaySoundFile; PlaySoundFile = function(p, ...) table.insert(STUB.asked, p); return play(p, ...) end');
}
const asked = (vm) => vm.evaluate('table.concat(STUB.asked, "|")');
function diag(vm) {
  vm.run('SlashCmdList.WOWAI("diag")');
  return vm.evaluate('(function() for _, c in ipairs(WoWAIDB.chats) do if c.id == WoWAIDB.activeChat then return c.history[#c.history].text end end end)()');
}

test('sound channel: nothing is asked before the bridge arms the files, and a stale arm is ignored', () => {
  const vm = newVM();
  watchSounds(vm);
  login(vm);
  vm.run('STUB.RunTimers()'); // the hello goes up
  // A slot left from the last game session still names its arm: ignored.
  nextSlot(vm, '{ now = time() - 300, cwd = "", replies = {}, signals = { id = "old", on = 0, presence = 12 } }');
  vm.run('STUB.now = STUB.now + 6; STUB.Tick(); STUB.Tick()');
  assert.equal(asked(vm), '', 'no file asked about');
  assert.match(diag(vm), /sound channel: not armed yet/);
  // While unarmed the light allows for the idle poll, as without the channel.
  vm.run('STUB.now = STUB.now + 200; STUB.Tick()');
  assert.equal(asked(vm), '');
  // The bridge arms for this session (on-1) and says so in a fresh slot.
  vm.run(`STUB.sounds["${SND('ctl/on-1.wav')}"] = true`);
  nextSlot(vm, '{ now = time(), cwd = "", replies = {}, signals = { id = "tok", on = 1, presence = 2 } }');
  vm.run('WoWAI.Connect(); STUB.now = STUB.now + 6; STUB.Tick()');
  vm.run('STUB.Tick()'); // presence is polled at the start of each tick
  const a = asked(vm).split('|');
  assert.deepEqual(a.slice(0, 2), [SND('ctl/off.wav').replace(/\\\\/g, '\\'), SND('ctl/on-1.wav').replace(/\\\\/g, '\\')]);
  assert.match(diag(vm), /sound channel: usable \(self-test: passed\)/);
  assert.match(diag(vm), /armed by the bridge this session: yes \(tok\)/);
  // Presence starts after the beats the bridge has already raised.
  assert.ok(a.includes(SND('presence/0003.wav').replace(/\\\\/g, '\\')), 'polls the 3rd presence file');
  assert.ok(!a.includes(SND('presence/0001.wav').replace(/\\\\/g, '\\')));
  vm.run(`STUB.sounds["${SND('presence/0003.wav')}"] = true; STUB.Tick()`);
  assert.match(diag(vm), /presence: head at 3, beats seen: 1/);
});

test('sound channel: an ON file that does not play (files missing at game start) turns it off for the session', () => {
  const vm = newVM();
  watchSounds(vm);
  login(vm);
  vm.run('STUB.RunTimers()');
  nextSlot(vm, '{ now = time(), cwd = "", replies = {}, signals = { id = "tok", on = 0, presence = 0 } }');
  vm.run('STUB.now = STUB.now + 6; STUB.Tick()');
  assert.match(diag(vm), /UNUSABLE \(self-test: a file the bridge wrote reports as unplayable/);
  const before = vm.num('#STUB.asked');
  vm.run('STUB.now = STUB.now + 60; STUB.Tick(); STUB.Tick()');
  assert.equal(vm.num('#STUB.asked'), before, 'nothing more asked');
  // And a file moved aside that still plays fails it too.
  const vm2 = newVM();
  login(vm2);
  vm2.run('STUB.RunTimers()');
  vm2.run(`STUB.sounds["${SND('ctl/off.wav')}"] = true; STUB.sounds["${SND('ctl/on-0.wav')}"] = true`);
  nextSlot(vm2, '{ now = time(), cwd = "", replies = {}, signals = { id = "tok", on = 0, presence = 0 } }');
  vm2.run('STUB.now = STUB.now + 6; STUB.Tick()');
  assert.match(diag(vm2), /UNUSABLE \(self-test: a file the bridge moved aside still reports as playable\)/);
});

test('sound channel: a reply signal is followed, and a file already used this session is not trusted', () => {
  const vm = newVM();
  login(vm);
  vm.run('STUB.RunTimers()');
  vm.run(`STUB.sounds["${SND('ctl/on-1.wav')}"] = true`);
  nextSlot(vm, '{ now = time(), cwd = "", replies = {}, signals = { id = "tok", on = 1, presence = 0 } }');
  vm.run('STUB.now = STUB.now + 6; STUB.Tick()');
  assert.match(diag(vm), /self-test: passed/);
  vm.run('STUB.loads = 0; STUB.onLoadAddOn = function() STUB.loads = STUB.loads + 1; WoWAI_SlotData = { now = time(), cwd = "", replies = {} } end');
  // The next message's sig file already plays: an earlier message with the same
  // slot number raised it this session.
  const next = vm.num('WoWAIDB.lastSeq') + 1;
  const slot = String(((next - 1) % 200) + 1).padStart(3, '0');
  vm.run(`STUB.sounds["${SND('sig/' + slot + '.wav')}"] = true`);
  vm.run('WoWAI.Toggle(true); WoWAIInput:SetText("hi"); WoWAI.SendFromInput()');
  assert.equal(vm.num('WoWAIDB.chats[1].pendingId'), next);
  vm.run('STUB.now = STUB.now + 1; STUB.Tick(); STUB.Tick()');
  assert.equal(vm.num('STUB.loads'), 0, 'no slot spent on a stale signal');
  assert.match(diag(vm), /marked unreliable this session: false/);
  // The message after it has a fresh file: its signal loads a slot at once.
  vm.run('STUB.sounds = {}; STUB.sounds["Interface\\\\AddOns\\\\WoWAI\\\\ctl\\\\on-1.wav"] = true');
  vm.run(`WoWAI_SlotData = nil; STUB.onLoadAddOn = function() STUB.loads = STUB.loads + 1; WoWAI_SlotData = { now = time(), cwd = "", replies = { { chat = WoWAIDB.chats[1].id, id = ${next}, status = "done", text = "hello", cwd = "", session = "s" } } } end`);
  vm.run('STUB.now = STUB.now + 6; STUB.Tick()'); // the scheduled poll picks up the reply
  assert.equal(vm.evaluate('WoWAIDB.chats[1].pendingId'), null);
  const second = vm.num('WoWAIDB.lastSeq') + 1;
  vm.run('WoWAIInput:SetText("again"); WoWAI.SendFromInput(); STUB.loads = 0');
  assert.equal(vm.num('WoWAIDB.chats[1].pendingId'), second);
  vm.run(`STUB.sounds["${SND('sig/' + String(((second - 1) % 200) + 1).padStart(3, '0') + '.wav')}"] = true; STUB.now = STUB.now + 1; STUB.Tick()`);
  assert.equal(vm.num('STUB.loads'), 1, 'the signal loaded a slot');
});
