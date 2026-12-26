-- Harness: Shift+Right-Click bulk trade add (UI/TradeBulkAdd.lua + Data/BagStacks.lua).
-- Drives the real modules against a simulated bag / cursor / trade window that
-- behaves like the live client: an item placed in trade STAYS in its bag slot
-- (locked) and the trade slot only fills when the server answers
-- (TRADE_PLAYER_ITEM_CHANGED). Covers largest-first, slots 1-6 only (never 7),
-- leftovers, refused stacks, lag/timeouts and the bulk target resolver.

local Stubs = dofile(os.getenv("GUDABAGS_PATH") .. "/tests/stubs.lua")
local ns, LoadFile = Stubs.NewAddon()
local T = Stubs.NewChecker()

local ITEM, OTHER = 2589, 2592  -- two cloth itemIDs

-- Simulated world -----------------------------------------------------------
local bags, trade, pendingTrade, cursor, printed
local settings = {tradeBulkAdd = true}
local lockedItems = {}
local inCombat = false
local tradeShown = true
local mailOpen = false
local failNextPickup = false

local function Reset(bagContents, tradeContents)
    bags, trade, pendingTrade, cursor, printed = {}, {}, {}, nil, {}
    for bagID, slots in pairs(bagContents) do
        bags[bagID] = {size = slots.size or 16}
        for slot, item in pairs(slots) do
            if type(slot) == "number" then bags[bagID][slot] = item end
        end
    end
    for slot, item in pairs(tradeContents or {}) do trade[slot] = item end
end

