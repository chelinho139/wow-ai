// bridge/signals.js: the sound-file channel's files on disk (arm, restore, ensure)
// and the channel as the bridge runs it, following the game the capture reports.
'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const os = require('os');
const path = require('path');
const S = require('../bridge/signals');

const LAYOUT = { slots: 3, actMax: 2, presenceMax: 4 };

function sandbox() {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'wowai-signals-'));
  return root;
}
const has = (root, rel) => fs.existsSync(path.join(root, rel));

// Timers the test fires by hand.
function fakeTimers() {
  const t = { pending: [], setImmediate: (fn) => fn() };
  t.setTimeout = (fn, ms) => { const h = { fn, ms }; t.pending.push(h); return h; };
  t.clearTimeout = (h) => { t.pending = t.pending.filter(x => x !== h); };
  t.fire = () => { const due = t.pending; t.pending = []; for (const h of due) h.fn(); };
  return t;
}

function channel(root) {
  const store = { v: {} };
  const logs = [];
  const timers = fakeTimers();
  let n = 0;
  const ch = S.channel({ root, layout: LAYOUT, load: () => store.v, save: (v) => { store.v = v; }, log: (...a) => logs.push(a.join(' ')), timers, makeToken: () => 'tok' + (++n) });
  return { ch, store, logs, timers };
}

test('the file list covers every slot, action and presence beat, plus the self-test files', () => {
  const list = S.files(LAYOUT);
  assert.equal(list.length, 3 + 3 * (2 + 2) + 4);
  for (const f of ['ctl/off.wav', 'ctl/on-0.wav', 'ctl/on-1.wav', 'sig/001.wav', 'ack/003.wav', 'act/002/02.wav', 'presence/0004.wav']) assert.ok(list.includes(f), f);
  assert.equal(S.files({ slots: 200, actMax: 60, presenceMax: 2000 }).length, 14403);
});

test('arm moves every folder aside and writes its ON file; restore puts the full set back', () => {
  const root = sandbox();
  const list = S.files(LAYOUT);
  assert.equal(S.ensure(root, list).made, list.length);
  assert.equal(S.ensure(root, list).made, 0, 'nothing missing the second time');
  S.arm(root, 1);
  assert.ok(!has(root, 'sig') && !has(root, 'ack') && !has(root, 'act') && !has(root, 'presence'));
  assert.ok(!has(root, 'ctl/off.wav'), 'OFF reads as off');
  assert.ok(has(root, 'ctl/on-1.wav') && !has(root, 'ctl/on-0.wav'), 'arm 1 writes on-1 only');
  for (const f of list) assert.ok(has(root, path.join(S.PARKED, f)), 'parked ' + f);
  S.raise(root, 'sig/002.wav');
  S.raise(root, 'act/001/01.wav');
  assert.ok(has(root, 'sig/002.wav'));
  S.restore(root);
  assert.ok(!has(root, S.PARKED));
  for (const f of list) assert.ok(has(root, f), 'back: ' + f);
  // The files written while armed are gone: what is there is the parked copy (empty).
  assert.equal(fs.statSync(path.join(root, 'sig/002.wav')).size, 0);
  fs.rmSync(root, { recursive: true, force: true });
});

test('an arm never put back keeps the parked set and drops what the last session wrote', () => {
  const root = sandbox();
  S.ensure(root, S.files(LAYOUT));
  S.arm(root, 1);
  S.raise(root, 'sig/001.wav');
  S.arm(root, 2);
  assert.ok(!has(root, 'sig'), 'the raised file went');
  assert.ok(has(root, 'ctl/on-0.wav') && !has(root, 'ctl/on-1.wav'), 'arm 2 writes on-0; on-1 is only parked');
  assert.ok(has(root, path.join(S.PARKED, 'sig', '001.wav')));
  fs.rmSync(root, { recursive: true, force: true });
});

