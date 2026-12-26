-- GudaBags Bulk Trade Add
-- Shift+Right-Click a bag item while trading to put every copy of it across the
-- bags into the free trade slots, largest stacks first.
--
-- The click is intercepted in UI/ItemButton.lua's PreClick (same mechanism as the
-- bulk mail intercept, target chosen by BagStacks:GetBulkTarget()) and lands here
-- via TradeBulkAdd:Start(). Unlike bulk mail nothing is irreversible: the items
-- only sit in the trade window until both players accept, so there is no popup.
--
-- Unlike a mail attachment, an item placed in the trade window STAYS in its bag
-- slot (locked) until the trade completes, so success is read from the trade
-- slots, never from the bag.

local addonName, ns = ...

local TradeBulkAdd = {}
ns:RegisterModule("TradeBulkAdd", TradeBulkAdd)


local L = ns.L
local Constants = ns.Constants
local Database = ns:GetModule("Database")
local Events = ns:GetModule("Events")

-- WoW: Forever has no global GetItemInfo; resolved in Compatibility/API.lua.
local GetItemInfo = ns.GetItemInfo
local C_Container_GetContainerItemInfo = C_Container.GetContainerItemInfo
local C_Container_PickupContainerItem = C_Container.PickupContainerItem

-- Slot 7 (MAX_TRADE_ITEMS) is Blizzard's "Will not be traded" enchant slot and is
-- never filled here; only slots 1..MAX_TRADABLE_ITEMS change hands.
local function MaxTradable()
    return MAX_TRADABLE_ITEMS or 6
end

-- A placement is confirmed by the server (TRADE_PLAYER_ITEM_CHANGED). If some
-- never confirm (refused late, trade closed, lag), report after this long anyway.
-- The timeout is armed before anything is placed, so it also clears isRunning if
-- the fill itself errors.
local CONFIRM_TIMEOUT = 3

-- One fill at a time. A click while a fill awaits confirmation is ignored
-- silently (no "busy" message).
local isRunning = false
local runToken = 0

-- Current fill: what was placed and where, for the summary.
local fill = nil

local function IsTradeOpen()
    return _G.TradeFrame and _G.TradeFrame:IsShown() or false
end

local function IsTradeSlotFilled(i)
    local name, texture = GetTradePlayerItemInfo(i)
    return name ~= nil or texture ~= nil
end

local function FreeTradeSlots()
    local free = {}
    for i = 1, MaxTradable() do
        if not IsTradeSlotFilled(i) then
            free[#free + 1] = i
        end
    end
    return free
end

-------------------------------------------------
-- Preconditions
-------------------------------------------------

-- Tooltip hint shown while this shortcut would run
function TradeBulkAdd:GetHintKey()
    return "HINT_TRADE_BULK"
end

-- Cheap predicate used by BagStacks:GetBulkTarget() (PreClick intercept and the
-- tooltip hint): false whenever the shortcut is not applicable, so a stray
-- Shift+Right-Click elsewhere keeps Blizzard's split-stack behavior. Deliberately
-- ignores isRunning: a click during a fill must still be intercepted (and then
-- ignored), not fall through to the split-stack frame. Only bag items are claimed:
-- the copies come from the bags, and a bank item must reach the bank move instead.
function TradeBulkAdd:CanStart(itemData)
    if itemData and not Constants.IsPlayerBagID(itemData.bagID) then return false end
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
-- Summary
-------------------------------------------------

local function Finish(report)
    local done = fill
    fill = nil
    isRunning = false
    runToken = runToken + 1  -- retire this fill's timeout
    Events:UnregisterAll("TradeBulkAdd")

    if not (report and done) then return end

    -- Placed stacks whose trade slot never filled were refused after all.
    local added, addedStacks, skipped = 0, 0, done.refused
    for _, a in ipairs(done.placed) do
        if IsTradeSlotFilled(a.tradeSlot) then
            added = added + a.stack.count
            addedStacks = addedStacks + 1
        else
            skipped = skipped + 1
        end
    end

    if addedStacks > 0 then
        ns:Print(string.format(L["TRADE_BULK_ADDED"], added, done.name, addedStacks))
    end
    if done.leftover > 0 then
        ns:Print(string.format(L["TRADE_BULK_LEFTOVER"], done.leftover))
    end
    if skipped > 0 then
        ns:Print(string.format(L["TRADE_BULK_UNTRADABLE"], skipped))
    end
end

local function OnTradeItemChanged()
    if not fill then return end
    for _, a in ipairs(fill.placed) do
        if not IsTradeSlotFilled(a.tradeSlot) then return end
    end
    Finish(true)
end

-- Trade cancelled mid-fill: nothing to report.
local function OnTradeClosed()
    Finish(false)
end

-------------------------------------------------
-- Entry point
-------------------------------------------------

function TradeBulkAdd:Start(itemID, itemLink)
    if not itemID or isRunning then return end
    if not self:CanStart() then return end

    -- Every tradable stack across the bags (shared exclusions: Data/BagStacks.lua).
    local stacks = ns:GetModule("BagStacks"):CollectTransferable(itemID)
    if #stacks == 0 then return end

    local freeSlots = FreeTradeSlots()
    if #freeSlots == 0 then
        ns:Print(L["TRADE_BULK_FULL"])
        return
    end

    local assignments, leftover = self:Plan(stacks, freeSlots)

    isRunning = true
    fill = {
        name = itemLink or (GetItemInfo(itemID)) or tostring(itemID),
        placed = {},
        refused = 0,
        leftover = leftover,
    }
    runToken = runToken + 1
    local token = runToken
    C_Timer.After(CONFIRM_TIMEOUT, function()
        if token == runToken then Finish(true) end
    end)
    Events:Register("TRADE_PLAYER_ITEM_CHANGED", OnTradeItemChanged, "TradeBulkAdd")
    Events:Register("TRADE_CLOSED", OnTradeClosed, "TradeBulkAdd")

    -- An item already on the cursor would be swapped into the first stack's bag slot.
    if CursorHasItem() then
        ClearCursor()
    end

    for _, a in ipairs(assignments) do
        -- Re-check the slot still holds what we planned to trade before acting on it.
        local info = C_Container_GetContainerItemInfo(a.stack.bagID, a.stack.slot)
        if info and info.itemID == itemID and not info.isLocked then
            C_Container_PickupContainerItem(a.stack.bagID, a.stack.slot)
            ClickTradeButton(a.tradeSlot)
            if CursorHasItem() then
                -- Refused (soulbound etc.): put it back rather than leave it on the cursor.
                ClearCursor()
                fill.refused = fill.refused + 1
            else
                fill.placed[#fill.placed + 1] = a
            end
        else
            fill.refused = fill.refused + 1
        end
    end

    -- Nothing placed: report now rather than after the timeout.
    if #fill.placed == 0 then
        Finish(true)
    else
        OnTradeItemChanged()  -- already confirmed (no server round trip needed)
    end
end

return TradeBulkAdd
