local addonName, ns = ...

-- Helpers shared by the item bars (TrackedBar, QuestBar). Both bars show bag
-- items on their own buttons, outside the item-button pool, so they read the
-- bags and draw cooldowns themselves; keeping one copy here stops the two from
-- drifting apart.
local ItemBarShared = {}
ns:RegisterModule("ItemBarShared", ItemBarShared)

local Constants = ns.Constants
local ItemButton = ns:GetModule("ItemButton")

-- Constants.BAG_IDS, not a 0..NUM_BAG_SLOTS loop: that bound skips the Retail
-- reagent bag (bag 5).
function ItemBarShared.FindItemInBags(itemID)
    for _, bagID in ipairs(Constants.BAG_IDS) do
        local numSlots = C_Container.GetContainerNumSlots(bagID)
        for slot = 1, numSlots do
            local info = C_Container.GetContainerItemInfo(bagID, slot)
            if info and info.itemID == itemID then
                return bagID, slot, info
            end
        end
    end
    return nil, nil, nil
end

-- Fills the caller's index tables (itemID -> total count / first bag+slot) in
-- one pass over every slot. The caller owns the tables so each bar keeps its
-- own refresh timing and nothing is allocated per build.
function ItemBarShared.BuildBagIndex(indexCount, indexBag, indexSlot)
    wipe(indexCount)
    wipe(indexBag)
    wipe(indexSlot)
    for _, bagID in ipairs(Constants.BAG_IDS) do
        local numSlots = C_Container.GetContainerNumSlots(bagID)
        for slot = 1, numSlots do
            local info = C_Container.GetContainerItemInfo(bagID, slot)
            local itemID = info and info.itemID
            if itemID then
                indexCount[itemID] = (indexCount[itemID] or 0) + (info.stackCount or 1)
                -- Same first-match order as FindItemInBags
                if not indexBag[itemID] then
                    indexBag[itemID] = bagID
                    indexSlot[itemID] = slot
                end
            end
        end
    end
end

-- Rule 7: a GCD-length cooldown is never drawn on a bag item, so this goes
-- through ItemButton:IsGlobalCooldown() like every other bag-item cooldown.
function ItemBarShared.UpdateButtonCooldown(button, bagID, slot)
    if bagID and slot then
        local start, duration = C_Container.GetContainerItemCooldown(bagID, slot)
        if start and duration and duration > 0 and not ItemButton:IsGlobalCooldown(start, duration) then
            button.cooldown:SetCooldown(start, duration)
        else
            button.cooldown:Clear()
        end
    else
        button.cooldown:Clear()
    end
end

-- Region map for Masque, used at both initial registration and on live resize
-- (each bar's UpdateSize re-registers its buttons at the new size to re-apply
-- the skin).
function ItemBarShared.GetMasqueRegions(button)
    return {
        Icon = button.icon,
        Cooldown = button.cooldown,
        Count = button.count,
        Highlight = button.highlight,
        Normal = button:GetNormalTexture(),
    }
end