-- Timers only run when the test flushes them, so "before the server answers"
-- is observable.
local timers = {}
C_Timer.After = function(_, fn) timers[#timers + 1] = fn end
local function FlushTimers()
    local due = timers
    timers = {}
    for _, fn in ipairs(due) do fn() end
end

local handlers = {}
ns:RegisterModule("Events", {
    Register = function(_, event, fn, owner) handlers[event] = handlers[event] or {}; handlers[event][owner] = fn end,
    UnregisterAll = function(_, owner) for _, byOwner in pairs(handlers) do byOwner[owner] = nil end end,
})
local function Fire(event, ...)
    for _, fn in pairs(handlers[event] or {}) do fn(event, ...) end
end

C_Container.GetContainerNumSlots = function(bagID) return bags[bagID] and bags[bagID].size or 0 end
C_Container.GetContainerItemInfo = function(bagID, slot)
    local item = bags[bagID] and bags[bagID][slot]
    if not item then return nil end
    return {itemID = item.itemID, stackCount = item.count, isBound = item.isBoundFlag,
            isLocked = item.isLocked or item.inTrade}
end
C_Container.PickupContainerItem = function(bagID, slot)
    if failNextPickup then failNextPickup = false; error("simulated client error") end
    cursor = {item = bags[bagID][slot], bagID = bagID, slot = slot}
end
function ClickTradeButton(i)
    -- Soulbound items are refused and stay on the cursor. Accepted items stay in
    -- their bag slot, locked; the trade slot fills when the server answers.
    if cursor and not cursor.item.soulbound and not trade[i] then
        cursor.item.inTrade = true
        pendingTrade[i] = cursor.item
        cursor = nil
    end
end
local function ServerAck()
    for i, item in pairs(pendingTrade) do
        trade[i] = item
        pendingTrade[i] = nil
        Fire("TRADE_PLAYER_ITEM_CHANGED", i)
    end
end
function CursorHasItem() return cursor ~= nil end
function ClearCursor() cursor = nil end
function GetTradePlayerItemInfo(i)
    if trade[i] then return "Cloth", "icon" end
end
function InCombatLockdown() return inCombat end
TradeFrame = {IsShown = function() return tradeShown end}
MAX_TRADABLE_ITEMS = 6

ns.Constants = {BAG_IDS = {0, 1}, IsPlayerBagID = function(id) return id == 0 or id == 1 end}
ns.GetItemInfo = function() return "Cloth" end
function ns:Print(msg) printed[#printed + 1] = msg end
ns:RegisterModule("Database", {
    GetSetting = function(_, key) return settings[key] end,
    IsItemProtected = function(_, itemID) return lockedItems[itemID] or false end,
})
ns:RegisterModule("MailBulkSend", {GetHintKey = function() return "HINT_MAIL_BULK" end, CanStart = function() return mailOpen end})

LoadFile("Data/BagStacks.lua")
LoadFile("UI/TradeBulkAdd.lua")
local BagStacks = ns:GetModule("BagStacks")
local TradeBulkAdd = ns:GetModule("TradeBulkAdd")

local function Stack(count, extra)
    local s = {itemID = ITEM, count = count}
    for k, v in pairs(extra or {}) do s[k] = v end
    return s
end
local function Printed(key)
    for _, msg in ipairs(printed) do if msg == key then return true end end
    return false
end
local function BagCount(itemID)
    local n = 0
    for _, bag in pairs(bags) do
        for slot, item in pairs(bag) do
            if type(slot) == "number" and item.itemID == itemID then n = n + 1 end
        end
    end
    return n
end

-- Cases ---------------------------------------------------------------------
print("Overflow fills free slots 1-6, largest stacks first:")
Reset({
    [0] = {Stack(5), Stack(20), Stack(3), Stack(20), {itemID = OTHER, count = 20}},
    [1] = {Stack(12), Stack(1), Stack(20), Stack(7), Stack(9)},
}, {[2] = {itemID = OTHER, count = 1}, [7] = {itemID = OTHER, count = 1}})
TradeBulkAdd:Start(ITEM, "[Linen Cloth]")
T.check("nothing reported before the server answers", #printed == 0)
TradeBulkAdd:Start(ITEM, "[Linen Cloth]")
T.check("second click while waiting is ignored silently", #printed == 0)
ServerAck()
T.check("slot 2 left as it was", trade[2].itemID == OTHER)
T.check("slot 7 never touched", trade[7].itemID == OTHER)
local counts = {}
for _, i in ipairs({1, 3, 4, 5, 6}) do counts[#counts + 1] = trade[i] and trade[i].count or 0 end
T.check("five largest went in, biggest first (got " .. table.concat(counts, ",") .. ")",
    table.concat(counts, ",") == "20,20,20,12,9")
T.check("traded stacks stay in their bag slots, like the live client", BagCount(ITEM) == 9)
T.check("other items never touched", bags[0][5].itemID == OTHER)
T.check("summary printed once the server answered", Printed("TRADE_BULK_ADDED"))
T.check("leftover reported", Printed("TRADE_BULK_LEFTOVER"))
T.check("nothing reported untradable", not Printed("TRADE_BULK_UNTRADABLE"))
T.check("cursor is empty afterwards", cursor == nil)
FlushTimers()
T.check("late timeout does not report twice", #printed == 2)

print("Ties keep bag order:")
local a, b, c = {count = 5, id = "a"}, {count = 5, id = "b"}, {count = 9, id = "c"}
local plan, leftover = TradeBulkAdd:Plan({a, b, c}, {4, 6})
T.check("largest first, then the earlier of two equal stacks",
    plan[1].stack == c and plan[2].stack == a and plan[2].tradeSlot == 6)
T.check("one left over", leftover == 1)

print("Exclusions:")
Reset({[0] = {
    Stack(10),
    Stack(10, {isBoundFlag = true}),      -- soulbound, client reports it
    Stack(10, {soulbound = true}),        -- soulbound, older client without isBound
    Stack(10, {isLocked = true}),         -- client-locked (pending move)
}})
TradeBulkAdd:Start(ITEM)
ServerAck()
T.check("tradable stack went in", trade[1] and trade[1].count == 10 and not trade[1].soulbound)
T.check("only one stack in the trade", trade[2] == nil)
T.check("refused stack still in its bag slot, unlocked", bags[0][3].soulbound and not bags[0][3].inTrade)
T.check("tradable stack added", Printed("TRADE_BULK_ADDED"))
T.check("refused stack reported untradable", Printed("TRADE_BULK_UNTRADABLE"))

Reset({[0] = {Stack(10)}})
lockedItems[ITEM] = true
TradeBulkAdd:Start(ITEM)
T.check("GudaBags-locked item is never added", next(pendingTrade) == nil and #printed == 0)
lockedItems[ITEM] = nil

print("Server never confirms:")
Reset({[0] = {Stack(10), Stack(4)}})
TradeBulkAdd:Start(ITEM)
T.check("nothing reported yet", #printed == 0)
FlushTimers()
T.check("timeout reports the unconfirmed stacks as untradable",
    Printed("TRADE_BULK_UNTRADABLE") and not Printed("TRADE_BULK_ADDED"))
Reset({[0] = {Stack(10)}})
TradeBulkAdd:Start(ITEM)
ServerAck()
T.check("next click works again after a timeout", Printed("TRADE_BULK_ADDED"))

print("Trade closed mid-fill:")
Reset({[0] = {Stack(10)}})
TradeBulkAdd:Start(ITEM)
Fire("TRADE_CLOSED")
FlushTimers()
T.check("nothing reported", #printed == 0)
Reset({[0] = {Stack(10)}})
TradeBulkAdd:Start(ITEM)
ServerAck()
T.check("next click works again", Printed("TRADE_BULK_ADDED"))

print("An error mid-fill never leaves the shortcut stuck:")
Reset({[0] = {Stack(10)}})
failNextPickup = true
T.check("the error surfaces", not pcall(TradeBulkAdd.Start, TradeBulkAdd, ITEM))
FlushTimers()
Reset({[0] = {Stack(10)}})
TradeBulkAdd:Start(ITEM)
ServerAck()
T.check("next click works again", Printed("TRADE_BULK_ADDED"))

print("Full trade window:")
Reset({[0] = {Stack(10)}}, {{itemID = OTHER}, {itemID = OTHER}, {itemID = OTHER},
    {itemID = OTHER}, {itemID = OTHER}, {itemID = OTHER}})
TradeBulkAdd:Start(ITEM)
T.check("no free slots message", Printed("TRADE_BULK_FULL"))
T.check("item untouched", not bags[0][1].inTrade and next(pendingTrade) == nil)
T.check("slot 7 still not used", trade[7] == nil)

print("Preconditions:")
T.check("available while trading", TradeBulkAdd:CanStart())
settings.tradeBulkAdd = false
T.check("off when the setting is off", not TradeBulkAdd:CanStart())
settings.tradeBulkAdd = true
tradeShown = false
T.check("off when the trade window is closed", not TradeBulkAdd:CanStart())
tradeShown = true
inCombat = true
T.check("off in combat", not TradeBulkAdd:CanStart())
inCombat = false
-- Trading beside a banker: a bank item must fall through to the bank move
T.check("claims a bag item", TradeBulkAdd:CanStart({bagID = 1}))
T.check("never claims a bank item", not TradeBulkAdd:CanStart({bagID = -1}))

print("Bulk target resolver (click intercept + tooltip hint):")
T.check("trade while trading", BagStacks:GetBulkTarget() == TradeBulkAdd)
mailOpen = true
T.check("mail first when its window is open", BagStacks:GetBulkTarget():GetHintKey() == "HINT_MAIL_BULK")
mailOpen, tradeShown = false, false
T.check("nothing otherwise, so Blizzard's split-stack stays", BagStacks:GetBulkTarget() == nil)
tradeShown = true
T.check("trade exposes its hint key", TradeBulkAdd:GetHintKey() == "HINT_TRADE_BULK")

T.finish("bulk trade add fills trade slots 1-6 safely")
