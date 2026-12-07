-- The look of the window: colours, fonts, the frames and controls everything
-- is built from, and the icons chats wear.
--
-- The window is drawn with the game's own art, the way WhisperMessenger's
-- "Native WoW HUD" does it (https://github.com/F0rty-Tw0/WhisperMessenger,
-- MIT): Blizzard's portrait window, inset panels, tooltip borders, red panel
-- buttons and the quest log's list highlight, with gold headings. Its line
-- icons in Media/ are used with its licence (see Media/LICENSE.txt). Where a
-- client lacks one of the templates, a plain dark version of the same piece
-- is drawn instead.
--
-- Nothing here knows about chats or the bridge; WoWAI.lua builds the window
-- out of these pieces.

WoWAISkin = {}
local S = WoWAISkin

local MEDIA = "Interface\\AddOns\\WoWAI\\Media\\"
S.MEDIA = MEDIA

-- A white disc: tinted it is a status light, quartered it rounds a corner.
local DISC = "Interface\\CHARACTERFRAME\\TempPortraitAlphaMaskSmall"
S.DISC = DISC

---------------------------------------------------------------------------
-- Colours
---------------------------------------------------------------------------

-- The highlight colour: the selected chat, your own bubbles, the unread pill
-- and Send. Gold is the game's; "/wow-ai settings" > Appearance offers others.
S.ACCENTS = {
	{ key = "gold",   name = "Gold",   rgb = { 1.00, 0.82, 0.00 } },
	{ key = "blue",   name = "Blue",   rgb = { 0.35, 0.72, 1.00 } },
	{ key = "green",  name = "Green",  rgb = { 0.35, 0.90, 0.40 } },
	{ key = "purple", name = "Purple", rgb = { 0.76, 0.56, 1.00 } },
	{ key = "rose",   name = "Rose",   rgb = { 1.00, 0.50, 0.62 } },
}

local C = {
	gold          = { 1.00, 0.82, 0.00, 1.00 }, -- the game's heading colour (NORMAL_FONT_COLOR)
	text          = { 1.00, 1.00, 1.00, 1.00 },
	text_dim      = { 1.00, 1.00, 1.00, 0.62 },
	text_faint    = { 1.00, 1.00, 1.00, 0.42 },
	text_system   = { 1.00, 0.88, 0.50, 1.00 },
	-- Boxes with the tooltip border: fill, then edge.
	bubble_in     = { 0.07, 0.07, 0.09, 0.92 }, bubble_in_edge     = { 0.55, 0.55, 0.60, 1.00 },
	bubble_system = { 0.12, 0.10, 0.07, 0.75 }, bubble_system_edge = { 0.45, 0.40, 0.30, 0.90 },
	input         = { 0.05, 0.05, 0.05, 0.85 }, input_edge         = { 0.62, 0.58, 0.50, 1.00 },
	popup         = { 0.05, 0.05, 0.06, 0.97 }, popup_edge         = { 0.80, 0.76, 0.68, 1.00 },
	-- The plain fallback window, for a client without the game's templates.
	surface       = { 0.06, 0.06, 0.07, 0.97 },
	sidebar       = { 0.10, 0.09, 0.08, 0.60 },
	border        = { 1.00, 1.00, 1.00, 0.14 },
	divider       = { 1.00, 1.00, 1.00, 0.10 },
	row_hover     = { 1.00, 1.00, 1.00, 0.06 },
	scroll        = { 1.00, 0.90, 0.65, 0.35 },
	danger        = { 1.00, 0.25, 0.25, 1.00 },
	ok            = { 0.10, 1.00, 0.10, 1.00 }, -- the friends list's status colours
	warn          = { 1.00, 0.60, 0.15, 1.00 },
	off           = { 0.50, 0.50, 0.50, 1.00 },
	-- Derived from the highlight colour by SetAccent:
	accent = {}, accent_soft = {}, accent_text = {}, bubble_out = {}, bubble_out_edge = {},
}
S.C = C

-- Textures painted in a colour that follows the highlight, and how (fill or
-- tint), so that picking another repaints them where they stand.
local ACCENTED = { [C.accent] = true, [C.accent_soft] = true, [C.accent_text] = true }
local accented = setmetatable({}, { __mode = "k" })

---------------------------------------------------------------------------
-- Paint and text
---------------------------------------------------------------------------

-- A solid rectangle of colour c.
function S.Fill(tex, c)
	tex:SetColorTexture(c[1], c[2], c[3], c[4] or 1)
	accented[tex] = ACCENTED[c] and { c, S.Fill } or nil
end

-- Tint a texture (a white glyph, the disc, a highlight).
function S.Tint(tex, c)
	tex:SetVertexColor(c[1], c[2], c[3], c[4] or 1)
	accented[tex] = ACCENTED[c] and { c, S.Tint } or nil
