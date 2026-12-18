local addonName, ns = ...

local SpecialBagToggle = ns:GetModule("Footer.SpecialBagToggle")

-- Quiver/Ammo bags exist in Classic Era and TBC only (Hunter class feature).
-- Retail removed quivers, ammo pouches, and ammunition in Cataclysm (4.0).
local _, playerClass = UnitClass("player")
local Expansion = ns:GetModule("Expansion")

SpecialBagToggle:Register("Footer.QuiverBag", {
    enabled = playerClass == "HUNTER" and Expansion and Expansion.Features and Expansion.Features.HasQuiverBags,
    buttonName = "GudaBagsQuiverBagButton",
    icon = "Interface\\AddOns\\GudaBags\\Assets\\quiver.png",
    bagTypes = { "quiver", "ammo" },
    hideItemsSetting = "hideQuiverItems",
    activeBorderColor = { 0.7, 0.5, 0.2 },  -- Brown/leather
    titleKey = "QUIVERBAG",
    hideCategoryKey = "CLICK_HIDE_QUIVER_CATEGORY",
    showCategoryKey = "CLICK_SHOW_QUIVER_CATEGORY",
    hideBagsKey = "CLICK_HIDE_QUIVERBAG",
    showBagsKey = "CLICK_SHOW_QUIVERBAG",
})
