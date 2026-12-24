# Changelog

All notable changes to this project are recorded here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project uses [Semantic Versioning](https://semver.org/).

## [Unreleased]

## [0.6.1] - 2026-12-24

### Fixed

- The sound-file signals (reply ready, message received, live action count, the bridge's 30-second presence beat) had never worked on WoW: Forever: the client reports an empty `.wav` as playable, so the addon's self-test turned them off and every reply waited for the next scheduled slot check. The client only plays a file that was on disk when the game started, plays it while it is on disk, and keeps it playable until a restart once it has played. So the bridge now keeps every signal file on disk while the game is closed, moves them all aside into `WoWAI/parked/` once the game is up, writes one back to raise it, and puts them back when the game exits (`bridge/signals.js`). The capture names each game session for this (process id and start time on Windows, the window's process on Linux; macOS doesn't yet, so it keeps working without the signals). The addon asks about no file until a slot written since this login says the files are armed, tests them with `ctl/off.wav` and an alternating `ctl/on-N.wav`, and doesn't trust a file a record's slot number already used this session. `/wow-ai diag` says whether the bridge armed the files. Found, with the first fix, by the author of [#15](https://github.com/chelinho139/wow-ai/pull/15).
- The agent's map pins and routes were invisible with [OpenMap](https://github.com/openmap-world/openmap)'s seamless world map ([#34](https://github.com/chelinho139/wow-ai/issues/34)): the pins were set at a fixed frame level at login, before OpenMap built its map art above it. They now go above the level OpenMap gives (`OpenMapAPI.ArtTopLevel`), checked on each refresh, after combat when the map opens in one. On OpenMap's map a route's stops also show past the zone underneath, placed as OpenMap places its art, so a route across several zones is drawn whole. Cause found and first fix tested by the issue's reporter.
- Linux: the capture works on a Wayland session, with the game under XWayland (Steam/Proton, or Wine). Rootless XWayland refuses reads from the root window, so every frame failed; the capture now reads the game window's own contents when the root can't be read. Under Proton the window is found with `"windowName": "World of Warcraft"`. Contributed and tested on Arch with Proton 10 by its author ([#33](https://github.com/chelinho139/wow-ai/pull/33)).

## [0.6.0] - 2026-12-07

### Added

- A new window, drawn with the game's own art in the manner of [WhisperMessenger](https://github.com/F0rty-Tw0/WhisperMessenger)'s Native WoW HUD (MIT; its line icons are in `addon/WoWAI/Media` with its licence): Blizzard's portrait window with the open chat's icon in the corner and its title, agent and folder beside it, sunken panels for the chat list and the transcript, message bubbles with the tooltip border (yours on the right in the highlight colour, the agent's on the left), red panel buttons, and a message box with a send icon. A client without those frame templates gets a plain dark version of the same layout. `addon/WoWAI/Skin.lua` holds the colours and the pieces.
- Every chat wears an icon, one of the game's own item and spell icons. The addon picks one from the words of the first message (English and Spanish); the agent then names the kind that fits in its first reply (an `ICON: <kind>` line the bridge takes off the reply, asked for on new sessions only). Right-click a chat and pick **Icon...**, or click the picture in the corner, to choose one by hand.
- A settings panel behind the gear in the title bar (`/wow-ai settings`): game context, `/r` to the agent, the long chat box, replies in the game chat, sound and the on-screen notice (both new), highlight colour, window size, text size, chat icon size, and how replies arrive. Its **What's new** page lists what changed since 0.5.0 and opens by itself once after an update.
- While the bridge has not been seen, the transcript gives way to a card that says what the bridge is and the three steps that start it, with Connect on it.
- The bridge puts its version in every slot file, and the addon says so when it differs from its own, in the status line, once in the game chat and under Settings > Connection, with what to run: CurseForge updates the addon but not the bridge.

### Changed

- The chat list shows each chat's last message and how long ago it was, with the unread count as a pill; the trash can appears while the mouse is on the row.
- Clear, Resend and Reload sit at the right end of the status line, above the message box.
- The title bar's X hides the window completely, as the mini bar's X does; the dash minimizes, as Esc does.
- `setup.js` copies the addon's `Media` folder too.

## [0.5.2] - 2026-12-06

### Changed

- The game context cap goes from 900 to 1400 bytes: the talent tree added in 0.5.1 names every talent, which left little room for the quest log. When a context is still over the cap, the talents are sent as tree totals (`Fire 31 / Frost 2`) before anything else is cut.

### Fixed

- Claude chats knew the character only as it was when the chat was created: level, zone, position, talents and quest log never updated. Claude Code ignores a new system prompt on a resumed session, so the bridge now puts the current game context at the top of each message to a resumed Claude session. Codex and Hermes already got it that way.
- The byte cap on the game context cut at a byte, so it could halve the last quest id or a multibyte character (an accented guild or zone name) and send invalid UTF-8. The context is now kept line by line in its existing order: the first line that cannot fit, and every line after it, is dropped, except that the quest log and professions are cut after their last complete entry instead. The format of the context is unchanged.
- Text in non-Latin scripts was cut through the middle of a letter. The automatic chat title capitalized its first byte, which the client's `string.upper` garbles when it belongs to a multibyte letter (a Russian first message gave "□де у меня"); now the whole first letter is capitalized, which the client handles ("где" gives "ГДЕ"). Chat titles and names keep 24 characters instead of 24 bytes, and link tooltips and the `/wow-ai echo short` preview are cut on a whole character.

## [0.5.1] - 2026-12-06

### Changed

- `/r` to the agent is now opt-in: `/wow-ai reply on`. The hook replaced the chat edit boxes' `ProcessChatType`, `SendMessage` and `SendText`, which tainted every line sent from the chat box: protected slash commands (`/tar`) were forbidden ([#29](https://github.com/chelinho139/wow-ai/issues/29)), and inside battlegrounds Forever blocked `SendChatMessage` itself, so `/s`, `/i` and `/raid` all failed with "Interface action failed because of an AddOn". An install that used `/r` this way is told once, with its next reply, that `/r` is the whisper reply again, and turns it back on with the command; `/ai <text>` and the `[reply]` link need no hook. `/wow-ai reply off` gives `/r` back to whispers at once; the chat box stays hooked until a `/reload`.

### Fixed

- Talents in the game context on the Forever client: its talents are a trait tree (`C_Traits`), so the context now lists each tree with its points and the talents bought in it, top of the tree first (for example `Fire 29 (Accelerant 5/5, Ignite 5/5, ...) / Frost 2 (Precision 2/3)`). Ranks the game grants for free are not counted as points. Clients without trait talents still get the classic talent tabs.
- The character line no longer reads `Name on , level 40` when the client reports an empty realm name, as Forever does.

## [0.5.0] - 2026-11-04

### Added

- Linux support: the game under Wine on an X11 session. `bridge/capture_x11.py` (python3 + libX11 through ctypes, no packages) does what `capture.ps1` does, finding the game window by its Wine WM_CLASS (`wow.exe`) and tolerating a few pixels of misalignment. `npm run probe` saves what the capture sees to `bridge/probe.png`. New `capture` keys: `python`, `windowName`, `keepComposited`. `setup.js` looks for the client inside Wine prefixes. See [docs/INSTALL-LINUX.md](docs/INSTALL-LINUX.md).
- Map layers drawn by the agent: numbered route pins joined by lines, quest stops and marks on the world map (zone and continent views), plus a navigator with an arrow and the distance in yards to the next stop that advances as you arrive. The agent's tools append commands to the file in `WOW_AI_MAP_FILE` (set per run), or the agent ends its reply with a ```` ```wowmap ```` block; the system prompt explains both. The bridge validates them, keeps the layers versioned in `state.json` and ships the whole set in the slot files, so nothing is applied twice and a client that lost its saved data gets them back on its next hello. See [docs/MAP.md](docs/MAP.md).
- Herb and ore spawns on the world map from an optional `WoWAI_Nodes` data addon, filtered by your gathering skill. `/wow-ai map` (or `/aimap`) toggles them (`ore`, `herb`, `filter all|skill`) and controls layers and navigation (`show`, `hide`, `nav`, `next`, `prev`, `stop`).
- The game context includes the quest log (quest ids, `*` when ready to turn in); its cap goes from 700 to 900 bytes.
- Ready-made macros: when you ask for a macro, the agent writes it in a ```` ```wowmacro <Name> ```` block and the reply gets a **Create macro** button (or **Update macro** when one with that name exists). A click saves it as an account or character macro and puts it on your cursor to drop on an action bar. It asks before replacing a different macro of yours or saving one that runs code (`/run`, `/script`, `/click`); `/wow-ai macro undo` reverts the last one. The bridge validates the blocks (name up to 16 characters, body up to 255 bytes, 6 per reply), sends them as `macros` on the reply record and keeps a readable copy in the text; blocks after the `TL;DR:` never reach the game-chat summary. Nothing is saved in combat, and the addon never runs a macro.
- macOS support for a native client: `bridge/capture_mac.py` (python3 stdlib only) finds the game window through System Events and grabs its top-left corner with `screencapture`; the bridge starts it on macOS, and `setup.js` recognises a `.app` client under `/Applications/World of Warcraft` and sets `capture.processName` from the bundle. `npm run probe:mac` saves what the capture sees. Contributed and tested live by its author; the decoder is covered by the codec round-trip test.
- **Antigravity** (`agy`, Google's Antigravity CLI) and **Hermes Agent** (`hermes`) next to Claude Code, Codex and Grok: `/wow-ai agent agy` or `hermes`, with their own blocks under `agents` in `config.json`. Hermes prints plain text, so the bridge reads its reply when the process ends (no live progress) and never passes it `--yolo`, even from `extraArgs`. Contributed with captured streams in `tests/agents_test.js` and a live check by their author on Windows. `CODEX_BIN` names the Codex launcher when the one on `PATH` isn't the right one.

### Changed

- The Forever release: the client moved to `_forever_` and its exe to `Wow.exe` (from `_classic_beta_` and `WowB.exe`). `setup.js` looks for `_forever_` first and moves a config still on the beta to it, keeping the other settings. The bridge's banner warns about a beta config when `_forever_` is installed. Defaults and docs follow.
- `setup.js` no longer needs a first login: it installs the addon and slots without an account folder, and the bridge finds the account once the game creates it.

### Fixed

- Re-running `setup.js --wow` with another client copied the addon there but kept the config and built the slots in the old one. The config now moves with it.
- Windows: the capture skips a game running from a different client folder than `addonDir`. Retail's exe is also `Wow.exe`, and the capture stayed attached to the first window it found.
- Codex, Claude or Grok installed with `npm install -g` on Windows were not found behind npm's `.cmd` launchers: current npm shims mention `node.exe` before the program, and the bridge took the first path it saw. It now takes the launcher whatever its name (`.js`, `.exe` or a bare script), and honours `agents.<id>.path` pointing at a `.cmd` or `.bat`.
- Professions in the game context were always empty on Forever: the client only has `C_SkillInfo` (one table per skill line), not the classic `GetNumSkillLines`/`GetSkillLineInfo` globals, which stay as fallback. Child lines that repeat their parent are skipped.

## [0.4.0] - 2026-09-24

This release renames the project from **wow-claude** to **WoW AI** (`wow-ai`) and adds two more agents next to Claude Code. Existing installs: `git pull`, `node setup.js` (it migrates the saved data, removes the old addon and updates `config.json`), then quit and relaunch the game. See "Upgrading from wow-claude" in `docs/INSTALL-WINDOWS.md`.

### Added

- **Short replies in the game chat, the full reply in the window.** The system prompt now goes out on every run (game context or not) and asks the agent to end each reply with a `TL;DR:` block of one or two lines; the bridge splits it off (`protocol.splitSummary`) and sends it as `summary` in the slot record next to the full `text`. The new `/wow-ai echo summary` mode, now the default, prints only those lines under `[Claude · chat]` with the `[open]` link to the whole reply; a reply without the block shows its first two lines and a hint to open the rest. Installs that still had the old `full` default saved move to `summary` once; `/wow-ai echo full` brings the old behaviour back.
- **Codex and Grok Build** next to Claude Code. `bridge/agents.js` holds one entry per agent (its command line, how the prompt is handed over, a parser for its output stream), `agent` in `config.json` is the default, and each chat can pick its own with `/wow-ai agent <name>` or the **Agent...** item in the chat's right-click menu (an `agent=` flag on the strip record and in the reload-path outbox). Bubbles, the game-chat echo and the `/r` header name the agent that answered; sessions are kept per agent and folder, so a chat that switches agent starts a fresh session. Per-agent settings live under `agents.<id>` (`permissionMode`, `allowedTools`, `model`, `path`, `extraArgs`; `networkAccess` for Codex). Codex runs `codex exec --json` in a sandbox chosen from `permissionMode`, with the game context at the top of the prompt since it has no system-prompt flag; Grok runs `grok --prompt-file … --output-format streaming-json` with `--permission-mode dontAsk` and the allowlist translated to its globs (headless Grok runs ordinary commands on its own and blocks dangerous ones unless a rule allows them), or `--always-approve`; `deniedTools` adds deny rules for Claude and Grok. Grok's refused tool calls feed the Allow button like Claude's denials; Codex explains a sandbox-blocked command in its own words. Both were tested live against codex 0.156.1 and Grok Build 1.0.41. The banner lists each agent's executable or what to install, `--agent` picks one for `--inject`, and `npm run test:live -- --agent codex` tries one without the game.
- On Windows the bridge unwraps npm's `.cmd` launchers (Codex, or Claude installed with npm) into the script or native binary they run, instead of spawning through `cmd.exe`, and a run that hits `timeoutMs` is killed together with its child processes.
- `docs/AGENTS.md`: per-agent install, command lines, what each permission mode means, limits, and how to add another agent. `tests/agents_test.js` covers the command lines and each CLI's stream format.
- Claude is told which game and client you are on, your character (name, realm, level, race, class, faction, guild), zone and map coordinates, money, talents and professions. The addon sends these few lines with its hello and again when they change (a `c` flag and an extra field in the strip record), the bridge keeps the latest in `state.json` and passes it to every run with `--append-system-prompt`. `/wow-ai context` shows it, `/wow-ai context off` stops it (and clears the bridge's copy), `"gameContext": false` in `config.json` disables it on the bridge side.
- `docs/WOW-ADDON-PRIMER.md`, a short reference on writing addons and macros for the Forever client, goes into the system prompt with the game context on every run, whatever folder the chat works in. `primerFile` in `config.json` points elsewhere or (`""`) drops it; edits are picked up without a restart.
- Shift-click an item, spell, quest or name while the addon's input box has focus to link it into the message, as in the game chat (hooked on `ChatFrameUtil.InsertLink`, the modern chat code the Forever client runs; the old `ChatEdit_InsertLink` global is used only where that is missing). On send, each link becomes `[Name]` in the text and its tooltip is appended in a "Linked from the game" block, so Claude can read an item's stats or a spell's description. Links typed in the game chat (`/ai … [item]`) get the same treatment.

### Changed

- **Renamed to WoW AI.** The addon is `WoWAI` (saved data `WoWAIDB`, slot addons `WoWAI_S###`, signal files under `Interface\AddOns\WoWAI`), the slash command `/wow-ai` (`/ai`, `/ask`, `/wowai` and the old `/wow-claude` are aliases of it, so `/ai agent codex` works; `/claude` is gone; `/r` stays), the bridge command `wow-ai`, the environment variable `WOW_AI_PROJECT`, the repository `chelinho139/wow-ai`. `node setup.js` migrates an install of the old name: it copies the saved data (chats, settings, session token) to `WoWAI.lua`, removes the `WoWClaude` addon and its slot folders, and rewrites `bridge/config.json` (paths, and Claude's `claudePath`/`model`/`permissionMode`/`allowedTools` moved under `agents.claude`). The bridge still reads a config in the old layout. Re-run `npm link` (after `npm unlink -g wow-claude`) and `/wow-ai bind` if you used them.
- A message typed after `/ai` or `/wow-ai` that starts with a command word (`/ai help me write a macro`, `/ai delete the unused imports`) is sent as a message unless the rest of the line fits that command; before, `delete` would have deleted the chat and `help` printed the help.
- Replies are stored with role `assistant` plus the agent that wrote them, in the addon's history and the bridge's `transcripts.json`; older entries with role `claude` are read as Claude's. The `[reply]`/`[open]` hyperlinks in the game chat use the `wowai:` prefix, and the window's cwd line shows the chat's agent.
- Rename and Folder moved off the bottom row into a small menu that opens when you right-click a chat in the left panel.
- Each chat row has a trash can that deletes the chat after an OK/Cancel confirm; `/wow-ai delete` still deletes without asking.
- Send sits at the right end of the input box instead of at the left of the bottom row.
- The bridge no longer exits when the addon folder is missing from `Interface\AddOns`; it logs one warning and the banner shows `addon : NOT INSTALLED`.

### Fixed

- Reload-mode messages now preserve permission grants for the bridge.
- Outbound wire fields now replace record separators inside user text and context.
- State, transcript, and permission-config writes now use the existing atomic writer.
- Agent parser failures now return a bridge error instead of terminating the bridge.
- Windows paths now keep their drive roots in portable protocol tests and progress labels.
- Non-Windows test runs now skip the PowerShell codec check with a clear message.
- Deleting a chat in game now tells the bridge to forget its transcript and agent session (a `d` strip record), so a later restore no longer brings the chat back. Deletions made while the bridge was away are resent with the next hello.
- On clients where the sound-file self-test fails (an empty `.wav` reports as playable), the addon can't hear the bridge's 30-second presence beats, and the status light went yellow 90 s after every reply, so each new message needed a Reconnect click and burned a slot. In that mode the light now allows for the 10-minute idle slot poll (green up to 12 min without news, "down" after 22), so it stays green while the bridge is running.
- A message sent while the light is not green is now sent automatically once the bridge answers the reconnect, instead of waiting for a second click on Send.

## [0.3.0] - 2026-09-22

First public release.

### Added

- In-game chat window (`/wow-claude`) with multiple chats, each backed by its own persistent Claude Code session, running in parallel up to `maxParallel`.
- Outbound transport: messages drawn as a pixel strip in the top-left corner and decoded by a PowerShell screen capture.
- Inbound transport: a pool of 200 load-on-demand slot addons the bridge writes replies into, plus `Inbox.lua` for the `/reload` fallback.
- Empty-wav signal files for acknowledgements, reply readiness, per-action heartbeats, and a 30-second presence beat that drives the status light.
- Live progress in the working bubble: action count, elapsed time, and the files and commands Claude is touching.
- Replies echoed into the game chat; `/r` replies to Claude when it was the last to message you; `/ai <text>` sends from the chat box.
- **Allow & retry** button when Claude is denied a tool, which appends the rule to `allowedTools` and resumes.
- Per-chat working folder (`/wow-claude cd`, **Folder** button) resolved against the bridge's default folder.
- Bridge-side transcripts and automatic restore of chats after the client wipes addon saved data.
- `wow-claude` command (`npm link`) that uses the folder it is started from as the default project.
- `setup.js` installer: finds the client, copies the addon, writes `config.json`, builds the slot pool.
- Test suite: addon in a Lua VM with a stub client, protocol unit tests, slot-file round trip, codec-to-decoder round trip, and a live inject test.

[Unreleased]: https://github.com/chelinho139/wow-ai/compare/v0.6.1...HEAD
[0.6.1]: https://github.com/chelinho139/wow-ai/compare/v0.6.0...v0.6.1
[0.6.0]: https://github.com/chelinho139/wow-ai/compare/v0.5.2...v0.6.0
[0.5.2]: https://github.com/chelinho139/wow-ai/compare/v0.5.1...v0.5.2
[0.5.1]: https://github.com/chelinho139/wow-ai/compare/v0.5.0...v0.5.1
[0.5.0]: https://github.com/chelinho139/wow-ai/compare/v0.4.0...v0.5.0
[0.4.0]: https://github.com/chelinho139/wow-ai/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/chelinho139/wow-ai/releases/tag/v0.3.0