test('channel: nothing is written before the game is up and a strip was read', () => {
  const root = sandbox();
  const { ch, store, timers } = channel(root);
  ch.signal('sig', 1, true);
  ch.presenceBeat();
  assert.ok(!has(root, 'sig/001.wav'));
  // The capture finds no game at startup: every file goes on disk for the next start.
  ch.onGame('');
  timers.fire();
  for (const f of S.files(LAYOUT)) assert.ok(has(root, f), f);
  // The game starts: still nothing until the addon shows a strip.
  ch.onGame('win:1:100');
  assert.equal(ch.live(), false);
  assert.equal(ch.forSlot(), null);
  ch.signal('ack', 1, true);
  assert.ok(has(root, 'ack/001.wav'), 'untouched, still the file from before the game started');
  ch.onStrip();
  assert.equal(ch.live(), true);
  assert.deepEqual(ch.forSlot(), { id: 'tok1', on: 1, presence: 0 });
  assert.equal(store.v.armedFor, 'win:1:100');
  assert.ok(!has(root, 'ack/001.wav') && has(root, 'ctl/on-1.wav'));
  // Raised and lowered while armed.
  ch.signal('ack', 1, true);
  ch.signal('sig', 2, true);
  ch.beat(2, 1);
  ch.beat(2, 3); // past actMax: nothing
  assert.ok(has(root, 'ack/001.wav') && has(root, 'sig/002.wav') && has(root, 'act/002/01.wav') && !has(root, 'act/002/03.wav'));
  ch.signal('sig', 2, false);
  ch.resetBeats(2);
  assert.ok(!has(root, 'sig/002.wav') && !has(root, 'act/002'));
  // A second strip doesn't arm again.
  ch.onStrip();
  assert.equal(ch.forSlot().id, 'tok1');
  fs.rmSync(root, { recursive: true, force: true });
});

test('channel: presence counts up once per session and stops at the last file', () => {
  const root = sandbox();
  const { ch } = channel(root);
  S.ensure(root, S.files(LAYOUT));
  ch.onGame('g1');
  ch.onStrip();
  for (let i = 0; i < 6; i++) ch.presenceBeat();
  assert.equal(ch.forSlot().presence, 4);
  for (let k = 1; k <= 4; k++) assert.ok(has(root, `presence/000${k}.wav`));
  fs.rmSync(root, { recursive: true, force: true });
});

test('channel: the files go back once the game has been gone a while, not when its window comes back', () => {
  const root = sandbox();
  const { ch, store, timers, logs } = channel(root);
  S.ensure(root, S.files(LAYOUT));
  ch.onGame('x11:pid:42');
  ch.onStrip();
  ch.signal('sig', 1, true);
  // The window is remade: the capture loses it, then finds the same game again.
  ch.onGame('');
  assert.equal(timers.pending.length, 1);
  assert.equal(timers.pending[0].ms, 15000);
  ch.onGame('x11:pid:42');
  assert.equal(timers.pending.length, 0, 'the restore was called off');
  assert.equal(ch.live(), true);
  assert.ok(has(root, 'sig/001.wav') && !has(root, 'sig/002.wav'), 'still armed');
  // The game exits for good.
  ch.onGame('');
  ch.onGame(''); // the capture says so every few seconds: one restore
  assert.equal(timers.pending.length, 1);
  timers.fire();
  assert.equal(ch.live(), false);
  assert.deepEqual(store.v, { arms: 1 });
  for (const f of S.files(LAYOUT)) assert.ok(has(root, f), 'back: ' + f);
  assert.ok(logs.some(l => l.includes('the game has exited')));
  // The next session arms with the other ON file.
  ch.onGame('x11:pid:43');
  ch.onStrip();
  assert.deepEqual(ch.forSlot(), { id: 'tok2', on: 0, presence: 0 });
  fs.rmSync(root, { recursive: true, force: true });
});

test('channel: a new game while armed for another (the bridge missed the exit) puts the files back first', () => {
  const root = sandbox();
  const { ch, store } = channel(root);
  S.ensure(root, S.files(LAYOUT));
  // The bridge restarts during a session it armed: same game, still armed.
  store.v = { armedFor: 'win:7:1', arms: 3, token: 'old', presence: 9 };
  S.arm(root, 3);
  ch.onGame('win:7:1');
  assert.equal(ch.live(), true);
  assert.equal(ch.forSlot().id, 'old');
  // Another bridge start, now with a new game: the old arm is over.
  const again = channel(root);
  again.store.v = { ...store.v };
  again.ch.onGame('win:8:2');
  assert.ok(!has(root, S.PARKED));
  assert.deepEqual(again.store.v, { arms: 3 });
  again.ch.onStrip();
  assert.deepEqual(again.ch.forSlot(), { id: 'tok1', on: 0, presence: 0 });
  fs.rmSync(root, { recursive: true, force: true });
});

test('channel: a folder that cannot be moved leaves the session unarmed', () => {
  const root = sandbox();
  const { ch, store, logs } = channel(root);
  S.ensure(root, S.files(LAYOUT));
  // parked/ is a file, so nothing can go into it.
  fs.writeFileSync(path.join(root, S.PARKED), 'x');
  ch.onGame('g1');
  ch.onStrip();
  assert.equal(ch.live(), false);
  assert.equal(ch.forSlot(), null);
  assert.ok(store.v.failed);
  assert.ok(logs.some(l => l.includes('could not arm')));
  ch.onStrip(); // not tried again this session
  assert.equal(logs.filter(l => l.includes('could not arm')).length, 1);
  fs.rmSync(root, { recursive: true, force: true });
});
