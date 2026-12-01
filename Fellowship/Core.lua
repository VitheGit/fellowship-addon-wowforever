-- Fellowship: private chat and achievement feed for small friend groups.
-- Core: namespace, event dispatch, helpers, slash commands.
local ADDON_NAME, ns = ...
Fellowship = ns -- exposed for debugging (/dump Fellowship.Store:Active())

ns.VERSION = "0.24.0"
ns.PREFIX = "Fellowship" -- addon message prefix (max 16 chars)
ns.PROTOCOL = "1"

ns.defaults = {
    -- chat
    echoChat = true,          -- print fellowship chat into chat windows
    textColor = "4fd1b5",     -- chat text color (sea green; distinct from guild, party, whisper, BNet...)
    -- announcements: share = post my own, show = see other members'
    shareAchievements = true, showAchievements = true,
    shareLevels = true,       showLevels = true,
    shareCollections = true,  showCollections = true,  -- new mounts, pets, toys
    shareLoot = true,         showLoot = true,
    lootMinQuality = 4,       -- show loot of this quality or better (3 Rare, 4 Epic, 5 Legendary)
    shareInstances = true,    showInstances = true,    -- dungeon and raid completions
    shareDeaths = true,       showDeaths = true,
    shareRares = true,        showRares = true,        -- rare mobs spotted
    showPresence = true,      -- "Bob came online / went offline"
    fullNames = false,        -- chat shows "Bob Smith" instead of just "Bob"
    mentionAlert = true,      -- sound + alert when someone @mentions you
    shareLocation = true,     -- zone and level in other members' Members tab
    -- minimap button
    minimapShow = true,
    minimapAngle = 210,
    showOffline = true,        -- Members tab: list offline members too
    -- storage
    maxEvents = 3000,         -- history kept per fellowship (membership events are never pruned)
    maxAgeDays = 180,         -- history older than this is pruned at login
    backfillLimit = 500,      -- max events per author sent in one catch-up request
}

---------------------------------------------------------------------------
-- WoW event dispatch
---------------------------------------------------------------------------
local eventFrame = CreateFrame("Frame")
local handlers = {}

