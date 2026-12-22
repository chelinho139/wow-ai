'use strict';
// The sound-file channel: .wav files under Interface\AddOns\WoWAI that the addon
// asks PlaySoundFile about, so it hears from the bridge without spending a slot.
//
// What the client does (WoW Forever on Windows, measured in game):
//   - a file can only ever play if it was on disk when the game started;
//   - such a file plays while it is on disk, and not while it is gone;
//   - once it has played it stays playable until the game restarts, even deleted;
//   - what is in it doesn't matter: an empty file plays.
// So a file is a one-shot flag per game session, and only files that were there
// at launch can be raised at all. The bridge therefore:
//   - keeps every file on disk between game sessions ("restored"), so the game
//     knows them all when it starts;
//   - "arms" them once the game is up: moves each folder aside into parked/, so
//     every file reads as off (the addon asks about none before it is told);
//   - raises a signal by writing its file again;
//   - puts parked/ back once the game has exited.
// Arming and restoring are folder renames: milliseconds, whatever the file count.
const fs = require('fs');
const path = require('path');
const { SILENT_WAV } = require('./protocol');

const KINDS = ['ctl', 'sig', 'ack', 'act', 'presence'];
const PARKED = 'parked';

// The addon's self-test, in ctl/: OFF is moved aside when arming and never
// written again, so it must read as off. The ON file is written right after
// arming; which one alternates with each arm, so a game started while the files
// were still armed (a session that ended without the bridge putting them back)
// fails the test instead of passing on a file the session before wrote.
const OFF = 'ctl/off.wav';
function onProbe(arms) { return `ctl/on-${arms % 2}.wav`; }

function pad(n, width) { return String(n).padStart(width, '0'); }

// Every signal file, relative to the WoWAI folder, with forward slashes.
function files({ slots, actMax, presenceMax }) {
  const out = [OFF, onProbe(0), onProbe(1)];
  for (let i = 1; i <= slots; i++) {
    out.push(`sig/${pad(i, 3)}.wav`, `ack/${pad(i, 3)}.wav`);
    for (let k = 1; k <= actMax; k++) out.push(`act/${pad(i, 3)}/${pad(k, 2)}.wav`);
  }
  for (let k = 1; k <= presenceMax; k++) out.push(`presence/${pad(k, 4)}.wav`);
  return out;
}

function raise(root, rel) {
  const file = path.join(root, rel);
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, SILENT_WAV);
}

function lower(root, rel) {
  fs.rmSync(path.join(root, rel), { recursive: true, force: true });
}

// Moves every signal folder aside and writes this arm's ON file. A folder already
// parked (an arm the bridge never put back) keeps the parked copy, the full set,
// and what was written since is dropped. Throws if a folder can't be moved or
// removed (a file held open): the caller must then not tell the addon it's armed.
function arm(root, arms) {
  const parked = path.join(root, PARKED);
  fs.mkdirSync(parked, { recursive: true });
  for (const kind of KINDS) {
    const dir = path.join(root, kind);
    const aside = path.join(parked, kind);
    if (!fs.existsSync(dir)) continue;
    if (fs.existsSync(aside)) fs.rmSync(dir, { recursive: true, force: true });
    else fs.renameSync(dir, aside);
  }
  raise(root, onProbe(arms));
}

// Puts the parked folders back, dropping what was raised meanwhile. Files lost
// some other way (an addon update replaces the WoWAI folder) are left to ensure().
function restore(root) {
  const parked = path.join(root, PARKED);
  for (const kind of KINDS) {
    const aside = path.join(parked, kind);
    if (!fs.existsSync(aside)) continue;
    const dir = path.join(root, kind);
    fs.rmSync(dir, { recursive: true, force: true });
    fs.renameSync(aside, dir);
  }
  try { fs.rmdirSync(parked); } catch {}
}

// Creates the missing files among list[from, from + count). Returns where to go
// on and how many it made, so the bridge can spread the work over its event loop.
function ensure(root, list, from = 0, count = list.length) {
  const end = Math.min(list.length, from + count);
  let made = 0;
  const dirs = new Set();
  for (let i = from; i < end; i++) {
    const file = path.join(root, list[i]);
    if (fs.existsSync(file)) continue;
    const dir = path.dirname(file);
    if (!dirs.has(dir)) { fs.mkdirSync(dir, { recursive: true }); dirs.add(dir); }
    fs.writeFileSync(file, Buffer.alloc(0));
    made++;
  }
  return { next: end, made };
}

