-- Harness: Shift+Right-Click bulk bank move (UI/BankBulkMove.lua) and bulk take
-- from an open mail (UI/MailFrame/MailBulkTake.lua).
-- Bank: a bag item sends every copy in the bags to the bank view on screen, a bank
-- item brings every copy in that bank to the bags; protected and soulbound copies
-- move too, stacks in transit are skipped. Mail: every attachment of the clicked
-- item in that mail is taken one at a time, each after the server's answer; COD
-- mail, full bags, a closed mail and a stalled answer stop it.

local Stubs = dofile(os.getenv("GUDABAGS_PATH") .. "/tests/stubs.lua")
local ns, LoadFile = Stubs.NewAddon()
local T = Stubs.NewChecker()

local ORE, CLOTH = 2770, 2589

-- Shared world --------------------------------------------------------------
local settings = {bankMailBulkMove = true}
local inCombat = false
function InCombatLockdown() return inCombat end
local cursor = nil
function CursorHasItem() return cursor ~= nil end
function ClearCursor() cursor = nil end

local handlers, loginFns = {}, {}
ns:RegisterModule("Events", {
    Register = function(_, event, fn, owner) handlers[event] = handlers[event] or {}; handlers[event][owner] = fn end,
    UnregisterAll = function(_, owner) for _, byOwner in pairs(handlers) do byOwner[owner] = nil end end,
    OnPlayerLogin = function(_, fn) loginFns[#loginFns + 1] = fn end,
})
local function Login()
    for _, fn in ipairs(loginFns) do fn() end
    loginFns = {}
end
local now = 1000
function GetTime() return now end
local function Fire(event, ...)
    local list = {}
    for _, fn in pairs(handlers[event] or {}) do list[#list + 1] = fn end
    for _, fn in ipairs(list) do fn(event, ...) end
end

local timers = {}
C_Timer.After = function(_, fn) timers[#timers + 1] = fn end
local function FlushTimers()
    local due = timers
    timers = {}
    for _, fn in ipairs(due) do fn() end
end

ns:RegisterModule("Database", {GetSetting = function(_, key) return settings[key] end})

-- Bank world ----------------------------------------------------------------
local BAGS, BANK, WARBAND = {0, 1}, {-1, 6}, {13}
local bagSet = {[0] = true, [1] = true}
ns.Constants = {
    BAG_IDS = BAGS, BANK_BAG_IDS = BANK, WARBAND_BANK_TAB_IDS = WARBAND,
    IsPlayerBagID = function(id) return id ~= nil and bagSet[id] == true end,
    IsBankBagID = function(id) return id == -1 or id == 6 end,
    IsWarbandTabID = function(id) return id == 13 end,
}
Enum.BankType = {Account = 2}

local containers, moves, bankOpen, bankView
local function ResetBank(contents)
    containers, moves = {}, {}
    for bagID, slots in pairs(contents) do
        containers[bagID] = {size = 4}
        for slot, item in pairs(slots) do containers[bagID][slot] = item end
    end
end
C_Container.GetContainerNumSlots = function(bagID) return containers[bagID] and containers[bagID].size or 0 end
C_Container.GetContainerItemInfo = function(bagID, slot)
    local item = containers[bagID] and containers[bagID][slot]
    if not item then return nil end
    return {itemID = item.itemID, stackCount = item.count or 1, isLocked = item.locked, isBound = item.bound}
end
-- The move itself lands later (server): until then the stack stays put, locked
C_Container.UseContainerItem = function(bagID, slot, _, bankType)
    local item = containers[bagID][slot]
    item.locked = true
    moves[#moves + 1] = {bagID = bagID, slot = slot, bankType = bankType}
end
local function MovedFrom(bagID, slot)
    for _, m in ipairs(moves) do if m.bagID == bagID and m.slot == slot then return m end end
end

ns:RegisterModule("BankScanner", {IsBankOpen = function() return bankOpen end})
ns:RegisterModule("BankFrame.BankFooter", {GetCurrentBankType = function() return bankView end})
-- Mail send is closed at the bank. Trade can be open beside a banker; like the
-- real module (covered in tests/trade_bulk.lua) it only claims bag items.
local tradeOpen = false
ns:RegisterModule("MailBulkSend", {GetHintKey = function() return "HINT_MAIL_BULK" end, CanStart = function() return false end})
ns:RegisterModule("TradeBulkAdd", {
    GetHintKey = function() return "HINT_TRADE_BULK" end,
    CanStart = function(_, d) return tradeOpen and (d == nil or bagSet[d.bagID] == true) end,
})

LoadFile("Data/BagStacks.lua")
LoadFile("UI/BankBulkMove.lua")
local BagStacks = ns:GetModule("BagStacks")
local BankBulkMove = ns:GetModule("BankBulkMove")

local function World()
    -- Ore in both bags (one protected, one soulbound), in both bank bags, in the
    -- warband tab; cloth in the bags.
    ResetBank({
        [0] = {[1] = {itemID = ORE, count = 20}, [2] = {itemID = CLOTH, count = 5}, [3] = {itemID = ORE, count = 3, bound = true}},
        [1] = {[1] = {itemID = ORE, count = 7}},
        [-1] = {[1] = {itemID = ORE, count = 20}},
        [6] = {[4] = {itemID = ORE, count = 1}},
        [13] = {[2] = {itemID = ORE, count = 9}},
    })
end

print("Bank target:")
bankOpen, bankView = true, "character"
World()
T.check("bank open: bag item picks the bank move", BagStacks:GetBulkTarget({bagID = 0}) == BankBulkMove)
T.check("bank open: bank item picks the bank move", BagStacks:GetBulkTarget({bagID = -1}) == BankBulkMove)
T.check("bag item hints 'to bank'", BankBulkMove:GetHintKey({bagID = 1}) == "HINT_BANK_BULK_DEPOSIT")
T.check("bank item hints 'to bags'", BankBulkMove:GetHintKey({bagID = 6}) == "HINT_BANK_BULK_WITHDRAW")
tradeOpen = true
T.check("trading at the bank: a bag item still trades", BagStacks:GetBulkTarget({bagID = 0}):GetHintKey() == "HINT_TRADE_BULK")
T.check("trading at the bank: a bank item goes to the bags", BagStacks:GetBulkTarget({bagID = -1}) == BankBulkMove)
tradeOpen = false
T.check("keyring / unknown container: no bank move", not BankBulkMove:CanStart({bagID = -2}))
bankOpen = false
T.check("bank closed: no target", BagStacks:GetBulkTarget({bagID = 0}) == nil)
bankOpen = true
inCombat = true
T.check("in combat: no target", BagStacks:GetBulkTarget({bagID = 0}) == nil)
inCombat = false
settings.bankMailBulkMove = false
T.check("setting off: no target", BagStacks:GetBulkTarget({bagID = 0}) == nil)
settings.bankMailBulkMove = true

print("Bags to bank:")
World()
cursor = {}
BankBulkMove:Start(ORE, "ore", 0)
T.check("every bag copy moves (3 stacks)", #moves == 3)
T.check("soulbound copy moves too", MovedFrom(0, 3) ~= nil)
T.check("cloth stays", MovedFrom(0, 2) == nil)
T.check("bank copies stay", MovedFrom(-1, 1) == nil and MovedFrom(6, 4) == nil)
T.check("character view: no bankType", moves[1].bankType == nil)
T.check("cursor item cleared first", cursor == nil)
BankBulkMove:Start(ORE, "ore", 0)
T.check("second click before they land moves nothing twice", #moves == 3)
World()
bankView = "warband"
ns.IsRetail = true
BankBulkMove:Start(ORE, "ore", 1)
T.check("warband view: deposits into the warband bank", #moves == 3 and moves[1].bankType == Enum.BankType.Account)
ns.IsRetail, bankView = false, "character"

print("Bank to bags:")
World()
BankBulkMove:Start(ORE, "ore", 6)
T.check("every copy across the bank bags moves (2 stacks)", #moves == 2)
T.check("from main bank and bank bag", MovedFrom(-1, 1) ~= nil and MovedFrom(6, 4) ~= nil)
T.check("bag and warband copies stay", MovedFrom(0, 1) == nil and MovedFrom(13, 2) == nil)
T.check("withdraw passes no bankType", moves[1].bankType == nil)
World()
BankBulkMove:Start(ORE, "ore", 13)
T.check("warband item: only warband copies move", #moves == 1 and MovedFrom(13, 2) ~= nil)
World()
bankOpen = false
BankBulkMove:Start(ORE, "ore", 0)
T.check("bank closed by the time of the click: nothing moves", #moves == 0)
bankOpen = true

-- Mail world ----------------------------------------------------------------
local mails, takes, mailboxOpen
ns:RegisterModule("MailScanner", {IsMailboxOpen = function() return mailboxOpen end})
InboxFrame = {openMailID = 0}
ERR_INV_FULL, ERR_ITEM_MAX_COUNT = "Inventory is full.", "You can't carry any more of those items."
function GetInboxHeaderInfo(i)
    local m = mails[i]
    if not m then return nil end
    return nil, nil, m.sender or "Bob", m.subject or "Ore", 0, m.cod or 0
end
function GetInboxItem(i, a)
    local itemID = mails[i] and mails[i].items[a]
    if itemID then return "item", itemID, "icon", 1 end
end
function GetInboxItemLink() return nil end
-- Timers carry their delay here, so the pace gap (0.15 s) and the 3 s stall
-- timeout can be run separately.
timers = {}
C_Timer.After = function(delay, fn) timers[#timers + 1] = {delay = delay, fn = fn} end
local function RunTimers(maxDelay, minDelay)
    local due, keep = {}, {}
    for _, t in ipairs(timers) do
        if t.delay <= maxDelay and t.delay >= (minDelay or 0) then due[#due + 1] = t else keep[#keep + 1] = t end
    end
    timers = keep
    for _, t in ipairs(due) do t.fn() end
end
local function Pace() RunTimers(1) end     -- the gap between takes passes
local function Stall() RunTimers(99) end   -- the stall timeout passes too
local function OnlyTimeouts() RunTimers(99, 1) end

-- The server: a take sent while the previous command is still pending is
-- dropped, as the live client does; the take lands when the server answers (Ack)
-- and the command stays pending a moment longer (Settle).
local pendingTake, serverBusy, dropped
C_Mail = {IsCommandPending = function() return serverBusy end}
function TakeInboxItem(i, a)
    if serverBusy then dropped = dropped + 1; return end
    takes[#takes + 1] = a
    pendingTake, serverBusy = {i, a}, true
end
local function Ack()
    if not pendingTake then return end
    mails[pendingTake[1]].items[pendingTake[2]] = nil
    pendingTake = nil
    Fire("MAIL_INBOX_UPDATE")
end
local function Settle() serverBusy = false end
-- One take answered and settled, then the pace gap
local function Step() Ack(); Settle(); Pace() end
local function ResetMail(list)
    Fire("MAIL_CLOSED")  -- end any run a previous check left going
    mails, takes, pendingTake, serverBusy, dropped, timers = list, {}, nil, false, 0, {}
    mailboxOpen, InboxFrame.openMailID = true, 1
end

-- Blizzard's attachment buttons and tooltip function, so the hooks can be driven
local hooks, hookCount = {}, 0
for i = 1, 16 do
    local b = {id = i}
    function b:GetID() return self.id end
    function b:HookScript(script, fn)
        hooks[script] = hooks[script] or {}
        hooks[script][self.id] = fn
        hookCount = hookCount + 1
    end
    _G["OpenMailAttachmentButton" .. i] = b
end
local tooltipLines, tooltipOwner = {}, nil
GameTooltip = {
    GetOwner = function() return tooltipOwner end,
    AddLine = function(_, text) tooltipLines[#tooltipLines + 1] = text end,
    Show = function() end,
}
-- Blizzard's: SetOwner + SetInboxItem wipe the tooltip and refill it
function OpenMailAttachment_OnEnter(self)
    tooltipOwner, tooltipLines = self, {"item name"}
end
local secureHooks = 0
function hooksecurefunc(name, fn)
    local orig = _G[name]
    _G[name] = function(...) orig(...); fn(...) end
    secureHooks = secureHooks + 1
end
local shift, ctrl, alt = false, false, false
function IsShiftKeyDown() return shift end
function IsControlKeyDown() return ctrl end
function IsAltKeyDown() return alt end

LoadFile("UI/MailFrame/MailBulkTake.lua")
local MailBulkTake = ns:GetModule("MailBulkTake")
T.check("nothing hooked at file load", hookCount == 0 and secureHooks == 0)
Login()
T.check("every attachment button hooked at login", hooks.OnClick and hooks.OnClick[1] and hooks.OnClick[16])
Fire("MAIL_SHOW")
T.check("each button and the tooltip hooked exactly once", hookCount == 16 and secureHooks == 1)

print("Mail take:")
ResetMail({{items = {ORE, CLOTH, ORE, ORE}}})
shift = true
hooks.OnClick[3](_G.OpenMailAttachmentButton3, "RightButton")
shift = false
T.check("Shift+Right-Click takes the highest copy first", #takes == 1 and takes[1] == 4)
MailBulkTake:Start(1, 1)
T.check("a second click while running is ignored", #takes == 1)
Ack()
Pace()
T.check("server still busy after its answer: next take waits", #takes == 1 and dropped == 0)
Pace()
T.check("still busy: keeps waiting", #takes == 1 and dropped == 0)
Settle(); Pace()
T.check("server free: next copy taken", #takes == 2 and takes[2] == 3)
Step(); Step()
T.check("every copy taken, the other item left", #takes == 3 and takes[3] == 1 and mails[1].items[2] == CLOTH)
T.check("no take was ever dropped", dropped == 0)
T.check("run over", not MailBulkTake:IsRunning())

ResetMail({{items = {ORE, ORE, ORE, ORE, ORE, ORE, ORE, ORE, ORE, ORE, ORE, ORE}}})
MailBulkTake:Start(1, 5)
for _ = 1, 12 do Step() end
T.check("a 12-attachment mail is emptied of that item", #takes == 12 and next(mails[1].items) == nil)

ResetMail({{items = {ORE, ORE}}})
hooks.OnClick[1](_G.OpenMailAttachmentButton1, "RightButton")
T.check("plain right-click is Blizzard's, not ours", #takes == 0)
shift, ctrl = true, true
hooks.OnClick[1](_G.OpenMailAttachmentButton1, "RightButton")
shift, ctrl = false, false
T.check("Ctrl+Shift+Right-Click is not ours", #takes == 0)
shift = true
hooks.OnClick[1](_G.OpenMailAttachmentButton1, "LeftButton")
shift = false
T.check("Shift+Left-Click (chat link) is not ours", #takes == 0)

ResetMail({{items = {ORE, ORE}, cod = 500}})
MailBulkTake:Start(1, 1)
T.check("COD mail: nothing taken", #takes == 0)

ResetMail({{items = {ORE, ORE, ORE}}})
MailBulkTake:Start(1, 1)
Fire("UI_ERROR_MESSAGE", 3, ERR_INV_FULL)
Step()
T.check("bags full: stops after the refused take", #takes == 1 and not MailBulkTake:IsRunning())

ResetMail({{items = {ORE, ORE, ORE}}})
MailBulkTake:Start(1, 1)
Fire("MAIL_FAILED", ORE)
Step()
T.check("a failed take ends the run", #takes == 1 and not MailBulkTake:IsRunning())

ResetMail({{items = {ORE, ORE}}})
MailBulkTake:Start(1, 1)
Stall()
T.check("no answer: the run times out", not MailBulkTake:IsRunning())

ResetMail({{items = {ORE, ORE, ORE}}})
MailBulkTake:Start(1, 1)
Ack(); Settle()
OnlyTimeouts()  -- the answered first take's 3 s timeout fires late
T.check("an answered take's timeout never ends the run", MailBulkTake:IsRunning())
Pace()
T.check("and the next take still goes out", #takes == 2)

ResetMail({{items = {ORE, ORE, ORE}}})
MailBulkTake:Start(1, 1)
Ack()
now = now + 2; Pace()
T.check("server busy, deadline not yet passed: still waiting", MailBulkTake:IsRunning() and #takes == 1)
now = now + 2; Pace()
T.check("server stays busy past the deadline: run ends", not MailBulkTake:IsRunning())
T.check("so the shortcut works again", MailBulkTake:CanStart(1))
Settle()

-- The server deletes an emptied mail; the next mail slides into its index while
-- the open-mail index still matches
ResetMail({{items = {ORE}, sender = "Bob"}, {items = {ORE, ORE}, sender = "Ann"}})
MailBulkTake:Start(1, 1)
Ack(); Settle()
table.remove(mails, 1)
Pace()
T.check("the mail that slid into its place is never touched", #takes == 1 and #mails[1].items == 2)
T.check("run ended", not MailBulkTake:IsRunning())

ResetMail({{items = {ORE, ORE}}})
MailBulkTake:Start(1, 1)
Fire("MAIL_CLOSED")
T.check("mailbox closed: run ends", not MailBulkTake:IsRunning())

ResetMail({{items = {ORE, ORE, ORE}}})
MailBulkTake:Start(1, 1)
mails[1].items[2] = nil  -- taken by hand meanwhile
Step()
T.check("an attachment already gone is skipped", #takes == 2 and takes[2] == 1)
Step()

ResetMail({{items = {ORE, ORE}}})
settings.bankMailBulkMove = false
MailBulkTake:Start(1, 1)
settings.bankMailBulkMove = true
T.check("setting off: nothing taken", #takes == 0)

print("Mail hint:")
-- Hovering: Blizzard rebuilds the tooltip every frame through OnEnter
local function HoverFrames(button, frames)
    local b = _G["OpenMailAttachmentButton" .. button]
    for _ = 1, frames do OpenMailAttachment_OnEnter(b, button) end
    return tooltipLines[#tooltipLines]
end
ResetMail({{items = {ORE, CLOTH, ORE}}})
T.check("2+ copies: hint shown", HoverFrames(1, 1) == "HINT_MAIL_BULK_TAKE")
T.check("hint survives Blizzard's per-frame rebuild", HoverFrames(1, 5) == "HINT_MAIL_BULK_TAKE" and #tooltipLines == 2)
T.check("a single copy: no hint", HoverFrames(2, 2) == "item name")
mails[1].cod = 100
T.check("COD mail: no hint", HoverFrames(1, 2) == "item name")

T.finish("bulk bank move and bulk mail take")
