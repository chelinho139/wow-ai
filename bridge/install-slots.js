#!/usr/bin/env node
'use strict';
// Creates the reply-slot addons and signal files that the no-reload transport needs.
// WoW only indexes addon folders and files at launch, so run this once, then restart
// the game. Safe to re-run: existing files are left alone.

const fs = require('fs');
const path = require('path');
const S = require('./signals');

const cfg = JSON.parse(fs.readFileSync(path.join(__dirname, 'config.json'), 'utf8'));
const addons = cfg.addonDir;
const N = cfg.slots || 200;
const ACT = cfg.actMax || 60;
const PRESENCE = cfg.presenceMax || 2000;
const iface = cfg.tocInterface || '16001';

if (!fs.existsSync(path.join(addons, 'WoWAI', 'WoWAI.toc'))) {
  console.error('WoWAI addon not found under ' + addons);
  process.exit(1);
}

let made = 0, kept = 0;
function ensure(file, content) {
  if (fs.existsSync(file)) { kept++; return; }
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, content);
  made++;
}

for (let i = 1; i <= N; i++) {
  const name = 'WoWAI_S' + String(i).padStart(3, '0');
  const dir = path.join(addons, name);
  ensure(path.join(dir, name + '.toc'), [
    '## Interface: ' + iface,
    '## Title: WoW AI slot ' + String(i).padStart(3, '0'),
    '## Notes: Reply slot for WoW AI. Load-on-demand; leave it enabled.',
    '## LoadOnDemand: 1',
    '## Dependencies: WoWAI',
    '',
    'Inbox.lua',
    '',
  ].join('\n'));
  ensure(path.join(dir, 'Inbox.lua'), 'WoWAI_SlotData = nil\n');
}

// Signal files (bridge/signals.js): all of them on disk, so the game knows them
// when it starts; the bridge moves them aside once the game is up. Folders a
// bridge left armed (parked/) go back first. Run with the game closed.
const root = path.join(addons, 'WoWAI');
S.restore(root);
const signals = S.ensure(root, S.files({ slots: N, actMax: ACT, presenceMax: PRESENCE }));
made += signals.made;
// The self-test files of older versions.
for (const old of ['absent.wav', 'empty.wav', 'valid.wav']) {
  try { fs.rmSync(path.join(root, 'ctl', old), { force: true }); } catch {}
}

console.log(`slots: ${N}  files created: ${made}  already present: ${kept}`);
if (made > 0) console.log('Now fully quit and relaunch WoW so it sees the new files.');
