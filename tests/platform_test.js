// platform.js: WSL detection, path mapping between WSL and Windows, and the
// capture command each platform gets. All pure: runs the same on any machine.
'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const PL = require('../bridge/platform');

const pure = { useWslpath: false };

test('isWSL: WSL_DISTRO_NAME or a Microsoft kernel on Linux, overridable', () => {
  assert.equal(PL.isWSL({ WSL_DISTRO_NAME: 'Ubuntu' }, 'linux', '6.1.0'), true);
  assert.equal(PL.isWSL({}, 'linux', '6.18.58.1-microsoft-standard-WSL2'), true);
  assert.equal(PL.isWSL({}, 'linux', '6.8.0-45-generic'), false);
  assert.equal(PL.isWSL({ WSL_DISTRO_NAME: 'Ubuntu' }, 'win32', '10.0'), false);
  assert.equal(PL.isWSL({ WOWAI_PLATFORM: 'wsl' }, 'darwin', ''), true);
  assert.equal(PL.isWSL({ WOWAI_PLATFORM: 'linux', WSL_DISTRO_NAME: 'Ubuntu' }, 'linux', 'microsoft'), false);
});

test('toWslPath maps drive paths to /mnt and leaves the rest alone', () => {
  assert.equal(PL.toWslPath('D:\\Games\\World of Warcraft\\_forever_', pure), '/mnt/d/Games/World of Warcraft/_forever_');
  assert.equal(PL.toWslPath('C:/Program Files (x86)/World of Warcraft/', pure), '/mnt/c/Program Files (x86)/World of Warcraft');
  assert.equal(PL.toWslPath('e:\\', pure), '/mnt/e');
  assert.equal(PL.toWslPath('/mnt/d/Games', pure), '/mnt/d/Games');
  assert.equal(PL.toWslPath('D:\\Games', { ...pure, mountRoot: '/win' }), '/win/d/Games');
});

test('toWindowsPath maps /mnt back to a drive and Linux files to the distro share', () => {
  assert.equal(PL.toWindowsPath('/mnt/d/Games/World of Warcraft', pure), 'D:\\Games\\World of Warcraft');
  assert.equal(PL.toWindowsPath('/mnt/c', pure), 'C:\\');
  assert.equal(PL.toWindowsPath('/home/me/wow-ai/bridge/capture.ps1', { ...pure, distro: 'Debian' }),
    '\\\\wsl.localhost\\Debian\\home\\me\\wow-ai\\bridge\\capture.ps1');
});

test('wslWowRoots covers the places setup searches on Windows', () => {
  const roots = PL.wslWowRoots();
  assert.ok(roots.includes('/mnt/c/Program Files (x86)/World of Warcraft'));
  assert.ok(roots.includes('/mnt/d/Games/World of Warcraft'));
  assert.ok(roots.includes('/mnt/d/World of Warcraft'));
});

test('powershellExe: PATH first, then the fixed System32 place', () => {
  const at = set => f => set.has(f);
  assert.equal(PL.powershellExe({ PATH: '/usr/bin:/mnt/c/WINDOWS/System32/WindowsPowerShell/v1.0/' },
    at(new Set(['/mnt/c/WINDOWS/System32/WindowsPowerShell/v1.0/powershell.exe']))), 'powershell.exe');
  const fixed = '/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe';
  assert.equal(PL.powershellExe({ PATH: '/usr/bin' }, at(new Set([fixed]))), fixed);
});

const cap = { cellPx: 4, cellsPerRow: 200, maxRows: 48, intervalMs: 250, processName: 'Wow', python: 'python3' };

test('captureCommand: WSL runs capture.ps1 through Windows PowerShell with a Windows path', () => {
  const [cmd, args, opts] = PL.captureCommand(cap, {
    here: '/home/me/wow-ai/bridge', clientDir: '/mnt/d/Games/World of Warcraft/_forever_',
    platform: 'linux', wsl: true, powershell: 'powershell.exe', winPath: p => 'WIN:' + p,
  });
  assert.equal(cmd, 'powershell.exe');
  assert.equal(args[args.indexOf('-File') + 1], 'WIN:/home/me/wow-ai/bridge/capture.ps1');
  assert.equal(args[args.indexOf('-ProcessName') + 1], 'Wow');
  assert.equal(args[args.indexOf('-ClientFolder') + 1], '_forever_');
  // A killed bridge closes the pipe; the script exits instead of running on in Windows.
  assert.ok(args.includes('-ExitWhenStdinCloses'));
  assert.equal(opts.stdin, 'pipe');
});

test('captureCommand: native Windows keeps stdin ignored', () => {
  const [cmd, args, opts] = PL.captureCommand(cap, { here: 'C:\\r\\bridge', clientDir: 'C:\\w\\_forever_', platform: 'win32', wsl: false });
  assert.equal(cmd, 'powershell.exe');
  assert.ok(!args.includes('-ExitWhenStdinCloses'));
  assert.equal(opts.stdin, 'ignore');
});

test('captureCommand with probe: one capture to a file, on every platform', () => {
  const wsl = PL.captureCommand(cap, { here: '/r/bridge', clientDir: '/w/_forever_', platform: 'linux', wsl: true,
    powershell: 'powershell.exe', winPath: p => 'WIN:' + p, probe: '/r/bridge/probe.png' });
  assert.equal(wsl[1][wsl[1].indexOf('-Probe') + 1], 'WIN:/r/bridge/probe.png');
  assert.ok(!wsl[1].includes('-ExitWhenStdinCloses'));
  assert.equal(wsl[2].stdin, 'ignore');
  const x11 = PL.captureCommand(cap, { here: '/r/bridge', clientDir: '/w/_forever_', platform: 'linux', wsl: false, probe: '/r/p.png' });
  assert.deepEqual(x11[1].slice(-2), ['--probe', '/r/p.png']);
});

test('captureCommand: plain Linux keeps the X11 capture, macOS the mac one', () => {
  const linux = PL.captureCommand(cap, { here: '/r/bridge', clientDir: '/w/_forever_', platform: 'linux', wsl: false });
  assert.equal(linux[0], 'python3');
  assert.match(linux[1][0], /capture_x11\.py$/);
  const mac = PL.captureCommand(cap, { here: '/r/bridge', clientDir: '/w/_forever_', platform: 'darwin', wsl: false });
  assert.match(mac[1][0], /capture_mac\.py$/);
});
