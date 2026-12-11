#!/usr/bin/env node
'use strict';
// npm run probe: one capture of the game window's corner, saved to bridge/probe.png,
// and whether the strip in it decoded. Uses the same capture as the bridge on
// this platform (capture.ps1 on Windows and under WSL, Python elsewhere) and the
// same settings from config.json.
const fs = require('fs');
const path = require('path');
const { spawnSync } = require('child_process');
const PL = require('./platform');

const HERE = __dirname;
let cfg = {};
try { cfg = JSON.parse(fs.readFileSync(path.join(HERE, 'config.json'), 'utf8')); } catch {}
const cap = Object.assign({ processName: 'Wow', cellPx: 4, cellsPerRow: 200, maxRows: 48, intervalMs: 250 }, cfg.capture || {});
const clientDir = cfg.addonDir ? path.dirname(path.dirname(cfg.addonDir)) : '';
const out = path.join(HERE, 'probe.png');
const [cmd, args] = PL.captureCommand(cap, { here: HERE, clientDir, probe: out });
const r = spawnSync(cmd, args, { stdio: 'inherit', windowsHide: true });
if (r.error) { console.error(`probe could not start (${cmd}): ${r.error.message}`); process.exit(1); }
process.exit(r.status || 0);
