local addonName, ns = ...

-- Shared builder for the footer toggles of class-specific bags (Warlock soul bags,
-- Hunter quivers/ammo pouches). Each toggle hides its bags in single/split view and
-- its items in category view; only the bag types, setting, art and strings differ.
local SpecialBagToggle = {}
ns:RegisterModule("Footer.SpecialBagToggle", SpecialBagToggle)

local Constants = ns.Constants
local L = ns.L

local Theme = ns:GetModule("Theme")
local Database = ns:GetModule("Database")

-- Stand-in for classes or flavors without the bag type, so footer code can call it
-- unconditionally. IsVisible is true so BuildDisplayOrder never drops those bags.
local function RegisterStub(moduleName)
    ns:RegisterModule(moduleName, {
        Init = function() return nil end,
        Show = function() end,
        Hide = function() end,
        SetAnchor = function() end,
        SetCallback = function() end,
        IsVisible = function() return true end,
        GetButton = function() return nil end,
        UpdateState = function() end,
    })
end

local function IsCategoryView()
    return (Database:GetSetting("bagViewType") or "single") == "category"
end

local function GetHiddenBags()
    return Database:GetSetting("hiddenBags") or {}
end

local function SetHiddenBags(hiddenBags)
    Database:SetSetting("hiddenBags", hiddenBags)
end