function ns.On(event, fn)
    local list = handlers[event]
    if not list then
        list = {}
        handlers[event] = list
        eventFrame:RegisterEvent(event)
    end
    list[#list + 1] = fn
end

eventFrame:SetScript("OnEvent", function(_, event, ...)
    local list = handlers[event]
    if not list then return end
    for i = 1, #list do list[i](...) end
end)

---------------------------------------------------------------------------
-- Internal callbacks (module to module)
---------------------------------------------------------------------------
local listeners = {}

function ns.Listen(name, fn)
    listeners[name] = listeners[name] or {}
    table.insert(listeners[name], fn)
end

function ns.Fire(name, ...)
    local list = listeners[name]
    if not list then return end
    for i = 1, #list do list[i](...) end
end

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------
---------------------------------------------------------------------------
-- Chat window routing: like ticking "Guild" in a chat tab's settings, each chat
-- window can show or hide Fellowship messages (/fship tab, or right-click the tab).
---------------------------------------------------------------------------
local PREFIX_TAG = "|cff66ccff[Fellowship]|r "

function ns.ChatFrameSet()
    local s = ns.settings
    if not s then return { [1] = true } end
    if type(s.chatFrames) ~= "table" then s.chatFrames = { [1] = true } end
    return s.chatFrames
end

-- Chat windows that show Fellowship messages (may be empty).
function ns.OutputFrames()
    local out = {}
    for i = 1, (NUM_CHAT_WINDOWS or 10) do
        local f = _G["ChatFrame" .. i]
        if f and ns.ChatFrameSet()[i] then out[#out + 1] = f end
    end
    return out
end

function ns.ChatWindowName(i)
    local name = GetChatWindowInfo and GetChatWindowInfo(i)
    if not name or name == "" then name = "Chat window " .. i end
    return name
end

-- Fellowship chat/achievement lines: only to windows that have Fellowship turned on.
function ns.Echo(msg)
    if not msg or msg == "" then return end
    for _, f in ipairs(ns.OutputFrames()) do f:AddMessage(PREFIX_TAG .. tostring(msg)) end
end

-- Addon notices and command replies: to Fellowship windows, or the main window if none.
function ns.Output(line)
    local frames = ns.OutputFrames()
    if #frames == 0 then frames = { DEFAULT_CHAT_FRAME } end
    for _, f in ipairs(frames) do f:AddMessage(line) end
end

function ns.Print(msg)
    ns.Output(PREFIX_TAG .. tostring(msg))
end

function ns.ToggleChatFrame(i)
    local set = ns.ChatFrameSet()
    set[i] = (not set[i]) or nil
    local name = ns.ChatWindowName(i)
    if set[i] then
        ns.Print("Fellowship messages will show in " .. name .. ".")
    else
        ns.Print("Fellowship messages hidden from " .. name .. ".")
    end
end

function ns.Debug(msg)
    if ns.settings and ns.settings.debug then
        DEFAULT_CHAT_FRAME:AddMessage("|cff808080[Fellowship debug]|r " .. tostring(msg))
    end
end

-- Item lookups: newer clients only have these under C_Item (the old globals are gone), so
-- always look them up at call time, C_Item first.
function ns.GetItemInfo(item)
    local fn = (C_Item and C_Item.GetItemInfo) or GetItemInfo
    if not fn or item == nil then return nil end
    return fn(item)
end

function ns.GetItemCount(id, includeBank)
    local fn = (C_Item and C_Item.GetItemCount) or GetItemCount
    if not fn or not id then return nil end
    return fn(id, includeBank)
end

function ns.HasItemCount()
    return ((C_Item and C_Item.GetItemCount) or GetItemCount) ~= nil
end

function ns.Now()
    return GetServerTime()
end

function ns.Trim(s)
    return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

-- Cut s to at most max bytes without splitting a UTF-8 character.
function ns.Truncate(s, max)
    if #s <= max then return s end
    local n = max
    while n > 0 do
        local b = s:byte(n + 1)
        if b < 0x80 or b >= 0xC0 then break end
        n = n - 1
    end
    return s:sub(1, n)
end

-- WoW Forever characters have a first and a last name, and names are unique without a realm.
-- The game reports them in several shapes: UnitFullName gives ("Vithe", "Valestrider"),
-- addon-message senders look like "Vithe Valestrider", and whispers accept "Vithe-Valestrider".
-- Every shape becomes the one canonical form "Vithe-Valestrider"; a realm, if present, is dropped.
function ns.NormalizeName(name)
    if type(name) ~= "string" then return nil end
    name = name:gsub("%c", ""):gsub("^%s+", ""):gsub("%s+$", "")
    if name == "" then return nil end
    -- "First Last-Realm" or "First-Last-Realm": the trailing part is a realm
    local base, tail = name:match("^(.-)%-([^%-]*)$")
    if base and base:find("[%s%-]") then name = base end
    name = name:gsub("%s*%-%s*", "-"):gsub("%s+", "-")
    if not name:find("-", 1, true) then
        -- "VitheValestrider" (no separator): split at the second capital
        local first, last = name:match("^(%u[^%u]+)(%u.*)$")
        if first then name = first .. "-" .. last end
    end
    -- capitalise each part ("valtri-brinkforge" -> "Valtri-Brinkforge"); leave non-ASCII alone
    name = name:gsub("([^%-])([^%-]*)", function(a, b)
        if a:byte() < 128 then a = a:upper() end
        return a .. b
    end)
    return name
end

-- Case-insensitive lookup key for a character name.
function ns.Key(name)
    local n = ns.NormalizeName(name)
    return n and n:lower() or ""
end

-- "Vithe-Valestrider" -> "Vithe Valestrider", as the game shows it
function ns.Short(full)
    if not full then return "?" end
    return (tostring(full):gsub("%-", " "))
end

-- 1st, 2nd, 3rd, 4th ... 11th, 12th, 13th ... 21st
function ns.Ordinal(n)
    n = math.floor(tonumber(n) or 0)
    local suffix = "th"
    if n % 100 < 11 or n % 100 > 13 then
        suffix = ({ "st", "nd", "rd" })[n % 10] or "th"
    end
    return n .. suffix
end

-- Neutralise WoW escape sequences in user-supplied text.
function ns.Escape(text)
    return (tostring(text or ""):gsub("|", "||"))
end

function ns.Ago(t)
    local d = ns.Now() - (t or 0)
    if d < 60 then return "just now" end
    if d < 3600 then return math.floor(d / 60) .. "m ago" end
    if d < 86400 then return math.floor(d / 3600) .. "h ago" end
    return math.floor(d / 86400) .. "d ago"
end

function ns.TimeStamp(t)
    if not t then return "" end
    if date("%Y%m%d", t) == date("%Y%m%d", ns.Now()) then
        return date("%H:%M", t)
    end
    return date("%b %d %H:%M", t)
end

local GOLD, GREY = "|cffffd100", "|cff9d9d9d"

-- Standard class colors, used if the game's own table isn't available.
local FALLBACK_CLASS_COLORS = {
    WARRIOR = "ffc69b6d", PALADIN = "fff48cba", HUNTER = "ffaad372", ROGUE = "fffff468",
    PRIEST = "ffffffff", DEATHKNIGHT = "ffc41e3a", SHAMAN = "ff0070dd", MAGE = "ff3fc7eb",
    WARLOCK = "ff8788ee", MONK = "ff00ff98", DRUID = "ffff7c0a", DEMONHUNTER = "ffa330c9",
    EVOKER = "ff33937f",
}

function ns.ClassColorHex(token)
    if not token then return nil end
    -- CUSTOM_CLASS_COLORS is the convention used by class-color addons
    local c = (CUSTOM_CLASS_COLORS and CUSTOM_CLASS_COLORS[token]) or (RAID_CLASS_COLORS and RAID_CLASS_COLORS[token])
    if c then
        if c.colorStr then return c.colorStr end
        if c.r then return string.format("ff%02x%02x%02x", c.r * 255, c.g * 255, c.b * 255) end
    end
    return FALLBACK_CLASS_COLORS[token]
end

-- "Bradalt (Brad)": a character's name, plus its account's main name when it's an alt.
function ns.WhoName(name, main, forceFull)
    if not main then
        local f, fid = ns.Store:Active()
        local m = f and ns.Store:Roster(fid)[ns.Key(name)]
        main = m and m.main
    end
    if main and ns.Key(main) ~= ns.Key(name) then
        -- an alt: "Pocketsize (Vithe)"
        local full = forceFull or (ns.settings and ns.settings.fullNames)
        return ns.ColorName(name, not full) .. " |cff808080(" .. (full and ns.Short(main) or ns.FirstName(main)) .. ")|r"
    end
    -- first names by default so lines stay short; the "Full names" setting shows "First Last"
    return ns.ColorName(name, not (forceFull or (ns.settings and ns.settings.fullNames)))
end

-- "Vithe-Valestrider" -> "Vithe"
function ns.FirstName(full)
    if not full then return "?" end
    return (tostring(full):match("^[^%-%s]+")) or ns.Short(full)
end

-- Short name in the member's class color (gold if we don't know their class yet).
function ns.ColorName(full, firstOnly)
    local hex = ns.ClassColorHex(ns.Store:GetClass(full))
    return (hex and ("|c" .. hex) or GOLD) .. (firstOnly and ns.FirstName(full) or ns.Short(full)) .. "|r"
end

function ns.TextColor()
    local c = ns.settings and ns.settings.textColor
    if type(c) == "string" and c:match("^%x%x%x%x%x%x$") then return c end
    return ns.defaults.textColor
end

-- Chat text with links: shift-clicked links (items, spells, achievements...) are kept
-- clickable, everything else is escaped so nobody can inject textures or fake UI text.
local LINK_TYPES = {
    item = true, spell = true, achievement = true, quest = true, currency = true, battlepet = true,
    battlePetAbil = true, mount = true, enchant = true, talent = true, keystone = true, journal = true,
    instancelock = true, transmogappearance = true, transmogillusion = true, outfit = true, toy = true,
    trade = true, conduit = true, azessence = true, mawpower = true, dungeonScore = true, garrfollower = true,
    garrmission = true, apower = true, worldmap = true, perksactivity = true,
}
local LINK_PATTERNS = {
    "^|c%x%x%x%x%x%x%x%x|H(%w+):[^|]*|h%[[^|%]]*%]|h|r",  -- |cffa335ee|Hitem:...|h[Name]|h|r
    "^|cn[%w_]+:|H(%w+):[^|]*|h%[[^|%]]*%]|h|r",          -- |cnIQ4:|Hitem:...|h[Name]|h|r
    "^|H(%w+):[^|]*|h%[[^|%]]*%]|h",                     -- uncolored
}
function ns.SafeChat(text, resume)
    text = tostring(text or "")
    local out, pos, plain = {}, 1, {}
    local function flush()
        if #plain > 0 then out[#out + 1] = ns.Escape(table.concat(plain)); plain = {} end
    end
    while pos <= #text do
        local matched
        if text:byte(pos) == 124 then -- "|"
            local rest = text:sub(pos)
            for _, pat in ipairs(LINK_PATTERNS) do
                local s, e, kind = rest:find(pat)
                if s and LINK_TYPES[kind] then matched = rest:sub(1, e); break end
            end
        end
        if matched then
            flush()
            out[#out + 1] = matched .. (resume or "")
            pos = pos + #matched
        else
            plain[#plain + 1] = text:sub(pos, pos)
            pos = pos + 1
        end
    end
    flush()
    return table.concat(out)
end

function ns.FormatEvent(e)
    local who = ns.WhoName(e.a)
    local d = e.d or {}
    if e.k == "C" then
        local color = "|cff" .. ns.TextColor()
        return who .. ": " .. color .. ns.Mentions.Highlight(ns.SafeChat(d[1], color), color) .. "|r"
    elseif e.k == "A" then
        local id = tonumber(d[1])
        local link = id and GetAchievementLink and GetAchievementLink(id)
        local pts = tonumber(d[3])
        return who .. " earned " .. (link or ("[" .. ns.Escape(d[2] or "?") .. "]"))
            .. ((pts and pts > 0) and (" (" .. pts .. " pts)") or "")
    elseif e.k == "M" then
        local sub = d[1]
        if sub == "feat" then
            return ns.Feats.Format(e)
        elseif sub == "level" then
            return who .. " reached level " .. (tonumber(d[2]) or "?") .. "!"
        elseif sub == "mount" then
            local spellID = tonumber(d[3])
            local getLink = (C_Spell and C_Spell.GetSpellLink) or GetSpellLink
            local link = spellID and getLink and getLink(spellID)
            return who .. " learned a new mount: " .. (link or ("[" .. ns.Escape(d[2]) .. "]"))
        elseif sub == "pet" then
            return who .. " added a new pet: [" .. ns.Escape(d[2]) .. "]"
        elseif sub == "toy" then
            local itemID = tonumber(d[3])
            local link = itemID and select(2, ns.GetItemInfo(itemID))
            return who .. " added a new toy: " .. (link or ("[" .. ns.Escape(d[2]) .. "]"))
        elseif sub == "loot" then
            local line = who .. " looted " .. ns.Announce.ItemLink(d[2], d[3], d[4])
            if d[6] and d[6] ~= "" then
                local mine = ns.Wishlist.IsForMe(e)
                line = line .. " - " .. (mine and "|cffffd100" or "") .. ns.Wishlist.WantersText(d[6])
                    .. (mine and "|r" or "") .. " wanted this!"
            end
            if d[5] == "1" then line = line .. " |cff33ff99Wish granted!|r" end
            return line
        elseif sub == "dungeon" or sub == "raid" then
            local diff = (d[3] and d[3] ~= "") and (" (" .. ns.Escape(d[3]) .. ")") or ""
            local key = ""
            if tonumber(d[4]) then
                key = " at +" .. tonumber(d[4]) .. (d[5] == "1" and ", in time!" or (d[5] == "0" and ", over time" or ""))
            end
            return who .. (sub == "raid" and " cleared " or " completed ") .. ns.Escape(d[2]) .. diff .. key
        elseif sub == "death" then
            local RED = "|cffff4040"
            local zone = (d[3] and d[3] ~= "") and (" in " .. ns.Escape(d[3])) or ""
            local cause, source, spell = d[4], d[5] ~= "" and d[5] or nil, d[6] ~= "" and d[6] or nil
            local how
            if cause == "falling" then how = " fell to their death"
            elseif cause == "drowning" then how = " drowned"
            elseif cause == "fatigue" then how = " died of fatigue"
            elseif cause == "lava" then how = " burned to death in lava"
            elseif cause == "fire" then how = " burned to death"
            elseif cause == "slime" then how = " was dissolved by slime"
            elseif cause == "mob" and source then
                how = " was killed by " .. ns.Escape(source) .. (spell and (" (" .. ns.Escape(spell) .. ")") or "")
            elseif cause == "fight" and source then
                how = " died fighting " .. ns.Escape(source)
            else
                how = " was killed" .. ((d[2] and d[2] ~= "") and (" by " .. ns.Escape(d[2])) or "")
            end
            local n = tonumber(d[7])
            local count = n and (". This is their " .. ns.Ordinal(n) .. " death!") or ""
            return who .. RED .. how .. zone .. count .. "|r"
        elseif sub == "rare" then
            local where = ""
            if d[4] and d[4] ~= "" then where = " in " .. ns.Escape(d[4]) end
            local mapID, x, y = tonumber(d[5]), tonumber(d[6]), tonumber(d[7])
            if mapID and x and y then
                -- the game's own map-pin link: clicking it sets a waypoint
                where = where .. string.format(" |cffffff00|Hworldmap:%d:%d:%d|h[Map Pin]|h|r", mapID, x, y)
            end
            return who .. " has encountered |cffff9933" .. ns.Escape(d[2]) .. "|r!" .. where
        end
        return who .. " hit a milestone: " .. ns.Escape(d[2])
    elseif e.k == "N" then
        return GREY .. ns.Short(e.a) .. " founded the fellowship " .. ns.Escape(d[1]) .. "|r"
    elseif e.k == "J" then
        return GREY .. ns.Short(d[1]) .. " joined (invited by " .. ns.Short(e.a) .. ")|r"
    elseif e.k == "L" then
        return GREY .. ns.Short(e.a) .. " left the fellowship|r"
    elseif e.k == "K" then
        return GREY .. ns.Short(e.a) .. " removed " .. ns.Short(d[1]) .. "|r"
    elseif e.k == "R" then
        if d[2] == "inviter" then
            return GREY .. ns.Short(e.a) .. " made " .. ns.Short(d[1]) .. " an Inviter (can invite people)|r"
        end
        return GREY .. ns.Short(e.a) .. " made " .. ns.Short(d[1]) .. " a Member|r"
    elseif e.k == "T" then
        if d[1] and d[1] ~= "" then
            return GREY .. ns.Short(e.a) .. " offered Admin to " .. ns.Short(d[1]) .. "|r"
        end
        return GREY .. ns.Short(e.a) .. " cancelled the Admin offer|r"
    elseif e.k == "X" then
        return GREY .. ns.Short(e.a) .. " accepted and is now the Admin|r"
    elseif e.k == "W" then
        return GREY .. ns.Short(e.a) .. " declined the Admin offer|r"
    elseif e.k == "V" or e.k == "Q" then
        return nil -- internal: roles switched on / character tied to its account
    elseif e.k == "Y" then
        return GREY .. ns.Short(e.a) .. " joined as an alt|r"
    end
    return GREY .. "?|r"
end

---------------------------------------------------------------------------
-- Live echo + "while you were away" summary
---------------------------------------------------------------------------
-- Shown once per session, after the catch-up has gone quiet: a big catch-up arrives in many
-- batches, and each one used to print its own (growing) summary.
local summaryToken, summaryShown = 0, false

function ns.ScheduleSummary(delay)
    if summaryShown then return end
    summaryToken = summaryToken + 1
    local token = summaryToken
    C_Timer.After(delay or 10, function()
        if token ~= summaryToken or summaryShown then return end
        if ns.UI and ns.UI:IsShown() then return end
        local fid = ns.Store:ActiveId()
        if not fid then return end
        local chats, achievements = ns.Store:UnreadCounts(fid)
        if chats + achievements > 0 then
            summaryShown = true
            local tagged = ns.Mentions.UnreadCount(fid)
            ns.Print(string.format("While you were away: %d message%s and %d achievement%s.%s Type /fs to read.",
                chats, chats == 1 and "" or "s", achievements, achievements == 1 and "" or "s",
                tagged > 0 and string.format(" |cffff9933You were mentioned %d time%s.|r", tagged, tagged == 1 and "" or "s") or ""))
            if tagged > 0 and ns.settings.mentionAlert ~= false and PlaySound and SOUNDKIT then
                PlaySound(SOUNDKIT.TELL_MESSAGE or 3081)
            end
        end
    end)
end

ns.Listen("EVENTS_ADDED", function(fid, added, live)
    if not live then
        -- A line that missed us and was filled in later: show recent ones in chat as usual
        -- (with how long ago they were sent). Right after login it's history: summarise instead.
        -- A line sent while we were already logged in is never history, even in the first minute
        -- (someone talking right after you restore on another PC).
        local settled = ns.loginTime and GetTime() - ns.loginTime > 60
        local now = ns.Now()
        local since = ns.loginServerTime and (ns.loginServerTime - 5)
        local late = {}
        for _, e in ipairs(added) do
            local t = e.t or 0
            local during = since and t >= since
            if (during or (settled and t >= now - 900)) and e.a ~= ns.me and (e.k == "C" or e.k == "A" or e.k == "M") then
                late[#late + 1] = e
            end
        end
        if #late == 0 then
            ns.ScheduleSummary()
            return
        end
        table.sort(late, function(a, b) return a.t < b.t end)
        for _, e in ipairs(late) do
            local show = (e.k == "C" and ns.settings.echoChat) or (e.k ~= "C" and ns.Announce.ShouldEcho(e))
            if show then
                local ago = now - e.t
                ns.Echo((ns.FormatEvent(e) or "") .. (ago >= 60 and (" |cff808080(" .. ns.Ago(e.t) .. ")|r") or ""))
            end
        end
        return
    end
    for _, e in ipairs(added) do
        if e.a == ns.me then
            -- show your own chat lines too, like a sent whisper, so /fsay always gives feedback
            if e.k == "C" and ns.settings.echoChat then ns.Echo(ns.FormatEvent(e) or "") end
        else
            if e.k == "C" and ns.settings.echoChat then
                ns.Echo(ns.FormatEvent(e) or "")
            elseif e.k == "A" or e.k == "M" then
                if ns.Announce.ShouldEcho(e) then ns.Echo(ns.FormatEvent(e) or "") end
            elseif ns.MEMBERSHIP_KINDS[e.k] then
                ns.Echo(ns.FormatEvent(e) or "")
            end
        end
    end
end)

-- "Bob came online" / "Bob went offline" (skipped for a moment after login, when everyone shows up at once).
-- Only real changes are announced: "went offline" for someone we knew was online, and "came online"
-- for someone we knew was offline. While you catch up after logging in, Fellowship finds out who is
-- already offline (and who was online all along); that isn't news, so it stays quiet.
local loginTime
ns.Listen("PRESENCE", function(key, isOnline, was)
    if not key or not ns.settings.showPresence or not loginTime or GetTime() - loginTime < 20 then return end
    if isOnline and was == nil and GetTime() - loginTime < 120 then return end
    if not isOnline and was ~= true then return end
    local f, fid = ns.Store:Active()
    local m = f and ns.Store:Roster(fid)[key]
    if not m or key == ns.meKey then return end
    ns.Echo(ns.ColorName(m.name) .. (isOnline and " |cff33ff99came online.|r" or " |cff9d9d9dwent offline.|r"))
end)

---------------------------------------------------------------------------
-- Blocked actions: when the game stops Fellowship from doing something only Blizzard's own UI
-- may do, remember what it was, so /fship blocked can tell us what to fix.
---------------------------------------------------------------------------
local function addonLoaded(name)
    local f = (C_AddOns and C_AddOns.IsAddOnLoaded) or IsAddOnLoaded
    return f and f(name) and true or false
end

---------------------------------------------------------------------------
-- Context menus. With a controller, the game's menu system hands any menu an addon opens to
-- its gamepad code, which then runs controller-only actions from the addon's (insecure)
-- side and gets blocked ("Fellowship has been blocked from an action only available to the
-- Blizzard UI", SetPreferredGamepadInteractTarget). So with a controller Fellowship shows
-- its own small menu instead; with mouse and keyboard it uses the game's.
-- ns.ContextMenu(owner, function(_, root) root:CreateTitle(...) root:CreateButton(text, fn) end)
---------------------------------------------------------------------------
function ns.UsingController()
    if addonLoaded("ConsolePort") then return true end
    if InputUtil and InputUtil.IsGamepadUIEnabled then
        local ok, yes = pcall(InputUtil.IsGamepadUIEnabled)
        if ok and yes then return true end
    end
    if C_GamePad and C_GamePad.IsEnabled then
        local ok, yes = pcall(C_GamePad.IsEnabled)
        if ok and yes then return true end
    end
    return false
end

local MENU_ROW, MENU_MAX = 20, 20
local ownMenu
local function buildMenu()
    local m = CreateFrame("Frame", "FellowshipContextMenu", UIParent)
    m:SetFrameStrata("FULLSCREEN_DIALOG")
    m:SetClampedToScreen(true)
    m:EnableMouse(true)
    local bg = m:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints()
    bg:SetColorTexture(0.06, 0.06, 0.06, 0.96)
    local edge = m:CreateTexture(nil, "BORDER")
    edge:SetPoint("TOPLEFT", -1, 1); edge:SetPoint("BOTTOMRIGHT", 1, -1)
    edge:SetColorTexture(0.5, 0.45, 0.3, 0.9)
    m.rows = {}
    for i = 1, MENU_MAX do
        local b = CreateFrame("Button", nil, m)
        b:SetHeight(MENU_ROW)
        b:SetPoint("TOPLEFT", 6, -6 - (i - 1) * MENU_ROW)
        b:SetPoint("RIGHT", -6, 0)
        b:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
        b.text = b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        b.text:SetPoint("LEFT", 4, 0)
        b.text:SetJustifyH("LEFT")
        b:SetScript("OnClick", function(self)
            m:Hide()
            if self.fn then
                local ok, err = pcall(self.fn)
                if not ok then ns.Print(tostring(err)) end
            end
        end)
        m.rows[i] = b
    end
    m:SetScript("OnEvent", function(self)
        if self:IsShown() and not self:IsMouseOver() then self:Hide() end
    end)
    m:SetScript("OnShow", function(self) self:RegisterEvent("GLOBAL_MOUSE_DOWN") end)
    m:SetScript("OnHide", function(self) self:UnregisterEvent("GLOBAL_MOUSE_DOWN") end)
    m:Hide()
    if UISpecialFrames then table.insert(UISpecialFrames, "FellowshipContextMenu") end
    return m
end

function ns.ContextMenu(owner, generator)
    if not ns.UsingController() and MenuUtil and MenuUtil.CreateContextMenu then
        return MenuUtil.CreateContextMenu(owner, generator)
    end
    local entries = {}
    local root = {}
    function root:CreateTitle(text) entries[#entries + 1] = { text = text, title = true } end
    function root:CreateButton(text, fn) entries[#entries + 1] = { text = text, fn = fn } end
    function root:CreateDivider() end
    function root:SetScrollMode() end
    local ok, err = pcall(generator, owner, root)
    if not ok then ns.Print(tostring(err)) return end
    if #entries == 0 then return end
    ownMenu = ownMenu or buildMenu()
    ns.ownMenu = ownMenu
    local m = ownMenu
    local width = 120
    for i, b in ipairs(m.rows) do
        local e = entries[i]
        if e then
            b.fn = (not e.title) and e.fn or nil
            b:SetEnabled(not e.title)
            b.text:SetText(e.title and ("|cffffd100" .. e.text .. "|r") or e.text)
            width = math.max(width, (b.text:GetStringWidth() or 0) + 24)
            b:Show()
        else
            b:Hide()
        end
    end
    local n = math.min(#entries, MENU_MAX)
    m:SetSize(width, n * MENU_ROW + 12)
    m:ClearAllPoints()
    local x, y = GetCursorPosition()
    x, y = x or 0, y or 0
    local scale = (UIParent.GetEffectiveScale and UIParent:GetEffectiveScale()) or 1
    if not scale or scale == 0 then scale = 1 end
    m:SetPoint("TOPLEFT", UIParent, "BOTTOMLEFT", x / scale, y / scale)
    m:Show()
    return m
end

local function onBlocked(kind, addon, func)
    if addon ~= ADDON_NAME then return end
    FellowshipDB = FellowshipDB or {}
    local list = FellowshipDB.blocked or {}
    FellowshipDB.blocked = list
    local pad = C_GamePad and C_GamePad.IsEnabled and C_GamePad.IsEnabled()
    local entry = {
        kind = kind, func = tostring(func or "?"), t = time and time() or 0,
        combat = InCombatLockdown and InCombatLockdown() and true or false,
        gamepad = pad and true or false, consoleport = addonLoaded("ConsolePort"),
        window = ns.UI and ns.UI.IsShown and ns.UI:IsShown() and true or false,
        version = ns.VERSION,
    }
    table.insert(list, 1, entry)
    while #list > 10 do table.remove(list) end
    if not ns.blockedSaid then
        ns.blockedSaid = true
        ns.Print("The game blocked Fellowship from using |cffffd100" .. entry.func
            .. "|r. Type |cffffd100/fship blocked|r and send a screenshot of it to the addon's author.")
    end
end

ns.On("ADDON_ACTION_FORBIDDEN", function(addon, func) onBlocked("forbidden", addon, func) end)
ns.On("ADDON_ACTION_BLOCKED", function(addon, func) onBlocked("blocked", addon, func) end)

function ns.PrintBlocked()
    local list = FellowshipDB and FellowshipDB.blocked or {}
    if #list == 0 then ns.Print("Nothing has been blocked.") return end
    ns.Print("Recently blocked (newest first):")
    for _, e in ipairs(list) do
        ns.Output(string.format("  %s  %s (%s)%s%s%s%s  v%s", date and date("%m/%d %H:%M", e.t) or "", e.func, e.kind,
            e.combat and ", in combat" or "", e.gamepad and ", controller on" or "",
            e.consoleport and ", ConsolePort" or "", e.window and ", window open" or "", e.version or "?"))
    end
end

---------------------------------------------------------------------------
-- Lifecycle
---------------------------------------------------------------------------
ns.On("ADDON_LOADED", function(name)
    if name == ADDON_NAME then ns.Store:Init() end
end)

ns.On("PLAYER_LOGIN", function()
    local first, last = UnitFullName("player")
    ns.me = ns.NormalizeName(last and last ~= "" and (first .. "-" .. last) or first)
    loginTime = GetTime()
    ns.loginTime = loginTime
    ns.loginServerTime = ns.Now() -- lines sent after this were said while we were here
    ns.meKey = ns.Key(ns.me)
    ns.Store:InitCharacter()
    local _, classToken = UnitClass("player")
    ns.Store:SetClass(ns.me, classToken)
    ns.Comm:Init()
    ns.Sync:Init()
    ns.Channel:Init()
    ns.Announce:Init()
    ns.ItemSearch:Init()
    ns.Wishlist:Init()
    ns.Calendar:Init()
    ns.UI:Init()
    ns.Menu:Init()
    ns.Menu:InitChatTab()
    ns.MinimapButton:Init()
    ns.ScheduleSummary(15)
end)

ns.On("PLAYER_LOGOUT", function()
    if ns.UI and ns.UI:IsShown() then
        local fid = ns.Store:ActiveId()
        if fid then ns.Store:MarkRead(fid) end
    end
end)

---------------------------------------------------------------------------
-- Slash commands
---------------------------------------------------------------------------
local HELP = {
    "|cffffd100/fs <message>|r - talk to your fellowship (type @Name to tag someone, @all for everyone)",
    "|cffffd100/fs|r or |cffffd100/fship|r - open the Fellowship window",
    "|cffffd100/fship create <name>|r - start a new fellowship",
    "|cffffd100/fship invite <first> <last>|r - invite someone by full name (they need Fellowship installed)",
    "|cffffd100/fship who|r - list members and who is online",
    "|cffffd100/fship leave|r - leave your fellowship",
    "|cffffd100/fship remove <player>|r - remove a member (Admin only)",
    "|cffffd100/fship promote <player>|r - let a member invite people (Admin only)",
    "|cffffd100/fship demote <player>|r - make an Inviter a regular Member again (Admin only)",
    "|cffffd100/fship admin <player>|r - pass Admin to someone; they must accept (/fship admin cancel)",
    "|cffffd100/fship sync|r - ask online members for anything you missed",
    "|cffffd100/fship color <hex>|r - change the chat text color (/fship color reset for default)",
    "|cffffd100/fship tab|r - show/hide Fellowship in the chat tab you're typing in (or right-click a chat tab)",
    "|cffffd100/fship settings|r - choose what gets shared and shown",
    "|cffffd100/fship minimap|r - show or hide the minimap button",
    "|cffffd100/fship channel|r - check the hidden fellowship channel",
    "|cffffd100/fship calendar|r - plan dungeon runs, raids and other events, and sign up (/fship events lists them)",
    "|cffffd100/fship wish <item> [amount]|r - add an item to your wishlist (shift-click it; /fship wish alone opens the list)",
    "|cffffd100/fship unwish <item>|r - take an item off your wishlist",
    "|cffffd100/fship main <first> <last>|r - choose which of your characters is shown as your main (/fship main reset)",
    "|cffffd100/fship note <text>|r - set the note everyone sees next to your name in Members (/fship note clear)",
    "|cffffd100/fship dungeons|r - recent boss kills and why a run did or didn't count",
    "|cffffd100/fship restore <member>|r - on a new PC: ask an online member to restore your membership",
    "|cffffd100/fship blocked|r - anything the game stopped Fellowship from doing (for bug reports)",
}

function ns.HandleSlash(input)
    local cmd, rest = tostring(input or ""):match("^%s*(%S*)%s*(.-)%s*$")
    cmd = (cmd or ""):lower()
    if cmd == "" or cmd == "window" or cmd == "show" then
        ns.UI:Toggle()
    elseif cmd == "create" then
        ns.Sync:Create(rest)
    elseif cmd == "invite" then
        ns.Sync:Invite(rest)
    elseif cmd == "leave" then
        ns.Sync:Leave()
    elseif cmd == "remove" or cmd == "kick" then
        ns.Sync:Remove(rest)
    elseif cmd == "promote" or cmd == "inviter" then
        ns.Sync:SetRole(rest, "inviter")
    elseif cmd == "demote" or cmd == "member" then
        ns.Sync:SetRole(rest, "member")
    elseif cmd == "admin" then
        ns.Sync:OfferAdmin(rest)
    elseif cmd == "who" or cmd == "members" then
        ns.Sync:PrintMembers()
    elseif cmd == "sync" then
        ns.Sync:HelloAll(true)
        ns.Print("Asking online members for anything you missed.")
    elseif cmd == "say" then
        ns.Sync:PostChat(rest)
    elseif cmd == "color" or cmd == "colour" then
        local hex = rest:gsub("^#", ""):lower()
        if hex == "reset" or hex == "" then
            ns.settings.textColor = ns.defaults.textColor
        elseif hex:match("^%x%x%x%x%x%x$") then
            ns.settings.textColor = hex
        else
            ns.Print("Usage: /fship color <hex like 4fd1b5> or /fship color reset")
            return
        end
        ns.Print("|cff" .. ns.TextColor() .. "Fellowship chat will look like this.|r")
        if ns.UI then ns.UI:QueueRefresh() end
    elseif cmd == "tab" then
        local arg = rest:lower()
        if arg == "reset" then
            ns.settings.chatFrames = { [1] = true }
            ns.Print("Fellowship messages reset to show in " .. ns.ChatWindowName(1) .. " only.")
        else
            local i = tonumber(arg)
            if not i then
                local f = SELECTED_CHAT_FRAME or DEFAULT_CHAT_FRAME
                i = f and f.GetID and f:GetID()
            end
            if not i or i < 1 or not _G["ChatFrame" .. i] then
                ns.Print("Usage: /fship tab (toggles the chat tab you're typing in), /fship tab <number>, /fship tab reset")
                return
            end
            ns.ToggleChatFrame(i)
        end
        local names = {}
        for idx in pairs(ns.ChatFrameSet()) do names[#names + 1] = ns.ChatWindowName(idx) end
        table.sort(names)
        ns.Output("  Showing in: " .. (#names > 0 and table.concat(names, ", ") or "no chat windows (use /fs to read)"))
    elseif cmd == "echo" then
        ns.settings.echoChat = not ns.settings.echoChat
        ns.Print("Chat echo " .. (ns.settings.echoChat and "on" or "off") .. ".")
    elseif cmd == "settings" or cmd == "config" or cmd == "options" then
        ns.UI:ToggleSettings()
    elseif cmd == "debug" then
        ns.settings.debug = not ns.settings.debug
        ns.Print("Debug messages " .. (ns.settings.debug and "on" or "off") .. ".")
    elseif cmd == "channel" then
        ns.Channel:PrintStatus()
    elseif cmd == "wish" or cmd == "wishlist" then
        ns.Wishlist:Slash(rest)
    elseif cmd == "calendar" or cmd == "cal" then
        ns.UI:Show("calendar")
    elseif cmd == "events" then
        ns.Calendar:PrintUpcoming()
    elseif cmd == "main" then
        ns.Notes:SlashMain(rest)
    elseif cmd == "note" then
        ns.Notes:Slash(rest)
    elseif cmd == "blocked" then
        ns.PrintBlocked()
    elseif cmd == "restore" or cmd == "rejoin" then
        ns.Sync:RequestRestore(rest)
    elseif cmd == "items" then
        ns.ItemSearch:PrintStatus()
    elseif cmd == "unwish" then
        ns.Wishlist:SlashRemove(rest)
    elseif cmd == "dungeons" then
        ns.Feats:Diagnose()
    elseif cmd == "version" then
        ns.Print("Fellowship " .. ns.VERSION)
    elseif cmd == "minimap" then
        ns.MinimapButton:SetShown(not ns.settings.minimapShow)
        ns.Print("Minimap button " .. (ns.settings.minimapShow and "shown." or "hidden."))
    elseif cmd == "levels" then
        ns.settings.shareLevels = not ns.settings.shareLevels
        ns.Print("Level-up sharing " .. (ns.settings.shareLevels and "on" or "off") .. ".")
    else
        ns.Print("Commands:")
        for _, line in ipairs(HELP) do ns.Output("  " .. line) end
    end
end

-- /fship (or /fellowship): commands and settings
SLASH_FELLOWSHIP1 = "/fship"
SLASH_FELLOWSHIP2 = "/fellowship"
SlashCmdList.FELLOWSHIP = function(input) ns.HandleSlash(input) end

-- /fs <message>: talk. /fs on its own opens the window.
SLASH_FELLOWSHIPSAY1 = "/fs"
SLASH_FELLOWSHIPSAY2 = "/fsay"
SlashCmdList.FELLOWSHIPSAY = function(text)
    if ns.Trim(text) == "" then
        ns.UI:Toggle()
    else
        ns.Sync:PostChat(text)
    end
end

function Fellowship_OnAddonCompartmentClick()
    ns.UI:Toggle()
end
