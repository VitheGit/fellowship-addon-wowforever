-- UI: the Fellowship window (Chat, Activity, Achievements, Members) and the invite popup.
local _, ns = ...
local UI = {}
ns.UI = UI

local frame
local panels, tabButtons = {}, {}
local activeTab = "chat"
local refreshQueued = false
local MAX_LINES = 600

-- Members roster columns (widths add up to the panel width)
local ROSTER_COLUMNS = {
    { key = "name", title = "Name", width = 140 },
    { key = "level", title = "Level", width = 34, align = "CENTER" },
    { key = "zone", title = "Zone", width = 88 },
    { key = "rank", title = "Rank", width = 64 },
    { key = "seen", title = "Last Online", width = 76 },
    { key = "profs", title = "Professions", width = 130 },
    { key = "deaths", title = "Deaths", width = 44, align = "CENTER" },
    { key = "note", title = "Note", width = 78 },
}
local ROSTER_ROWS, ROW_HEIGHT = 15, 18
local ROSTER_MIN_COL = 30

-- Achievements tab: dungeon/raid cards, two per row like the game's dungeon picker
local CARD_W, CARD_H, CARD_GAP, CARD_ROWS = 310, 100, 8, 3
local GREEN, RED = "|cff40ff40", "|cffff3333"
local rosterSort = { key = "default", reverse = false }
local RANK_ORDER = { admin = 1, inviter = 2, member = 3 }
local GREY = "|cff808080"
local WISH_ROWS, WISH_ROW_H = 14, 20
-- Wishlist columns: { x, width } for My Wishlist and Fellowship Wishes
local WISH_COLS = {
    mine = { { 24, 250, "Item" }, { 278, 100, "Kind" }, { 382, 70, "Have" }, { 456, 170, "Note" } },
    all = { { 24, 250, "Item" }, { 278, 70, "I have" }, { 352, 276, "Wanted by" } },
}

local NEW_DIVIDER = "|cff33ff99----------  new since you were last here  ----------|r"
local TIME_COLOR = "|cff808080"

local function makeLog(parent)
    local smf = CreateFrame("ScrollingMessageFrame", nil, parent)
    smf:SetFontObject(ChatFontNormal)
    smf:SetJustifyH("LEFT")
    smf:SetFading(false)
    smf:SetMaxLines(MAX_LINES + 10)
    smf:SetHyperlinksEnabled(true)
    smf:SetScript("OnHyperlinkClick", function(self, link, text, button)
        SetItemRef(link, text, button, self)
    end)
    smf:EnableMouseWheel(true)
    smf:SetScript("OnMouseWheel", function(self, delta)
        if IsShiftKeyDown() then
            if delta > 0 then self:ScrollToTop() else self:ScrollToBottom() end
        elseif delta > 0 then
            self:ScrollUp()
        else
            self:ScrollDown()
        end
    end)
    return smf
end

-- The template's X button closes through the game's panel manager (HideUIPanel), which is
-- blocked for addons during combat. Hide the frame directly instead, so X works in combat.
local function fixCloseButton(f)
    local close = f.CloseButton or (f.GetName and f:GetName() and _G[f:GetName() .. "CloseButton"])
    if type(close) == "table" and close.SetScript then
        close:SetScript("OnClick", function() f:Hide() end)
    end
end

local function makeButton(parent, text, width, onClick)
    local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
    b:SetSize(width, 22)
    b:SetText(text)
    b:SetScript("OnClick", onClick)
    return b
end

local function makeInput(parent, maxLetters, onEnter)
    local eb = CreateFrame("EditBox", nil, parent, "InputBoxTemplate")
    eb:SetAutoFocus(false)
    eb:SetMaxLetters(maxLetters)
    eb:SetHeight(22)
    eb:SetScript("OnEnterPressed", function(self)
        local text = self:GetText()
        self:SetText("")
        onEnter(text)
    end)
    eb:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
    return eb
end

-- Grey hint text inside an empty input box ("Message Loot Kills...").
local function setPlaceholder(eb, text)
    if not rawget(eb, "placeholder") then -- rawget: a frame's unknown fields could be methods
        eb.placeholder = eb:CreateFontString(nil, "ARTWORK", "GameFontDisable")
        eb.placeholder:SetPoint("LEFT", 2, 0)
        eb.placeholder:SetPoint("RIGHT", -4, 0)
        eb.placeholder:SetJustifyH("LEFT")
        eb.placeholder:SetWordWrap(false)
        local function update(self)
            if self:GetText() == "" and not self:HasFocus() then self.placeholder:Show() else self.placeholder:Hide() end
        end
        eb:HookScript("OnEditFocusGained", update)
        eb:HookScript("OnEditFocusLost", update)
        eb:HookScript("OnTextChanged", update)
        eb.updatePlaceholder = update
    end
    eb.placeholder:SetText(text)
    eb.updatePlaceholder(eb)
end

-- A flat, quiet toggle: segmented switches ("Dungeons | Raids") and filter chips.
local function makeToggle(parent, text, width, onClick)
    local b = CreateFrame("Button", nil, parent)
    b:SetSize(width, 20)
    b.bg = b:CreateTexture(nil, "BACKGROUND")
    b.bg:SetAllPoints()
    b.label = b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    b.label:SetPoint("CENTER")
    b.label:SetText(text)
    b:SetHighlightTexture("Interface\\Buttons\\UI-Listbox-Highlight2", "ADD")
    b:SetScript("OnClick", onClick)
    function b:SetSelected(on)
        self.selected = on
        if on then
            self.bg:SetColorTexture(0.55, 0.42, 0.12, 0.55)
            self.label:SetTextColor(1, 0.82, 0)
        else
            self.bg:SetColorTexture(1, 1, 1, 0.07)
            self.label:SetTextColor(0.8, 0.78, 0.72)
        end
    end
    b:SetSelected(false)
    return b
end

-- Small "?" that explains a page in its tooltip, instead of hint text on the page.
local function makeHelp(parent, title, lines)
    local b = CreateFrame("Button", nil, parent)
    b:SetSize(18, 18)
    b.bg = b:CreateTexture(nil, "BACKGROUND")
    b.bg:SetAllPoints()
    b.bg:SetColorTexture(1, 1, 1, 0.08)
    b.label = b:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    b.label:SetPoint("CENTER", 0, 0)
    b.label:SetText("?")
    b:SetScript("OnEnter", function(self)
        if not GameTooltip then return end
        GameTooltip:SetOwner(self, "ANCHOR_LEFT")
        GameTooltip:AddLine(title)
        for _, l in ipairs(lines) do GameTooltip:AddLine(l, 1, 1, 1, true) end
        GameTooltip:Show()
    end)
    b:SetScript("OnLeave", function() if GameTooltip then GameTooltip:Hide() end end)
    return b
end

UI.MakeButton, UI.MakeInput, UI.MakeToggle, UI.MakeHelp, UI.SetPlaceholder = makeButton, makeInput, makeToggle, makeHelp, setPlaceholder
function UI.CalendarPanel() return panels.calendar end

-- Pages in the sidebar: id, name, icon
local NAV = {
    { "chat", "Chat", "Interface\\Icons\\INV_Letter_15" },
    { "calendar", "Calendar", "Interface\\Icons\\INV_Misc_PocketWatch_01" },
    { "wishlist", "Wishlist", "Interface\\Icons\\INV_Misc_Bag_10" },
    { "feats", "Achievements", "Interface\\Icons\\INV_Misc_Head_Dragon_01" },
    { "members", "Members", "Interface\\Icons\\INV_Misc_GroupLooking" },
    { "options", "Options", "Interface\\Icons\\INV_Misc_Gear_01" },
}
local NAV_W = 140
local MIN_W, MIN_H = 820, 480
-- Feed filters: which events each chip shows
local FEED_FILTERS = {
    { "all", "All" }, { "chat", "Chat" }, { "loot", "Loot" }, { "instance", "Dungeons" },
    { "level", "Levels" }, { "death", "Deaths" }, { "other", "More" },
}
local function feedFilter(e, which)
    if which == "all" then return true end
    local sub = e.k == "M" and e.d and e.d[1]
    if which == "chat" then return e.k == "C" end
    if which == "loot" then return sub == "loot" end
    if which == "instance" then return sub == "dungeon" or sub == "raid" or sub == "feat" end
    if which == "level" then return sub == "level" end
    if which == "death" then return sub == "death" end
    -- "More": achievements, collections, rares and membership news
    return e.k ~= "C" and sub ~= "loot" and sub ~= "dungeon" and sub ~= "raid" and sub ~= "feat"
        and sub ~= "level" and sub ~= "death"
end
UI.FeedFilter = feedFilter

local function saveWindow()
    if not frame or not ns.settings then return end
    local point, _, rel, x, y = frame:GetPoint(1)
    ns.settings.window = { point = point, rel = rel, x = x, y = y, w = frame:GetWidth(), h = frame:GetHeight() }
end