-- config.enabled: false registers the no-op stub instead
-- config.buttonName: global name of the footer button
-- config.icon: button texture path
-- config.bagTypes: BagClassifier types this toggle owns, e.g. { "quiver", "ammo" }
-- config.hideItemsSetting: setting that hides these items in category view
-- config.activeBorderColor: { r, g, b } border while the bags/items are shown
-- config.titleKey, hideCategoryKey, showCategoryKey, hideBagsKey, showBagsKey: locale keys
function SpecialBagToggle:Register(moduleName, config)
    if not config.enabled then
        RegisterStub(moduleName)
        return
    end

    local module = {}
    ns:RegisterModule(moduleName, module)

    local button = nil
    local onToggle = nil
    local mainBagFrame = nil

    local function IsItemsVisible()
        return not Database:GetSetting(config.hideItemsSetting)
    end

    local function GetBagIDs()
        local BagClassifier = ns:GetModule("BagFrame.BagClassifier")
        local BagScanner = ns:GetModule("BagScanner")
        if not BagClassifier or not BagScanner then return {} end

        local bags = BagScanner:GetCachedBags()
        local classified = BagClassifier:ClassifyBags(bags, false)
        local result = {}
        for _, bagType in ipairs(config.bagTypes) do
            for _, bagID in ipairs(classified[bagType] or {}) do
                table.insert(result, bagID)
            end
        end
        return result
    end

    local function IsAnyBagVisible()
        local bagIDs = GetBagIDs()
        if #bagIDs == 0 then return false end

        local hiddenBags = GetHiddenBags()
        for _, bagID in ipairs(bagIDs) do
            if not hiddenBags[bagID] then
                return true
            end
        end
        return false
    end

    local function SetBagsShown(shown)
        local bagIDs = GetBagIDs()
        local hiddenBags = GetHiddenBags()

        for _, bagID in ipairs(bagIDs) do
            if shown then
                hiddenBags[bagID] = nil
            else
                hiddenBags[bagID] = true
            end
        end

        SetHiddenBags(hiddenBags)
    end

    function module:Init(parent)
        -- Store reference to main BagFrame (parent's parent is the main frame)
        mainBagFrame = parent:GetParent()

        local bagSlotSize = Constants.BAG_SLOT_SIZE
        button = CreateFrame("Button", config.buttonName, parent, "BackdropTemplate")
        button:SetSize(bagSlotSize, bagSlotSize)
        button:EnableMouse(true)
        button:RegisterForClicks("LeftButtonUp", "RightButtonUp")

        button:SetBackdrop({
            bgFile = "Interface\\Buttons\\WHITE8x8",
            edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
            edgeSize = 8,
            insets = {left = 2, right = 2, top = 2, bottom = 2},
        })
        button:SetBackdropColor(Theme:Color("buttonBg", 0.15, 0.15, 0.15, 0.7))
        button:SetBackdropBorderColor(Theme:Color("buttonBorder", 0.4, 0.4, 0.4, 0.7))

        local icon = button:CreateTexture(nil, "ARTWORK")
        icon:SetSize(18, 18)
        icon:SetPoint("CENTER")
        icon:SetTexture(config.icon)
        button.icon = icon

        local highlight = button:CreateTexture(nil, "HIGHLIGHT")
        highlight:SetAllPoints()
        highlight:SetTexture("Interface\\Buttons\\ButtonHilight-Square")
        highlight:SetBlendMode("ADD")

        button:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_TOP")
            GameTooltip:SetText(L[config.titleKey])
            if IsCategoryView() then
                if IsItemsVisible() then
                    GameTooltip:AddLine(L[config.hideCategoryKey], 0.7, 0.7, 0.7)
                else
                    GameTooltip:AddLine(L[config.showCategoryKey], 0.7, 0.7, 0.7)
                end
            else
                if IsAnyBagVisible() then
                    GameTooltip:AddLine(L[config.hideBagsKey], 0.7, 0.7, 0.7)
                else
                    GameTooltip:AddLine(L[config.showBagsKey], 0.7, 0.7, 0.7)
                end
            end
            GameTooltip:Show()

            if not IsCategoryView() and IsAnyBagVisible() then
                local ItemButton = ns:GetModule("ItemButton")
                local BagClassifier = ns:GetModule("BagFrame.BagClassifier")
                if ItemButton and BagClassifier and mainBagFrame and mainBagFrame.container then
                    local hiddenBags = GetHiddenBags()
                    for _, bagID in ipairs(GetBagIDs()) do
                        if hiddenBags[bagID] ~= true then
                            ItemButton:HighlightBagSlots(bagID, mainBagFrame.container)
                        end
                    end
                end
            end
        end)

        button:SetScript("OnLeave", function()
            GameTooltip:Hide()

            local ItemButton = ns:GetModule("ItemButton")
            if ItemButton and mainBagFrame and mainBagFrame.container then
                ItemButton:ResetAllAlpha(mainBagFrame.container)
            end
        end)

        button:SetScript("OnClick", function(self)
            if IsCategoryView() then
                -- Category view has no per-bag sections, so the toggle hides the items instead
                local wasVisible = IsItemsVisible()
                Database:SetSetting(config.hideItemsSetting, wasVisible)
                module:UpdateState()

                if onToggle then
                    onToggle(not wasVisible)
                end
            else
                local newValue = not IsAnyBagVisible()
                SetBagsShown(newValue)
                module:UpdateState()

                -- Footer bag slots mirror hiddenBags
                local BagSlots = ns:GetModule("Footer.BagSlots")
                if BagSlots then
                    BagSlots:UpdateAllVisualStates()
                end

                if onToggle then
                    onToggle(newValue)
                end
            end
        end)

        return button
    end

    function module:SetAnchor(anchorTo)
        if not button then return end
        button:ClearAllPoints()
        button:SetPoint("LEFT", anchorTo, "RIGHT", 1, 0)
    end

    function module:Show()
        if button then
            button:Show()
        end
    end

    function module:Hide()
        if button then
            button:Hide()
        end
    end

    function module:UpdateState()
        if not button then return end
        local isActive
        if IsCategoryView() then
            isActive = IsItemsVisible()
        else
            isActive = IsAnyBagVisible()
        end

        if isActive then
            local color = config.activeBorderColor
            button:SetBackdropBorderColor(color[1], color[2], color[3], 1)
            button.icon:SetDesaturated(false)
            button.icon:SetAlpha(1.0)
        else
            button:SetBackdropBorderColor(Theme:Color("buttonBorder", 0.4, 0.4, 0.4, 0.7))
            button.icon:SetDesaturated(true)
            button.icon:SetAlpha(0.4)
        end
    end

    function module:SetCallback(callback)
        onToggle = callback
    end

    function module:IsVisible()
        -- Bag-level visibility even in category view: BuildDisplayOrder must keep these
        -- bags so empty-slot counting works; item hiding is config.hideItemsSetting's job
        return IsAnyBagVisible()
    end

    function module:GetButton()
        return button
    end
end
