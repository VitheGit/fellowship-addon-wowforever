-- Sync: the fellowship protocol (whispers between members; new events are also broadcast
-- once on the hidden fellowship channel, see Channel.lua).
--
--   HI  fid proto wantReply | author hwm | ...   presence + "here is what I have"
--   REQ fid proto           | author fromSeq | ... "send me author's events after fromSeq"
--   EV  fid proto live      | event | event ...   events (live = just happened)
--   FL  fid proto           | author floor | ...  "I pruned everything <= floor, stop asking"
--   INV fid proto name                           invitation
--   ACC fid proto                                invitation accepted
--   DEC fid proto reason                         invitation declined
--   LNK fid proto | event                         an alt introduces itself with its Y (account) event
--   PI  fid proto | level zone                   presence ping + where I am (a bounce means they logged off)
--   CH  fid proto wantReply                      (channel only) "I'm listening on the fellowship channel"
--   WL / WV                                      wishlists (see Wishlist.lua); older versions ignore them
--   CL / CV                                      calendar events and sign-ups (see Calendar.lua)
--   NL / NV                                      member notes (see Notes.lua)
--   PL / PV                                      professions (see Professions.lua)
--   RJ  fid proto                                "I don't have this fellowship" (a member on a new PC,
--                                                or whose saved data was lost): answered with an INV
--                                                marked "member", which they can accept in one click
--
-- Catch-up: whenever two members meet (login, periodic ping, new member) they swap HI
-- vectors; each side REQuests only the ranges it is missing. Because every member keeps
-- the full log, anyone online can fill you in, not just the original author.
local _, ns = ...
local Sync = {}
ns.Sync = Sync

local S
local online = {}        -- key -> true (seen) / false (whisper bounced)
local status = {}        -- key -> { level, zone } from members who share their location
ns.memberStatus = status
local pendingReq = {}    -- fid -> author -> GetTime() expiry
ns.online = online

