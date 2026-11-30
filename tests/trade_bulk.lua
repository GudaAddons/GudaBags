-- Harness: Shift+Right-Click bulk trade add (UI/TradeBulkAdd.lua + Data/BagStacks.lua).
-- Drives the real modules against a simulated bag / cursor / trade window:
-- largest stacks first, only free slots 1-6 (never slot 7), leftovers and
-- refused stacks reported, the shared exclusions honoured.

local Stubs = dofile(os.getenv("GUDABAGS_PATH") .. "/tests/stubs.lua")
local ns, LoadFile = Stubs.NewAddon()
local T = Stubs.NewChecker()

local ITEM, OTHER = 2589, 2592  -- two cloth itemIDs

-- Simulated world -----------------------------------------------------------
local bags, trade, cursor, printed
local settings = {tradeBulkAdd = true, autoLockSetItems = false}
local lockedItems = {}
local inCombat = false
local tradeShown = true

local function Reset(bagContents, tradeContents)
    bags, trade, cursor, printed = {}, {}, nil, {}
    for bagID, slots in pairs(bagContents) do
        bags[bagID] = {size = slots.size or 16}
        for slot, item in pairs(slots) do
            if type(slot) == "number" then bags[bagID][slot] = item end
        end
    end
    for slot, item in pairs(tradeContents or {}) do trade[slot] = item end
end

C_Container.GetContainerNumSlots = function(bagID) return bags[bagID] and bags[bagID].size or 0 end
C_Container.GetContainerItemInfo = function(bagID, slot)
    local item = bags[bagID] and bags[bagID][slot]
    if not item then return nil end
    return {itemID = item.itemID, stackCount = item.count, isBound = item.isBoundFlag,
            isLocked = item.isLocked}
end
C_Container.PickupContainerItem = function(bagID, slot)
    cursor = {item = bags[bagID][slot], bagID = bagID, slot = slot}
    bags[bagID][slot] = nil
end
function ClickTradeButton(i)
    -- Soulbound items are refused by the trade slot and stay on the cursor
    if cursor and not cursor.item.soulbound and not trade[i] then
        trade[i] = cursor.item
        cursor = nil
    end
end
function CursorHasItem() return cursor ~= nil end
function ClearCursor()
    if cursor then bags[cursor.bagID][cursor.slot] = cursor.item end
    cursor = nil
end
function GetTradePlayerItemInfo(i)
    if trade[i] then return "Cloth", "icon" end
end
function InCombatLockdown() return inCombat end
TradeFrame = {IsShown = function() return tradeShown end}
MAX_TRADABLE_ITEMS = 6

ns.Constants = {BAG_IDS = {0, 1}}
ns.GetItemInfo = function() return "Cloth" end
function ns:Print(msg) printed[#printed + 1] = msg end
ns:RegisterModule("Database", {
    GetSetting = function(_, key) return settings[key] end,
    IsItemLocked = function(_, itemID) return lockedItems[itemID] or false end,
})
ns:RegisterModule("EquipmentSets", {IsInSet = function() return false end})

LoadFile("Data/BagStacks.lua")
LoadFile("UI/TradeBulkAdd.lua")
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
T.check("slot 2 left as it was", trade[2].itemID == OTHER)
T.check("slot 7 never touched", trade[7].itemID == OTHER)
local counts = {}
for _, i in ipairs({1, 3, 4, 5, 6}) do counts[#counts + 1] = trade[i] and trade[i].count or 0 end
T.check("five largest went in, biggest first (got " .. table.concat(counts, ",") .. ")",
    table.concat(counts, ",") == "20,20,20,12,9")
T.check("four smaller stacks stay in the bags", BagCount(ITEM) == 4)
T.check("other items never touched", bags[0][5].itemID == OTHER)
T.check("summary printed", Printed("TRADE_BULK_ADDED"))
T.check("leftover reported", Printed("TRADE_BULK_LEFTOVER"))
T.check("nothing reported untradable", not Printed("TRADE_BULK_UNTRADABLE"))
T.check("cursor is empty afterwards", cursor == nil)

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
T.check("tradable stack went in", trade[1] and trade[1].count == 10 and not trade[1].soulbound)
T.check("only one stack in the trade", trade[2] == nil)
T.check("refused stack is back in its bag slot", bags[0][3] and bags[0][3].soulbound)
T.check("refused stack reported untradable", Printed("TRADE_BULK_UNTRADABLE"))

Reset({[0] = {Stack(10)}})
lockedItems[ITEM] = true
TradeBulkAdd:Start(ITEM)
T.check("GudaBags-locked item is never added", trade[1] == nil and #printed == 0)
lockedItems[ITEM] = nil

print("Full trade window:")
Reset({[0] = {Stack(10)}}, {{itemID = OTHER}, {itemID = OTHER}, {itemID = OTHER},
    {itemID = OTHER}, {itemID = OTHER}, {itemID = OTHER}})
TradeBulkAdd:Start(ITEM)
T.check("no free slots message", Printed("TRADE_BULK_FULL"))
T.check("item stays in the bags", bags[0][1] and bags[0][1].itemID == ITEM)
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

T.finish("bulk trade add fills trade slots 1-6 safely")
