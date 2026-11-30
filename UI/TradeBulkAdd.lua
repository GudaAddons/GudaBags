-- GudaBags Bulk Trade Add
-- Shift+Right-Click a bag item while trading to put every copy of it across the
-- bags into the free trade slots, largest stacks first.
--
-- The click is intercepted in UI/ItemButton.lua's PreClick (same mechanism as the
-- bulk mail intercept) and lands here via TradeBulkAdd:Start(). Unlike bulk mail
-- nothing is irreversible: the items only sit in the trade window until both
-- players accept, so there is no confirmation popup.

local addonName, ns = ...

local TradeBulkAdd = {}
ns:RegisterModule("TradeBulkAdd", TradeBulkAdd)

local L = ns.L
local Database = ns:GetModule("Database")

-- WoW: Forever has no global GetItemInfo; resolved in Compatibility/API.lua.
local GetItemInfo = ns.GetItemInfo

-- Slot 7 (MAX_TRADE_ITEMS) is Blizzard's "Will not be traded" enchant slot and is
-- never filled here; only slots 1..MAX_TRADABLE_ITEMS change hands.
local function MaxTradable()
    return MAX_TRADABLE_ITEMS or 6
end

-- Placing an item is client-side but not guaranteed to read back on the very next
-- line, so the result is verified after a short settle (same as bulk mail).
local SETTLE_DELAY = 0.2

-- One fill at a time. A fill lasts SETTLE_DELAY, so a second click during it is
-- simply ignored (no "busy" message).
local isRunning = false

local function IsTradeOpen()
    return _G.TradeFrame and _G.TradeFrame:IsShown() or false
end

local function FreeTradeSlots()
    local free = {}
    for i = 1, MaxTradable() do
        local name, texture = GetTradePlayerItemInfo(i)
        if not name and not texture then
            free[#free + 1] = i
        end
    end
    return free
end

-------------------------------------------------
-- Preconditions
-------------------------------------------------

-- Cheap predicate used by ItemButton's PreClick and the tooltip hint: it must be
-- false whenever the shortcut is not applicable, so a stray Shift+Right-Click
-- elsewhere keeps Blizzard's split-stack behavior. Deliberately ignores
-- isRunning: a click during a fill must still be intercepted (and then ignored),
-- not fall through to the split-stack frame.
function TradeBulkAdd:CanStart()
    if not Database:GetSetting("tradeBulkAdd") then return false end
    if InCombatLockdown() then return false end
    return IsTradeOpen()
end

-------------------------------------------------
-- Planning (pure; covered by tests/trade_bulk.lua)
-------------------------------------------------

-- Pair stacks with free trade slots, largest stacks first so the most items fit.
-- Ties keep bag order (table.sort is not stable, so the original index breaks them).
-- Returns the assignments { { stack, tradeSlot }, ... } and the number of stacks
-- that did not fit.
function TradeBulkAdd:Plan(stacks, freeSlots)
    local order = {}
    for i, entry in ipairs(stacks) do
        order[i] = { entry = entry, index = i }
    end
    table.sort(order, function(a, b)
        if a.entry.count ~= b.entry.count then
            return a.entry.count > b.entry.count
        end
        return a.index < b.index
    end)

    local assignments = {}
    for i, item in ipairs(order) do
        if i > #freeSlots then break end
        assignments[i] = { stack = item.entry, tradeSlot = freeSlots[i] }
    end
    return assignments, #stacks - #assignments
end

-------------------------------------------------
-- Execution
-------------------------------------------------

local function Verify(itemID, name, assignments, leftover)
    isRunning = false

    -- A stack still sitting in its bag slot never went in (soulbound or otherwise
    -- untradable), so count it as skipped instead of assuming success.
    local added, addedStacks, skipped = 0, 0, 0
    for _, a in ipairs(assignments) do
        local info = C_Container.GetContainerItemInfo(a.stack.bagID, a.stack.slot)
        if info and info.itemID == itemID then
            skipped = skipped + 1
        else
            added = added + a.stack.count
            addedStacks = addedStacks + 1
        end
    end

    if addedStacks > 0 then
        ns:Print(string.format(L["TRADE_BULK_ADDED"], added, name, addedStacks))
    end
    if leftover > 0 then
        ns:Print(string.format(L["TRADE_BULK_LEFTOVER"], leftover))
    end
    if skipped > 0 then
        ns:Print(string.format(L["TRADE_BULK_UNTRADABLE"], skipped))
    end
end

-------------------------------------------------
-- Entry point
-------------------------------------------------

function TradeBulkAdd:Start(itemID, itemLink)
    if not itemID or isRunning then return end
    if not self:CanStart() then return end

    -- Every tradable stack across the bags (shared exclusions: Data/BagStacks.lua).
    local stacks = ns:GetModule("BagStacks"):Collect(itemID)
    if #stacks == 0 then return end

    local freeSlots = FreeTradeSlots()
    if #freeSlots == 0 then
        ns:Print(L["TRADE_BULK_FULL"])
        return
    end

    local assignments, leftover = self:Plan(stacks, freeSlots)
    local name = itemLink or (GetItemInfo(itemID)) or tostring(itemID)

    isRunning = true
    -- An item already on the cursor would be swapped into the first stack's bag slot.
    if CursorHasItem() then
        ClearCursor()
    end

    for _, a in ipairs(assignments) do
        -- Verify the slot still holds what we planned to trade before acting on it.
        local info = C_Container.GetContainerItemInfo(a.stack.bagID, a.stack.slot)
        if info and info.itemID == itemID and not info.isLocked then
            C_Container.PickupContainerItem(a.stack.bagID, a.stack.slot)
            ClickTradeButton(a.tradeSlot)
            -- Refused (soulbound etc.): put it back rather than leave it on the cursor.
            -- Verify counts it as skipped because it is still in its bag slot.
            if CursorHasItem() then
                ClearCursor()
            end
        end
    end

    C_Timer.After(SETTLE_DELAY, function()
        Verify(itemID, name, assignments, leftover)
    end)
end

return TradeBulkAdd
