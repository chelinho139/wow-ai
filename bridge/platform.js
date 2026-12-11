'use strict';
// Where the bridge runs versus where the game runs. Usually the same machine and
// OS; under WSL the bridge and the agents run in Linux while the game, its
// window and its files are on Windows (reached through /mnt/<drive>).
//
// Pure where it can be: everything takes its inputs as arguments so the tests
// can ask "what would WSL do" on any machine.

const os = require('os');
const path = require('path');
const { spawnSync } = require('child_process');

// WOWAI_PLATFORM=wsl|linux|win32|darwin overrides detection (tests, odd setups).
function isWSL(env = process.env, platform = process.platform, release = os.release()) {
  if (env.WOWAI_PLATFORM) return env.WOWAI_PLATFORM === 'wsl';
  return platform === 'linux' && (!!env.WSL_DISTRO_NAME || /microsoft/i.test(release));
}

const WIN_DRIVE = /^([a-zA-Z]):[\\/]?(.*)$/;

// D:\Games\World of Warcraft -> /mnt/d/Games/World of Warcraft. Anything that is
// not a drive path is returned unchanged. The pure mapping covers the default
// automount root; wslpath, when there is one, knows a custom root too.
function toWslPath(p, { mountRoot = '/mnt', useWslpath = true } = {}) {
  const m = WIN_DRIVE.exec(String(p || ''));
  if (!m) return p;
  if (useWslpath) {
    try {
      const r = spawnSync('wslpath', ['-u', p], { encoding: 'utf8' });
      if (r.status === 0 && r.stdout.trim()) return r.stdout.trim();
    } catch {}
  }
  const rest = m[2].split('\\').join('/').replace(/\/+$/, '');
  return path.posix.join(mountRoot, m[1].toLowerCase(), rest);
}

// The Windows path of a file seen from WSL: /mnt/d/x -> D:\x, a Linux-side file
// -> \\wsl.localhost\<distro>\... (PowerShell runs scripts from there with
// -ExecutionPolicy Bypass).
function toWindowsPath(p, { mountRoot = '/mnt', useWslpath = true, distro = process.env.WSL_DISTRO_NAME } = {}) {
  if (useWslpath) {
    try {
      const r = spawnSync('wslpath', ['-w', p], { encoding: 'utf8' });
      if (r.status === 0 && r.stdout.trim()) return r.stdout.trim();
    } catch {}
  }
  const rel = path.posix.relative(mountRoot, p);
  const m = /^([a-z])(?:\/(.*))?$/.exec(rel);
  if (!rel.startsWith('..') && m) return `${m[1].toUpperCase()}:\\${(m[2] || '').split('/').join('\\')}`;
  return `\\\\wsl.localhost\\${distro || 'Ubuntu'}${p.split('/').join('\\')}`;
}

// The folders that may hold "World of Warcraft", seen from WSL: the same places
// setup.js searches on Windows.
function wslWowRoots(mountRoot = '/mnt') {
  const d = l => path.posix.join(mountRoot, l);
  return [
    path.posix.join(d('c'), 'Program Files (x86)'), path.posix.join(d('c'), 'Program Files'),
    d('d'), d('e'), path.posix.join(d('d'), 'Games'), path.posix.join(d('e'), 'Games'), path.posix.join(d('c'), 'Games'),
  ].map(r => path.posix.join(r, 'World of Warcraft'));
}

// powershell.exe through WSL interop: on PATH normally, at its fixed place if
// the distro was set not to append the Windows PATH.
function powershellExe(env = process.env, exists = require('fs').existsSync, mountRoot = '/mnt') {
  const dirs = (env.PATH || '').split(':').filter(Boolean);
  if (dirs.some(d => exists(path.posix.join(d, 'powershell.exe')))) return 'powershell.exe';
  const fixed = path.posix.join(mountRoot, 'c', 'Windows', 'System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe');
  return exists(fixed) ? fixed : 'powershell.exe';
}

// What to spawn for the screen capture.
//   Windows and WSL: capture.ps1 (GDI), run by Windows PowerShell.
//   macOS: capture_mac.py (native screencapture). Elsewhere: capture_x11.py (Wine/X11).
// opts: { here, clientDir, platform, wsl, winPath, powershell }
function captureCommand(cap, opts) {
  const { here, clientDir } = opts;
  const platform = opts.platform || process.platform;
  const wsl = opts.wsl !== undefined ? opts.wsl : isWSL();
  if (platform === 'win32' || wsl) {
    const script = path.join(here, 'capture.ps1');
    const exe = wsl ? (opts.powershell || powershellExe()) : 'powershell.exe';
    return [exe, ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', wsl ? (opts.winPath || toWindowsPath)(script) : script,
      '-Cell', String(cap.cellPx), '-Cells', String(cap.cellsPerRow), '-MaxRows', String(cap.maxRows),
      '-IntervalMs', String(cap.intervalMs), '-ProcessName', cap.processName, '-ClientFolder', path.basename(clientDir)]];
  }
  if (platform === 'darwin') {
    const args = [path.join(here, 'capture_mac.py'),
      '--cell', String(cap.cellPx), '--cells', String(cap.cellsPerRow), '--max-rows', String(cap.maxRows),
      '--interval-ms', String(cap.intervalMs), '--process-name', cap.processName];
    if (cap.windowName) args.push('--window-name', cap.windowName);
    return [cap.python || 'python3', args];
  }
  const args = [path.join(here, 'capture_x11.py'),
    '--cell', String(cap.cellPx), '--cells', String(cap.cellsPerRow), '--max-rows', String(cap.maxRows),
    '--interval-ms', String(cap.intervalMs), '--process-name', cap.processName];
  if (cap.windowName) args.push('--window-name', cap.windowName);
  if (cap.keepComposited) args.push('--keep-composited');
  return [cap.python || 'python3', args];
}

module.exports = { isWSL, toWslPath, toWindowsPath, wslWowRoots, powershellExe, captureCommand };
