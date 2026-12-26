-- GudaBags Bag Stacks
-- Shared ground for the Shift+Right-Click bulk shortcuts (bulk mail:
-- UI/MailFrame/MailBulkSend.lua, bulk trade: UI/TradeBulkAdd.lua, bulk bank move:
-- UI/BankBulkMove.lua):
--   * CollectStacks — every stack of one item in a set of containers, the one
--     slot walk behind the bank move and CollectTransferable
--   * CollectTransferable — every stack of one item that may be handed to
--     someone else, so mail and trade honour the same exclusions
--   * GetBulkTarget — which shortcut a Shift+Right-Click would run right now, so
--     the click intercept and the tooltip hint can never disagree
--   * IsSlotReadyToMove, GetBankDepositType — used by the search bar's Transfer
--     button (bags and bank); the bank move shares both through CollectStacks and
--     its deposit

local addonName, ns = ...

local BagStacks = {}
ns:RegisterModule("BagStacks", BagStacks)

local Constants = ns.Constants
local Database = ns:GetModule("Database")

local C_Container_GetContainerNumSlots = C_Container.GetContainerNumSlots
local C_Container_GetContainerItemInfo = C_Container.GetContainerItemInfo

-- True when a slot's info still shows itemID and the stack isn't mid-move.
-- Transfers work from the last scan, which a second click before the rescan would
-- otherwise trust: the slot may by then hold another item, or the same one already
-- on its way. The one "ready to move" test, for single slots and the slot walk.
local function IsReady(info, itemID)
    return info ~= nil and info.itemID == itemID and not info.isLocked
end

function BagStacks:IsSlotReadyToMove(bagID, slot, itemID)
    return IsReady(C_Container_GetContainerItemInfo(bagID, slot), itemID)
end

-- Every ready stack of itemID in containers, in container order:
-- { { bagID, slot, count }, ... }. accept(info), when given, can turn a stack down.
function BagStacks:CollectStacks(itemID, containers, accept)
    local stacks = {}
    if not itemID then return stacks end
    for _, bagID in ipairs(containers) do
        local numSlots = C_Container_GetContainerNumSlots(bagID) or 0
        for slot = 1, numSlots do
            local info = C_Container_GetContainerItemInfo(bagID, slot)
            if IsReady(info, itemID) and (not accept or accept(info)) then
                stacks[#stacks + 1] = {
                    bagID = bagID,
                    slot = slot,
                    count = info.stackCount or 1,
                }
            end
        end
    end
    return stacks
end

-- Mirrors the exclusion rules used by AutoVendorJunk (UI/BagFrame.lua): the
-- addon's protection (Database:IsItemProtected) is honoured, and soulbound stacks
-- are skipped where the client reports them (isBound is absent on older clients;
-- when present it spares a doomed move).
local function IsTransferable(info)
    return not info.isBound and not Database:IsItemProtected(info.itemID)
end

-- Every stack of itemID in the bags that may be handed to someone else.
-- BAG_IDS, not PLAYER_BAG_MIN..PLAYER_BAG_MAX: that range stops at 4 and so skips
-- the Retail reagent bag (5), which lives in its own Constants.REAGENT_BAG. The
-- PreClick intercepts have no such limit, so a reagent-bag item would have its
-- native click suppressed and then find zero stacks here — a silent no-op.
function BagStacks:CollectTransferable(itemID)
    return self:CollectStacks(itemID, Constants.BAG_IDS, IsTransferable)
end

-- The bankType UseContainerItem needs to send a bag item into the bank view the
-- player is looking at: the warband bank when its view is shown (Retail), else
-- nil, which the client reads as the character bank. Shared by the search bar's
-- Transfer button and the bulk bank move, so both deposit into the same bank.
function BagStacks:GetBankDepositType()
    if not ns.IsRetail then return nil end
    local BankFooter = ns:GetModule("BankFrame.BankFooter")
    if BankFooter and BankFooter:GetCurrentBankType() == "warband" then
        return Enum.BankType.Account
    end
    return nil
end

-- Bulk shortcuts in priority order. Each module exposes CanStart(itemData),
-- Start(itemID, link, bagID) and GetHintKey(itemData). Mail and trade only claim
-- items in the bags, so a bank item always falls through to the bank move. Looked
-- up per call: those modules load after this file.
local BULK_TARGETS = { "MailBulkSend", "TradeBulkAdd", "BankBulkMove" }

-- The bulk module a Shift+Right-Click on itemData would run right now, or nil.
-- Called from every Shift+Right-Click PreClick and every item tooltip, so it
-- allocates nothing.
function BagStacks:GetBulkTarget(itemData)
    for i = 1, #BULK_TARGETS do
        local module = ns:GetModule(BULK_TARGETS[i])
        if module and module:CanStart(itemData) then
            return module
        end
    end
    return nil
end

return BagStacks
