# CurseForge listing

The text of the project page at https://www.curseforge.com/wow/addons/ai-agents-chat, kept here so it changes with the releases. Paste the description below into the page's editor, and the file notes into the changelog box when uploading that version's zip.

Summary line (the field under the project name):

> Chat with Claude Code, Codex, Grok, Antigravity or Hermes from inside World of Warcraft: Forever. Needs the companion bridge on your PC.

---

## Description

# WoW AI: chat with your coding agents in game

Chat with the coding agents on your PC (Claude Code, Codex, Grok Build, Antigravity, Hermes) from inside World of Warcraft: Forever. Send a task, keep playing, and get pinged in game when the answer lands. No alt-tabbing, and no /reload per message.

**New in 0.6.1:** replies show up as soon as the agent finishes, with a live action count while it works, and map routes show on OpenMap's seamless world map.

## What it does

- **Several chats at once.** Each chat is its own agent session with its own project folder, and they run in parallel.
- **A window that looks like it shipped with the game.** Message bubbles, a chat list, and an icon on every chat that fits what the chat is about.
- **You keep playing.** Live progress while the agent works, and a short summary of each reply in the game chat.
- **The agent knows your character** (optional): level, zone, talents, professions and quest log. Shift-click an item, spell or quest into a message and it sees the tooltip.
- **Routes on your map.** The agent can draw numbered routes and marks on the world map, with an arrow to the next stop.
- **Ready-made macros.** Ask for one and the reply has a Create macro button.
- **Settings in game.** The gear in the title bar, or `/wow-ai settings`: what the agent is told, how replies are announced, colour and sizes.

Nothing injects code, reads game memory or generates input. The addon only uses documented addon APIs.

## ⚠ This download is only the in-game half

Addons can't reach the network, so this addon talks to a companion program, the **bridge**, which runs in a terminal on your PC. The addon does nothing without it. Setup takes a few minutes.

You need:

- Windows, Linux (the game under Wine on X11) or macOS
- The game in windowed or borderless mode
- [Node.js](https://nodejs.org/) 22.2 or newer
- At least one agent CLI installed and logged in (for example `claude` or `codex`)

### Install

1. Install the addon with the CurseForge app, or unzip it into `Interface\AddOns`.
2. Get the bridge:

   ```
   git clone https://github.com/chelinho139/wow-ai
   cd wow-ai
   node setup.js --project "C:\path\to\your\project"
   ```

   Setup creates about 15,000 small files in your AddOns folder. That is normal.
3. Fully quit and relaunch WoW (a /reload is not enough) and enable **WoW AI** on the AddOns screen.
4. Start the bridge with `npm start` and leave that window open.
5. In game, type `/wow-ai` and click **Connect**. The light turns green when the bridge answers.

### Updating

CurseForge updates the addon but not the bridge. After an addon update, update the bridge too. In the `wow-ai` folder:

```
git pull
node setup.js
npm start
```

Do this before you start the game, or quit the game completely afterwards and start it again: the bridge's signal files have to be there when the game starts. From 0.6.0 the addon tells you in game when the two halves don't match, with these steps.

**Full guide, Linux and macOS notes, commands and troubleshooting: https://github.com/chelinho139/wow-ai**

---

## File notes for 0.6.1

For the changelog box of the 0.6.1 upload.

**0.6.1**

- Replies show up as soon as the agent finishes, and the action count moves while it works. Until now a reply waited for the addon's next scheduled check, which could be up to a minute away. Works on Windows and Linux; on macOS replies still come in on the regular checks.
- The agent's map routes and marks now show on OpenMap's seamless world map, including stops in the next zone.
- **Update the bridge too:** in the `wow-ai` folder, `git pull`, `node setup.js`, `npm start`. Then quit the game completely and start it again, with the bridge running.