// The channel as the bridge runs it, following the game the capture reports.
//   root     the WoWAI addon folder
//   layout   { slots, actMax, presenceMax }
//   load()   what persists across bridge restarts (state.signals in state.json):
//            { arms, armedFor, token, presence, failed }; save(obj) stores it
//   log      the bridge's log
// Files are written or removed only while armed for the game running now. The
// game is its id from the capture, '' while there is none, null until the
// capture says (and always without a capture).
function channel({ root, layout, load, save, log, goneMs = 15000, timers = { setTimeout, clearTimeout, setImmediate }, makeToken }) {
  let game = null;
  let goneTimer = null;
  let ensureRun = 0;          // bumped to stop an ensure() in progress
  const token = makeToken || (() => require('crypto').randomBytes(4).toString('hex'));
  const pad3 = (n) => pad(n, 3);

  function live() {
    const s = load();
    return !!(game && s.armedFor === game && s.token);
  }

  // For the slot files: the arm the addon may trust, or null.
  function forSlot() {
    if (!live()) return null;
    const s = load();
    return { id: s.token, on: s.arms % 2, presence: s.presence || 0 };
  }

  function armNow() {
    const arms = (load().arms || 0) + 1;
    ensureRun++;
    try {
      arm(root, arms);
    } catch (e) {
      save({ armedFor: game, arms, failed: e.code || e.message });
      log(`signals: could not arm the files (${e.code || e.message}); replies come by slot checks this game session`);
      return;
    }
    save({ armedFor: game, arms, token: token(), presence: 0 });
    log('signals: armed for this game session');
  }

  // Every file back on disk for the next game start: the parked folders, then
  // whatever is still missing, a few hundred files per turn of the event loop.
  function restoreNow(why) {
    const s = load();
    ensureRun++;
    if (s.armedFor) {
      try { restore(root); } catch (e) { log(`signals: could not put the parked files back (${e.code || e.message})`); }
      log(`signals: put back for the next game start (${why})`);
    }
    save({ arms: s.arms || 0 });
    if (!fs.existsSync(root)) return;
    const run = ++ensureRun;
    const list = files(layout);
    let next = 0, made = 0;
    const step = () => {
      if (run !== ensureRun) return;
      try {
        const r = ensure(root, list, next, 500);
        next = r.next;
        made += r.made;
      } catch (e) {
        log(`signals: could not create the signal files (${e.code || e.message})`);
        return;
      }
      if (next < list.length) timers.setImmediate(step);
      else if (made) log(`signals: ${made} file(s) created; the game knows them from its next start`);
    };
    step();
  }

  // From the capture: the game it attached to, '' when it found none. A new game
  // while the files are armed for another means that one ended unseen: they go
  // back (this session can't use them; the addon's self-test says so). No game
  // for goneMs (none at all at startup) means the session is over: a window the
  // game remakes must not end it, or every file would read as raised.
  function onGame(id) {
    if (id) {
      if (goneTimer) { timers.clearTimeout(goneTimer); goneTimer = null; }
      if (id === game) return;
      game = id;
      const s = load();
      if (s.armedFor && s.armedFor !== id) restoreNow('another game session started');
      return;
    }
    if (game === '' || goneTimer) return;
    goneTimer = timers.setTimeout(() => {
      goneTimer = null;
      game = '';
      restoreNow('the game has exited');
    }, game === null ? 0 : goneMs);
  }

  // A strip was read: the addon is up, so the files can be armed for this session.
  function onStrip() {
    if (game && load().armedFor !== game) armNow();
  }

  function signal(kind, slot, on) {
    if (!live()) return;
    const rel = `${kind}/${pad3(slot)}.wav`;
    try { on ? raise(root, rel) : lower(root, rel); } catch {}
  }

  function resetBeats(slot) {
    if (!live()) return;
    try { lower(root, `act/${pad3(slot)}`); } catch {}
  }

  function beat(slot, k) {
    if (k > layout.actMax || !live()) return;
    try { raise(root, `act/${pad3(slot)}/${pad(k, 2)}.wav`); } catch {}
  }

  // The next presence file. The count starts over with each game session and
  // stops at presenceMax: a file is never raised twice in one session, and past
  // the last one the addon falls back to slot checks.
  function presenceBeat() {
    if (!live()) return;
    const s = load();
    if ((s.presence || 0) >= layout.presenceMax) return;
    s.presence = (s.presence || 0) + 1;
    try { raise(root, `presence/${pad(s.presence, 4)}.wav`); } catch {}
    save(s);
  }

  return { live, forSlot, onGame, onStrip, signal, resetBeats, beat, presenceBeat, game: () => game };
}

module.exports = { KINDS, PARKED, OFF, onProbe, files, raise, lower, arm, restore, ensure, channel };
