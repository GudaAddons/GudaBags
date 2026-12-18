local addonName, ns = ...

local SpecialBagToggle = ns:GetModule("Footer.SpecialBagToggle")

-- Soul bags exist in Classic Era and TBC (Warlock class feature)
local _, playerClass = UnitClass("player")

SpecialBagToggle:Register("Footer.SoulBag", {
    enabled = playerClass == "WARLOCK",
    buttonName = "GudaBagsSoulBagButton",
    icon = "Interface\\AddOns\\GudaBags\\Assets\\soul.png",
    bagTypes = { "soul" },
    hideItemsSetting = "hideSoulItems",
    activeBorderColor = { 0.5, 0.3, 0.8 },  -- Purple
    titleKey = "SOULBAG",
    hideCategoryKey = "CLICK_HIDE_SOUL_CATEGORY",
    showCategoryKey = "CLICK_SHOW_SOUL_CATEGORY",
    hideBagsKey = "CLICK_HIDE_SOULBAG",
    showBagsKey = "CLICK_SHOW_SOULBAG",
})
