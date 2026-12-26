-- GudaBags Bulk Bank Move
-- Shift+Right-Click an item while the bank is open to move every copy of it
-- between bags and bank:
--   * a bag item sends every copy in the bags to the bank view on screen
--     (character, or warband on Retail)
--   * a bank item brings every copy in that bank (all of its bags / tabs) to the bags
--
-- The click is intercepted in UI/ItemButton.lua's PreClick (same mechanism as the
-- bulk mail and bulk trade shortcuts, target chosen by BagStacks:GetBulkTarget())
-- and lands here via BankBulkMove:Start(). The moves fire in one pass, like the
-- search bar's Transfer button: UseContainerItem routes each stack to the other
-- side, and the client refuses what no longer fits with its own error.
--
-- Unlike mail and trade, nothing leaves the player, so protected and soulbound
-- items move too. A stack still in transit is skipped (the client reports it
-- locked), so a second click before the first lands never moves anything twice.

local addonName, ns = ...

local BankBulkMove = {}
ns:RegisterModule("BankBulkMove", BankBulkMove)

local Constants = ns.Constants
local Database = ns:GetModule("Database")

local C_Container_UseContainerItem = C_Container.UseContainerItem

local HINT_DEPOSIT = "HINT_BANK_BULK_DEPOSIT"
local HINT_WITHDRAW = "HINT_BANK_BULK_WITHDRAW"

-- The containers holding every copy that moves with a click on bagID, and whether
-- they are the carried bags. nil for anything else (keyring, guild bank, mail).
local function SourceContainers(bagID)
    if Constants.IsPlayerBagID(bagID) then return Constants.BAG_IDS, true end
    if Constants.IsBankBagID(bagID) then return Constants.BANK_BAG_IDS, false end
    if Constants.IsWarbandTabID(bagID) then return Constants.WARBAND_BANK_TAB_IDS, false end
    return nil
end

local function IsBankOpen()
    local BankScanner = ns:GetModule("BankScanner")
    return BankScanner ~= nil and BankScanner:IsBankOpen()
end

local function CanMoveFrom(bagID)
    if not Database:GetSetting("bankMailBulkMove") then return false end
    if InCombatLockdown() then return false end
    if not IsBankOpen() then return false end
    return SourceContainers(bagID) ~= nil
end

function BankBulkMove:CanStart(itemData)
    return itemData ~= nil and CanMoveFrom(itemData.bagID)
end

function BankBulkMove:GetHintKey(itemData)
    if itemData and Constants.IsPlayerBagID(itemData.bagID) then
        return HINT_DEPOSIT
    end
    return HINT_WITHDRAW
end

function BankBulkMove:Start(itemID, itemLink, bagID)
    if not itemID or not CanMoveFrom(bagID) then return end

    local BagStacks = ns:GetModule("BagStacks")
    local containers, fromBags = SourceContainers(bagID)
    -- Into the bank view on screen; out of the bank the client always picks the bags
    local bankType = fromBags and BagStacks:GetBankDepositType() or nil

    -- An item already on the cursor would be swapped into the first stack's slot
    if CursorHasItem() then
        ClearCursor()
    end

    -- Every ready stack, protected and soulbound included: nothing leaves the player
    for _, stack in ipairs(BagStacks:CollectStacks(itemID, containers)) do
        C_Container_UseContainerItem(stack.bagID, stack.slot, nil, bankType)
    end
end

return BankBulkMove
