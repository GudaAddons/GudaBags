local addonName, ns = ...

-- AuctionSell: which bag items the auction house will take, and right-click to
-- list on the old (legacy) auction house window.
--
-- The modern auction house (Retail, WoW: Forever) already puts a right-clicked
-- bag item up for sale: Blizzard's container button click handler does it, and
-- our buttons keep that handler. The legacy AuctionFrame (TBC Anniversary,
-- Classic Era) has no such path, so a right-click there falls through to "use
-- item" and equips gear. ItemButton's PreClick/OnClick hooks route a plain
-- right-click here instead, for items the auction house will accept.

local AuctionSell = {}
ns:RegisterModule("AuctionSell", AuctionSell)

local Constants = ns.Constants
local ITEM_CLASS = Constants.ITEM_CLASS

-- One reusable ItemLocation for the modern validity check (no per-call table).
local IsSellItemValid = C_AuctionHouse and C_AuctionHouse.IsSellItemValid
local DoesItemExist = C_Item and C_Item.DoesItemExist
local scratchLocation = nil
if IsSellItemValid and DoesItemExist and ItemLocation and ItemLocation.CreateFromBagAndSlot then
    scratchLocation = ItemLocation:CreateFromBagAndSlot(0, 1)
    if not scratchLocation.SetBagAndSlot then
        scratchLocation = nil
    end
end

function AuctionSell:IsModernOpen()
    return AuctionHouseFrame and AuctionHouseFrame:IsShown() or false
end

function AuctionSell:IsLegacyOpen()
    return AuctionFrame and AuctionFrame:IsShown() or false
end

-- Can this bag item be listed? The modern auction house answers authoritatively;
-- the legacy one has no API for it, so bound, quest and temporary (conjured)
-- items are treated as not listable.
function AuctionSell:IsAuctionable(itemData, bagID, slot)
    if not itemData or not itemData.itemID then return false end

    if scratchLocation and self:IsModernOpen() and bagID and slot then
        scratchLocation:SetBagAndSlot(bagID, slot)
        if not DoesItemExist(scratchLocation) then return false end
        return IsSellItemValid(scratchLocation, false) and true or false
    end

    if itemData.isBound then return false end
    if itemData.isQuestItem or itemData.isQuestStarter then return false end
    if itemData.classID == ITEM_CLASS.QUEST then return false end
    if itemData.hasDuration then return false end
    return true
end

-- Should a plain right-click on this bag item list it on the legacy window?
function AuctionSell:ShouldInterceptRightClick(itemData)
    if InCombatLockdown() then return false end
    if not self:IsLegacyOpen() then return false end
    -- A vendor window takes the right-click (sell) as usual
    if MerchantFrame and MerchantFrame:IsShown() then return false end
    if not itemData or not itemData.itemID then return false end
    if not Constants.IsPlayerBagID(itemData.bagID) then return false end
    return self:IsAuctionable(itemData, itemData.bagID, itemData.slot)
end

-- Put a bag item into the legacy window's Create Auction slot, switching to the
-- Auctions tab first (the only tab with that slot).
function AuctionSell:PlaceFromBag(bagID, slot)
    if InCombatLockdown() or not self:IsLegacyOpen() then return end
    if AuctionFrameAuctions and not AuctionFrameAuctions:IsShown() and AuctionFrameTab3 then
        AuctionFrameTab3:Click()
    end
    ClearCursor()
    C_Container.PickupContainerItem(bagID, slot)
    if ClickAuctionSellItemButton then
        ClickAuctionSellItemButton()
    end
    -- Anything still on the cursor (an item the slot held before) goes back
    ClearCursor()
end
