-- WoWAI: talk to local coding agents (Claude Code, Codex, Grok) from inside WoW,
-- without reloading.
--
-- The WoW sandbox has no network and no file reads at runtime. Two doors remain open:
--
--   OUT ("pixel" mode): pending messages are drawn as a strip of colored squares in
--        the top-left corner of the screen until the bridge acknowledges them.
--        bridge.js screen-captures that corner and decodes it. Nothing touches the game.
--   IN:  load-on-demand addons read their files from disk at the moment they load.
--        The bridge writes the latest replies for every chat into a pool of pre-made
--        slot addons (WoWAI_S001..S200); we load a fresh slot from a timer.
--        Each slot is single-use per session; a /reload frees them all.
--   Fallback ("reload" mode): SavedVariables + Inbox.lua, a ReloadUI() per step.
--
-- Chats: each chat is its own agent session (like a separate terminal) with its own
-- folder, agent, history and pending message. The bridge runs them in parallel.
-- Everything here is plain addon API. No automation, no memory reading.

local ADDON_NAME = ...
local WoWAI = {}
_G.WoWAI = WoWAI
local Codec = WoWAI_Codec
local Skin = WoWAISkin

local DEFAULT_CWD = "" -- empty = the bridge's configured defaultCwd
local MAX_HISTORY = 200
local MAX_CHATS = 16

local SLOT_COUNT = 200
local SLOT_PREFIX = "WoWAI_S"
local ACT_MAX = 60 -- heartbeat files per message (act/NNN/01..60.wav)
local PRESENCE_MAX = 2000 -- presence/0001..2000.wav, one flipped by the bridge every 30 s
local STRIP_TRIES = 3 -- re-show an unacknowledged message this many times before falling back
local CELL, CELLS_PER_ROW, MAX_ROWS = 4, 200, 48
local STRIP_SECONDS = 40 -- max per message; it leaves the strip as soon as the bridge acknowledges
local POLL_SCHEDULE = { 5, 10, 16, 24, 34, 46, 60, 80, 100, 130, 160, 200, 240, 300 }
local POLL_TAIL = 60
local TICK_SECONDS = 2
local CONNECT_WAIT = 15 -- seconds the Connect button waits for the bridge before giving up
local IDLE_POLL_SECONDS = 600 -- without the sound channel, spend one slot this often while idle to check the bridge
local RS, US = "\30", "\31" -- record / unit separators in the strip payload

local db
local ui = {}
-- Transport state for this UI session. outbound[id] = { chat, cwd, flags, text, sentAt, acked }
local run = { outbound = {} }

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

local function ToHex(s)
	return (s:gsub(".", function(c)
		return string.format("%02x", c:byte())
	end))
end

-- Record fields use control characters as separators, so keep them out of the wire format.
local function Wire(s)
	local value = tostring(s or "")
	return (value:gsub("[\30\31]", " "))
end

-- EditBoxes do not render UI escape sequences, so just make pipes harmless.
local function Display(s)
	return (tostring(s or ""):gsub("|", "¦"))
end

local function Trim(s)
	return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- Text is cut on whole UTF-8 characters: a cut through a multibyte letter shows
-- as a broken glyph in the window and the game chat, and reaches the agent as
-- invalid UTF-8.

-- The first n characters of s.
local function Utf8Head(s, n)
	local count = 0
	for i = 1, #s do
		local b = s:byte(i)
		if b < 128 or b >= 192 then
			count = count + 1
			if count > n then return s:sub(1, i - 1) end
		end
	end
	return s
end

-- At most n bytes of s, backed off to the start of a character.
local function Utf8CutBytes(s, n)
	if #s <= n then return s end
	while n > 0 do
		local b = s:byte(n + 1)
		if b < 128 or b >= 192 then break end
		n = n - 1
	end
	return s:sub(1, n)
end
WoWAI.Utf8CutBytes = Utf8CutBytes -- for the tests

local function FmtDur(sec)
	sec = math.floor(sec or 0)
	if sec < 60 then return sec .. "s" end
	if sec < 3600 then return math.floor(sec / 60) .. "m" .. string.format("%02d", sec % 60) .. "s" end
	return math.floor(sec / 3600) .. "h" .. string.format("%02d", math.floor(sec / 60) % 60) .. "m"
end

-- Last path component of a folder, for labels.
local function FolderName(cwd)
	local name = tostring(cwd or ""):gsub("[\\/]+$", ""):match("([^\\/]+)$")
	return name or ""
end

-- The folder a chat works in: its own, or the bridge's default (the folder the
-- bridge was started from), which the bridge reports in every slot file.
local function ChatFolder(c)
	if c and c.cwd ~= "" then return c.cwd end
	return run.bridgeCwd or ""
end

-- Agents are named by id as the bridge knows them ("claude", "codex", "grok");
-- the bridge lists the ones it has, and its default, in every slot file. A chat
-- with no agent of its own runs on the bridge's default.
local AGENT_NAMES = { claude = "Claude", codex = "Codex", grok = "Grok", agy = "Antigravity", hermes = "Hermes" }

local function AgentName(id)
	id = tostring(id or "")
	if id == "" then return "AI" end
	return AGENT_NAMES[id] or (id:sub(1, 1):upper() .. id:sub(2))
end

local function ChatAgent(c)
	if c and c.agent and c.agent ~= "" then return c.agent end
	return run.bridgeAgent or ""
end

local function ChatAgentName(c)
	return AgentName(ChatAgent(c))
end

-- The name to show on a reply: the agent the bridge says wrote it, else the chat's.
local function ReplyAgentName(c, agent)
	if agent and agent ~= "" then return AgentName(agent) end
	return ChatAgentName(c)
end

-- This addon's version, from its .toc.
local addonVersion
local function AddonVersion()
	if not addonVersion or addonVersion == "" then
		local meta = (C_AddOns and C_AddOns.GetAddOnMetadata) or GetAddOnMetadata
		addonVersion = meta and tostring(meta(ADDON_NAME or "WoWAI", "Version") or "") or ""
	end
	return addonVersion
end
WoWAI.Version = AddonVersion

local function VersionNumber(v)
	local a, b, c = tostring(v or ""):match("^(%d+)%.(%d+)%.(%d+)")
	return a and (tonumber(a) * 1000000 + tonumber(b) * 1000 + tonumber(c)) or nil
end

-- The addon and the bridge are installed apart (CurseForge updates only the
-- addon; "git pull" only the bridge until setup copies the addon over), so one
-- can be left behind. The bridge puts its version in every slot file; one from
-- before it did is "old". Nil while they match or the bridge's is not known yet;
-- otherwise what to tell the player: one line, or with the steps when `long`.
function WoWAI.VersionNote(long)
	local mine, bridge = AddonVersion(), run.bridgeVersion
	if mine == "" or not bridge or bridge == mine then return nil end
	local theirs = bridge == "old" and "an older version" or ("version " .. bridge)
	local a, b = VersionNumber(bridge), VersionNumber(mine)
	if bridge == "old" or not a or not b or a < b then
		if not long then
			return "The bridge is " .. theirs .. ", this addon is " .. mine .. " - update the bridge (Settings > Connection)"
		end
		return "The bridge (the program in the terminal) is " .. theirs .. " and this addon is " .. mine
			.. ". To update the bridge: close its window, open a terminal in the wow-ai folder and run  git pull  then  node setup.js  then  npm start"
	end
	if not long then
		return "This addon (" .. mine .. ") is older than the bridge (" .. bridge .. ") - update the addon (Settings > Connection)"
	end
	return "This addon is version " .. mine .. " and the bridge is " .. bridge
		.. ". To update the addon: run  node setup.js  in the wow-ai folder (or update WoW AI in CurseForge), then quit the game completely and start it again."
end

-- Note the bridge's version from a slot file or the inbox, and say so once in
-- the game chat when it does not match ours.
local function NoteBridgeVersion(data)
	if type(data) ~= "table" then return end
	run.bridgeVersion = (type(data.version) == "string" and data.version ~= "") and data.version or "old"
	if not run.versionSaid then
		local note = WoWAI.VersionNote(true)
		if note then
			run.versionSaid = true
			print("|cff66ccff[WoW AI]|r " .. note)
		end
	end
end

-- The icon a chat wears: the one picked by hand or settled on at its first
-- message, else one that fits its title, else a fixed "random" one. See Skin.lua.
local function ChatIcon(c)
	if not c then return nil end
	return c.icon or Skin.IconFor(c.name, c.id) or Skin.RandomIcon(c.id)
end

local function Contains(list, v)
	for _, x in ipairs(list or {}) do
		if x == v then return true end
	end
	return false
end

