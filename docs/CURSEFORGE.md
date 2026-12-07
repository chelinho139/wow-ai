# CurseForge listing

The text of the project page at https://www.curseforge.com/wow/addons/ai-agents-chat, kept here so it changes with the releases. Paste the description below into the page's editor, and the file notes into the changelog box when uploading that version's zip.

Summary line (the field under the project name):

> Chat with Claude Code, Codex, Grok, Antigravity or Hermes from inside World of Warcraft: Forever. Needs the companion bridge on your PC.

---

## Description

# WoW AI: chat with your coding agents in game

Chat with the coding agents on your PC (Claude Code, Codex, Grok Build, Antigravity, Hermes) from inside World of Warcraft: Forever. Send a task, keep playing, and get pinged in game when the answer lands. No alt-tabbing, and no /reload per message.

**New in 0.6.0:** a window in the game's own style, an icon on every chat, a settings panel, and a notice when the addon and the bridge are different versions.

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

From 0.6.0 the addon tells you in game when the two don't match, with these steps.

**Full guide, Linux and macOS notes, commands and troubleshooting: https://github.com/chelinho139/wow-ai**

---

## File notes for 0.6.0

For the changelog box of the 0.6.0 upload. The page's last file is 0.5.0, so this covers 0.5.1 and 0.5.2 too.

**0.6.0**

- A new window in the game's own style: the open chat's icon in the corner, a chat list with icons, and message bubbles.
- Every chat wears an icon that fits what it is about, chosen by the agent in its first reply. Right-click a chat and pick Icon to choose another.
- A settings panel behind the gear, for what used to be slash commands only, with a What's new page.
- A clear screen when the bridge is not running, and a notice when the bridge and the addon are different versions.
- **Update the bridge too:** `git pull`, `node setup.js`, `npm start` in the `wow-ai` folder.

**0.5.2**

- Claude chats see your current level, zone, talents and quests, not the ones from when the chat was created.
- A long quest log or talent list is no longer cut off in the middle of an entry.
- Chat titles and names in non-Latin scripts are no longer cut through a letter.

**0.5.1**

- Talents are read from Forever's talent tree, with every talent you bought.
- `/r` to the agent became opt-in, because it blocked `/tar` and battleground chat. It is under Settings > General.
