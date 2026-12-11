# Installing under WSL (game on Windows, bridge in Linux)

Use this when the game runs on Windows but your projects and agent CLIs live in WSL (WSL 2, any distro). The bridge and the agents run in Linux and work on Linux paths. The game, its window and its files stay on Windows: the bridge reaches the game folder through `/mnt/<drive>` and captures the window with the Windows `capture.ps1`, started through WSL interop. Nothing else needs to be installed on the Windows side.

If you don't need your projects in WSL, the plain [Windows install](INSTALL-WINDOWS.md) is simpler and writes the game files a little faster.

## Requirements

- WSL 2 with **interop on** (the default): `powershell.exe -NoProfile -Command '$PSVersionTable.PSVersion'` run in WSL prints a version.
- World of Warcraft: Forever on Windows, **windowed or borderless**. Exclusive fullscreen blocks the capture.
- In WSL: Node.js 22.2+, git, and at least one agent CLI installed and logged in **inside WSL** (see [AGENTS.md](AGENTS.md)). The bridge runs the Linux ones; a CLI installed only on Windows is not used.

python3 is not needed: under WSL the capture is `capture.ps1`, not the Python one.

## Install

Clone into the Linux filesystem (your home folder), not under `/mnt/c`:

```bash
git clone https://github.com/chelinho139/wow-ai
cd wow-ai
node setup.js --project ~/path/to/the/project
```

`setup.js` detects WSL and looks for the client where the Windows install would, under `/mnt/c/Program Files (x86)`, `/mnt/c/Program Files`, `/mnt/d`, `/mnt/e` and `/mnt/{c,d,e}/Games`. If it can't find yours, pass the client folder. Any of these work:

```bash
node setup.js --wow "/mnt/d/Games/World of Warcraft/_forever_"
node setup.js --wow "/mnt/d/Games/World of Warcraft"          # the client inside it is used
node setup.js --wow 'D:\Games\World of Warcraft\_forever_'    # a path copied from Explorer
```

Inside quotes, write spaces as plain spaces: `"World\ of\ Warcraft"` keeps the backslashes and names a folder that doesn't exist.

**The first run takes several minutes** at `slots: building the reply-slot pool...`. It creates about 15,000 tiny files in the game folder, and each one crosses from WSL to Windows. That happens once; re-runs only create what is missing.

Then fully quit and relaunch WoW, enable *WoW AI* on the AddOns screen, and start the bridge in WSL:

```bash
npm start
```

## Check the capture

`bridge.log` should say `capture: attached to 'World of Warcraft' (pid ...)` within a few seconds. To see what the capture sees, send a message from the game and, while the strip of colored squares is in the top-left corner, run in a second WSL terminal:

```bash
npm run probe
```

It saves the captured corner to `bridge/probe.png` and prints the decoded strip (`"strip": null` means no strip was on screen at that moment).

## How it differs from Windows

- **Capture.** The bridge runs `powershell.exe -File \\wsl.localhost\<distro>\...\capture.ps1 -ExitWhenStdinCloses`. The script exits when the bridge's end of its stdin closes, so stopping or killing the bridge never leaves a PowerShell running on Windows.
- **Files.** The slot files are written through `/mnt`. A reply rewrites all 200 slot files in parallel; that takes about as long as on native Windows (well under a second; most of the cost is NTFS and the antivirus, not WSL) and doesn't block the bridge.
- **Paths.** Chat folders (`/wow-ai cd`, `defaultCwd`) are Linux paths. `bridge/config.json` holds the game paths as `/mnt/...`.
- **One bridge per game.** Don't run a Windows bridge and a WSL bridge against the same client at the same time.

## Troubleshooting

- **`setup failed: ... does not look like a WoW client folder`**: check the path with `ls "/mnt/d/Games/World of Warcraft/_forever_"`; it must list `Interface` and `Wow.exe`. A drive that `ls /mnt` doesn't show isn't mounted in WSL.
- **`capture could not start (powershell.exe)`**: interop is off or the Windows `PATH` isn't appended in this distro. Check `[interop]` in `/etc/wsl.conf` (`enabled = true`); the bridge also tries `/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe` directly.
- **`bridge.log` keeps saying `waiting for Wow window in _forever_`**: the game isn't running, is minimized, or runs from another client folder than the one in `config.json`.
- **`waiting for Wow window` without `in _forever_`**: that is the Linux X11 capture, from a bridge started before WSL support. Update (`git pull`) and restart the bridge.