-- First few words of a message, as a chat title.
local function AutoTitle(text)
	local words = {}
	for w in tostring(text or ""):gmatch("%S+") do
		w = w:gsub("^[%p]+", ""):gsub("[%p]+$", "")
		if w ~= "" then
			table.insert(words, w)
			if #words >= 5 then break end
		end
	end
	local title = table.concat(words, " ")
	local cut = Utf8Head(title, 24)
	if cut ~= title then title = cut:gsub("%s+%S*$", "") end
	if title == "" then return nil end
	-- Capitalize the whole first character: the client's string.upper handles a
	-- UTF-8 letter ("где" gives "ГДЕ") but garbles its lone first byte ("□де").
	local first = Utf8Head(title, 1)
	return first:upper() .. title:sub(#first + 1)
end

local function NewId()
	return string.format("%x%04x", time() % 0xFFFFFF, math.random(0, 0xFFFF))
end

local function FindChat(id)
	for i, c in ipairs(db.chats) do
		if c.id == id then return c, i end
	end
end

local function ActiveChat()
	return FindChat(db.activeChat)
end

local function AddChat(name, cwd)
	if #db.chats >= MAX_CHATS then return nil end
	local current = ActiveChat()
	local c = {
		id = NewId(),
		name = name or ("Chat " .. (#db.chats + 1)),
		cwd = cwd or (current and current.cwd) or DEFAULT_CWD,
		agent = (current and current.agent) or "",
		history = {},
		unread = 0,
		created = time(),
	}
	table.insert(db.chats, c)
	return c
end

local function AnyPending()
	for _, c in ipairs(db.chats) do
		if c.pendingId then return true end
	end
	return false
end

local function InitDB()
	local upgraded = WoWAIDB ~= nil -- saved data from an earlier version
	WoWAIDB = WoWAIDB or {}
	db = WoWAIDB
	db.settings = db.settings or {}
	local s = db.settings
	if s.autoRefresh == nil then s.autoRefresh = true end
	if s.signal == nil then s.signal = true end
	if s.context == nil then s.context = true end -- tell the agent about the character, zone, etc.
	-- /r to the agent used to be always on and is opt-in now (see HookReplyCommand).
	-- An install from before is told once, with its next reply: there /r is a
	-- whisper to a player again, and the line typed after it was meant for the agent.
	if s.replyHook == nil then
		s.replyHook = false
		s.replyNotice = upgraded or nil
	end
	-- How much of each reply to print in the game chat. "summary" (the agent's
	-- closing TL;DR lines) replaced "full" as the default; an install that still
	-- has the old default saved moves over once, any other choice is kept.
	if not s.echoV2 then
		s.echoV2 = true
		if s.echo == "full" then s.echo = "summary" end
	end
	s.echo = s.echo or "summary"
	s.mode = s.mode or "pixel"
	s.interval = s.interval or 20
	s.cwd = s.cwd or DEFAULT_CWD
	s.width = s.width or 780
	s.height = s.height or 500
	s.highlight = s.highlight or "gold" -- see Skin.ACCENTS
	s.scale = s.scale or 1
	s.textScale = s.textScale or 1 -- every piece of text in the window
	s.iconSize = s.iconSize or 32  -- the chat list's icons, in pixels
	-- What's new is offered after an update, not on a first install.
	if s.seenVersion == nil and not upgraded then s.seenVersion = AddonVersion() end
	if s.sound == nil then s.sound = true end   -- a sound when a reply lands
	if s.notice == nil then s.notice = true end -- and a line on screen, for a chat not in view
	db.lastSeq = db.lastSeq or 0
	-- Chats deleted in game that the bridge hasn't confirmed forgetting yet.
	db.forget = db.forget or {}
	-- Identifies this counter's lifetime. If the saved data is ever reset, a new
	-- session lets the bridge tell "message #1 again" from "message #1, already done".
	if not db.session then
		db.session = string.format("%x%04x%04x", time() % 0xFFFFFF, math.random(0, 0xFFFF), math.random(0, 0xFFFF))
	end
	if not db.chats then
		-- Migrate the single-chat layout into the first chat.
		db.chats = {}
		local c = {
			id = NewId(),
			name = "Chat 1",
			cwd = s.cwd,
			history = db.history or {},
			pendingId = db.pendingId,
			unread = db.unread or 0,
			draft = db.draft,
			created = time(),
		}
		table.insert(db.chats, c)
		db.activeChat = c.id
		db.history, db.pendingId, db.unread, db.draft = nil, nil, nil, nil
	end
	if #db.chats == 0 then AddChat() end
	if not FindChat(db.activeChat) then db.activeChat = db.chats[1].id end
	-- Chats from before agents had names: replies were stored with role "claude".
	for _, c in ipairs(db.chats) do
		c.agent = c.agent or ""
		for _, m in ipairs(c.history or {}) do
			if m.role == "claude" then m.role, m.agent = "assistant", m.agent or "claude" end
		end
	end
end

local function AddHistory(chat, role, text, id, denied, agent, macros)
	table.insert(chat.history, { role = role, text = text, id = id, t = time(), denied = denied, agent = agent, macros = macros })
	while #chat.history > MAX_HISTORY do
		table.remove(chat.history, 1)
	end
end

local function SlotName(i)
	return string.format("%s%03d", SLOT_PREFIX, i)
end

local function SlotNumber(id)
	return ((id - 1) % SLOT_COUNT) + 1
end

---------------------------------------------------------------------------
-- Reload plumbing (fallback path)
---------------------------------------------------------------------------

local function SafeReload()
	if InCombatLockdown() then
		WoWAI.reloadAfterCombat = true
		if ui.status then
			ui.status:SetText("In combat - will reload as soon as it ends")
		end
		return
	end
	ReloadUI()
end

-- ReloadUI() only works from a hardware event (a keypress or click), never from
-- a timer. So the automatic reload piggybacks on the player's own next keypress
-- once the interval has elapsed. The key still reaches the game normally.
local keyCatcher = CreateFrame("Frame", "WoWAIKeyCatcher", UIParent)
keyCatcher:Hide()
keyCatcher:EnableKeyboard(true)
keyCatcher:SetScript("OnKeyDown", function(self, key)
	if db and AnyPending() and db.settings.autoRefresh
		and GetTime() >= (WoWAI.nextAutoRefresh or 0)
		and not InCombatLockdown() then
		self:Hide()
		ReloadUI()
	end
end)

-- Arm the keypress reload. In pixel mode this is only used once the slot pool
-- is exhausted (a reload frees every slot) or the slots are not installed.
function WoWAI.ArmAutoRefresh()
	keyCatcher:Hide()
	if not AnyPending() or not db.settings.autoRefresh then return end
	if db.settings.mode == "pixel" and not (run.slotsExhausted or run.slotsMissing or run.pixelFailed) then return end
	-- Propagation can't be changed in combat. Never show the catcher without it,
	-- or it would eat every keypress. PLAYER_REGEN_ENABLED re-arms after combat.
	if not keyCatcher.propagates then
		if InCombatLockdown() or not keyCatcher.SetPropagateKeyboardInput then return end
		keyCatcher:SetPropagateKeyboardInput(true)
		keyCatcher.propagates = true
	end
	WoWAI.nextAutoRefresh = GetTime() + db.settings.interval
	keyCatcher:Show()
end

---------------------------------------------------------------------------
-- Pixel strip (out)
---------------------------------------------------------------------------

local strip
local cellPool = {}

local function EnsureStrip()
	if strip then return strip end
	strip = CreateFrame("Frame", "WoWAIStrip", UIParent)
	strip:SetFrameStrata("TOOLTIP")
	strip:SetFrameLevel(10000)
	-- Scale so that one UI unit is exactly one physical pixel (see Blizzard's PixelUtil).
	local physH = 1080
	if GetPhysicalScreenSize then
		local _, h = GetPhysicalScreenSize()
		physH = h or physH
	end
	if strip.SetIgnoreParentScale then strip:SetIgnoreParentScale(true) end
	strip:SetScale(768 / physH)
	strip:SetPoint("TOPLEFT", UIParent, "TOPLEFT", 0, 0)
	strip:SetSize(CELLS_PER_ROW * CELL, MAX_ROWS * CELL)
	strip:Hide()
	return strip
end

local function HideStrip()
	if strip then strip:Hide() end
	run.stripShown = nil
end

local function ShowStrip(id, payload)
	local cells = Codec.Encode(id % 65536, payload)
	local s = EnsureStrip()
	local rows = math.ceil(#cells / CELLS_PER_ROW)
	local total = rows * CELLS_PER_ROW
	for i = 1, total do
		local t = cellPool[i]
		if not t then
			t = s:CreateTexture(nil, "OVERLAY")
			t:SetSize(CELL, CELL)
			local c = (i - 1) % CELLS_PER_ROW
			local r = math.floor((i - 1) / CELLS_PER_ROW)
			t:SetPoint("TOPLEFT", s, "TOPLEFT", c * CELL, -r * CELL)
			cellPool[i] = t
		end
		local cr, cg, cb = Codec.CellColor(cells[i] or 0)
		t:SetColorTexture(cr, cg, cb, 1)
		t:Show()
	end
	for i = total + 1, #cellPool do
		cellPool[i]:Hide()
	end
	s:Show()
	run.stripShown = true
end

-- Record: session, chat, id, cwd, flags, name, [context,] text. Several records
-- per frame. The context field is only present when the flags carry "c", so the
-- bridge can tell it from a separator inside the text.
local function RecordFor(id, rec)
	local flags = Wire(rec.flags)
	local fields = { Wire(db.session), Wire(rec.chat), tostring(id), Wire(rec.cwd), flags, Wire(rec.name) }
	if rec.ctx ~= nil then
		fields[5] = flags == "" and "c" or (flags .. ";c")
		table.insert(fields, Wire(rec.ctx))
	end
	table.insert(fields, Wire(rec.text))
	return table.concat(fields, US)
end

-- Redraw the strip from every outbound message the bridge hasn't acknowledged.
local function RefreshStrip()
	local ids = {}
	for id, rec in pairs(run.outbound) do
		if not rec.acked then table.insert(ids, id) end
	end
	if #ids == 0 then
		HideStrip()
		return
	end
	table.sort(ids)
	-- Newest first; drop the oldest if the frame would overflow.
	local parts, size, latest = {}, 0, ids[#ids]
	for i = #ids, 1, -1 do
		local r = RecordFor(ids[i], run.outbound[ids[i]])
		if size + #r + 1 > Codec.MAX_PAYLOAD then break end
		table.insert(parts, 1, r)
		size = size + #r + 1
	end
	ShowStrip(latest, table.concat(parts, RS))
end

---------------------------------------------------------------------------
-- Signals and slots (in)
---------------------------------------------------------------------------

-- Optional cheap poll: whether PlaySoundFile would play a .wav the bridge writes
-- (sig/NNN.wav when reply NNN is ready, ack/, act/, presence/). This client only
-- plays a file that was on disk when the game started, plays it while it is on
-- disk, keeps it playable until the game restarts once it has played, and plays
-- an empty file too. So the bridge keeps every file on disk between game
-- sessions, moves them all aside once the game is up ("arms" them) and writes one
-- back to raise it; each file is one signal per game session (bridge/signals.js).
-- Nothing is asked about until a slot written since this login says the files
-- are armed: asking about a file still on disk would make it read as raised for
-- the rest of the session. Self-disables if it misbehaves.
local signalAvailable = type(PlaySoundFile) == "function"
local signalStats = { checks = 0, hits = 0, lastHit = nil }

local function SignalPath(kind, id)
	return string.format("Interface\\AddOns\\WoWAI\\%s\\%03d.wav", kind, SlotNumber(id))
end

-- Asks the client, whatever the arming: only the self-test calls this directly.
local function Playable(path)
	signalStats.checks = signalStats.checks + 1
	local ok, willPlay, handle = pcall(PlaySoundFile, path, "Master")
	if not ok then
		signalAvailable = false
		signalStats.error = tostring(willPlay)
		return false
	end
	if willPlay and handle then pcall(StopSound, handle) end
	if willPlay then
		signalStats.hits = signalStats.hits + 1
		signalStats.lastHit = GetTime()
	end
	return willPlay and true or false
end

local function SoundValid(path)
	if not run.signalsArmed or not signalAvailable or not db.settings.signal then return false end
	return Playable(path)
end

local function CheckSignal(kind, id)
	if run.signalUnreliable or (run.spent and run.spent[kind .. id]) then return false end
	return SoundValid(SignalPath(kind, id))
end

-- A record about to go up: if a file it will be signalled through already reads
-- as raised, an earlier record with the same slot number used it this game
-- session (ids wrap at SLOT_COUNT), and it would answer at once. Not trusted for
-- this record, which then waits for its slot checks instead.
local function NoteSpent(id)
	for _, kind in ipairs({ "ack", "sig" }) do
		if SoundValid(SignalPath(kind, id)) then
			run.spent = run.spent or {}
			run.spent[kind .. id] = true
		end
	end
end

-- Heartbeat: the bridge flips act/NNN/kk.wav for the k-th action of message NNN.
local function ActPath(id, k)
	return string.format("Interface\\AddOns\\WoWAI\\act\\%03d\\%02d.wav", SlotNumber(id), k)
end

local function StartActivity(chat, id)
	local a = { next = 1, count = 0, startedAt = GetTime() }
	-- The bridge can't have written anything yet, so a valid first file means the
	-- client cached this slot number's files from an earlier use: don't trust them.
	if SoundValid(ActPath(id, 1)) then a.unreliable = true end
	run.act = run.act or {}
	run.act[chat.id] = a
end

-- Returns true if the counter moved.
local function PollActivity(chat)
	local a = run.act and run.act[chat.id]
	if not a or a.unreliable or not chat.pendingId then return false end
	local moved = false
	for _ = 1, 3 do
		if a.next > ACT_MAX then break end
		if not SoundValid(ActPath(chat.pendingId, a.next)) then break end
		a.count = a.count + 1
		a.next = a.next + 1
		a.last = GetTime()
		moved = true
	end
	return moved
end

-- Bridge presence. Evidence the bridge is alive comes from several places:
-- presence beats, acks, slot data (which carries the bridge's clock), replies.
local function NotedBridge(at)
	at = at or GetTime()
	if not run.bridgeSeen or at > run.bridgeSeen then run.bridgeSeen = at end
	run.pixelFailed = nil
end

local function PresencePath(k)
	return string.format("Interface\\AddOns\\WoWAI\\presence\\%04d.wav", k)
end

-- Valid presence files form a prefix 1..k, so a binary search finds the head.
local function FindPresenceHead()
	local lo, hi = 0, PRESENCE_MAX
	while lo < hi do
		local mid = math.ceil((lo + hi) / 2)
		if SoundValid(PresencePath(mid)) then lo = mid else hi = mid - 1 end
	end
	return lo
end

-- Whether the 30-second presence beats can reach us: the files armed for this
-- game session and the self-test passed, and beats left (a session has
-- PRESENCE_MAX, about 16 hours). When they can't (or signal checks are turned
-- off), the only evidence of the bridge is a slot read: the idle poll below and
-- the replies themselves.
local function PresenceWorks()
	return signalAvailable and db ~= nil and db.settings.signal and run.signalsArmed ~= nil
		and not (run.presence and run.presence.last >= PRESENCE_MAX)
end

local function PollPresence()
	if not PresenceWorks() then return end
	run.presence = run.presence or { last = FindPresenceHead() }
	local p = run.presence
	for _ = 1, 3 do
		if p.last >= PRESENCE_MAX then break end
		local k = p.last + 1
		if not SoundValid(PresencePath(k)) then break end
		p.last = k
		p.beats = (p.beats or 0) + 1
		NotedBridge()
	end
end

-- Returns state ("ok" | "stale" | "down" | "unknown"), a color and a description.
-- With presence beats the bridge is heard from every 30 s, so 90 s of silence is
-- suspicious. Without them the addon only hears from it every IDLE_POLL_SECONDS,
-- so the windows have to be wider or the light could never stay green between
-- messages and every reply would be followed by a Reconnect.
function WoWAI.BridgeState()
	local seen = run.bridgeSeen
	if not seen then
		return "unknown", 0.6, 0.6, 0.6, "Bridge: not seen yet this session"
	end
	local age = GetTime() - seen
	local okFor, staleFor = 90, 300
	if not PresenceWorks() then
		okFor, staleFor = IDLE_POLL_SECONDS + 120, IDLE_POLL_SECONDS * 2 + 120
	end
	if age < okFor then
		return "ok", 0.2, 0.9, 0.3, "Bridge: connected (seen " .. FmtDur(age) .. " ago)"
	elseif age < staleFor then
		return "stale", 0.95, 0.8, 0.2, "Bridge: last seen " .. FmtDur(age) .. " ago"
	end
	return "down", 0.9, 0.25, 0.25, "Bridge: not seen for " .. FmtDur(age) .. " - is the bridge running?"
end

-- Same icons the friends list uses for online / away / busy / offline.
local STATE_COLOR = { ok = "ok", stale = "warn", down = "danger", unknown = "off" } -- names in Skin.C

function WoWAI.UpdateDot()
	local state, _, _, _, tip = WoWAI.BridgeState()
	if run.pixelFailed then state = "down" end
	if not signalAvailable and signalStats.selftest then
		tip = tip .. "\n(sound-file channel unavailable: " .. signalStats.selftest .. "; using slot checks only)"
	end
	for _, dot in ipairs({ ui.dot, ui.miniDot }) do
		if dot then
			Skin.Tint(dot, Skin.C[STATE_COLOR[state] or "off"])
			dot.tip = tip
		end
	end
end

-- Connected = the bridge has been seen recently. In pixel mode, sending needs this;
-- until then the Connect button takes the Send button's place. The reload
-- transport has no idea whether the bridge is there, so it never gates.
function WoWAI.IsConnected()
	if not db or db.settings.mode ~= "pixel" then return true end
	return WoWAI.BridgeState() == "ok" and not run.pixelFailed
end

-- Connect button: say hello to the bridge (it acks, refreshes the slots and
-- offers a restore), ignoring SayHello's throttle so a click always does something.
function WoWAI.Connect()
	if db.settings.mode ~= "pixel" then
		SafeReload()
		return
	end
	run.lastHelloAt = nil
	run.pixelFailed = nil
	run.connectFailed = nil
	run.connectingAt = GetTime()
	WoWAI.SayHello()
end

-- One word for the connection state, so Tick can tell when it changed.
local function ConnectionKey()
	if WoWAI.IsConnected() then return "ok" end
	if run.connectingAt then return "connecting" end
	if run.connectFailed then return "failed" end
	return WoWAI.BridgeState()
end

-- Called every tick: time out a Connect attempt, and redraw when the state flips
-- (light, button, status line, placeholder) without redrawing every tick.
function WoWAI.CheckConnection()
	if run.connectingAt then
		if WoWAI.IsConnected() then
			run.connectingAt, run.connectFailed = nil, nil
			-- A message typed while disconnected goes out now, without a second click,
			-- as long as the same chat is still in front and free.
			local queued = run.sendOnConnect
			run.sendOnConnect = nil
			local c = queued and ActiveChat()
			if c and c.id == queued.chat and not c.pendingId then
				if ui.input and Trim(ui.input:GetText() or "") == queued.text then ui.input:SetText("") end
				WoWAI.Send(queued.text, queued.allow)
			end
		elseif GetTime() - run.connectingAt > CONNECT_WAIT then
			run.connectingAt, run.connectFailed = nil, true
			run.sendOnConnect = nil -- the text is still in the box
		end
	elseif run.connectFailed and WoWAI.IsConnected() then
		run.connectFailed = nil
	end
	local key = ConnectionKey()
	if key ~= run.connKey then
		run.connKey = key
		WoWAI.Render()
	end
end

-- Swap Send and Connect depending on the state; part of UpdateStatus.
function WoWAI.UpdateConnect()
	if not ui.connect or not ui.send then return end
	local connected = WoWAI.IsConnected()
	ui.send:SetShown(connected)
	ui.connect:SetShown(not connected)
	if ui.layoutComposer then ui.layoutComposer(connected) end
	-- While the bridge is away the transcript gives way to a card that says what
	-- to start; "Show the chat" puts it aside until the next time.
	if ui.connectCard then
		if connected then ui.cardAside = nil end
		local show = not connected and not ui.cardAside
		ui.connectCard:SetShown(show)
		ui.scroll:SetShown(not show)
	end
	if connected then return end
	for _, b in ipairs({ ui.connect, ui.cardConnect }) do
		if run.connectingAt then
			b:SetText("Connecting...")
			b:Disable()
		else
			b:SetText(WoWAI.BridgeState() == "stale" and "Reconnect" or "Connect")
			b:Enable()
		end
	end
end

-- Prove the channel works this game session before trusting it for presence,
-- heartbeats and readiness signals: ctl/off.wav, moved aside when the bridge
-- armed the files, must read as off, and ctl/on-N.wav, written right after,
-- as on. Which ON file alternates with each arm, so a game started while the
-- files were still armed (not put back since the last session) fails here.
local function SelfTestSignals(on)
	signalAvailable = type(PlaySoundFile) == "function"
	if not signalAvailable then
		signalStats.selftest = "PlaySoundFile missing"
		return
	end
	local offPlays = Playable("Interface\\AddOns\\WoWAI\\ctl\\off.wav")
	local onPlays = signalAvailable and Playable(string.format("Interface\\AddOns\\WoWAI\\ctl\\on-%d.wav", on))
	if not signalAvailable then
		signalStats.selftest = "PlaySoundFile failed"
	elseif offPlays then
		signalAvailable = false
		signalStats.selftest = "a file the bridge moved aside still reports as playable"
	elseif not onPlays then
		signalAvailable = false
		signalStats.selftest = "a file the bridge wrote reports as unplayable: were the files there when the game started? Quit the game with the bridge running, then start it again"
	else
		signalStats.selftest = "passed"
	end
end

-- A slot saying the bridge armed the files for this game session. Only a slot
-- written since this login counts: one left from an earlier session, read
-- before the bridge has seen this one, would have us ask about files that are
-- all still on disk.
local function NoteSignals(data)
	local s = type(data) == "table" and data.signals
	if type(s) ~= "table" or type(s.id) ~= "string" or s.id == "" or s.id == run.signalsArmed then return end
	if type(data.now) ~= "number" or data.now < (run.loginAt or 0) then return end
	if not db.settings.signal then return end
	run.signalsArmed = s.id
	run.spent = nil
	run.presence = type(s.presence) == "number" and { last = s.presence } or nil
	SelfTestSignals(tonumber(s.on) or 0)
end

local function ActivityLine(chat)
	local a = run.act and run.act[chat.id]
	local now = GetTime()
	local started = (a and a.startedAt) or run.sentAt or now
	local s = "running " .. FmtDur(now - started)
	if a and not a.unreliable then
		s = s .. " - " .. a.count .. (a.count == 1 and " action" or " actions")
		if a.last then
			local quiet = now - a.last
			s = s .. ", last " .. FmtDur(quiet) .. " ago"
			if quiet > 120 then s = s .. " (quiet for a while - stuck? /wow-ai cancel)" end
		elseif now - started > 60 then
			s = s .. ", no activity seen yet"
		end
	end
	return s
end

local function FreeSlot()
	for i = 1, SLOT_COUNT do
		local name = SlotName(i)
		if not C_AddOns.IsAddOnLoaded(name) then
			return name
		end
	end
end

local function ScheduleNextPoll()
	local idx = (run.polls or 0) + 1
	local t = POLL_SCHEDULE[idx]
	if not t then
		t = POLL_SCHEDULE[#POLL_SCHEDULE] + POLL_TAIL * (idx - #POLL_SCHEDULE)
	end
	run.nextPollAt = (run.sentAt or GetTime()) + t
end

local Finish -- defined below

-- The bridge has read this record: whatever game context rode on it is now
-- what the bridge knows, so later messages only carry it again if it changes.
local function NoteAcked(rec)
	rec.acked = true
	if rec.ctx ~= nil then run.contextSent = rec.ctx end
end

local function MarkAcked(id)
	local rec = run.outbound[id]
	if rec and not rec.acked then
		NoteAcked(rec)
		RefreshStrip()
	end
	NotedBridge()
end

-- Dispatch a list of reply records to the chats waiting for them.
local function ApplyReplies(replies)
	local matched = false
	for _, r in ipairs(replies or {}) do
		local c = FindChat(r.chat)
		if c and c.pendingId and r.id == c.pendingId then
			matched = true
			MarkAcked(r.id)
			local denied = type(r.denied) == "table" and #r.denied > 0 and r.denied or nil
			if r.status == "done" then
				-- The agent knows what the chat is about better than the first message's
				-- words do; only an icon picked by hand outranks its choice.
				if type(r.icon) == "string" and c.iconBy ~= "hand" then
					local icon = Skin.IconOfKind(r.icon, c.id)
					if icon then c.icon, c.iconBy = icon, "agent" end
				end
				Finish(c, "assistant", r.text or "", denied, r.agent, r.summary, WoWAI.CleanMacros(r.macros))
			elseif r.status == "error" then
				Finish(c, "system", "Bridge error: " .. tostring(r.text), denied)
			elseif r.status == "working" then
				c.progress = r.text
			end
		end
	end
	return matched
end

-- The bridge keeps every chat's transcript. After the client wipes our saved data,
-- it sends them back once, addressed to our new session token.
local function ImportRestore(r)
	if type(r) ~= "table" or r.token ~= db.session or db.restored then return end
	db.restored = true
	local added = 0
	local current = ActiveChat()
	for _, rc in ipairs(r.chats or {}) do
		-- Skip chats deleted here that the bridge hasn't been told about yet.
		if type(rc) == "table" and rc.id and not FindChat(rc.id) and not db.forget[rc.id] and #db.chats < MAX_CHATS then
			local chat = {
				id = rc.id,
				name = (rc.name and rc.name ~= "") and rc.name or ("Chat " .. (#db.chats + 1)),
				cwd = rc.cwd or DEFAULT_CWD,
				agent = "",
				history = {},
				unread = 0,
				created = time(),
			}
			for _, m in ipairs(rc.messages or {}) do
				local role, agent = m.role, m.agent
				if role == "claude" then role, agent = "assistant", agent or "claude" end -- an older bridge's transcript
				if agent == "" then agent = nil end
				table.insert(chat.history, { role = role, text = m.text, id = m.id, t = m.t, agent = agent })
			end
			-- Keep the chat we're currently using last so it stays where it was.
			table.insert(db.chats, math.max(1, #db.chats), chat)
			added = added + 1
		end
	end
	run.restoring = nil
	if added > 0 then
		if current and #current.history <= 2 then
			for _, ch in ipairs(db.chats) do
				if ch ~= current and ch.name == current.name then current.name = "New chat" end
			end
		end
		AddHistory(current, "system", "Restored " .. added .. " chat(s) from the bridge after the game reset the saved data.")
		WoWAI.RenderChatList()
	end
end

local function TryLoadSlot(why)
	local name = FreeSlot()
	if not name then
		run.slotsExhausted = true
		WoWAI.ArmAutoRefresh()
		WoWAI.UpdateStatus()
		return
	end
	WoWAI_SlotData = nil
	local loaded, reason = C_AddOns.LoadAddOn(name)
	if not loaded then
		run.slotError = reason
		if reason == "MISSING" or reason == "DISABLED" then
			run.slotsMissing = true
			WoWAI.ArmAutoRefresh()
		end
		WoWAI.UpdateStatus()
		return
	end
	run.polls = (run.polls or 0) + 1
	ScheduleNextPoll()
	local data = WoWAI_SlotData
	if type(data) == "table" and type(data.now) == "number" then
		-- The bridge's clock and ours are the same machine; translate to GetTime().
		NotedBridge(GetTime() - (time() - data.now))
	end
	if type(data) == "table" and type(data.cwd) == "string" and data.cwd ~= "" then run.bridgeCwd = data.cwd end
	NoteSignals(data)
	NoteBridgeVersion(data)
	if type(data) == "table" then
		if type(data.agent) == "string" and data.agent ~= "" then run.bridgeAgent = data.agent end
		if type(data.agents) == "table" and #data.agents > 0 then run.bridgeAgents = data.agents end
	end
	local matched = ApplyReplies(type(data) == "table" and data.replies or nil)
	if type(data) == "table" and data.restore then ImportRestore(data.restore) end
	if type(data) == "table" and data.map and WoWAIMap then WoWAIMap.Sync(data.map) end
	if why == "signal" and not matched then
		run.signalUnreliable = true
	end
	WoWAI.Render()
end

local function Tick()
	if not db then return end
	local now = GetTime()
	PollPresence()
	-- Without presence beats, the only evidence is a slot read; spend one every
	-- IDLE_POLL_SECONDS while idle so the light still reflects reality (and stays
	-- green while the bridge is up: BridgeState allows for this interval).
	if not PresenceWorks() and db.settings.mode == "pixel" and not AnyPending()
		and now - (run.lastIdlePoll or -1e9) >= IDLE_POLL_SECONDS then
		run.lastIdlePoll = now
		TryLoadSlot("idle")
	end
	WoWAI.UpdateDot()
	WoWAI.CheckConnection()
	if db.settings.mode ~= "pixel" then return end
	local changed = false
	if run.helloPollAt and now >= run.helloPollAt then
		run.helloPollAt = nil
		TryLoadSlot("hello")
		-- Whatever that slot held, the wait is over.
		if run.restoring then
			run.restoring = nil
			WoWAI.Render()
		end
	end
	if run.restoring and now - run.restoring > 25 then
		run.restoring = nil
		WoWAI.Render()
	end
	for id, rec in pairs(run.outbound) do
		if not rec.acked and CheckSignal("ack", id) then
			NoteAcked(rec)
			changed = true
			NotedBridge()
		end
		-- A hello only needs the bridge to have been seen; it never escalates.
		-- A forget is the same, but the bridge must have been seen a moment after
		-- the record went up, so it had a chance to read it.
		if (rec.hello or rec.forget) and not rec.acked and run.bridgeSeen and run.bridgeSeen >= rec.sentAt + (rec.forget and 2 or 0) then
			NoteAcked(rec)
			changed = true
		end
		if rec.acked then
			if rec.forget then db.forget[rec.forget] = nil end
			run.outbound[id] = nil
			changed = true
		elseif rec.hello and now - rec.sentAt >= 20 then
			run.outbound[id] = nil
			changed = true
		elseif now - rec.sentAt >= STRIP_SECONDS then
			rec.tries = (rec.tries or 1) + 1
			if rec.tries <= STRIP_TRIES then
				-- Nobody picked it up: show it again.
				rec.sentAt = now
				changed = true
			elseif rec.forget then
				-- The bridge is away; db.forget keeps it for the next hello.
				run.outbound[id] = nil
				changed = true
			else
				-- Give up on pixels for this message; the reload path still has it.
				run.outbound[id] = nil
				run.pixelFailed = true
				changed = true
				WoWAI.ArmAutoRefresh()
			end
		end
	end
	if changed then
		RefreshStrip()
		WoWAI.UpdateStatus()
	end
	if not AnyPending() then return end
	local moved = false
	for _, c in ipairs(db.chats) do
		if c.pendingId and PollActivity(c) then moved = true end
	end
	if moved then WoWAI.Render() end
	for _, c in ipairs(db.chats) do
		if c.pendingId and CheckSignal("sig", c.pendingId) then
			TryLoadSlot("signal")
			return
		end
	end
	if run.nextPollAt and now >= run.nextPollAt then
		TryLoadSlot("schedule")
	end
end

-- Pull whatever bridge.js last wrote into Inbox.lua (the reload path).
local function ProcessInbox()
	local inbox = WoWAI_Inbox
	if type(inbox) ~= "table" then return end
	if type(inbox.cwd) == "string" and inbox.cwd ~= "" then run.bridgeCwd = inbox.cwd end
	-- Inbox.lua is whatever the bridge last wrote, perhaps days ago by an older
	-- one; only on the reload path, where it was written for this reload, does it
	-- say which bridge is running.
	if db.settings.mode ~= "pixel" then NoteBridgeVersion(inbox) end
	if type(inbox.agent) == "string" and inbox.agent ~= "" then run.bridgeAgent = inbox.agent end
	if type(inbox.agents) == "table" and #inbox.agents > 0 then run.bridgeAgents = inbox.agents end
	ApplyReplies(inbox.replies)
	if inbox.restore then ImportRestore(inbox.restore) end
	if inbox.map and WoWAIMap then WoWAIMap.Sync(inbox.map) end
end

Finish = function(chat, role, text, denied, agent, summary, macros)
	AddHistory(chat, role, text, chat.pendingId, denied, agent, macros)
	chat.pendingId = nil
	chat.progress = nil
	if run.act then run.act[chat.id] = nil end
	NotedBridge()
	local visible = ui.frame and ui.frame:IsShown() and db.activeChat == chat.id
	if not visible then
		chat.unread = (chat.unread or 0) + 1
	end
	if not AnyPending() then
		keyCatcher:Hide()
	end
	if visible and ui.input and chat.draft and chat.draft ~= "" then
		ui.input:SetText(chat.draft)
		chat.draft = nil
	end
	WoWAI.Render()
	WoWAI.Notify(chat, text, agent, summary)
end

---------------------------------------------------------------------------
-- Game context and links
---------------------------------------------------------------------------

-- The agent only sees text, so two things about the game are spelled out for it:
-- who is asking (the character, where they are; sent with the hello and again
-- when it changes, and put into the agent's system prompt by the bridge), and
-- what the player shift-clicked into the message (item, spell and quest links
-- are meaningless markup to the agent; their tooltips are what the player sees).
-- Every game API here is optional: whatever the client lacks is left out.

-- Bytes of context per record; the strip has ~3.2 KB for everything. 1400 holds a
-- full talent tree and quest log; a message too long to share the strip with it
-- goes without, and the context follows with a later one.
local CONTEXT_MAX = 1400
local LINK_LINES_MAX = 30 -- tooltip lines kept per link
local LINK_BYTES_MAX = 900 -- bytes kept per link

-- Call a game API that may not exist or may throw, and get its returns or nothing.
local function Try(fn, ...)
	if type(fn) ~= "function" then return nil end
	local ok, a, b, c, d, e, f, g = pcall(fn, ...)
	if ok then return a, b, c, d, e, f, g end
end

local function Money(copper)
	copper = tonumber(copper) or 0
	local g, s, c = math.floor(copper / 10000), math.floor(copper / 100) % 100, copper % 100
	if g > 0 then return g .. "g " .. s .. "s " .. c .. "c" end
	if s > 0 then return s .. "s " .. c .. "c" end
	return c .. "c"
end

-- Join the context lines (most important first) into at most CONTEXT_MAX bytes.
-- When they are over it, the lines with a brief form (brief[i]: the talents as
-- tree totals) take that first, which often is enough.
-- Whole lines are then kept while they fit. The first one that doesn't is dropped, or
-- for a list (lists[i]: entries separated by commas after "label: ") cut after
-- its last complete entry, never mid quest id. Every line after it is dropped
-- too, even a short one that would fit: a lower-priority line must never be sent
-- in place of a higher-priority one, and what is kept is the same every time.
-- Only when nothing precedes it (the very first line alone is over the cap) is
-- that line cut by bytes, on a character boundary, so the context is never empty.
local function FitContext(lines, lists, brief)
	if #table.concat(lines, "\n") > CONTEXT_MAX then
		for i, line in pairs(brief) do lines[i] = line end
	end
	local out, used = {}, 0
	for i, line in ipairs(lines) do
		local room = CONTEXT_MAX - used - (#out > 0 and 1 or 0)
		if #line <= room then
			table.insert(out, line)
			used = used + #line + (#out > 1 and 1 or 0)
		else
			local cut
			local from = line:find(": ", 1, true)
			if lists[i] and from then
				for p in line:sub(1, room + 1):gmatch("(),") do
					if p > from + 2 then cut = p - 1 end
				end
			end
			if cut then
				table.insert(out, line:sub(1, cut))
			elseif #out == 0 then
				table.insert(out, Utf8CutBytes(line, room))
			end
			break
		end
	end
	return table.concat(out, "\n")
end

-- The active talent config as one line: each tree (trait group) with its points
-- and the talents bought in it, e.g. "Frost 21 (Ice Shards 5/5, Shatter 2/5) / Fire 0".
-- Nil when the client has no trait talents or nothing can be read. The second
-- result is the brief form, the trees and their points only: "Frost 21 / Fire 0".
function WoWAI.TraitTalents()
	if not (C_ClassTalents and C_Traits) then return nil end
	local configID = Try(C_ClassTalents.GetActiveConfigID)
	local config = type(configID) == "number" and Try(C_Traits.GetConfigInfo, configID)
	if type(config) ~= "table" or type(config.treeIDs) ~= "table" then return nil end
	local function SpellName(id)
		local name = C_Spell and Try(C_Spell.GetSpellName, id)
		if type(name) ~= "string" then
			local info = C_Spell and Try(C_Spell.GetSpellInfo, id)
			name = type(info) == "table" and info.name or nil
		end
		return name
	end
	local groups, byID, other = {}, {}, nil
	for _, treeID in ipairs(config.treeIDs) do
		for _, g in ipairs(Try(C_Traits.GetGroupDisplayInfoByTreeID, treeID) or {}) do
			if type(g) == "table" and g.groupID and not byID[g.groupID] then
				local group = { name = g.displayName or "?", order = g.orderIndex or #groups, points = 0, taken = {} }
				byID[g.groupID] = group
				table.insert(groups, group)
			end
		end
		for _, nodeID in ipairs(Try(C_Traits.GetTreeNodes, treeID) or {}) do
			local node = Try(C_Traits.GetNodeInfo, configID, nodeID)
			local spent = type(node) == "table" and node.ranksPurchased or 0
			if spent > 0 and node.activeEntry then
				local entry = Try(C_Traits.GetEntryInfo, configID, node.activeEntry.entryID)
				local def = type(entry) == "table" and entry.definitionID and Try(C_Traits.GetDefinitionInfo, entry.definitionID)
				local name = type(def) == "table" and (def.overrideName or (def.spellID and SpellName(def.spellID))) or ("node " .. nodeID)
				local group
				for _, gid in ipairs(node.groupIDs or {}) do group = group or byID[gid] end
				if not group then
					other = other or { name = "Other", order = math.huge, points = 0, taken = {} }
					group = other
				end
				group.points = group.points + spent
				table.insert(group.taken, { y = node.posY or 0, x = node.posX or 0,
					text = name .. " " .. (node.activeRank or spent) .. "/" .. (node.maxRanks or "?") })
			end
		end
	end
	if other then table.insert(groups, other) end
	if #groups == 0 then return nil end
	table.sort(groups, function(a, b) return a.order < b.order end)
	local parts, totals = {}, {}
	for _, group in ipairs(groups) do
		-- Top of the tree first, as the talent frame shows it.
		table.sort(group.taken, function(a, b) if a.y ~= b.y then return a.y < b.y end return a.x < b.x end)
		local names = {}
		for _, t in ipairs(group.taken) do table.insert(names, t.text) end
		table.insert(totals, group.name .. " " .. group.points)
		table.insert(parts, group.name .. " " .. group.points .. (#names > 0 and (" (" .. table.concat(names, ", ") .. ")") or ""))
	end
	return table.concat(parts, " / "), table.concat(totals, " / ")
end

-- A few lines about the game and the character, as the bridge will show them to the agent.
-- Profession and secondary skill lines by skill id (vanilla ids).
local PROFESSION_SKILL_IDS = {
	[164] = true, [165] = true, [171] = true, [182] = true, [186] = true, [197] = true, [202] = true,
	[333] = true, [393] = true, [129] = true, [185] = true, [356] = true,
}

-- The character's skill lines as { name, isHeader, rank, maxRank, skillID }.
-- Forever only has C_SkillInfo (one table per line); the classic globals
-- (multiple returns) are the fallback for other clients.
function WoWAI.SkillLines()
	local out = {}
	if C_SkillInfo and C_SkillInfo.GetNumSkillLines then
		local n = Try(C_SkillInfo.GetNumSkillLines)
		local seen = {}
		for i = 1, (type(n) == "number" and n or 0) do
			local sk = Try(C_SkillInfo.GetSkillLineInfo, i)
			-- Child lines (parentSkillLineID ~= 0) repeat their parent; Blizzard's
			-- skills frame skips them too.
			if type(sk) == "table" and type(sk.name) == "string" and (sk.parentSkillLineID or 0) == 0 then
				local key = sk.isHeader and ("h:" .. sk.name) or (sk.skillID or sk.name)
				if not seen[key] then
					seen[key] = true
					out[#out + 1] = { name = sk.name, isHeader = sk.isHeader, rank = sk.rank, maxRank = sk.maxRank, skillID = sk.skillID }
				end
			end
		end
		return out
	end
	local n = Try(GetNumSkillLines)
	for i = 1, (type(n) == "number" and n or 0) do
		local sname, isHeader, _, rank, _, _, maxRank = Try(GetSkillLineInfo, i)
		if type(sname) == "string" then
			out[#out + 1] = { name = sname, isHeader = isHeader and true or false, rank = rank, maxRank = maxRank }
		end
	end
	return out
end

function WoWAI.GameContext()
	local lines, lists, brief = {}, {}, {}
	local version, build, _, toc = Try(GetBuildInfo)
	toc = tonumber(toc)
	local game = "World of Warcraft"
	if toc and toc >= 16000 and toc < 20000 then game = "World of Warcraft: Forever" end
	local client = ""
	if version then
		client = " (client " .. tostring(version) .. (build and ("." .. tostring(build)) or "") .. (toc and (", interface " .. toc) or "") .. ")"
	end
	table.insert(lines, "Game: " .. game .. client)

	local name = Try(UnitName, "player")
	if name then
		local realm = Try(GetRealmName)
		local level = Try(UnitLevel, "player")
		local race = Try(UnitRace, "player")
		local class = Try(UnitClass, "player")
		local faction = Try(UnitFactionGroup, "player")
		local guild = Try(GetGuildInfo, "player")
		local who = "Character: " .. tostring(name) .. ((realm and realm ~= "") and (" on " .. tostring(realm)) or "")
		local desc = {}
		if level then table.insert(desc, "level " .. tostring(level)) end
		if race then table.insert(desc, tostring(race)) end
		if class then table.insert(desc, tostring(class)) end
		if #desc > 0 then who = who .. ", " .. table.concat(desc, " ") end
		if faction then who = who .. " (" .. tostring(faction) .. ")" end
		if guild then who = who .. ", guild <" .. tostring(guild) .. ">" end
		table.insert(lines, who)
	end

	local zone = Try(GetZoneText)
	local sub = Try(GetSubZoneText)
	if zone and zone ~= "" then
		table.insert(lines, "Location: " .. zone .. ((sub and sub ~= "" and sub ~= zone) and (" - " .. sub) or ""))
	end

	-- Map coordinates, as the minimap shows them (0-100 across the current map;
	-- addons get no world x/y/z). Modern C_Map first, the vanilla call as fallback.
	local x, y, mapName
	local mapId = Try(C_Map and C_Map.GetBestMapForUnit, "player")
	if type(mapId) == "number" then
		local pos = Try(C_Map.GetPlayerMapPosition, mapId, "player")
		if type(pos) == "table" and type(pos.x) == "number" and type(pos.y) == "number" then x, y = pos.x, pos.y end
		local info = Try(C_Map.GetMapInfo, mapId)
		if type(info) == "table" and type(info.name) == "string" then mapName = info.name end
	end
	if not x then
		local px, py = Try(GetPlayerMapPosition, "player")
		if type(px) == "number" and type(py) == "number" then x, y = px, py end
	end
	if x and y and (x > 0 or y > 0) then
		local where = (mapName and mapName ~= zone) and (" on " .. mapName) or ""
		table.insert(lines, string.format("Position: %.1f, %.1f%s%s", x * 100, y * 100, where, mapId and (" (map " .. mapId .. ")") or ""))
	end

	local progress = {}
	local copper = Try(GetMoney)
	if copper then table.insert(progress, "Money: " .. Money(copper)) end
	local xp, xpMax = Try(UnitXP, "player"), Try(UnitXPMax, "player")
	if type(xp) == "number" and type(xpMax) == "number" and xpMax > 0 then
		table.insert(progress, "XP: " .. xp .. "/" .. xpMax)
	end
	if #progress > 0 then table.insert(lines, table.concat(progress, "; ")) end

	-- Forever's talents are a trait tree (C_Traits); the classic talent tabs are the fallback.
	local traits, treeTotals = WoWAI.TraitTalents()
	local tabs = not traits and Try(GetNumTalentTabs)
	if traits then
		table.insert(lines, "Talents: " .. traits)
		brief[#lines] = "Talents: " .. treeTotals
	elseif type(tabs) == "number" and tabs > 0 then
		local parts = {}
		for i = 1, tabs do
			local tname, _, points = Try(GetTalentTabInfo, i)
			if type(tname) == "string" and type(points) == "number" then
				table.insert(parts, tname .. " " .. points)
			end
		end
		if #parts > 0 then table.insert(lines, "Talents: " .. table.concat(parts, " / ")) end
	end

	-- Skill lines under the Professions and Secondary Skills headers.
	local header, parts = nil, {}
	local wanted = { [TRADE_SKILLS or "Professions"] = true, [SECONDARY_SKILLS or "Secondary Skills"] = true }
	for _, sk in ipairs(WoWAI.SkillLines()) do
		if sk.isHeader then
			header = sk.name
		elseif (header and wanted[header]) or PROFESSION_SKILL_IDS[sk.skillID] then
			table.insert(parts, sk.name .. (sk.rank and (" " .. tostring(sk.rank) .. (sk.maxRank and ("/" .. tostring(sk.maxRank)) or "")) or ""))
		end
	end
	if #parts > 0 then
		table.insert(lines, "Professions: " .. table.concat(parts, ", "))
		lists[#lines] = true
	end

	-- Quest log ids (what is accepted, and which are done), so route planning can
	-- skip pickups and turn-ins that no longer apply.
	local quests = {}
	local qn = Try(C_QuestLog and C_QuestLog.GetNumQuestLogEntries) or Try(GetNumQuestLogEntries)
	if type(qn) == "number" then
		for i = 1, math.min(qn, 40) do
			local id, header, complete
			local info = Try(C_QuestLog and C_QuestLog.GetInfo, i)
			if type(info) == "table" then
				id, header = info.questID, info.isHeader
				complete = Try(C_QuestLog.IsComplete, id)
			else
				local _, _, _, isHeader, _, isComplete, _, qid = Try(GetQuestLogTitle, i)
				id, header, complete = qid, isHeader, isComplete == 1 or isComplete == true
			end
			if not header and type(id) == "number" and id > 0 then
				table.insert(quests, tostring(id) .. (complete and "*" or ""))
			end
		end
	end
	if #quests > 0 then
		table.insert(lines, "Quest log (id, * = ready to turn in): " .. table.concat(quests, ","))
		lists[#lines] = true
	end

	local function Clean(line) return (line:gsub("[\30\31]", " ")) end
	for i, line in ipairs(lines) do lines[i] = Clean(line) end
	for i, line in pairs(brief) do brief[i] = Clean(line) end
	return FitContext(lines, lists, brief)
end

-- The context to put on the next record, or nil when the bridge already has
-- it (or it wouldn't fit next to this message; it goes with a later one).
-- "" when the setting is off, so the bridge drops what it had.
local function ContextToSend(room)
	local ctx = db.settings.context and WoWAI.GameContext() or ""
	if ctx == (run.contextSent or "") then return nil end
	if room and #ctx > room then return nil end
	return ctx
end

-- Read a link's tooltip off a hidden GameTooltip, one line per row.
local scanTip
local function TooltipLines(payload)
	if not scanTip then
		scanTip = CreateFrame("GameTooltip", "WoWAIScanTip", UIParent, "GameTooltipTemplate")
	end
	scanTip:SetOwner(UIParent, "ANCHOR_NONE")
	scanTip:ClearLines()
	local lines = {}
	if pcall(scanTip.SetHyperlink, scanTip, payload) then
		for i = 1, math.min(scanTip:NumLines() or 0, LINK_LINES_MAX) do
			local left = _G["WoWAIScanTipTextLeft" .. i]
			local right = _G["WoWAIScanTipTextRight" .. i]
			local l = Trim(tostring((left and left:GetText()) or ""))
			local r = Trim(tostring((right and right:IsShown() and right:GetText()) or ""))
			if r ~= "" then l = l .. "  " .. r end
			if l ~= "" then table.insert(lines, l) end
		end
	end
	scanTip:Hide()
	return lines
end

-- What a link is, in words: "item 2140 (Uncommon)", "spell 1978", "quest 176".
local function DescribeLink(payload)
	local kind, id = payload:match("^(%a+):(%d+)")
	if not kind then return payload:match("^(%a+)") or "link" end
	local s = kind .. " " .. id
	if kind == "item" then
		local _, _, quality = Try((C_Item and C_Item.GetItemInfo) or GetItemInfo, payload)
		local desc = type(quality) == "number" and _G["ITEM_QUALITY" .. quality .. "_DESC"]
		if desc then s = s .. " (" .. desc .. ")" end
	end
	return s
end

-- Turn the links in a message into text the agent can use: each becomes [Name]
-- in place, and a block at the end lists what the tooltip says about it.
-- Returns the new text and the number of links found.
function WoWAI.ExpandLinks(text)
	local links, seen = {}, {}
	local function Take(payload, name)
		if not seen[payload] then
			seen[payload] = true
			table.insert(links, { payload = payload, name = name })
		end
		return "[" .. name .. "]"
	end
	-- Coloured links first (|cAARRGGBB|H...|h[Name]|h|r), then bare ones.
	local out = text:gsub("|c%x%x%x%x%x%x%x%x|H([^|]+)|h%[([^%]]*)%]|h|r", Take)
	out = out:gsub("|H([^|]+)|h%[([^%]]*)%]|h", Take)
	if #links == 0 then return text, 0 end
	local blocks = {}
	for _, l in ipairs(links) do
		local head = "[" .. l.name .. "] " .. DescribeLink(l.payload)
		local body = table.concat(TooltipLines(l.payload), "\n  ")
		local block = body ~= "" and (head .. "\n  " .. body) or head
		if #block > LINK_BYTES_MAX then block = Utf8CutBytes(block, LINK_BYTES_MAX) .. "..." end
		table.insert(blocks, block)
	end
	return out .. "\n\n--- Linked from the game ---\n" .. table.concat(blocks, "\n"), #links
end

---------------------------------------------------------------------------
-- Sending
---------------------------------------------------------------------------

-- allow: optional list of permission rules to grant before this message runs.
function WoWAI.Send(text, allow)
	local c = ActiveChat()
	if not c then return end
	text = Trim(text or "")
	if c.pendingId then
		-- Typing while waiting: keep the draft, and check for the reply.
		if text ~= "" then c.draft = text end
		if db.settings.mode == "pixel" and not (run.slotsExhausted or run.slotsMissing) then
			TryLoadSlot("manual")
		else
			SafeReload()
		end
		return
	end
	if text == "" then return end
	if not WoWAI.IsConnected() then
		-- Not connected: the message stays in the box and we try to connect;
		-- CheckConnection sends it the moment the light turns green. If the bridge
		-- never answers, the text is still in the box for a later try.
		if ui.input then ui.input:SetText(text) end
		run.sendOnConnect = { chat = c.id, text = text, allow = allow }
		if not run.connectingAt then WoWAI.Connect() end
		WoWAI.Toggle(true)
		return
	end
	-- Shift-clicked links become [Name] plus their tooltip, which is what the agent can read.
	local links
	text, links = WoWAI.ExpandLinks(text)
	local limit = Codec.MAX_PAYLOAD - 300
	if #text > limit then
		AddHistory(c, "system", "That message is too long for one send (" .. #text .. " chars, max ~" .. limit .. "). Split it up." .. (links > 0 and " Each linked item adds its tooltip to the message." or ""))
		WoWAI.Render()
		return
	end
	-- The game context rides along when the bridge doesn't have this version yet.
	local ctx = ContextToSend(limit - #text)

	db.lastSeq = db.lastSeq + 1
	local id = db.lastSeq
	local tokens = {}
	if c.resetNext then table.insert(tokens, "n") end
	if c.agent and c.agent ~= "" then table.insert(tokens, "agent=" .. c.agent) end
	local allowHex
	if type(allow) == "table" and #allow > 0 then
		table.insert(tokens, "allow=" .. table.concat(allow, ","))
		allowHex = ToHex(table.concat(allow, US))
	end
	local flags = table.concat(tokens, ";")
	local newSession = c.resetNext and true or nil
	c.resetNext = nil
	db.outbox = {
		id = id,
		session = db.session,
		chat = c.id,
		text = ToHex(text),
		cwd = ToHex(c.cwd),
		ctx = ctx and ToHex(ctx) or nil,
		agent = (c.agent and c.agent ~= "") and c.agent or nil,
		allow = allowHex,
		newSession = newSession,
		t = time(),
	}
	c.pendingId = id
	c.draft = nil
	c.progress = nil
	AddHistory(c, "user", text, id)
	-- A chat still carrying its default name takes its title from the first message
	-- you send (system notes like "/wow-ai cd" before it don't count).
	if c.name:match("^Chat %d+$") then
		local first = true
		for _, m in ipairs(c.history) do
			if m.role == "user" and m.id ~= id then first = false break end
		end
		if first then
			c.name = AutoTitle(text) or c.name
			-- The icon comes from the whole message, which says more than the title.
			if not c.iconBy then
				local icon = Skin.IconFor(text, c.id)
				if icon then c.icon, c.iconBy = icon, "fit" end
			end
		end
	end
	db.settings.shown = true

	if db.settings.mode == "pixel" then
		run.outbound[id] = { chat = c.id, cwd = c.cwd, flags = flags, name = c.name, text = text, ctx = ctx, sentAt = GetTime() }
		NoteSpent(id)
		run.sentAt = GetTime()
		run.polls = 0
		StartActivity(c, id)
		ScheduleNextPoll()
		RefreshStrip()
		WoWAI.Render()
	else
		SafeReload()
	end
end

-- Forget: a record with no text telling the bridge a chat was deleted, so it drops
-- the transcript (which a later restore would otherwise bring back) and the
-- agent session. db.forget keeps the id until the bridge acks, so a delete made
-- while the bridge was away is sent again with the next hello.
local function SendForget(chatId)
	if db.settings.mode ~= "pixel" then return end
	for _, rec in pairs(run.outbound) do
		if rec.forget == chatId and not rec.acked then return end
	end
	local info = db.forget[chatId] or {}
	db.lastSeq = db.lastSeq + 1
	run.outbound[db.lastSeq] = { chat = chatId, cwd = info.cwd or "", flags = "d", name = info.name or "", text = "", sentAt = GetTime(), forget = chatId }
	NoteSpent(db.lastSeq)
	RefreshStrip()
end

local function ForgetOnBridge(c)
	if not c or not c.id then return end
	db.forget[c.id] = { name = c.name, cwd = c.cwd }
	SendForget(c.id)
end

-- Hello: a record with no text that just announces our session token. The bridge
-- acks it, offers a restore if our saved data is fresh, and refreshes the slots,
-- so the status light and any lost chats come back before the first message.
-- The game context always rides on it (empty when turned off), so the bridge's
-- copy is brought in line at every login and Connect.
function WoWAI.SayHello()
	if db.settings.mode ~= "pixel" then return end
	local now = GetTime()
	if run.lastHelloAt and now - run.lastHelloAt < 60 then return end
	run.lastHelloAt = now
	db.lastSeq = db.lastSeq + 1
	local c = ActiveChat()
	local ctx = db.settings.context and WoWAI.GameContext() or ""
	run.outbound[db.lastSeq] = { chat = c and c.id or "", cwd = c and c.cwd or "", flags = "h", name = c and c.name or "", text = "", ctx = ctx, sentAt = now, hello = true }
	NoteSpent(db.lastSeq)
	run.helloPollAt = now + 5
	-- Deletions the bridge never confirmed ride along with the hello.
	for id in pairs(db.forget) do SendForget(id) end
	-- Fresh saved data: show "restoring" instead of an empty panel until we hear back.
	if not db.restored then
		local empty = true
		for _, ch in ipairs(db.chats) do
			if #ch.history > 0 then empty = false end
		end
		if empty then run.restoring = now end
	end
	RefreshStrip()
	WoWAI.Render()
end

-- Put the active chat's pending message back on the strip.
function WoWAI.Resend()
	local c = ActiveChat()
	if not c or not c.pendingId then return end
	local text
	for i = #c.history, 1, -1 do
		if c.history[i].id == c.pendingId and c.history[i].role == "user" then
			text = c.history[i].text
			break
		end
	end
	if not text then return end
	run.outbound[c.pendingId] = { chat = c.id, cwd = c.cwd, flags = (c.agent and c.agent ~= "") and ("agent=" .. c.agent) or "", name = c.name, text = text, sentAt = GetTime() }
	run.sentAt = GetTime()
	run.polls = 0
	ScheduleNextPoll()
	RefreshStrip()
	WoWAI.UpdateStatus()
end

function WoWAI.SendFromInput()
	if not ui.input then return end
	local text = ui.input:GetText()
	ui.input:SetText("")
	ui.input:ClearFocus() -- hand the keyboard back to the game after sending
	WoWAI.Send(text)
end

-- The Allow button: grant the rules a reply asked for, then tell the agent to carry on.
function WoWAI.Allow(chatId, rules)
	local c = FindChat(chatId)
	if not c or c.pendingId or not rules or #rules == 0 then return end
	if db.activeChat ~= c.id then WoWAI.SwitchChat(c.id) end
	for _, m in ipairs(c.history) do m.denied = nil end
	AddHistory(c, "system", "Allowed: " .. table.concat(rules, ", "))
	WoWAI.Send("Those actions are allowed now. Continue from where you left off.", rules)
end

---------------------------------------------------------------------------
-- Chats
---------------------------------------------------------------------------

function WoWAI.SwitchChat(id)
	local c = FindChat(id)
	if not c then return end
	local prev = ActiveChat()
	if prev and prev ~= c and ui.input then
		local typed = Trim(ui.input:GetText() or "")
		prev.draft = typed ~= "" and typed or nil
	end
	db.activeChat = c.id
	c.unread = 0
	if ui.input then
		ui.input:SetText(c.draft or "")
		c.draft = nil
	end
	WoWAI.Render()
	WoWAI.RenderChatList()
end

function WoWAI.NewChat(name)
	local c = AddChat(name and name ~= "" and name or nil)
	if not c then
		local a = ActiveChat()
		AddHistory(a, "system", "Chat limit reached (" .. MAX_CHATS .. "). Delete one first with /wow-ai delete.")
		WoWAI.Render()
		return
	end
	WoWAI.SwitchChat(c.id)
	WoWAI.Toggle(true)
end

-- Folder this chat's agent works in. Empty (or "-" / "default") = the bridge's
-- default. Relative paths are resolved by the bridge against that default.
function WoWAI.SetFolder(rest, c)
	c = c or ActiveChat()
	if not c then return end
	rest = Trim(rest or "")
	if rest == "-" or rest == "default" then rest = "" end
	local base = run.bridgeCwd or "the bridge's default folder"
	if rest ~= "" then
		local changed = rest ~= c.cwd
		c.cwd = rest
		local absolute = rest:match("^%a:[\\/]") or rest:match("^[\\/~]")
		local note = absolute and "" or (" (relative to " .. base .. ")")
		AddHistory(c, "system", "cwd set to " .. rest .. note .. (changed and #c.history > 1 and ("; the next message starts a fresh " .. ChatAgentName(c) .. " session there") or ""))
	elseif c.cwd ~= "" then
		c.cwd = ""
		AddHistory(c, "system", "cwd reset to the bridge's default: " .. base)
	else
		AddHistory(c, "system", "cwd is the bridge's default: " .. base .. " (/wow-ai cd <folder>, or right-click the chat and pick Folder, to change)")
	end
	WoWAI.Render()
end

StaticPopupDialogs["WOWAI_FOLDER"] = {
	text = "Folder for this chat\n\nRelative to the bridge's folder (%s), ~, or a full path.\nEmpty = the bridge's default. Changing it starts a fresh agent session.",
	button1 = OKAY,
	button2 = CANCEL,
	hasEditBox = 1,
	editBoxWidth = 320,
	maxLetters = 250,
	timeout = 0,
	whileDead = true,
	hideOnEscape = true,
	OnShow = function(dialog, data)
		local box = dialog.GetEditBox and dialog:GetEditBox() or dialog.editBox
		if box then
			box:SetText(data and data.cwd or "")
			box:HighlightText()
			box:SetFocus()
		end
	end,
	OnAccept = function(dialog, data)
		local box = dialog.GetEditBox and dialog:GetEditBox() or dialog.editBox
		local chat = data and FindChat(data.id)
		if chat and box then WoWAI.SetFolder(box:GetText(), chat) end
	end,
	EditBoxOnEnterPressed = function(box)
		local dialog = box:GetParent()
		StaticPopupDialogs["WOWAI_FOLDER"].OnAccept(dialog, dialog.data)
		dialog:Hide()
	end,
	EditBoxOnEscapePressed = function(box)
		box:GetParent():Hide()
	end,
}

-- Folder dialog for a chat (the active one when no id is given).
function WoWAI.FolderPrompt(id)
	local c = (id and FindChat(id)) or ActiveChat()
	if not c then return end
	StaticPopup_Show("WOWAI_FOLDER", run.bridgeCwd or "unknown until connected", nil, { id = c.id, cwd = c.cwd })
end

-- The agent this chat talks to, by id. Empty (or
-- "-" / "default") = the bridge's default. The bridge starts a fresh session
-- when a chat changes agent, since a session belongs to the agent that made it.
local function AgentList()
	return run.bridgeAgents and table.concat(run.bridgeAgents, ", ") or "claude, codex, grok, agy, hermes"
end

function WoWAI.SetAgent(rest, c)
	c = c or ActiveChat()
	if not c then return end
	rest = Trim(rest or ""):lower()
	if rest == "-" or rest == "default" then rest = "" end
	if rest ~= "" and run.bridgeAgents and not Contains(run.bridgeAgents, rest) then
		AddHistory(c, "system", "Unknown agent \"" .. rest .. "\". The bridge knows: " .. AgentList())
		WoWAI.Render()
		return
	end
	local changed = rest ~= (c.agent or "")
	c.agent = rest
	if rest ~= "" then
		AddHistory(c, "system", "agent set to " .. AgentName(rest) .. (changed and #c.history > 1 and "; the next message starts a fresh session with it" or ""))
	elseif changed then
		AddHistory(c, "system", "agent reset to the bridge's default: " .. (run.bridgeAgent and AgentName(run.bridgeAgent) or "unknown until connected"))
	else
		AddHistory(c, "system", "agent is the bridge's default: " .. (run.bridgeAgent and AgentName(run.bridgeAgent) or "unknown until connected") .. " (/wow-ai agent <name>, or right-click the chat and pick Agent, to change; agents: " .. AgentList() .. ")")
	end
	WoWAI.Render()
end

StaticPopupDialogs["WOWAI_AGENT"] = {
	text = "Agent for this chat\n\nOne of: %s.\nEmpty = the bridge's default (%s). Changing it starts a fresh session.",
	button1 = OKAY,
	button2 = CANCEL,
	hasEditBox = 1,
	editBoxWidth = 200,
	maxLetters = 32,
	timeout = 0,
	whileDead = true,
	hideOnEscape = true,
	OnShow = function(dialog, data)
		local box = dialog.GetEditBox and dialog:GetEditBox() or dialog.editBox
		if box then
			box:SetText(data and data.agent or "")
			box:HighlightText()
			box:SetFocus()
		end
	end,
	OnAccept = function(dialog, data)
		local box = dialog.GetEditBox and dialog:GetEditBox() or dialog.editBox
		local chat = data and FindChat(data.id)
		if chat and box then WoWAI.SetAgent(box:GetText(), chat) end
	end,
	EditBoxOnEnterPressed = function(box)
		local dialog = box:GetParent()
		StaticPopupDialogs["WOWAI_AGENT"].OnAccept(dialog, dialog.data)
		dialog:Hide()
	end,
	EditBoxOnEscapePressed = function(box)
		box:GetParent():Hide()
	end,
}

-- Agent dialog for a chat (the active one when no id is given).
function WoWAI.AgentPrompt(id)
	local c = (id and FindChat(id)) or ActiveChat()
	if not c then return end
	StaticPopup_Show("WOWAI_AGENT", AgentList(), run.bridgeAgent and AgentName(run.bridgeAgent) or "unknown until connected", { id = c.id, agent = c.agent or "" })
end

StaticPopupDialogs["WOWAI_RENAME"] = {
	text = "Rename this chat",
	button1 = OKAY,
	button2 = CANCEL,
	hasEditBox = 1,
	maxLetters = 24,
	timeout = 0,
	whileDead = true,
	hideOnEscape = true,
	OnShow = function(dialog, data)
		local box = dialog.GetEditBox and dialog:GetEditBox() or dialog.editBox
		if box then
			box:SetText(data and data.name or "")
			box:HighlightText()
			box:SetFocus()
		end
	end,
	OnAccept = function(dialog, data)
		local box = dialog.GetEditBox and dialog:GetEditBox() or dialog.editBox
		local chat = data and FindChat(data.id)
		local name = box and Trim(box:GetText() or "") or ""
		if chat and name ~= "" then
			chat.name = Trim(Utf8Head(name, 24))
			WoWAI.Render()
		end
	end,
	EditBoxOnEnterPressed = function(box)
		local dialog = box:GetParent()
		StaticPopupDialogs["WOWAI_RENAME"].OnAccept(dialog, dialog.data)
		dialog:Hide()
	end,
	EditBoxOnEscapePressed = function(box)
		box:GetParent():Hide()
	end,
}

-- Rename dialog for a chat (the active one when no id is given).
function WoWAI.RenamePrompt(id)
	local c = (id and FindChat(id)) or ActiveChat()
	if not c then return end
	StaticPopup_Show("WOWAI_RENAME", nil, nil, { id = c.id, name = c.name })
end
WoWAI.RenameActive = WoWAI.RenamePrompt

-- Delete a chat (the active one when no id is given). The last chat is cleared
-- and renamed instead of removed, so there is always one to type into. Either
-- way the bridge is told to forget it, so a restore won't bring it back.
function WoWAI.DeleteChat(id)
	local c, idx = nil, nil
	if id then c, idx = FindChat(id) end
	if not c then c, idx = ActiveChat() end
	if not c then return end
	ForgetOnBridge(c)
	if #db.chats == 1 then
		wipe(c.history)
		c.pendingId, c.progress, c.unread, c.draft = nil, nil, 0, nil
		c.name = "Chat 1"
		WoWAI.Render()
		WoWAI.RenderChatList()
		return
	end
	table.remove(db.chats, idx)
	if db.activeChat == c.id then
		WoWAI.SwitchChat(db.chats[math.min(idx, #db.chats)].id)
	else
		WoWAI.RenderChatList()
	end
end

-- The trash can on a chat row asks first; /wow-ai delete does not.
StaticPopupDialogs["WOWAI_DELETE"] = {
	text = "Delete chat \"%s\"?\n\nIts transcript goes away (the last chat is cleared instead of removed).",
	button1 = OKAY,
	button2 = CANCEL,
	timeout = 0,
	whileDead = true,
	hideOnEscape = true,
	OnAccept = function(dialog, data)
		if data then WoWAI.DeleteChat(data.id) end
	end,
}

function WoWAI.ConfirmDelete(id)
	local c = (id and FindChat(id)) or ActiveChat()
	if not c then return end
	StaticPopup_Show("WOWAI_DELETE", Display(c.name), nil, { id = c.id })
end

---------------------------------------------------------------------------
-- Macros
---------------------------------------------------------------------------

-- The agent can hand over ready-made macros (a ```wowmacro block the bridge turns
-- into `macros` on the reply). Each gets a button under its message that creates
-- the macro, or updates the one with that name, and puts it on the cursor to drop
-- on an action bar. The addon never runs a macro; the player's own click does.

local MACRO_ACCOUNT_MAX = (Constants and Constants.MacroConsts and Constants.MacroConsts.MAX_ACCOUNT_MACROS) or 120
local MACRO_CHAR_MAX = (Constants and Constants.MacroConsts and Constants.MacroConsts.MAX_CHARACTER_MACROS) or 30
local MACRO_DEFAULT_ICON = 134400 -- question mark: with #showtooltip the game shows the spell's icon

local function MacroSay(msg)
	print("|cff66ccff[WoW AI]|r " .. msg)
end

-- Only well-formed entries survive (the slot file is trusted, but not blindly).
function WoWAI.CleanMacros(list)
	if type(list) ~= "table" then return nil end
	local out = {}
	for _, m in ipairs(list) do
		if type(m) == "table" and type(m.name) == "string" and m.name ~= "" and type(m.body) == "string" and m.body ~= "" then
			out[#out + 1] = {
				name = m.name, body = m.body, char = m.char == true, risky = m.risky == true,
				icon = (type(m.icon) == "number" or type(m.icon) == "string") and m.icon or nil,
			}
		end
	end
	return #out > 0 and out or nil
end

-- The macro called `name` among account (1..120) or character (121..150) macros:
-- the same name may exist in both, and only the requested kind counts.
local function FindMacro(name, perCharacter)
	local first = perCharacter and MACRO_ACCOUNT_MAX + 1 or 1
	local last = perCharacter and MACRO_ACCOUNT_MAX + MACRO_CHAR_MAX or MACRO_ACCOUNT_MAX
	for i = first, last do
		local n, icon, body = Try(GetMacroInfo, i)
		if n == name then return i, icon, body end
	end
end

local function MacroIcon(icon)
	if type(icon) == "number" then return icon end
	if type(icon) == "string" then
		local id = Try(GetFileIDFromPath, "Interface\\Icons\\" .. icon)
		if type(id) == "number" and id > 0 then return id end
		return icon -- CreateMacro also takes a texture name
	end
	return MACRO_DEFAULT_ICON
end

function WoWAI.MacroLabel(m)
	local verb = FindMacro(m.name, m.char) and "Update" or "Create"
	return verb .. " macro: " .. Display(m.name) .. (m.char and " (character)" or "") .. (m.risky and "  |cffff6060(runs code)|r" or "")
end

StaticPopupDialogs["WOWAI_MACRO"] = {
	text = "%s",
	button1 = OKAY,
	button2 = CANCEL,
	timeout = 0,
	whileDead = true,
	hideOnEscape = true,
	OnAccept = function(dialog, data)
		if data then WoWAI.InstallMacro(data, true) end
	end,
}

-- Create or update macro `m` ({ name, body, icon, char, risky }). Asks first when it
-- would replace a different macro of yours, or when it runs code (/run, /click...).
function WoWAI.InstallMacro(m, confirmed)
	if type(m) ~= "table" then return end
	if InCombatLockdown() then
		MacroSay("macros can't be changed in combat; click the button again afterwards.")
		return
	end
	local index, _, oldBody = FindMacro(m.name, m.char)
	if not confirmed then
		local why = {}
		if m.risky then table.insert(why, "This macro runs code or clicks buttons (/run, /script, /click). Only keep it if you trust what it does.") end
		if index and oldBody ~= m.body then table.insert(why, "It replaces your existing macro \"" .. m.name .. "\" (/wow-ai macro undo brings the old one back).") end
		if #why > 0 then
			StaticPopup_Show("WOWAI_MACRO", table.concat(why, "\n\n") .. "\n\n" .. Display(m.body), nil, m)
			return
		end
	end
	-- Blizzard's macro window saves its edit box into its selected macro when it
	-- hides; close it first so that can't land on a macro we just moved.
	if MacroFrame and MacroFrame:IsShown() then
		Try(HideUIPanel, MacroFrame)
		index, _, oldBody = FindMacro(m.name, m.char)
	end
	local ok, newIndex
	if index then
		local _, oldIcon = FindMacro(m.name, m.char)
		ok, newIndex = pcall(EditMacro, index, m.name, m.icon ~= nil and MacroIcon(m.icon) or nil, m.body)
		if ok and type(newIndex) == "number" then
			db.macroUndo = { name = m.name, char = m.char, icon = oldIcon, body = oldBody }
		end
	else
		local acc, chr = Try(GetNumMacros)
		if m.char and type(chr) == "number" and chr >= MACRO_CHAR_MAX then
			MacroSay("your character macros are full (" .. MACRO_CHAR_MAX .. "); delete one in /macro first.")
			return
		elseif not m.char and type(acc) == "number" and acc >= MACRO_ACCOUNT_MAX then
			MacroSay("your account macros are full (" .. MACRO_ACCOUNT_MAX .. "); delete one in /macro first.")
			return
		end
		ok, newIndex = pcall(CreateMacro, m.name, MacroIcon(m.icon), m.body, m.char)
		if (not ok or type(newIndex) ~= "number") and m.icon ~= nil then
			ok, newIndex = pcall(CreateMacro, m.name, MACRO_DEFAULT_ICON, m.body, m.char)
		end
		if ok and type(newIndex) == "number" then
			db.macroUndo = { name = m.name, char = m.char, created = true }
		end
	end
	if not ok or type(newIndex) ~= "number" then
		MacroSay("could not save macro \"" .. m.name .. "\": " .. (ok and "the game refused it (is the list full?)" or tostring(newIndex)))
		return
	end
	-- EditMacro may move the macro (names are sorted): pick up the index it returned.
	Try(PickupMacro, newIndex)
	MacroSay("macro \"" .. m.name .. "\" " .. (index and "updated" or "created") .. " and on your cursor: click an action bar slot to place it (it is also in /macro).")
	WoWAI.Render()
end

function WoWAI.UndoMacro()
	local u = db.macroUndo
	if not u then MacroSay("nothing to undo."); return end
	if InCombatLockdown() then MacroSay("macros can't be changed in combat."); return end
	local index = FindMacro(u.name, u.char)
	if not index then MacroSay("macro \"" .. u.name .. "\" is gone already."); db.macroUndo = nil; return end
	if MacroFrame and MacroFrame:IsShown() then Try(HideUIPanel, MacroFrame); index = FindMacro(u.name, u.char) end
	if u.created then
		Try(DeleteMacro, index)
		MacroSay("removed macro \"" .. u.name .. "\".")
	else
		Try(EditMacro, index, u.name, u.icon, u.body)
		MacroSay("macro \"" .. u.name .. "\" is back to what it was.")
	end
	db.macroUndo = nil
	WoWAI.Render()
end

---------------------------------------------------------------------------
-- Rendering
---------------------------------------------------------------------------

function WoWAI.UpdateStatus()
	if not ui.status then return end
	local c = ActiveChat()
	local mode = db.settings.mode
	local s
	if c and c.pendingId then
		local id = c.pendingId
		local elapsed = run.sentAt and (GetTime() - run.sentAt) or 0
		local rec = run.outbound[id]
		if mode == "pixel" then
			if run.slotsMissing then
				s = "Reply slots not installed (run install-slots.js, restart WoW). Using reload instead: Enter or Refresh"
			elseif run.slotsExhausted then
				s = "Slot pool used up this session - next keypress reloads to free it"
			elseif run.pixelFailed then
				s = "Bridge didn't see #" .. id .. " after " .. STRIP_TRIES .. " tries - next keypress switches to the reload path (or /wow-ai reload)"
			elseif c.progress or (run.act and run.act[c.id] and run.act[c.id].count > 0) then
				s = ChatAgentName(c) .. " is working on #" .. id .. " - " .. ActivityLine(c)
			elseif rec and not rec.acked then
				s = "Sending #" .. id .. (rec.tries and rec.tries > 1 and (" (try " .. rec.tries .. "/" .. STRIP_TRIES .. ")") or "") .. "..."
				local state = WoWAI.BridgeState()
				if state == "down" then s = s .. " - bridge not seen lately, is the bridge running?" end
			else
				s = "Waiting for #" .. id .. " (checked " .. (run.polls or 0) .. "x)"
				if elapsed > 45 then
					s = s .. " - no sign of the bridge. Is the bridge running? /wow-ai resend"
				end
			end
		else
			s = "Waiting for reply #" .. id .. ". Enter or Refresh checks now"
			if db.settings.autoRefresh then
				s = s .. "; auto on next keypress after " .. db.settings.interval .. "s"
			end
		end
	elseif not WoWAI.IsConnected() then
		if run.connectingAt and run.sendOnConnect then
			s = "Connecting to the bridge... your message goes out as soon as it answers"
		elseif run.connectingAt then
			s = "Connecting to the bridge..."
		elseif run.connectFailed then
			s = "No answer from the bridge. Is it running (npm start)? Connect tries again"
		elseif WoWAI.BridgeState() == "stale" then
			s = "Bridge not seen for a while - click Reconnect"
		else
			s = "Not connected - start the bridge, then click Connect"
		end
	elseif c and c.draft and c.draft ~= "" then
		s = "Reply arrived. Your draft is back in the box - Enter to send it"
	elseif run.restoring then
		s = "Connecting to the bridge..."
	else
		s = WoWAI.VersionNote() or "Ready"
	end
	ui.status:SetText(s)
	run.statusText = s
	WoWAI.UpdateDot()
	WoWAI.UpdateConnect()
	if ui.headTitle then
		ui.headTitle:SetText(ui.showingSettings and "Settings" or (c and Display(c.name) or "WoW AI"))
		ui.window.SetIcon(Skin.IconPath(ChatIcon(c)))
	end
	local cwdText
	if c and c.cwd ~= "" then
		cwdText = Display(c.cwd)
	elseif run.bridgeCwd then
		cwdText = Display(run.bridgeCwd) .. " (bridge default)"
	else
		cwdText = "bridge default folder - right-click the chat and pick Folder to set one"
	end
	local agentText
	if c and c.agent and c.agent ~= "" then
		agentText = AgentName(c.agent)
	elseif run.bridgeAgent then
		agentText = AgentName(run.bridgeAgent) .. " (bridge default)"
	else
		agentText = "AI"
	end
	if ui.showingSettings then
		ui.cwd:SetText("The gear in the title bar brings your chats back.")
	else
		ui.cwd:SetText(agentText .. "  -  " .. cwdText .. (mode ~= "pixel" and "  -  reload mode" or ""))
	end
	if ui.resend then ui.resend:SetShown(c and c.pendingId ~= nil and mode == "pixel") end
	if ui.refresh then ui.refresh:SetShown(mode ~= "pixel" or run.slotsExhausted or run.slotsMissing or run.pixelFailed or false) end
	if ui.layoutActions then ui.layoutActions() end
	WoWAI.UpdateMini()
end

-- How long ago, the way the chat list shows it: now, 7m, 2h, 3d.
local function Ago(t)
	if not t then return "" end
	local d = time() - t
	if d < 60 then return "now" end
	if d < 3600 then return math.floor(d / 60) .. "m" end
	if d < 86400 then return math.floor(d / 3600) .. "h" end
	return math.floor(d / 86400) .. "d"
end

local BUBBLE_PAD_H, BUBBLE_PAD_V = 12, 9
local BUBBLE_GAP, BUBBLE_LABEL_H = 10, 16
local BUBBLE_BUTTON_H = 22

-- One message: a box with the game's tooltip border, the player's on the right
-- in the highlight colour and the agent's on the left, each under a small line
-- saying who and when. System notes sit in the middle, without that line.
local function GetBubble(i)
	local b = ui.bubbles[i]
	if b then return b end
	local C = Skin.C
	b = Skin.BoxFrame("Frame", nil, ui.content, C.bubble_in, C.bubble_in_edge)
	b.who = Skin.Text(b, 10, C.text_faint)
	b.body = Skin.Text(b, 13, C.text, true)
	b.body:SetPoint("TOPLEFT", b, "TOPLEFT", BUBBLE_PAD_H, -BUBBLE_PAD_V)
	b.body:SetJustifyV("TOP")
	b.body:SetWordWrap(true)
	b.body:SetNonSpaceWrap(true)
	b.allow = Skin.TextButton(b, "Allow", function(self)
		WoWAI.Allow(self.chatId, self.rules)
	end)
	b.allow:Hide()
	b.macroBtns = {}
	-- FontStrings can't be selected, so a click opens the message in the copy box.
	b:EnableMouse(true)
	b:SetScript("OnMouseUp", function(self, button)
		if button == "LeftButton" and self.text and self.text ~= "" then WoWAI.ShowCopy(self.text) end
	end)
	ui.bubbles[i] = b
	return b
end

function WoWAI.Render()
	local c = ActiveChat()
	if ui.content and c then
		local C = Skin.C
		local width = ui.scroll:GetWidth()
		if not width or width < 80 then width = 400 end
		ui.content:SetWidth(width)
		local size = 13 -- before the text size setting, which Skin.SetFont applies
		local y, n = 4, 0
		local function Place(role, text, when, dim, denied, agent, macros)
			n = n + 1
			local b = GetBubble(n)
			local mine = role == "user"
			local system = not mine and role ~= "assistant"
			-- The agent writes paragraphs and code, so its bubbles may run wider.
			local maxW = math.floor(width * (mine and 0.78 or 0.94)) - 8
			local bodyW = maxW - 2 * BUBBLE_PAD_H
			Skin.SetFont(b.body, system and (size - 1) or size,
				system and C.text_system or (dim and C.text_dim or (mine and C.accent_text or C.text)), true)
			b.body:SetWidth(bodyW)
			b.body:SetText(Display(text))
			local h = b.body:GetStringHeight()
			if not h or h < 1 then h = 14 end
			-- The bubble hugs short text; long text wraps at bodyW.
			local textW = (b.body.GetWrappedWidth and b.body:GetWrappedWidth()) or b.body:GetStringWidth() or bodyW
			local innerW = math.min(bodyW, math.max(24, math.ceil(textW) + 2))
			local extra = 0
			if denied then
				b.allow:SetText("Allow " .. table.concat(denied, ", ") .. " & retry")
				b.allow:SetWidth(math.min(bodyW, b.allow:GetWidth()))
				b.allow.chatId = c.id
				b.allow.rules = denied
				b.allow:ClearAllPoints()
				b.allow:SetPoint("TOPLEFT", b.body, "BOTTOMLEFT", 0, -8)
				b.allow:Show()
				innerW = math.max(innerW, b.allow:GetWidth())
				extra = BUBBLE_BUTTON_H + 8
			else
				b.allow:Hide()
			end
			-- One button per macro the agent handed over.
			local shownMacros = 0
			for k, m in ipairs(macros or {}) do
				local mb = b.macroBtns[k]
				if not mb then
					mb = Skin.TextButton(b, "Macro", function(self) WoWAI.InstallMacro(self.macro) end)
					mb:HookScript("OnEnter", function(self)
						GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
						GameTooltip:AddLine(Display(self.macro.name))
						GameTooltip:AddLine(Display(self.macro.body), 1, 1, 1, true)
						GameTooltip:Show()
					end)
					mb:HookScript("OnLeave", function() GameTooltip:Hide() end)
					b.macroBtns[k] = mb
				end
				mb.macro = m
				mb:SetText(WoWAI.MacroLabel(m))
				mb:SetWidth(math.min(bodyW, mb:GetWidth()))
				mb:ClearAllPoints()
				mb:SetPoint("TOPLEFT", b.body, "BOTTOMLEFT", 0, -8 - extra)
				mb:Show()
				innerW = math.max(innerW, mb:GetWidth())
				extra = extra + BUBBLE_BUTTON_H + 6
				shownMacros = k
			end
			for k = shownMacros + 1, #b.macroBtns do b.macroBtns[k]:Hide() end

			b:SetSize(innerW + 2 * BUBBLE_PAD_H, h + 2 * BUBBLE_PAD_V + extra)
			if mine then
				Skin.Box(b, C.bubble_out, C.bubble_out_edge)
			elseif system then
				Skin.Box(b, C.bubble_system, C.bubble_system_edge)
			else
				Skin.Box(b, C.bubble_in, C.bubble_in_edge)
			end
			local labelH = system and 0 or BUBBLE_LABEL_H
			b.who:ClearAllPoints()
			if system then
				b.who:Hide()
			elseif mine then
				b.who:SetPoint("BOTTOMRIGHT", b, "TOPRIGHT", -4, 3)
				b.who:SetText(((when and when ~= "") and (when .. "   ") or "") .. "|cffffd100You|r")
				b.who:Show()
			else
				b.who:SetPoint("BOTTOMLEFT", b, "TOPLEFT", 4, 3)
				b.who:SetText("|cffffd100" .. ReplyAgentName(c, agent) .. "|r" .. ((when and when ~= "") and ("   " .. when) or ""))
				b.who:Show()
			end
			b:ClearAllPoints()
			if mine then
				b:SetPoint("TOPRIGHT", ui.content, "TOPRIGHT", -4, -(y + labelH))
			elseif system then
				b:SetPoint("TOP", ui.content, "TOP", 0, -(y + labelH))
			else
				b:SetPoint("TOPLEFT", ui.content, "TOPLEFT", 4, -(y + labelH))
			end
			b.text = text
			b:Show()
			y = y + labelH + b:GetHeight() + BUBBLE_GAP
		end
		local last = #c.history
		for i, m in ipairs(c.history) do
			-- The Allow button only makes sense on the newest reply, and only while idle.
			local denied = (i == last and not c.pendingId and type(m.denied) == "table" and #m.denied > 0) and m.denied or nil
			Place(m.role, m.text, m.t and date("%H:%M", m.t) or "", false, denied, m.agent, m.macros)
		end
		if c.pendingId then
			local p = c.progress
			local head = "working... " .. ActivityLine(c)
			if run.statusText and run.statusText ~= "" then head = head .. "\n" .. run.statusText end
			Place("assistant", (p and p ~= "") and (head .. "\n\n" .. p) or head, "", true, nil, ChatAgent(c))
		elseif #c.history == 0 then
			if run.restoring then
				Place("system", "Connecting to the bridge and restoring your chats...", "", true)
			elseif not WoWAI.IsConnected() then
				Place("system", "Not connected to the bridge. Start it (npm start in the wow-ai folder, or wow-ai in your project), then click Connect below.", "", true)
			else
				Place("system", "Click the box below and type to start. Shift-click an item, spell or quest to link it into your message. /wow-ai help lists the commands; /ai <text> works from the game chat too.", "", true)
			end
		end
		for i = n + 1, #ui.bubbles do
			ui.bubbles[i]:Hide()
		end
		ui.content:SetHeight(math.max(y, 1))
		C_Timer.After(0.05, function()
			if ui.scroll then
				ui.scroll:SetVerticalScroll(ui.scroll:GetVerticalScrollRange())
			end
		end)
	end
	WoWAI.UpdateStatus()
	WoWAI.RenderChatList()
end

-- Copy box (/wow-ai copy): a selectable EditBox with the last reply pre-highlighted for Ctrl+C.
function WoWAI.ShowCopy(text)
	if not ui.copy then
		local C = Skin.C
		local cf = Skin.BoxFrame("Frame", "WoWAICopy", UIParent, C.popup, C.popup_edge)
		cf:SetSize(560, 320)
		cf:SetPoint("CENTER")
		cf:SetFrameStrata("FULLSCREEN_DIALOG")
		cf:SetMovable(true)
		cf:SetClampedToScreen(true)
		cf:EnableMouse(true)
		cf:RegisterForDrag("LeftButton")
		cf:SetScript("OnDragStart", cf.StartMoving)
		cf:SetScript("OnDragStop", cf.StopMovingOrSizing)
		tinsert(UISpecialFrames, "WoWAICopy")

		local t = Skin.Text(cf, 12, C.gold)
		t:SetPoint("TOPLEFT", cf, "TOPLEFT", 14, -12)
		t:SetText("Text is selected - press Ctrl+C, then Esc")

		local x = Skin.Frame("Button", nil, cf, "UIPanelCloseButton")
		x:SetSize(24, 24)
		x:SetPoint("TOPRIGHT", cf, "TOPRIGHT", -2, -2)
		x:SetScript("OnClick", function() cf:Hide() end)

		local sc = CreateFrame("ScrollFrame", "WoWAICopyScroll", cf)
		sc:SetPoint("TOPLEFT", cf, "TOPLEFT", 14, -36)
		sc:SetPoint("BOTTOMRIGHT", cf, "BOTTOMRIGHT", -20, 14)
		Skin.ScrollBar(sc, 10)
		local eb = CreateFrame("EditBox", "WoWAICopyBox", sc)
		eb:SetMultiLine(true)
		eb:SetAutoFocus(false)
		Skin.SetFont(eb, 13, C.text, true)
		eb:SetMaxLetters(0)
		eb:SetSize(500, 260)
		eb:SetScript("OnEscapePressed", function() cf:Hide() end)
		sc:SetScrollChild(eb)
		sc:HookScript("OnSizeChanged", function(self, w) eb:SetWidth(w) end)
		ui.copy, ui.copyBox = cf, eb
	end
	ui.copyBox:SetText(text)
	ui.copy:Show()
	ui.copyBox:SetFocus()
	ui.copyBox:HighlightText()
end

-- The second line of a chat's row: what it is doing, or what was said last.
local function ChatRowLine(c)
	if c.pendingId then
		return "|cffffd100working...|r " .. ActivityLine(c)
	end
	local m = c.history[#c.history]
	if m and m.role ~= "system" then
		local flat = Trim((tostring(m.text or ""):gsub("%s+", " ")))
		return (m.role == "user" and "You: " or "") .. Display(Utf8Head(flat, 60))
	end
	local parts = {}
	if ChatAgent(c) ~= "" then table.insert(parts, ChatAgentName(c)) end
	local folder = FolderName(ChatFolder(c))
	if folder ~= "" then table.insert(parts, Display(folder)) end
	return #parts > 0 and table.concat(parts, " - ") or "New chat"
end

function WoWAI.RenderChatList()
	if not ui.chatButtons then return end
	local shown = 0
	for i, btn in ipairs(ui.chatButtons) do
		local c = db.chats[i]
		if c then
			shown = i
			local active = c.id == db.activeChat
			btn.chatId = c.id
			btn.icon.icon:SetTexture(Skin.IconPath(ChatIcon(c)))
			btn.label:SetText(Display(c.name))
			Skin.TextColor(btn.label, active and Skin.C.gold or Skin.C.text)
			btn.sub:SetText(ChatRowLine(c))
			local m = c.history[#c.history]
			btn.when:SetText(m and Ago(m.t) or "")
			local unread = c.unread or 0
			btn.badge.text:SetText(unread > 99 and "99+" or tostring(unread))
			btn.badge:SetShown(unread > 0 and not c.pendingId)
			btn.selected:SetShown(active)
			btn:Show()
		else
			btn:Hide()
		end
	end
	if ui.chatList then ui.chatList:SetHeight(math.max(1, shown * ui.chatRowHeight)) end
end

function WoWAI.UpdateMini()
	if not ui.miniBadge then return end
	local unread, working = 0, 0
	for _, c in ipairs(db.chats) do
		unread = unread + (c.unread or 0)
		if c.pendingId then working = working + 1 end
	end
	local t
	if working > 0 and unread > 0 then
		t = "|cff55ff55" .. unread .. " new|r |cffffd100" .. working .. " working|r"
	elseif working > 0 then
		t = "|cffffd100" .. (working == 1 and "working..." or (working .. " working...")) .. "|r"
	elseif unread > 0 then
		t = "|cff55ff55" .. unread .. (unread == 1 and " new reply" or " new replies") .. "|r"
	else
		t = "|cff999999idle|r"
	end
	ui.miniBadge:SetText(t)
	if ui.miniPulse then
		if unread > 0 then
			if not ui.miniPulse:IsPlaying() then ui.miniPulse:Play() end
		else
			ui.miniPulse:Stop()
			ui.miniBadge:SetAlpha(1)
		end
	end
end

local ECHO_DEFAULT = 4000 -- characters of a reply to print into the game chat ("/wow-ai echo <n>")

local function ChatLinks(chat)
	return "  |Hwowai:reply:" .. chat.id .. "|h|cff55ff55[reply]|r|h |Hwowai:open:" .. chat.id .. "|h|cff7ec8ff[open]|r|h"
end

local SUMMARY_LINES = 3 -- lines of the agent's TL;DR block printed in "summary" mode
local SUMMARY_FALLBACK_LINES = 2 -- lines of the reply shown when it came without one

-- Print a reply into the game chat: prefix on the first line, then the text line
-- by line up to the limit, then clickable links. `short` prints one preview line.
-- `summary` (the default) prints the TL;DR block the bridge split off the reply,
-- or the first lines of the reply when the agent didn't write one; the full text
-- is in the window, behind [open].
local function EchoToChat(chat, text, agent, summary)
	local mode = db.settings.echo
	if mode == "off" then return end
	local prefix = "|cff7ec8ff[" .. ReplyAgentName(chat, agent) .. " · " .. Display(chat.name) .. "]|r "
	local body = Display(text)
	if mode == "short" then
		local flat = (body:gsub("%s+", " "))
		if #flat > 200 then flat = Utf8CutBytes(flat, 200) .. " ..." end
		print(prefix .. flat .. ChatLinks(chat))
		return
	end
	if mode == "summary" then
		local source, max = Display(summary or ""), SUMMARY_LINES
		if not source:match("%S") then source, max = body, SUMMARY_FALLBACK_LINES end
		local lines, total = {}, 0
		for line in (source .. "\n"):gmatch("(.-)\n") do
			if line:match("%S") then
				total = total + 1
				if total <= max then table.insert(lines, line) end
			end
		end
		for i, line in ipairs(lines) do
			print((i == 1 and prefix or "    ") .. line)
		end
		if total > max then
			print("    |cff888888... click [open] to read it all|r")
		end
		print("    " .. ChatLinks(chat):sub(3))
		return
	end
	local limit = tonumber(mode) or ECHO_DEFAULT
	local first, shown = true, 0
	for line in (body .. "\n"):gmatch("(.-)\n") do
		if line:match("%S") then
			if shown + #line > limit then
				print("    |cff888888... " .. (#body - shown) .. " more characters, click [open] to read it all|r")
				break
			end
			print((first and prefix or "    ") .. line)
			first = false
			shown = shown + #line
		end
	end
	print("    " .. ChatLinks(chat):sub(3))
end

-- A reply landed. Always play the sound and echo it to the game chat; if that
-- chat isn't on screen, also flash the screen text and light up the mini bar.
function WoWAI.Notify(chat, text, agent, summary)
	if db.settings.sound then pcall(PlaySound, 3081) end
	WoWAI.UpdateMini()
	-- Until a real whisper arrives, /r replies to this chat.
	run.lastMessenger = "agent"
	run.lastReplyChat = chat.id
	EchoToChat(chat, text, agent, summary)
	if db.settings.replyNotice then
		db.settings.replyNotice = nil
		print("|cff66ccff[WoW AI]|r /r no longer answers the agent: it is the game's whisper reply again. Click [reply] or type /ai <text>. \"/wow-ai reply on\" brings it back, but it blocks /tar and battleground chat.")
	end
	if ui.frame and ui.frame:IsShown() and db.activeChat == chat.id then return end
	if UIErrorsFrame and db.settings.notice then
		UIErrorsFrame:AddMessage(ReplyAgentName(chat, agent) .. " replied in " .. Display(chat.name), 0.5, 0.8, 1, 1)
	end
end

-- /r goes to the agent when it was the last one to message you, exactly like
-- whisper reply, and the box shows a "To Codex [chat]:" header while you type.
--
-- The chat type underneath is left alone (a custom type would leak into chat
-- settings); instead the box remembers an agent target, the header is repainted
-- over the game's own, and the send entry points are intercepted. Any other chat
-- type, Tab, Esc or a cleared box drops the target again.
--
-- Opt-in (/wow-ai reply on): replacing the box's methods taints every line sent
-- from it. Out in the world that goes unnoticed, but protected slash commands
-- (/tar, /focus, /cast) are then forbidden, and inside battlegrounds the client
-- blocks SendChatMessage itself, so /s, /i and /raid all fail. Taint can't be
-- undone by putting the originals back: "reply off" gives /r back to whispers
-- at once, and the box is the game's own again after a /reload.
local AGENT_R, AGENT_G, AGENT_B = 0.49, 0.78, 1.0

local function PaintAgentHeader(eb, chat)
	local header = _G[eb:GetName() .. "Header"]
	local suffix = _G[eb:GetName() .. "HeaderSuffix"]
	if not header then return end
	eb.agentPainting = true
	eb:UpdateHeader() -- lay out normally first, then repaint
	eb.agentPainting = nil
	header:SetWidth(0)
	header:SetText("To " .. ChatAgentName(chat) .. " [" .. Display(chat.name) .. "]: ")
	header:SetTextColor(AGENT_R, AGENT_G, AGENT_B)
	if suffix then suffix:Hide() end
	eb:SetTextInsets(15 + header:GetWidth(), 13, 0, 0)
	eb:SetTextColor(AGENT_R, AGENT_G, AGENT_B)
end

local function SendBoxToAgent(eb)
	local chat = FindChat(eb.agentTarget)
	local text = Trim(eb:GetText() or "")
	eb.agentTarget = nil
	eb:ClearChat()
	if chat and db.activeChat ~= chat.id then WoWAI.SwitchChat(chat.id) end
	if text ~= "" then
		WoWAI.Send(text)
	else
		WoWAI.Toggle(true)
		if ui.input then ui.input:SetFocus() end
	end
end

local function HookReplyCommand()
	if not db.settings.replyHook then return end
	for i = 1, (NUM_CHAT_WINDOWS or 10) do
		local eb = _G["ChatFrame" .. i .. "EditBox"]
		if eb and eb.ProcessChatType and not eb.agentReplyHooked then
			eb.agentReplyHooked = true

			local origProcess = eb.ProcessChatType
			eb.ProcessChatType = function(self, msg, index, send, ...)
				if index ~= "REPLY" then
					self.agentTarget = nil
					return origProcess(self, msg, index, send, ...)
				end
				if not (db and db.settings.replyHook and run.lastMessenger == "agent") then
					self.agentTarget = nil
					return origProcess(self, msg, index, send, ...)
				end
				local chat = FindChat(run.lastReplyChat) or ActiveChat()
				if send == 1 then
					self:SetText(msg or "")
					self.agentTarget = chat and chat.id
					SendBoxToAgent(self)
					return true
				end
				self.agentTarget = chat and chat.id
				self:SetText(msg or "")
				if chat then PaintAgentHeader(self, chat) end
				return true
			end

			-- Enter arrives here; nothing below us ever sees an agent-targeted box.
			for _, name in ipairs({ "SendMessage", "SendText" }) do
				local orig = eb[name]
				if orig then
					eb[name] = function(self, ...)
						if self.agentTarget then
							SendBoxToAgent(self)
							return
						end
						return orig(self, ...)
					end
				end
			end

			-- Anything that repaints the header normally (Tab, /s, sticky reset) ends agent mode.
			hooksecurefunc(eb, "UpdateHeader", function(self)
				if not self.agentPainting then self.agentTarget = nil end
			end)
			hooksecurefunc(eb, "ClearChat", function(self)
				self.agentTarget = nil
			end)
		end
	end
end

-- Clicks on our [reply] / [open] links in the chat frame.
hooksecurefunc("SetItemRef", function(link)
	local action, chatId = tostring(link):match("^wowai:(%a+):(%w+)")
	if not action or not db then return end
	if FindChat(chatId) then WoWAI.SwitchChat(chatId) end
	WoWAI.Toggle(true)
	if action == "reply" and ui.input then ui.input:SetFocus() end
end)

-- Shift-clicking an item, spell, quest or name puts its link into the chat box
-- being typed in. Blizzard's insert function only knows its own boxes, so when
-- ours has the keyboard, take the link too. With no box focused the shift-click
-- keeps its normal meaning (splitting a stack, for one).
--
-- On this client (modern UI code, Blizzard_ChatFrameUtil) every shift-click
-- ends in ChatFrameUtil.InsertLink; ChatEdit_InsertLink is the older global
-- name, hooked only where the new one is missing so one click inserts once.
local function TakeLink(text)
	if text and text ~= "" and ui.input and ui.input:HasFocus() then
		ui.input:Insert(text)
	end
end
if type(ChatFrameUtil) == "table" and type(ChatFrameUtil.InsertLink) == "function" then
	hooksecurefunc(ChatFrameUtil, "InsertLink", TakeLink)
elseif type(ChatEdit_InsertLink) == "function" then
	hooksecurefunc("ChatEdit_InsertLink", TakeLink)
end

---------------------------------------------------------------------------
-- UI
---------------------------------------------------------------------------

local SIDEBAR_W = 214
local COMPOSER_H = 52
local STATUS_H = 22
local CHAT_ROW_H = 44

-- The bridge's status light: a coloured dot with the details in its tooltip.
local function MakeDot(parent)
	local holder = CreateFrame("Frame", nil, parent)
	holder:SetSize(14, 14)
	local dot = Skin.Dot(holder, 10)
	dot:SetPoint("CENTER", holder, "CENTER", 0, 0)
	Skin.Tint(dot, Skin.C.off)
	holder:EnableMouse(true)
	holder:SetScript("OnEnter", function(self)
		GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
		GameTooltip:SetText(dot.tip or "Bridge status", 0.9, 0.9, 0.9, 1, true)
		GameTooltip:Show()
	end)
	holder:SetScript("OnLeave", function() GameTooltip:Hide() end)
	return holder, dot
end

local function BuildUI()
	if ui.frame then return end
	local s = db.settings
	local C = Skin.C
	Skin.SetAccent(s.highlight)
	Skin.SetTextScale(s.textScale)

	-- The game's portrait window: the picture in the corner is the open chat's
	-- icon, and the band beside it carries the chat's title and folder.
	local template = Skin.WindowTemplate()
	local f = CreateFrame("Frame", "WoWAIFrame", UIParent, template)
	ui.frame = f
	f:SetSize(s.width, s.height)
	if s.point then
		f:SetPoint(s.point, UIParent, s.relPoint or s.point, s.x or 0, s.y or 0)
	else
		f:SetPoint("CENTER")
	end
	f:SetScale(s.scale or 1)
	f:SetFrameStrata("DIALOG")
	f:SetMovable(true)
	f:SetResizable(true)
	f:SetClampedToScreen(true)
	f:SetResizeBounds(640, 400)
	f:EnableMouse(true)
	f:RegisterForDrag("LeftButton")
	f:SetScript("OnDragStart", f.StartMoving)
	f:SetScript("OnDragStop", function(self)
		self:StopMovingOrSizing()
		local point, _, relPoint, x, y = self:GetPoint()
		s.point, s.relPoint, s.x, s.y = point, relPoint, x, y
	end)
	local w = Skin.Window(f, template, "WoW AI")
	ui.window = w
	-- The template's border art and its close button sit on raised frame levels;
	-- what we add to the title bar and the band goes on a frame at least as high.
	local chrome = CreateFrame("Frame", nil, f)
	chrome:SetAllPoints()
	chrome:SetFrameLevel(math.max(w.close:GetFrameLevel() or 0, (f:GetFrameLevel() or 1) + 5))
	f:Hide()
	tinsert(UISpecialFrames, "WoWAIFrame")

	-----------------------------------------------------------------------
	-- Title bar: new chat and the status light on the left, settings and
	-- minimize next to the close button on the right.
	-----------------------------------------------------------------------
	-- The X hides everything (as the mini bar's X does); the dash collapses to the
	-- mini bar, which is also what Esc does (see OnHide).
	w.close:SetScript("OnClick", function() WoWAI.Toggle(false) end)
	Skin.Tooltip(w.close, "Close", "Hide the window completely. /wow-ai brings it back; the agent keeps working.", "ANCHOR_BOTTOMLEFT")

	local mini = CreateFrame("Button", nil, chrome)
	mini:SetSize(w.barSize, w.barSize)
	mini:SetPoint("RIGHT", w.close, "LEFT", -3, 0)
	local dash = mini:CreateTexture(nil, "ARTWORK")
	dash:SetSize(9, 2)
	dash:SetPoint("CENTER", mini, "CENTER", 0, -3)
	Skin.Fill(dash, C.gold)
	local miniGlow = mini:CreateTexture(nil, "HIGHLIGHT")
	miniGlow:SetAllPoints()
	miniGlow:SetTexture("Interface\\Buttons\\UI-Common-MouseHilight")
	miniGlow:SetBlendMode("ADD")
	mini:SetScript("OnClick", function() WoWAI.Minimize(true) end)
	Skin.Tooltip(mini, "Minimize to the small bar  (Esc)", "The agent keeps working; the bar shows when a reply lands.", "ANCHOR_BOTTOMLEFT")

	local gear = Skin.IconButton(chrome, "settings.png", w.barSize, function() WoWAI.ToggleSettings() end)
	gear:SetPoint("RIGHT", mini, "LEFT", -3, 0)
	Skin.Tooltip(gear, "Settings", nil, "ANCHOR_BOTTOMLEFT")

	local newChat = Skin.IconButton(chrome, "new_chat.png", w.barSize, function() WoWAI.NewChat() end)
	newChat:SetPoint("LEFT", f, "TOPLEFT", w.barLeft, w.barY)
	Skin.Tooltip(newChat, "New chat", "A new chat is its own agent session, like a new terminal.")

	local dotHolder, dot = MakeDot(chrome)
	dotHolder:SetPoint("LEFT", newChat, "RIGHT", 6, 0)
	ui.dot = dot

	-- Esc (via UISpecialFrames) just calls Hide(); treat that as a minimize unless
	-- we're hiding on purpose. Ignore hides caused by the whole UI going away.
	f:SetScript("OnHide", function()
		if ui.quitting then
			ui.quitting = nil
			return
		end
		if not db or not db.settings.shown or not UIParent:IsShown() then return end
		db.settings.minimized = true
		if ui.mini then ui.mini:Show() end
		WoWAI.UpdateMini()
	end)

	-- The band beside the picture: the open chat's title, then its agent and
	-- folder. A click on the picture changes the chat's icon.
	local headTitle = Skin.Text(chrome, 15, C.gold)
	headTitle:SetPoint("TOPLEFT", f, "TOPLEFT", w.bandLeft, -27)
	headTitle:SetPoint("RIGHT", f, "RIGHT", -16, 0)
	headTitle:SetWordWrap(false)
	ui.headTitle = headTitle

	local cwd = Skin.Text(chrome, 10, C.text_dim)
	cwd:SetPoint("TOPLEFT", headTitle, "BOTTOMLEFT", 0, -3)
	cwd:SetPoint("RIGHT", f, "RIGHT", -16, 0)
	cwd:SetWordWrap(false)
	ui.cwd = cwd

	w.iconSpot:EnableMouse(true)
	w.iconSpot:SetScript("OnMouseUp", function()
		local c = ActiveChat()
		if c and not (ui.settings and ui.settings:IsShown()) then WoWAI.IconPrompt(c.id) end
	end)
	Skin.Tooltip(w.iconSpot, "Change this chat's icon", nil, "ANCHOR_RIGHT")

	-- Everything below the band that belongs to chatting; the settings panel
	-- takes its place while it is open (see ToggleSettings).
	local main = CreateFrame("Frame", nil, f)
	main:SetPoint("TOPLEFT", f, "TOPLEFT", w.left, -w.top)
	main:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -w.right, w.bottom)
	ui.main = main

	-----------------------------------------------------------------------
	-- Left: the chats
	-----------------------------------------------------------------------
	local side = Skin.Inset(main)
	side:SetPoint("TOPLEFT", main, "TOPLEFT", 0, 0)
	side:SetPoint("BOTTOMLEFT", main, "BOTTOMLEFT", 0, 0)
	side:SetWidth(SIDEBAR_W)

	local newBtn = Skin.TextButton(side, "New chat", function() WoWAI.NewChat() end, SIDEBAR_W - 16)
	newBtn:SetPoint("TOP", side, "TOP", 0, -7)

	-- Per-chat menu: Rename, Folder, Agent and Icon, opened by right-clicking a
	-- chat row. A plain frame of our own rather than a Blizzard dropdown, so it
	-- looks the same on every client.
	local MENU_W, MENU_ROW = 124, 20
	local menu = Skin.BoxFrame("Frame", "WoWAIChatMenu", f, C.popup, C.popup_edge)
	menu:SetSize(MENU_W, 5 * MENU_ROW + 14)
	menu:SetFrameStrata("TOOLTIP")
	menu:EnableMouse(true)
	menu.title = Skin.Text(menu, 10, C.text_faint)
	menu.title:SetPoint("TOPLEFT", menu, "TOPLEFT", 10, -9)
	menu.title:SetPoint("RIGHT", menu, "RIGHT", -8, 0)
	menu.title:SetWordWrap(false)
	local function MenuItem(label, order, onClick)
		local it = CreateFrame("Button", nil, menu)
		it:SetSize(MENU_W - 10, MENU_ROW)
		it:SetPoint("TOPLEFT", menu, "TOPLEFT", 5, -7 - order * MENU_ROW)
		Skin.ListArt(it)
		it.label = Skin.Text(it, 11, C.text)
		it.label:SetPoint("LEFT", it, "LEFT", 8, 0)
		it.label:SetText(label)
		it:SetScript("OnClick", function()
			menu:Hide()
			onClick(menu.chatId)
		end)
		return it
	end
	MenuItem("Rename...", 1, WoWAI.RenamePrompt)
	MenuItem("Folder...", 2, WoWAI.FolderPrompt)
	MenuItem("Agent...", 3, WoWAI.AgentPrompt)
	MenuItem("Icon...", 4, function(id) WoWAI.IconPrompt(id) end)
	-- Close once the mouse has wandered away from the menu and the row it came from.
	menu:SetScript("OnUpdate", function(self, dt)
		if not MouseIsOver then return end
		if MouseIsOver(self) or (self.owner and MouseIsOver(self.owner)) then
			self.away = 0
		else
			self.away = (self.away or 0) + dt
			if self.away > 0.5 then self:Hide() end
		end
	end)
	menu:Hide()
	ui.chatMenu = menu

	function WoWAI.ShowChatMenu(chatId, anchor)
		local c = FindChat(chatId)
		if not c then return end
		if menu:IsShown() and menu.chatId == chatId then
			menu:Hide()
			return
		end
		menu.chatId = chatId
		menu.owner = anchor
		menu.away = 0
		menu.title:SetText(Display(c.name))
		menu:ClearAllPoints()
		menu:SetPoint("TOPLEFT", anchor, "BOTTOMLEFT", 8, 2)
		menu:Show()
	end

	-- Icon picker: every icon a chat can wear, grouped as Skin.lua lists them.
	-- "Automatic" goes back to the icon picked from what the chat is about.
	function WoWAI.IconPrompt(chatId)
		local c = FindChat(chatId)
		if not c then return end
		local p = ui.iconPicker
		if not p then
			local COLS, CELL, PAD = 10, 32, 14
			local rows = math.ceil(#Skin.ICON_LIST / COLS)
			p = Skin.BoxFrame("Frame", "WoWAIIconPicker", f, C.popup, C.popup_edge)
			p:SetSize(COLS * CELL + 2 * PAD, rows * CELL + 2 * PAD + 58)
			p:SetFrameStrata("TOOLTIP")
			p:SetPoint("CENTER", f, "CENTER", 0, 0)
			p:EnableMouse(true)
			p.title = Skin.Text(p, 12, C.gold)
			p.title:SetPoint("TOPLEFT", p, "TOPLEFT", PAD, -PAD)
			p.title:SetPoint("RIGHT", p, "RIGHT", -34, 0)
			p.title:SetWordWrap(false)
			local x = Skin.Frame("Button", nil, p, "UIPanelCloseButton")
			x:SetSize(24, 24)
			x:SetPoint("TOPRIGHT", p, "TOPRIGHT", -2, -2)
			x:SetScript("OnClick", function() p:Hide() end)
			p.cells = {}
			for i, icon in ipairs(Skin.ICON_LIST) do
				local cell = CreateFrame("Button", nil, p)
				cell:SetSize(CELL - 4, CELL - 4)
				cell:SetPoint("TOPLEFT", p, "TOPLEFT", PAD + ((i - 1) % COLS) * CELL, -PAD - 22 - math.floor((i - 1) / COLS) * CELL)
				cell.icon = icon
				local holder = Skin.RoundIcon(cell, CELL - 8)
				holder:SetPoint("CENTER", cell, "CENTER", 0, 0)
				holder.icon:SetTexture(Skin.IconPath(icon))
				cell.ring = Skin.Rounded(cell, 6, C.accent, "BACKGROUND")
				local hl = cell:CreateTexture(nil, "HIGHLIGHT")
				hl:SetAllPoints()
				hl:SetTexture("Interface\\Buttons\\ButtonHilight-Square")
				hl:SetBlendMode("ADD")
				cell:SetScript("OnClick", function(self)
					local chat = FindChat(p.chatId)
					if chat then chat.icon, chat.iconBy = self.icon, "hand" end
					p:Hide()
					WoWAI.Render()
				end)
				cell:SetScript("OnEnter", function(self)
					GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
					GameTooltip:SetText(Skin.IconKindName(self.icon) or "Icon")
					GameTooltip:Show()
				end)
				cell:SetScript("OnLeave", function() GameTooltip:Hide() end)
				p.cells[i] = cell
			end
			local auto = Skin.TextButton(p, "Automatic", function()
				local chat = FindChat(p.chatId)
				if chat then chat.icon, chat.iconBy = nil, nil end
				p:Hide()
				WoWAI.Render()
			end)
			auto:SetPoint("BOTTOMLEFT", p, "BOTTOMLEFT", PAD, PAD)
			Skin.Tooltip(auto, "Automatic", "Pick the icon from what the chat is about.", "ANCHOR_RIGHT")
			ui.iconPicker = p
		end
		p.chatId = chatId
		p.title:SetText("Icon for " .. Display(c.name))
		local current = ChatIcon(c)
		for _, cell in ipairs(p.cells) do cell.ring.SetShown(cell.icon == current) end
		p:Show()
	end

	local listScroll = CreateFrame("ScrollFrame", nil, side)
	listScroll:SetPoint("TOPLEFT", side, "TOPLEFT", 4, -36)
	listScroll:SetPoint("BOTTOMRIGHT", side, "BOTTOMRIGHT", -6, 5)
	Skin.ScrollBar(listScroll, 3)
	local list = CreateFrame("Frame", nil, listScroll)
	list:SetSize(SIDEBAR_W - 10, 1)
	listScroll:SetScrollChild(list)
	ui.chatList = list
	ui.chatRowHeight = CHAT_ROW_H

	ui.chatButtons = {}
	for i = 1, MAX_CHATS do
		local b = CreateFrame("Button", nil, list)
		b:SetSize(SIDEBAR_W - 14, CHAT_ROW_H - 2)
		b:SetPoint("TOPLEFT", list, "TOPLEFT", 1, -(i - 1) * CHAT_ROW_H)
		b.selected = Skin.ListArt(b)

		b.icon = Skin.RoundIcon(b, 32)
		b.icon:SetPoint("LEFT", b, "LEFT", 5, 0)
		b.when = Skin.Text(b, 9, C.text_faint)
		b.when:SetPoint("TOPRIGHT", b, "TOPRIGHT", -6, -7)
		b.label = Skin.Text(b, 12, C.text)
		b.label:SetPoint("TOPLEFT", b.icon, "TOPRIGHT", 8, -2)
		b.label:SetPoint("RIGHT", b.when, "LEFT", -6, 0)
		b.label:SetWordWrap(false)
		b.sub = Skin.Text(b, 10, C.text_dim)
		b.sub:SetPoint("BOTTOMLEFT", b.icon, "BOTTOMRIGHT", 8, 2)
		b.sub:SetPoint("RIGHT", b, "RIGHT", -28, 0)
		b.sub:SetWordWrap(false)

		-- Unread replies, as a pill in the corner.
		b.badge = CreateFrame("Frame", nil, b)
		b.badge:SetSize(20, 14)
		b.badge:SetPoint("BOTTOMRIGHT", b, "BOTTOMRIGHT", -5, 5)
		Skin.Rounded(b.badge, 7, C.accent)
		b.badge.text = Skin.Text(b.badge, 9, { 0, 0, 0, 1 })
		b.badge.text:SetShadowColor(0, 0, 0, 0)
		b.badge.text:SetPoint("CENTER", b.badge, "CENTER", 0, 0)
		b.badge:Hide()

		-- Trash can: delete this chat (asks first). Only there while the mouse
		-- is on the row, where it takes the unread pill's place.
		b.del = Skin.IconButton(b, "remove.png", 18, function() WoWAI.ConfirmDelete(b.chatId) end, true)
		b.del.rest = C.text_dim
		Skin.Tint(b.del.glyph, b.del.rest)
		b.del:SetPoint("BOTTOMRIGHT", b, "BOTTOMRIGHT", -4, 3)
		b.del:Hide()
		Skin.Tooltip(b.del, "Delete this chat", nil, "ANCHOR_RIGHT")
		local function Hover()
			local over = b:IsMouseOver() and true or false
			b.del:SetShown(over)
			if over then
				b.badge:Hide()
			else
				local c = FindChat(b.chatId)
				b.badge:SetShown(c ~= nil and (c.unread or 0) > 0 and not c.pendingId)
			end
		end
		b:HookScript("OnEnter", Hover)
		b:HookScript("OnLeave", Hover)
		b.del:HookScript("OnLeave", Hover)

		-- Left-click switches to the chat; right-click opens its menu (Rename,
		-- Folder, Agent, Icon). A second right-click on the same row closes it.
		b:RegisterForClicks("LeftButtonUp", "RightButtonUp")
		b:SetScript("OnClick", function(self, button)
			if button == "RightButton" then
				WoWAI.ShowChatMenu(self.chatId, self)
			else
				WoWAI.SwitchChat(self.chatId)
			end
		end)
		b:SetScript("OnDoubleClick", function(self)
			WoWAI.SwitchChat(self.chatId)
			WoWAI.RenamePrompt(self.chatId)
		end)
		b:Hide()
		ui.chatButtons[i] = b
	end
	-- The rows are as tall as their icon, or as two lines of text when that is more.
	function ui.layoutChatRows()
		local icon = db.settings.iconSize or 32
		local rowH = math.max(icon + 10, math.floor(30 * (db.settings.textScale or 1)) + 12)
		ui.chatRowHeight = rowH
		for i, b in ipairs(ui.chatButtons) do
			b:SetHeight(rowH - 2)
			b:ClearAllPoints()
			b:SetPoint("TOPLEFT", list, "TOPLEFT", 1, -(i - 1) * rowH)
			b.icon:SetSize(icon, icon)
		end
	end
	ui.layoutChatRows()

	-----------------------------------------------------------------------
	-- Right: the open chat
	-----------------------------------------------------------------------
	-- The message box, with Send at its right end like a messaging app.
	local comp = CreateFrame("Frame", nil, main)
	comp:SetPoint("BOTTOMLEFT", side, "BOTTOMRIGHT", 4, 0)
	comp:SetPoint("BOTTOMRIGHT", main, "BOTTOMRIGHT", 0, 0)
	comp:SetHeight(COMPOSER_H)

	local SEND_ROOM, CONNECT_ROOM = 40, 104
	local inputBg = Skin.BoxFrame("Frame", nil, comp, C.input, C.input_edge)
	inputBg:SetPoint("TOPLEFT", comp, "TOPLEFT", 0, 0)
	inputBg:SetPoint("BOTTOMRIGHT", comp, "BOTTOMRIGHT", -SEND_ROOM, 0)

	local inScroll = CreateFrame("ScrollFrame", "WoWAIInputScroll", inputBg)
	inScroll:SetPoint("TOPLEFT", inputBg, "TOPLEFT", 9, -7)
	inScroll:SetPoint("BOTTOMRIGHT", inputBg, "BOTTOMRIGHT", -14, 7)
	Skin.ScrollBar(inScroll, 8)

	local input = CreateFrame("EditBox", "WoWAIInput", inScroll)
	input:SetMultiLine(true)
	input:SetAutoFocus(false)
	Skin.SetFont(input, 13, C.text, true)
	input:SetMaxLetters(0)
	input:SetSize(500, 36)
	input:SetScript("OnEnterPressed", function() WoWAI.SendFromInput() end)
	input:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
	inScroll:SetScrollChild(input)
	inScroll:HookScript("OnSizeChanged", function(self, width, height)
		input:SetWidth(width)
	end)
	-- Keep the line being typed in view.
	input:SetScript("OnCursorChanged", function(self, _, y, _, h)
		local view = inScroll:GetHeight() or 0
		local at = inScroll:GetVerticalScroll() or 0
		local lineTop, lineBottom = -(y or 0), -(y or 0) + (h or 0)
		if lineTop < at then
			inScroll:SetVerticalScroll(lineTop)
		elseif lineBottom > at + view then
			inScroll:SetVerticalScroll(lineBottom - view)
		end
	end)
	inputBg:EnableMouse(true)
	inputBg:SetScript("OnMouseDown", function() input:SetFocus() end)
	ui.input = input

	-- A hint while the box is empty and not being typed in.
	local hint = Skin.Text(inputBg, 12, C.text_faint, true)
	hint:SetPoint("TOPLEFT", inputBg, "TOPLEFT", 10, -9)
	hint:SetText("Enter to send")
	local function Hint()
		hint:SetShown((input:GetText() or "") == "" and not input:HasFocus())
	end
	input:HookScript("OnTextChanged", Hint)
	input:HookScript("OnEditFocusGained", Hint)
	input:HookScript("OnEditFocusLost", Hint)

	local send = Skin.IconButton(comp, "send.png", 28, function() WoWAI.SendFromInput() end)
	send:SetPoint("RIGHT", comp, "RIGHT", -4, 0)
	send.rest, send.lit = C.accent, C.text
	Skin.Tint(send.glyph, send.rest)
	Skin.Tooltip(send, "Send  (Enter)", nil, "ANCHOR_TOP")
	ui.send = send

	-- Connect stands in for Send until the bridge has been seen (see UpdateConnect).
	local connect = Skin.TextButton(comp, "Connect", function() WoWAI.Connect() end, CONNECT_ROOM - 8)
	connect:SetHeight(26)
	connect:SetPoint("RIGHT", comp, "RIGHT", 0, 0)
	Skin.Tooltip(connect, "Connect to the bridge", "The bridge must be running on this PC (npm start in wow-ai, or wow-ai in your project). The light turns green once it answers.", "ANCHOR_TOP")
	connect:Hide()
	ui.connect = connect
	-- Connect is wider than Send, so the message box gives it room.
	function ui.layoutComposer(connected)
		inputBg:SetPoint("BOTTOMRIGHT", comp, "BOTTOMRIGHT", -(connected and SEND_ROOM or CONNECT_ROOM), 0)
	end

	-- One line of status above the message box, with the few actions that go
	-- with it at its right end: Clear always, Resend while a message is in
	-- flight, Reload when the reload path would do something (see UpdateStatus).
	local statusRow = CreateFrame("Frame", nil, main)
	statusRow:SetPoint("BOTTOMLEFT", comp, "TOPLEFT", 0, 0)
	statusRow:SetPoint("BOTTOMRIGHT", comp, "TOPRIGHT", 0, 0)
	statusRow:SetHeight(STATUS_H)

	local function Action(label, onClick, tip)
		local b = Skin.TextButton(statusRow, label, onClick, nil, true)
		b:SetHeight(18)
		if tip then Skin.Tooltip(b, label, tip, "ANCHOR_TOP") end
		return b
	end
	local clear = Action("Clear", function()
		local c = ActiveChat()
		if c then wipe(c.history) end
		WoWAI.Render()
	end, "Empty this chat's transcript. The agent's session is kept.")
	local resend = Action("Resend", function() WoWAI.Resend() end, "Send the waiting message again.")
	resend:Hide()
	ui.resend = resend
	local refresh = Action("Reload", function() SafeReload() end, "Reload the UI to fetch the reply (the fallback path).")
	refresh:Hide()
	ui.refresh = refresh

	local status = Skin.Text(statusRow, 10, C.text_dim)
	status:SetPoint("LEFT", statusRow, "LEFT", 4, 0)
	status:SetPoint("RIGHT", statusRow, "RIGHT", -70, 0)
	status:SetWordWrap(false)
	ui.status = status

	local actions = { clear, resend, refresh }
	function ui.layoutActions()
		local x = -2
		for _, b in ipairs(actions) do
			b:ClearAllPoints()
			if b:IsShown() then
				b:SetPoint("RIGHT", statusRow, "RIGHT", x, 0)
				x = x - b:GetWidth() - 3
			end
		end
		status:SetPoint("RIGHT", statusRow, "RIGHT", x - 4, 0)
	end
	ui.layoutActions()

	-- Transcript: a scrolling stack of message bubbles, in its own sunken panel.
	local pane = Skin.Inset(main)
	pane:SetPoint("TOPLEFT", side, "TOPRIGHT", 4, 0)
	pane:SetPoint("RIGHT", main, "RIGHT", 0, 0)
	pane:SetPoint("BOTTOM", statusRow, "TOP", 0, 1)

	local scroll = CreateFrame("ScrollFrame", "WoWAIScroll", pane)
	scroll:SetPoint("TOPLEFT", pane, "TOPLEFT", 8, -8)
	scroll:SetPoint("BOTTOMRIGHT", pane, "BOTTOMRIGHT", -16, 6)
	Skin.ScrollBar(scroll, 11)
	ui.scroll = scroll

	local content = CreateFrame("Frame", "WoWAIContent", scroll)
	content:SetSize(500, 1)
	scroll:SetScrollChild(content)
	ui.content = content
	ui.bubbles = {}
	scroll:HookScript("OnSizeChanged", function(self, width, height)
		if ui.frame:IsShown() then WoWAI.Render() end
	end)

	-- What the transcript gives way to while the bridge has not been seen: what
	-- the bridge is, and the three steps that start it (see UpdateConnect).
	local card = CreateFrame("Frame", nil, pane)
	card:SetPoint("TOPLEFT", pane, "TOPLEFT", 8, -8)
	card:SetPoint("BOTTOMRIGHT", pane, "BOTTOMRIGHT", -8, 8)
	card:Hide()
	ui.connectCard = card
	local cardIcon = Skin.RoundIcon(card, 44)
	cardIcon:SetPoint("TOP", card, "TOP", 0, -14)
	cardIcon.icon:SetTexture(Skin.IconPath("Trade_Engineering"))
	local cardTitle = Skin.Text(card, 16, C.gold)
	cardTitle:SetPoint("TOP", cardIcon, "BOTTOM", 0, -8)
	cardTitle:SetText("Not connected to the bridge")
	local cardText = Skin.Text(card, 12, C.text, true)
	cardText:SetPoint("TOPLEFT", card, "TOPLEFT", 36, -96)
	cardText:SetPoint("TOPRIGHT", card, "TOPRIGHT", -36, -96)
	cardText:SetWordWrap(true)
	cardText:SetSpacing(2)
	cardText:SetText("WoW AI reaches your coding agent through the bridge, a small program that runs in a terminal on this PC. The game has not heard from it.\n\n"
		.. "|cffffd1001.|r  Open a terminal in the wow-ai folder.\n"
		.. "|cffffd1002.|r  Run  |cffffd100npm start|r  and leave that window open.\n"
		.. "|cffffd1003.|r  Click Connect.\n\n"
		.. "|cffaaaaaaFirst time? The agent (Claude Code, Codex, ...) must be installed and logged in: run it once by itself in a terminal.|r")
	local cardConnect = Skin.TextButton(card, "Connect", function() WoWAI.Connect() end, 150)
	cardConnect:SetHeight(26)
	cardConnect:SetPoint("TOP", cardText, "BOTTOM", -60, -14)
	ui.cardConnect = cardConnect
	local cardAside = Skin.TextButton(card, "Show the chat", function()
		ui.cardAside = true
		WoWAI.UpdateConnect()
	end, 110)
	cardAside:SetHeight(26)
	cardAside:SetPoint("LEFT", cardConnect, "RIGHT", 8, 0)

	-- A named, always-present button so a keybinding can click it (see /wow-ai bind).
	local hotkey = CreateFrame("Button", "WoWAIRefreshButton", UIParent)
	hotkey:SetSize(1, 1)
	hotkey:SetPoint("TOPLEFT", UIParent, "TOPLEFT", -10, 10)
	hotkey:SetScript("OnClick", function()
		local c = ActiveChat()
		if c and c.pendingId then
			WoWAI.Send("")
		else
			WoWAI.Toggle()
		end
	end)

	-- Resize grip: the chat frame's own corner.
	local grip = CreateFrame("Button", nil, f)
	grip:SetSize(16, 16)
	grip:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -3, 3)
	grip:SetFrameLevel((f:GetFrameLevel() or 1) + 20)
	grip:SetNormalTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Up")
	grip:SetHighlightTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Highlight")
	grip:SetPushedTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Down")
	grip:SetScript("OnMouseDown", function() f:StartSizing("BOTTOMRIGHT") end)
	grip:SetScript("OnMouseUp", function()
		f:StopMovingOrSizing()
		s.width, s.height = f:GetSize()
	end)

	-----------------------------------------------------------------------
	-- Mini bar: what the window collapses into. Click it to expand, drag to move.
	-----------------------------------------------------------------------
	local m = Skin.BoxFrame("Frame", "WoWAIMini", UIParent, C.popup, C.popup_edge)
	ui.mini = m
	m:SetSize(250, 30)
	if s.miniPoint then
		m:SetPoint(s.miniPoint, UIParent, s.miniRelPoint or s.miniPoint, s.miniX or 0, s.miniY or 0)
	else
		m:SetPoint("TOP", UIParent, "TOP", 0, -40)
	end
	m:SetScale(s.scale or 1)
	m:SetFrameStrata("DIALOG")
	m:SetMovable(true)
	m:SetClampedToScreen(true)
	m:EnableMouse(true)
	m:RegisterForDrag("LeftButton")
	m:SetScript("OnDragStart", function(self)
		self.dragging = true
		self:StartMoving()
	end)
	m:SetScript("OnDragStop", function(self)
		self:StopMovingOrSizing()
		local point, _, relPoint, x, y = self:GetPoint()
		s.miniPoint, s.miniRelPoint, s.miniX, s.miniY = point, relPoint, x, y
		C_Timer.After(0, function() self.dragging = nil end)
	end)
	m:SetScript("OnMouseUp", function(self, button)
		if button == "LeftButton" and not self.dragging then
			WoWAI.Minimize(false)
		end
	end)
	m:Hide()

	local miniDotHolder, miniDot = MakeDot(m)
	miniDotHolder:SetPoint("LEFT", m, "LEFT", 9, 0)
	ui.miniDot = miniDot

	local mlabel = Skin.Text(m, 12, C.gold)
	mlabel:SetPoint("LEFT", miniDotHolder, "RIGHT", 6, 0)
	mlabel:SetText("WoW AI")

	local badge = Skin.Text(m, 11, C.text)
	badge:SetPoint("LEFT", mlabel, "RIGHT", 8, 0)
	badge:SetPoint("RIGHT", m, "RIGHT", -28, 0)
	badge:SetWordWrap(false)
	ui.miniBadge = badge

	local ok, pulse = pcall(function()
		local g = badge:CreateAnimationGroup()
		local a1 = g:CreateAnimation("Alpha")
		a1:SetFromAlpha(1)
		a1:SetToAlpha(0.25)
		a1:SetDuration(0.6)
		a1:SetOrder(1)
		local a2 = g:CreateAnimation("Alpha")
		a2:SetFromAlpha(0.25)
		a2:SetToAlpha(1)
		a2:SetDuration(0.6)
		a2:SetOrder(2)
		g:SetLooping("REPEAT")
		return g
	end)
	if ok then ui.miniPulse = pulse end

	local mclose = Skin.Frame("Button", nil, m, "UIPanelCloseButton")
	mclose:SetSize(24, 24)
	mclose:SetPoint("RIGHT", m, "RIGHT", -2, 0)
	mclose:SetScript("OnClick", function() WoWAI.Toggle(false) end)
	Skin.Tooltip(mclose, "Quit: hide completely (/wow-ai brings it back)", nil, "ANCHOR_LEFT")
end

function WoWAI.Toggle(show)
	if not ui.frame then return end
	if show == nil then show = not ui.frame:IsShown() end
	if show then
		if ui.showingSettings and not ui.openingSettings then WoWAI.ToggleSettings(false) end
		db.settings.minimized = false
		local c = ActiveChat()
		if c then c.unread = 0 end
	end
	if ui.mini then ui.mini:Hide() end
	if not show then ui.quitting = true end
	ui.frame:SetShown(show)
	ui.quitting = nil
	db.settings.shown = show
	if show then
		WoWAI.Render()
		-- No auto-focus: the game keeps the keyboard until you click the box.
		-- No automatic hello either: if the bridge hasn't been seen, the panel
		-- shows Connect in place of Send and waits for a click.
	end
	WoWAI.UpdateMini()
end

function WoWAI.Minimize(mini)
	if not ui.frame then return end
	if mini == nil then mini = not db.settings.minimized end
	if mini then
		db.settings.minimized = true
		db.settings.shown = true
		ui.frame:Hide() -- OnHide shows the mini bar
		if ui.mini and not ui.mini:IsShown() then ui.mini:Show() end
		WoWAI.UpdateMini()
	else
		WoWAI.Toggle(true)
	end
end

---------------------------------------------------------------------------
-- Slash commands
---------------------------------------------------------------------------

local HELP = table.concat({
	"/wow-ai                        toggle the window (/ai, /wowai and the old /wow-claude are the same command)",
	"/wow-ai mini                   collapse to the small bar (click the bar to expand)",
	"/wow-ai hide                   hide the window completely",
	"/wow-ai settings               open the settings panel (the gear in the title bar)",
	"/ai <text>                         send <text> to the current chat straight from the game chat box (/wow-ai <text> too). A message that starts with a command word is still sent when the rest of the line doesn't fit that command",
	"/wow-ai reply on|off           /r replies to the agent when it was the last to message you (off by default: while on, /tar and battleground chat are blocked, until off and a /reload)",
	"/wow-ai echo summary|full|short|off|<chars>   how much of each reply to print in the game chat (summary = the agent's closing TL;DR lines)",
	"/wow-ai longchat on|off        let the game chat box take 4000 characters (for long /ai messages)",
	"/wow-ai new [name]             start a new chat (its own agent session, like a new terminal)",
	"/wow-ai chat <n|name>          switch chats (or click one in the left panel)",
	"/wow-ai rename [name]          rename the current chat (no name = dialog; right-clicking the chat in the left panel offers it too)",
	"/wow-ai delete                 delete the current chat",
	"/wow-ai cd <folder>            folder this chat's agent works in (relative to the bridge's folder; no folder = back to default). Right-clicking the chat in the left panel and picking Folder does the same",
	"/wow-ai agent [name]           which agent this chat talks to (no name = show; default = the bridge's). Right-clicking the chat and picking Agent does the same",
	"/wow-ai reset                  next message in this chat starts a fresh agent session",
	"/wow-ai context [on|off]       what the agent is told about your character and where you are (no argument = show it)",
	"/wow-ai map [...]              map layers the agent drew, the route navigator and herb/ore nodes (no argument = status and subcommands; /aimap is the same)",
	"/wow-ai mode pixel             no-reload transport (default)",
	"/wow-ai mode reload            fallback transport: a /reload per step",
	"/wow-ai resend                 show the strip again if the bridge missed it",
	"/wow-ai reload                 reload now (also frees the slot pool)",
	"/wow-ai cancel                 stop waiting on this chat's reply",
	"/wow-ai copy                   open the last reply in a selectable box for Ctrl+C",
	"/wow-ai macro undo             undo the last macro the agent's button created or changed",
	"/wow-ai bind <key>             hotkey: checks for a reply while waiting, else toggles the window",
	"/wow-ai auto on|off            reload-mode only: auto-reload on your next keypress after the interval",
	"/wow-ai signal on|off          the cheap sound-file readiness check (off if it spams errors)",
	"/wow-ai slots                  how many reply slots are still free this session",
	"/wow-ai diag                   transport diagnostics (is the cheap sound-file channel working?)",
	"/wow-ai clear                  clear this chat's transcript",
}, "\n")

-- What each subcommand accepts, so that free text which happens to start with
-- one of these words ("delete the unused imports", "help me with this macro")
-- is sent as a message instead of run as a command. 0 = no arguments, 1 = at
-- most one word, a table = one of those words, a function decides, true = anything.
local function OnOffOrNumber(rest)
	return rest == "" or rest == "on" or rest == "off" or tonumber(rest) ~= nil
end

local function ChatArgument(rest)
	if rest == "" or tonumber(rest) or not rest:find("%s") then return true end
	for _, ch in ipairs(db.chats) do
		if ch.name:lower() == rest:lower() then return true end
	end
	return false
end

local COMMAND_ARGS = {
	mini = 0, min = 0, hide = 0, quit = 0, help = 0, clear = 0, delete = 0, reset = 0, copy = 0,
	cancel = 0, resend = 0, reload = 0, refresh = 0, slots = 0, diag = 0, settings = 0, options = 0,
	context = { [""] = true, on = true, off = true }, ctx = { [""] = true, on = true, off = true },
	mode = { [""] = true, pixel = true, reload = true },
	signal = { [""] = true, on = true, off = true }, longchat = { [""] = true, on = true, off = true },
	reply = { [""] = true, on = true, off = true },
	auto = OnOffOrNumber,
	echo = function(rest) return rest == "" or rest == "summary" or rest == "full" or rest == "short" or rest == "off" or tonumber(rest) ~= nil end,
	bind = 1, agent = 1,
	chat = ChatArgument, chats = ChatArgument,
	cd = true, new = true, rename = true,
	map = true, -- /wow-ai map ...: Map.lua (layers, navigator, herb/ore nodes)
	macro = { undo = true }, -- /wow-ai macro undo; "/ai macro for my warrior" still goes to the agent
}

local function IsCommand(cmd, rest)
	local spec = COMMAND_ARGS[cmd]
	if spec == nil then return false end
	if spec == true then return true end
	if spec == 0 then return rest == "" end
	if spec == 1 then return not rest:find("%s") end
	if type(spec) == "table" then return spec[rest:lower()] == true end
	return spec(rest) == true
end

local function ApplyLongChat()
	local box = ChatFrame1EditBox
	if not box or not box.SetMaxLetters then return end
	box:SetMaxLetters(db.settings.longchat and 4000 or 255)
end

SLASH_WOWAI1 = "/wow-ai"
SLASH_WOWAI2 = "/wowai"
SLASH_WOWAI3 = "/wow-claude" -- the project's old name, kept so old habits and macros still work
SLASH_WOWAI4 = "/ai" -- the short form: /ai <text> sends, /ai agent codex and the rest work too
SLASH_WOWAI5 = "/ask"
SlashCmdList["WOWAI"] = function(msg)
	msg = Trim(msg or "")
	local cmd, rest = msg:match("^(%S+)%s*(.-)$")
	cmd = cmd and cmd:lower() or ""
	local s = db.settings
	local c = ActiveChat()

	-- Anything that isn't a command, or a command word followed by something it
	-- doesn't take, is a message for the agent.
	if cmd ~= "" and not IsCommand(cmd, rest) then
		WoWAI.Send(msg)
		return
	end
	if cmd == "" then
		WoWAI.Toggle()
	elseif cmd == "mini" or cmd == "min" then
		WoWAI.Minimize(true)
	elseif cmd == "new" then
		WoWAI.NewChat(rest)
	elseif cmd == "chat" or cmd == "chats" then
		local n = tonumber(rest)
		local target = n and db.chats[n]
		if not target and rest ~= "" then
			for _, ch in ipairs(db.chats) do
				if ch.name:lower() == rest:lower() then target = ch end
			end
		end
		if target then
			WoWAI.SwitchChat(target.id)
		else
			local lines = {}
			for i, ch in ipairs(db.chats) do
				table.insert(lines, i .. ". " .. ch.name .. (ch.id == db.activeChat and "  (current)" or "") .. (ch.pendingId and "  working" or "") .. ((ch.unread or 0) > 0 and ("  " .. ch.unread .. " new") or ""))
			end
			AddHistory(c, "system", "Chats:\n" .. table.concat(lines, "\n"))
			WoWAI.Render()
		end
		WoWAI.Toggle(true)
	elseif cmd == "rename" then
		if rest ~= "" then
			c.name = Trim(Utf8Head(rest, 24))
			WoWAI.Render()
		else
			WoWAI.RenameActive()
		end
		WoWAI.Toggle(true)
	elseif cmd == "delete" then
		WoWAI.DeleteChat()
	elseif cmd == "cd" then
		WoWAI.SetFolder(rest, c)
		WoWAI.Toggle(true)
	elseif cmd == "map" then
		if WoWAIMap then WoWAIMap.Command(rest) else print("|cff66ccff[WoW AI]|r the map module did not load") end
	elseif cmd == "agent" then
		WoWAI.SetAgent(rest, c)
		WoWAI.Toggle(true)
	elseif cmd == "reset" then
		c.resetNext = true
		local where = ChatFolder(c)
		AddHistory(c, "system", "Next message starts a fresh " .. ChatAgentName(c) .. " session" .. (where ~= "" and (" in " .. where) or ""))
		WoWAI.Render()
		WoWAI.Toggle(true)
	elseif cmd == "context" or cmd == "ctx" then
		rest = rest:lower()
		if rest == "on" or rest == "off" then
			s.context = rest == "on"
			-- Make sure the next record carries the change, hello throttle or not.
			run.contextSent = nil
			run.lastHelloAt = nil
			if WoWAI.IsConnected() then WoWAI.SayHello() end
		end
		local ctx = WoWAI.GameContext()
		AddHistory(c, "system", (s.context
			and "Game context is ON: the agent is told this with each message (it goes into its system prompt, so unrelated projects are unaffected by anything but a few lines). /wow-ai context off to stop.\n\n"
			or "Game context is OFF: the agent is told nothing about the game. /wow-ai context on to send this:\n\n") .. ctx
			.. "\n\nTip: click the input box, then shift-click an item, spell or quest to link it into your message; the agent gets its tooltip.")
		WoWAI.Render()
		WoWAI.Toggle(true)
	elseif cmd == "mode" then
		if rest == "pixel" or rest == "reload" then
			s.mode = rest
			AddHistory(c, "system", "mode set to " .. rest)
		else
			AddHistory(c, "system", "mode is " .. s.mode .. " (pixel or reload)")
		end
		WoWAI.Render()
		WoWAI.Toggle(true)
	elseif cmd == "resend" then
		WoWAI.Resend()
	elseif cmd == "auto" then
		local n = tonumber(rest)
		if n then
			s.interval = math.max(5, math.floor(n))
			s.autoRefresh = true
		elseif rest == "on" then
			s.autoRefresh = true
		elseif rest == "off" then
			s.autoRefresh = false
		end
		WoWAI.UpdateStatus()
		WoWAI.ArmAutoRefresh()
	elseif cmd == "hide" or cmd == "quit" then
		WoWAI.Toggle(false)
	elseif cmd == "settings" or cmd == "options" then
		WoWAI.ToggleSettings(true)
	elseif cmd == "macro" and rest == "undo" then
		WoWAI.UndoMacro()
	elseif cmd == "copy" then
		for i = #c.history, 1, -1 do
			if c.history[i].role == "assistant" then
				WoWAI.ShowCopy(c.history[i].text)
				break
			end
		end
	elseif cmd == "echo" then
		if rest == "summary" or rest == "full" or rest == "short" or rest == "off" then
			s.echo = rest
		elseif tonumber(rest) then
			s.echo = tostring(math.max(200, math.floor(tonumber(rest))))
		end
		AddHistory(c, "system", "replies in game chat: " .. s.echo .. " (summary = the agent's TL;DR lines, full = " .. ECHO_DEFAULT .. " chars, short, off, or a number of characters)")
		WoWAI.Render()
	elseif cmd == "longchat" then
		if rest == "on" then s.longchat = true elseif rest == "off" then s.longchat = false end
		ApplyLongChat()
		AddHistory(c, "system", "game chat box limit: " .. (s.longchat and "4000 characters (fine for /ai; real chat over 255 may be rejected by the server)" or "255 (default)"))
		WoWAI.Render()
	elseif cmd == "reply" then
		rest = rest:lower()
		if rest == "on" then
			s.replyHook = true
			s.replyNotice = nil
			HookReplyCommand()
		elseif rest == "off" then
			s.replyHook = false
		end
		local hooked = ChatFrame1EditBox and ChatFrame1EditBox.agentReplyHooked
		local note = "/r to the agent is " .. (s.replyHook and "on" or "off")
		if s.replyHook then
			note = note .. ". While it is on, protected commands typed in chat (/tar, /focus, /cast) and all chat inside battlegrounds are blocked. /wow-ai reply off, then /reload, undoes it."
		elseif hooked then
			note = note .. ": /r is the whisper reply again. /reload to unblock /tar and battleground chat; the chat box stays hooked until then."
		else
			note = note .. ". /wow-ai reply on turns it on, but then protected commands typed in chat (/tar, /focus, /cast) and all chat inside battlegrounds are blocked."
		end
		AddHistory(c, "system", note)
		WoWAI.Render()
	elseif cmd == "signal" then
		if rest == "on" then s.signal = true elseif rest == "off" then s.signal = false end
		AddHistory(c, "system", "signal check is " .. (s.signal and "on" or "off"))
		WoWAI.Render()
	elseif cmd == "slots" then
		local free = 0
		for i = 1, SLOT_COUNT do
			if not C_AddOns.IsAddOnLoaded(SlotName(i)) then free = free + 1 end
		end
		AddHistory(c, "system", free .. " of " .. SLOT_COUNT .. " reply slots free this session (a reload frees all)")
		WoWAI.Render()
		WoWAI.Toggle(true)
	elseif cmd == "refresh" or cmd == "reload" then
		SafeReload()
	elseif cmd == "bind" then
		local key = rest:upper()
		if key ~= "" and not InCombatLockdown() then
			SetBinding(key, "CLICK WoWAIRefreshButton:LeftButton")
			SaveBindings(GetCurrentBindingSet())
			AddHistory(c, "system", key .. " is now bound: checks for a reply while waiting, otherwise toggles this window")
		end
		WoWAI.Render()
		WoWAI.Toggle(true)
	elseif cmd == "diag" then
		local free = 0
		for i = 1, SLOT_COUNT do
			if not C_AddOns.IsAddOnLoaded(SlotName(i)) then free = free + 1 end
		end
		local lines = {
			"sound channel: " .. (not signalAvailable and "UNUSABLE" or run.signalsArmed and "usable" or "not armed yet") .. " (self-test: " .. tostring(signalStats.selftest) .. ")" .. (signalStats.error and (" error: " .. signalStats.error) or ""),
			"armed by the bridge this session: " .. (run.signalsArmed and ("yes (" .. run.signalsArmed .. ")") or "no"),
			"signal setting: " .. tostring(s.signal) .. ", marked unreliable this session: " .. tostring(run.signalUnreliable or false),
			"sound checks: " .. signalStats.checks .. ", valid hits: " .. signalStats.hits .. (signalStats.lastHit and (", last hit " .. FmtDur(GetTime() - signalStats.lastHit) .. " ago") or ""),
			"slot polls this session: " .. (run.polls or 0) .. ", free slots: " .. free .. "/" .. SLOT_COUNT,
			"presence: head at " .. tostring(run.presence and run.presence.last or "?") .. ", beats seen: " .. tostring(run.presence and run.presence.beats or 0),
			select(5, WoWAI.BridgeState()),
			"mode: " .. s.mode .. ", session token: " .. tostring(db.session),
		}
		for _, ch in ipairs(db.chats) do
			local a = run.act and run.act[ch.id]
			if ch.pendingId then
				table.insert(lines, ch.name .. ": pending #" .. ch.pendingId .. (a and (", heartbeat " .. (a.unreliable and "unreliable" or (a.count .. " beats"))) or ", no heartbeat state"))
			end
		end
		AddHistory(c, "system", "Diagnostics:\n" .. table.concat(lines, "\n"))
		WoWAI.Render()
		WoWAI.Toggle(true)
	elseif cmd == "cancel" then
		if c.pendingId then
			AddHistory(c, "system", "Gave up waiting on #" .. c.pendingId)
			run.outbound[c.pendingId] = nil
			if run.act then run.act[c.id] = nil end
			c.pendingId = nil
			c.progress = nil
			RefreshStrip()
			if not AnyPending() then keyCatcher:Hide() end
		end
		WoWAI.Render()
	elseif cmd == "clear" then
		wipe(c.history)
		WoWAI.Render()
	elseif cmd == "help" then
		AddHistory(c, "system", HELP)
		WoWAI.Render()
		WoWAI.Toggle(true)
	end
end

---------------------------------------------------------------------------
-- Settings panel
---------------------------------------------------------------------------

-- The gear in the title bar swaps the chats for this panel: pages on the left,
-- their options on the right. Every option is one that already had a slash
-- command; both write the same field of db.settings and do the same follow-up.
-- Row kinds: "toggle" (get/set a boolean), "choice" (options = { { value,
-- label }, ... }), "slider" (min, max, step, fmt, and apply() on release for
-- changes too jumpy to make while dragging) and "note" (text() only).
local SETTINGS_NAV_W = 176

-- What changed, newest first: the "What's new" page. One short line per thing
-- a player would notice; CHANGELOG.md has the rest.
local WHATS_NEW = {
	{ "0.6.1", {
		"Replies show up as soon as the agent finishes, and the action count moves while it works (Windows and Linux). This needs the 0.6.1 bridge and a full restart of the game after updating it.",
		"Map routes and marks show on OpenMap's seamless world map, including stops in the next zone.",
	} },
	{ "0.6.0", {
		"A new window in the game's own style: the open chat's icon in the corner, a chat list with icons, and message bubbles.",
		"Every chat wears an icon that fits what it is about, chosen by the agent in its first reply. Right-click a chat and pick Icon to choose another.",
		"This settings panel, for what used to be slash commands only.",
		"A clear screen when the bridge is not running, and a warning when the bridge and the addon are different versions.",
	} },
	{ "0.5.2", {
		"Claude chats see your current level, zone, talents and quests, not the ones from when the chat was created.",
		"A long quest log or talent list is no longer cut off in the middle of an entry, and the agent is told more of it.",
		"Chat titles and names in non-Latin scripts are no longer cut through a letter.",
	} },
	{ "0.5.1", {
		"Talents are read from Forever's talent tree, with every talent you bought.",
		"/r to the agent became opt-in, because it blocked /tar and battleground chat. It is under General.",
	} },
	{ "0.5.0", {
		"Support for the Forever release client.",
		"The agent can draw routes and marks on your world map, with an arrow to the next stop.",
		"Ready-made macros: ask for one and the reply gets a Create macro button.",
		"Linux and macOS support, and two more agents: Antigravity and Hermes.",
	} },
}
local function WhatsNewRows()
	local rows = {}
	for _, release in ipairs(WHATS_NEW) do
		table.insert(rows, { kind = "heading", label = "Version " .. release[1] })
		for _, line in ipairs(release[2]) do
			table.insert(rows, { kind = "text", text = "-  " .. line })
		end
	end
	return rows
end

local SETTINGS_PAGES = {
	{ name = "General", icon = "nav_general.png", intro = "What the agent is told, and how you reach it.", rows = {
		{ kind = "toggle", label = "Send game context",
			desc = "Your character, zone, position, talents, professions and quest log go with your messages, so the agent can answer about the game.",
			get = function() return db.settings.context end,
			set = function(v)
				db.settings.context = v
				-- Make sure the next record carries the change, hello throttle or not.
				run.contextSent = nil
				run.lastHelloAt = nil
				if WoWAI.IsConnected() then WoWAI.SayHello() end
			end },
		{ kind = "toggle", label = "/r answers the agent",
			desc = "Typing /r replies to the agent when it was the last to message you. While this is on, protected commands typed in chat (/tar, /focus, /cast) and all chat inside battlegrounds are blocked. Turning it off gives /r back at once; the rest takes a /reload.",
			get = function() return db.settings.replyHook end,
			set = function(v)
				db.settings.replyHook = v
				if v then
					db.settings.replyNotice = nil
					HookReplyCommand()
				end
			end },
		{ kind = "toggle", label = "Long messages from the game chat box",
			desc = "Lets the game's own chat box take 4000 characters, for long /ai messages. Ordinary chat over 255 may be rejected by the server.",
			get = function() return db.settings.longchat end,
			set = function(v)
				db.settings.longchat = v
				ApplyLongChat()
			end },
	} },
	{ name = "Notifications", icon = "nav_notifications.png", intro = "How you hear about a reply.", rows = {
		{ kind = "choice", label = "Replies in the game chat",
			desc = "Summary prints the agent's closing TL;DR lines, Full the whole reply, Short one line. The window always has the whole reply.",
			options = { { "summary", "Summary" }, { "full", "Full" }, { "short", "Short" }, { "off", "Off" } },
			get = function()
				local e = db.settings.echo
				if e == "summary" or e == "short" or e == "off" then return e end
				return "full" -- "full", or a number of characters set with /wow-ai echo <n>
			end,
			set = function(v) db.settings.echo = v end },
		{ kind = "toggle", label = "Sound when a reply lands",
			get = function() return db.settings.sound end,
			set = function(v) db.settings.sound = v end },
		{ kind = "toggle", label = "On-screen notice for other chats",
			desc = "A line in the middle of the screen when a reply lands in a chat you are not looking at.",
			get = function() return db.settings.notice end,
			set = function(v) db.settings.notice = v end },
	} },
	{ name = "Appearance", icon = "nav_appearance.png", intro = "Colour and size.", rows = {
		{ kind = "choice", label = "Highlight colour",
			desc = "The selected chat, your own messages, the unread count and Send.",
			options = function()
				local list = {}
				for _, a in ipairs(Skin.ACCENTS) do table.insert(list, { a.key, a.name }) end
				return list
			end,
			get = function() return db.settings.highlight end,
			set = function(v)
				db.settings.highlight = v
				Skin.SetAccent(v)
			end },
		{ kind = "slider", label = "Window size", min = 70, max = 130, step = 5,
			fmt = function(v) return v .. "%" end,
			get = function() return math.floor((db.settings.scale or 1) * 100 + 0.5) end,
			set = function(v) db.settings.scale = v / 100 end,
			-- On release: rescaling the window under the pointer mid-drag makes the slider jump.
			apply = function()
				ui.frame:SetScale(db.settings.scale)
				ui.mini:SetScale(db.settings.scale)
			end },
		{ kind = "slider", label = "Text size", min = 80, max = 150, step = 5,
			fmt = function(v) return v .. "%" end,
			get = function() return math.floor((db.settings.textScale or 1) * 100 + 0.5) end,
			set = function(v) db.settings.textScale = v / 100 end,
			apply = function()
				Skin.SetTextScale(db.settings.textScale)
				ui.layoutChatRows()
				WoWAI.RefreshSettings()
			end },
		{ kind = "slider", label = "Chat icon size", min = 24, max = 48, step = 2,
			fmt = function(v) return v .. " px" end,
			get = function() return db.settings.iconSize end,
			set = function(v) db.settings.iconSize = v end,
			apply = function()
				ui.layoutChatRows()
				WoWAI.RenderChatList()
			end },
	} },
	{ name = "Connection", icon = "nav_behavior.png", intro = "How the game and the bridge talk.", rows = {
		{ kind = "note", text = function()
			local _, _, _, _, tip = WoWAI.BridgeState()
			local versions = "Addon " .. (AddonVersion() ~= "" and AddonVersion() or "?")
				.. ", bridge " .. ((run.bridgeVersion == "old" and "older, version unknown") or run.bridgeVersion or "not seen yet") .. "."
			local note = WoWAI.VersionNote(true)
			return (tip or "") .. "\n" .. versions .. (note and ("\n\n" .. note) or "")
		end },
		{ kind = "choice", label = "How replies arrive",
			desc = "No reload reads replies while you play. Reload fetches them by reloading the UI: the fallback when the bridge cannot see the screen.",
			options = { { "pixel", "No reload" }, { "reload", "Reload the UI" } },
			get = function() return db.settings.mode end,
			set = function(v)
				db.settings.mode = v
				WoWAI.UpdateStatus()
			end },
		{ kind = "toggle", label = "Sound-file signals",
			desc = "Lets the game notice a reply the moment it is ready, between its regular checks.",
			get = function() return db.settings.signal end,
			set = function(v) db.settings.signal = v end },
		{ kind = "toggle", label = "Reload by itself while waiting",
			desc = "Reload mode only: the next key you press after the wait below reloads the UI to check for the reply.",
			get = function() return db.settings.autoRefresh end,
			set = function(v)
				db.settings.autoRefresh = v
				WoWAI.UpdateStatus()
				WoWAI.ArmAutoRefresh()
			end },
		{ kind = "slider", label = "Wait between reloads", min = 5, max = 120, step = 5,
			fmt = function(v) return v .. " s" end,
			get = function() return db.settings.interval end,
			set = function(v)
				db.settings.interval = v
				WoWAI.ArmAutoRefresh()
			end },
	} },
	{ name = "What's new", icon = "nav_notifications.png", news = true, intro = "What changed in each version.", rows = WhatsNewRows() },
}

local function BuildSettings()
	local C = Skin.C
	local panel = CreateFrame("Frame", "WoWAISettings", ui.frame)
	panel:SetAllPoints(ui.main)
	panel:Hide()
	ui.settings = panel

	local nav = Skin.Inset(panel)
	nav:SetPoint("TOPLEFT", panel, "TOPLEFT", 0, 0)
	nav:SetPoint("BOTTOMLEFT", panel, "BOTTOMLEFT", 0, 0)
	nav:SetWidth(SETTINGS_NAV_W)

	local back = Skin.TextButton(nav, "Back to chats", function() WoWAI.ToggleSettings(false) end, SETTINGS_NAV_W - 24)
	back:SetPoint("TOP", nav, "TOP", 0, -8)

	local reset = Skin.TextButton(nav, "Reset window", function()
		local s = db.settings
		s.point, s.relPoint, s.x, s.y = nil, nil, nil, nil
		s.width, s.height, s.scale = 780, 500, 1
		ui.frame:ClearAllPoints()
		ui.frame:SetPoint("CENTER")
		ui.frame:SetSize(s.width, s.height)
		ui.frame:SetScale(1)
		ui.mini:SetScale(1)
		WoWAI.RefreshSettings()
	end, SETTINGS_NAV_W - 24)
	reset:SetPoint("BOTTOM", nav, "BOTTOM", 0, 10)
	Skin.Tooltip(reset, "Reset window", "Back to the middle of the screen at its first size.", "ANCHOR_RIGHT")

	local pane = Skin.Inset(panel)
	pane:SetPoint("TOPLEFT", nav, "TOPRIGHT", 4, 0)
	pane:SetPoint("BOTTOMRIGHT", panel, "BOTTOMRIGHT", 0, 0)
	local body = CreateFrame("ScrollFrame", nil, pane)
	body:SetPoint("TOPLEFT", pane, "TOPLEFT", 18, -14)
	body:SetPoint("BOTTOMRIGHT", pane, "BOTTOMRIGHT", -24, 10)
	Skin.ScrollBar(body, 14)

	panel.pages, panel.navItems, panel.controls = {}, {}, {}
	local function ShowPage(index)
		panel.page = index
		for i, page in ipairs(panel.pages) do page:SetShown(i == index) end
		body:SetScrollChild(panel.pages[index])
		body:SetVerticalScroll(0)
		for i, item in ipairs(panel.navItems) do
			local on = i == index
			item.selected:SetShown(on)
			Skin.TextColor(item.label, on and C.gold or C.text)
			Skin.Tint(item.glyph, on and C.gold or C.text_dim)
		end
	end

	-- Lay one page out top to bottom. Its width follows the window, so this
	-- runs again whenever the panel is resized.
	local function Layout(page)
		local width = math.max(260, (body:GetWidth() or 400))
		page:SetWidth(width)
		local y = 0
		for _, row in ipairs(page.rows) do
			row:ClearAllPoints()
			row:SetPoint("TOPLEFT", page, "TOPLEFT", 0, -y)
			row:SetWidth(width)
			local h = 0
			if row.label then
				h = 16
				if row.below then
					row.below:SetWidth(width)
					h = h + 8 + row.below:GetHeight()
				end
			end
			if row.desc then
				row.desc:SetWidth(width - (row.side and 44 or 0))
				row.desc:ClearAllPoints()
				row.desc:SetPoint("TOPLEFT", row, "TOPLEFT", 0, -(h + (h > 0 and 6 or 0)))
				h = h + (h > 0 and 6 or 0) + (row.desc:GetStringHeight() or 12)
			end
			row:SetHeight(h)
			y = y + h + (row.gap or 22)
		end
		page:SetHeight(math.max(1, y))
	end

	for index, spec in ipairs(SETTINGS_PAGES) do
		local item = CreateFrame("Button", nil, nav)
		item:SetSize(SETTINGS_NAV_W - 10, 28)
		item:SetPoint("TOPLEFT", nav, "TOPLEFT", 5, -40 - (index - 1) * 30)
		item.selected = Skin.ListArt(item)
		item.glyph = item:CreateTexture(nil, "ARTWORK")
		item.glyph:SetSize(16, 16)
		item.glyph:SetPoint("LEFT", item, "LEFT", 10, 0)
		item.glyph:SetTexture(Skin.MEDIA .. spec.icon)
		item.label = Skin.Text(item, 12, C.text)
		item.label:SetPoint("LEFT", item.glyph, "RIGHT", 10, 0)
		item.label:SetText(spec.name)
		item:SetScript("OnClick", function() ShowPage(index) end)
		panel.navItems[index] = item

		local page = CreateFrame("Frame", nil, body)
		page:SetSize(400, 1)
		page.rows = {}
		local function Row()
			local row = CreateFrame("Frame", nil, page)
			table.insert(page.rows, row)
			return row
		end
		-- The page's own heading line.
		local introRow = Row()
		introRow.desc = Skin.Text(introRow, 11, C.text_dim)
		introRow.desc:SetText(spec.intro)
		introRow.desc:SetWordWrap(true)
		for _, r in ipairs(spec.rows) do
			local row = Row()
			if r.kind == "note" then
				row.desc = Skin.Text(row, 11, C.text_system)
				row.desc:SetWordWrap(true)
				row.note = r.text
			elseif r.kind == "heading" then
				row.label = Skin.Text(row, 13, C.gold)
				row.label:SetPoint("TOPLEFT", row, "TOPLEFT", 0, 0)
				row.label:SetText(r.label)
				row.gap = 8
			elseif r.kind == "text" then
				row.desc = Skin.Text(row, 11, C.text)
				row.desc:SetText(r.text)
				row.desc:SetWordWrap(true)
				row.gap = 7
			else
				row.label = Skin.Text(row, 12, C.gold)
				row.label:SetPoint("TOPLEFT", row, "TOPLEFT", 0, 0)
				row.label:SetText(r.label)
				local control
				if r.kind == "toggle" then
					control = Skin.Toggle(row, function() return r.get() and true or false end, r.set)
					control:SetPoint("TOPRIGHT", row, "TOPRIGHT", 0, 6)
					row.side = control
				elseif r.kind == "choice" then
					local options = type(r.options) == "function" and r.options() or r.options
					control = Skin.Choice(row, options, r.get, r.set, 360)
					control:SetPoint("TOPLEFT", row, "TOPLEFT", 0, -24)
					row.below = control
				elseif r.kind == "slider" then
					control = Skin.Slider(row, r.min, r.max, r.step, r.get, r.set, r.fmt, 360)
					control:SetPoint("TOPLEFT", row, "TOPLEFT", 0, -18)
					control.onRelease = r.apply
					row.below = control
				end
				table.insert(panel.controls, control)
				if r.desc then
					row.desc = Skin.Text(row, 10, C.text_dim)
					row.desc:SetText(r.desc)
					row.desc:SetWordWrap(true)
				end
			end
		end
		page:Hide()
		panel.pages[index] = page
	end

	-- Bring every control in line with db.settings (a slash command may have
	-- changed one while the panel was closed) and lay the pages out again.
	function WoWAI.RefreshSettings()
		for _, control in ipairs(panel.controls) do control:Refresh() end
		for _, page in ipairs(panel.pages) do
			for _, row in ipairs(page.rows) do
				if row.note then row.desc:SetText(row.note()) end
			end
			Layout(page)
		end
	end
	body:HookScript("OnSizeChanged", function()
		if panel:IsShown() then WoWAI.RefreshSettings() end
	end)
	panel.ShowPage = ShowPage
	ShowPage(1)
end

function WoWAI.ToggleSettings(show)
	if not ui.frame then return end
	if not ui.settings then BuildSettings() end
	if show == nil then show = not ui.settings:IsShown() end
	if show and not ui.frame:IsShown() then
		-- Opening the window by itself would put the settings away again.
		ui.openingSettings = true
		WoWAI.Toggle(true)
		ui.openingSettings = nil
	end
	ui.settings:SetShown(show)
	ui.main:SetShown(not show)
	ui.showingSettings = show or nil
	if show then
		-- After an update the panel opens on what changed, once.
		if run.news then
			run.news = nil
			db.settings.seenVersion = AddonVersion()
			for index, page in ipairs(SETTINGS_PAGES) do
				if page.news then ui.settings.ShowPage(index) end
			end
		end
		WoWAI.RefreshSettings()
		WoWAI.UpdateStatus()
	else
		-- The highlight colour or the text size may have changed.
		WoWAI.Render()
	end
end

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------

local ev = CreateFrame("Frame")
ev:RegisterEvent("ADDON_LOADED")
ev:RegisterEvent("PLAYER_LOGIN")
ev:RegisterEvent("PLAYER_REGEN_ENABLED")
ev:RegisterEvent("UPDATE_MACROS")
ev:RegisterEvent("CHAT_MSG_WHISPER")
ev:RegisterEvent("CHAT_MSG_BN_WHISPER")
ev:SetScript("OnEvent", function(self, event, arg1)
	if event == "ADDON_LOADED" then
		if arg1 == ADDON_NAME then
			InitDB()
		end
	elseif event == "CHAT_MSG_WHISPER" or event == "CHAT_MSG_BN_WHISPER" then
		-- A real person whispered: /r belongs to them again.
		run.lastMessenger = "player"
	elseif event == "PLAYER_LOGIN" then
		if not db then InitDB() end
		BuildUI()
		run = { outbound = {}, loginAt = time() }
		signalStats.selftest = "waiting for the bridge to arm the files"
		ProcessInbox()
		if AnyPending() then
			-- Still waiting after a reload: resume polling with a fresh slot pool.
			run.sentAt = GetTime()
			run.polls = 0
			run.act = {}
			for _, ch in ipairs(db.chats) do
				if ch.pendingId then
					-- Beats already written stay valid, so the counter catches up on its own.
					run.act[ch.id] = { next = 1, count = 0, startedAt = GetTime() }
				end
			end
			ScheduleNextPoll()
		end
		local c = ActiveChat()
		if c and c.draft and c.draft ~= "" then
			ui.input:SetText(c.draft)
			if not c.pendingId then c.draft = nil end
		end
		WoWAI.Render()
		if db.settings.shown then
			if db.settings.minimized then
				WoWAI.Minimize(true)
			else
				WoWAI.Toggle(true)
			end
		end
		WoWAI.ArmAutoRefresh()
		WoWAI.UpdateDot()
		if db.settings.longchat then ApplyLongChat() end
		HookReplyCommand()
		if AddonVersion() ~= "" and db.settings.seenVersion ~= AddonVersion() then
			run.news = true
			print("|cff66ccff[WoW AI]|r updated to " .. AddonVersion() .. ". See what changed: /wow-ai settings")
		end
		C_Timer.NewTicker(TICK_SECONDS, Tick)
		C_Timer.After(3, WoWAI.SayHello)
	elseif event == "UPDATE_MACROS" then
		-- "Create" / "Update" on the macro buttons follows what exists now.
		if ui.frame and ui.frame:IsShown() then WoWAI.Render() end
	elseif event == "PLAYER_REGEN_ENABLED" then
		if WoWAI.reloadAfterCombat then
			WoWAI.reloadAfterCombat = nil
			ReloadUI()
		elseif db then
			WoWAI.ArmAutoRefresh()
		end
	end
end)