function UI:Build()
    if frame then return end
    -- the game's portrait window (round picture top-left); older clients get the plain one
    local ok, f = pcall(CreateFrame, "Frame", "FellowshipFrame", UIParent, "PortraitFrameTemplate")
    if not ok or not f then f = CreateFrame("Frame", "FellowshipFrame", UIParent, "BasicFrameTemplateWithInset") end
    frame = f
    fixCloseButton(frame)
    local w = ns.settings and ns.settings.window
    frame:SetSize(math.max(MIN_W, (w and tonumber(w.w)) or MIN_W), math.max(MIN_H, (w and tonumber(w.h)) or MIN_H))
    if w and w.point and tonumber(w.x) and tonumber(w.y) then
        frame:SetPoint(w.point, UIParent, w.rel or w.point, w.x, w.y)
    else
        frame:SetPoint("CENTER")
    end
    frame:SetMovable(true)
    frame:EnableMouse(true)
    frame:RegisterForDrag("LeftButton")
    frame:SetScript("OnDragStart", frame.StartMoving)
    frame:SetScript("OnDragStop", function(self) self:StopMovingOrSizing(); saveWindow() end)
    frame:SetClampedToScreen(true)
    frame:Hide()
    table.insert(UISpecialFrames, "FellowshipFrame") -- close on Escape
    if frame.SetPortraitToAsset then
        pcall(frame.SetPortraitToAsset, frame, "Interface\\AddOns\\Fellowship\\Media\\icon")
    elseif frame.SetPortraitTextureRaw then
        pcall(frame.SetPortraitTextureRaw, frame, "Interface\\AddOns\\Fellowship\\Media\\icon")
    end

    -- resizable, with a grip in the bottom-right corner; size and position are remembered
    if frame.SetResizable then
        frame:SetResizable(true)
        if frame.SetResizeBounds then frame:SetResizeBounds(MIN_W, MIN_H, 1400, 1000)
        elseif frame.SetMinResize then frame:SetMinResize(MIN_W, MIN_H) end
        local grip = CreateFrame("Button", nil, frame)
        grip:SetSize(16, 16)
        grip:SetPoint("BOTTOMRIGHT", -4, 4)
        grip:SetNormalTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Up")
        grip:SetHighlightTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Highlight")
        grip:SetPushedTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Down")
        grip:SetScript("OnMouseDown", function() frame:StartSizing("BOTTOMRIGHT") end)
        grip:SetScript("OnMouseUp", function() frame:StopMovingOrSizing(); saveWindow(); UI:Refresh() end)
        frame.grip = grip
    end

    -- title: fellowship name, and "4 of 5 online" under it
    frame.title = frame:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    frame.title:SetPoint("TOP", 0, -5)
    frame.subtitle = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    frame.subtitle:SetPoint("TOPLEFT", 66, -32)
    frame.subtitle:SetJustifyH("LEFT")

    -- Settings: a gear next to the close button
    local gear = CreateFrame("Button", nil, frame)
    gear:SetSize(20, 20)
    gear:SetPoint("TOPRIGHT", -30, -1)
    gear:SetNormalTexture("Interface\\Buttons\\UI-OptionsButton")
    gear:SetHighlightTexture("Interface\\Buttons\\ButtonHilight-Square", "ADD")
    gear:SetScript("OnClick", function() UI:ToggleSettings() end)
    gear:SetScript("OnEnter", function(self)
        if not GameTooltip then return end
        GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
        GameTooltip:AddLine("Settings")
        GameTooltip:AddLine("Choose what you share and see", 1, 1, 1)
        GameTooltip:Show()
    end)
    gear:SetScript("OnLeave", function() if GameTooltip then GameTooltip:Hide() end end)
    frame.gear = gear

    frame:SetScript("OnShow", function() UI:Refresh() end)
    frame:SetScript("OnHide", function()
        local fid = ns.Store:ActiveId()
        if fid then ns.Store:MarkRead(fid) end
    end)
    frame:SetScript("OnSizeChanged", function() UI:QueueRefresh() end)

    -- Sidebar: one row per page, with an icon and a badge for anything new
    local nav = CreateFrame("Frame", nil, frame)
    nav:SetPoint("TOPLEFT", 6, -56)
    nav:SetPoint("BOTTOMLEFT", 6, 6)
    nav:SetWidth(NAV_W)
    local navBg = nav:CreateTexture(nil, "BACKGROUND")
    navBg:SetAllPoints()
    navBg:SetColorTexture(0, 0, 0, 0.35)
    local navLine = nav:CreateTexture(nil, "ARTWORK")
    navLine:SetPoint("TOPRIGHT")
    navLine:SetPoint("BOTTOMRIGHT")
    navLine:SetWidth(1)
    navLine:SetColorTexture(1, 0.82, 0, 0.15)
    frame.nav = nav
    for i, t in ipairs(NAV) do
        local b = CreateFrame("Button", nil, nav)
        b:SetSize(NAV_W - 8, 30)
        b:SetPoint("TOPLEFT", 4, -6 - (i - 1) * 32)
        b.sel = b:CreateTexture(nil, "BACKGROUND")
        b.sel:SetAllPoints()
        b.sel:SetColorTexture(0.55, 0.42, 0.12, 0.35)
        b.bar = b:CreateTexture(nil, "ARTWORK")
        b.bar:SetPoint("TOPLEFT", -4, -3)
        b.bar:SetPoint("BOTTOMLEFT", -4, 3)
        b.bar:SetWidth(3)
        b.bar:SetColorTexture(1, 0.82, 0, 1)
        b:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
        b.icon = b:CreateTexture(nil, "ARTWORK")
        b.icon:SetSize(20, 20)
        b.icon:SetPoint("LEFT", 6, 0)
        b.icon:SetTexture(t[3])
        if b.icon.SetTexCoord then b.icon:SetTexCoord(0.08, 0.92, 0.08, 0.92) end
        b.label = b:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
        b.label:SetPoint("LEFT", b.icon, "RIGHT", 8, 0)
        b.label:SetText(t[2])
        b.badge = CreateFrame("Frame", nil, b)
        b.badge:SetSize(20, 16)
        b.badge:SetPoint("RIGHT", -6, 0)
        b.badge.bg = b.badge:CreateTexture(nil, "ARTWORK")
        b.badge.bg:SetAllPoints()
        b.badge.bg:SetColorTexture(0.72, 0.15, 0.11, 1)
        b.badge.text = b.badge:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        b.badge.text:SetPoint("CENTER", 0, 0)
        b.badge:Hide()
        b:SetScript("OnClick", function() UI:SelectTab(t[1]) end)
        b.id = t[1]
        tabButtons[t[1]] = b
    end

    local function panel()
        local p = CreateFrame("Frame", nil, frame)
        p:SetPoint("TOPLEFT", NAV_W + 16, -58)
        p:SetPoint("BOTTOMRIGHT", -12, 10)
        p:Hide()
        return p
    end

    -- Chat: one feed for chat and activity, with filter chips on top
    local chat = panel()
    chat.filters = {}
    local fx = 4
    for _, ft in ipairs(FEED_FILTERS) do
        local b = makeToggle(chat, ft[2], 62, function()
            ns.settings.feedFilter = ft[1]
            UI:Refresh()
        end)
        b:SetPoint("TOPLEFT", fx, -2)
        b.id = ft[1]
        chat.filters[#chat.filters + 1] = b
        fx = fx + 66
    end
    chat.toggleMembers = makeToggle(chat, "Members", 70, function()
        ns.settings.feedMembers = not (ns.settings.feedMembers ~= false)
        UI:Refresh()
    end)
    chat.toggleMembers:SetPoint("TOPRIGHT", -4, -2)
    chat.log = makeLog(chat)
    local SIDEBAR = 150
    chat.sidebarWidth = SIDEBAR
    chat.log:SetPoint("TOPLEFT", 4, -28)
    chat.log:SetPoint("BOTTOMRIGHT", -(SIDEBAR + 10), 34)
    chat.input = makeInput(chat, 255, function(text) ns.Sync:PostChat(text) end)
    -- Typing "@ka" pops up matching members above the box. Click one, or press Tab or Enter for
    -- the highlighted one (Up/Down to move).
    local MENTION_ROWS = 8
    local ms = CreateFrame("Frame", nil, chat)
    ms:SetPoint("BOTTOMLEFT", chat.input, "TOPLEFT", -6, 2)
    ms:SetSize(240, 24)
    ms:SetFrameStrata("DIALOG")
    local msbg = ms:CreateTexture(nil, "BACKGROUND")
    msbg:SetAllPoints()
    msbg:SetColorTexture(0.05, 0.05, 0.05, 0.95)
    ms.rows, ms.hits, ms.sel = {}, {}, 1
    local function pick(hit)
        if not hit then return end
        chat.input:SetText(hit.text)
        if chat.input.SetCursorPosition then chat.input:SetCursorPosition(#hit.text) end
        ms:Hide()
    end
    for i = 1, MENTION_ROWS do
        local b = CreateFrame("Button", nil, ms)
        b:SetSize(230, 18)
        b:SetPoint("BOTTOMLEFT", 5, 3 + (i - 1) * 18) -- best match nearest the box
        b:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
        b.sel = b:CreateTexture(nil, "BACKGROUND")
        b.sel:SetAllPoints()
        b.sel:SetColorTexture(1, 0.6, 0.2, 0.25)
        b.text = b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        b.text:SetPoint("LEFT", 4, 0)
        b.text:SetPoint("RIGHT", -4, 0)
        b.text:SetJustifyH("LEFT")
        b:SetScript("OnClick", function(self) pick(self.hit); chat.input:SetFocus() end)
        ms.rows[i] = b
    end
    ms:Hide()
    chat.mentionSuggest = ms
    local function showSel()
        for i, b in ipairs(ms.rows) do if i == ms.sel then b.sel:Show() else b.sel:Hide() end end
    end
    function chat.updateMentions(text)
        local hits = ns.Mentions.Suggest(text, nil, MENTION_ROWS)
        ms.hits, ms.sel = hits, 1
        if #hits == 0 then ms:Hide(); return end
        for i, b in ipairs(ms.rows) do
            local h = hits[i]
            b.hit = h
            if h then
                b.text:SetText("@" .. (h.name and ns.ColorName(h.name) or ns.Escape(h.label)))
                b:Show()
            else
                b:Hide()
            end
        end
        ms:SetHeight(#hits * 18 + 6)
        showSel()
        ms:Show()
    end
    chat.input:HookScript("OnTextChanged", function(self, userInput)
        if userInput == false then return end
        chat.updateMentions(self:GetText())
    end)
    chat.input:HookScript("OnEditFocusLost", function()
        -- let a click on a suggestion land first
        C_Timer.After(0.2, function() if not chat.input:HasFocus() then ms:Hide() end end)
    end)
    chat.input:SetScript("OnTabPressed", function(self)
        if ms:IsShown() then pick(ms.hits[ms.sel]); return end
        local done = ns.Mentions.Complete(self:GetText())
        if done then self:SetText(done) end
    end)
    local send = chat.input:GetScript("OnEnterPressed")
    chat.input:SetScript("OnEnterPressed", function(self)
        if ms:IsShown() and ms.hits[ms.sel] then pick(ms.hits[ms.sel]); return end
        send(self)
    end)
    chat.input:SetScript("OnEscapePressed", function(self)
        if ms:IsShown() then ms:Hide() else self:ClearFocus() end
    end)
    if chat.input.SetAltArrowKeyMode then chat.input:SetAltArrowKeyMode(false) end
    chat.input:SetScript("OnArrowPressed", function(_, key)
        if not ms:IsShown() then return end
        if key == "UP" then ms.sel = math.min(#ms.hits, ms.sel + 1)
        elseif key == "DOWN" then ms.sel = math.max(1, ms.sel - 1) end
        showSel()
    end)
    chat.input:SetPoint("BOTTOMLEFT", 8, 4)
    chat.input:SetPoint("BOTTOMRIGHT", -(SIDEBAR + 10), 4)

    -- Member list on the right, like the guild window: class color when online, grey when offline.
    chat.divider = chat:CreateTexture(nil, "ARTWORK")
    chat.divider:SetColorTexture(1, 1, 1, 0.12)
    chat.divider:SetWidth(1)
    chat.divider:SetPoint("TOPRIGHT", -(SIDEBAR + 2), -26)
    chat.divider:SetPoint("BOTTOMRIGHT", -(SIDEBAR + 2), 2)
    chat.membersHeader = chat:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    chat.membersHeader:SetPoint("TOPRIGHT", -6, -30)
    chat.membersHeader:SetWidth(SIDEBAR - 8)
    chat.membersHeader:SetJustifyH("LEFT")
    chat.members = chat:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    chat.members:SetPoint("TOPRIGHT", -6, -50)
    chat.members:SetPoint("BOTTOMRIGHT", -6, 4)
    chat.members:SetWidth(SIDEBAR - 8)
    chat.members:SetJustifyH("LEFT")
    chat.members:SetJustifyV("TOP")
    chat.members:SetSpacing(4)
    panels.chat = chat

    -- Achievements: Fellowship Achievements, with Dungeons and Raids sub-tabs
    local feats = panel()
    feats.category = "dungeon"
    feats.subTabs = {}
    for i, t in ipairs({ { "dungeon", "Dungeons" }, { "raid", "Raids" } }) do
        local b = makeToggle(feats, t[2], 90, function()
            feats.category = t[1]
            feats.offset = 0
            UI:Refresh()
        end)
        b:SetPoint("TOPLEFT", 4 + (i - 1) * 92, -4)
        feats.subTabs[t[1]] = b
    end
    feats.count = feats:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    feats.count:SetPoint("TOPRIGHT", -8, -6)
    feats.cards = {}
    for i = 1, CARD_ROWS * 2 do
        local col, rowN = (i - 1) % 2, math.floor((i - 1) / 2)
        local card = CreateFrame("Button", nil, feats)
        card:SetSize(CARD_W, CARD_H)
        card:SetPoint("TOPLEFT", 4 + col * (CARD_W + CARD_GAP), -30 - rowN * (CARD_H + CARD_GAP))
        card.fill = card:CreateTexture(nil, "BACKGROUND")
        card.fill:SetAllPoints()
        card.fill:SetColorTexture(0.12, 0.09, 0.06, 1)
        card.art = card:CreateTexture(nil, "BORDER")
        card.art:SetPoint("TOPLEFT", 2, -2)
        card.art:SetPoint("BOTTOMRIGHT", -2, 2)
        -- darker band along the top so the name and status stay readable on any picture
        card.band = card:CreateTexture(nil, "ARTWORK")
        card.band:SetPoint("TOPLEFT", 2, -2)
        card.band:SetPoint("TOPRIGHT", -2, -2)
        card.band:SetHeight(32)
        card.band:SetColorTexture(0, 0, 0, 0.45)
        card.shade = card:CreateTexture(nil, "ARTWORK")
        card.shade:SetPoint("BOTTOMLEFT", 2, 2)
        card.shade:SetPoint("BOTTOMRIGHT", -2, 2)
        card.shade:SetHeight(22)
        card.shade:SetColorTexture(0, 0, 0, 0.4)
        -- thin gold-brown frame
        for _, edge in ipairs({ { "TOPLEFT", "TOPRIGHT", nil, 2 }, { "BOTTOMLEFT", "BOTTOMRIGHT", nil, 2 },
                { "TOPLEFT", "BOTTOMLEFT", 2, nil }, { "TOPRIGHT", "BOTTOMRIGHT", 2, nil } }) do
            local t = card:CreateTexture(nil, "OVERLAY")
            t:SetPoint(edge[1]); t:SetPoint(edge[2])
            if edge[3] then t:SetWidth(edge[3]) else t:SetHeight(edge[4]) end
            t:SetColorTexture(0.45, 0.33, 0.16, 1)
        end
        card.name = card:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
        card.name:SetPoint("TOPLEFT", 12, -9)
        card.name:SetPoint("RIGHT", card, "RIGHT", -180, 0)
        card.name:SetJustifyH("LEFT")
        card.name:SetWordWrap(false)
        card.status = card:CreateFontString(nil, "OVERLAY", "GameFontNormal")
        card.status:SetPoint("TOPRIGHT", -10, -11)
        card.status:SetJustifyH("RIGHT")
        card.check = card:CreateTexture(nil, "OVERLAY")
        card.check:SetSize(18, 18)
        card.check:SetTexture("Interface\\RaidFrame\\ReadyCheck-Ready")
        card.check:SetPoint("RIGHT", card.status, "LEFT", -4, 0)
        card.level = card:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        card.level:SetPoint("BOTTOMLEFT", 12, 7)
        card.with = card:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        card.with:SetPoint("BOTTOMRIGHT", -10, 7)
        card.with:SetPoint("LEFT", card, "LEFT", 90, 0)
        card.with:SetJustifyH("RIGHT")
        card.with:SetWordWrap(false)
        card.glow = card:CreateTexture(nil, "HIGHLIGHT")
        card.glow:SetPoint("TOPLEFT", 2, -2)
        card.glow:SetPoint("BOTTOMRIGHT", -2, 2)
        card.glow:SetColorTexture(1, 1, 1, 0.08)
        card:SetScript("OnEnter", function(self) if self.card then UI:ShowFeatTooltip(self, self.card) end end)
        card:SetScript("OnLeave", function() if GameTooltip then GameTooltip:Hide() end end)
        card:Hide()
        feats.cards[i] = card
    end
    feats.empty = feats:CreateFontString(nil, "OVERLAY", "GameFontDisable")
    feats.empty:SetPoint("CENTER", 0, -10)
    feats.empty:SetWidth(460)
    feats.offset = 0 -- in rows of two cards
    feats:EnableMouseWheel(true)
    feats:SetScript("OnMouseWheel", function(_, delta)
        feats.offset = math.max(0, feats.offset - delta)
        UI:Refresh()
    end)
    panels.feats = feats

    -- Members: a roster laid out like the guild window
    local mem = panel()
    mem.cols = {}
    -- Columns can be resized by dragging the edge of a header; right-click a header to reset.
    -- Widths are remembered in ns.settings.rosterWidths.
    local function colWidth(c)
        local saved = ns.settings and ns.settings.rosterWidths
        return math.max(ROSTER_MIN_COL, tonumber(saved and saved[c.key]) or c.width)
    end
    function mem.layout()
        local x = 4
        for i, c in ipairs(ROSTER_COLUMNS) do
            local wdt = colWidth(c)
            c.x, c.cur = x, wdt
            local h = mem.cols[i]
            h:ClearAllPoints()
            h:SetPoint("TOPLEFT", x, -2)
            h:SetSize(wdt, 20)
            x = x + wdt + 2
        end
        for _, row in ipairs(mem.rows or {}) do
            row:SetSize(x - 6, ROW_HEIGHT)
            for _, c in ipairs(ROSTER_COLUMNS) do
                local fs = row.cells[c.key]
                fs:ClearAllPoints()
                fs:SetPoint("LEFT", c.x - 4 + 6, 0)
                fs:SetWidth(c.cur - 8)
            end
        end
    end
    local function resetWidths()
        if ns.settings then ns.settings.rosterWidths = nil end
        mem.layout()
    end
    mem.resetWidths = resetWidths
    for i, c in ipairs(ROSTER_COLUMNS) do
        local h = CreateFrame("Button", nil, mem)
        local bg = h:CreateTexture(nil, "BACKGROUND")
        bg:SetAllPoints()
        bg:SetColorTexture(1, 1, 1, 0.08)
        h.label = h:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        h.label:SetPoint("LEFT", 6, 0)
        h.label:SetPoint("RIGHT", -6, 0)
        h.label:SetJustifyH("LEFT")
        h.label:SetWordWrap(false)
        h.label:SetText(c.title)
        h:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
        h:RegisterForClicks("LeftButtonUp", "RightButtonUp")
        h:SetScript("OnClick", function(_, button)
            if button == "RightButton" then resetWidths(); return end
            if rosterSort.key == c.key then rosterSort.reverse = not rosterSort.reverse
            else rosterSort.key, rosterSort.reverse = c.key, false end
            UI:Refresh()
        end)
        h:SetScript("OnEnter", function(self)
            if not GameTooltip then return end
            GameTooltip:SetOwner(self, "ANCHOR_TOP")
            GameTooltip:AddLine("Click to sort by " .. c.title)
            GameTooltip:AddLine("Drag the right edge to resize. Right-click to reset widths.", 0.7, 0.7, 0.7, true)
            GameTooltip:Show()
        end)
        h:SetScript("OnLeave", function() if GameTooltip then GameTooltip:Hide() end end)
        -- the grip on the right edge
        local grip = CreateFrame("Button", nil, h)
        grip:SetPoint("TOPRIGHT", 4, 0)
        grip:SetPoint("BOTTOMRIGHT", 4, 0)
        grip:SetWidth(8)
        grip:SetFrameLevel((h:GetFrameLevel() or 1) + 2)
        local line = grip:CreateTexture(nil, "OVERLAY")
        line:SetPoint("TOP", 0, -3)
        line:SetPoint("BOTTOM", 0, 3)
        line:SetWidth(1)
        line:SetColorTexture(1, 1, 1, 0.25)
        grip:SetScript("OnEnter", function() line:SetColorTexture(1, 0.82, 0, 0.9) end)
        grip:SetScript("OnLeave", function() if not grip.drag then line:SetColorTexture(1, 1, 1, 0.25) end end)
        grip:SetScript("OnMouseDown", function(self)
            local scale = (self.GetEffectiveScale and self:GetEffectiveScale()) or 1
            self.drag = { x = (GetCursorPosition()) / scale, w = c.cur or colWidth(c), scale = scale }
            self:SetScript("OnUpdate", function(g)
                local d = g.drag
                if not d then return end
                local others = 0
                for _, o in ipairs(ROSTER_COLUMNS) do if o ~= c then others = others + (o.cur or o.width) + 2 end end
                local room = ((mem.GetWidth and mem:GetWidth()) or 660) - others - 10
                local nw = math.floor(d.w + (GetCursorPosition()) / d.scale - d.x + 0.5)
                nw = math.max(ROSTER_MIN_COL, math.min(nw, math.max(ROSTER_MIN_COL, room)))
                if nw ~= c.cur then
                    ns.settings.rosterWidths = ns.settings.rosterWidths or {}
                    ns.settings.rosterWidths[c.key] = nw
                    mem.layout()
                end
            end)
        end)
        grip:SetScript("OnMouseUp", function(self)
            self.drag = nil
            self:SetScript("OnUpdate", nil)
            line:SetColorTexture(1, 1, 1, 0.25)
        end)
        h.grip = grip
        mem.cols[i] = h
    end
    mem.rows = {}
    for i = 1, ROSTER_ROWS do
        local row = CreateFrame("Button", nil, mem)
        row:SetPoint("TOPLEFT", 4, -24 - (i - 1) * ROW_HEIGHT)
        row:RegisterForClicks("LeftButtonUp", "RightButtonUp")
        if i % 2 == 0 then
            local bg = row:CreateTexture(nil, "BACKGROUND")
            bg:SetAllPoints()
            bg:SetColorTexture(1, 1, 1, 0.03)
        end
        row:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
        row.cells = {}
        for _, c in ipairs(ROSTER_COLUMNS) do
            local fs = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            fs:SetJustifyH(c.align or "LEFT")
            fs:SetWordWrap(false)
            row.cells[c.key] = fs
        end
        row:SetScript("OnEnter", function(self) if self.member then UI:ShowMemberTooltip(self, self.member) end end)
        row:SetScript("OnLeave", function() if GameTooltip then GameTooltip:Hide() end end)
        row:SetScript("OnClick", function(self, button)
            if not self.member then return end
            if self.member.isMe then
                -- your own row: edit your note (only you can set yours)
                StaticPopup_Show("FELLOWSHIP_MEMBER_NOTE")
            elseif button == "RightButton" then
                UI:OpenMemberMenu(self, self.member)
            end
        end)
        row:Hide()
        mem.rows[i] = row
    end
    mem.layout()
    mem.offset = 0
    mem:EnableMouseWheel(true)
    mem:SetScript("OnMouseWheel", function(_, delta)
        mem.offset = math.max(0, mem.offset - delta * 3)
        UI:Refresh()
    end)

    mem.count = mem:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    mem.count:SetPoint("BOTTOMLEFT", 8, 36)
    mem.showOffline = CreateFrame("CheckButton", nil, mem, "UICheckButtonTemplate")
    mem.showOffline:SetSize(22, 22)
    mem.showOffline:SetPoint("BOTTOMRIGHT", -120, 30)
    mem.showOffline:SetScript("OnClick", function(self)
        ns.settings.showOffline = self:GetChecked() and true or false
        mem.offset = 0
        UI:Refresh()
    end)
    mem.showOfflineLabel = mem:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    mem.showOfflineLabel:SetPoint("LEFT", mem.showOffline, "RIGHT", 2, 0)
    mem.showOfflineLabel:SetText("Show offline members")

    mem.input = makeInput(mem, 64, function(text) ns.Sync:Invite(text) end)
    setPlaceholder(mem.input, "Invite by full name, like \"Valtri Brinkforge\"...")
    mem.input:SetPoint("BOTTOMLEFT", 10, 4)
    mem.input:SetWidth(220)
    mem.invite = makeButton(mem, "Invite", 80, function()
        ns.Sync:Invite(mem.input:GetText())
        mem.input:SetText("")
    end)
    mem.invite:SetPoint("LEFT", mem.input, "RIGHT", 6, 0)
    mem.leave = makeButton(mem, "Leave", 80, function() StaticPopup_Show("FELLOWSHIP_LEAVE") end)
    mem.leave:SetPoint("BOTTOMRIGHT", -4, 4)
    panels.members = mem

    -- Wishlist: my list (editable) and everyone's, grouped by item
    local wl = panel()
    wl.view = "mine"
    wl.subTabs = {}
    for i, t in ipairs({ { "mine", "My Wishlist" }, { "all", "Fellowship Wishes" } }) do
        local b = makeToggle(wl, t[2], 120, function()
            wl.view = t[1]
            wl.offset = 0
            UI:Refresh()
        end)
        b:SetPoint("TOPLEFT", 4 + (i - 1) * 122, -4)
        wl.subTabs[t[1]] = b
    end
    wl.count = wl:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    wl.count:SetPoint("TOPRIGHT", -30, -8)
    wl.help = makeHelp(wl, "Wishlist", {
        "Type part of a name in the box at the bottom, like \"ore\", and pick from the list.",
        "Or shift-click any item while this page is open, or drop an item on the slot.",
        "Right-click a row to make it one-time or always wanted, set an amount or a note, or remove it.",
        "Friends see your wishes in item tooltips, and get pinged when they loot what you want.",
    })
    wl.help:SetPoint("TOPRIGHT", -6, -5)
    wl.cols = {}
    for i = 1, 4 do
        local fs = wl:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        fs:SetJustifyH("LEFT")
        wl.cols[i] = fs
    end
    wl.rows = {}
    for i = 1, WISH_ROWS do
        local row = CreateFrame("Button", nil, wl)
        row:SetPoint("TOPLEFT", 4, -46 - (i - 1) * WISH_ROW_H)
        row:SetPoint("RIGHT", wl, "RIGHT", -4, 0)
        row:SetHeight(WISH_ROW_H)
        row:RegisterForClicks("LeftButtonUp", "RightButtonUp")
        if i % 2 == 0 then
            local bg = row:CreateTexture(nil, "BACKGROUND")
            bg:SetAllPoints()
            bg:SetColorTexture(1, 1, 1, 0.03)
        end
        row:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
        row.icon = row:CreateTexture(nil, "ARTWORK")
        row.icon:SetSize(WISH_ROW_H - 2, WISH_ROW_H - 2)
        row.icon:SetPoint("LEFT", 2, 0)
        row.cells = {}
        for c = 1, 4 do
            local fs = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            fs:SetJustifyH("LEFT")
            fs:SetWordWrap(false)
            row.cells[c] = fs
        end
        row:SetScript("OnEnter", function(self)
            if not self.wish or not GameTooltip then return end
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            GameTooltip:SetHyperlink("item:" .. self.wish.id)
            if self.wish.note then GameTooltip:AddLine("Note: " .. ns.Escape(self.wish.note), 1, 0.82, 0, true) end
            GameTooltip:Show()
        end)
        row:SetScript("OnLeave", function() if GameTooltip then GameTooltip:Hide() end end)
        row:SetScript("OnReceiveDrag", function() if wl.dropItem then wl.dropItem() end end)
        row:SetScript("OnClick", function(self, button)
            if wl.dropItem and wl.dropItem() then return end
            if not self.wish then return end
            if button == "RightButton" and self.mine then
                UI:OpenWishMenu(self, self.wish)
            elseif IsShiftKeyDown() then
                local insert = (ChatFrameUtil and ChatFrameUtil.InsertLink) or ChatEdit_InsertLink
                if insert then insert(ns.Wishlist.Link(self.wish)) end
            end
        end)
        row:Hide()
        wl.rows[i] = row
    end
    wl.offset = 0
    wl:EnableMouseWheel(true)
    wl:SetScript("OnMouseWheel", function(_, delta)
        wl.offset = math.max(0, wl.offset - delta * 3)
        UI:Refresh()
    end)
    wl.empty = wl:CreateFontString(nil, "OVERLAY", "GameFontDisable")
    wl.empty:SetPoint("CENTER", 0, 0)
    wl.empty:SetWidth(520)
    local function addFromBox()
        local text = wl.input:GetText()
        -- typed a name: take the top suggestion
        local top = wl.suggest and wl.suggest:IsShown() and wl.suggest.results and wl.suggest.results[1]
        if top and not text:find("|H", 1, true) then
            wl.input:SetText("")
            wl.suggest:Hide()
            ns.Wishlist:AddAndSay(top.id)
            return
        end
        wl.input:SetText("")
        if ns.Trim(text) ~= "" then
            local item, want, note = ns.Wishlist.ParseCommand(text)
            ns.Wishlist:AddAndSay(item, want, note)
        end
    end
    wl.input = makeInput(wl, 255, function() end)
    wl.input:SetScript("OnEnterPressed", function(self) addFromBox(); self:ClearFocus() end)
    wl.input:SetPoint("BOTTOMLEFT", 40, 4)
    wl.input:SetWidth(250)
    -- drag an item from your bags onto the box (or the Add button)
    local function dropItem()
        if not GetCursorInfo then return end
        local kind, _, link = GetCursorInfo() -- (not "GetCursorInfo and GetCursorInfo()": that keeps one value)
        if kind == "item" and link then
            if ClearCursor then ClearCursor() end
            ns.Wishlist:AddAndSay(link)
            return true
        end
    end
    wl.dropItem = dropItem
    -- suggestions while typing: "ore" -> Copper Ore, Iron Ore...
    local SUGGEST_ROWS = 10
    local sug = CreateFrame("Frame", nil, wl, BackdropTemplateMixin and "BackdropTemplate" or nil)
    sug:SetPoint("BOTTOMLEFT", wl.input, "TOPLEFT", -6, 2)
    sug:SetSize(320, SUGGEST_ROWS * 18 + 28)
    sug:SetFrameStrata("DIALOG")
    local sbg = sug:CreateTexture(nil, "BACKGROUND")
    sbg:SetAllPoints()
    sbg:SetColorTexture(0.05, 0.05, 0.05, 0.95)
    sug.rows = {}
    for i = 1, SUGGEST_ROWS do
        local b = CreateFrame("Button", nil, sug)
        b:SetSize(310, 18)
        b:SetPoint("BOTTOMLEFT", 5, 22 + (i - 1) * 18) -- best match nearest the box
        b:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
        b.icon = b:CreateTexture(nil, "ARTWORK")
        b.icon:SetSize(16, 16)
        b.icon:SetPoint("LEFT", 2, 0)
        b.text = b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        b.text:SetPoint("LEFT", 22, 0)
        b.text:SetPoint("RIGHT", -4, 0)
        b.text:SetJustifyH("LEFT")
        b.text:SetWordWrap(false)
        b:SetScript("OnClick", function(self)
            if not self.hit then return end
            wl.input:SetText("")
            sug:Hide()
            ns.Wishlist:AddAndSay(self.hit.id)
        end)
        b:SetScript("OnEnter", function(self)
            if not self.hit or not GameTooltip then return end
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            GameTooltip:SetHyperlink("item:" .. self.hit.id)
            GameTooltip:Show()
        end)
        b:SetScript("OnLeave", function() if GameTooltip then GameTooltip:Hide() end end)
        sug.rows[i] = b
    end
    sug.footer = sug:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    sug.footer:SetPoint("BOTTOMLEFT", 8, 5)
    sug.footer:SetPoint("BOTTOMRIGHT", -8, 5)
    sug.footer:SetJustifyH("LEFT")
    sug:Hide()
    wl.suggest = sug
    wl.input:SetScript("OnTextChanged", function(self, userInput)
        UI:UpdateSuggestions(self:GetText())
    end)
    wl.input:SetScript("OnEscapePressed", function(self) sug:Hide(); self:ClearFocus() end)
    wl.input:SetScript("OnReceiveDrag", dropItem)
    wl.input:SetScript("OnMouseDown", dropItem)
    -- an empty item slot to drop items on, and the whole tab accepts a dropped item too
    wl.slot = CreateFrame("Button", nil, wl)
    wl.slot:SetSize(26, 26)
    wl.slot:SetPoint("BOTTOMLEFT", 6, 2)
    wl.slot.tex = wl.slot:CreateTexture(nil, "ARTWORK")
    wl.slot.tex:SetAllPoints()
    wl.slot.tex:SetTexture("Interface\\PaperDoll\\UI-Backpack-EmptySlot")
    wl.slot:SetHighlightTexture("Interface\\Buttons\\ButtonHilight-Square", "ADD")
    wl.slot:RegisterForClicks("LeftButtonUp", "RightButtonUp")
    wl.slot:SetScript("OnReceiveDrag", dropItem)
    wl.slot:SetScript("OnClick", dropItem)
    wl.slot:SetScript("OnEnter", function(self)
        if not GameTooltip then return end
        GameTooltip:SetOwner(self, "ANCHOR_TOP")
        GameTooltip:AddLine("Drop an item here to add it")
        GameTooltip:AddLine("Or shift-click any item while this tab is open.", 1, 1, 1, true)
        GameTooltip:Show()
    end)
    wl.slot:SetScript("OnLeave", function() if GameTooltip then GameTooltip:Hide() end end)
    wl:EnableMouse(true)
    wl:SetScript("OnReceiveDrag", dropItem)
    wl:SetScript("OnMouseDown", dropItem)
    wl.add = makeButton(wl, "Add", 70, function() if not dropItem() then addFromBox() end end)
    wl.add:SetScript("OnReceiveDrag", dropItem)
    wl.add:SetPoint("LEFT", wl.input, "RIGHT", 6, 0)
    setPlaceholder(wl.input, "Search items to add, like \"ore\"...")
    panels.wishlist = wl

    panels.calendar = UI:BuildCalendar(panel(), makeButton, makeInput)
    panels.options = UI:BuildOptions(panel())

    -- No fellowship yet: a "Create Fellowship" screen
    local none = panel()
    none.heading = none:CreateFontString(nil, "OVERLAY", "GameFontNormalHuge")
    none.heading:SetPoint("TOP", 0, -30)
    none.heading:SetText("Create Fellowship")
    none.text = none:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    none.text:SetPoint("TOP", none.heading, "BOTTOM", 0, -14)
    none.text:SetWidth(460)
    none.text:SetText("You're not in a fellowship yet. Name your fellowship and click Create, "
        .. "then invite friends by right-clicking them or with /fship invite <first> <last>.")
    none.label = none:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    none.label:SetText("Fellowship name")
    local function create()
        local name = ns.Trim(none.input:GetText())
        if name == "" then return end
        ns.Sync:Create(name)
        if ns.Store:ActiveId() then
            none.input:SetText("")
            none.input:ClearFocus()
        end
    end
    none.input = makeInput(none, 48, create)
    none.input:SetScript("OnEnterPressed", create) -- keep the text if creating fails
    none.input:SetWidth(260)
    none.input:SetPoint("TOP", none.text, "BOTTOM", -49, -50) -- centers the input + button pair
    none.label:SetPoint("BOTTOMLEFT", none.input, "TOPLEFT", -4, 6)
    none.create = makeButton(none, "Create", 90, create)
    none.create:SetPoint("LEFT", none.input, "RIGHT", 8, 0)
    none.input:SetScript("OnTextChanged", function(self)
        if ns.Trim(self:GetText()) == "" then none.create:Disable() else none.create:Enable() end
    end)
    none.create:Disable()
    -- Already a member, on another computer? Restore instead of creating a new one.
    none.restoreText = none:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    none.restoreText:SetPoint("TOP", none.input, "BOTTOM", 49, -40)
    none.restoreText:SetWidth(460)
    none.find = makeButton(none, "Find my fellowship", 160, function()
        local n = ns.Sync:FindMyFellowship(true)
        UI.lastSearch = GetTime()
        if n == 0 then
            ns.Print("Nobody to ask yet. Group up with a member, or type /fship restore <first> <last> with a member's name.")
        else
            ns.Print("Looking for your fellowship... A member needs to be online.")
        end
        UI:Refresh()
    end)
    none.find:SetPoint("TOP", none.restoreText, "BOTTOM", 0, -10)
    none.restore = makeButton(none, "Restore", 220, function()
        local offer = ns.Sync.restoreOffer
        if offer then
            if StaticPopup_Hide then StaticPopup_Hide("FELLOWSHIP_RESTORE") end
            ns.Sync:AcceptInvite(offer)
        end
    end)
    none.restore:SetPoint("TOP", none.restoreText, "BOTTOM", 0, -10)
    none.footer = none:CreateFontString(nil, "OVERLAY", "GameFontDisable")
    none.footer:SetPoint("BOTTOM", 0, 30)
    none.footer:SetWidth(460)
    none.footer:SetText("Got an invitation instead? Accept it and you'll join your friend's fellowship. Everyone keeps a copy "
        .. "of the chat and activity history, so you can catch up on anything you missed while offline.")
    panels.none = none
end

function UI:Init()
    StaticPopupDialogs["FELLOWSHIP_INVITE"] = {
        text = "%s has invited you to the Fellowship [%s]",
        button1 = YES or "Yes",
        button2 = NO or "No",
        OnAccept = function(_, data) ns.Sync:AcceptInvite(data) end,
        OnCancel = function(_, data, reason)
            if reason ~= "override" then ns.Sync:DeclineInvite(data, reason) end
        end,
        timeout = 120,
        whileDead = true,
        hideOnEscape = true,
    }
    StaticPopupDialogs["FELLOWSHIP_RESTORE"] = {
        text = "You're a member of the Fellowship [%s], but it isn't on this computer yet (%s noticed). Restore it and catch up on history?",
        button1 = "Restore",
        button2 = NO or "No",
        OnAccept = function(_, data) UI.inviteShown = nil; ns.Sync:AcceptInvite(data) end,
        OnCancel = function(_, data, reason)
            UI.inviteShown = nil
            if reason == "clicked" then ns.Sync:DeclineInvite(data, reason) end
        end,
        timeout = 0,
        whileDead = true,
        hideOnEscape = false, -- closing bags or the map with Escape at login used to throw it away
    }
    StaticPopupDialogs["FELLOWSHIP_ADMIN_OFFER"] = {
        text = "%s wants to make you the Admin of the Fellowship [%s]. Do you accept?",
        button1 = YES or "Yes",
        button2 = NO or "No",
        OnAccept = function(_, data) ns.Sync:AnswerAdminOffer(data, true) end,
        OnCancel = function(_, data, reason)
            if reason == "clicked" then ns.Sync:AnswerAdminOffer(data, false) end
        end,
        timeout = 0,
        whileDead = true,
        hideOnEscape = false,
    }
    StaticPopupDialogs["FELLOWSHIP_REMOVE"] = {
        text = "Remove %s from the fellowship? This includes all of their characters.",
        button1 = YES or "Yes",
        button2 = NO or "No",
        OnAccept = function(_, data) ns.Sync:Remove(data) end,
        timeout = 0,
        whileDead = true,
        hideOnEscape = true,
    }
    StaticPopupDialogs["FELLOWSHIP_LEAVE"] = {
        text = "Leave your fellowship? Your copy of its history will be deleted.",
        button1 = YES or "Yes",
        button2 = NO or "No",
        OnAccept = function() ns.Sync:Leave() end,
        timeout = 0,
        whileDead = true,
        hideOnEscape = true,
    }
    -- Shift-clicking an item, spell or achievement while typing in the Fellowship window links it there.
    local function insertLink(link)
        local eb = panels.chat and panels.chat.input
        if type(link) == "string" and eb and eb.HasFocus and eb:HasFocus() then eb:Insert(link) end
    end
    -- Wishlist tab open: shift-clicking an item (bags, chat links, loot, vendors) adds it, instead of
    -- splitting the stack. Typing in a chat box still gets the link as usual.
    local suppressSplit = 0
    local function onModifiedItemClick(link)
        local wl = panels.wishlist
        if type(link) ~= "string" or not link:find("item:", 1, true) then return end
        if not (wl and wl:IsShown() and frame and frame:IsShown()) then return end
        if IsModifiedClick and not IsModifiedClick("CHATLINK") then return end
        local active = (ChatFrameUtil and ChatFrameUtil.GetActiveWindow and ChatFrameUtil.GetActiveWindow())
            or (ChatEdit_GetActiveWindow and ChatEdit_GetActiveWindow())
        local focused = wl.input.HasFocus and wl.input:HasFocus()
        if active and not focused then return end
        suppressSplit = GetTime() + 0.5
        ns.Wishlist:AddAndSay(link)
        -- the bag opens the stack splitter after this; close it
        C_Timer.After(0, function()
            if StackSplitFrame and StackSplitFrame.IsShown and StackSplitFrame:IsShown() then StackSplitFrame:Hide() end
        end)
    end
    if hooksecurefunc then
        if ChatFrameUtil and ChatFrameUtil.InsertLink then
            hooksecurefunc(ChatFrameUtil, "InsertLink", insertLink)
        elseif ChatEdit_InsertLink then
            hooksecurefunc("ChatEdit_InsertLink", insertLink)
        end
        if HandleModifiedItemClick then hooksecurefunc("HandleModifiedItemClick", onModifiedItemClick) end
        if StackSplitFrame and StackSplitFrame.OpenStackSplitFrame then
            hooksecurefunc(StackSplitFrame, "OpenStackSplitFrame", function(self)
                if GetTime() < suppressSplit then self:Hide() end
            end)
        elseif OpenStackSplitFrame then
            hooksecurefunc("OpenStackSplitFrame", function()
                if GetTime() < suppressSplit and StackSplitFrame then StackSplitFrame:Hide() end
            end)
        end
    end
    StaticPopupDialogs["FELLOWSHIP_WISH_AMOUNT"] = {
        text = "How many %s do you want? Friends see your count and when you're stocked. (0 = no amount)",
        button1 = ACCEPT or "Accept",
        button2 = CANCEL or "Cancel",
        hasEditBox = true,
        OnShow = function(self, data)
            local eb = self.editBox or self.EditBox
            local e = ns.Wishlist:Find(data)
            if eb then eb:SetText(e and e.want and e.want > 0 and tostring(e.want) or "") end
        end,
        OnAccept = function(self, data)
            local eb = self.editBox or self.EditBox
            if eb then ns.Wishlist:SetWant(data, eb:GetText()) end
        end,
        EditBoxOnEnterPressed = function(self)
            local parent = self:GetParent()
            ns.Wishlist:SetWant(parent.data, self:GetText())
            parent:Hide()
        end,
        timeout = 0,
        whileDead = true,
        hideOnEscape = true,
    }
    StaticPopupDialogs["FELLOWSHIP_MEMBER_NOTE"] = {
        text = "Your note, shown to your fellowship in the Members tab (leave empty to clear):",
        button1 = ACCEPT or "Accept",
        button2 = CANCEL or "Cancel",
        hasEditBox = true,
        maxLetters = ns.Notes.MAX_LEN,
        OnShow = function(self)
            local eb = self.editBox or self.EditBox
            if eb then eb:SetText(ns.Notes:Mine()); eb:HighlightText() end
        end,
        OnAccept = function(self)
            local eb = self.editBox or self.EditBox
            if eb then ns.Notes:Set(eb:GetText()) end
        end,
        EditBoxOnEnterPressed = function(self)
            ns.Notes:Set(self:GetText())
            self:GetParent():Hide()
        end,
        EditBoxOnEscapePressed = function(self) self:GetParent():Hide() end,
        timeout = 0,
        whileDead = true,
        hideOnEscape = true,
    }
    StaticPopupDialogs["FELLOWSHIP_WISH_NOTE"] = {
        text = "Note for %s (friends see it on your wishlist):",
        button1 = ACCEPT or "Accept",
        button2 = CANCEL or "Cancel",
        hasEditBox = true,
        maxLetters = ns.Wishlist.MAX_NOTE,
        OnShow = function(self, data)
            local eb = self.editBox or self.EditBox
            local e = ns.Wishlist:Find(data)
            if eb then eb:SetText(e and e.note or "") end
        end,
        OnAccept = function(self, data)
            local eb = self.editBox or self.EditBox
            if eb then ns.Wishlist:SetNote(data, eb:GetText()) end
        end,
        EditBoxOnEnterPressed = function(self)
            local parent = self:GetParent()
            ns.Wishlist:SetNote(parent.data, self:GetText())
            parent:Hide()
        end,
        timeout = 0,
        whileDead = true,
        hideOnEscape = true,
    }
    local function queue() UI:QueueRefresh() end
    ns.Listen("WISHLIST_CHANGED", queue)
    -- bags changed: keep the "I have" column of Fellowship Wishes up to date
    ns.On("BAG_UPDATE_DELAYED", function()
        if activeTab == "wishlist" and panels.wishlist and panels.wishlist.view == "all" and UI:IsShown() then queue() end
    end)
    ns.Listen("CALENDAR_CHANGED", queue)
    ns.Listen("NOTES_CHANGED", queue)
    ns.Listen("PROFESSIONS_CHANGED", queue)
    ns.Listen("EVENTS_ADDED", queue)
    ns.Listen("PRESENCE", queue)
    ns.Listen("FELLOWSHIP_CHANGED", queue)
end

function UI:ShowInvite(data)
    if data.restore then
        UI.inviteShown = GetTime()
        local shown = StaticPopup_Show("FELLOWSHIP_RESTORE", ns.Escape(data.name), ns.ColorName(data.from), data)
        if shown == false then UI.inviteShown = nil end
        ns.Print("You're a member of the Fellowship [" .. ns.Escape(data.name) .. "], but this computer doesn't have it yet. "
            .. "Click Restore to rejoin and catch up.")
        return
    end
    StaticPopup_Show("FELLOWSHIP_INVITE", ns.ColorName(data.from), ns.Escape(data.name), data)
    if PlaySound and SOUNDKIT and SOUNDKIT.IG_PLAYER_INVITE then PlaySound(SOUNDKIT.IG_PLAYER_INVITE) end
    ns.Print(ns.ColorName(data.from) .. " has invited you to the Fellowship [" .. ns.Escape(data.name) .. "].")
end

function UI:ShowAdminOffer(data)
    StaticPopup_Show("FELLOWSHIP_ADMIN_OFFER", ns.ColorName(data.from), ns.Escape(data.name), data)
    if PlaySound and SOUNDKIT and SOUNDKIT.IG_PLAYER_INVITE then PlaySound(SOUNDKIT.IG_PLAYER_INVITE) end
    ns.Print(ns.ColorName(data.from) .. " wants to make you the Admin of [" .. ns.Escape(data.name) .. "].")
end

function UI:IsShown()
    return frame ~= nil and frame:IsShown()
end

---------------------------------------------------------------------------
-- Settings window
---------------------------------------------------------------------------
UI.settingsChecks = {}

UI.SETTINGS_ROWS = {
    { "Chat messages (in your chat tabs)", nil, "echoChat" },
    { "Achievements", "shareAchievements", "showAchievements" },
    { "Level ups", "shareLevels", "showLevels" },
    { "New mounts, pets and toys", "shareCollections", "showCollections" },
    { "Loot (Rare or better)", "shareLoot", "showLoot" },
    { "Dungeon and raid completions", "shareInstances", "showInstances" },
    { "Deaths", "shareDeaths", "showDeaths" },
    { "Rare mobs spotted", "shareRares", "showRares" },
    { "Online / offline notices", nil, "showPresence" },
    { "Full names in chat (first and last)", nil, "fullNames" },
    { "Sound and alert when someone @mentions you", nil, "mentionAlert" },
    { "Zone and level (Members tab)", "shareLocation", nil },
}

local QUALITY = {
    { 3, "Rare", "ff0070dd" },
    { 4, "Epic", "ffa335ee" },
    { 5, "Legendary", "ffff8000" },
}

local function qualityLabel()
    local q = ns.settings.lootMinQuality or 4
    for _, entry in ipairs(QUALITY) do
        if entry[1] == q then return "|c" .. entry[3] .. entry[2] .. "|r and better" end
    end
    return "Epic and better"
end

-- The Options page in the window's sidebar: announcements on the left, general options on the right.
function UI:BuildOptions(f)
    local function label(text, x, y, font)
        local fs = f:CreateFontString(nil, "OVERLAY", font or "GameFontHighlightSmall")
        fs:SetPoint("TOPLEFT", x, y)
        fs:SetText(text)
        return fs
    end

    local SHARE_X, SHOW_X = 292, 362
    label("|cffffd100Announcements|r", 8, -4, "GameFontNormal")
    label("Share mine", SHARE_X - 8, -6)
    label("Show others'", SHOW_X - 12, -6)

    local function check(key, x, y)
        local cb = CreateFrame("CheckButton", nil, f, "UICheckButtonTemplate")
        cb:SetSize(24, 24)
        cb:SetPoint("TOPLEFT", x, y + 5)
        cb:SetScript("OnClick", function(self)
            ns.settings[key] = self:GetChecked() and true or false
            UI:QueueRefresh()
        end)
        UI.settingsChecks[key] = cb
        return cb
    end

    local y = -28
    for _, row in ipairs(UI.SETTINGS_ROWS) do
        label(row[1], 12, y)
        if row[2] then check(row[2], SHARE_X + 14, y) end
        if row[3] then check(row[3], SHOW_X + 14, y) end
        y = y - 25
    end

    -- right column
    local RX = 450
    label("|cffffd100General|r", RX, -4, "GameFontNormal")
    label("Loot to show:", RX, -30)
    f.quality = makeButton(f, qualityLabel(), 170, function(self)
        local q = ns.settings.lootMinQuality or 4
        q = q + 1
        if q > 5 then q = 3 end
        ns.settings.lootMinQuality = q
        self:SetText(qualityLabel())
        UI:QueueRefresh()
    end)
    f.quality:SetPoint("TOPLEFT", RX, -46)

    label("Chat text color:", RX, -84)
    f.color = makeInput(f, 7, function(text) ns.HandleSlash("color " .. text); UI:RefreshSettings() end)
    f.color:SetPoint("TOPLEFT", RX + 6, -100)
    f.color:SetWidth(80)
    f.colorReset = makeButton(f, "Reset", 60, function() ns.HandleSlash("color reset"); UI:RefreshSettings() end)
    f.colorReset:SetPoint("LEFT", f.color, "RIGHT", 8, 0)
    f.colorPreview = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    f.colorPreview:SetPoint("TOPLEFT", RX, -128)

    f.minimap = CreateFrame("CheckButton", nil, f, "UICheckButtonTemplate")
    f.minimap:SetSize(24, 24)
    f.minimap:SetPoint("TOPLEFT", RX - 4, -152)
    f.minimap:SetScript("OnClick", function(self) ns.MinimapButton:SetShown(self:GetChecked() and true or false) end)
    label("Show minimap button", RX + 24, -157)

    label("Main character:", RX, -190)

    -- which of your characters shows as your main: a drop-down of all of them
    f.main = makeButton(f, "", 190, function(self)
        local fid = ns.Store:ActiveId()
        if not fid or not ns.ContextMenu then return end
        local chars = UI.MainChoices(fid)
        local cur = ns.Store:Roster(fid)[ns.meKey]
        ns.ContextMenu(self, function(_, root)
            root:CreateTitle("Your main character")
            for _, c in ipairs(chars) do
                local chosen = cur and ns.Key(c) == ns.Key(cur.main)
                root:CreateButton((chosen and "|cff33ff99" or "") .. ns.Short(c) .. (chosen and " (main)|r" or ""), function()
                    ns.Notes:SetMain(c)
                    UI:RefreshSettings()
                end)
            end
        end)
    end)
    f.main:SetPoint("TOPLEFT", RX, -206)

    local tip = label("|cff808080\"Share mine\" controls what your friends see from you; \"Show others'\" "
        .. "controls what you see.\n\nTo pick which chat tabs show Fellowship, right-click a chat tab and tick "
        .. "\"Show Fellowship\" (or type /fship tab in that tab).|r", RX, -244)
    tip:SetWidth(190)
    tip:SetJustifyH("LEFT")
    return f
end

-- Your characters for the main drop-down: every one on your account in the fellowship, sorted,
-- always including the one you're on.
function UI.MainChoices(fid)
    local out, seen = {}, {}
    for _, c in ipairs(ns.Notes.MyChars(fid)) do
        if not seen[ns.Key(c)] then seen[ns.Key(c)] = true; out[#out + 1] = c end
    end
    if not seen[ns.meKey] then out[#out + 1] = ns.me end
    table.sort(out, function(a, b) return a:lower() < b:lower() end)
    return out
end

function UI:RefreshSettings()
    local f = panels.options
    if not f then return end
    for key, cb in pairs(self.settingsChecks) do cb:SetChecked(ns.settings[key] and true or false) end
    f.quality:SetText(qualityLabel())
    f.minimap:SetChecked(ns.settings.minimapShow ~= false)
    f.color:SetText(ns.TextColor())
    f.colorPreview:SetText("|cff" .. ns.TextColor() .. "Hello, fellowship!|r")
    local fid = ns.Store:ActiveId()
    local me = fid and ns.Store:Roster(fid)[ns.meKey]
    f.main:SetText((me and ns.Short(me.main) or "-") .. "  |cffffd100v|r")
    if me then f.main:Enable() else f.main:Disable() end
end

-- Gear button, /fship settings and the minimap menu open the window on Options;
-- doing it again while Options is showing goes back to the page you were on.
local beforeOptions
function UI:ToggleSettings()
    self:Build()
    if frame:IsShown() and activeTab == "options" then
        self:SelectTab(beforeOptions or "chat")
    else
        if activeTab ~= "options" then beforeOptions = activeTab end
        self:Show("options")
    end
end

function UI:Toggle()
    self:Build()
    if frame:IsShown() then frame:Hide() else frame:Show() end
end

function UI.WishlistPanelForTest() return panels.wishlist end
function UI.ActiveTabForTest() return activeTab end
function UI.NonePanelForTest() return panels.none end
function UI.OptionsPanelForTest() return panels.options end

function UI:UpdateSuggestions(text)
    local wl = panels.wishlist
    local sug = wl and wl.suggest
    if not sug then return end
    text = tostring(text or "")
    if text:find("|H", 1, true) or #ns.Trim(text) < 2 then sug:Hide(); return end
    local results, total = ns.ItemSearch:Search(text, #sug.rows)
    sug.results = results
    local progress = ns.ItemSearch:Progress()
    if #results == 0 then
        sug.footer:SetText(progress and ("No match yet. Still learning items (" .. progress .. "%).")
            or "No items match. Shift-click the item instead.")
    else
        local more = (total or 0) > #results and (#results .. " of " .. total .. " matches. ") or ""
        sug.footer:SetText(more .. "Click one to add it, or press Enter for the top one."
            .. (progress and (" Learning items " .. progress .. "%.") or ""))
    end
    local GetColor = function(q)
        local c = q and ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[q]
        return (c and c.hex) or "|cffffffff"
    end
    for i, b in ipairs(sug.rows) do
        local h = results[i]
        b.hit = h
        if h then
            local fn = (C_Item and C_Item.GetItemIconByID) or GetItemIcon
            b.icon:SetTexture((fn and fn(h.id)) or "Interface\\Icons\\INV_Misc_QuestionMark")
            b.text:SetText(GetColor(h.quality) .. ns.Escape(h.name) .. "|r")
            b:Show()
        else
            b:Hide()
        end
    end
    sug:Show()
end

function UI:Show(tab)
    self:Build()
    if tab then activeTab = tab end
    if frame:IsShown() then self:Refresh() else frame:Show() end
end

function UI:SelectTab(tab)
    activeTab = tab
    self:Refresh()
end

function UI:QueueRefresh()
    if refreshQueued or not self:IsShown() then return end
    refreshQueued = true
    C_Timer.After(0.2, function()
        refreshQueued = false
        UI:Refresh()
    end)
end

local function renderFeed(log, fid, filter)
    log:Clear()
    local events = ns.Store:Sorted(fid)
    local shown = {}
    for _, e in ipairs(events) do
        if filter(e) then shown[#shown + 1] = e end
    end
    local first = math.max(1, #shown - MAX_LINES + 1)
    local divided = false
    for i = first, #shown do
        local e = shown[i]
        if not divided and ns.Store:IsUnread(fid, e) then
            log:AddMessage(NEW_DIVIDER)
            divided = true
        end
        local text = ns.FormatEvent(e)
        if text then log:AddMessage(TIME_COLOR .. ns.TimeStamp(e.t) .. "|r  " .. text) end
    end
    if #shown == 0 then
        log:AddMessage(TIME_COLOR .. "Nothing here yet.|r")
    end
    log:ScrollToBottom()
end

local function renderSidebar(p, fid)
    local list, onlineCount = ns.Sync:MemberList(fid)
    p.membersHeader:SetText(string.format("Members  |cff808080%d/%d|r", onlineCount, #list))
    local lines = {}
    for _, m in ipairs(list) do
        local name
        if m.online then
            name = ns.ColorName(m.name)
            if ns.Key(m.name) ~= ns.Key(m.main) then name = name .. " |cff808080(" .. ns.Short(m.main) .. ")|r" end
        else
            name = "|cff6e6e6e" .. ns.Short(m.main) .. "|r"
        end
        if m.role == "admin" then
            name = name .. " |cffffd100*|r"
        end
        lines[#lines + 1] = name
    end
    p.members:SetText(table.concat(lines, "\n"))
end

-- Deaths of every character on a member's account added up (nil if none are known)
function UI.MemberDeaths(m, fid)
    local total
    for _, n in ipairs(m.chars or { m.name }) do
        local d = ns.Professions:Deaths(n, fid)
        if d then total = (total or 0) + d end
    end
    return total
end

-- Deaths of the character a row shows: the one they're on, or their main when offline.
function UI.RowDeaths(m, fid)
    return ns.Professions:Deaths(m.online and m.name or m.main, fid)
end

local function sortRoster(list)
    local key, rev = rosterSort.key, rosterSort.reverse
    local function value(m)
        if key == "name" then return ns.Short(m.name):lower()
        elseif key == "level" then return m.level or -1
        elseif key == "zone" then return (m.online and m.zone or "~"):lower()
        elseif key == "rank" then return RANK_ORDER[m.role] or 9
        elseif key == "seen" then return m.online and math.huge or (m.seen or 0)
        elseif key == "note" then return (ns.Notes:ForChars(m.chars) or "~"):lower()
        elseif key == "deaths" then return -(UI.RowDeaths(m) or -1)
        elseif key == "profs" then
            local p = ns.Professions:For(m.name)[1]
            return p and -p.level or 1 end
        return ""
    end
    if key == "default" then return list end -- MemberList order: online first, then by name
    table.sort(list, function(a, b)
        local va, vb = value(a), value(b)
        if va == vb then return ns.Short(a.name):lower() < ns.Short(b.name):lower() end
        if key == "level" or key == "seen" then va, vb = -va, -vb end -- highest / most recent first
        if rev then return va > vb end
        return va < vb
    end)
    return list
end

local function renderMembers(p, fid)
    local all, onlineCount = ns.Sync:MemberList(fid)
    local showOffline = ns.settings.showOffline ~= false
    p.showOffline:SetChecked(showOffline)
    p.count:SetText(string.format("%d of %d members online", onlineCount, #all))
    local list = {}
    for _, m in ipairs(all) do
        if showOffline or m.online then list[#list + 1] = m end
    end
    sortRoster(list)
    p.offset = math.max(0, math.min(p.offset or 0, #list - ROSTER_ROWS))
    for i, row in ipairs(p.rows) do
        local m = list[i + p.offset]
        row.member = m
        if m then
            local c = row.cells
            if m.online then
                local name = ns.ColorName(m.name)
                if ns.Key(m.name) ~= ns.Key(m.main) then name = name .. GREY .. " (" .. ns.Short(m.main) .. ")|r" end
                if m.isMe then name = name .. GREY .. " (you)|r" end
                c.name:SetText(name)
                c.level:SetText(m.level and tostring(m.level) or "")
                c.zone:SetText(m.zone and ns.Escape(m.zone) or "")
                c.seen:SetText("|cff33ff99Online|r")
            else
                c.name:SetText("|cff6e6e6e" .. ns.Short(m.main) .. "|r")
                c.level:SetText(m.level and ("|cff6e6e6e" .. m.level .. "|r") or "")
                c.zone:SetText(GREY .. "Offline|r")
                c.seen:SetText(GREY .. (m.seen and ns.Ago(m.seen) or "unknown") .. "|r")
            end
            local rank = m.roleLabel
            if m.role == "admin" then rank = "|cffffd100" .. rank .. "|r"
            elseif not m.online then rank = GREY .. rank .. "|r" end
            c.rank:SetText(rank)
            local profs = ns.Professions:For(m.name, fid)
            local primary = {}
            for _, pr in ipairs(profs) do if #primary < 2 then primary[#primary + 1] = pr end end
            c.profs:SetText((m.online and "" or GREY) .. ns.Escape(ns.Professions.Short(primary)) .. (m.online and "" or "|r"))
            local deaths = UI.RowDeaths(m, fid)
            c.deaths:SetText(deaths and ((m.online and "" or GREY) .. deaths .. (m.online and "" or "|r")) or "")
            local note = ns.Notes:ForChars(m.chars, fid)
            if note then c.note:SetText(GREY .. ns.Escape(note) .. "|r")
            elseif m.isMe then c.note:SetText("|cff5a5a5aClick to add a note|r")
            else c.note:SetText("") end
            row:Show()
        else
            row:Hide()
        end
    end
end

-- Show a picture cropped (not stretched) to fill the card.
local function setArt(tex, card)
    -- Dungeon Finder picture first, then the Encounter Journal's; SetTexture returns false
    -- when the game has no such file, so a wrong guess just falls through to the next one
    local tries = {}
    if card.art then tries[#tries + 1] = { card.art, 1, 1, 2 } end
    if card.ejArt then tries[#tries + 1] = { card.ejArt, 0.68359375, 0.7421875, 174 / 95 } end
    for _, t in ipairs(tries) do
        if tex:SetTexture(t[1]) ~= false then
            local w, h = CARD_W - 4, CARD_H - 4
            -- both pictures are less wide than a card: trim top and bottom instead of stretching
            local keep = math.min(1, t[4] / (w / h))
            local top = (1 - keep) / 2
            tex:SetTexCoord(0, t[2], top * t[3], (top + keep) * t[3])
            tex:Show()
            return
        end
    end
    tex:Hide()
end

local function renderFeats(p, fid)
    for cat, b in pairs(p.subTabs) do b:SetSelected(cat == p.category) end
    local cards, completed = ns.Feats:Cards(fid, p.category)
    p.count:SetText(string.format("%d / %d completed", completed, #cards))
    local rows = math.ceil(#cards / 2)
    p.offset = math.max(0, math.min(p.offset or 0, rows - CARD_ROWS))
    for i, f in ipairs(p.cards) do
        local c = cards[i + p.offset * 2]
        f.card = c
        if c then
            setArt(f.art, c)
            f.name:SetText(ns.Escape(c.name))
            if c.minLevel and c.maxLevel and c.maxLevel > 0 then
                f.level:SetText(c.minLevel == c.maxLevel and ("LV " .. c.minLevel)
                    or ("LV " .. c.minLevel .. "-" .. c.maxLevel))
            else
                f.level:SetText("")
            end
            if c.done then
                f.status:SetText(GREEN .. "Completed: " .. date("%b %d, %Y", c.done.t) .. "|r")
                f.check:Show()
                f.art:SetVertexColor(1, 1, 1)
                f.with:SetText(ns.Feats.JoinNames(c.done.members, true))
            else
                f.status:SetText(RED .. "Incomplete|r")
                f.check:Hide()
                f.art:SetVertexColor(0.7, 0.7, 0.7) -- not done yet: a little dimmer
                f.with:SetText("")
            end
            f:Show()
        else
            f:Hide()
        end
    end
    if #cards == 0 then
        p.empty:SetText(p.category == "raid" and "No raids to show yet." or "No dungeons to show yet.")
        p.empty:Show()
    else
        p.empty:Hide()
    end
end

function UI:ShowFeatTooltip(owner, c)
    if not GameTooltip then return end
    GameTooltip:SetOwner(owner, "ANCHOR_RIGHT")
    GameTooltip:AddLine(ns.Escape(c.name), 1, 0.82, 0)
    if c.done then
        GameTooltip:AddLine((c.category == "raid" and "Cleared " or "Completed ")
            .. date("%b %d, %Y at %H:%M", c.done.t), 0.25, 1, 0.25)
        GameTooltip:AddLine("Difficulty: " .. table.concat(c.done.difficulties, ", "), 1, 1, 1)
        if #c.done.members > 0 then
            GameTooltip:AddLine("With " .. ns.Feats.JoinNames(c.done.members, false), 0.8, 0.8, 0.8, true)
        end
    else
        GameTooltip:AddLine("Incomplete", 1, 0.2, 0.2)
        GameTooltip:AddLine((c.category == "raid" and "Clear" or "Complete")
            .. " it with a group made up only of fellowship members.", 0.6, 0.6, 0.6, true)
    end
    GameTooltip:Show()
end

function UI:ShowMemberTooltip(owner, m)
    if not GameTooltip then return end
    GameTooltip:SetOwner(owner, "ANCHOR_RIGHT")
    GameTooltip:AddLine(m.online and ns.ColorName(m.name) or ns.Short(m.main))
    GameTooltip:AddLine(m.roleLabel, 1, 0.82, 0)
    if m.online and (m.level or m.zone) then
        GameTooltip:AddLine((m.level and ("Level " .. m.level .. "  ") or "") .. (m.zone or ""), 1, 1, 1)
    elseif not m.online then
        GameTooltip:AddLine("Last online " .. (m.seen and ns.Ago(m.seen) or "unknown"), 0.6, 0.6, 0.6)
    end
    if #m.chars > 1 then
        -- every character on the account with its level (the last one we know if they're offline)
        GameTooltip:AddLine("Characters:", 1, 0.82, 0)
        local chars = {}
        for _, n in ipairs(m.chars) do chars[#chars + 1] = n end
        table.sort(chars, function(a, b)
            local la, lb = ns.Professions:Level(a) or 0, ns.Professions:Level(b) or 0
            if la ~= lb then return la > lb end
            return a < b
        end)
        for _, n in ipairs(chars) do
            local lvl = ns.Professions:Level(n)
            local here = m.online and ns.Key(n) == ns.Key(m.name)
            local label = "  " .. ns.ColorName(n) .. (ns.Key(n) == ns.Key(m.main) and " |cff808080(main)|r" or "")
                .. (here and " |cff33ff99(online)|r" or "")
            local d = ns.Professions:Deaths(n)
            local right = (lvl and ("Level " .. lvl) or "|cff808080Level ?|r")
                .. (d and ("  |cffff6060" .. d .. (d == 1 and " death" or " deaths") .. "|r") or "")
            GameTooltip:AddDoubleLine(label, right, 1, 1, 1, 1, 1, 1)
        end
        local total = UI.MemberDeaths(m)
        if total then GameTooltip:AddLine("Total deaths: " .. total, 1, 0.38, 0.38) end
    end
    local note = ns.Notes:ForChars(m.chars)
    if note then GameTooltip:AddLine("Note: " .. note, 1, 1, 1, true) end
    -- professions of every character on the account
    for _, n in ipairs(m.chars) do
        local profs = ns.Professions:For(n)
        if #profs > 0 then
            if #m.chars > 1 then GameTooltip:AddLine(ns.Short(n) .. ":", 1, 0.82, 0) end
            for _, pr in ipairs(profs) do
                GameTooltip:AddDoubleLine("  " .. pr.name, pr.level .. " / " .. pr.max, 0.9, 0.9, 0.9, 1, 1, 1)
            end
        end
    end
    local deaths = #m.chars <= 1 and UI.MemberDeaths(m) -- alts: per character and total above
    if deaths then GameTooltip:AddLine("Deaths: " .. deaths, 0.8, 0.8, 0.8, true) end
    GameTooltip:AddLine("Member since " .. date("%b %d, %Y", m.since), 0.8, 0.8, 0.8)
    GameTooltip:AddLine(m.achievements .. " achievement" .. (m.achievements == 1 and "" or "s") .. " shared", 0.8, 0.8, 0.8)
    if m.isMe then GameTooltip:AddLine("Click to " .. (note and "change" or "add") .. " your note", 0.5, 0.5, 0.5)
    else GameTooltip:AddLine("Right-click for options", 0.5, 0.5, 0.5) end
    GameTooltip:Show()
end

local function wishKind(e)
    if e.mode == "always" then return "|cff66ccffAlways wanted|r" end
    return "One-time"
end

local function placeColumns(p, cols)
    for i, fs in ipairs(p.cols) do
        local c = cols[i]
        if c then
            fs:ClearAllPoints()
            fs:SetPoint("TOPLEFT", c[1] + 4, -30)
            fs:SetText(c[3])
            fs:Show()
        else
            fs:Hide()
        end
    end
    for _, row in ipairs(p.rows) do
        for i, fs in ipairs(row.cells) do
            local c = cols[i]
            if c then
                fs:ClearAllPoints()
                fs:SetPoint("LEFT", c[1], 0)
                fs:SetWidth(c[2] - 6)
                fs:Show()
            else
                fs:Hide()
            end
        end
    end
end

local function itemIcon(id)
    local fn = (C_Item and C_Item.GetItemIconByID) or GetItemIcon
    return (fn and fn(id)) or "Interface\\Icons\\INV_Misc_QuestionMark"
end

local function renderWishlist(p, fid)
    local W = ns.Wishlist
    for view, b in pairs(p.subTabs) do b:SetSelected(view == p.view) end
    placeColumns(p, WISH_COLS[p.view])
    local rows = {}
    if p.view == "mine" then
        for _, e in ipairs(W:Mine()) do
            local have = ""
            if e.mode == "always" then
                if W.Stocked(e) then have = "|cff33ff99" .. e.have .. "/" .. e.want .. "|r"
                elseif (e.want or 0) > 0 then have = e.have .. "/" .. e.want
                else have = tostring(e.have or 0) end
            end
            rows[#rows + 1] = { wish = e, mine = true, cells = { W.Link(e), wishKind(e) .. (e.notify and " |cffffd100(ping)|r" or ""),
                have, e.note and (GREY .. ns.Escape(e.note) .. "|r") or "" } }
        end
        p.count:SetText(#rows .. " / " .. W.MAX_ITEMS .. " items")
        p.empty:SetText("Your wishlist is empty.\n\nShift-click an item into the box below, or drag one from your bags,\n"
            .. "and your fellowship will see it in the item's tooltip.")
    else
        local byItem, order = {}, {}
        for _, l in ipairs(W:AllLists(fid)) do
            for _, e in ipairs(l.items) do
                local g = byItem[e.id]
                if not g then g = { wish = e, names = {} }; byItem[e.id] = g; order[#order + 1] = g end
                local prog = W.Progress(e)
                g.names[#g.names + 1] = ns.ColorName(l.name) .. (prog ~= "" and (GREY .. " (" .. prog .. ")|r") or "")
            end
        end
        table.sort(order, function(a, b) return (a.wish.name or "") < (b.wish.name or "") end)
        for _, g in ipairs(order) do
            -- "I have": your bags + bank, so you can spot what you could hand over
            local n = ns.HasItemCount() and (ns.GetItemCount(g.wish.id, true) or 0) or nil
            local have = (not n and "") or (n > 0 and ("|cff33ff99" .. n .. "|r")) or (GREY .. "0|r")
            rows[#rows + 1] = { wish = g.wish, mine = false, cells = { W.Link(g.wish), have, table.concat(g.names, ", ") } }
        end
        p.count:SetText(#rows .. " items wanted")
        p.empty:SetText("Nobody in your fellowship has a wishlist yet.")
    end
    if #rows == 0 then p.empty:Show() else p.empty:Hide() end
    p.offset = math.max(0, math.min(p.offset or 0, #rows - WISH_ROWS))
    for i, row in ipairs(p.rows) do
        local r = rows[i + p.offset]
        row.wish, row.mine = r and r.wish, r and r.mine
        if r then
            row.icon:SetTexture(itemIcon(r.wish.id))
            for c, fs in ipairs(row.cells) do fs:SetText(r.cells[c] or "") end
            row:Show()
        else
            row:Hide()
        end
    end
end

function UI:WishMenuItems(e)
    local W, id = ns.Wishlist, e.id
    local items = {}
    if e.mode == "always" then
        items[#items + 1] = { "Make it a one-time wish", function() W:SetMode(id, "once") end }
        items[#items + 1] = { "Set amount wanted...", function()
            StaticPopup_Show("FELLOWSHIP_WISH_AMOUNT", e.name or "this item", nil, id)
        end }
        items[#items + 1] = { e.notify and "Stop pinging me when a member loots it" or "Ping me when a member loots it",
            function() W:SetNotify(id, not e.notify) end }
    else
        items[#items + 1] = { "Make it always wanted (materials)", function() W:SetMode(id, "always") end }
    end
    items[#items + 1] = { "Set note...", function() StaticPopup_Show("FELLOWSHIP_WISH_NOTE", e.name or "this item", nil, id) end }
    items[#items + 1] = { "Remove from Wishlist", function() W:Remove(id) end }
    return items
end

function UI:OpenWishMenu(owner, e)
    if not ns.ContextMenu then return end
    local items = self:WishMenuItems(e)
    ns.ContextMenu(owner, function(_, root)
        root:CreateTitle(e.name or ("Item " .. e.id))
        for _, item in ipairs(items) do root:CreateButton(item[1], item[2]) end
    end)
end

-- Right-click a member: whisper/invite to group, plus role and removal options for the Admin.
function UI:MemberMenuItems(m)
    local items = {}
    if m.isMe then return items end
    local target = ns.Short(m.online and m.name or m.main)
    if m.online then
        items[#items + 1] = { "Whisper", function()
            local tell = (ChatFrameUtil and ChatFrameUtil.SendTell) or ChatFrame_SendTell
            if tell then tell(target) end
        end }
        items[#items + 1] = { "Invite to Group", function()
            local invite = (C_PartyInfo and C_PartyInfo.InviteUnit) or InviteUnit
            if invite then invite(target) end
        end }
    end
    local fid = ns.Store:ActiveId()
    if fid and ns.Store:IsAdmin(fid, ns.me) then
        if m.role == "member" then
            items[#items + 1] = { "Make Inviter", function() ns.Sync:SetRole(m.main, "inviter") end }
        elseif m.role == "inviter" then
            items[#items + 1] = { "Make Member", function() ns.Sync:SetRole(m.main, "member") end }
        end
        items[#items + 1] = { "Pass Admin", function() ns.Sync:OfferAdmin(m.main) end }
        items[#items + 1] = { "Remove from Fellowship", function()
            StaticPopup_Show("FELLOWSHIP_REMOVE", ns.Short(m.main), nil, m.main)
        end }
    end
    return items
end

function UI:OpenMemberMenu(owner, m)
    local items = self:MemberMenuItems(m)
    if #items == 0 or not ns.ContextMenu then return end
    ns.ContextMenu(owner, function(_, root)
        root:CreateTitle(ns.Short(m.online and m.name or m.main))
        for _, item in ipairs(items) do root:CreateButton(item[1], item[2]) end
    end)
end

-- Badges on the sidebar: unread feed lines, and events waiting for your answer.
function UI:Badges(fid)
    local out = {}
    if activeTab == "chat" and frame:IsShown() then
        UI.chatSeenAt = ns.Now()
    else
        -- new since you last looked at the feed (this session) or last closed the window
        local since = math.max(ns.Store:LastRead(fid), UI.chatSeenAt or 0)
        local n = 0
        for _, e in ipairs(ns.Store:Sorted(fid)) do
            if e.a ~= ns.me and (e.r or e.t) > since and (e.k == "C" or ((e.k == "A" or e.k == "M") and ns.Announce.ShouldShow(e))) then
                n = n + 1
            end
        end
        if n > 0 then out.chat = n end
    end
    local waiting = 0
    for _, ev in ipairs(ns.Calendar:Upcoming(fid)) do
        if ev.time > ns.Now() and not ns.Calendar:MyStatus(ev) then waiting = waiting + 1 end
    end
    if waiting > 0 then out.calendar = waiting end
    return out
end

function UI:Refresh()
    if not frame or not frame:IsShown() then return end
    for _, p in pairs(panels) do p:Hide() end
    local f, fid = ns.Store:Active()
    if not f then
        frame.title:SetText("Fellowship")
        frame.subtitle:SetText("")
        frame.nav:Hide()
        if activeTab == "options" then -- settings still work before joining a fellowship
            panels.options:Show()
            self:RefreshSettings()
        else
            local none = panels.none
            none:Show()
            local offer = ns.Sync.restoreOffer
            if offer then
                none.restoreText:SetText("|cff33ff99You're a member of " .. ns.Escape(offer.name) .. "!|r "
                    .. ns.ColorName(offer.from) .. " found you. Restore it to rejoin and catch up on history.")
                none.restore:SetText("Restore " .. ns.Escape(offer.name))
                none.restore:Show(); none.find:Hide()
            else
                local looking = UI.lastSearch and GetTime() - UI.lastSearch < 30
                none.restoreText:SetText(looking and "|cffffd100Looking for your fellowship...|r A member needs to be online."
                    or "Already in a fellowship on another computer? Fellowship looks for it automatically when a "
                    .. "member is online, or click below.")
                none.find:Show(); none.restore:Hide()
            end
        end
        return
    end
    frame.nav:Show()
    if activeTab == "achievements" then activeTab = "chat" end -- Activity is part of the feed now
    local badges = self:Badges(fid)
    for name, b in pairs(tabButtons) do
        local on = name == activeTab
        if on then b.sel:Show(); b.bar:Show(); b.label:SetTextColor(1, 0.82, 0)
        else b.sel:Hide(); b.bar:Hide(); b.label:SetTextColor(0.85, 0.82, 0.75) end
        local n = badges[name]
        if n then
            local label = n > 99 and "99+" or tostring(n)
            b.badge.text:SetText(label)
            b.badge:SetWidth(10 + 7 * #label)
            b.badge:Show()
        else
            b.badge:Hide()
        end
    end
    local members, onlineCount = ns.Sync:MemberList(fid) -- same count as the Members tab (includes you)
    frame.title:SetText(ns.Escape(f.name))
    frame.subtitle:SetText(f.pendingFrom and "|cffffd100Joining...|r"
        or string.format("|cff33ff99%d of %d online|r", onlineCount, #members))

    local p = panels[activeTab]
    p:Show()
    if activeTab == "chat" then
        local which = ns.settings.feedFilter or "all"
        for _, b in ipairs(p.filters) do b:SetSelected(b.id == which) end
        local showMembers = ns.settings.feedMembers ~= false
        p.toggleMembers:SetSelected(showMembers)
        local right = showMembers and (p.sidebarWidth + 10) or 4
        p.log:SetPoint("BOTTOMRIGHT", -right, 34)
        p.input:SetPoint("BOTTOMRIGHT", -right, 4)
        for _, r in ipairs({ p.divider, p.membersHeader, p.members }) do
            if showMembers then r:Show() else r:Hide() end
        end
        setPlaceholder(p.input, "Message " .. ns.Escape(f.name) .. "...")
        renderFeed(p.log, fid, function(e) return ns.Announce.ShouldShow(e) and feedFilter(e, which) end)
        if showMembers then renderSidebar(p, fid) end
    elseif activeTab == "feats" then
        renderFeats(p, fid)
    elseif activeTab == "wishlist" then
        renderWishlist(p, fid)
    elseif activeTab == "calendar" then
        UI:RenderCalendar(p, fid)
    elseif activeTab == "options" then
        self:RefreshSettings()
    else
        renderMembers(p, fid)
    end
end