end

function S.SetAccent(key)
	local rgb = S.ACCENTS[1].rgb
	for _, a in ipairs(S.ACCENTS) do
		if a.key == key then rgb = a.rgb end
	end
	local r, g, b = rgb[1], rgb[2], rgb[3]
	-- The tables are filled in place: whatever holds one keeps the new colour.
	local function Set(t, ...) for i = 1, 4 do t[i] = select(i, ...) end end
	Set(C.accent, r, g, b, 1)
	Set(C.accent_soft, r, g, b, 0.45) -- the selected row, over the quest log's highlight art
	Set(C.accent_text, r * 0.85 + 0.15, g * 0.85 + 0.15, b * 0.85 + 0.15, 1)
	-- Your own bubble: the colour darkened to a deep fill, its edge half way back.
	Set(C.bubble_out, r * 0.22 + 0.02, g * 0.22 + 0.02, b * 0.22 + 0.02, 0.92)
	Set(C.bubble_out_edge, r * 0.70 + 0.10, g * 0.70 + 0.10, b * 0.70 + 0.10, 1)
	local repaint = {}
	for tex, how in pairs(accented) do repaint[tex] = how end
	for tex, how in pairs(repaint) do how[2](tex, how[1]) end
end
S.SetAccent("gold")

local LABEL_FONT = STANDARD_TEXT_FONT or "Fonts\\FRIZQT__.TTF"
-- Message text uses the chat font: narrower, made for paragraphs.
local function BodyFont()
	local path = ChatFontNormal and ChatFontNormal.GetFont and ChatFontNormal:GetFont()
	return type(path) == "string" and path or LABEL_FONT
end

-- Every piece of text drawn through SetFont, with the size it asked for, so
-- the text size setting can resize what is already on screen.
local sized = setmetatable({}, { __mode = "k" })
S.textScale = 1

-- size: points, before the text size setting. body: the chat font instead of
-- the label font.
function S.SetFont(fs, size, color, body)
	sized[fs] = { size, body }
	fs:SetFont(body and BodyFont() or LABEL_FONT, math.floor(size * S.textScale + 0.5), "")
	fs:SetShadowOffset(1, -1)
	fs:SetShadowColor(0, 0, 0, 0.9)
	if color then fs:SetTextColor(color[1], color[2], color[3], color[4] or 1) end
end

-- The text size setting: 1 is the designed size.
function S.SetTextScale(scale)
	S.textScale = scale or 1
	for fs, f in pairs(sized) do
		fs:SetFont(f[2] and BodyFont() or LABEL_FONT, math.floor(f[1] * S.textScale + 0.5), "")
	end
end

function S.Text(parent, size, color, body)
	local fs = parent:CreateFontString(nil, "OVERLAY")
	S.SetFont(fs, size, color or C.text, body)
	fs:SetJustifyH("LEFT")
	return fs
end

function S.TextColor(fs, c)
	fs:SetTextColor(c[1], c[2], c[3], c[4] or 1)
end

---------------------------------------------------------------------------
-- Frames
---------------------------------------------------------------------------

-- Whether this client ships a frame template.
function S.HasTemplate(name)
	if type(C_XMLUtil) ~= "table" or type(C_XMLUtil.GetTemplateInfo) ~= "function" then return false end
	local ok, info = pcall(C_XMLUtil.GetTemplateInfo, name)
	return ok and info ~= nil
end

-- A frame from `template` where the client has it, a bare one elsewhere.
-- Returns the frame, and whether the template was used.
function S.Frame(kind, name, parent, template)
	if template and S.HasTemplate(template) then
		return CreateFrame(kind, name, parent, template), true
	end
	return CreateFrame(kind, name, parent), false
end

-- A one-pixel line along one edge of `frame` ("TOP", "BOTTOM", "LEFT", "RIGHT").
function S.Line(frame, edge, color, layer)
	local t = frame:CreateTexture(nil, layer or "BORDER")
	S.Fill(t, color or C.divider)
	if edge == "TOP" or edge == "BOTTOM" then
		t:SetPoint(edge .. "LEFT", frame, edge .. "LEFT", 0, 0)
		t:SetPoint(edge .. "RIGHT", frame, edge .. "RIGHT", 0, 0)
		t:SetHeight(1)
	else
		t:SetPoint("TOP" .. edge, frame, "TOP" .. edge, 0, 0)
		t:SetPoint("BOTTOM" .. edge, frame, "BOTTOM" .. edge, 0, 0)
		t:SetWidth(1)
	end
	return t
end

