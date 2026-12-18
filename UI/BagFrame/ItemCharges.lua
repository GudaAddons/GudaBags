local addonName, ns = ...

local ItemCharges = {}
ns:RegisterModule("BagFrame.ItemCharges", ItemCharges)

local Database = ns:GetModule("Database")

-- Shared by the bag and bank frames. Each frame owns its charges cache and
-- replaces the table on a full refresh, so the cache is passed in per call rather
-- than captured here.
--
-- Cache values: number (charges remaining), false (scanned, no charges), nil
-- (unknown). The `false` sentinel lets the reused-button refresh skip GetCharges
-- for non-charge items.

-- Resolved on first use and cached: the lookup sits on per-button hot paths.
local tooltipScannerCached
function ItemCharges.GetTooltipScanner()
    if tooltipScannerCached == nil then
        tooltipScannerCached = ns:GetModule("TooltipScanner") or false
    end
    return tooltipScannerCached or nil
end
local GetTooltipScanner = ItemCharges.GetTooltipScanner

-- Record the charges of a slot whose button was just (re)rendered via
-- ItemButton:SetItem.
function ItemCharges.CacheForSlot(cache, slotKey, bagID, slot)
    if not Database:GetSetting("showCharges") then
        cache[slotKey] = nil
        return
    end
    local TS = GetTooltipScanner()
    if not TS then
        cache[slotKey] = nil
        return
    end
    cache[slotKey] = TS:GetCharges(bagID, slot) or false
end

-- Repaint chargesText on a button whose item kept its identity but may have used
-- a charge (Wizard Oil, Sharpening Stone, ...). Free for slots known to have none.
function ItemCharges.RefreshReusedButton(cache, button, bagID, slot, slotKey)
    local cachedCharges = cache[slotKey]
    if cachedCharges == false then return end
    if not Database:GetSetting("showCharges") then return end
    local TS = GetTooltipScanner()
    if not TS then return end
    local newCharges = TS:GetCharges(bagID, slot) or false
    if newCharges == cachedCharges then return end
    cache[slotKey] = newCharges
    if button.chargesText then
        if type(newCharges) == "number" and newCharges > 0 then
            button.chargesText:SetText("x" .. newCharges)
            button.chargesText:Show()
        else
            button.chargesText:Hide()
        end
    end
end
