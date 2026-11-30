-- GudaBags Bag Stacks
-- Finds every stack of one item across the player's bags that may be handed to
-- someone else. Shared by the bulk shortcuts (UI/MailFrame/MailBulkSend.lua,
-- UI/TradeBulkAdd.lua) so both honour the same exclusions.

local addonName, ns = ...

local BagStacks = {}
ns:RegisterModule("BagStacks", BagStacks)

local Constants = ns.Constants
local Database = ns:GetModule("Database")

-- Returns { { bagID, slot, count }, ... } in bag order. Mirrors the exclusion
-- rules used by AutoVendorJunk (UI/BagFrame.lua): the client's item lock, the
-- addon's own item locks and equipment-set protection are all honoured.
function BagStacks:Collect(itemID)
    local stacks = {}
    if not itemID then return stacks end

    local EquipSets = ns:GetModule("EquipmentSets")
    local autoLockSets = Database:GetSetting("autoLockSetItems")

    -- BAG_IDS, not PLAYER_BAG_MIN..PLAYER_BAG_MAX: that range stops at 4 and so skips
    -- the Retail reagent bag (5), which lives in its own Constants.REAGENT_BAG. The
    -- PreClick intercepts have no such limit, so a reagent-bag item would have its
    -- native click suppressed and then find zero stacks here — a silent no-op.
    for _, bagID in ipairs(Constants.BAG_IDS) do
        local numSlots = C_Container.GetContainerNumSlots(bagID)
        for slot = 1, numSlots do
            local info = C_Container.GetContainerItemInfo(bagID, slot)
            -- isBound is absent on older clients; when present it lets us skip
            -- soulbound stacks up front instead of attempting a doomed move.
            if info and info.itemID == itemID
                and not info.isLocked
                and not info.isBound
                and not Database:IsItemLocked(info.itemID)
                and not (autoLockSets and EquipSets and EquipSets:IsInSet(info.itemID)) then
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

return BagStacks