local function PlainBox(frame, fill, edge)
	frame.plainFill = frame.plainFill or frame:CreateTexture(nil, "BACKGROUND", nil, -8)
	frame.plainFill:SetAllPoints()
	S.Fill(frame.plainFill, fill)
	if not frame.plainEdges then
		frame.plainEdges = {}
		for _, side in ipairs({ "TOP", "BOTTOM", "LEFT", "RIGHT" }) do
			table.insert(frame.plainEdges, S.Line(frame, side, edge, "OVERLAY"))
		end
	end
	for _, line in ipairs(frame.plainEdges) do S.Fill(line, edge) end
end

-- A box with the game's tooltip border: bubbles, the message box, menus.
-- The frame comes from S.BoxFrame (the border needs BackdropTemplate).
local BOX = {
	bgFile = "Interface\\ChatFrame\\ChatFrameBackground",
	edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
	tile = true, tileSize = 16, edgeSize = 12,
	insets = { left = 3, right = 3, top = 3, bottom = 3 },
}
function S.Box(frame, fill, edge)
	if frame.boxed then
		frame:SetBackdropColor(fill[1], fill[2], fill[3], fill[4] or 1)
		frame:SetBackdropBorderColor(edge[1], edge[2], edge[3], edge[4] or 1)
	else
		PlainBox(frame, fill, edge)
	end
end

function S.BoxFrame(kind, name, parent, fill, edge)
	local f, boxed = S.Frame(kind, name, parent, "BackdropTemplate")
	-- The mixin, not the template name, is what the border needs.
	f.boxed = boxed and type(f.SetBackdrop) == "function"
	if f.boxed then f:SetBackdrop(BOX) end
	S.Box(f, fill or C.popup, edge or C.popup_edge)
	return f
end

-- A sunken panel: the chat list, the transcript. The game's inset frame.
function S.Inset(parent)
	local f, native = S.Frame("Frame", nil, parent, "InsetFrameTemplate")
	if not native then PlainBox(f, C.sidebar, C.border) end
	return f
end

-- The window itself: Blizzard's portrait frame (round picture in the corner,
-- gold title, red close button). Returns what the caller lays out against:
--   top/left/right/bottom  how far in the content starts
--   bandLeft               where the band beside the picture starts
--   barLeft, barY, barSize where small title-bar buttons go, and how big
--   close                  the close button
--   SetTitle(text), SetIcon(texture)
--   iconSpot               a frame over the picture, for clicks and a tooltip
local WINDOW_TEMPLATE = "ButtonFrameTemplate"
function S.WindowTemplate()
	return S.HasTemplate(WINDOW_TEMPLATE) and WINDOW_TEMPLATE or nil
end

function S.Window(f, template, title)
	local w = {}
	local titleText
	if template then
		w.native = true
		w.top, w.left, w.right, w.bottom = 60, 6, 8, 6
		w.bandLeft, w.barLeft, w.barY, w.barSize = 66, 60, -11, 16
		-- Only the template's child keys are certain; its helpers are used when there.
		titleText = (f.TitleContainer and f.TitleContainer.TitleText) or f.TitleText
		if type(ButtonFrameTemplate_HideButtonBar) == "function" then pcall(ButtonFrameTemplate_HideButtonBar, f) end
		if f.Inset then f.Inset:Hide() end -- our own panels stand where it would
		w.close = f.CloseButton
		local portrait = (f.PortraitContainer and f.PortraitContainer.portrait) or f.portrait
		function w.SetIcon(texture)
			if type(f.SetPortraitToAsset) == "function" then
				if pcall(f.SetPortraitToAsset, f, texture) then return end
			end
			if portrait then portrait:SetTexture(texture) end
		end
		w.iconSpot = CreateFrame("Frame", nil, f)
		w.iconSpot:SetSize(56, 56)
		w.iconSpot:SetPoint("TOPLEFT", f, "TOPLEFT", -3, 5)
		w.iconSpot:SetFrameLevel((f:GetFrameLevel() or 1) + 10)
	else
		w.top, w.left, w.right, w.bottom = 66, 1, 1, 1
		w.bandLeft, w.barLeft, w.barY, w.barSize = 50, 8, -12, 18
		PlainBox(f, C.surface, C.border)
		local bar = f:CreateTexture(nil, "BACKGROUND", nil, -7)
		bar:SetPoint("TOPLEFT", f, "TOPLEFT", 1, -1)
		bar:SetPoint("TOPRIGHT", f, "TOPRIGHT", -1, -1)
		bar:SetHeight(23)
		S.Fill(bar, C.sidebar)
		titleText = S.Text(f, 12, C.gold)
		titleText:SetPoint("TOP", f, "TOP", 0, -6)
		w.close = S.IconButton(f, "close.png", 18, nil, true)
		w.close:SetPoint("TOPRIGHT", f, "TOPRIGHT", -5, -3)
		local icon = S.RoundIcon(f, 34)
		icon:SetPoint("TOPLEFT", f, "TOPLEFT", 9, -28)
		function w.SetIcon(texture) icon.icon:SetTexture(texture) end
		w.iconSpot = icon
	end
	function w.SetTitle(text)
		if type(f.SetTitle) == "function" and w.native then
			if pcall(f.SetTitle, f, text) then return end
		end
		if titleText then titleText:SetText(text) end
	end
	w.SetTitle(title)
	return w