local HELLO_INTERVAL = 120 -- also the longest a missed message can stay missing
local PING_INTERVAL = 60
-- Characters we think are offline only get a tiny "are you there?" now and then (a member on a
-- new PC who isn't grouped with anyone waits for one). Everyone else says hello when they log in.
local OFFLINE_HELLO_INTERVAL = 120
local REQ_TIMEOUT = 60

---------------------------------------------------------------------------
-- Encoding helpers
---------------------------------------------------------------------------
-- Every message header carries our addon version (field 5), so members learn about updates.
local function header(typ, fid, extra)
    return { typ, fid or "", ns.PROTOCOL, extra or "", ns.VERSION }
end

local function encodeEvent(e)
    local r = { e.a, e.s, e.t, e.k }
    local d = e.d or {}
    for i = 1, #d do r[4 + i] = d[i] end
    return r
end

local function decodeEvent(r)
    local e = { a = r[1], s = tonumber(r[2]), t = tonumber(r[3]), k = r[4], d = {} }
    for i = 5, #r do e.d[#e.d + 1] = r[i] end
    return e
end

local function send(target, records, bulk, urgent)
    ns.Comm:Send(target, S.Encode(records), bulk, urgent)
end

-- Events are sent in ~1KB messages so a long catch-up makes steady progress.
local function sendEvents(target, fid, events, live, bulk)
    local urgent = live and not bulk -- a new chat line or announcement: ahead of everything else
    local head = S.EncodeRecord(header("EV", fid, live and "1" or "0"))
    local batch, size = { head }, 0
    for _, e in ipairs(events) do
        local rec = S.EncodeRecord(encodeEvent(e))
        batch[#batch + 1] = rec
        size = size + #rec + 1
        if size > 900 then
            send(target, batch, bulk, urgent)
            batch, size = { head }, 0
        end
    end
    if #batch > 1 then send(target, batch, bulk, urgent) end
end

-- Every character of every *other* member account (alts included).
local function otherMembers(fid)
    local roster = ns.Store:Roster(fid)
    local mine = roster[ns.meKey] and roster[ns.meKey].account
    local out = {}
    for key, m in pairs(roster) do
        if key ~= ns.meKey and (not mine or m.account ~= mine) then out[#out + 1] = m.name end
    end
    table.sort(out)
    return out
end
Sync.OtherMembers = otherMembers

local function myAccountKey(fid)
    local m = ns.Store:Roster(fid)[ns.meKey]
    return m and m.account
end

---------------------------------------------------------------------------
-- Lifecycle
---------------------------------------------------------------------------
function Sync:Init()
    S = ns.Serializer
    C_Timer.After(4, function() Sync:HelloAll(true) end)
    -- after catching up: switch roles on for fellowships made before roles existed
    C_Timer.After(20, function() Sync:EnsureRoles() Sync:EnsureAccount() Sync:CheckAdminOffer() end)
    self:AutoJoinAlt()
    C_Timer.NewTicker(HELLO_INTERVAL, function() Sync:HelloAll() end)
    C_Timer.NewTicker(PING_INTERVAL, function() Sync:PingOnline() end)
    -- members we think are offline get a HI more often, so someone logging in on a new PC
    -- (who can't say hello first: they don't know the fellowship yet) is noticed quickly
    C_Timer.NewTicker(OFFLINE_HELLO_INTERVAL, function() Sync:HelloOffline() end)
    -- not in a fellowship here (a new or spare PC)? look for it ourselves instead of waiting
    -- for a member to notice: at login, a few more times, and whenever the group changes
    for _, t in ipairs({ 6, 45, 120, 300 }) do C_Timer.After(t, function() Sync:FindMyFellowship() end) end
    local groupQueued = false
    ns.On("GROUP_ROSTER_UPDATE", function()
        if groupQueued or ns.Store:ActiveId() then return end
        groupQueued = true
        C_Timer.After(3, function() groupQueued = false; Sync:FindMyFellowship() end)
    end)
    -- remind about a newer Fellowship version at most once an hour (first check after login settles)
    C_Timer.After(30, function() Sync:UpdateReminder() end)
    C_Timer.NewTicker(60, function() Sync:UpdateReminder() end)
    ns.On("ZONE_CHANGED_NEW_AREA", function() Sync:QueueStatus() end)
    ns.On("PLAYER_LEVEL_UP", function() Sync:QueueStatus() end)
end

---------------------------------------------------------------------------
-- Update notices: addons can't reach the internet, but every message from another
-- member carries their Fellowship version. If someone has a newer one, we know an
-- update exists and say so in Fellowship chat, at most once an hour.
---------------------------------------------------------------------------
local UPDATE_REMIND_EVERY = 3600

local function parseVersion(v)
    if type(v) ~= "string" then return nil end
    local a, b, c = v:match("^(%d+)%.(%d+)%.(%d+)$")
    if not a then return nil end
    return { tonumber(a), tonumber(b), tonumber(c) }
end

function ns.VersionNewer(a, b) -- is version string a newer than b?
    local x, y = parseVersion(a), parseVersion(b)
    if not x or not y then return false end
    for i = 1, 3 do
        if x[i] ~= y[i] then return x[i] > y[i] end
    end
    return false
end

function Sync:NoteVersion(v)
    local db = ns.Store.db
    if not db or not ns.VersionNewer(v, ns.VERSION) then return end
    if db.newestVersion and not ns.VersionNewer(v, db.newestVersion) then return end
    db.newestVersion = v
    db.updateNoticeAt = nil -- a newer release than we last mentioned: say so right away
    self:UpdateReminder()
end

function Sync:UpdateReminder()
    local db = ns.Store.db
    if not db or not db.newestVersion then return end
    if not ns.VersionNewer(db.newestVersion, ns.VERSION) then
        db.newestVersion, db.updateNoticeAt = nil, nil -- we've updated
        return
    end
    if not ns.loginTime or GetTime() - ns.loginTime < 20 then return end -- don't bury it in the login burst
    local now = ns.Now()
    if db.updateNoticeAt and now - db.updateNoticeAt < UPDATE_REMIND_EVERY then return end
    db.updateNoticeAt = now
    ns.Print("|cffffd100A new version of Fellowship is available:|r " .. db.newestVersion .. " (you have "
        .. ns.VERSION .. "). Download it from CurseForge, then /reload.")
end

function Sync:IsOnline(name)
    return online[ns.Key(name)]
end

function Sync:MarkOnline(key)
    if online[key] ~= true then
        local was = online[key]
        online[key] = true
        ns.Fire("PRESENCE", key, true, was)
    end
end

function Sync:MarkOffline(key)
    ns.Channel:PeerGone(key)
    if online[key] ~= false then
        local was = online[key]
        online[key] = false
        ns.Fire("PRESENCE", key, false, was)
    end
end

---------------------------------------------------------------------------
-- Presence and catch-up
---------------------------------------------------------------------------
local fullHelloAt = {} -- key -> GetTime() we last sent them our whole HI

-- "Are you there?": a HI with nothing in it (one small message). Anyone online answers with
-- their whole HI, and then gets ours. Older versions answer it the same way.
function Sync:Probe(fid, target)
    send(target, { header("HI", fid, "1") })
end

local function helloRecords(f, fid, wantReply)
    local rec = { header("HI", fid, wantReply and "1" or "0") }
    for author, h in pairs(f.hwm) do
        if h > 0 or author == ns.me then
            rec[#rec + 1] = { author, h, ns.Store:GetClass(author) }
        end
    end
    if not f.hwm[ns.me] then rec[#rec + 1] = { ns.me, 0, ns.Store:GetClass(ns.me) } end
    return rec
end

function Sync:Hello(fid, target, wantReply)
    local f = ns.Store:Get(fid)
    if not f then return end
    fullHelloAt[ns.Key(target)] = GetTime()
    send(target, helloRecords(f, fid, wantReply))
    -- a reply means they're online: compare wishlists too (they answer if theirs are newer)
    if not wantReply then
        ns.Wishlist:SendSummary(fid, target, true)
        ns.Calendar:SendSummary(fid, target, true)
        ns.Notes:SendSummary(fid, target, true)
        ns.Professions:SendSummary(fid, target, true)
    end
end

-- Cheap check that members we think are online still are: if they logged off,
-- the whisper bounces and Comm marks them offline.
local function pingRecords(fid)
    local rec = { header("PI", fid) }
    if ns.settings.shareLocation then
        rec[2] = { UnitLevel and UnitLevel("player") or "", (GetZoneText and GetZoneText()) or "" }
    end
    return rec
end

function Sync:Ping(fid, target)
    send(target, pingRecords(fid))
end

function Sync:PingOnline()
    local f, fid = ns.Store:Active()
    if not f or f.pendingFrom then return end
    for _, name in ipairs(otherMembers(fid)) do
        if online[ns.Key(name)] then self:Ping(fid, name) end
    end
end

-- zone/level changed: tell online members soon (debounced)
local statusQueued = false
function Sync:QueueStatus()
    if statusQueued then return end
    statusQueued = true
    C_Timer.After(3, function()
        statusQueued = false
        Sync:PingOnline()
    end)
end

function Sync:OnPing(sender, records)
    local r = records[2]
    local key = ns.Key(sender)
    if r and (tonumber(r[1]) or (r[2] and r[2] ~= "")) then
        status[key] = { level = tonumber(r[1]), zone = r[2] ~= "" and r[2] or nil }
        ns.Professions:SawLevel(sender, r[1])
    else
        status[key] = nil
    end
    ns.Fire("STATUS", key)
end

-- Every couple of minutes, compare notes with everyone online. Members we think are offline
-- aren't sent anything here: they say hello when they log in. At login (everyone = true) we
-- don't know who's online yet, so everyone else gets a small "are you there?" instead.
-- Every couple of minutes, compare notes with everyone online. On the fellowship channel that's
-- one HI for everyone listening (each of them asks us for whatever they're missing); members not
-- on the channel get their own. Members we think are offline aren't sent anything here: they say
-- hello when they log in. At login (everyone = true) we don't know who's online yet, so everyone
-- else gets a small "are you there?" instead.
function Sync:HelloAll(everyone)
    local f, fid = ns.Store:Active()
    if not f then return end
    local targets = otherMembers(fid)
    local pending = f.pendingFrom and not ns.Store:IsMember(fid, f.pendingFrom)
    if pending then targets[#targets + 1] = f.pendingFrom end
    local onChannel = not f.pendingFrom and ns.Channel:Ready() and ns.Channel:PeerCount() > 0
    local link = self:MyLinkEvent(fid)
    if onChannel then
        -- an alt introduces itself on the channel too (members who missed its join need it to trust it)
        if link then send(ns.Channel.TARGET, { header("LNK", fid), encodeEvent(link) }) end
        send(ns.Channel.TARGET, helloRecords(f, fid, false))
    end
    for _, name in ipairs(targets) do
        local key = ns.Key(name)
        local heard = onChannel and ns.Channel:HasPeer(key)
        if online[key] == true or (pending and key == ns.Key(f.pendingFrom)) then
            if not heard then
                if link then send(name, { header("LNK", fid), encodeEvent(link) }) end
                self:Hello(fid, name, true)
            end
        elseif everyone then
            if link then send(name, { header("LNK", fid), encodeEvent(link) }) end
            self:Probe(fid, name)
        end
    end
end

-- Now and then, a small "are you there?" to members we think are offline (each of their
-- characters: we can't tell which one they'll play), skipping accounts with a character online.
function Sync:HelloOffline()
    local f, fid = ns.Store:Active()
    if not f or f.pendingFrom then return end
    local roster = ns.Store:Roster(fid)
    local accountOnline = {}
    for key, m in pairs(roster) do
        if online[key] == true then accountOnline[m.account] = true end
    end
    for _, name in ipairs(otherMembers(fid)) do
        local key = ns.Key(name)
        local m = roster[key]
        if online[key] ~= true and not (m and accountOnline[m.account]) then self:Probe(fid, name) end
    end
end

---------------------------------------------------------------------------
-- Accounts: alts join automatically
---------------------------------------------------------------------------
-- If this character joined as an alt, its Y event (sent ahead of HI so members trust us).
function Sync:MyLinkEvent(fid)
    local f = ns.Store:Get(fid)
    for s, e in pairs(f and f.events[ns.me] or {}) do
        if e.k == "Y" then return { a = ns.me, s = s, t = e.t, k = e.k, d = e.d } end
    end
end

-- This install's account code differs from the one the fellowship knows us by (a new PC, or
-- saved data that was lost): take over the known one, so our alts can join with it. Only if
-- the code isn't already tied to a different account in another fellowship we have.
local function adoptAccount(fid, key)
    local _, _, state = ns.Store:Roster(fid)
    local acct = key and state.accounts[key]
    if not acct or not acct.secret or key:sub(1, 5) == "char:" or key == ns.account.id then return false end
    for ofid in pairs(ns.Store.db.fellowships) do
        if ofid ~= fid then
            local _, _, ostate = ns.Store:Roster(ofid)
            if ostate.accounts[ns.account.id] then return false end
        end
    end
    ns.Debug("using this account's code from " .. tostring(fid))
    ns.Store.db.account = { id = key, secret = acct.secret }
    ns.account = ns.Store.db.account
    return true
end
Sync.AdoptAccount = adoptAccount

-- Tie this character to our account (Q) once we're a member, so our alts can join.
function Sync:EnsureAccount()
    local f, fid = ns.Store:Active()
    if not f or f.pendingFrom then return end
    local m = ns.Store:Roster(fid)[ns.meKey]
    if m and m.account ~= ns.account.id then
        if adoptAccount(fid, m.account) then return end
        self:Publish("Q", { ns.account.id, ns.account.secret })
    end
end

-- Logged into a character that isn't in a fellowship, but this account is: join it.
function Sync:AutoJoinAlt()
    if ns.Store:ActiveId() then return end
    for fid in pairs(ns.Store.db.fellowships) do
        local roster, _, state = ns.Store:Roster(fid)
        if not state.accounts[ns.account.id] then
            -- maybe one of the characters played on this computer is a member under another
            -- account code (it was restored here): use that one
            for name in pairs(ns.Store.db.chars or {}) do
                local m = name ~= ns.me and roster[ns.Key(name)]
                if m and adoptAccount(fid, m.account) then break end
            end
        end
    end
    for fid, f in pairs(ns.Store.db.fellowships) do
        local roster, _, state = ns.Store:Roster(fid)
        local acct = state.accounts[ns.account.id]
        if acct and not f.pendingFrom and not roster[ns.meKey] then
            ns.Store.char.fid = fid
            ns.Store.char.lastRead[fid] = ns.Store.char.lastRead[fid] or ns.Now()
            if self:Publish("Y", { ns.account.id, ns.account.secret }) then
                ns.Print("This character joined " .. ns.Escape(f.name) .. " with the rest of your account.")
                ns.Fire("FELLOWSHIP_CHANGED")
                return
            end
            ns.Store.char.fid = nil
        end
    end
end

-- Someone who used to be a member (removed or left while offline) says hello. We don't trust
-- them, but we send them the membership history they're missing so their own client sees
-- the removal and cleans up.
local toldFormer = {}

function Sync:TellFormerMember(sender, fid, records)
    local key = ns.Key(sender)
    if toldFormer[key] and toldFormer[key] > GetTime() then return end
    local f = ns.Store:Get(fid)
    local wasMember = false
    for _, e in ipairs(ns.Store:Sorted(fid)) do
        if ns.Key(e.a) == key or (e.k == "J" and ns.Key(e.d[1]) == key) then
            wasMember = true
            break
        end
    end
    if not wasMember then return end
    toldFormer[key] = GetTime() + 300
    local theirs = {}
    for i = 2, #records do
        local author, h = records[i][1], tonumber(records[i][2])
        if author and h then theirs[author] = h end
    end
    local missing = {}
    for _, e in ipairs(ns.Store:Sorted(fid)) do
        if ns.MEMBERSHIP_KINDS[e.k] and e.s > (theirs[e.a] or 0) then missing[#missing + 1] = e end
    end
    if #missing > 0 then sendEvents(sender, fid, missing, false, true) end
end

function Sync:OnLink(sender, fid, records)
    local r = records[2]
    if not r then return end
    local e = decodeEvent(r)
    if e.k ~= "Y" or ns.Key(e.a) ~= ns.Key(sender) then return end
    local f = ns.Store:Get(fid)
    local acct = ns.Store:Roster(fid) and select(3, ns.Store:Roster(fid)).accounts[e.d[1] or ""]
    if not f or not acct or acct.secret ~= e.d[2] then return end
    if ns.Store:AddEvent(fid, e) then
        e.d = f.events[e.a][e.s].d
        self:AfterAdded(fid, { e }, true)
    end
end

function Sync:OnHello(sender, fid, f, wantReply, records, viaChannel)
    local now = GetTime()
    pendingReq[fid] = pendingReq[fid] or {}
    local pend = pendingReq[fid]
    local wants = { header("REQ", fid) }
    local classesChanged, listedMe = false, false
    for i = 2, #records do
        local author, theirs = records[i][1], tonumber(records[i][2])
        local class = records[i][3]
        -- the sender is the authority on their own class; otherwise only fill gaps
        if author and class and class ~= "" and (ns.Key(author) == ns.Key(sender) or not ns.Store:GetClass(author)) then
            if ns.Store:SetClass(author, class) then classesChanged = true end
        end
        if author and author ~= "" and theirs then
            if author == ns.me then
                listedMe = true
                ns.Store:NoteMySeq(fid, theirs)
                -- they're stuck below a gap in our numbering that never had events in it
                local gap = ns.Store:OwnGapAbove(fid, theirs)
                if gap then send(sender, { header("FL", fid), { ns.me, gap } }) end
            end
            local mine = f.hwm[author] or 0
            if theirs > mine and not (pend[author] and pend[author] > now) then
                wants[#wants + 1] = { author, mine }
                pend[author] = now + REQ_TIMEOUT
            end
        end
    end
    -- they have none of ours (a HI only lists authors it has something from; a probe lists nobody)
    if not listedMe and #records > 1 then
        local gap = ns.Store:OwnGapAbove(fid, 0)
        if gap then send(sender, { header("FL", fid), { ns.me, gap } }) end
    end
    if #wants > 1 then send(sender, wants) end
    if classesChanged then ns.Fire("PRESENCE") end -- repaint names
    if viaChannel then return end -- everyone's HI on the channel: just ask for what we're missing
    if wantReply then
        self:Hello(fid, sender, false)
    elseif #records > 1 then
        -- their answer to our "are you there?": now they need ours, to see what they're missing
        local t = fullHelloAt[ns.Key(sender)]
        if not t or GetTime() - t > 60 then self:Hello(fid, sender, false) end
    end
    self:Ping(fid, sender) -- share where I am
end

function Sync:OnRequest(sender, fid, records)
    local limit = ns.settings.backfillLimit
    local floors = { header("FL", fid) }
    local events = {}
    for i = 2, #records do
        local author, from = records[i][1], tonumber(records[i][2])
        if author and author ~= "" and from then
            local evs, floor = ns.Store:EventsAfter(fid, author, from, limit)
            for _, e in ipairs(evs) do events[#events + 1] = e end
            if floor then floors[#floors + 1] = { author, floor } end
        end
    end
    if #floors > 1 then send(sender, floors, true) end
    -- membership first, ahead of the chat backlog: someone joining or restoring on a new PC
    -- needs the member list to be let in, and it's a few dozen events at most
    local membership, rest = {}, {}
    for _, e in ipairs(events) do
        if ns.MEMBERSHIP_KINDS[e.k] then membership[#membership + 1] = e else rest[#rest + 1] = e end
    end
    if #membership > 0 then sendEvents(sender, fid, membership, false, false) end
    if #rest > 0 then sendEvents(sender, fid, rest, false, true) end
end

function Sync:OnFloor(fid, records)
    for i = 2, #records do
        local author, n = records[i][1], tonumber(records[i][2])
        if author and author ~= "" and n then ns.Store:SetFloor(fid, author, n) end
    end
end

function Sync:OnEvents(fid, live, records, sender)
    local added, gaps = {}, {}
    local f = ns.Store:Get(fid)
    local resend = {}
    for i = 2, #records do
        local e = decodeEvent(records[i])
        if ns.Store:AddEvent(fid, e) then
            e.d = f.events[e.a][e.s].d
            added[#added + 1] = e
        elseif e and e.a == ns.me then
            -- one of ours with a number we reused: keep theirs, send ours again under a new one
            local mine = ns.Store:ResolveCollision(fid, e)
            if mine then
                e.d = f.events[e.a][e.s].d
                added[#added + 1] = e
                if mine.k == "C" or mine.k == "A" or mine.k == "M" then resend[#resend + 1] = mine end
            end
        end
        if e and e.a == ns.me and type(e.s) == "number" then ns.Store:NoteMySeq(fid, e.s) end
        -- a live message that skips ahead means we missed something: ask for it now
        if live and e and type(e.s) == "number" and e.a and (f.hwm[e.a] or 0) < e.s then gaps[e.a] = true end
    end
    if #added > 0 then self:AfterAdded(fid, added, live) end
    if sender and next(gaps) then self:RequestMissing(sender, fid, gaps) end
    for _, mine in ipairs(resend) do
        ns.Debug("re-sending an event whose number was reused")
        self:Publish(mine.k, mine.d, mine.t, mine.t)
    end
end

function Sync:RequestMissing(sender, fid, authors)
    local f = ns.Store:Get(fid)
    if not f then return end
    local now = GetTime()
    pendingReq[fid] = pendingReq[fid] or {}
    local pend = pendingReq[fid]
    local wants = { header("REQ", fid) }
    for author in pairs(authors) do
        if not (pend[author] and pend[author] > now) then
            wants[#wants + 1] = { author, f.hwm[author] or 0 }
            pend[author] = now + 10
        end
    end
    if #wants > 1 then
        ns.Debug("filling a gap from " .. sender)
        send(sender, wants)
    end
end

function Sync:AfterAdded(fid, added, live)
    self:CheckJoined(fid)
    for _, e in ipairs(added) do
        if ns.MEMBERSHIP_KINDS[e.k] then
            self:OnRosterChanged(fid, added)
            break
        end
    end
    -- the fellowship may have been forgotten (we were removed)
    if ns.Store:Get(fid) then ns.Fire("EVENTS_ADDED", fid, added, live) end
end

function Sync:OnRosterChanged(fid, added)
    local f = ns.Store:Get(fid)
    local roster = ns.Store:Roster(fid)
    if f.pendingFrom then
        self:CheckJoined(fid)
        return
    end
    if not roster[ns.meKey] then
        local left = false
        for _, e in ipairs(added) do
            if e.k == "L" and e.a == ns.me then left = true end
        end
        ns.Print((left and "You left " or "You are no longer a member of ") .. ns.Escape(f.name) .. ".")
        ns.Store:Forget(fid)
        ns.Fire("FELLOWSHIP_CHANGED")
        return
    end
    self:CheckAdminOffer()
    for _, e in ipairs(added) do
        -- say hi to brand-new members so they can sync with us too
        -- (only for news: a catch-up full of old joins would otherwise say HI to everyone)
        local recent = (e.t or 0) > ns.Now() - 600
        if not recent then
            -- history: nothing to do
        elseif e.k == "J" and e.a ~= ns.me and e.d[1] and ns.Key(e.d[1]) ~= ns.meKey then
            self:Hello(fid, e.d[1], true)
        elseif e.k == "Y" and not ns.Store:SameAccount(fid, e.a, ns.me) then
            self:MarkOnline(ns.Key(e.a))
            self:Hello(fid, e.a, true)
        end
    end
end

---------------------------------------------------------------------------
-- Dispatch
---------------------------------------------------------------------------
function Sync:Trusted(fid, f, key)
    if ns.Store:Roster(fid)[key] then return true end
    return f.pendingFrom ~= nil and ns.Key(f.pendingFrom) == key
end

function Sync:OnMessage(sender, records, viaChannel)
    local h = records[1]
    if not h then return end
    local typ, fid, proto = h[1], h[2], h[3]
    if proto ~= ns.PROTOCOL or not fid or fid == "" then return end
    local key = ns.Key(sender)
    if key == ns.meKey then return end
    -- "/fship restore <you>" (or the automatic search) from someone who doesn't know which
    -- fellowship it is; it can come by whisper or to the whole guild / group
    if viaChannel == "group" and not (typ == "RJ" and fid == "*") then return end
    if typ == "RJ" and fid == "*" and viaChannel ~= true then
        local af = ns.Store:Active()
        if af and not af.pendingFrom then return self:OnRejoinAsk(sender, ns.Store:ActiveId(), af) end
        return
    end

    ns.Debug("<- " .. tostring(typ) .. " from " .. sender)
    if viaChannel and (typ == "INV" or typ == "ACC" or typ == "DEC") then return end
    if typ == "INV" then return self:OnInvite(sender, fid, h[4], records) end
    if typ == "ACC" then return self:OnAccept(sender, fid, records) end
    if typ == "DEC" then return self:OnDecline(sender, fid, h[4], records) end

    local f = ns.Store:Get(fid)
    if not f and typ == "HI" and not viaChannel then return self:AskToRejoin(sender, fid) end
    if not f or ns.Store:ActiveId() ~= fid then return end
    if typ == "LNK" then return self:OnLink(sender, fid, records) end
    if not self:Trusted(fid, f, key) then
        if typ == "HI" then self:TellFormerMember(sender, fid, records) end
        -- an alt that joined while we were offline: its own join (Y) is proof enough
        if typ == "EV" then
            for i = 2, #records do
                local r = records[i]
                if r and r[4] == "Y" and ns.Key(r[1] or "") == key then self:OnLink(sender, fid, { h, r }) end
            end
        end
        return
    end
    local wasOnline = online[key] == true
    self:MarkOnline(key)
    -- someone we hadn't seen yet: if this character joined as an alt, introduce it, in case
    -- they missed our join while they were offline
    if not wasOnline then
        local link = self:MyLinkEvent(fid)
        if link then send(sender, { header("LNK", fid), encodeEvent(link) }) end
    end
    ns.Store:SetSeen(sender)
    self:NoteVersion(h[5])
    if viaChannel then ns.Channel:PeerHeard(key) end

    if typ == "RJ" then
        if not viaChannel then self:OnRejoinAsk(sender, fid, f) end
    elseif typ == "CH" then
        if viaChannel then ns.Channel:OnAnnounce(key, h[4] == "1") end
    elseif typ == "HI" then
        self:OnHello(sender, fid, f, h[4] == "1", records, viaChannel)
    elseif typ == "REQ" then
        self:OnRequest(sender, fid, records)
    elseif typ == "EV" then
        self:OnEvents(fid, h[4] == "1", records, sender)
    elseif typ == "PI" then
        self:OnPing(sender, records)
    elseif typ == "FL" then
        self:OnFloor(fid, records)
    elseif typ == "WV" then
        ns.Wishlist:OnSummary(sender, fid, records, h[4] == "1")
    elseif typ == "WL" then
        ns.Wishlist:OnList(sender, fid, records)
    elseif typ == "CV" then
        ns.Calendar:OnSummary(sender, fid, records, h[4] == "1")
    elseif typ == "CL" then
        ns.Calendar:OnList(sender, fid, records)
    elseif typ == "NV" then
        ns.Notes:OnSummary(sender, fid, records, h[4] == "1")
    elseif typ == "NL" then
        ns.Notes:OnNote(sender, fid, records)
    elseif typ == "PV" then
        ns.Professions:OnSummary(sender, fid, records, h[4] == "1")
    elseif typ == "PL" then
        ns.Professions:OnList(sender, fid, records)
    end
end

---------------------------------------------------------------------------
-- Publishing
---------------------------------------------------------------------------
function Sync:Publish(kind, data, minTime, exactTime)
    local f, fid = ns.Store:Active()
    if not f or f.pendingFrom then return nil end
    local e = ns.Store:NewLocalEvent(fid, kind, data, minTime)
    if not e then return nil end
    if exactTime then e.t = exactTime; f.events[e.a][e.s].t = exactTime end
    -- once on the channel for everyone listening there; a whisper for anyone else online
    local viaChannel = ns.Channel:Ready()
    if viaChannel then sendEvents(ns.Channel.TARGET, fid, { e }, true, false) end
    for _, name in ipairs(otherMembers(fid)) do
        local key = ns.Key(name)
        if online[key] and not (viaChannel and ns.Channel:HasPeer(key)) then
            sendEvents(name, fid, { e }, true, false)
        end
    end
    self:AfterAdded(fid, { e }, true)
    return e
end

-- Raw records to one member (or ns.Channel.TARGET).
function Sync:SendRaw(target, records, bulk)
    if records then send(target, records, bulk) end
end

-- Raw records to everyone online: once on the channel, whispers for anyone not on it.
function Sync:Broadcast(fid, records)
    local viaChannel = ns.Channel:Ready()
    if viaChannel then send(ns.Channel.TARGET, records) end
    for _, name in ipairs(otherMembers(fid)) do
        local key = ns.Key(name)
        if online[key] and not (viaChannel and ns.Channel:HasPeer(key)) then send(name, records) end
    end
end

-- Raw records to the fellowship channel (used for CH announcements).
function Sync:SendChannel(fid, records)
    send(ns.Channel.TARGET, records)
end

function Sync:PostChat(text)
    text = ns.Trim(text):gsub("%c", "")
    if text == "" then return end
    local f = ns.Store:Active()
    if not f then
        ns.Print("You're not in a fellowship yet. Use /fship create <name> or ask a friend to invite you.")
        return
    end
    if f.pendingFrom then
        ns.Print("Still joining " .. ns.Escape(f.name) .. "; try again in a moment.")
        return
    end
    text = ns.Truncate(text, 255)
    if not self:Publish("C", { text }) then return end
    if not self.hintShown then
        local others, onlineCount = otherMembers(ns.Store:ActiveId()), 0
        for _, name in ipairs(others) do
            if online[ns.Key(name)] then onlineCount = onlineCount + 1 end
        end
        if #others == 0 then
            self.hintShown = true
            ns.Print("You're the only member so far. Invite friends with /fship invite <player>; they'll see this history when they join.")
        elseif onlineCount == 0 then
            self.hintShown = true
            ns.Print("Nobody else is online right now. Your message is saved and members will get it when they log in.")
        end
    end
end

---------------------------------------------------------------------------
-- Membership
---------------------------------------------------------------------------
function Sync:Create(name)
    name = ns.Trim(name):gsub("%c", "")
    if name == "" or #name > 48 then
        ns.Print("Usage: /fship create <name> (up to 48 bytes)")
        return
    end
    if ns.Store:ActiveId() then
        ns.Print("You're already in a fellowship. /fship leave first.")
        return
    end
    local fid = ns.me .. ":" .. ns.Now()
    ns.Store:Create(fid, name)
    self:Publish("N", { name })
    self:Publish("V", {})
    self:Publish("Q", { ns.account.id, ns.account.secret })
    ns.Print("Created " .. ns.Escape(name) .. ". Invite friends by right-clicking them or with /fship invite <first> <last>.")
    ns.Fire("FELLOWSHIP_CHANGED")
end

-- Pending invitations are saved with the fellowship (so a /reload doesn't lose them) and
-- carry a random token the invitee echoes back, so name spelling/case can't break the match.
local function newToken()
    local chars, out = "abcdefghijklmnopqrstuvwxyz0123456789", {}
    for i = 1, 10 do
        local k = math.random(1, #chars)
        out[i] = chars:sub(k, k)
    end
    return table.concat(out)
end

function Sync:Invite(target)
    local f, fid = ns.Store:Active()
    if not f or f.pendingFrom then
        ns.Print("You need to be in a fellowship to invite people.")
        return
    end
    if not ns.Store:CanInvite(fid, ns.me) then
        local _, admin = ns.Store:Roster(fid)
        ns.Print("Only the Admin (" .. ns.Short(admin) .. ") and Inviters can invite people.")
        return
    end
    local name = ns.NormalizeName(ns.Trim(target))
    if not name then
        ns.Print("Usage: /fship invite <first name> <last name>")
        return
    end
    if not name:find("-", 1, true) then
        ns.Print("Use their full name, like /fship invite " .. ns.Escape(ns.Short(name)) .. " Lastname (or right-click them).")
        return
    end
    local key = ns.Key(name)
    if key == ns.meKey or ns.Store:IsMember(fid, name) then
        ns.Print(ns.Short(name) .. " is already in the fellowship.")
        return
    end
    f.invites = f.invites or {}
    local now = ns.Now()
    for t, inv in pairs(f.invites) do
        if inv.expires < now or ns.Key(inv.name) == key then f.invites[t] = nil end
    end
    local token = newToken()
    f.invites[token] = { name = name, expires = now + 900 }
    send(name, { header("INV", fid, f.name), { token, ns.VERSION } })
    ns.Print("Invitation sent to " .. ns.Short(name) .. ". They need Fellowship installed to see it.")
end

---------------------------------------------------------------------------
-- Rejoining: a member who installs Fellowship on a new PC (or loses its saved data) has no
-- fellowship, but the others still have them on the roster and keep saying HI. Answer the
-- first HI with RJ; the member replies with an invitation marked "member", shown as
-- "restore your membership". Accepting goes through the usual join, which finishes at once
-- because they're already on the roster, and then the history catches up.
---------------------------------------------------------------------------
local rejoinAsked = {}    -- fid|member -> GetTime() we last asked them
local rejoinDeclined = {} -- fid -> true when the restore was turned down this session
function Sync:AskToRejoin(sender, fid)
    if ns.Store:ActiveId() or rejoinDeclined[fid] then return end
    -- per member: one of them may be on an older version that doesn't answer
    local k, now = fid .. "|" .. ns.Key(sender), GetTime()
    if rejoinAsked[k] and now - rejoinAsked[k] < 60 then return end
    rejoinAsked[k] = now
    send(sender, { header("RJ", fid) })
end

-- /fship restore <member>: ask a member straight away instead of waiting for their HI.
function Sync:RequestRestore(target)
    if ns.Store:ActiveId() then
        ns.Print("This character is already in a fellowship.")
        return
    end
    local name = ns.NormalizeName(ns.Trim(target or ""))
    if not name or not name:find("-", 1, true) then
        ns.Print("Usage: /fship restore <first name> <last name> of a member who is online.")
        return
    end
    send(name, { header("RJ", "*") })
    ns.Print("Asked " .. ns.Short(name) .. ". If this character is in their fellowship, you'll get a Restore popup in a moment.")
end

-- Looking for our fellowship ourselves (a new or spare PC): ask the people most likely to be in
-- it, our group, our guild and our online friends. Members answer with the Restore offer; anyone
-- else ignores it, and players without Fellowship never see anything.
local FIND_GAP = 100
local findAsked = {} -- key -> GetTime()
local function findTargets()
    local out, seen = {}, {}
    local function add(full)
        full = ns.NormalizeName(full)
        if not full or not full:find("-", 1, true) then return end
        local k = ns.Key(full)
        if k == ns.meKey or seen[k] then return end
        seen[k] = true
        out[#out + 1] = full
    end
    local n = (GetNumGroupMembers and GetNumGroupMembers()) or 0
    if n > 0 and UnitFullName then
        local raid = IsInRaid and IsInRaid()
        for i = 1, raid and n or (n - 1) do
            local unit = (raid and "raid" or "party") .. i
            if not UnitExists or UnitExists(unit) then
                local name, realm = UnitFullName(unit)
                if name and name ~= "" and name ~= UNKNOWNOBJECT then
                    add(realm and realm ~= "" and (name .. "-" .. realm) or name)
                end
            end
        end
    end
    if C_FriendList and C_FriendList.GetNumFriends and C_FriendList.GetFriendInfoByIndex then
        for i = 1, C_FriendList.GetNumFriends() or 0 do
            local info = C_FriendList.GetFriendInfoByIndex(i)
            if info and info.connected and info.name then add(info.name) end
        end
    end
    if BNGetNumFriends and C_BattleNet and C_BattleNet.GetFriendNumGameAccounts and C_BattleNet.GetFriendGameAccountInfo then
        for i = 1, BNGetNumFriends() or 0 do
            for j = 1, C_BattleNet.GetFriendNumGameAccounts(i) or 0 do
                local g = C_BattleNet.GetFriendGameAccountInfo(i, j)
                local sameGame = g and (not g.wowProjectID or not WOW_PROJECT_ID or g.wowProjectID == WOW_PROJECT_ID)
                if g and g.isOnline ~= false and sameGame and g.clientProgram == (BNET_CLIENT_WOW or "WoW")
                    and type(g.characterName) == "string" and g.characterName ~= "" then
                    local c = g.characterName
                    if not c:find("[%s%-]") and g.realmName and g.realmName ~= "" then c = c .. "-" .. g.realmName end
                    add(c)
                end
            end
        end
    end
    return out
end
Sync.FindTargets = findTargets

-- Returns how many people / groups were asked.
function Sync:FindMyFellowship(manual)
    if ns.Store:ActiveId() then return 0 end
    if manual then
        for k in pairs(rejoinDeclined) do rejoinDeclined[k] = nil end
        ns.UI.inviteShown = nil
    end
    local now, n = GetTime(), 0
    local function due(k)
        if not manual and findAsked[k] and now - findAsked[k] < FIND_GAP then return false end
        findAsked[k] = now
        return true
    end
    local ask = S.Encode({ header("RJ", "*") })
    for _, name in ipairs(findTargets()) do
        if due(ns.Key(name)) then ns.Comm:Send(name, ask); n = n + 1 end
    end
    if IsInGuild and IsInGuild() and due("#guild") then ns.Comm:SendGroup("GUILD", ask); n = n + 1 end
    ns.Debug("looking for our fellowship: asked " .. n)
    return n
end

local rejoinAnswered = {} -- key -> GetTime()
function Sync:OnRejoinAsk(sender, fid, f)
    local key = ns.Key(sender)
    if not ns.Store:IsMember(fid, sender) then return end
    local now = GetTime()
    if rejoinAnswered[key] and now - rejoinAnswered[key] < 60 then return end
    rejoinAnswered[key] = now
    ns.Debug(sender .. " is a member without the fellowship's data: offering a restore")
    send(sender, { header("INV", fid, f.name), { "", ns.VERSION, "member" } })
end

function Sync:OnInvite(sender, fid, name, records)
    local extra = records and records[2] or {}
    local token, version = extra[1], extra[2]
    if extra[3] == "member" then
        -- "you're already one of us": only when we have no fellowship, never a "busy" reply
        if ns.Store:ActiveId() then return end
        name = ns.Truncate(tostring(name or "?"), 48)
        local data = { fid = fid, name = name, from = sender, token = "", restore = true }
        -- the Create Fellowship screen offers it too, even if the popup was closed
        Sync.restoreOffer = data
        ns.Fire("FELLOWSHIP_CHANGED")
        if rejoinDeclined[fid] then return end
        if ns.UI.inviteShown and GetTime() - ns.UI.inviteShown < 300 then return end
        ns.UI:ShowInvite(data)
        return
    end
    if ns.Store:ActiveId() then
        send(sender, { header("DEC", fid, "busy"), { token or "", ns.VERSION } })
        return
    end
    name = ns.Truncate(tostring(name or "?"), 48)
    self:NoteVersion(version)
    if version and version ~= ns.VERSION then
        ns.Print(ns.ColorName(sender) .. " is using Fellowship " .. ns.Escape(version) .. " and you have "
            .. ns.VERSION .. ". If joining doesn't finish, make sure you both have the latest version.")
    end
    ns.UI:ShowInvite({ fid = fid, name = name, from = sender, token = token })
end

local joinRetry -- ticker while we're waiting to be let in

function Sync:SendJoinRequest(data)
    send(data.from, { header("ACC", data.fid), { data.token or "", ns.VERSION } })
    self:Hello(data.fid, data.from, true)
end

function Sync:AcceptInvite(data)
    if ns.Store:ActiveId() then return end
    Sync.restoreOffer = nil
    ns.Store:Create(data.fid, data.name, data.from)
    ns.Store:Get(data.fid).joinToken = data.token
    self:SendJoinRequest(data)
    ns.Print("Joining " .. ns.Escape(data.name) .. "...")
    ns.Fire("FELLOWSHIP_CHANGED")
    self:WatchJoin(data)
end

-- While joining: resend every 15s (a message can be lost, or the inviter may have just
-- reloaded), and explain what to check if it's taking too long.
function Sync:WatchJoin(data)
    if joinRetry then joinRetry:Cancel() end
    local tries = 0
    joinRetry = C_Timer.NewTicker(15, function()
        local f = ns.Store:Get(data.fid)
        if not f or not f.pendingFrom or ns.Store:ActiveId() ~= data.fid then
            joinRetry:Cancel(); joinRetry = nil
            return
        end
        if Sync:CheckJoined(data.fid) then return end
        tries = tries + 1
        if tries == 8 then
            ns.Print("Still waiting for " .. ns.ColorName(data.from) .. " to let you in. They need to be online and on "
                .. "the same Fellowship version. You can /fship leave and ask for a new invite.")
        end
        if tries > 40 then
            joinRetry:Cancel(); joinRetry = nil
            return
        end
        Sync:SendJoinRequest(data)
    end)
end

-- Joining is done once the history says we're a member (checked after any new events too).
function Sync:CheckJoined(fid)
    local f = ns.Store:Get(fid)
    if not f or not f.pendingFrom then return false end
    if ns.Store:Roster(fid)[ns.meKey] then
        f.pendingFrom, f.joinToken = nil, nil
        ns.Print("Welcome to " .. ns.Escape(f.name) .. "! Catching up on history...")
        ns.Fire("FELLOWSHIP_CHANGED")
        self:EnsureAccount()
        self:HelloAll(true)
        return true
    end
    return false
end

function Sync:DeclineInvite(data, reason)
    if data.restore then
        rejoinDeclined[data.fid] = true
        if reason ~= "timeout" then
            ns.Print("You can still restore it from the Fellowship window (/fs) while you're not in a fellowship.")
        end
        return
    end
    send(data.from, { header("DEC", data.fid, reason == "timeout" and "timeout" or "declined"), { data.token or "", ns.VERSION } })
end

-- Find the saved invitation an ACC/DEC answers: by token, or by name for older versions.
local function findInvite(f, sender, token)
    if not f or not f.invites then return nil end
    local now = ns.Now()
    if token and token ~= "" and f.invites[token] and f.invites[token].expires >= now then return token end
    local key = ns.Key(sender)
    for t, inv in pairs(f.invites) do
        if inv.expires >= now and ns.Key(inv.name) == key then return t end
    end
end

function Sync:OnAccept(sender, fid, records)
    local extra = records and records[2] or {}
    local f = ns.Store:Get(fid)
    if not f or ns.Store:ActiveId() ~= fid then return end
    local key = ns.Key(sender)
    if ns.Store:IsMember(fid, sender) then
        -- already let in (a retry): just make sure they're syncing
        self:MarkOnline(key)
        self:Hello(fid, sender, true)
        return
    end
    local token = findInvite(f, sender, extra[1])
    if not token then
        ns.Debug("ACC from " .. sender .. " with no matching invitation")
        return
    end
    if not ns.Store:CanInvite(fid, ns.me) then return end
    f.invites[token] = nil
    if extra[2] and extra[2] ~= ns.VERSION then
        ns.Print(ns.ColorName(sender) .. " is using Fellowship " .. ns.Escape(extra[2]) .. " (you have "
            .. ns.VERSION .. "). Ask them to update if anything looks off.")
    end
    self:MarkOnline(key)
    self:Publish("J", { sender })
    ns.Print(ns.ColorName(sender) .. " accepted your invitation and joined " .. ns.Escape(f.name) .. "!")
    if PlaySound and SOUNDKIT and SOUNDKIT.UI_BNET_TOAST then PlaySound(SOUNDKIT.UI_BNET_TOAST) end
end

function Sync:OnDecline(sender, fid, reason, records)
    local extra = records and records[2] or {}
    local f = ns.Store:Get(fid)
    local token = findInvite(f, sender, extra[1])
    if not token then return end
    f.invites[token] = nil
    if reason == "busy" then
        ns.Print(ns.ColorName(sender) .. " is already in another fellowship, so they can't join.")
    elseif reason == "timeout" then
        ns.Print(ns.ColorName(sender) .. " didn't answer your invitation in time. You can invite them again.")
    else
        ns.Print(ns.ColorName(sender) .. " declined your invitation to " .. ns.Escape(f.name) .. ".")
    end
end

function Sync:Leave()
    local f, fid = ns.Store:Active()
    if not f then
        ns.Print("You're not in a fellowship.")
        return
    end
    if not f.pendingFrom then
        local _, _, state = ns.Store:Roster(fid)
        local others = 0
        for key in pairs(state.accounts) do if key ~= myAccountKey(fid) then others = others + 1 end end
        if ns.Store:IsAdmin(fid, ns.me) and others > 0 then
            ns.Print("You're the Admin. Pass Admin to someone first with /fship admin <player>.")
            return
        end
        self:Publish("L", {})
    end
    -- Publishing "L" normally forgets the fellowship via OnRosterChanged; make sure either way.
    if ns.Store:ActiveId() == fid then
        ns.Store:Forget(fid)
        ns.Print("You left " .. ns.Escape(f.name) .. ".")
        ns.Fire("FELLOWSHIP_CHANGED")
    end
end

function Sync:Remove(target)
    local f, fid = ns.Store:Active()
    if not f then return end
    local roster, admin = ns.Store:Roster(fid)
    if not ns.Store:IsAdmin(fid, ns.me) then
        ns.Print("Only the Admin (" .. ns.Short(admin) .. ") can remove members.")
        return
    end
    local m = roster[ns.Key(ns.Trim(target))]
    if not m or m.account == myAccountKey(fid) then
        ns.Print("No such member: " .. ns.Escape(target))
        return
    end
    local chars = {}
    for _, other in pairs(roster) do
        if other.account == m.account then chars[#chars + 1] = other.name end
    end
    local e = self:Publish("K", { m.name })
    for _, n in ipairs(chars) do
        if e and online[ns.Key(n)] then sendEvents(n, fid, { e }, true, false) end -- let them know
    end
end

---------------------------------------------------------------------------
-- Roles
---------------------------------------------------------------------------
ns.ROLE_LABEL = { admin = "Admin", inviter = "Inviter", member = "Member" }

-- Returns fid, roster, member entry for `target` if I'm the Admin; prints why not otherwise.
local function adminTarget(target)
    local f, fid = ns.Store:Active()
    if not f or f.pendingFrom then
        ns.Print("You're not in a fellowship.")
        return nil
    end
    local roster, admin = ns.Store:Roster(fid)
    if not ns.Store:IsAdmin(fid, ns.me) then
        ns.Print("Only the Admin (" .. ns.Short(admin) .. ") can do that.")
        return nil
    end
    local m = roster[ns.Key(ns.Trim(target))]
    if not m then
        ns.Print("No such member: " .. ns.Escape(target))
        return nil
    end
    if m.account == myAccountKey(fid) then
        ns.Print("That's you (or one of your characters).")
        return nil
    end
    return fid, roster, m
end

function Sync:EnsureRoles()
    local f, fid = ns.Store:Active()
    if not f or f.pendingFrom then return end
    local _, _, state = ns.Store:Roster(fid)
    if ns.Store:IsAdmin(fid, ns.me) and not state.rolesOn then self:Publish("V", {}) end
end

function Sync:SetRole(target, role)
    local fid, _, m = adminTarget(target)
    if not fid then return end
    if m.role == role then
        ns.Print(ns.Short(m.name) .. " is already " .. (role == "inviter" and "an Inviter" or "a Member") .. ".")
        return
    end
    self:EnsureRoles()
    self:Publish("R", { m.name, role })
end

function Sync:OfferAdmin(target)
    if ns.Trim(target):lower() == "cancel" then
        local f, fid = ns.Store:Active()
        if not f then return end
        local _, _, state = ns.Store:Roster(fid)
        if not ns.Store:IsAdmin(fid, ns.me) or not state.offer then
            ns.Print("There's no Admin offer to cancel.")
            return
        end
        self:Publish("T", { "" })
        return
    end
    local fid, _, m = adminTarget(target)
    if not fid then return end
    self:Publish("T", { m.name })
    ns.Print("Asked " .. ns.ColorName(m.name) .. " to become Admin. You stay Admin until they accept"
        .. (online[ns.Key(m.name)] and "." or "; they'll be asked next time they log in."))
end

local promptedOffers = {}

function Sync:CheckAdminOffer()
    local f, fid = ns.Store:Active()
    if not f or f.pendingFrom then return end
    local _, _, state = ns.Store:Roster(fid)
    local o = state.offer
    if not o or o.target ~= myAccountKey(fid) then return end
    local id = o.author .. "#" .. o.seq
    if promptedOffers[id] then return end
    promptedOffers[id] = true
    ns.UI:ShowAdminOffer({ fid = fid, name = f.name, from = o.author, seq = o.seq, t = o.t })
end

function Sync:AnswerAdminOffer(data, accept)
    local f, fid = ns.Store:Active()
    if not f or fid ~= data.fid then return end
    local _, _, state = ns.Store:Roster(fid)
    local o = state.offer
    if not o or o.author ~= data.from or o.seq ~= data.seq or o.target ~= myAccountKey(fid) then
        ns.Print("That Admin offer is no longer open.")
        return
    end
    -- record after the offer, even if clocks tick within the same second
    self:Publish(accept and "X" or "W", { o.author, tostring(o.seq) }, o.t + 1)
end

-- One entry per member *account*, online first, then by name.
-- An account is online if any of its characters is; the line shows that character.
function Sync:MemberList(fid)
    local _, _, state = ns.Store:Roster(fid)
    local mine = myAccountKey(fid)
    local achievements = {}
    for _, e in ipairs(ns.Store:Sorted(fid)) do
        if e.k == "A" then achievements[ns.Key(e.a)] = (achievements[ns.Key(e.a)] or 0) + 1 end
    end
    local list = {}
    for key, acct in pairs(state.accounts) do
        local isMe = key == mine
        local shown, on, seen, count = acct.main, isMe, nil, 0
        for _, n in ipairs(acct.chars) do
            local k = ns.Key(n)
            count = count + (achievements[k] or 0)
            if isMe and k == ns.meKey then shown = n
            elseif not isMe and online[k] == true and not on then shown, on = n, true end
            -- what we saw ourselves, their latest message, or what they told everyone
            for _, s in ipairs({ ns.Store:GetSeen(n) or 0, ns.Store:LastActive(fid, n) or 0,
                ns.Professions:LastOnline(n, fid) or 0 }) do
                if s > 0 and (not seen or s > seen) then seen = s end
            end
        end
        local status
        if on then
            status = "|cff33ff99[Online]|r" .. (isMe and " |cff808080(you)|r" or "")
        else
            status = "|cff9d9d9d[Offline]|r" .. (seen and (" |cff808080last seen " .. ns.Ago(seen) .. "|r") or "")
        end
        local where
        local st = isMe and { level = UnitLevel and UnitLevel("player"), zone = GetZoneText and GetZoneText() }
            or (on and ns.memberStatus[ns.Key(shown)])
        if st and (st.level or st.zone) then
            where = (st.level and ("Level " .. st.level) or "") .. ((st.level and st.zone) and ", " or "")
                .. (st.zone and ns.Escape(st.zone) or "")
        end
        list[#list + 1] = { key = ns.Key(shown), account = key, name = shown, main = acct.main, chars = acct.chars,
            since = acct.since, role = acct.role, online = on, status = status, where = where, isMe = isMe,
            -- offline: the last level we know (they shared it when they were on)
            level = (st and tonumber(st.level)) or ns.Professions:Level(shown, fid), zone = st and st.zone, seen = seen,
            achievements = count, roleLabel = ns.ROLE_LABEL[acct.role] or "Member",
            display = ns.WhoName(shown, acct.main, true) } -- member lists keep full names
    end
    table.sort(list, function(a, b)
        if a.online ~= b.online then return a.online end
        return a.main < b.main
    end)
    local count = 0
    for _, m in ipairs(list) do if m.online then count = count + 1 end end
    return list, count
end

function Sync:PrintMembers()
    local f, fid = ns.Store:Active()
    if not f then
        ns.Print("You're not in a fellowship.")
        return
    end
    local list, onlineCount = self:MemberList(fid)
    ns.Print(string.format("%s: %d of %d online", ns.Escape(f.name), onlineCount, #list))
    for _, m in ipairs(list) do
        ns.Output("  " .. m.status .. "  " .. m.display .. "  |cffffd100" .. m.roleLabel .. "|r"
            .. (m.where and ("  |cffcccccc" .. m.where .. "|r") or ""))
    end
end
