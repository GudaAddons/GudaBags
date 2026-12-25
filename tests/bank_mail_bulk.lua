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

local handlers = {}
ns:RegisterModule("Events", {
    Register = function(_, event, fn, owner) handlers[event] = handlers[event] or {}; handlers[event][owner] = fn end,
    UnregisterAll = function(_, owner) for _, byOwner in pairs(handlers) do byOwner[owner] = nil end end,
})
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
-- Mail and trade shortcuts closed: their windows are not open at the bank
ns:RegisterModule("MailBulkSend", {HINT_KEY = "HINT_MAIL_BULK", CanStart = function() return false end})
ns:RegisterModule("TradeBulkAdd", {HINT_KEY = "HINT_TRADE_BULK", CanStart = function() return false end})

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
T.check("bag item hints 'to bank'", BagStacks:GetBulkHintKey(BankBulkMove, {bagID = 1}) == "HINT_BANK_BULK_DEPOSIT")
T.check("bank item hints 'to bags'", BagStacks:GetBulkHintKey(BankBulkMove, {bagID = 6}) == "HINT_BANK_BULK_WITHDRAW")
T.check("mail/trade keep their fixed hint", BagStacks:GetBulkHintKey({HINT_KEY = "X"}, {bagID = 0}) == "X")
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
function GetInboxHeaderInfo(i) local m = mails[i]; return nil, nil, "Bob", "Ore", 0, m and m.cod or 0 end
function GetInboxItem(i, a)
    local itemID = mails[i] and mails[i].items[a]
    if itemID then return "item", itemID, "icon", 1 end
end
function GetInboxItemLink() return nil end
-- A take lands only when the server answers (Ack)
local pendingTake
function TakeInboxItem(i, a) takes[#takes + 1] = a; pendingTake = {i, a} end
local function Ack()
    if not pendingTake then return end
    mails[pendingTake[1]].items[pendingTake[2]] = nil
    pendingTake = nil
    Fire("MAIL_INBOX_UPDATE")
end
local function ResetMail(list)
    mails, takes, pendingTake, timers = list, {}, nil, {}
    mailboxOpen, InboxFrame.openMailID = true, 1
end

-- Blizzard's attachment buttons, so the hooks can be driven. Created only after
-- the first MAIL_SHOW, as on WoW: Forever where Blizzard_MailFrame loads on demand.
local hooks, hookCount = {}, 0
local function CreateAttachmentButtons()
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
end
local tooltipLines, tooltipOwner = {}, nil
GameTooltip = {
    GetOwner = function() return tooltipOwner end,
    AddLine = function(_, text) tooltipLines[#tooltipLines + 1] = text end,
    Show = function() end,
}
local shift, ctrl, alt = false, false, false
function IsShiftKeyDown() return shift end
function IsControlKeyDown() return ctrl end
function IsAltKeyDown() return alt end

LoadFile("UI/MailFrame/MailBulkTake.lua")
local MailBulkTake = ns:GetModule("MailBulkTake")
timers = {}
Fire("MAIL_SHOW")              -- our handler runs before Blizzard's mail UI exists
T.check("no buttons yet: nothing hooked", hookCount == 0)
CreateAttachmentButtons()      -- Blizzard_MailFrame loads during the same MAIL_SHOW
FlushTimers()
T.check("buttons that appear after MAIL_SHOW get hooked", hooks.OnClick and hooks.OnClick[1] and hooks.OnEnter[16])
Fire("ADDON_LOADED", "Blizzard_MailFrame")
Fire("MAIL_SHOW"); FlushTimers()
T.check("each button hooked only once", hookCount == 32)

print("Mail take:")
ResetMail({{items = {ORE, CLOTH, ORE, ORE}}})
shift = true
hooks.OnClick[3](_G.OpenMailAttachmentButton3, "RightButton")
shift = false
T.check("Shift+Right-Click starts with the first copy", #takes == 1 and takes[1] == 1)
MailBulkTake:Start(1, 1)
T.check("a second click while running is ignored", #takes == 1)
Ack()
T.check("next copy only after the server's answer", #takes == 2 and takes[2] == 3)
Ack(); Ack()
T.check("every copy taken, the other item left", #takes == 3 and mails[1].items[2] == CLOTH)
T.check("run over", not MailBulkTake:IsRunning())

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
Ack()
T.check("bags full: stops after the refused take", #takes == 1 and not MailBulkTake:IsRunning())

ResetMail({{items = {ORE, ORE}}})
MailBulkTake:Start(1, 1)
FlushTimers()
T.check("no answer: the run times out", not MailBulkTake:IsRunning())

ResetMail({{items = {ORE, ORE}}})
MailBulkTake:Start(1, 1)
Fire("MAIL_CLOSED")
T.check("mailbox closed: run ends", not MailBulkTake:IsRunning())

ResetMail({{items = {ORE, ORE, ORE}}})
MailBulkTake:Start(1, 1)
mails[1].items[2] = nil  -- taken by hand meanwhile
Ack()
T.check("an attachment already gone is skipped", #takes == 2 and takes[2] == 3)
Ack()

ResetMail({{items = {ORE, ORE}}})
settings.bankMailBulkMove = false
MailBulkTake:Start(1, 1)
settings.bankMailBulkMove = true
T.check("setting off: nothing taken", #takes == 0)

print("Mail hint:")
local function HintFor(button)
    tooltipLines, tooltipOwner = {}, _G["OpenMailAttachmentButton" .. button]
    hooks.OnEnter[button](tooltipOwner)
    return tooltipLines[1]
end
ResetMail({{items = {ORE, CLOTH, ORE}}})
T.check("2+ copies: hint shown", HintFor(1) == "HINT_MAIL_BULK_TAKE")
T.check("a single copy: no hint", HintFor(2) == nil)
mails[1].cod = 100
T.check("COD mail: no hint", HintFor(1) == nil)

T.finish("bulk bank move and bulk mail take")
