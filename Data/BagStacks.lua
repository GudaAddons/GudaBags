-- GudaBags Bag Stacks
-- Shared ground for the Shift+Right-Click bulk shortcuts (bulk mail:
-- UI/MailFrame/MailBulkSend.lua, bulk trade: UI/TradeBulkAdd.lua, bulk bank move:
-- UI/BankBulkMove.lua):
--   * CollectTransferable — every stack of one item that may be handed to
--     someone else, so mail and trade honour the same exclusions
--   * GetBulkTarget / GetBulkHintKey — which shortcut a Shift+Right-Click would
--     run right now, so the click intercept and the tooltip hint can never disagree
--   * IsSlotReadyToMove, GetBankDepositType — used by the search bar's Transfer
--     button (bags and bank) and the bulk bank move

local addonName, ns = ...

local BagStacks = {}
ns:RegisterModule("BagStacks", BagStacks)

local Constants = ns.Constants
local Database = ns:GetModule("Database")

local C_Container_GetContainerNumSlots = C_Container.GetContainerNumSlots
local C_Container_GetContainerItemInfo = C_Container.GetContainerItemInfo

-- True when the slot still holds itemID and isn't mid-move. Transfers work from the
-- last scan, which a second click before the rescan would otherwise trust: the slot
-- may by then hold another item, or the same one already on its way.
function BagStacks:IsSlotReadyToMove(bagID, slot, itemID)
    local info = C_Container_GetContainerItemInfo(bagID, slot)
    return info ~= nil and info.itemID == itemID and not info.isLocked
end

-- Returns { { bagID, slot, count }, ... } in bag order. Mirrors the exclusion
-- rules used by AutoVendorJunk (UI/BagFrame.lua): the client's item lock and the
-- addon's protection (Database:IsItemProtected) are both honoured, and
-- soulbound stacks are skipped where the client reports them.
function BagStacks:CollectTransferable(itemID)
    local stacks = {}
    if not itemID then return stacks end

    -- BAG_IDS, not PLAYER_BAG_MIN..PLAYER_BAG_MAX: that range stops at 4 and so skips
    -- the Retail reagent bag (5), which lives in its own Constants.REAGENT_BAG. The
    -- PreClick intercepts have no such limit, so a reagent-bag item would have its
    -- native click suppressed and then find zero stacks here — a silent no-op.
    for _, bagID in ipairs(Constants.BAG_IDS) do
        local numSlots = C_Container_GetContainerNumSlots(bagID)
        for slot = 1, numSlots do
            local info = C_Container_GetContainerItemInfo(bagID, slot)
            -- isBound is absent on older clients; when present it lets us skip
            -- soulbound stacks up front instead of attempting a doomed move.
            if info and info.itemID == itemID
                and not info.isLocked
                and not info.isBound
                and not Database:IsItemProtected(info.itemID) then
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
-- Start(itemID, link, bagID) and either HINT_KEY or GetHintKey(itemData). Looked up
-- per call: those modules load after this file.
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

-- The tooltip hint for a bulk target: fixed for most, but the bank move says
-- which way the copies will go.
function BagStacks:GetBulkHintKey(target, itemData)
    if target.GetHintKey then return target:GetHintKey(itemData) end
    return target.HINT_KEY
end

return BagStacks