end

-- The quest log's highlight art on a list row: `selected` (shown by the
-- caller) in the highlight colour, and a faint hover.
function S.ListArt(button)
	local selected = button:CreateTexture(nil, "BACKGROUND")
	selected:SetAllPoints()
	selected:SetTexture("Interface\\QuestFrame\\UI-QuestLogTitleHighlight")
	selected:SetBlendMode("ADD")
	S.Tint(selected, C.accent_soft)
	selected:Hide()
	local hover = button:CreateTexture(nil, "HIGHLIGHT")
	hover:SetAllPoints()
	hover:SetTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight")
	hover:SetBlendMode("ADD")
	hover:SetVertexColor(1, 1, 1, 0.18)
	return selected
end

-- A rounded rectangle behind `frame` (the unread pill, the picker's ring):
-- five rectangles and the four quarters of the disc.
-- Returns { SetColor(c), SetShown(bool) }.
function S.Rounded(frame, radius, color, layer, sub)
	local r = radius or 8
	layer = layer or "BACKGROUND"
	local fills, corners = {}, {}
	local function Rect(p1, x1, y1, p2, x2, y2)
		local t = frame:CreateTexture(nil, layer, nil, sub)
		t:SetPoint(p1, frame, p1, x1, y1)
		t:SetPoint(p2, frame, p2, x2, y2)
		fills[#fills + 1] = t
		return t
	end
	Rect("TOPLEFT", r, -r, "BOTTOMRIGHT", -r, r)
	Rect("TOPLEFT", r, 0, "TOPRIGHT", -r, 0):SetHeight(r)
	Rect("BOTTOMLEFT", r, 0, "BOTTOMRIGHT", -r, 0):SetHeight(r)
	Rect("TOPLEFT", 0, -r, "BOTTOMLEFT", 0, r):SetWidth(r)
	Rect("TOPRIGHT", 0, -r, "BOTTOMRIGHT", 0, r):SetWidth(r)
	local function Corner(point, l, rr, t, b)
		local c = frame:CreateTexture(nil, layer, nil, sub)
		c:SetSize(r, r)
		c:SetPoint(point, frame, point, 0, 0)
		c:SetTexture(DISC)
		c:SetTexCoord(l, rr, t, b)
		corners[#corners + 1] = c
	end
	Corner("TOPLEFT", 0, 0.5, 0, 0.5)
	Corner("TOPRIGHT", 0.5, 1, 0, 0.5)
	Corner("BOTTOMLEFT", 0, 0.5, 0.5, 1)
	Corner("BOTTOMRIGHT", 0.5, 1, 0.5, 1)
	local shape = {}
	function shape.SetColor(c)
		for _, t in ipairs(fills) do S.Fill(t, c) end
		for _, t in ipairs(corners) do S.Tint(t, c) end
	end
	function shape.SetShown(shown)
		for _, t in ipairs(fills) do t:SetShown(shown) end
		for _, t in ipairs(corners) do t:SetShown(shown) end
	end
	if color then shape.SetColor(color) end
	return shape
end

-- A coloured light (the bridge status).
function S.Dot(parent, size)
	local t = parent:CreateTexture(nil, "OVERLAY")
	t:SetSize(size, size)
	t:SetTexture(DISC)
	return t
end

---------------------------------------------------------------------------
-- Buttons
---------------------------------------------------------------------------

local function Tooltip(button, title, text, anchor)
	if not title then return end
	button:HookScript("OnEnter", function(self)
		GameTooltip:SetOwner(self, anchor or "ANCHOR_BOTTOM")
		GameTooltip:SetText(title)
		if text then GameTooltip:AddLine(text, 1, 1, 1, true) end
		GameTooltip:Show()
	end)
	button:HookScript("OnLeave", function() GameTooltip:Hide() end)
end
S.Tooltip = Tooltip

-- A line icon that lights up with the game's round mouse-over glow: the
-- title bar's buttons, Send, the trash can. glyph: a file name in Media/.
function S.IconButton(parent, glyph, size, onClick, danger)
	local b = CreateFrame("Button", nil, parent)
	b:SetSize(size, size)
	local glow = b:CreateTexture(nil, "HIGHLIGHT")
	glow:SetPoint("TOPLEFT", b, "TOPLEFT", -3, 3)
	glow:SetPoint("BOTTOMRIGHT", b, "BOTTOMRIGHT", 3, -3)
	glow:SetTexture("Interface\\Buttons\\UI-Common-MouseHilight")
	glow:SetBlendMode("ADD")
	b.glyph = b:CreateTexture(nil, "ARTWORK")
	local inset = math.floor(size * 0.12 + 0.5)
	b.glyph:SetPoint("TOPLEFT", b, "TOPLEFT", inset, -inset)
	b.glyph:SetPoint("BOTTOMRIGHT", b, "BOTTOMRIGHT", -inset, inset)
	b.glyph:SetTexture(MEDIA .. glyph)
	b.rest, b.lit = C.gold, danger and C.danger or C.text
	S.Tint(b.glyph, b.rest)
	b:SetScript("OnEnter", function(self) S.Tint(self.glyph, self.lit) end)
	b:SetScript("OnLeave", function(self) S.Tint(self.glyph, self.rest) end)
	if onClick then b:SetScript("OnClick", onClick) end
	return b
end

-- The game's red panel button. Its SetText also fits it to the label unless a
-- width was given. small: the smaller font, for a button under 20 high.
function S.TextButton(parent, label, onClick, width, small)
	local b, native = S.Frame("Button", nil, parent, "UIPanelButtonTemplate")
	b:SetHeight(22)
	if not native then
		PlainBox(b, C.sidebar, C.border)
		local fs = S.Text(b, small and 10 or 12, C.gold)
		fs:SetPoint("CENTER", b, "CENTER", 0, 0)
		b:SetFontString(fs)
	elseif small then
		b:SetNormalFontObject(GameFontNormalSmall)
		b:SetHighlightFontObject(GameFontHighlightSmall)
		b:SetDisabledFontObject(GameFontDisableSmall)
	end
	local setText = b.SetText
	function b:SetText(text)
		setText(self, text)
		if not width then
			local fs = self:GetFontString()
			self:SetWidth(math.max(54, ((fs and fs:GetStringWidth()) or 40) + (small and 18 or 26)))
		end
	end
	if width then b:SetWidth(width) end
	b:SetText(label)
	if onClick then b:SetScript("OnClick", onClick) end
	return b
end

---------------------------------------------------------------------------
-- Scrolling
---------------------------------------------------------------------------

-- Mouse-wheel scrolling and a thin bar for `scroll`. The bar sits `gutter`
-- pixels right of it.
function S.ScrollBar(scroll, gutter)
	local bar = CreateFrame("Slider", nil, scroll)
	bar:SetOrientation("VERTICAL")
	bar:SetWidth(8)
	bar:SetPoint("TOPRIGHT", scroll, "TOPRIGHT", gutter or 8, -2)
	bar:SetPoint("BOTTOMRIGHT", scroll, "BOTTOMRIGHT", gutter or 8, 2)
	local track = bar:CreateTexture(nil, "BACKGROUND")
	track:SetPoint("TOP", bar, "TOP", 0, 0)
	track:SetPoint("BOTTOM", bar, "BOTTOM", 0, 0)
	track:SetWidth(2)
	track:SetColorTexture(0, 0, 0, 0.5)
	local thumb = bar:CreateTexture(nil, "OVERLAY")
	thumb:SetSize(6, 36)
	S.Fill(thumb, C.scroll)
	bar:SetThumbTexture(thumb)
	bar:SetMinMaxValues(0, 0)
	bar:SetValueStep(1)
	bar:SetValue(0)
	bar:Hide()
	bar:SetScript("OnValueChanged", function(_, value)
		scroll:SetVerticalScroll(value)
	end)
	scroll:EnableMouseWheel(true)
	scroll:SetScript("OnMouseWheel", function(self, delta)
		local range = self:GetVerticalScrollRange() or 0
		local at = (self:GetVerticalScroll() or 0) - delta * 48
		bar:SetValue(math.max(0, math.min(range, at)))
	end)
	scroll:SetScript("OnScrollRangeChanged", function(_, _, range)
		range = range or 0
		bar:SetMinMaxValues(0, range)
		bar:SetShown(range > 1)
	end)
	scroll:SetScript("OnVerticalScroll", function(_, offset)
		bar:SetValue(offset or 0)
	end)
	return bar
end

---------------------------------------------------------------------------
-- Settings controls
---------------------------------------------------------------------------

-- The game's check box. get() reads the value, set(bool) stores it.
function S.Toggle(parent, get, set)
	local b, native = S.Frame("CheckButton", nil, parent, "UICheckButtonTemplate")
	b:SetSize(26, 26)
	if native then
		-- Our own label sits beside the box.
		local own = b.Text or b.text
		if type(own) == "table" and own.Hide then own:Hide() end
	else
		PlainBox(b, C.input, C.input_edge)
		local mark = b:CreateTexture(nil, "ARTWORK")
		mark:SetPoint("TOPLEFT", b, "TOPLEFT", 6, -6)
		mark:SetPoint("BOTTOMRIGHT", b, "BOTTOMRIGHT", -6, 6)
		S.Fill(mark, C.accent)
		b:SetCheckedTexture(mark)
	end
	function b:Refresh()
		self:SetChecked(get() and true or false)
	end
	b:SetScript("OnClick", function(self)
		set(self:GetChecked() and true or false)
		self:Refresh()
	end)
	b:Refresh()
	return b
end

-- A row of buttons, the chosen one held lit: options = { { value, label }, ... }.
function S.Choice(parent, options, get, set, width)
	local holder = CreateFrame("Frame", nil, parent)
	holder:SetSize(width, 24)
	holder.buttons = {}
	function holder:Refresh()
		local current = get()
		for _, b in ipairs(self.buttons) do
			if b.value == current then b:LockHighlight() else b:UnlockHighlight() end
			b.mark:SetShown(b.value == current)
		end
	end
	-- The buttons share the holder's width, whatever it turns out to be.
	local setWidth = holder.SetWidth
	function holder:SetWidth(w)
		setWidth(self, w)
		local gap = 4
		local each = math.floor((w - gap * (#self.buttons - 1)) / #self.buttons)
		for i, b in ipairs(self.buttons) do
			b:SetWidth(each)
			b:ClearAllPoints()
			b:SetPoint("LEFT", self, "LEFT", (i - 1) * (each + gap), 0)
		end
	end
	for i, opt in ipairs(options) do
		local b = S.TextButton(holder, opt[2], function(self)
			set(self.value)
			holder:Refresh()
		end, 60)
		b:SetHeight(24)
		b.value = opt[1]
		-- A line in the highlight colour under the chosen one.
		b.mark = b:CreateTexture(nil, "OVERLAY")
		b.mark:SetPoint("BOTTOMLEFT", b, "BOTTOMLEFT", 6, 1)
		b.mark:SetPoint("BOTTOMRIGHT", b, "BOTTOMRIGHT", -6, 1)
		b.mark:SetHeight(2)
		S.Fill(b.mark, C.accent)
		holder.buttons[i] = b
	end
	holder:SetWidth(width)
	holder:Refresh()
	return holder
end

-- The game's options slider, with its value at the right: fmt(value) words it
-- ("100%", "12 pt"). holder.onRelease: for a change best made once, when the
-- drag ends.
function S.Slider(parent, min, max, step, get, set, fmt, width)
	local holder = CreateFrame("Frame", nil, parent)
	holder:SetSize(width, 34)
	holder.value = S.Text(holder, 11, C.text)
	holder.value:SetPoint("TOPRIGHT", holder, "TOPRIGHT", 0, 0)
	local sl, native = S.Frame("Slider", nil, holder, "OptionsSliderTemplate")
	sl:SetOrientation("HORIZONTAL")
	sl:ClearAllPoints()
	sl:SetPoint("BOTTOMLEFT", holder, "BOTTOMLEFT", 2, 0)
	sl:SetPoint("BOTTOMRIGHT", holder, "BOTTOMRIGHT", -2, 0)
	sl:SetHeight(16)
	if native then
		for _, key in ipairs({ "Text", "Low", "High" }) do
			local own = sl[key]
			if type(own) == "table" and own.Hide then own:Hide() end
		end
	else
		local track = sl:CreateTexture(nil, "BACKGROUND")
		track:SetPoint("LEFT", sl, "LEFT", 0, 0)
		track:SetPoint("RIGHT", sl, "RIGHT", 0, 0)
		track:SetHeight(4)
		S.Fill(track, C.input_edge)
		local thumb = sl:CreateTexture(nil, "OVERLAY")
		thumb:SetSize(12, 12)
		thumb:SetTexture(DISC)
		S.Tint(thumb, C.accent)
		sl:SetThumbTexture(thumb)
	end
	sl:SetMinMaxValues(min, max)
	sl:SetValueStep(step)
	if sl.SetObeyStepOnDrag then sl:SetObeyStepOnDrag(true) end
	local function Show(v) holder.value:SetText(fmt and fmt(v) or tostring(v)) end
	function holder:Refresh()
		local v = get()
		holder.setting = true
		sl:SetValue(v)
		holder.setting = nil
		Show(v)
	end
	sl:SetScript("OnValueChanged", function(_, v)
		v = math.floor(v / step + 0.5) * step
		Show(v)
		if not holder.setting then set(v) end
	end)
	sl:SetScript("OnMouseUp", function()
		if holder.onRelease then holder.onRelease() end
	end)
	holder.slider = sl
	holder:Refresh()
	return holder
end

---------------------------------------------------------------------------
-- Chat icons
---------------------------------------------------------------------------

-- Every chat wears one of the game's own icons, so a chat is found by its
-- picture as much as by its title. Each kind lists a few icons and the words
-- (English and Spanish) that point a chat at it; the first kind whose word
-- appears in the chat's first message wins, so the narrow kinds come first.
local ICONS = "Interface\\Icons\\"
S.ICON_KINDS = {
	{ key = "macro", name = "Macros",
		icons = { "INV_Misc_Note_02", "INV_Scroll_05", "Ability_Marksmanship" },
		words = { "macro", "keybind", "hotkey" } },
	{ key = "code", name = "Code and addons",
		icons = { "Trade_Engineering", "INV_Misc_Gear_01", "INV_Misc_Wrench_01", "INV_Gizmo_02" },
		words = { "addon", "code", "codigo", "bug", "lua", "script", "error", "repo", "commit", "refactor", "function", "funcion", "test", "pull request", "deploy", "compile", "debug" } },
	{ key = "talents", name = "Talents",
		icons = { "INV_Misc_Book_09", "INV_Misc_Book_11", "Spell_Holy_MindVision" },
		words = { "talent", "spec", "respec", "build" } },
	{ key = "fishing", name = "Fishing",
		icons = { "Trade_Fishing", "INV_Fishingpole_02", "INV_Misc_Fish_02" },
		words = { "fish", "pesca", "pescar" } },
	{ key = "cooking", name = "Cooking",
		icons = { "INV_Misc_Food_15", "INV_Misc_Food_12", "INV_Drink_05" },
		words = { "cook", "food", "cocina", "comida" } },
	{ key = "mount", name = "Mounts",
		icons = { "Ability_Mount_RidingHorse", "Ability_Mount_WhiteTiger", "Ability_Mount_Kodo_03" },
		words = { "mount", "riding", "montura" } },
	{ key = "pet", name = "Pets",
		icons = { "Ability_Hunter_BeastCall", "Ability_Hunter_Pet_Wolf", "Ability_Hunter_Pet_Cat" },
		words = { "pet", "beast", "mascota" } },
	{ key = "pvp", name = "PvP",
		icons = { "INV_BannerPVP_01", "INV_BannerPVP_02", "Ability_Warrior_BattleShout" },
		words = { "pvp", "arena", "battleground", "honor", "duel" } },
	{ key = "dungeon", name = "Dungeons and raids",
		icons = { "INV_Misc_Bone_HumanSkull_01", "INV_Misc_Head_Dragon_01", "Spell_Shadow_SummonImp" },
		words = { "dungeon", "raid", "boss", "instance", "mazmorra", "banda", "jefe" } },
	{ key = "gather", name = "Gathering",
		icons = { "Trade_Mining", "Trade_Herbalism", "INV_Pick_02", "INV_Misc_Herb_07" },
		words = { "mining", "herb", "ore", "node", "skinning", "gather", "mineria", "hierba", "mena" } },
	{ key = "profession", name = "Professions",
		icons = { "Trade_BlackSmithing", "Trade_Alchemy", "Trade_Tailoring", "Trade_LeatherWorking", "Trade_Engraving", "INV_Potion_54" },
		words = { "profession", "profesion", "craft", "blacksmith", "alchemy", "tailor", "leatherwork", "enchant", "engineering", "recipe", "receta", "herreria", "alquimia", "sastreria" } },
	{ key = "gold", name = "Gold",
		icons = { "INV_Misc_Coin_01", "INV_Misc_Coin_02", "INV_Misc_Bag_10", "INV_Misc_Gem_01" },
		words = { "gold", "price", "auction", "farm", "money", "sell", "buy", "vendor", "oro", "precio", "subasta", "vender", "comprar" } },
	{ key = "gear", name = "Gear",
		icons = { "INV_Chest_Plate04", "INV_Helmet_03", "INV_Shield_04", "INV_Jewelry_Ring_03" },
		words = { "gear", "item", "weapon", "armor", "armour", "upgrade", "bis", "equip", "trinket", "arma", "armadura", "equipo" } },
	{ key = "quest", name = "Quests",
		icons = { "INV_Misc_Note_01", "INV_Scroll_03", "INV_Misc_Book_08" },
		words = { "quest", "mision", "turn in" } },
	{ key = "map", name = "Routes and places",
		icons = { "INV_Misc_Map_01", "Ability_Tracking", "INV_Misc_Spyglass_03", "INV_Misc_Lantern_01" },
		words = { "route", "map", "where", "path", "level", "zone", "ruta", "mapa", "donde", "nivel", "zona" } },
	{ key = "heal", name = "Healing",
		icons = { "Spell_Holy_Heal", "Spell_Holy_FlashHeal", "INV_Misc_Bandage_15" },
		words = { "heal", "first aid", "curar", "sanar", "sanador" } },
	{ key = "magic", name = "Spells",
		icons = { "Spell_Frost_FrostBolt02", "Spell_Fire_FlameBolt", "Spell_Nature_StarFall", "Spell_Arcane_Blink", "Spell_Nature_Lightning" },
		words = { "spell", "cast", "mana", "hechizo", "magia" } },
	{ key = "combat", name = "Combat",
		icons = { "INV_Sword_04", "Ability_Warrior_Charge", "INV_Axe_09", "Ability_DualWield", "INV_Hammer_05" },
		words = { "fight", "combat", "dps", "damage", "rotation", "tank", "kill", "pelea", "combate", "rotacion" } },
	{ key = "social", name = "Guild and friends",
		icons = { "INV_Letter_15", "INV_Misc_GroupLooking", "Spell_Holy_PrayerofSpirit", "INV_Misc_Bell_01" },
		words = { "guild", "friend", "group", "party", "whisper", "hermandad", "grupo", "amigo" } },
	{ key = "lore", name = "Lore",
		icons = { "INV_Misc_Book_07", "INV_Misc_Book_06", "INV_Misc_Idol_02" },
		words = { "lore", "story", "history", "historia" } },
	{ key = "other", name = "Anything",
		icons = { "INV_Misc_QuestionMark", "Spell_Holy_MagicalSentry", "INV_Misc_Orb_01", "INV_Misc_Rune_01", "INV_Misc_Key_03" },
		words = {} },
}

-- Every icon once, in the order of the kinds: what the picker shows.
S.ICON_LIST = {}
local kindByIcon = {}
for _, kind in ipairs(S.ICON_KINDS) do
	for _, icon in ipairs(kind.icons) do
		if not kindByIcon[icon] then
			kindByIcon[icon] = kind
			table.insert(S.ICON_LIST, icon)
		end
	end
end

-- A number from a string, the same every time: which icon of a kind a chat gets.
local function Hash(s)
	local h = 5381
	for i = 1, #s do h = (h * 33 + s:byte(i)) % 2147483647 end
	return h
end

-- Lower case, with the accents the keyword lists leave out.
local PLAIN = { ["\195\161"] = "a", ["\195\169"] = "e", ["\195\173"] = "i", ["\195\179"] = "o", ["\195\186"] = "u", ["\195\177"] = "n",
	["\195\129"] = "a", ["\195\137"] = "e", ["\195\141"] = "i", ["\195\147"] = "o", ["\195\154"] = "u", ["\195\145"] = "n" }
local function Plain(text)
	return (tostring(text or ""):gsub("\195[\128-\191]", PLAIN):lower())
end

-- The icon that fits `text` (a chat's first message, or its title), or nil when
-- no kind's word is in it. `seed` (the chat id) picks which icon of the kind,
-- so two chats about fishing still look apart.
function S.IconFor(text, seed)
	local plain = " " .. Plain(text) .. " "
	for _, kind in ipairs(S.ICON_KINDS) do
		for _, word in ipairs(kind.words) do
			-- A word counts where it starts one: "arena", not "carena".
			local from = 1
			while true do
				local at = plain:find(word, from, true)
				if not at then break end
				if not plain:sub(at - 1, at - 1):match("%a") then
					return kind.icons[Hash(tostring(seed or "") .. kind.key) % #kind.icons + 1], kind
				end
				from = at + 1
			end
		end
	end
	return nil
end

-- The icon of a named kind (the agent names one in its first reply), or nil
-- for a kind this list does not have.
function S.IconOfKind(key, seed)
	for _, kind in ipairs(S.ICON_KINDS) do
		if kind.key == key then
			return kind.icons[Hash(tostring(seed or "") .. kind.key) % #kind.icons + 1]
		end
	end
	return nil
end

-- The icon a chat wears before anything is known about it.
function S.RandomIcon(seed)
	return S.ICON_LIST[Hash(tostring(seed or "")) % #S.ICON_LIST + 1]
end

function S.IconPath(icon)
	return ICONS .. (icon or "INV_Misc_QuestionMark")
end

function S.IconKindName(icon)
	local kind = kindByIcon[icon]
	return kind and kind.name or nil
end

-- A game icon with rounded corners and its bevelled border cropped off.
-- Returns the holder frame; holder.icon is the texture to SetTexture on.
function S.RoundIcon(parent, size)
	local f = CreateFrame("Frame", nil, parent)
	f:SetSize(size, size)
	f.icon = f:CreateTexture(nil, "ARTWORK")
	f.icon:SetAllPoints()
	f.icon:SetTexCoord(0.07, 0.93, 0.07, 0.93)
	local mask = f.CreateMaskTexture and f:CreateMaskTexture()
	if mask and f.icon.AddMaskTexture then
		mask:SetAllPoints(f.icon)
		mask:SetTexture(MEDIA .. "mask_rounded_square.png", "CLAMPTOBLACKADDITIVE", "CLAMPTOBLACKADDITIVE")
		f.icon:AddMaskTexture(mask)
	end
	return f
end
