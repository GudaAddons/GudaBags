local addonName, ns = ...

local ItemButton = {}
ns:RegisterModule("ItemButton", ItemButton)

local Constants = ns.Constants
local Database = ns:GetModule("Database")
local Font = ns:GetModule("Font")
local Tooltip = ns:GetModule("Tooltip")
local Utils = ns:GetModule("Utils")

-- WoW: Forever has no global GetItemInfo/GetItemSpell -- they live only in
-- C_Item there. Compatibility/API.lua resolves whichever this client has;
-- cached as locals because SetItem runs per button.
local GetItemInfo = ns.GetItemInfo
local GetItemSpell = ns.GetItemSpell
-- Normalised in Compatibility/API.lua: C_Spell.GetSpellCooldown returns a table
-- where the global returned four values.
local GetSpellCooldown = ns.GetSpellCooldown

-------------------------------------------------
-- Upgrade arrow (Pawn / SimpleItemLevel compatibility)
-- Drawn on our own buttons using whichever advisor addon is present. Pawn
-- takes priority; SimpleItemLevel is the fallback. Pawn's verdict is cached,
-- budgeted, and invalidated by the Compatibility.Pawn module.
-------------------------------------------------

-- Pawn shows the green arrow on bags by reusing Blizzard's built-in bag
-- UpgradeIcon ("bags-greenarrow" atlas) -- so we use that to match Pawn. On
-- clients without that atlas, fall back to Pawn's own arrow texture.
local PAWN_ARROW_ATLAS = (C_Texture and C_Texture.GetAtlasInfo
    and C_Texture.GetAtlasInfo("bags-greenarrow")) and "bags-greenarrow" or nil
local PAWN_ARROW_TEXTURE = "Interface\\AddOns\\Pawn\\Textures\\UpgradeArrow"

-- Cosmetic marker: the client's purple four-corner frame. Both the atlas and
-- the API are probed because neither is guaranteed on Classic flavors; with
-- either missing the overlay texture is never created and every use no-ops.
local COSMETIC_ATLAS = (C_Texture and C_Texture.GetAtlasInfo
    and C_Texture.GetAtlasInfo("CosmeticIconFrame")) and "CosmeticIconFrame" or nil
local C_Item_IsCosmeticItem = C_Item and C_Item.IsCosmeticItem

local PawnCompat  -- resolved lazily to avoid load-order coupling

-- Weapon/armor check. Keyed on classID because GetItemInfo's itemType is
-- localized ("武器"/"Waffe"/...), so comparing it to English literals only
-- works on an enUS client. Falls back to the strings when classID is absent.
local ITEM_CLASS = ns.Constants.ITEM_CLASS
local function IsWeaponOrArmor(itemData)
    if itemData.classID then
        return itemData.classID == ITEM_CLASS.WEAPON
            or itemData.classID == ITEM_CLASS.ARMOR
    end
    return itemData.itemType == "Weapon" or itemData.itemType == "Armor"
end

-- Which addon says this item is an upgrade? Returns "pawn", "sil", or nil.
-- Pawn takes priority. Deliberately strict on classID (no itemType fallback):
-- an unresolved item must not get an arrow.
local function GetUpgradeArrowSource(itemData, isReadOnly)
    if ns.suspectDisabled and ns.suspectDisabled.upgrade then return nil end
    if isReadOnly or not itemData or not itemData.link then return nil end
    if not (itemData.classID == ITEM_CLASS.WEAPON
        or itemData.classID == ITEM_CLASS.ARMOR) then return nil end

    PawnCompat = PawnCompat or ns:GetModule("Compatibility.Pawn")
    if PawnCompat and PawnCompat:IsAvailable() then
        -- nil ("not sure yet") is handled inside the module, which refreshes
        -- the arrows once it resolves -- so treat anything but true as no arrow.
        return PawnCompat:GetUpgradeStatus(itemData.link) == true and "pawn" or nil
    end

    local sil = _G.SimpleItemLevel
    if sil and sil.API and sil.API.ItemIsUpgrade then
        return sil.API.ItemIsUpgrade(itemData.link) == true and "sil" or nil
    end
    return nil
end

-- Apply or clear the upgrade arrow on a button based on its current item.
-- Reads button.itemData / button.isReadOnly (both set in SetItem), so it can
-- also be called standalone by RefreshUpgradeArrows.
local function ApplyUpgradeArrow(button)
    if not button.upgradeArrow then return end
    local source = GetUpgradeArrowSource(button.itemData, button.isReadOnly)
    if source == "pawn" then
        if PAWN_ARROW_ATLAS then
            button.upgradeArrow:SetAtlas(PAWN_ARROW_ATLAS)
        else
            button.upgradeArrow:SetTexture(PAWN_ARROW_TEXTURE)
        end
        button.upgradeArrow:Show()
    elseif source == "sil" then
        button.upgradeArrow:SetAtlas("poi-door-arrow-up")
        button.upgradeArrow:Show()
    else
        button.upgradeArrow:Hide()
    end
end

-- CanIMogIt transmog icon. Invisible without CanIMogIt (retail-only addon).
-- Reads button.itemData like ApplyUpgradeArrow, so it can also be called
-- standalone by RefreshTransmogIcons.
local CIMICompat
local function GetCIMICompat()
    CIMICompat = CIMICompat or ns:GetModule("Compatibility.CanIMogIt")
    return CIMICompat
end

local function ApplyTransmogIcon(button)
    local compat = GetCIMICompat()
    if compat then compat:Decorate(button) end
end

-- Clears the icon but keeps the overlay on the pooled button for reuse.
local function HideTransmogIcon(button)
    local compat = GetCIMICompat()
    if compat then compat:Hide(button) end
end

-- Item Upgrade Quality Icons: same shape as the CanIMogIt pair above. That addon
-- only ever finds Blizzard's own container frames, so its icons have to be driven
-- from here or they never appear on our buttons at all.
local IUQICompat
local function GetIUQICompat()
    IUQICompat = IUQICompat or ns:GetModule("Compatibility.ItemUpgradeQualityIcons")
    return IUQICompat
end

local function ApplyUpgradeTrackIcon(button)
    local compat = GetIUQICompat()
    if compat then compat:Decorate(button) end
end

local function HideUpgradeTrackIcon(button)
    local compat = GetIUQICompat()
    if compat then compat:Hide(button) end
end

-- Crafting quality icon (Retail profession items).
-- itemData.craftingQualityAtlas is the exact bag-overlay atlas extracted from the
-- item link (see Data/ItemScanner.lua GetCraftingQualityAtlas) — this guarantees
-- the icon matches the tooltip, including War Within's new
-- "Professions-Icon-Quality-12-Tier{N}" family.
--
-- Lifted out of SetItem so it can be repainted on its own: where this icon sits,
-- how big it is and whether it shows at all can change with IUQI's options, none
-- of which involve any item changing.
--
-- Where IUQI is in play, this icon adopts IUQI's position and scale so the two
-- do not sit in different corners at different sizes, and yields outright on the
-- items IUQI itself decorates, since both are Professions-Quality dot atlases and
-- would otherwise stack -- the upgrade track being the more specific statement
-- about that item.
--
-- "In play" means equippable gear, and only that. IUQI never draws on a reagent
-- or a consumable, so there is nothing there to line up with, and inheriting a
-- position and size chosen for gear would move our icon for no reason. Those keep
-- our own top-left placement and our own sizing -- as does everything, when IUQI
-- is absent or its icons are switched off.
local function ApplyCraftingQualityIcon(button, size)
    local icon = button.craftingQualityIcon
    if not icon then return end

    local itemData = button.itemData
    local atlas = itemData and itemData.craftingQualityAtlas
    if not atlas then
        icon:Hide()
        return
    end

    local compat = GetIUQICompat()
    local followsIUQI = compat ~= nil
        and compat:IconsEnabled()
        and compat:AppliesTo(itemData)

    -- Same spot, same atlas family: the upgrade track is the more specific
    -- statement about the item, so it wins and the craft tier stands down.
    if followsIUQI and compat:IsDecorating(itemData) then
        icon:Hide()
        return
    end

    local base = size or button.currentSize or 32
    icon:ClearAllPoints()
    if not (followsIUQI and compat:ApplyIconGeometry(icon, button, base)) then
        local cqSize = math.max(20, math.floor(base * 0.54))
        icon:SetSize(cqSize, cqSize)
        icon:SetPoint("TOPLEFT", button, "TOPLEFT", -5, 5)
    end
    icon:SetAtlas(atlas, false)
    icon:Show()
end

-- Last line of defence for a missing icon.
--
-- ItemScanner already falls back through every source it has when it builds the
-- record, so a nil here means the item was still loading at scan time. Passing
-- that nil to SetItemButtonTexture hides the icon outright and clears hasItem --
-- a button that is present and clickable but looks like an empty slot. Try the
-- icon-only lookup (which answers for items whose full data hasn't arrived), then
-- ask the client to load the item so the GET_ITEM_INFO_RECEIVED repaint has
-- something to fire on, and show the question mark meanwhile so the slot at least
-- reads as occupied.
local UNRESOLVED_ICON = "Interface\\Icons\\INV_Misc_QuestionMark"

local function ResolveButtonIcon(itemData)
    if itemData.texture then return itemData.texture end

    local itemID = itemData.itemID
    if itemID then
        if C_Item and C_Item.GetItemIconByID then
            local icon = C_Item.GetItemIconByID(itemID)
            if icon then return icon end
        end
        if C_Item and C_Item.RequestLoadItemDataByID then
            C_Item.RequestLoadItemDataByID(itemID)
        end
    end

    return UNRESOLVED_ICON
end

-- Protect locked items from disenchant/milling/prospecting without tainting secure click chain
-- Uses overlay frames on protected buttons that eat clicks while spell targeting is active
local spellTargetingActive = false
local spellOverlayButtons = {}

local function CreateSpellOverlay(button)
    if button.spellOverlay then return button.spellOverlay end
    local overlay = CreateFrame("Button", nil, button)
    overlay:SetAllPoints()
    overlay:SetFrameLevel(button:GetFrameLevel() + 21)
    overlay:RegisterForClicks("LeftButtonUp", "RightButtonUp")
    overlay:SetScript("OnClick", function(self)
        local parent = self:GetParent()
        if parent.itemData and parent.itemData.itemID then
            local L = ns.L
            ns:Print(string.format(L["ITEM_LOCKED_CANNOT_DISENCHANT"], parent.itemData.link or parent.itemData.name or ""))
        end
    end)
    overlay:SetScript("OnEnter", function(self)
        local parent = self:GetParent()
        if parent:GetScript("OnEnter") then parent:GetScript("OnEnter")(parent) end
    end)
    overlay:SetScript("OnLeave", function(self)
        local parent = self:GetParent()
        if parent:GetScript("OnLeave") then parent:GetScript("OnLeave")(parent) end
    end)
    overlay:Hide()
    button.spellOverlay = overlay
    return overlay
end

local function UpdateSpellOverlay(button)
    if spellTargetingActive and button.itemData and button.itemData.itemID and Database:IsItemProtected(button.itemData.itemID) then
        local overlay = CreateSpellOverlay(button)
        overlay:SetFrameLevel(button:GetFrameLevel() + 21)
        overlay:Show()
        spellOverlayButtons[button] = true
    else
        if button.spellOverlay then
            button.spellOverlay:Hide()
        end
        spellOverlayButtons[button] = nil
    end
end

do
    local spellGuardFrame = CreateFrame("Frame")
    spellGuardFrame:Hide()
    spellGuardFrame:SetScript("OnUpdate", function(self)
        if not SpellIsTargeting() then
            -- Spell targeting ended, hide all overlays
            spellTargetingActive = false
            for button in pairs(spellOverlayButtons) do
                if button.spellOverlay then button.spellOverlay:Hide() end
            end
            wipe(spellOverlayButtons)
            self:Hide()
            return
        end
    end)

    local spellEventFrame = CreateFrame("Frame")
    spellEventFrame:RegisterEvent("CURRENT_SPELL_CAST_CHANGED")
    spellEventFrame:SetScript("OnEvent", function()
        if SpellIsTargeting() then
            spellTargetingActive = true
            -- Show overlays on all protected buttons
            local BagFrame = ns:GetModule("BagFrame")
            if BagFrame and BagFrame.RefreshLockIcons then BagFrame:RefreshLockIcons() end
            local BankFrame = ns:GetModule("BankFrame")
            if BankFrame and BankFrame.RefreshLockIcons then BankFrame:RefreshLockIcons() end
            spellGuardFrame:Show()
        end
    end)
end

local function RefreshAllLockIcons()
    local BagFrame = ns:GetModule("BagFrame")
    if BagFrame and BagFrame.RefreshLockIcons then
        BagFrame:RefreshLockIcons()
    end
    -- At a vendor, locked items are faded: protection changed, so re-judge them
    local SituationFade = ns:GetModule("SituationFade")
    if BagFrame and SituationFade and SituationFade:GetSituation() == "merchant" then
        BagFrame:ReapplyItemStates()
    end
    local BankFrame = ns:GetModule("BankFrame")
    if BankFrame and BankFrame.RefreshLockIcons then
        BankFrame:RefreshLockIcons()
    end
end

-- The one lock toggle, shared by Ctrl+Right-Click (item button OnClick hook and the
-- merchant overlay, which would otherwise eat the click) and the drag flyout's LOCK
-- target. Equipment set items toggle their set-protection exception instead of a
-- manual lock — a manual lock alone can never unprotect them.
local function ToggleItemProtection(itemID, itemRef)
    if not itemID then return end
    local L = ns.L
    itemRef = itemRef or ""
    if Database:GetSetting("autoLockSetItems") then
        local EquipSets = ns:GetModule("EquipmentSets")
        if EquipSets and EquipSets:IsInSet(itemID) then
            if Database:ToggleSetProtectionException(itemID) then
                ns:Print(string.format(L["ITEM_SET_PROTECTION_REMOVED"], itemRef))
            else
                ns:Print(string.format(L["ITEM_SET_PROTECTION_RESTORED"], itemRef))
            end
            RefreshAllLockIcons()
            return
        end
    end
    if Database:ToggleItemLock(itemID) then
        ns:Print(string.format(L["ITEM_LOCKED"], itemRef))
    else
        ns:Print(string.format(L["ITEM_UNLOCKED"], itemRef))
    end
    RefreshAllLockIcons()
end

local function ToggleButtonLock(button)
    local itemData = button.itemData
    if not itemData or not itemData.itemID then return end
    ToggleItemProtection(itemData.itemID, itemData.link or itemData.name)
end

function ItemButton:ToggleItemProtection(itemID, itemRef)
    ToggleItemProtection(itemID, itemRef)
end

-- Alt+Right-Click slot pin toggle, shared like ToggleButtonLock (requires GudaBags sort on Retail)
local function ToggleButtonPin(button)
    if ns.IsRetail and not Database:GetSetting("gudaSort") then
        return
    end
    local itemData = button.itemData
    if itemData and itemData.bagID ~= nil and itemData.slot and not itemData.isGuildBank then
        Database:TogglePinnedSlot(itemData.bagID, itemData.slot)
        local BagFrame = ns:GetModule("BagFrame")
        if BagFrame and BagFrame.RefreshPinIcons then
            BagFrame:RefreshPinIcons()
        end
        local BankFrame = ns:GetModule("BankFrame")
        if BankFrame and BankFrame.RefreshPinIcons then
            BankFrame:RefreshPinIcons()
        end
    end
end

-- Protect locked items from being sold at merchant
-- Uses overlay frames on protected buttons that intercept right-clicks while merchant is open
local merchantProtectionActive = false
local merchantOverlayButtons = {}

local function CreateMerchantOverlay(button)
    if button.merchantOverlay then return button.merchantOverlay end
    local overlay = CreateFrame("Button", nil, button)
    overlay:SetAllPoints()
    overlay:SetFrameLevel(button:GetFrameLevel() + 20)
    overlay:RegisterForClicks("RightButtonUp")
    overlay:SetScript("OnClick", function(self)
        local parent = self:GetParent()
        -- Modified clicks never sell, so let lock/pin toggles through
        if not parent.isReadOnly then
            if IsAltKeyDown() then
                ToggleButtonPin(parent)
                return
            end
            if IsControlKeyDown() then
                ToggleButtonLock(parent)
                return
            end
        end
        if parent.itemData and parent.itemData.itemID then
            local L = ns.L
            ns:Print(string.format(L["ITEM_LOCKED_CANNOT_SELL"], parent.itemData.link or parent.itemData.name or ""))
        end
    end)
    -- Forward non-right-click mouse events (tooltip, drag, etc.)
    overlay:SetScript("OnEnter", function(self)
        local parent = self:GetParent()
        if parent:GetScript("OnEnter") then parent:GetScript("OnEnter")(parent) end
    end)
    overlay:SetScript("OnLeave", function(self)
        local parent = self:GetParent()
        if parent:GetScript("OnLeave") then parent:GetScript("OnLeave")(parent) end
    end)
    overlay:Hide()
    button.merchantOverlay = overlay
    return overlay
end

local function UpdateMerchantOverlay(button)
    if merchantProtectionActive and button.itemData and button.itemData.itemID and Database:IsItemProtected(button.itemData.itemID) then
        local overlay = CreateMerchantOverlay(button)
        overlay:SetFrameLevel(button:GetFrameLevel() + 20)
        -- Let left-button input (pick up, drag, shift-link) reach the item below;
        -- the overlay only needs right-clicks. Not done in combat, so an overlay
        -- first shown in combat picks it up at the next out-of-combat update.
        if not overlay.leftPassThrough and overlay.SetPassThroughButtons and not InCombatLockdown() then
            overlay.leftPassThrough = pcall(overlay.SetPassThroughButtons, overlay, "LeftButton")
        end
        overlay:Show()
        merchantOverlayButtons[button] = true
    else
        if button.merchantOverlay then
            button.merchantOverlay:Hide()
        end
        merchantOverlayButtons[button] = nil
    end
end

-- Item overlays let left-button input through (so locked items can still be
-- moved at a vendor), which means a protected item can reach the cursor and be
-- dropped on the vendor window, where Blizzard sells whatever the cursor holds.
-- While that is the case, an add-on-owned catcher covers the vendor window and
-- puts the item back instead. Blizzard's merchant code is never hooked.
local sellCatcher
local cursorWatch = CreateFrame("Frame")

local function RejectCursorSale()
    local cursorType, itemID, link = GetCursorInfo()
    if cursorType == "item" and itemID then
        ns:Print(string.format(ns.L["ITEM_LOCKED_CANNOT_SELL"], link or select(2, GetItemInfo(itemID)) or ""))
    end
    ClearCursor()
    sellCatcher:Hide()
end

local function UpdateSellCatcher()
    -- No IsShown() check: MERCHANT_SHOW can reach us before Blizzard shows the
    -- frame, and a child of a hidden MerchantFrame is hidden anyway.
    if not merchantProtectionActive or not MerchantFrame then
        if sellCatcher then sellCatcher:Hide() end
        return
    end
    if not sellCatcher then return end
    local cursorType, itemID = GetCursorInfo()
    if cursorType == "item" and itemID and Database:IsItemProtected(itemID) then
        sellCatcher:SetFrameLevel(MerchantFrame:GetFrameLevel() + 100)
        sellCatcher:Show()
    else
        sellCatcher:Hide()
    end
end

-- Created up front (MerchantFrame is part of the base UI, loaded before addons)
-- so no frame is ever created in combat; MERCHANT_SHOW retries out of combat
-- only if MerchantFrame did not exist yet.
local function EnsureSellCatcher()
    if sellCatcher or not MerchantFrame or InCombatLockdown() then return end
    sellCatcher = CreateFrame("Frame", nil, MerchantFrame)
    sellCatcher:SetAllPoints(MerchantFrame)
    sellCatcher:EnableMouse(true)
    sellCatcher:SetScript("OnMouseUp", RejectCursorSale)
    sellCatcher:SetScript("OnReceiveDrag", RejectCursorSale)
    sellCatcher:Hide()
end
EnsureSellCatcher()

cursorWatch:SetScript("OnEvent", function(_, event)
    if event == "PLAYER_REGEN_ENABLED" then
        -- Overlays first shown in combat skipped SetPassThroughButtons; apply it now
        RefreshAllLockIcons()
        return
    end
    UpdateSellCatcher()
end)

-- Watched only while a vendor is open. CURSOR_CHANGED is not on every client;
-- ITEM_LOCK_CHANGED (fired on pickup and put-down) covers it.
local function SetCursorWatch(enabled)
    if enabled then
        EnsureSellCatcher()
        cursorWatch:RegisterEvent("ITEM_LOCK_CHANGED")
        cursorWatch:RegisterEvent("PLAYER_REGEN_ENABLED")
        pcall(cursorWatch.RegisterEvent, cursorWatch, "CURSOR_CHANGED")
    else
        cursorWatch:UnregisterAllEvents()
    end
    UpdateSellCatcher()
end

do
    local merchantFrame = CreateFrame("Frame")
    merchantFrame:RegisterEvent("MERCHANT_SHOW")
    merchantFrame:RegisterEvent("MERCHANT_CLOSED")
    merchantFrame:SetScript("OnEvent", function(self, event)
        merchantProtectionActive = (event == "MERCHANT_SHOW")
        SetCursorWatch(merchantProtectionActive)
        if not merchantProtectionActive then
            -- Hide all overlays
            for button in pairs(merchantOverlayButtons) do
                if button.merchantOverlay then button.merchantOverlay:Hide() end
            end
            wipe(merchantOverlayButtons)
        end
        -- Overlays will be shown/hidden via UpdateUserLockIcon or next button update
        -- Force refresh lock icons on all visible buttons
        RefreshAllLockIcons()
    end)
end

-- Hook delete confirmation popups to prevent deleting protected items
local function HookDeletePopup(dialogName)
    if not StaticPopupDialogs or not StaticPopupDialogs[dialogName] then return end
    local originalOnShow = StaticPopupDialogs[dialogName].OnShow
    StaticPopupDialogs[dialogName].OnShow = function(self, ...)
        local cursorType, itemID = GetCursorInfo()
        if cursorType == "item" and itemID and Database:IsItemProtected(itemID) then
            local L = ns.L
            ns:Print(string.format(L["ITEM_LOCKED_CANNOT_DELETE"], select(2, GetItemInfo(itemID)) or ""))
            ClearCursor()
            self:Hide()
            return
        end
        if originalOnShow then
            return originalOnShow(self, ...)
        end
    end
end
HookDeletePopup("DELETE_ITEM")
HookDeletePopup("DELETE_GOOD_ITEM")

-- Retail slot textures used when retailEmptySlots setting is enabled
local RETAIL_SLOT_TEXTURES = {
    background = "Interface\\AddOns\\GudaBags\\Assets\\Themes\\retail\\HDActionBarBtn",
    border = "Interface\\AddOns\\GudaBags\\Assets\\Themes\\retail\\btn_border",
    highlight = "Interface\\AddOns\\GudaBags\\Assets\\Themes\\retail\\btn_highlight_strong",
}

-- Resolve effective slot textures: where the client's own slot art is already
-- Retail's, the theme decides; everywhere else the retailEmptySlots setting does.
--
-- Keyed on HasRetailFrameArt rather than IsRetail so WoW: Forever -- modern API,
-- Vanilla art -- takes the setting-driven path like the Classic flavors. Under
-- IsRetail it took the theme path, where Forever's theme has no slotTextures, so
-- the retail slot art was unreachable and the setting did nothing.
local function GetEffectiveSlotTextures()
    if ns.ExpansionFeatures.HasRetailFrameArt then
        local Theme = ns:GetModule("Theme")
        return Theme:Get().slotTextures
    end
    return Database:GetSetting("retailEmptySlots") and RETAIL_SLOT_TEXTURES or nil
end

-- Background opacity setting (0-1). Minimal / flat slots are part of the window
-- background, so they fade with it like the window does.
local function BackgroundOpacity()
    return (Database:GetSetting("bgAlpha") or 100) / 100
end

local function SetMinimalOutlineShown(button, shown)
    if not button.minimalOutline then return end
    local Theme = ns:GetModule("Theme")
    local r, g, b, a = Theme:Color("slotEmptyBorder", 0.3, 0.3, 0.3, 0.8)
    a = a * BackgroundOpacity()
    for _, line in ipairs(button.minimalOutline) do
        if shown then line:SetVertexColor(r, g, b, a) end
        line:SetShown(shown)
    end
end

-- Minimal slots: the setting, or the Flat theme's own slot look. Flat steps aside
-- for Masque, which then owns the slot skin (two skins on one button look broken);
-- an explicit minimal setting is the player's choice and still applies.
local function UseMinimalSlots()
    if Database:GetSetting("minimalEmptySlots") then return true end
    local Theme = ns:GetModule("Theme")
    if Theme:GetValue("flatSlots") then
        local MasqueModule = ns:GetModule("Masque")
        return not (MasqueModule and MasqueModule:IsActive())
    end
    return false
end

-- Clear the item icon on an empty slot. On Retail, SetItemButtonTexture(nil)
-- does not leave the icon blank: the template puts its empty-slot atlas
-- ("bags-item-slot64") on it, in ARTWORK -- above the minimal fill and outline,
-- which is why minimal slots never showed on Retail. Minimal / Flat slots want
-- no slot art, so drop it; every other look keeps the client's own.
local function ClearItemIcon(button)
    SetItemButtonTexture(button, nil)
    if UseMinimalSlots() then
        local icon = button.icon or button.Icon
        if icon then icon:SetTexture(nil) end
    end
end

-- A plain empty slot (not a real item, not a category pseudo button)
local function IsPlainEmptySlot(button)
    local itemData = button.itemData
    return itemData and not itemData.itemID and not itemData.isEmptySlots
        and not button.isEmptySlotButton
end

-- Apply retail/default slot textures to a single button
local function ApplyThemeToButton(button, slotTex)
    -- A setting/theme switch reaches buttons that are already empty: redo their
    -- icon so Retail's empty-slot atlas comes off (minimal) or back (otherwise)
    if IsPlainEmptySlot(button) then ClearItemIcon(button) end
    if UseMinimalSlots() then
        -- Minimal mode: flat fill + thin border outline, no slot icon. The outline
        -- is what the setting always promised; on its own the faint fill all but
        -- vanished on a dark window (notably Retail's).
        button.slotBackground:Hide()
        if button.retailSlotBg then button.retailSlotBg:Hide() end
        if button.minimalSlot then
            local Theme = ns:GetModule("Theme")
            local r, g, b, a = Theme:Color("slotEmptyFill", 0.05, 0.05, 0.05, 0.5)
            button.minimalSlot:SetVertexColor(r, g, b, a * BackgroundOpacity())
            button.minimalSlot:Show()
        end
        SetMinimalOutlineShown(button, true)
        button.highlight:Show()
        if button.retailHighlight then button.retailHighlight:Hide() end
    elseif slotTex then
        -- Retail-style slot textures
        button.slotBackground:Hide()
        if button.minimalSlot then button.minimalSlot:Hide() end
        SetMinimalOutlineShown(button, false)
        button.retailSlotBg:SetTexture(slotTex.background)
        button.retailSlotBg:Show()
        button.highlight:Hide()
        button.retailHighlight:SetTexture(slotTex.highlight)
        button.retailHighlight:Show()
    else
        -- Default classic slot icon
        button.slotBackground:Show()
        if button.retailSlotBg then button.retailSlotBg:Hide() end
        if button.minimalSlot then button.minimalSlot:Hide() end
        SetMinimalOutlineShown(button, false)
        button.highlight:Show()
        if button.retailHighlight then button.retailHighlight:Hide() end
    end
end

-- Scale slot background extension based on icon size (default 37px → 9px extension)
local function UpdateSlotBackgroundSize(button, size)
    local slotExtend = math.max(1, math.floor(size * 9 / 37))
    button.slotBackground:ClearAllPoints()
    button.slotBackground:SetPoint("TOPLEFT", button, "TOPLEFT", -slotExtend, slotExtend)
    button.slotBackground:SetPoint("BOTTOMRIGHT", button, "BOTTOMRIGHT", slotExtend, -slotExtend)
end

-- Phase 1: Use Blizzard's optimized CreateObjectPool API
local buttonPool = nil  -- Lazy initialized
local buttonIndex = 0

-- Full reset function for pool (called on Release)
local function ResetButton(pool, button)
    -- Remove from Masque before reset
    local MasqueModule = ns:GetModule("Masque")
    local masqueActive = MasqueModule and MasqueModule:IsActive()
    if masqueActive then MasqueModule:RemoveButton(button) end

    button._pooledActive = false  -- O(1) active flag (see ItemButton:Release)
    button:SetShown(false)  -- Use SetShown to avoid taint during combat
    button.wrapper:SetShown(false)
    button.wrapper:ClearAllPoints()
    button.itemData = nil
    button.owner = nil
    button.isEmptySlotButton = nil
    button._masqueApplied = nil
    button.categoryId = nil
    button.iconSize = nil
    button.layoutX = nil
    button.layoutY = nil
    button.layoutIndex = nil
    button.gudaContainer = nil

    -- Hide Blizzard template's built-in textures
    if button.IconBorder then button.IconBorder:Hide() end
    if button.IconOverlay then button.IconOverlay:Hide() end
    if button.NewItemTexture then button.NewItemTexture:Hide() end
    if button.BattlepayItemTexture then button.BattlepayItemTexture:Hide() end
    -- Don't hide NormalTexture when Masque is active — Masque manages it
    if not masqueActive then
        local normalTex = button:GetNormalTexture()
        if normalTex then normalTex:Hide() end
    end

    -- Clear visual state to prevent texture bleeding
    ClearItemIcon(button)
    SetItemButtonCount(button, 0)
    SetItemButtonDesaturated(button, false)
    if button.border then button.border:Hide() end
    if button.innerShadow then
        for _, tex in pairs(button.innerShadow) do tex:Hide() end
    end
    if button.lockOverlay then button.lockOverlay:Hide() end
    if button.unusableOverlay then button.unusableOverlay:Hide() end
    if button.junkOverlay then button.junkOverlay:Hide() end
    if button.junkIcon then button.junkIcon:Hide() end
    if button.trackedIcon then button.trackedIcon:Hide() end
    if button.trackedIconShadow then button.trackedIconShadow:Hide() end
    if button.equipSetIcon then button.equipSetIcon:Hide() end
    if button.equipSetIconShadow then button.equipSetIconShadow:Hide() end
    if button.itemLevelText then button.itemLevelText:Hide() end
    if button.chargesText then button.chargesText:Hide() end
    if button.boeText then button.boeText:Hide() end
    if button.cosmeticOverlay then button.cosmeticOverlay:Hide() end
    if button.upgradeArrow then button.upgradeArrow:Hide() end
    HideTransmogIcon(button)
    HideUpgradeTrackIcon(button)
    if button.questIcon then button.questIcon:Hide() end
    if button.questStarterIcon then button.questStarterIcon:Hide() end
    if button.craftingQualityIcon then button.craftingQualityIcon:Hide() end
    if button.pinIcon then button.pinIcon:Hide() end
    if button.pinIconShadow then button.pinIconShadow:Hide() end
    if button.searchGlow then button.searchGlow:Hide() end
    if button.minimalSlot then button.minimalSlot:Hide() end
    SetMinimalOutlineShown(button, false)
    if button.cooldown then CooldownFrame_Set(button.cooldown, 0, 0, false) end
end

local function ApplyFontSize(button, fontSize)
    fontSize = fontSize or Database:GetSetting("iconFontSize")
    if button.Count then
        Font:Apply(button.Count, fontSize, "OUTLINE")
        button.Count:ClearAllPoints()
        button.Count:SetPoint("BOTTOMRIGHT", button, "BOTTOMRIGHT", 0, 1)
        button.Count:SetJustifyH("RIGHT")
    end
    if button.itemLevelText then
        Font:Apply(button.itemLevelText, fontSize, "OUTLINE")
    end
    if button.chargesText then
        Font:Apply(button.chargesText, fontSize, "OUTLINE")
    end
end

local function IsTool(itemName)
    if not itemName then return false end
    local nameLower = string.lower(itemName)

    if string.find(nameLower, "mining pick") then return true end
    if string.find(nameLower, "fishing pole") then return true end
    if string.find(nameLower, "fishing rod") then return true end
    if string.find(nameLower, "skinning knife") then return true end
    if string.find(nameLower, "blacksmith hammer") then return true end
    if string.find(nameLower, "jumper cables") then return true end
    if string.find(nameLower, "gnomish") then return true end
    if string.find(nameLower, "goblin") then return true end
    if string.find(nameLower, "arclight spanner") then return true end
    if string.find(nameLower, "gyromatic") then return true end

    return false
end

-- Worn gear that can't be put on during combat. Weapons, shields, off-hands,
-- ranged and relics can still be swapped mid-fight, so they're left out, as are
-- bags, quivers and ammo. Keyed by equipSlot, which isn't localized.
local COMBAT_LOCKED_EQUIP = {
    INVTYPE_HEAD = true, INVTYPE_NECK = true, INVTYPE_SHOULDER = true,
    INVTYPE_BODY = true, INVTYPE_CHEST = true, INVTYPE_ROBE = true,
    INVTYPE_WAIST = true, INVTYPE_LEGS = true, INVTYPE_FEET = true,
    INVTYPE_WRIST = true, INVTYPE_HAND = true, INVTYPE_FINGER = true,
    INVTYPE_TRINKET = true, INVTYPE_CLOAK = true, INVTYPE_TABARD = true,
}

-- Tracked from the events rather than InCombatLockdown(), which still reports
-- false inside the PLAYER_REGEN_DISABLED handler that repaints the overlays.
local inCombat = InCombatLockdown() or false

-- Red when the character can't use the item; yellow (opt-in) for gear that is
-- only blocked because of combat. Red always wins.
local function ApplyUnusableOverlay(button, itemData, settings, isOnCooldown)
    local overlay = button.unusableOverlay
    if isOnCooldown then
        overlay:Hide()
    elseif settings.markUnusableItems and itemData.isUsable == false then
        overlay:SetVertexColor(1, 0.1, 0.1, 0.4)
        overlay:Show()
    elseif settings.markCombatGear and inCombat
        and not button.isReadOnly and not itemData.isGuildBank
        and COMBAT_LOCKED_EQUIP[itemData.equipSlot] then
        overlay:SetVertexColor(1, 0.8, 0, 0.35)
        overlay:Show()
    else
        overlay:Hide()
    end
end

local function IsJunkItem(itemData)
    if not itemData then return false end

    -- Don't classify items with incomplete data as junk
    -- (GetItemInfo hasn't cached yet — name defaults to "")
    if not itemData.name or itemData.name == "" then return false end

    -- User-marked junk overrides quality and profession-tool protection.
    if itemData.itemID then
        local Database = ns:GetModule("Database")
        if Database and Database:IsItemMarkedJunk(itemData.itemID) then
            return true
        end
    end

    -- Only gray and white items can be junk below; answer the rest before IsTool
    -- (a lowercase + ~10 string.find per call, run for every rendered item)
    local quality = itemData.quality
    if quality ~= 0 and quality ~= 1 then
        return false
    end

    -- Profession tools are never junk
    if IsTool(itemData.name) then
        return false
    end

    -- Gray quality items are always junk (consistent with Category View isJunk rule)
    if itemData.quality == 0 then
        return true
    end

    -- White quality equipment (only if setting is enabled)
    if itemData.quality == 1 then
        local Database = ns:GetModule("Database")
        local whiteItemsJunk = Database and Database:GetSetting("whiteItemsJunk") or false

        if not whiteItemsJunk then
            return false  -- Setting is off, white items are never junk
        end

        local isEquipment = IsWeaponOrArmor(itemData)
        if isEquipment then
            -- Valuable slots (trinket, ring, neck, shirt, tabard) are never junk
            local equipSlot = itemData.equipSlot
            if equipSlot and Constants.VALUABLE_EQUIP_SLOTS[equipSlot] then
                return false
            end

            -- Check for special properties (unique, use, equip effects, green/yellow text)
            -- Use cached value from ItemScanner to avoid tooltip rescans
            if itemData.hasSpecialProperties then
                return false
            end
            return true
        end
    end

    return false
end

-- One shared hover watcher instead of an OnUpdate on every button. The per-button
-- script ran every frame on every shown button (hundreds with bags + bank open)
-- only to notice a Shift change or move the drop indicator on the ONE hovered
-- button. OnEnter starts this, OnLeave stops it. It is a plain frame and never
-- touches the secure buttons' scripts or visibility, so it is combat-safe.
local hoveredButton = nil
local hoverWatcher = CreateFrame("Frame")
hoverWatcher:Hide()
hoverWatcher:SetScript("OnUpdate", function(watcher)
    local self = hoveredButton
    if not self or not self:IsVisible() then
        hoveredButton = nil
        watcher:Hide()
        return
    end

    -- Track shift key state for tooltip refresh
    if self:IsMouseOver() then
        local shiftDown = IsShiftKeyDown()
        if self.lastShiftState ~= shiftDown then
            self.lastShiftState = shiftDown
            -- Refresh tooltip when shift state changes (for stack price vs single price).
            -- Replay OnEnter so the refresh uses the same path as the initial hover
            -- (Blizzard-driven for live slots) instead of a second insecure SetBagItem,
            -- which would re-taint GameTooltip's money frame. Skip with a held cursor
            -- (see the OnUpdate replay note below re: CursorUpdate desaturation).
            if self.itemData and not self.isEmptySlotButton
                and not self.itemData.isEmptySlots and not GetCursorInfo() then
                local onEnter = self:GetScript("OnEnter")
                if onEnter then onEnter(self) end
            end
        end
    end

    -- Update drag-drop indicator position
    if self.categoryId and self.gudaContainer and self:IsMouseOver() then
        local CategoryDropIndicator = ns:GetModule("CategoryDropIndicator")
        if CategoryDropIndicator and CategoryDropIndicator:IsShown() then
            CategoryDropIndicator:OnItemButtonUpdate(self)
        end
    end
end)

-- Mark/unmark the item on `button` as junk and say so in chat (like lock does).
-- Shared by Alt+Middle-Click and the "Toggle junk on hovered item" key binding.
-- Real items only: not pseudo slots, cached/read-only views or guild bank.
function ItemButton:ToggleJunk(button)
    local itemData = button and button.itemData
    if not itemData or not itemData.itemID then return end
    if button.isReadOnly or button.isEmptySlotButton
        or itemData.isEmptySlots or itemData.isGuildBank then
        return
    end
    local CategoryManager = ns:GetModule("CategoryManager")
    if not CategoryManager then return end
    local nowJunk = CategoryManager:ToggleItemJunk(itemData.itemID)
    local L = ns.L
    local itemRef = itemData.link or itemData.name or ""
    ns:Print(string.format(nowJunk and L["ITEM_MARKED_JUNK"] or L["ITEM_UNMARKED_JUNK"], itemRef))
end

-- Key binding entry point: toggles junk on the bag/bank item under the mouse.
function ItemButton:ToggleJunkOnHovered()
    local button = hoveredButton
    if button and button:IsVisible() and button:IsMouseOver() then
        self:ToggleJunk(button)
    end
end

local function CreateButton(parent)
    -- Count newly-created secure buttons. A high count during a bank open means the
    -- pool was too small (PreWarm) and the freeze is secure-frame creation, not render.
    ns:ProfileBump("CreateButton.count")
    buttonIndex = buttonIndex + 1
    local name = "GudaBagsItemButton" .. buttonIndex

    -- Wrapper frame holds bag ID for the template's click handler
    local wrapper = CreateFrame("Frame", name .. "Wrapper", parent)
    wrapper:SetSize(37, 37)
    wrapper:EnableMouse(false)  -- Wrapper should not intercept mouse

    -- ContainerFrameItemButtonTemplate provides secure item click handling
    local button = CreateFrame("ItemButton", name, wrapper, "ContainerFrameItemButtonTemplate")
    button:SetSize(37, 37)
    button:SetAllPoints(wrapper)
    button.wrapper = wrapper
    button.currentSize = nil  -- Track current size to avoid redundant SetSize calls

    -- Store reference to easily resize wrapper with button
    wrapper.button = button

    -- Initialize IDs to prevent errors from template handlers before SetItem is called
    wrapper:SetID(0)
    button:SetID(0)

    -- Disable mouse on all child frames from the template (retail has many overlays)
    -- This prevents them from intercepting mouse input meant for the button
    local function DisableChildMouse(frame)
        for _, child in pairs({frame:GetChildren()}) do
            if child.EnableMouse then
                child:EnableMouse(false)
            end
            if child.SetHitRectInsets then
                child:SetHitRectInsets(1000, 1000, 1000, 1000)
            end
            child:Hide()
            -- Recursively disable grandchildren
            if child.GetChildren then
                DisableChildMouse(child)
            end
        end
    end
    DisableChildMouse(button)

    -- Also check for and disable NineSlice (retail frame decoration)
    if button.NineSlice then
        button.NineSlice:Hide()
        if button.NineSlice.EnableMouse then button.NineSlice:EnableMouse(false) end
    end

    -- Disable button's built-in click handlers that might interfere
    -- We'll set up our own handlers
    button:EnableMouse(true)
    -- Only register for mouse up to prevent double-firing
    -- The template fires on both MouseDown and MouseUp with AnyDown, causing items to be used twice
    button:RegisterForClicks("AnyUp")
    -- Enable drag for all items including guild bank
    button:RegisterForDrag("LeftButton")

    -- Handle drag start for guild bank items (hook to preserve template behavior for regular items)
    button:HookScript("OnDragStart", function(self)
        if self.itemData and self.itemData.isGuildBank and not self.isReadOnly then
            local tabIndex = self.itemData.bagID
            local slotIndex = self.itemData.slot
            if self.itemData.itemID then  -- Only drag if there's an item
                PickupGuildBankItem(tabIndex, slotIndex)
            end
        end
    end)

    -- Hide template's built-in visual elements (we use our own)
    -- Always hide NormalTexture to prevent template's quest handlers from showing borders
    -- Hide template's NormalTexture — we use our own visuals
    local MasqueModule = ns:GetModule("Masque")
    local masqueActive = MasqueModule and MasqueModule:IsActive()
    local normalTex = button:GetNormalTexture()
    if normalTex then
        if masqueActive then
            -- Keep texture object alive for Masque but hide initially — Masque will manage it
            normalTex:Hide()
        else
            normalTex:SetTexture(nil)
            normalTex:Hide()
        end
    end

    -- Prevent template handlers (UpdateQuestItem etc.) from re-setting NormalTexture
    -- This stops quest indicator borders from appearing on all slots
    if masqueActive then
        button.SetNormalTexture = function() end
    end

    if button.IconBorder then button.IconBorder:Hide() end
    if button.IconOverlay then button.IconOverlay:Hide() end
    if button.NormalTexture then
        if not masqueActive then
            button.NormalTexture:SetTexture(nil)
        end
        button.NormalTexture:Hide()
    end
    if button.NewItemTexture then button.NewItemTexture:Hide() end
    if button.BattlepayItemTexture then button.BattlepayItemTexture:Hide() end

    -- Hide retail-specific template elements (Midnight/TWW)
    -- These overlays block mouse input - reparent them to remove completely
    local function DisableOverlay(overlay)
        if not overlay then return end
        overlay:Hide()
        overlay:SetAlpha(0)
        overlay:ClearAllPoints()
        -- Reparent to remove from button hierarchy entirely
        if overlay.SetParent then
            overlay:SetParent(nil)
        end
        if overlay.EnableMouse then overlay:EnableMouse(false) end
        if overlay.SetHitRectInsets then overlay:SetHitRectInsets(1000, 1000, 1000, 1000) end
        if overlay.SetScript then
            overlay:SetScript("OnShow", function(self) self:Hide() end)
            overlay:SetScript("OnEnter", nil)
            overlay:SetScript("OnLeave", nil)
            overlay:SetScript("OnMouseDown", nil)
            overlay:SetScript("OnMouseUp", nil)
        end
    end

    DisableOverlay(button.ItemContextOverlay)
    DisableOverlay(button.SearchOverlay)
    DisableOverlay(button.ExtendedSlot)
    DisableOverlay(button.UpgradeIcon)
    DisableOverlay(button.ItemSlotBackground)
    DisableOverlay(button.JunkIcon)
    DisableOverlay(button.flash)
    DisableOverlay(button.NewItem)
    DisableOverlay(button.Cooldown)  -- Template's cooldown (we create our own)
    DisableOverlay(button.WidgetContainer)  -- Retail widget container
    DisableOverlay(button.LevelLinkLockIcon)
    DisableOverlay(button.BagIndicator)
    DisableOverlay(button.StackSplitFrame)

    -- Disable template's quest item texture (we use our own quest icons)
    -- The template's UpdateQuestItem() shows this with quest borders/bangs on quest items
    local questTex = button.IconQuestTexture or _G[name .. "IconQuestTexture"]
    DisableOverlay(questTex)

    -- No-op the template's quest update method to prevent it from managing quest visuals
    if button.UpdateQuestItem then
        button.UpdateQuestItem = function() end
    end

    -- Disable any mouse blocking on the icon texture layer
    if button.icon then button.icon:SetDrawLayer("ARTWORK", 0) end

    -- Ensure the button is the topmost interactive element
    button:SetFrameLevel(button:GetParent():GetFrameLevel() + Constants.FRAME_LEVELS.BUTTON)

    -- Sync child frame levels to match the (potentially new) button level
    local btnLvl = button:GetFrameLevel()
    if button.border then button.border:SetFrameLevel(btnLvl + Constants.FRAME_LEVELS.BORDER) end
    if button.cooldown then button.cooldown:SetFrameLevel(btnLvl + Constants.FRAME_LEVELS.COOLDOWN) end
    if button.questStarterIcon then button.questStarterIcon:SetFrameLevel(btnLvl + Constants.FRAME_LEVELS.QUEST_ICON) end
    if button.questIcon then button.questIcon:SetFrameLevel(btnLvl + Constants.FRAME_LEVELS.QUEST_ICON) end
    if button.userLockFrame then button.userLockFrame:SetFrameLevel(btnLvl + Constants.FRAME_LEVELS.BORDER + 2) end
    if button.craftingQualityFrame then button.craftingQualityFrame:SetFrameLevel(btnLvl + Constants.FRAME_LEVELS.BORDER + 1) end

    -- Reset hit rect to cover the full button (template might shrink it)
    button:SetHitRectInsets(0, 0, 0, 0)

    -- Ensure button receives all mouse events (check if methods exist)
    if button.SetMouseClickEnabled then button:SetMouseClickEnabled(true) end
    if button.SetMouseMotionEnabled then button:SetMouseMotionEnabled(true) end

    -- Hide global texture created by template XML
    local globalNormal = _G[name .. "NormalTexture"]
    if globalNormal then
        globalNormal:SetTexture(nil)
        globalNormal:Hide()
    end

    -- Custom slot background (extended to match item icon visual size)
    local slotBackground = button:CreateTexture(nil, "BACKGROUND", nil, -1)
    slotBackground:SetPoint("TOPLEFT", button, "TOPLEFT", -9, 9)
    slotBackground:SetPoint("BOTTOMRIGHT", button, "BOTTOMRIGHT", 9, -9)
    slotBackground:SetTexture("Interface\\Buttons\\UI-EmptySlot")
    button.slotBackground = slotBackground

    -- Retail theme slot background (hidden by default)
    local retailSlotBg = button:CreateTexture(nil, "BACKGROUND", nil, -1)
    retailSlotBg:SetPoint("TOPLEFT", button, "TOPLEFT", -2, 2)
    retailSlotBg:SetPoint("BOTTOMRIGHT", button, "BOTTOMRIGHT", 2, -2)
    retailSlotBg:Hide()
    button.retailSlotBg = retailSlotBg

    -- Minimal slot (slightly lighter than bag background — hidden by default)
    local minimalSlot = button:CreateTexture(nil, "BACKGROUND", nil, -1)
    minimalSlot:SetAllPoints(button)
    minimalSlot:SetTexture("Interface\\Buttons\\WHITE8x8")
    minimalSlot:SetVertexColor(0.05, 0.05, 0.05, 0.5)
    minimalSlot:Hide()
    button.minimalSlot = minimalSlot

    -- 1px outline for minimal / flat empty slots. BACKGROUND, under the item icon,
    -- so it only shows on empty slots. Created here (pre-warm), never in combat.
    local outline = {}
    for i, edge in ipairs({ {"TOPLEFT", "TOPRIGHT", true}, {"BOTTOMLEFT", "BOTTOMRIGHT", true},
                            {"TOPLEFT", "BOTTOMLEFT", false}, {"TOPRIGHT", "BOTTOMRIGHT", false} }) do
        local line = button:CreateTexture(nil, "BACKGROUND", nil, 0)
        line:SetTexture("Interface\\Buttons\\WHITE8x8")
        line:SetPoint(edge[1], button, edge[1])
        line:SetPoint(edge[2], button, edge[2])
        if edge[3] then line:SetHeight(1) else line:SetWidth(1) end
        line:Hide()
        outline[i] = line
    end
    button.minimalOutline = outline

    -- Item icon fills button completely to match empty slot size
    local icon = button.icon or button.Icon or _G[name .. "IconTexture"]
    if icon then
        icon:ClearAllPoints()
        icon:SetAllPoints(button)
        icon:SetTexCoord(0, 1, 0, 1)
    end

    -- Quality border (our custom one, not template's)
    local border = Utils:CreateItemBorder(button)
    button.border = border

    -- Inner shadow/glow for quality colors (inset effect)
    button.innerShadow = Utils:CreateInnerShadow(button, 4)

    -- Custom highlight
    local highlight = button:CreateTexture(nil, "HIGHLIGHT")
    highlight:SetAllPoints()
    highlight:SetTexture("Interface\\Buttons\\ButtonHilight-Square")
    highlight:SetBlendMode("ADD")
    button.highlight = highlight

    -- Retail theme highlight (hidden by default)
    local retailHighlight = button:CreateTexture(nil, "HIGHLIGHT")
    retailHighlight:SetPoint("TOPLEFT", button, "TOPLEFT", -4, 4)
    retailHighlight:SetPoint("BOTTOMRIGHT", button, "BOTTOMRIGHT", 4, -4)
    retailHighlight:SetBlendMode("ADD")
    retailHighlight:Hide()
    button.retailHighlight = retailHighlight

    -- Cooldown frame
    local cooldown = CreateFrame("Cooldown", name .. "Cooldown", button, "CooldownFrameTemplate")
    cooldown:SetAllPoints()
    cooldown:SetDrawEdge(false)
    cooldown:SetFrameLevel(button:GetFrameLevel() + Constants.FRAME_LEVELS.COOLDOWN)
    if cooldown.SetHideCountdownNumbers then
        cooldown:SetHideCountdownNumbers(false)
    end
    button.cooldown = cooldown

    -- Lock overlay for locked items
    local lockOverlay = button:CreateTexture(nil, "OVERLAY", nil, 1)
    lockOverlay:SetAllPoints()
    lockOverlay:SetTexture("Interface\\Buttons\\WHITE8x8")
    lockOverlay:SetVertexColor(0, 0, 0, 0.5)
    lockOverlay:Hide()
    button.lockOverlay = lockOverlay

    -- Unusable item overlay
    local unusableOverlay = button:CreateTexture(nil, "OVERLAY", nil, 2)
    unusableOverlay:SetAllPoints()
    unusableOverlay:SetTexture("Interface\\Buttons\\WHITE8x8")
    unusableOverlay:SetVertexColor(1, 0.1, 0.1, 0.4)
    unusableOverlay:Hide()
    button.unusableOverlay = unusableOverlay

    -- Junk item overlay (gray)
    local junkOverlay = button:CreateTexture(nil, "OVERLAY", nil, 2)
    junkOverlay:SetAllPoints()
    junkOverlay:SetTexture("Interface\\Buttons\\WHITE8x8")
    junkOverlay:SetVertexColor(0.3, 0.3, 0.3, 0.6)
    junkOverlay:Hide()
    button.junkOverlay = junkOverlay

    -- Junk coin icon
    local junkIcon = button:CreateTexture(nil, "OVERLAY", nil, 3)
    junkIcon:SetSize(12, 12)
    junkIcon:SetPoint("TOPLEFT", button, "TOPLEFT", 1, -1)
    junkIcon:SetTexture("Interface\\MoneyFrame\\UI-GoldIcon")
    junkIcon:Hide()
    button.junkIcon = junkIcon

    -- Crafting quality icon (top-left corner, Retail only).
    -- Wrapped in its own frame at frame-level BORDER+1 so the quality icon
    -- draws ABOVE the quality border (button.border is a frame at BORDER —
    -- a texture on the button itself would always be hidden behind it).
    local craftingQualityFrame = CreateFrame("Frame", nil, button)
    craftingQualityFrame:SetAllPoints(button)
    craftingQualityFrame:SetFrameLevel(button:GetFrameLevel() + Constants.FRAME_LEVELS.BORDER + 1)
    local craftingQualityIcon = craftingQualityFrame:CreateTexture(nil, "OVERLAY", nil, 3)
    craftingQualityIcon:SetSize(34, 34)
    craftingQualityIcon:SetPoint("TOPLEFT", button, "TOPLEFT", -5, 5)
    craftingQualityIcon:Hide()
    button.craftingQualityFrame = craftingQualityFrame
    button.craftingQualityIcon = craftingQualityIcon

    -- Cosmetic corners share the crafting-quality frame: it already sits above
    -- the quality border (which would otherwise bury the corners) and its level
    -- is re-asserted on resync, so no extra frame is needed.
    if COSMETIC_ATLAS and C_Item_IsCosmeticItem then
        local cosmeticOverlay = craftingQualityFrame:CreateTexture(nil, "OVERLAY", nil, 1)
        cosmeticOverlay:SetAllPoints(button)
        cosmeticOverlay:SetAtlas(COSMETIC_ATLAS)
        cosmeticOverlay:Hide()
        button.cosmeticOverlay = cosmeticOverlay
    end

    -- Tracked/favorite icon shadow (for darker stroke effect, drawn behind the icon)
    local trackedIconShadow = button:CreateTexture(nil, "OVERLAY", nil, 2)
    trackedIconShadow:SetSize(14, 14)
    trackedIconShadow:SetPoint("CENTER", button, "CENTER", 0, 0)
    trackedIconShadow:SetTexture("Interface\\AddOns\\GudaBags\\Assets\\fav.png")
    trackedIconShadow:SetVertexColor(0, 0, 0, 1)
    trackedIconShadow:Hide()
    button.trackedIconShadow = trackedIconShadow

    -- Tracked/favorite icon (center of slot, freed from top-right so the
    -- item-level text can take that corner — leaves TOPLEFT free for SimpleItemLevel).
    local trackedIcon = button:CreateTexture(nil, "OVERLAY", nil, 3)
    trackedIcon:SetSize(12, 12)
    trackedIcon:SetPoint("CENTER", button, "CENTER", 0, 0)
    trackedIcon:SetTexture("Interface\\AddOns\\GudaBags\\Assets\\fav.png")
    trackedIcon:Hide()
    button.trackedIcon = trackedIcon

    -- Upgrade arrow (top-left). Rendered by us using whichever advisor addon is
    -- present -- Pawn first, then SimpleItemLevel (see GetUpgradeArrowSource).
    -- The texture is swapped per source in SetItem (Pawn's green arrow vs the
    -- gold poi-door-arrow-up atlas); the atlas below is just the default.
    -- Anchored at TOPLEFT (freed by moving our iLvl to TOPRIGHT).
    -- Stays hidden when neither addon is installed (gate in SetItem).
    local upgradeArrow = button:CreateTexture(nil, "OVERLAY", nil, 4)
    upgradeArrow:SetSize(12, 12)
    upgradeArrow:SetPoint("TOPLEFT", button, "TOPLEFT", 2, -2)
    upgradeArrow:SetAtlas("poi-door-arrow-up")
    upgradeArrow:Hide()
    button.upgradeArrow = upgradeArrow

    -- Set mark, pin and padlock below get their size (and icon anchors) from
    -- ApplyMarkerSize, which every button passes through before it is drawn

    -- Equipment set icon shadow (bottom-left corner)
    local equipSetIconShadow = button:CreateTexture(nil, "OVERLAY", nil, 2)
    equipSetIconShadow:SetPoint("BOTTOMLEFT", button, "BOTTOMLEFT", 0, 0)
    equipSetIconShadow:SetTexture("Interface\\AddOns\\GudaBags\\Assets\\equipment.png")
    equipSetIconShadow:SetVertexColor(0, 0, 0, 1)
    equipSetIconShadow:Hide()
    button.equipSetIconShadow = equipSetIconShadow

    -- Equipment set icon (bottom-left corner)
    local equipSetIcon = button:CreateTexture(nil, "OVERLAY", nil, 3)
    equipSetIcon:SetTexture("Interface\\AddOns\\GudaBags\\Assets\\equipment.png")
    equipSetIcon:Hide()
    button.equipSetIcon = equipSetIcon

    -- Pin icon shadow (bottom-left corner, replaces category mark when pinned)
    local pinIconShadow = button:CreateTexture(nil, "OVERLAY", nil, 4)
    pinIconShadow:SetPoint("BOTTOMLEFT", button, "BOTTOMLEFT", 0, 0)
    pinIconShadow:SetTexture("Interface\\AddOns\\GudaBags\\Assets\\pin.png")
    pinIconShadow:SetVertexColor(0, 0, 0, 1)
    pinIconShadow:Hide()
    button.pinIconShadow = pinIconShadow

    -- Pin icon (bottom-left corner, replaces category mark when pinned)
    local pinIcon = button:CreateTexture(nil, "OVERLAY", nil, 5)
    pinIcon:SetTexture("Interface\\AddOns\\GudaBags\\Assets\\pin.png")
    pinIcon:Hide()
    button.pinIcon = pinIcon

    -- User lock icon container (above quality border)
    local userLockFrame = CreateFrame("Frame", nil, button)
    userLockFrame:SetAllPoints(button)
    userLockFrame:SetFrameLevel(button:GetFrameLevel() + Constants.FRAME_LEVELS.BORDER + 2)

    -- User lock icon stroke (bottom-right corner, slightly larger black copy for outline)
    local userLockIconStroke = userLockFrame:CreateTexture(nil, "OVERLAY", nil, 6)
    userLockIconStroke:SetTexture("Interface\\AddOns\\GudaBags\\Assets\\lock.png")
    userLockIconStroke:SetVertexColor(0, 0, 0, 1)
    userLockIconStroke:Hide()
    button.userLockIconStroke = userLockIconStroke

    -- User lock icon (bottom-right corner)
    local userLockIcon = userLockFrame:CreateTexture(nil, "OVERLAY", nil, 7)
    userLockIcon:SetTexture("Interface\\AddOns\\GudaBags\\Assets\\lock.png")
    userLockIcon:Hide()
    button.userLockIcon = userLockIcon
    button.userLockFrame = userLockFrame

    -- Item level text (top-right corner). Top-left is reserved for SimpleItemLevel
    -- when that addon is loaded (it places its iLvl there by default).
    local itemLevelText = button:CreateFontString(nil, "OVERLAY", nil)
    Font:Apply(itemLevelText, 12, "OUTLINE")
    itemLevelText:SetPoint("TOPRIGHT", button, "TOPRIGHT", -2, -2)
    itemLevelText:SetJustifyH("RIGHT")
    itemLevelText:Hide()
    button.itemLevelText = itemLevelText

    -- Charges text (bottom-right corner, e.g. "x5" for Wizard Oil)
    local chargesText = button:CreateFontString(nil, "OVERLAY", nil)
    Font:Apply(chargesText, 12, "OUTLINE")
    chargesText:SetPoint("BOTTOMRIGHT", button, "BOTTOMRIGHT", 0, 1)
    chargesText:SetJustifyH("RIGHT")
    chargesText:SetTextColor(1, 0.82, 0)
    chargesText:Hide()
    button.chargesText = chargesText

    -- Bind label (bottom-left corner, drawn above equipment-set and pin icons
    -- which sit on the same corner — sublayer 6 puts it above those
    -- sublayer 2-5 icons. OUTLINE keeps it readable when stacked on top of them.)
    -- Carries either "BoE" or "BoA": the two bindings are mutually exclusive, so
    -- one fontstring serves both rather than doubling the count on every pooled
    -- button. Text and color are both set per-item in SetItem().
    local boeText = button:CreateFontString(nil, "OVERLAY", nil, 6)
    Font:Apply(boeText, 10, "OUTLINE")
    boeText:SetPoint("BOTTOMLEFT", button, "BOTTOMLEFT", 1, 1)
    boeText:SetJustifyH("LEFT")
    boeText:Hide()
    button.boeText = boeText

    -- Quest starter icon (top left corner) - exclamation mark for quest starter items
    -- Use a frame container to ensure it draws above the border
    local questStarterFrame = CreateFrame("Frame", nil, button)
    questStarterFrame:SetFrameLevel(button:GetFrameLevel() + Constants.FRAME_LEVELS.QUEST_ICON)
    questStarterFrame:SetSize(14, 14)
    questStarterFrame:SetPoint("TOPLEFT", button, "TOPLEFT", -4, 2)
    local questStarterIcon = questStarterFrame:CreateTexture(nil, "OVERLAY")
    questStarterIcon:SetAllPoints()
    questStarterIcon:SetTexture("Interface\\GossipFrame\\AvailableQuestIcon")
    questStarterFrame:Hide()
    button.questStarterIcon = questStarterFrame

    -- Quest item icon (top left corner) - question mark for regular quest items
    -- Use a frame container to ensure it draws above the border
    local questIconFrame = CreateFrame("Frame", nil, button)
    questIconFrame:SetFrameLevel(button:GetFrameLevel() + Constants.FRAME_LEVELS.QUEST_ICON)
    questIconFrame:SetSize(14, 14)
    questIconFrame:SetPoint("TOPLEFT", button, "TOPLEFT", -4, 2)
    local questIcon = questIconFrame:CreateTexture(nil, "OVERLAY")
    questIcon:SetAllPoints()
    questIcon:SetTexture("Interface\\GossipFrame\\ActiveQuestIcon")
    questIconFrame:Hide()
    button.questIcon = questIconFrame

    -- Replace tooltip scripts (not hook, to prevent template's SetBagItem from running first)
    button:SetScript("OnEnter", function(self)
        -- Wrap in pcall to prevent errors from breaking interaction
        local success, err = pcall(function()
            -- Initialize shift state tracking for tooltip refresh
            self.lastShiftState = IsShiftKeyDown()
            hoveredButton = self
            hoverWatcher:Show()

            -- A "live slot" is a real, currently-accessible container slot whose
            -- button IDs map to bagID/slot (set in SetItem), so Blizzard's secure
            -- handler resolves the correct item. Read-only/cached and guild-bank
            -- (IDs forced to 0) and keyring (bagID -2, hyperlink path) are NOT
            -- live slots — they need ShowForItem's SetHyperlink/SetItemByID.
            -- Bank slots are also excluded: Blizzard's ContainerFrameItemButton_OnEnter
            -- does not resolve the Classic main bank container (bagID -1), so it would
            -- leave the item body empty while our SetBagItem hook still adds the
            -- inventory counts — making blizzardPopulated wrongly true. Bank items are
            -- never shown at a merchant, so routing them through ShowForItem cannot
            -- reintroduce the sell-price money-frame taint the live-slot path guards.
            local liveSlot = self.itemData and self.itemData.bagID and self.itemData.slot
                and not self.isReadOnly
                and not self.itemData.isGuildBank
                and self.itemData.bagID ~= -2
                and not Tooltip:IsBankSlot(self.itemData.bagID)
                and not self.isEmptySlotButton
                and not self.itemData.isEmptySlots

            -- Call Blizzard's handler for sell cursor, inspect cursor, etc.
            -- Skip for pseudo-items (Empty/Soul/Quiver) which don't have real bag slots
            local blizzardPopulated = false
            if self.itemData and self.itemData.bagID and not self.isEmptySlotButton and not self.itemData.isEmptySlots then
                -- ContainerFrameItemButton_OnEnter may not exist on retail
                if ContainerFrameItemButton_OnEnter then
                    ContainerFrameItemButton_OnEnter(self)
                    -- For live slots Blizzard's handler already populated GameTooltip
                    -- (item info + sell-price money frame). Re-driving it below with
                    -- our own SetBagItem stores the sell price a second time and
                    -- taints GameTooltip's money frame ("secret number value" in
                    -- MoneyFrame_Update). Our inventory counts come from the
                    -- hooksecurefunc on SetBagItem (UI/Tooltip.lua); the track hint
                    -- is appended below, so the tooltip stays complete.
                    if liveSlot then
                        blizzardPopulated = GameTooltip:IsOwned(self) and (GameTooltip:NumLines() or 0) > 0
                    end
                end
            end

            -- Show our custom tooltip (overrides Blizzard's if needed)
            -- Don't show tooltip for Empty/Soul pseudo-item buttons
            if blizzardPopulated then
                -- Blizzard owns the tooltip; only append our GudaBags track hint.
                Tooltip:AddTrackHint(self)
                GameTooltip:Show()
            elseif not self.isEmptySlotButton and not (self.itemData and self.itemData.isEmptySlots) then
                Tooltip:ShowForItem(self)
            end


            -- Debug item info on hover
            if ns.debugItemMode and self.itemData and self.itemData.link then
                local d = self.itemData
                local catName = "?"
                if self.categoryId then
                    local CategoryManager = ns:GetModule("CategoryManager")
                    if CategoryManager then
                        local catDef = CategoryManager:GetCategory(self.categoryId)
                        catName = catDef and catDef.name or self.categoryId
                    end
                end
                ns:Print(format("|cff00ff00[DebugItem]|r %s | ID: %s | Bag: %s Slot: %s | Count: %s | Category: %s | Quest: %s | Duration: %s",
                    d.link or "?",
                    tostring(d.itemID or "?"),
                    tostring(d.bagID or "?"),
                    tostring(d.slot or "?"),
                    tostring(d.count or 1),
                    tostring(catName),
                    tostring(d.isQuestItem or false),
                    tostring(d.hasDuration or false)
                ))

                -- Second line mirrors the category-view comparator
                -- (LayoutEngine CategorySortComparator) field for field, so a
                -- surprising order can be read straight off two hovers. Items
                -- only sort against others in the SAME category, so compare the
                -- Category above before reading anything into these keys.
                local Database = ns:GetModule("Database")
                -- categoryPriority is what orders this view; sortPriority is
                -- shown alongside it only so the two are never confused.
                local catPriority = Database and Database:GetSetting("categoryPriority") or "?"
                local bagPriority = Database and Database:GetSetting("sortPriority") or "?"
                ns:Print(format("|cff00ff00[DebugSort]|r CategoryPriority: |cffffff00%s|r (bag sortPriority: %s) | class: %s sub: %s | quality: %s | iLvl: %s | Type: %s - %s | grouped: %s",
                    tostring(catPriority),
                    tostring(bagPriority),
                    tostring(d.classID or "nil"),
                    tostring(d.subClassID or "nil"),
                    tostring(d.quality or "nil"),
                    tostring(d.itemLevel or "nil"),
                    tostring(d.itemType or "?"),
                    tostring(d.itemSubType or "?"),
                    tostring(d.isGroupedStack or false)
                ))
            end

            -- Show drag-drop indicator if cursor has item and this is a category view item
            if self.categoryId and self.gudaContainer then
                local cursorType = GetCursorInfo()
                if cursorType == "item" then
                    local CategoryDropIndicator = ns:GetModule("CategoryDropIndicator")
                    if CategoryDropIndicator then
                        CategoryDropIndicator:OnItemButtonEnter(self)
                    end
                end
            end
        end)
        if not success and ns.debugMode then
            ns:Print("OnEnter error: " .. tostring(err))
        end
    end)

    button:SetScript("OnLeave", function(self)
        -- Wrap in pcall to prevent errors
        local success, err = pcall(function()
            -- Clear shift state tracking
            self.lastShiftState = nil
            if hoveredButton == self then
                hoveredButton = nil
                hoverWatcher:Hide()
            end

            -- Call Blizzard's handler to clear cursor state (may not exist on retail)
            if ContainerFrameItemButton_OnLeave then
                ContainerFrameItemButton_OnLeave(self)
            end

            -- Hide our custom tooltip
            Tooltip:Hide()

            -- Hide drag-drop indicator
            local CategoryDropIndicator = ns:GetModule("CategoryDropIndicator")
            if CategoryDropIndicator then
                CategoryDropIndicator:OnItemButtonLeave()
            end
        end)
        if not success and ns.debugMode then
            ns:Print("OnLeave error: " .. tostring(err))
        end
    end)

    -- Hover-time work (Shift tooltip refresh, drop-indicator tracking) runs in the
    -- shared hoverWatcher above. Clear the template's OnUpdate explicitly: this
    -- used to be replaced by our own, so leaving it would revive the template's.
    button:SetScript("OnUpdate", nil)

    -- Disable template's tooltip update mechanism
    button.UpdateTooltip = nil

    -- Helper function to find current first empty slot for pseudo-items
    -- For Soul pseudo-items, find empty slot in soul bags
    -- For Empty pseudo-items, find empty slot in regular bags
    local function FindCurrentEmptySlot(btn)
        if not btn.isEmptySlotButton and not (btn.itemData and btn.itemData.isEmptySlots) then
            return nil, nil
        end

        -- Check if this is a Soul category pseudo-item
        local isSoulCategory = btn.categoryId == "Soul" or (btn.itemData and btn.itemData.isSoulSlots)
        -- Check if this is a Quiver category pseudo-item (Hunter equivalent of Soul)
        local isQuiverCategory = btn.categoryId == "Quiver" or (btn.itemData and btn.itemData.isQuiverSlots)
        -- Reagent pseudo-item: it sits in the Empty section, so only its flag tells it apart
        local isReagentSlots = btn.itemData and btn.itemData.isReagentSlots

        -- Determine if this button belongs to the bank or player bags
        -- by checking the current bagID on the button
        local currentBagID = btn.itemData and btn.itemData.bagID or btn:GetParent():GetID()
        local Constants = ns.Constants
        local isBankSlot = currentBagID == Constants.BANK_MAIN_BAG
            or (currentBagID >= Constants.BANK_BAG_MIN and currentBagID <= Constants.BANK_BAG_MAX)

        -- Use BagClassifier for accurate bag type detection
        local BagClassifier = ns:GetModule("BagFrame.BagClassifier")

        -- Build list of bag IDs to search
        local bagIDsToSearch
        if isBankSlot then
            bagIDsToSearch = Constants.BANK_BAG_IDS
        else
            bagIDsToSearch = Constants.BAG_IDS
        end

        -- Scan appropriate bags to find first empty slot
        for _, bagID in ipairs(bagIDsToSearch) do
            local numSlots = C_Container.GetContainerNumSlots(bagID)
            if numSlots and numSlots > 0 then
                -- Check bag type using BagClassifier
                local bagType = BagClassifier and BagClassifier:GetBagType(bagID) or "regular"
                local isSoulBag = (bagType == "soul")
                local isQuiverBag = (bagType == "quiver" or bagType == "ammo")

                -- Match bag type to category
                local shouldSearchThisBag = false
                if isReagentSlots then
                    shouldSearchThisBag = (bagType == "reagent")
                elseif isSoulCategory then
                    shouldSearchThisBag = isSoulBag
                elseif isQuiverCategory then
                    shouldSearchThisBag = isQuiverBag
                else
                    -- Empty category: regular bags only (backpack/main bank or regular bag type)
                    shouldSearchThisBag = (bagID == 0) or (bagID == Constants.BANK_MAIN_BAG) or (bagType == "regular")
                end

                if shouldSearchThisBag then
                    for slotID = 1, numSlots do
                        local itemInfo = C_Container.GetContainerItemInfo(bagID, slotID)
                        if not itemInfo then
                            -- Found empty slot
                            return bagID, slotID
                        end
                    end
                end
            end
        end

        return nil, nil
    end

    -- Update bagID/slotID for pseudo-item before click/drag
    local function UpdatePseudoItemSlot(btn)
        if not btn.isEmptySlotButton and not (btn.itemData and btn.itemData.isEmptySlots) then
            return false
        end

        local newBagID, newSlotID = FindCurrentEmptySlot(btn)
        if newBagID and newSlotID then
            btn.wrapper:SetID(newBagID)
            btn:SetID(newSlotID)
            if btn.itemData then
                btn.itemData.bagID = newBagID
                btn.itemData.slot = newSlotID
            end
            return true
        end

        return false  -- No empty slot found
    end

    -- Ctrl+Alt+Click to track/untrack items
    -- Also handle guild bank item clicks and read-only item linking
    button:HookScript("OnClick", function(self, mouseButton)
        -- Complete warband bank deposit (PreClick blocked the template)
        if self._warbandIntercept then
            local data = self._warbandIntercept
            self._warbandIntercept = nil
            -- Restore IDs for future clicks
            self.wrapper:SetID(data.bagID)
            self:SetID(data.slot)
            -- Deposit to warband bank
            C_Container.UseContainerItem(data.bagID, data.slot, nil, Enum.BankType.Account)
            return
        end

        -- Complete bulk mail attach / bulk trade add (PreClick blocked the template)
        if self._bulkIntercept then
            local data = self._bulkIntercept
            self._bulkIntercept = nil
            -- Restore IDs for future clicks
            self.wrapper:SetID(data.bagID)
            self:SetID(data.slot)
            data.target:Start(data.itemID, data.link)
            return
        end

        -- Complete the auction listing / mail attach (PreClick blocked the template)
        if self._rightClickIntercept then
            local data = self._rightClickIntercept
            self._rightClickIntercept = nil
            -- Restore IDs for future clicks
            self.wrapper:SetID(data.bagID)
            self:SetID(data.slot)
            data.target:PlaceFromBag(data.bagID, data.slot)
            return
        end

        -- Wrap in pcall to prevent errors from breaking item interaction
        local success, err = pcall(function()
            -- Handle shift-click to link items in chat for read-only items (cached/view mode)
            -- The template's handler doesn't work because we set IDs to 0 for read-only mode
            if mouseButton == "LeftButton" and IsShiftKeyDown() and self.isReadOnly then
                local link = self.itemData and (self.itemData.link or self.itemData.itemLink)
                if link then
                    HandleModifiedItemClick(link)
                end
                return
            end

            -- Track/untrack with Ctrl+Alt+Click
            if mouseButton == "LeftButton" and IsControlKeyDown() and IsAltKeyDown() then
                if self.itemData and self.itemData.itemID then
                    local TrackedBar = ns:GetModule("TrackedBar")
                    if TrackedBar then
                        TrackedBar:ToggleTrackItem(self.itemData.itemID)
                    end
                end
                return
            end

            -- Lock/unlock item with Ctrl+Right-Click
            if mouseButton == "RightButton" and IsControlKeyDown() and not IsAltKeyDown() and not self.isReadOnly then
                ToggleButtonLock(self)
                return
            end

            -- Pin/unpin slot with Alt+Right-Click (requires GudaBags sort on Retail)
            if mouseButton == "RightButton" and IsAltKeyDown() and not self.isReadOnly then
                ToggleButtonPin(self)
                return
            end

            -- Mark/unmark junk with Alt+Middle-Click. Blizzard routes any modified
            -- click to OnModifiedClick, where Alt does nothing, so the item is never
            -- used or sold. A BARE middle-click is treated like a right-click by
            -- Blizzard (use/sell) — never bind anything to it.
            if mouseButton == "MiddleButton" and IsAltKeyDown()
                and not IsControlKeyDown() and not IsShiftKeyDown() then
                ItemButton:ToggleJunk(self)
                return
            end

            -- Handle guild bank items (not handled by ContainerFrameItemButtonTemplate)
            if self.itemData and self.itemData.isGuildBank and not self.isReadOnly then
                local tabIndex = self.itemData.bagID  -- bagID is actually tabIndex for guild bank
                local slotIndex = self.itemData.slot

                if mouseButton == "LeftButton" then
                    if IsShiftKeyDown() and self.itemData.count and self.itemData.count > 1 then
                        -- Split stack
                        OpenStackSplitFrame(self.itemData.count, self, "BOTTOMLEFT", "TOPLEFT")
                    else
                        -- Pick up / place item
                        PickupGuildBankItem(tabIndex, slotIndex)
                    end
                elseif mouseButton == "RightButton" then
                    -- Right-click to auto-move to bags (if at guild bank)
                    local GuildBankScanner = ns:GetModule("GuildBankScanner")
                    if GuildBankScanner and GuildBankScanner:IsGuildBankOpen() then
                        AutoStoreGuildBankItem(tabIndex, slotIndex)
                    end
                end
            end
        end)
        if not success and ns.debugMode then
            ns:Print("OnClick error: " .. tostring(err))
        end
    end)

    -- Handle stack split for guild bank items
    button.SplitStack = function(self, amount)
        if self.itemData and self.itemData.isGuildBank and not self.isReadOnly then
            local tabIndex = self.itemData.bagID
            local slotIndex = self.itemData.slot
            SplitGuildBankItem(tabIndex, slotIndex, amount)
        end
    end

    -- Helper function to find where the cursor item is coming from
    -- Returns "bag", "bank", or nil if unknown
    local function GetCursorItemSource()
        -- Check player bags for locked slot. BAG_IDS, not 0..NUM_BAG_SLOTS: that
        -- stops at 4 and misses the Retail reagent bag (5), which left the source
        -- nil and made ShouldBlockSwap block reagent-to-bank swaps.
        for _, bagID in ipairs(Constants.BAG_IDS) do
            local numSlots = C_Container.GetContainerNumSlots(bagID)
            for slot = 1, numSlots do
                local itemInfo = C_Container.GetContainerItemInfo(bagID, slot)
                if itemInfo and itemInfo.isLocked then
                    return "bag"
                end
            end
        end

        -- Check bank slots for locked slot
        -- Build bank bag list based on game version
        local bankBags = {}

        -- On modern Retail (12.0+), use Character Bank Tabs
        if Constants.CHARACTER_BANK_TAB_IDS and #Constants.CHARACTER_BANK_TAB_IDS > 0 then
            for _, tabID in ipairs(Constants.CHARACTER_BANK_TAB_IDS) do
                table.insert(bankBags, tabID)
            end
        end

        -- Also check Warband/Account bank tabs
        if Constants.WARBAND_BANK_TAB_IDS and #Constants.WARBAND_BANK_TAB_IDS > 0 then
            for _, tabID in ipairs(Constants.WARBAND_BANK_TAB_IDS) do
                table.insert(bankBags, tabID)
            end
        end

        -- Use BANK_BAG_IDS as fallback (works for older Retail and Classic)
        if #bankBags == 0 and Constants.BANK_BAG_IDS and #Constants.BANK_BAG_IDS > 0 then
            for _, bagID in ipairs(Constants.BANK_BAG_IDS) do
                table.insert(bankBags, bagID)
            end
        end

        for _, bagID in ipairs(bankBags) do
            local numSlots = C_Container.GetContainerNumSlots(bagID)
            if numSlots and numSlots > 0 then
                for slot = 1, numSlots do
                    local itemInfo = C_Container.GetContainerItemInfo(bagID, slot)
                    if itemInfo and itemInfo.isLocked then
                        return "bank"
                    end
                end
            end
        end

        return nil
    end

    -- Helper function to check if swap should be BLOCKED
    -- Returns true to BLOCK swap (same container - no swapping within bag or within bank)
    -- Returns false to ALLOW swap (cross-container only - bag↔bank)
    local function ShouldBlockSwap(targetButton)
        -- Only block in category view with valid target
        if not targetButton.categoryId or not targetButton.itemData then
            return false
        end

        local cursorType, cursorItemID = GetCursorInfo()
        if cursorType ~= "item" or not cursorItemID then
            return false
        end

        -- Determine if this is a cross-container operation
        -- Cross-container swaps (bag↔bank) are ALLOWED
        -- Same-container swaps (bag→bag or bank→bank) are BLOCKED
        if targetButton.gudaContainer then
            local containerName = targetButton.gudaContainer:GetName()
            local cursorSource = GetCursorItemSource()

            if containerName == "GudaBankContainer" then
                -- Target is in bank
                if cursorSource == "bag" then
                    return false  -- Bag to Bank - ALLOW
                else
                    return true   -- Bank to Bank - BLOCK
                end
            end

            if containerName == "GudaBagsSecureContainer" then
                -- Target is in bag
                if cursorSource == "bank" then
                    return false  -- Bank to Bag - ALLOW
                else
                    return true   -- Bag to Bag - BLOCK
                end
            end
        end

        -- Same container operation - block the swap
        return true
    end

    -- Prevent swapping via click within the same container (bag or bank)
    -- Only allow cross-container swaps (bag↔bank)
    -- Also update pseudo-item slots to use current empty slot
    -- NOTE: On Retail, skip these operations to avoid tainting the secure click handler
    button:HookScript("PreClick", function(self, mouseButton)
        -- (UIErrorsFrame suppression was removed: hooking it tainted Blizzard's
        -- secure unit frame code, maxHealth comparisons etc.)

        -- Intercept right-click to deposit into warband bank instead of character bank
        -- The secure template calls UseContainerItem without bankType, defaulting to character bank
        if ns.IsRetail and mouseButton == "RightButton" and not IsModifiedClick() then
            local RetailBankScanner = ns:GetModule("RetailBankScanner")
            local BankFooter = ns:GetModule("BankFrame.BankFooter")
            if RetailBankScanner and RetailBankScanner:IsBankOpen()
               and BankFooter and BankFooter:GetCurrentBankType() == "warband"
               and self.itemData and self.itemData.itemID
               and not self.itemData.isGuildBank and not self.isReadOnly then
                -- Only intercept bag items (not bank items being withdrawn)
                local isBagItem = false
                for _, id in ipairs(Constants.BAG_IDS) do
                    if self.itemData.bagID == id then
                        isBagItem = true
                        break
                    end
                end
                if isBagItem then
                    self._warbandIntercept = { bagID = self.itemData.bagID, slot = self.itemData.slot }
                    -- SetID(0) blocks the secure template's default UseContainerItem
                    -- Wrapped in pcall to contain any taint propagation
                    pcall(function()
                        self.wrapper:SetID(0)
                        self:SetID(0)
                    end)
                end
            end
        end

        -- Shift+Right-Click at a mailbox: attach every copy of this item across the
        -- bags (see UI/MailFrame/MailBulkSend.lua). While trading: put every copy
        -- into the free trade slots (see UI/TradeBulkAdd.lua). The template would
        -- open the split-stack frame, so neuter it and let the OnClick hook run the
        -- bulk path. Each CanStart() is false unless its window is open, so an
        -- ordinary Shift+Right-Click elsewhere never touches the IDs.
        if mouseButton == "RightButton" and IsShiftKeyDown()
           and not IsControlKeyDown() and not IsAltKeyDown()
           and not InCombatLockdown()
           and not self.isReadOnly and not self.isEmptySlotButton
           and self.itemData and self.itemData.itemID
           and not self.itemData.isGuildBank
           and not self.itemData.isEmptySlots and not self.itemData.isSoulSlots then
            local BagStacks = ns:GetModule("BagStacks")
            local bulkTarget = BagStacks and BagStacks:GetBulkTarget()
            if bulkTarget then
                self._bulkIntercept = {
                    target = bulkTarget,
                    bagID = self.itemData.bagID,
                    slot = self.itemData.slot,
                    itemID = self.itemData.itemID,
                    link = self.itemData.link or self.itemData.itemLink,
                }
                -- SetID(0) blocks the secure template's default UseContainerItem
                -- Wrapped in pcall to contain any taint propagation
                pcall(function()
                    self.wrapper:SetID(0)
                    self:SetID(0)
                end)
            end
        end

        -- Plain right-click that the template would turn into "use item":
        --  * legacy auction house window: list the item (Create Auction slot). The
        --    modern window already does this through the template.
        --  * mailbox on its Inbox tab: switch to Send Mail and attach the item. The
        --    Send Mail tab already attaches through the template.
        if mouseButton == "RightButton" and not IsModifiedClick()
           and not self.isReadOnly and not self.isEmptySlotButton then
            local target = ns:GetModule("AuctionSell")
            if not (target and target:ShouldInterceptRightClick(self.itemData)) then
                target = ns:GetModule("MailAttach")
                if not (target and target:ShouldInterceptRightClick(self.itemData)) then
                    target = nil
                end
            end
            if target then
                self._rightClickIntercept = { bagID = self.itemData.bagID, slot = self.itemData.slot, target = target }
                -- SetID(0) blocks the secure template's default UseContainerItem
                pcall(function()
                    self.wrapper:SetID(0)
                    self:SetID(0)
                end)
            end
        end

        -- On Retail, don't do anything that could taint the secure click path
        -- Protection is handled via spell guard (OnUpdate) and merchant overlays
        if ns.IsRetail then return end

        -- For pseudo-item buttons, update to current empty slot BEFORE secure handler runs
        if self.isEmptySlotButton or (self.itemData and self.itemData.isEmptySlots) then
            local cursorType = GetCursorInfo()
            if cursorType == "item" then
                UpdatePseudoItemSlot(self)
            end
            return  -- Don't check same-category for pseudo-items
        end

        if mouseButton == "LeftButton" and ShouldBlockSwap(self) then
            ClearCursor()
        end
    end)

    -- Custom OnReceiveDrag to prevent swapping items within the same container
    -- Only allows cross-container swaps (bag↔bank)
    -- Also handles pseudo-item buttons to place items in current empty slot
    -- Also handles guild bank items
    local originalReceiveDrag = button:GetScript("OnReceiveDrag")
    button:SetScript("OnReceiveDrag", function(self)
        -- Handle guild bank items (works on both Classic and Retail)
        if self.itemData and self.itemData.isGuildBank and not self.isReadOnly then
            local cursorType = GetCursorInfo()
            if cursorType == "item" then
                local tabIndex = self.itemData.bagID
                local slotIndex = self.itemData.slot
                PickupGuildBankItem(tabIndex, slotIndex)
            end
            return
        end

        -- For pseudo-item buttons (Empty/Soul), find current empty slot
        if self.isEmptySlotButton or (self.itemData and self.itemData.isEmptySlots) then
            local cursorType = GetCursorInfo()
            if cursorType == "item" then
                local newBagID, newSlotID = FindCurrentEmptySlot(self)
                if newBagID and newSlotID then
                    -- Place item in the current first empty slot
                    C_Container.PickupContainerItem(newBagID, newSlotID)
                end
            end
            return
        end

        -- Block same-container swaps (only allow cross-container bag↔bank)
        -- This check applies to both Classic and Retail
        if ShouldBlockSwap(self) then
            ClearCursor()
            return
        end

        -- Allow cross-container swap (bag↔bank)
        -- Use itemData for bag/slot since GudaBags uses pooled buttons
        if self.itemData and self.itemData.bagID and self.itemData.slot then
            C_Container.PickupContainerItem(self.itemData.bagID, self.itemData.slot)
        elseif originalReceiveDrag then
            originalReceiveDrag(self)
        end
    end)

    return button
end

function ItemButton:Acquire(parent)
    -- Lazy initialize pool on first use
    if not buttonPool then
        buttonPool = CreateObjectPool(
            function() return CreateButton(parent) end,
            ResetButton
        )
    end

    local button = buttonPool:Acquire()
    button._pooledActive = true  -- O(1) active flag (see ItemButton:Release)
    button.wrapper:SetParent(parent)
    button.wrapper:SetShown(true)  -- Use SetShown to avoid taint during combat
    button:SetShown(true)
    button.owner = parent

    -- Note: Masque registration is deferred to SetItem/SetEmpty so it runs AFTER button sizing.
    -- Registering here (before sizing) causes Masque to override icon anchors at the wrong size.

    -- Apply retail slot textures immediately so first-open doesn't flash default
    ApplyThemeToButton(button, GetEffectiveSlotTextures())

    return button
end

function ItemButton:Release(button)
    if not buttonPool then return end

    -- Guard against double-release. This used to linearly scan EnumerateActive()
    -- on every call: O(active) per release, so releasing N buttons was O(N*active)
    -- — quadratic, and the pool is shared across bags/bank/guild bank/mail (can be
    -- ~600 active). An O(1) flag (set in Acquire, cleared in ResetButton) replaces it.
    if not button or not button._pooledActive then return end

    -- Keep button.currentSize intact: a pooled button reused at the same icon size
    -- can then skip the redundant SetSize/Masque re-register in EnsureButtonSize.
    -- (EnsureButtonSize still resizes correctly when the size actually differs.)

    -- Release to pool (ResetButton callback handles hide/clear/anchors)
    buttonPool:Release(button)
end

function ItemButton:ReleaseAll(owner)
    if not buttonPool then return end

    -- If owner specified, we need to iterate and release matching buttons
    if owner then
        -- Collect buttons to release (can't modify during iteration)
        local toRelease = {}
        for button in buttonPool:EnumerateActive() do
            if button.owner == owner then
                table.insert(toRelease, button)
            end
        end
        for _, button in ipairs(toRelease) do
            self:Release(button)
        end
    else
        -- Release all - pool's ReleaseAll handles cleanup via ResetButton callback
        -- Skip visual reset here - will be done in SetItem when button is reused
        buttonPool:ReleaseAll()
    end
end

-- Pre-create buttons so they're available during combat
-- ContainerFrameItemButtonTemplate is a secure template that cannot be created during combat
-- Call this on PLAYER_LOGIN before entering combat
function ItemButton:PreWarm(parent, count)
    count = count or 200  -- Default to 200 buttons (enough for all bag slots + buffer)

    -- Initialize pool if needed
    if not buttonPool then
        buttonPool = CreateObjectPool(
            function() return CreateButton(parent) end,
            ResetButton
        )
    end

    -- Create buttons by acquiring from pool
    for i = 1, count do
        local button = buttonPool:Acquire()
        button.wrapper:SetParent(parent)
    end

    -- Release all back to pool so they're available for use
    buttonPool:ReleaseAll()

end

-- Grow the pool until at least `total` buttons exist. Out of combat only: this is
-- what lets every in-combat relayout run without reaching CreateFrame. A no-op once
-- the pool is big enough, so callers can run it on every bag change. Releases only
-- the buttons it acquired itself, never another consumer's.
function ItemButton:EnsureTotal(parent, total)
    if InCombatLockdown() or not total or buttonIndex >= total then return end
    if not buttonPool then
        buttonPool = CreateObjectPool(function() return CreateButton(parent) end, ResetButton)
    end
    local taken = {}
    while buttonIndex < total do
        local b = buttonPool:Acquire()  -- free buttons first, then new ones
        b.wrapper:SetParent(parent)
        taken[#taken + 1] = b
    end
    for _, b in ipairs(taken) do buttonPool:Release(b) end
end

-- Background pool growth: secure-frame creation is the bulk of the first big open
-- (e.g. a warband bank's All-Tabs view needs ~550 buttons but PreWarm only makes
-- ~200, so ~350 are created on the spot — a visible freeze). This grows the pool to
-- `target` in small batches across idle frames AFTER login, so by the time the bank
-- opens the buttons already exist. Out of combat only (secure frames can't be created
-- in combat); it pauses during combat and resumes after. Holds the batch acquired
-- until `target` is reached, then releases all back to the pool as free buttons.
local bgGrowTicker = nil
function ItemButton:BackgroundGrowPool(parent, target, perTick, interval)
    if bgGrowTicker then return end  -- already running / done
    if not buttonPool then
        buttonPool = CreateObjectPool(function() return CreateButton(parent) end, ResetButton)
    end
    target = target or 750
    perTick = perTick or 15
    local held = {}
    -- Active buttons that are not ours and were already there when growth (re)started.
    -- Zero at start; re-measured after a combat hand-back (see below), because the bag
    -- frame may legitimately be holding buttons then.
    local baseActive = 0
    local resumeAfterCombat = false
    local function finish(ticker)
        for _, b in ipairs(held) do buttonPool:Release(b) end
        held = {}
        ticker:Cancel()
        bgGrowTicker = nil
    end
    bgGrowTicker = C_Timer.NewTicker(interval or 0.05, function(ticker)
        -- Don't create secure frames in combat; resume on the next tick after combat.
        -- Hand the batch back first: it was taken from the free list, and holding it
        -- through a fight would leave an in-combat bag relayout with no free buttons
        -- (a pull just after login/reload lands right in this window).
        if InCombatLockdown() then
            if #held > 0 then
                for _, b in ipairs(held) do buttonPool:Release(b) end
                held = {}
            end
            resumeAfterCombat = true
            return
        end
        if resumeAfterCombat and buttonPool.GetNumActive then
            resumeAfterCombat = false
            baseActive = buttonPool:GetNumActive()
        end
        -- If a real consumer (bag/bank/guild bank) acquired buttons, it's already
        -- growing the pool itself — release our batch and stop so we don't compete.
        if buttonPool.GetNumActive and buttonPool:GetNumActive() > baseActive + #held then
            finish(ticker)
            return
        end
        for _ = 1, perTick do
            if #held >= target then
                finish(ticker)
                return
            end
            local b = buttonPool:Acquire()  -- reuses free first, then creates new
            b.wrapper:SetParent(parent)
            b:SetShown(false)
            b.wrapper:SetShown(false)
            held[#held + 1] = b
        end
    end)
end

-- Longest base global cooldown. No real item cooldown is this short, so anything at
-- or under it is the GCD showing through on bag items.
local MAX_GCD_DURATION = 1.5

-- Check if a cooldown is just the GCD (matches global cooldown start/duration)
local function IsGlobalCooldown(start, duration)
    -- WoW: Forever puts the GCD (1.5s) on bag items when wanding, but the GCD spell
    -- 61304 does not report a matching cooldown there, so the comparison below
    -- never matched and every item spun. Duration alone identifies it.
    if duration <= MAX_GCD_DURATION + 0.01 then return true end
    -- Keep the spell match for GCDs longer than the base value (TBC wand shots).
    if not GetSpellCooldown then return false end
    local gcdStart, gcdDuration = GetSpellCooldown(61304)  -- Global Cooldown spell
    if not gcdStart or gcdStart == 0 then return false end
    return start == gcdStart and math.abs(duration - gcdDuration) < 0.01
end

-- Shared with QuestBar/TrackedBar so every bag-item cooldown skips the GCD (Rule 7)
function ItemButton:IsGlobalCooldown(start, duration)
    return IsGlobalCooldown(start, duration)
end

-- Modules the item mark reads on every draw. Looked up once, on first use: both
-- load after this file.
local markCategoryManager, markEquipmentSets
local function GetMarkModules()
    if not markCategoryManager then
        markCategoryManager = ns:GetModule("CategoryManager")
        markEquipmentSets = ns:GetModule("EquipmentSets")
    end
    return markCategoryManager, markEquipmentSets
end

-- Cached settings for batch updates (set by SetItemBatch or refreshed on demand)
local cachedSettings = nil
local cachedSettingsFrame = 0  -- Frame number when cached

local function GetCachedSettings()
    local currentFrame = GetTime()
    -- Cache settings for 0.1 second to avoid repeated lookups during batch updates
    if not cachedSettings or (currentFrame - cachedSettingsFrame) > 0.1 then
        cachedSettings = {
            iconSize = Database:GetSetting("iconSize"),
            bgAlpha = Database:GetSetting("bgAlpha") / 100,
            iconFontSize = Database:GetSetting("iconFontSize"),
            grayoutJunk = Database:GetSetting("grayoutJunk"),
            equipmentBorders = Database:GetSetting("equipmentBorders"),
            otherBorders = Database:GetSetting("otherBorders"),
            markUnusableItems = Database:GetSetting("markUnusableItems"),
            markCombatGear = Database:GetSetting("markCombatGear"),
            markEquipmentSets = Database:GetSetting("markEquipmentSets"),
            showEquipSetCategories = Database:GetSetting("showEquipSetCategories"),
            showItemLevel = Database:GetSetting("showItemLevel"),
            showCharges = Database:GetSetting("showCharges"),
            showBoeLabel = Database:GetSetting("showBoeLabel"),
            showBoaLabel = Database:GetSetting("showBoaLabel"),
            markCosmeticItems = Database:GetSetting("markCosmeticItems"),
            lockPinIconScale = Database:GetSetting("lockPinIconScale"),
            setMarkIconScale = Database:GetSetting("setMarkIconScale"),
        }
        cachedSettingsFrame = currentFrame
    end
    return cachedSettings
end

-- Invalidate cached settings (call when settings change)
function ItemButton:InvalidateSettingsCache()
    cachedSettings = nil
end

-- Register button with Masque after sizing is complete, then reapply icon anchoring
-- Masque overrides icon anchors as part of skinning, so we must re-anchor after registration
local function ApplyMasqueAfterSizing(button)
    if ns.suspectDisabled and ns.suspectDisabled.masque then return end
    if button._masqueApplied then return end
    local MasqueModule = ns:GetModule("Masque")
    if not MasqueModule or not MasqueModule:IsActive() or not button.owner then return end

    MasqueModule:AddButton(button, button.owner.masqueGroup or "Bags")
    button._masqueApplied = true

    -- Reapply icon anchoring after Masque (Masque may override SetAllPoints)
    local icon = button.icon or button.Icon
    if icon then
        icon:ClearAllPoints()
        icon:SetAllPoints(button)
    end
end

-- Lock, pin and set-mark pixel sizes are tuned for a 37px button; fixed, they
-- read as specks on large buttons. So they scale with the button, times the
-- player's lockPinIconScale (lock, pin) or setMarkIconScale (set mark). At 37px
-- and 100% the result is the tuned pixels.
local MARKER_BASE_BUTTON = 37

local function ScaleMarker(px, factor)
    return math.max(1, math.floor(px * factor + 0.5))
end

-- Size a corner mark and its shadow. The shadow is the mark plus one border
-- width on each side, not rounded separately, so it stays centred at any scale.
-- The shadow keeps its creation anchor (corner, 0, 0).
local function SizeCornerMark(button, icon, shadow, f)
    local border = ScaleMarker(1, f)
    local markSize = ScaleMarker(13, f)
    icon:SetSize(markSize, markSize)
    icon:ClearAllPoints()
    icon:SetPoint("BOTTOMLEFT", button, "BOTTOMLEFT", border, border)
    shadow:SetSize(markSize + 2 * border, markSize + 2 * border)
end

local function ApplyMarkerSize(button, size)
    if not button.userLockIcon then return end
    local settings = GetCachedSettings()
    local lockPinScale = settings.lockPinIconScale or 100
    local setMarkScale = settings.setMarkIconScale or 100
    -- One number for (size, both scales): the sliders fire on every drag tick
    -- and every SetItem lands here, so an unchanged button costs a single compare
    local key = size * 1000000 + lockPinScale * 1000 + setMarkScale
    if button._markerKey == key then return end
    button._markerKey = key

    local f = (size / MARKER_BASE_BUTTON) * (lockPinScale / 100)
    -- Outline derived from the padlock like the corner-mark shadow, so it stays centred
    local border = ScaleMarker(1, f)
    local lockSize = ScaleMarker(9, f)
    local strokeSize = lockSize + 2 * border
    local lockX, lockY = ScaleMarker(4, f), ScaleMarker(3, f)

    -- The padlock hangs off the corner; scaling its offsets makes it grow outward
    button.userLockIcon:SetSize(lockSize, lockSize)
    button.userLockIcon:ClearAllPoints()
    button.userLockIcon:SetPoint("BOTTOMRIGHT", button, "BOTTOMRIGHT", lockX, -lockY)
    button.userLockIconStroke:SetSize(strokeSize, strokeSize)
    button.userLockIconStroke:ClearAllPoints()
    button.userLockIconStroke:SetPoint("BOTTOMRIGHT", button, "BOTTOMRIGHT", lockX + border, -(lockY + border))

    SizeCornerMark(button, button.pinIcon, button.pinIconShadow, f)
    SizeCornerMark(button, button.equipSetIcon, button.equipSetIconShadow,
        (size / MARKER_BASE_BUTTON) * (setMarkScale / 100))
end

-- Resize a pool button. If Masque has already skinned it, unregister first so
-- ApplyMasqueAfterSizing's next AddButton re-skins at the new size. Mirrors
-- TrackedBar:UpdateSize — Masque caches region geometry at AddButton time
-- and Group:ReSkin does not refresh it.
local function EnsureButtonSize(button, size)
    -- Before the early return: a pooled button can come back at the same size
    -- after the marker scale changed while it sat in the pool
    ApplyMarkerSize(button, size)
    if button.currentSize == size then return end

    if button._masqueApplied then
        local MasqueModule = ns:GetModule("Masque")
        if MasqueModule and MasqueModule:IsActive() then
            MasqueModule:RemoveButton(button)
        end
        button._masqueApplied = false
    end

    button:SetSize(size, size)
    if button.wrapper then
        button.wrapper:SetSize(size, size)
    end
    button.currentSize = size

    UpdateSlotBackgroundSize(button, size)
end

-- Show the inner shadow glow in a color. The 4 gradient textures only depend on
-- the color, so cache the last-applied color on the button and skip the 4
-- SetGradient calls when it's unchanged AND the glow is still shown. The
-- IsShown() check makes this robust against the other code paths that hide
-- innerShadow directly (ResetButton/SetEmpty/pseudo) without touching them.
-- File-level (not per-SetItem closures) so a render doesn't allocate two
-- closures per button.
local function ShowInnerShadow(button, color)
    if ns.suspectDisabled and ns.suspectDisabled.glow then
        if button.innerShadow then
            for _, tex in pairs(button.innerShadow) do tex:Hide() end
        end
        return
    end
    if button.innerShadow then
        local r, g, b = color[1], color[2], color[3]
        if button._glowR == r and button._glowG == g and button._glowB == b
            and button.innerShadow.top:IsShown() then
            return  -- already showing this exact glow — nothing to rebuild
        end
        button._glowR, button._glowG, button._glowB = r, g, b
        button.innerShadow.top:SetGradient("VERTICAL", CreateColor(r, g, b, 0), CreateColor(r, g, b, 0.5))
        button.innerShadow.bottom:SetGradient("VERTICAL", CreateColor(r, g, b, 0.5), CreateColor(r, g, b, 0))
        button.innerShadow.left:SetGradient("HORIZONTAL", CreateColor(r, g, b, 0.5), CreateColor(r, g, b, 0))
        button.innerShadow.right:SetGradient("HORIZONTAL", CreateColor(r, g, b, 0), CreateColor(r, g, b, 0.5))
        for _, tex in pairs(button.innerShadow) do tex:Show() end
    end
end

local function HideInnerShadow(button)
    if button.innerShadow then
        for _, tex in pairs(button.innerShadow) do tex:Hide() end
    end
end

-- For the frames' incremental updates: a rescan can flip an item's usable
-- verdict while it never leaves its slot (fresh records on bank open, a
-- skill-up), so an unchanged itemID is not enough to skip SetItem — the red
-- overlay would keep the old verdict until the item moves. Checked even with
-- the overlay off: the search "usable" filter reads the button's record too.
function ItemButton:UsabilityChanged(button, newItemData)
    local shown = button.itemData
    return newItemData ~= nil and shown ~= nil and shown.itemID ~= nil
        and shown.isUsable ~= newItemData.isUsable
end

function ItemButton:SetItem(button, itemData, size, isReadOnly)
    ns:ProfileBump("SetItem.calls")
    -- Hide Blizzard template's built-in textures (they may re-show from events)
    if button.IconBorder then button.IconBorder:Hide() end
    if button.IconOverlay then button.IconOverlay:Hide() end
    if button.NewItemTexture then button.NewItemTexture:Hide() end
    if button.BattlepayItemTexture then button.BattlepayItemTexture:Hide() end
    local MasqueModule = ns:GetModule("Masque")
    local masqueActive = MasqueModule and MasqueModule:IsActive()
    -- Don't hide NormalTexture when Masque is active — Masque manages it
    if not masqueActive then
        local normalTex = button:GetNormalTexture()
        if normalTex then normalTex:Hide() end
    end

    -- Reset visual state from previous item (lazy cleanup)
    -- These elements might not be explicitly set below
    button:SetAlpha(1)
    -- Clear pseudo-slot flags: a recycled Empty pseudo button reused for a real item
    -- must not keep them (recycle skips ResetButton). The pseudo branch below
    -- re-sets isEmptySlotButton when applicable.
    button.isEmptySlotButton = nil
    if button.trackedIcon then button.trackedIcon:Hide() end
    if button.trackedIconShadow then button.trackedIconShadow:Hide() end
    if button.equipSetIcon then button.equipSetIcon:Hide() end
    if button.equipSetIconShadow then button.equipSetIconShadow:Hide() end
    if button.questIcon then button.questIcon:Hide() end
    if button.questStarterIcon then button.questStarterIcon:Hide() end
    if button.junkIcon then button.junkIcon:Hide() end
    if button.craftingQualityIcon then button.craftingQualityIcon:Hide() end
    if button.pinIcon then button.pinIcon:Hide() end
    if button.pinIconShadow then button.pinIconShadow:Hide() end

    -- A lock only the button knows about carries over while it keeps the same slot.
    -- Live containers only: UpdateLockForItem never runs for guild bank or read-only
    -- buttons, and there no live re-check would ever clear a carried lock.
    local prev = button.itemData
    local carriedLock = button.slotLocked and not isReadOnly
        and prev ~= nil and itemData ~= nil and not itemData.isGuildBank
        and prev.bagID == itemData.bagID and prev.slot == itemData.slot or false

    button.itemData = itemData
    button.isReadOnly = isReadOnly or false
    button.slotLocked = false  -- set below for real items

    local settings = GetCachedSettings()
    size = size or settings.iconSize

    ns:ProfileStart("setitem.masque")
    EnsureButtonSize(button, size)

    -- Register with Masque after sizing (deferred from Acquire to avoid icon anchor issues)
    ApplyMasqueAfterSizing(button)
    ns:ProfileStop("setitem.masque")

    button.slotBackground:SetVertexColor(0.5, 0.5, 0.5, settings.bgAlpha)

    ApplyFontSize(button, settings.iconFontSize)

    -- Special handling for "Empty" and "Soul" category pseudo-items
    if itemData and itemData.isEmptySlots then
        -- Display texture with count
        SetItemButtonTexture(button, itemData.texture or "Interface\\PaperDoll\\UI-PaperDoll-Slot-Bag")
        SetItemButtonCount(button, itemData.emptyCount or 0)

        -- Gray out both Empty and Soul pseudo-items for consistent appearance
        SetItemButtonDesaturated(button, true)

        -- Hide all overlays
        button.border:Hide()
        if button.innerShadow then
            for _, tex in pairs(button.innerShadow) do tex:Hide() end
        end
        button.unusableOverlay:Hide()
        button.junkOverlay:Hide()
        button.lockOverlay:Hide()
        if button.itemLevelText then button.itemLevelText:Hide() end
        if button.chargesText then button.chargesText:Hide() end
        if button.boeText then button.boeText:Hide() end
        if button.cosmeticOverlay then button.cosmeticOverlay:Hide() end
        if button.upgradeArrow then button.upgradeArrow:Hide() end
        HideTransmogIcon(button)
        HideUpgradeTrackIcon(button)
        if button.cooldown then CooldownFrame_Set(button.cooldown, 0, 0, false) end
        -- A recycled button may still carry a locked item's lock icon and its
        -- vendor/spell click blockers; with no itemID this clears all three.
        self:UpdateUserLockIcon(button)

        -- Mark this button as empty slot handler
        button.isEmptySlotButton = true

        -- Set real bagID/slot so template's click handler places items correctly
        -- itemData now contains real bagID/slot of first empty slot
        button.wrapper:SetID(itemData.bagID)
        button:SetID(itemData.slot)

        -- Refresh tooltip in place if user is hovering this pseudo-slot
        -- (e.g. another bag-update changed the empty count).
        -- Skip while an item is on the cursor (see note at the normal-item path).
        if GameTooltip:IsOwned(button) and not InCombatLockdown() and not GetCursorInfo() then
            local onEnter = button:GetScript("OnEnter")
            if onEnter then onEnter(button) end
        end

        return
    end

    if itemData then
        -- Set IDs for ContainerFrameItemButtonTemplate's secure click handler
        -- Use invalid IDs for read-only mode or guild bank items to prevent template from
        -- interfering (guild bank items are handled by our own OnClick hook)
        if isReadOnly or itemData.isGuildBank then
            -- Set to 0 for read-only mode or guild bank items
            -- Guild bank items use their own click handler, not the template's
            button.wrapper:SetID(0)
            button:SetID(0)
        else
            button.wrapper:SetID(itemData.bagID)
            button:SetID(itemData.slot)
        end

        -- Use template's built-in functions for icon and count
        SetItemButtonTexture(button, ResolveButtonIcon(itemData))
        SetItemButtonCount(button, itemData.count)

        -- Keep template's visual elements hidden (we use our own)
        if button.IconBorder then button.IconBorder:Hide() end
        if button.IconOverlay then button.IconOverlay:Hide() end

        -- Junk is read three times below; evaluate it once
        local isJunk = IsJunkItem(itemData)

        -- Apply gray overlay for junk items
        if settings.grayoutJunk and isJunk then
            button.junkOverlay:Show()
        else
            button.junkOverlay:Hide()
        end

        -- Determine quest indicator status (used for both border and quest icons below)
        local showQuestIndicator = not (itemData.quality == 0 and isJunk) and (itemData.isQuestItem or (itemData.hasDuration and itemData.itemID and GetItemSpell(itemData.itemID)))

        -- Quality border (quest items override with golden border)
        -- These are quality indicators that coexist with Masque's button chrome
        -- equipmentBorders = uncommon (green) and above for all item types
        -- otherBorders = white/common items only
        local showBorder = false
        if itemData.quality and itemData.quality >= 2 then
            showBorder = settings.equipmentBorders
        elseif itemData.quality and itemData.quality == 1 then
            showBorder = settings.otherBorders
        end

        ns:ProfileStart("setitem.glow")
        if showQuestIndicator then
            local questColor = itemData.isQuestStarter and Constants.COLORS.QUEST_STARTER or Constants.COLORS.QUEST
            button.border:SetVertexColor(questColor[1], questColor[2], questColor[3], 1)
            button.border:Show()
            ShowInnerShadow(button, questColor)
        elseif showBorder and itemData.quality ~= nil then
            local color = Constants.QUALITY_COLORS[itemData.quality]
            if color then
                button.border:SetVertexColor(color[1], color[2], color[3], 1)
                button.border:Show()
                ShowInnerShadow(button, color)
            else
                button.border:Hide()
                HideInnerShadow(button)
            end
        else
            button.border:Hide()
            HideInnerShadow(button)
        end
        ns:ProfileStop("setitem.glow")

        -- The scanner snapshots `locked` at scan time, which during an equip-swap
        -- can capture the item while it is transiently locked. When the snapshot
        -- claims locked, verify against the live API for real container items so a
        -- stale lock doesn't leave the slot greyed. Guild-bank and cached/read-only
        -- views keep the snapshot value (the live container API doesn't apply).
        -- carriedLock: a lock UpdateLockForItem saw after the last scan (an item
        -- picked up onto the cursor fires no BAG_UPDATE), kept across a redraw.
        -- Nothing is written back into the scanner's record: mid-move the live slot
        -- can hold a different item than that record describes.
        local isLocked = itemData.locked or carriedLock
        if isLocked and not isReadOnly and not itemData.isGuildBank
            and itemData.bagID and itemData.slot then
            local liveInfo = C_Container.GetContainerItemInfo(itemData.bagID, itemData.slot)
            if liveInfo then
                isLocked = liveInfo.isLocked or false
            end
        end

        button.slotLocked = isLocked or false
        if isLocked then
            button.lockOverlay:Show()
            SetItemButtonDesaturated(button, true)
        else
            button.lockOverlay:Hide()
            SetItemButtonDesaturated(button, false)
        end

        -- Update cooldown (skip GCD to avoid spinning every item on wand/ability use)
        ns:ProfileStart("si.cooldown")
        local isOnCooldown = false
        -- Guild-bank bagID is a tab index: the container API would read the player's bag
        if button.cooldown and not isReadOnly and not itemData.isGuildBank then
            local start, duration, enable = C_Container.GetContainerItemCooldown(itemData.bagID, itemData.slot)
            if start and duration and enable and enable > 0 and duration > 0 and not IsGlobalCooldown(start, duration) then
                CooldownFrame_Set(button.cooldown, start, duration, true)
                isOnCooldown = true
            else
                CooldownFrame_Set(button.cooldown, 0, 0, false)
            end
        elseif button.cooldown then
            CooldownFrame_Set(button.cooldown, 0, 0, false)
        end
        ns:ProfileStop("si.cooldown")

        button.itemOnCooldown = isOnCooldown
        ApplyUnusableOverlay(button, itemData, settings, isOnCooldown)

        if button.junkIcon then
            if isJunk then
                button.junkIcon:Show()
            else
                button.junkIcon:Hide()
            end
        end

        -- Quest item icons (starter = exclamation, regular = question mark)
        if button.questStarterIcon then
            if itemData.isQuestStarter then
                button.questStarterIcon:Show()
            else
                button.questStarterIcon:Hide()
            end
        end
        if button.questIcon then
            if showQuestIndicator and not itemData.isQuestStarter then
                button.questIcon:Show()
            else
                button.questIcon:Hide()
            end
        end

        ApplyCraftingQualityIcon(button, size)

        -- Tracked item icon
        if button.trackedIcon then
            local TrackedBar = ns:GetModule("TrackedBar")
            if TrackedBar and TrackedBar:IsTracked(itemData.itemID) then
                button.trackedIcon:Show()
                if button.trackedIconShadow then
                    button.trackedIconShadow:Show()
                end
            else
                button.trackedIcon:Hide()
                if button.trackedIconShadow then
                    button.trackedIconShadow:Hide()
                end
            end
        end

        -- Category mark icon (equipment sets + any category with a mark)
        if button.equipSetIcon then
            local markIcon = nil

            local CategoryManager, EquipSets = GetMarkModules()

            -- Equipment set mark (higher priority): decided by the item itself. The
            -- set's category (only exists while set categories are on) can override the icon.
            if settings.markEquipmentSets and itemData.itemID and EquipSets:IsInSet(itemData.itemID) then
                markIcon = "Interface\\AddOns\\GudaBags\\Assets\\equipment.png"
                if settings.showEquipSetCategories then
                    local _, setDef = CategoryManager:GetItemSetCategory(itemData.itemID)
                    if setDef and setDef.categoryMark then
                        markIcon = setDef.categoryMark
                    end
                end
            end

            -- General category mark (if no equipment set mark). Never an equipment
            -- set section's: categoryId is only reassigned on a rebuild, so a button
            -- reused for another item can still carry the old set section's id.
            if not markIcon and button.categoryId then
                local catDef = CategoryManager:GetCategory(button.categoryId)
                if catDef and catDef.categoryMark and not catDef.isEquipSet then
                    markIcon = catDef.categoryMark
                end
            end

            if markIcon then
                button.equipSetIcon:SetTexture(markIcon)
                button.equipSetIcon:Show()
                if button.equipSetIconShadow then
                    button.equipSetIconShadow:SetTexture(markIcon)
                    button.equipSetIconShadow:Show()
                end
            else
                button.equipSetIcon:Hide()
                if button.equipSetIconShadow then button.equipSetIconShadow:Hide() end
            end
        end

        -- Item level display (Weapon classID=2, Armor classID=4).
        -- Text color matches the quality border so iLvl is visually grouped with
        -- the other quality indicators (border, BoE label) on the same icon.
        if button.itemLevelText then
            local isEquip = itemData.classID and (itemData.classID == 2 or itemData.classID == 4)
            if settings.showItemLevel and isEquip and itemData.itemLevel and itemData.itemLevel > 0 and (itemData.quality or 0) > 0 then
                button.itemLevelText:SetText(itemData.itemLevel)
                local c = Constants.QUALITY_COLORS[itemData.quality]
                if c then
                    button.itemLevelText:SetTextColor(c[1], c[2], c[3], 1)
                else
                    button.itemLevelText:SetTextColor(1, 1, 1, 1)
                end
                button.itemLevelText:Show()
            else
                button.itemLevelText:Hide()
            end
        end

        -- Charges display (Wizard Oil, Sharpening Stones, etc.)
        ns:ProfileStart("si.charges")
        if button.chargesText then
            local charges = nil
            if settings.showCharges and not isReadOnly and not itemData.isGuildBank then
                local TooltipScanner = ns:GetModule("TooltipScanner")
                if TooltipScanner then
                    charges = TooltipScanner:GetCharges(itemData.bagID, itemData.slot)
                end
            end
            if charges and charges > 0 then
                button.chargesText:SetText("x" .. charges)
                button.chargesText:Show()
            else
                button.chargesText:Hide()
            end
        end
        ns:ProfileStop("si.charges")

        -- Bind label (bottom-left corner). Only on unbound gear in live slots;
        -- TooltipScanner:GetBindTag excludes soulbound, BoP and non-gear, and
        -- resolves BoA and BoE together so the tooltip is rendered at most once.
        -- The item class pre-check skips the scan for the common case
        -- (consumables, reagents, etc.) so this stays cheap.
        -- BoA wins when both could apply: account binding is the more notable
        -- trait, and the two bindings are mutually exclusive in practice anyway.
        ns:ProfileStart("si.boe")
        if button.boeText then
            local shown = false
            local wantBind = (settings.showBoeLabel or settings.showBoaLabel)
                and not isReadOnly
                and not itemData.isGuildBank
                and IsWeaponOrArmor(itemData)
                and (itemData.quality or 0) > 0
                and itemData.bagID and itemData.slot
            if wantBind then
                local TooltipScanner = ns:GetModule("TooltipScanner")
                local tag = TooltipScanner
                    and TooltipScanner:GetBindTag(itemData.bagID, itemData.slot, itemData)
                if tag == "boa" and settings.showBoaLabel then
                    -- The game renders "Warbound until equipped" in the heirloom
                    -- quality color; COLORS.CYAN is that same value.
                    local c = Constants.COLORS.CYAN
                    button.boeText:SetText(ns.L["ITEM_BOA_LABEL"])
                    button.boeText:SetTextColor(c[1], c[2], c[3], 1)
                    button.boeText:Show()
                    shown = true
                elseif tag == "boe" and settings.showBoeLabel then
                    local c = Constants.QUALITY_COLORS[itemData.quality]
                    button.boeText:SetText(ns.L["ITEM_BOE_LABEL"])
                    if c then
                        button.boeText:SetTextColor(c[1], c[2], c[3], 1)
                    else
                        button.boeText:SetTextColor(1, 1, 1, 1)
                    end
                    button.boeText:Show()
                    shown = true
                end
            end
            if not shown then
                button.boeText:Hide()
            end
        end
        ns:ProfileStop("si.boe")

        -- Cosmetic corners. Not gated on item class: the cosmetic flag is per
        -- item, so any class predicate risks missing some. The lookup is a
        -- single cheap client call. Items not yet cached answer false and are
        -- picked up by the item-info repaint.
        ns:ProfileStart("si.cosmetic")
        if button.cosmeticOverlay then
            local link = itemData.link
            button.cosmeticOverlay:SetShown(settings.markCosmeticItems and link ~= nil
                and C_Item_IsCosmeticItem(link) == true)
        end
        ns:ProfileStop("si.cosmetic")

        -- Upgrade arrow: Pawn (preferred) or SimpleItemLevel, when installed.
        -- Invisible without either addon. See ApplyUpgradeArrow above.
        ns:ProfileStart("si.upgrade")
        ApplyUpgradeArrow(button)
        ns:ProfileStop("si.upgrade")

        -- CanIMogIt transmog icon. Invisible without CanIMogIt.
        ns:ProfileStart("si.cimi")
        ApplyTransmogIcon(button)
        ns:ProfileStop("si.cimi")

        -- Item Upgrade Quality Icons upgrade track. Invisible without that addon.
        ns:ProfileStart("si.iuqi")
        ApplyUpgradeTrackIcon(button)
        ns:ProfileStop("si.iuqi")

        -- Pin icon (bottom-right corner)
        ItemButton:UpdatePinIcon(button)

        -- User lock icon (bottom-right corner)
        ItemButton:UpdateUserLockIcon(button)
    else
        button.wrapper:SetID(0)
        button:SetID(0)

        ClearItemIcon(button)
        SetItemButtonCount(button, 0)
        button.icon:SetVertexColor(1, 1, 1, 1)
        button.border:Hide()
        if button.innerShadow then
            for _, tex in pairs(button.innerShadow) do tex:Hide() end
        end
        button.lockOverlay:Hide()
        button.unusableOverlay:Hide()
        if button.junkOverlay then
            button.junkOverlay:Hide()
        end
        if button.junkIcon then
            button.junkIcon:Hide()
        end
        if button.questIcon then
            button.questIcon:Hide()
        end
        if button.questStarterIcon then
            button.questStarterIcon:Hide()
        end
        if button.trackedIcon then
            button.trackedIcon:Hide()
        end
        if button.trackedIconShadow then
            button.trackedIconShadow:Hide()
        end
        if button.equipSetIcon then
            button.equipSetIcon:Hide()
        end
        if button.equipSetIconShadow then
            button.equipSetIconShadow:Hide()
        end
        if button.itemLevelText then
            button.itemLevelText:Hide()
        end
        if button.chargesText then
            button.chargesText:Hide()
        end
        if button.boeText then
            button.boeText:Hide()
        end
        if button.cosmeticOverlay then
            button.cosmeticOverlay:Hide()
        end
        if button.upgradeArrow then
            button.upgradeArrow:Hide()
        end
        HideTransmogIcon(button)
        HideUpgradeTrackIcon(button)
        -- Also drops a previous locked item's vendor/spell click blockers
        self:UpdateUserLockIcon(button)
        if button.cooldown then
            CooldownFrame_Set(button.cooldown, 0, 0, false)
        end
    end

    -- If the tooltip is currently hovering over this button, the user just saw
    -- the OLD item's tooltip. Re-run our OnEnter so they see the NEW item
    -- without having to move the mouse off and back on. (Blizzard's stock
    -- ContainerFrameItemButton_OnUpdate does this automatically, but our
    -- custom OnUpdate only listens for shift-key changes.) Combat-gated to
    -- match Blizzard's stock pattern.
    --
    -- Skip the replay while an item is on the cursor: our OnEnter calls
    -- Blizzard's ContainerFrameItemButton_OnEnter -> CursorUpdate, which
    -- desaturates a slot when the held cursor item can't drop there. During a
    -- right-click equip-swap WoW briefly parks the swapped item on the cursor
    -- (see UI/BagFrame.lua), so replaying OnEnter then would leave the slot
    -- greyed until the next mouse-over. Our custom OnUpdate never re-saturates
    -- it. Replaying only with an empty cursor is safe and still refreshes the
    -- tooltip.
    if GameTooltip:IsOwned(button) and not InCombatLockdown() and not GetCursorInfo() then
        local onEnter = button:GetScript("OnEnter")
        if onEnter then onEnter(button) end
    end

    -- Fire the public hook so third-party addons (e.g. SimpleItemLevel) can
    -- decorate this button. Only for real items in a real bag/slot — skip
    -- pseudo-items, cached/read-only views, and guild-bank synthetic IDs.
    if not isReadOnly
        and itemData and itemData.bagID and itemData.slot
        and not itemData.isGuildBank
        and not itemData.isEmptySlots then
        ns:FireItemButtonUpdate(button, itemData.bagID, itemData.slot)
    end
end

function ItemButton:UpdatePinIcon(button)
    if not button.pinIcon then return end
    -- Pin icons require GudaBags sort on Retail
    if ns.IsRetail and not ns:GetModule("Database"):GetSetting("gudaSort") then
        button.pinIcon:Hide()
        if button.pinIconShadow then button.pinIconShadow:Hide() end
        return
    end
    local itemData = button.itemData
    if itemData and itemData.bagID ~= nil and itemData.slot and not button.isReadOnly
        and not itemData.isGuildBank then
        local Database = ns:GetModule("Database")
        if Database:IsPinnedSlot(itemData.bagID, itemData.slot) then
            button.pinIcon:Show()
            if button.pinIconShadow then button.pinIconShadow:Show() end
            -- Hide category mark icon (pin takes priority in same corner)
            if button.equipSetIcon then button.equipSetIcon:Hide() end
            if button.equipSetIconShadow then button.equipSetIconShadow:Hide() end
            return
        end
    end
    button.pinIcon:Hide()
    if button.pinIconShadow then button.pinIconShadow:Hide() end
end

function ItemButton:UpdateUserLockIcon(button)
    if not button.userLockIcon then return end
    local itemData = button.itemData
    local protected = (itemData and not button.isReadOnly and Database:IsItemProtected(itemData.itemID)) or false
    button.userLockIcon:SetShown(protected)
    if button.userLockIconStroke then button.userLockIconStroke:SetShown(protected) end
    UpdateMerchantOverlay(button)
    UpdateSpellOverlay(button)
end

function ItemButton:SetEmpty(button, bagID, slot, size, isReadOnly, isGuildBank)
    ns:ProfileBump("SetEmpty.calls")
    -- Hide Blizzard template's built-in textures (they may re-show from events)
    if button.IconBorder then button.IconBorder:Hide() end
    if button.IconOverlay then button.IconOverlay:Hide() end
    if button.NewItemTexture then button.NewItemTexture:Hide() end
    if button.BattlepayItemTexture then button.BattlepayItemTexture:Hide() end
    -- Don't hide NormalTexture when Masque is active — Masque manages it
    -- Exception: always hide on minimal empty slots (no Masque chrome on empties)
    local MasqueModule = ns:GetModule("Masque")
    local masqueActive = MasqueModule and MasqueModule:IsActive()
    if not masqueActive or UseMinimalSlots() then
        local normalTex = button:GetNormalTexture()
        if normalTex then normalTex:Hide() end
    end

    button.itemData = {bagID = bagID, slot = slot, isGuildBank = isGuildBank or false}
    button.isReadOnly = isReadOnly or false
    button.slotLocked = false

    -- Set IDs for ContainerFrameItemButtonTemplate's secure click handler
    -- Use invalid IDs for read-only mode or guild bank items to prevent template from
    -- interfering (guild bank items are handled by our own OnClick hook)
    -- Skip during combat to avoid taint
    if not InCombatLockdown() then
        if isReadOnly or isGuildBank then
            -- Set to 0 for read-only mode or guild bank items
            button.wrapper:SetID(0)
            button:SetID(0)
        else
            button.wrapper:SetID(bagID)
            button:SetID(slot)
        end
    end

    local settings = GetCachedSettings()
    size = size or settings.iconSize

    EnsureButtonSize(button, size)

    -- Register with Masque after sizing (deferred from Acquire to avoid icon anchor issues)
    ApplyMasqueAfterSizing(button)

    button.slotBackground:SetVertexColor(0.5, 0.5, 0.5, settings.bgAlpha)

    ClearItemIcon(button)
    SetItemButtonCount(button, 0)
    button.border:Hide()
    if button.innerShadow then
        for _, tex in pairs(button.innerShadow) do tex:Hide() end
    end
    button.lockOverlay:Hide()
    button.unusableOverlay:Hide()
    if button.junkOverlay then
        button.junkOverlay:Hide()
    end
    if button.junkIcon then
        button.junkIcon:Hide()
    end
    if button.questIcon then
        button.questIcon:Hide()
    end
    if button.questStarterIcon then
        button.questStarterIcon:Hide()
    end
    if button.trackedIcon then
        button.trackedIcon:Hide()
    end
    if button.trackedIconShadow then
        button.trackedIconShadow:Hide()
    end
    if button.equipSetIcon then
        button.equipSetIcon:Hide()
    end
    if button.equipSetIconShadow then
        button.equipSetIconShadow:Hide()
    end
    if button.craftingQualityIcon then
        button.craftingQualityIcon:Hide()
    end
    if button.itemLevelText then
        button.itemLevelText:Hide()
    end
    if button.chargesText then
        button.chargesText:Hide()
    end
    if button.boeText then
        button.boeText:Hide()
    end
    if button.cosmeticOverlay then
        button.cosmeticOverlay:Hide()
    end
    if button.upgradeArrow then
        button.upgradeArrow:Hide()
    end
    HideTransmogIcon(button)
    HideUpgradeTrackIcon(button)
    -- Also drops a previous locked item's vendor/spell click blockers
    self:UpdateUserLockIcon(button)
    if button.cooldown then
        CooldownFrame_Set(button.cooldown, 0, 0, false)
    end

    -- Show pin icon for empty pinned slots
    ItemButton:UpdatePinIcon(button)
end

function ItemButton:UpdateSlotAlpha(alpha)
    if not buttonPool then return end
    for button in buttonPool:EnumerateActive() do
        if button.slotBackground then
            button.slotBackground:SetVertexColor(0.5, 0.5, 0.5, alpha)
        end
    end
end

function ItemButton:UpdateFontSize()
    if not buttonPool then return end
    for button in buttonPool:EnumerateActive() do
        ApplyFontSize(button)
    end
end

function ItemButton:ApplyThemeTextures()
    local slotTex = GetEffectiveSlotTextures()
    if not buttonPool then return end
    for button in buttonPool:EnumerateActive() do
        ApplyThemeToButton(button, slotTex)
    end
end

function ItemButton:GetActiveButtons()
    -- Return iterator for active buttons
    if not buttonPool then return function() end end
    return buttonPool:EnumerateActive()
end

-- Free (inactive) buttons currently sitting in the pool.
--
-- Callers use this to decide whether a relayout is safe to run during combat:
-- Acquire() falls back to CreateButton() when the pool is dry, and the
-- ContainerFrameItemButtonTemplate frames it creates cannot be made while locked
-- down (see PreWarm). Repositioning buttons that already exist is fine, so a
-- rebuild the free list can cover outright never reaches CreateFrame.
function ItemButton:GetFreeCount()
    if not buttonPool then return 0 end
    -- Derived from our own creation counter, NOT from the pool's inactive list.
    --
    -- Asking the pool how many buttons are free is not portable, and getting it wrong
    -- fails silently in the worst direction. This first shipped reading
    -- GetNumInactive() with a fallback to #inactiveObjects; on TBC/Classic Era both
    -- read 0 no matter how many buttons were actually free, so every caller was pinned
    -- to its "pool is dry" branch -- which deferred every in-combat category rebuild
    -- and left looted items invisible until the fight ended. (The older GetPoolStats
    -- reached for a third spelling, EnumerateInactive, and returned 0 for the same
    -- reason. Three readings of one question, all of them wrong here.)
    --
    -- buttonIndex is incremented once per CreateButton, and CreateButton is the pool's
    -- creation function, so every button that exists belongs to this pool:
    -- free = created - active. Active is the one thing the pool reports reliably.
    local active = 0
    if buttonPool.GetNumActive then
        active = buttonPool:GetNumActive() or 0
    else
        for _ in buttonPool:EnumerateActive() do active = active + 1 end
    end
    local free = buttonIndex - active
    return free > 0 and free or 0
end

-- Whether a relayout of `needed` buttons can run without Acquire reaching CreateFrame.
--
-- The free list is only half the answer, and reading it alone is what left looted items
-- invisible for a whole fight: a frame's Refresh hands its current buttons back --
-- released, or reused in place -- before it acquires any, so those count toward the
-- rebuild too. `held` is that number. Free alone against a whole layout demands a pool
-- twice the size of the contents (free = P - held, so `free >= needed` means
-- P >= needed + held), which PreWarm's 200 only covers for small bags.
--
-- Returns the free count as the second value so callers can log what they decided on.
function ItemButton:CanCoverRelayout(needed, held)
    local free = self:GetFreeCount()
    return (free + (held or 0)) >= (needed or 0), free
end

-- Gray state of a button that nothing is dimming: pseudo items (Empty, Soul, Quiver,
-- Reagent) are always gray, as SetItem draws them; real items are gray while locked.
-- The Empty icon is gray by itself, so clearing its gray went unnoticed until the
-- Reagent pseudo item wore the reagent bag's colored icon.
local function RestingDesaturated(button)
    local itemData = button.itemData
    if not itemData then return false end
    return itemData.isEmptySlots or button.slotLocked or false
end

function ItemButton:HighlightBagSlots(bagID, owner)
    if not buttonPool then return end
    local bgAlpha = Database:GetSetting("bgAlpha") / 100

    for button in buttonPool:EnumerateActive() do
        -- Only affect buttons belonging to the specified owner (if provided)
        if owner and button.owner ~= owner then
            -- Skip buttons from other frames
        elseif button.itemData and button.itemData.bagID == bagID then
            button:SetAlpha(1.0)
            if button.searchGlow then button.searchGlow:Hide() end
            SetItemButtonDesaturated(button, RestingDesaturated(button))
            if button.slotBackground then
                button.slotBackground:SetVertexColor(0.5, 0.5, 0.5, bgAlpha)
            end
        else
            button:SetAlpha(0.25)
            if button.searchGlow then button.searchGlow:Hide() end
            SetItemButtonDesaturated(button, true)
            if button.slotBackground then
                button.slotBackground:SetVertexColor(0.5, 0.5, 0.5, bgAlpha * 0.25)
            end
        end
    end
end

-- Spotlight search: WeakAuras-style "shooting star" orbit.
-- Static sunny-gold border + N bright streaks racing around the perimeter,
-- each followed by a dimmer trailing echo for the "falling star" effect.
-- Pure Lua, no Blizzard overlay textures — portable across all expansions.
local STREAK_COUNT   = 4       -- bright streaks evenly spaced around the loop
local STREAK_PERIOD  = 3.2     -- seconds per full lap
local STREAK_SIZE    = 4       -- px (primary)
local TRAIL_PER_STREAK = 2     -- dim echoes behind each bright streak
local TRAIL_PHASE_STEP = 0.035 -- phase spacing between echoes
local ORBIT_INSET    = 7       -- px inset of orbit path from glow frame edge
                               --   (glow frame is +3 outside the button, so with
                               --   inset 7 the streaks ride ~4px inside the icon)
local ROUND_MASK     = "Interface\\CharacterFrame\\TempPortraitAlphaMask"

-- Advance streaks along the perimeter based on frame delta. Called from
-- each glow's OnUpdate handler while visible. Orbit path is inset from the
-- glow frame so the streaks ride inside the icon edge.
local function UpdateOrbitStreaks(glow, elapsed)
    glow.orbitPhase = ((glow.orbitPhase or 0) + elapsed / STREAK_PERIOD) % 1
    local fw, fh = glow:GetSize()
    local w, h = fw - 2 * ORBIT_INSET, fh - 2 * ORBIT_INSET
    if w <= 0 or h <= 0 then return end
    local perim = 2 * (w + h)
    local phase = glow.orbitPhase
    for _, streak in ipairs(glow.streaks) do
        local p = (phase + streak.phaseOffset) % 1
        local d = p * perim
        local x, y
        if d < w then
            x, y = d, 0
        elseif d < w + h then
            x, y = w, -(d - w)
        elseif d < 2 * w + h then
            x, y = w - (d - w - h), -h
        else
            x, y = 0, -(perim - d)
        end
        streak:SetPoint("CENTER", glow, "TOPLEFT", ORBIT_INSET + x, -ORBIT_INSET + y)
    end
end

local function EnsureSearchGlow(button)
    if button.searchGlow then return button.searchGlow end

    local glow = CreateFrame("Frame", nil, button, "BackdropTemplate")
    glow:SetPoint("TOPLEFT", button, "TOPLEFT", -3, 3)
    glow:SetPoint("BOTTOMRIGHT", button, "BOTTOMRIGHT", 3, -3)
    glow:SetFrameLevel(button:GetFrameLevel() + Constants.FRAME_LEVELS.BORDER + 1)

    -- Static sunny-gold border (matches image reference)
    glow:SetBackdrop({
        edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
        edgeSize = 10,
        insets = { left = 3, right = 3, top = 3, bottom = 3 },
    })
    glow:SetBackdropBorderColor(1.0, 0.85, 0.2, 0.95)

    -- Bright streaks + dimmer trailing echoes. Echoes are positioned behind
    -- each bright streak by multiples of TRAIL_PHASE_STEP (smaller phase =
    -- further back along the travel direction).
    glow.streaks = {}
    for i = 1, STREAK_COUNT do
        local basePhase = (i - 1) / STREAK_COUNT

        -- Primary bright streak (round via circular alpha mask)
        local primary = glow:CreateTexture(nil, "OVERLAY")
        primary:SetSize(STREAK_SIZE, STREAK_SIZE)
        primary:SetTexture("Interface\\Buttons\\WHITE8x8")
        if primary.SetMask then primary:SetMask(ROUND_MASK) end
        primary:SetVertexColor(1.0, 0.95, 0.45, 1.0)
        primary:SetBlendMode("ADD")
        primary:SetPoint("CENTER", glow, "TOPLEFT", 0, 0)
        primary.phaseOffset = basePhase
        glow.streaks[#glow.streaks + 1] = primary

        -- Trailing echoes (dimmer, smaller, also rounded)
        for t = 1, TRAIL_PER_STREAK do
            local trail = glow:CreateTexture(nil, "OVERLAY")
            local size = math.max(2, STREAK_SIZE - t)  -- 3, 2, 2...
            trail:SetSize(size, size)
            trail:SetTexture("Interface\\Buttons\\WHITE8x8")
            if trail.SetMask then trail:SetMask(ROUND_MASK) end
            trail:SetVertexColor(1.0, 0.85, 0.2, 1.0)
            trail:SetBlendMode("ADD")
            trail:SetAlpha(0.65 - t * 0.18)       -- 0.47, 0.29, 0.11
            trail:SetPoint("CENTER", glow, "TOPLEFT", 0, 0)
            trail.phaseOffset = (basePhase - t * TRAIL_PHASE_STEP) % 1
            glow.streaks[#glow.streaks + 1] = trail
        end
    end

    glow:SetScript("OnUpdate", UpdateOrbitStreaks)
    glow:SetScript("OnShow", function(self) self.orbitPhase = 0 end)
    glow:Hide()

    button.searchGlow = glow
    return glow
end

local function StartSearchGlow(button)
    local glow = button.searchGlow
    if glow then glow:Show() end
end

local function StopSearchGlow(button)
    local glow = button.searchGlow
    if glow then glow:Hide() end
end

-- Dimmed because the open window (auction house, vendor, mail, trade) can't take
-- this item. Folded into the search states below, so an item is dimmed when
-- either the search or the window says so.
-- Read-only buttons show another character's cached bags: their bag/slot point
-- at this character's live slots, so they are never judged.
local function IsSituationFaded(button)
    if button.isReadOnly then return false end
    local SituationFade = ns:GetModule("SituationFade")
    return SituationFade and SituationFade:ShouldFade(button.itemData) or false
end

-- Apply spotlight search visual state to a single button
function ItemButton:SetSearchState(button, isMatch)
    if isMatch and IsSituationFaded(button) then
        isMatch = false
    end
    -- Read back by UpdateLockForItem, which re-desaturates after an item unlocks
    button.searchDimmed = not isMatch
    if isMatch then
        -- Matching item: full visibility + Blizzard proc glow (WA "Proc Glow" equiv.)
        button:SetAlpha(1)
        SetItemButtonDesaturated(button, RestingDesaturated(button))
        EnsureSearchGlow(button)
        StartSearchGlow(button)
    else
        -- Non-matching item: desaturated + dimmed
        button:SetAlpha(0.4)
        SetItemButtonDesaturated(button, true)
        if button.searchGlow then
            StopSearchGlow(button)
        end
    end
end

-- Clear spotlight search visual state from a single button
function ItemButton:ClearSearchState(button)
    if IsSituationFaded(button) then
        self:SetSearchState(button, false)
        return
    end
    button.searchDimmed = false
    button:SetAlpha(1)
    SetItemButtonDesaturated(button, RestingDesaturated(button))
    if button.searchGlow then
        StopSearchGlow(button)
    end
end

-- Re-apply search dimming to an already laid-out set of buttons. Search never
-- changes layout (it dims, it doesn't filter), so a search/chip change can skip
-- the full Refresh. Mirrors the render paths exactly: real items and category
-- pseudo buttons are matched; empty slots and ghosts are dimmed.
function ItemButton:ApplySearchStates(parent, buttons)
    local SearchBar = ns:GetModule("SearchBar")
    local hasSearch = SearchBar:HasActiveFilters(parent)
    for _, button in ipairs(buttons) do
        local itemData = button.itemData
        if not hasSearch then
            self:ClearSearchState(button)
        elseif itemData and (itemData.itemID or itemData.isEmptySlots) then
            self:SetSearchState(button, SearchBar:ItemMatchesFilters(parent, itemData))
        else
            self:SetSearchState(button, false)
        end
    end
end

-- Reset all button alphas unconditionally (no search filter check)
-- If owner is specified, only reset buttons belonging to that owner
--
-- Called when the mouse leaves a bag slot. An active search must survive that: put its
-- dimming back rather than clearing it. The owner is a button container, which sits
-- under scroll frames, so walk up to the frame that owns the search bar.
function ItemButton:ResetAllAlpha(owner)
    if not buttonPool then return end
    local bgAlpha = Database:GetSetting("bgAlpha") / 100

    local SearchBar = ns:GetModule("SearchBar")
    local searchParent = owner
    for _ = 1, 6 do
        if not searchParent or (SearchBar and SearchBar:GetInstance(searchParent)) then break end
        searchParent = searchParent:GetParent()
    end
    local hasSearch = searchParent and SearchBar and SearchBar:HasActiveFilters(searchParent)

    for button in buttonPool:EnumerateActive() do
        -- Only affect buttons belonging to the specified owner (if provided)
        if not owner or button.owner == owner then
            local itemData = button.itemData
            if not hasSearch then
                ItemButton:ClearSearchState(button)
            elseif itemData and (itemData.itemID or itemData.isEmptySlots) then
                -- Same matching as ApplySearchStates
                ItemButton:SetSearchState(button, SearchBar:ItemMatchesFilters(searchParent, itemData))
            else
                ItemButton:SetSearchState(button, false)
            end
            if button.slotBackground then
                button.slotBackground:SetVertexColor(0.5, 0.5, 0.5, bgAlpha)
            end
        end
    end
end

--- Re-sync frame levels for all active buttons owned by the given container.
--- Call after changing a container's frame level (e.g. raise/lower on click).
function ItemButton:SyncFrameLevels(owner)
    if not buttonPool then return end
    local ownerLvl = owner and owner:GetFrameLevel() or 0
    for button in buttonPool:EnumerateActive() do
        if not owner or button.owner == owner then
            -- Update wrapper level first (wrapper is parented to owner container)
            if button.wrapper then
                button.wrapper:SetFrameLevel(ownerLvl + 1)
            end
            local btnLvl = ownerLvl + 1 + Constants.FRAME_LEVELS.BUTTON
            button:SetFrameLevel(btnLvl)
            if button.border then button.border:SetFrameLevel(btnLvl + Constants.FRAME_LEVELS.BORDER) end
            if button.cooldown then button.cooldown:SetFrameLevel(btnLvl + Constants.FRAME_LEVELS.COOLDOWN) end
            if button.questStarterIcon then button.questStarterIcon:SetFrameLevel(btnLvl + Constants.FRAME_LEVELS.QUEST_ICON) end
            if button.questIcon then button.questIcon:SetFrameLevel(btnLvl + Constants.FRAME_LEVELS.QUEST_ICON) end
            if button.userLockFrame then button.userLockFrame:SetFrameLevel(btnLvl + Constants.FRAME_LEVELS.BORDER + 2) end
            if button.craftingQualityFrame then button.craftingQualityFrame:SetFrameLevel(btnLvl + Constants.FRAME_LEVELS.BORDER + 1) end
        end
    end
end

-- Update lock state for a specific item (called on ITEM_LOCK_CHANGED)
--
-- Only real, live container buttons qualify (RULES Rule 1: never treat pseudo
-- items as real slots). The first-match scan used to be able to land on:
--   * the category Empty/Soul/Quiver pseudo button, whose itemData carries the
--     first free slot's bagID/slot -- the unlock then cleared its intended grey;
--   * a guild-bank button, whose bagID is a tab index that can equal a bag ID;
--   * a read-only (other character) button showing the same bag/slot numbers.
function ItemButton:UpdateLockForItem(bagID, slotID)
    if not buttonPool then return end

    for button in buttonPool:EnumerateActive() do
        local itemData = button.itemData
        if itemData and itemData.bagID == bagID and itemData.slot == slotID
            and not itemData.isEmptySlots
            and not button.isEmptySlotButton
            and not itemData.isGuildBank and not button.isReadOnly then
            -- Only the grey "moving" state follows the live slot. The padlock is left
            -- alone: it belongs to the item the button draws (SetItem), and during a
            -- move the slot can already hold a different item than the button shows,
            -- which used to put a set item's padlock on runecloth or a quest item.
            -- The state lives on the button, not the scanner record, for the same reason.
            local itemInfo = C_Container.GetContainerItemInfo(bagID, slotID)
            local isLocked = itemInfo and itemInfo.isLocked or false
            button.slotLocked = isLocked

            if isLocked then
                button.lockOverlay:Show()
                SetItemButtonDesaturated(button, true)
            else
                button.lockOverlay:Hide()
                -- A button dimmed by search or the open-window fade stays gray
                SetItemButtonDesaturated(button, button.searchDimmed or false)
            end
            return  -- Found the button, done
        end
    end
end

-- Re-evaluate just the upgrade arrow on every active button. Called by the
-- Pawn compat module when its data resolves or is invalidated (spec/scale/gear
-- change) -- far cheaper than a full bag refresh and avoids flicker.
function ItemButton:RefreshUpgradeArrows()
    if not buttonPool then return end
    for button in buttonPool:EnumerateActive() do
        if button.upgradeArrow and button.itemData then
            ApplyUpgradeArrow(button)
        end
    end
end

-- Resize lock, pin and set mark on every active button when the marker scale
-- slider moves -- no relayout. Pooled buttons catch up in EnsureButtonSize.
function ItemButton:RefreshMarkerSizes()
    if not buttonPool then return end
    for button in buttonPool:EnumerateActive() do
        if button.currentSize then
            ApplyMarkerSize(button, button.currentSize)
        end
    end
end

-- Re-evaluate just the transmog icon on every active button. Called by the
-- CanIMogIt compat module when the appearance collection changes or its options
-- are toggled -- same cheap repaint path as RefreshUpgradeArrows.
function ItemButton:RefreshTransmogIcons()
    if not buttonPool then return end
    for button in buttonPool:EnumerateActive() do
        if button.itemData then
            ApplyTransmogIcon(button)
        end
    end
end

-- Re-evaluate just the upgrade-track icon on every active button. Called by the
-- Item Upgrade Quality Icons compat module when that addon repaints everything,
-- and after combat ends to fill in overlays whose creation was skipped.
function ItemButton:RefreshUpgradeTrackIcons()
    if not buttonPool then return end
    for button in buttonPool:EnumerateActive() do
        if button.itemData then
            ApplyUpgradeTrackIcon(button)
            -- Paired: whether our crafting-quality icon yields to IUQI's track
            -- icon is decided by the same IUQI options that just changed, so the
            -- two have to be re-evaluated together or one of them strands.
            ApplyCraftingQualityIcon(button, button.currentSize)
        end
    end
end

-- One-shot cooldown capture (/guda cdcheck): on the next BAG_UPDATE_COOLDOWN, print
-- the GCD as the client reports it, what a few items report, the GCD filter's
-- verdict, and every Cooldown frame on those buttons that is actually drawing.
-- Tells "the filter missed" apart from "something else drew the sweep".
local cooldownCaptureArmed = false

function ItemButton:ArmCooldownCapture()
    cooldownCaptureArmed = true
    ns:Print("Cooldown capture armed: fire your wand (or any GCD ability) once.")
end

local function DescribeCooldownFrame(cd)
    if not cd then return "nil" end
    local s, d = 0, 0
    if cd.GetCooldownTimes then
        s, d = cd:GetCooldownTimes()
        s, d = (s or 0) / 1000, (d or 0) / 1000
    end
    return (cd:GetName() or "?") .. " shown=" .. tostring(cd:IsShown())
        .. " visible=" .. tostring(cd:IsVisible()) .. string.format(" times=%.3f/%.3f", s, d)
end

local function RunCooldownCapture()
    local CompatAPI = ns:GetModule("Compatibility.API")
    ns:Print(string.format("=== cdcheck  GetTime=%.3f  GetSpellCooldown source: %s",
        GetTime(), tostring(CompatAPI and CompatAPI.resolvedSource and CompatAPI.resolvedSource.GetSpellCooldown)))
    local gs, gd, ge = GetSpellCooldown and GetSpellCooldown(61304)
    ns:Print(string.format("GCD 61304 (normalised): start=%s duration=%s enabled=%s",
        tostring(gs), tostring(gd), tostring(ge)))
    if C_Spell and C_Spell.GetSpellCooldown then
        local info = C_Spell.GetSpellCooldown(61304)
        if type(info) == "table" then
            local parts = {}
            for k, v in pairs(info) do parts[#parts + 1] = tostring(k) .. "=" .. tostring(v) end
            ns:Print("C_Spell 61304 raw: " .. table.concat(parts, " "))
        end
    end

    local shown = 0
    for button in buttonPool:EnumerateActive() do
        local data = button.itemData
        if shown < 3 and data and data.bagID and data.slot and not data.isEmptySlots then
            local start, duration, enable = C_Container.GetContainerItemCooldown(data.bagID, data.slot)
            if start and start > 0 then
                shown = shown + 1
                ns:Print(string.format("item %s (%d,%d): start=%s duration=%s enable=%s isGCD=%s readOnly=%s",
                    tostring(data.name), data.bagID, data.slot, tostring(start), tostring(duration),
                    tostring(enable), tostring(IsGlobalCooldown(start, duration)), tostring(button.isReadOnly)))
                ns:Print("  ours: " .. DescribeCooldownFrame(button.cooldown))
                if button.Cooldown and button.Cooldown ~= button.cooldown then
                    ns:Print("  template .Cooldown: " .. DescribeCooldownFrame(button.Cooldown))
                end
                for _, child in ipairs({ button:GetChildren() }) do
                    if child ~= button.cooldown and child.GetObjectType and child:GetObjectType() == "Cooldown" then
                        ns:Print("  other child: " .. DescribeCooldownFrame(child))
                    end
                end
            end
        end
    end
    if shown == 0 then
        ns:Print("No bag item reported a cooldown at this moment.")
    end
end

-- Re-read the live cooldown of every visible container-item button.
-- Hidden buttons are skipped: frames held across close (bag/bank persistence) stay
-- active in the pool, and BAG_UPDATE_COOLDOWN fires on every GCD, so including them
-- cost ~190+ API calls per cast with the bags closed. Fast reopen calls this once
-- to catch up on cooldowns that started while hidden.
function ItemButton:RefreshCooldowns()
    if not buttonPool then return end
    for button in buttonPool:EnumerateActive() do
        local itemData = button.itemData
        if button.cooldown and itemData and itemData.bagID and itemData.slot
            and not button.isReadOnly and not itemData.isGuildBank
            and not button.isEmptySlotButton
            and not itemData.isEmptySlots and button:IsVisible() then
            local start, duration, enable = C_Container.GetContainerItemCooldown(itemData.bagID, itemData.slot)
            if start and duration and enable and enable > 0 and duration > 0 and not IsGlobalCooldown(start, duration) then
                CooldownFrame_Set(button.cooldown, start, duration, true)
            else
                CooldownFrame_Set(button.cooldown, 0, 0, false)
            end
        end
    end
end

-- Update cooldowns on all active buttons when BAG_UPDATE_COOLDOWN fires
-- Without this, cooldowns (e.g. Hearthstone) only update during full bag refresh
local Events = ns:GetModule("Events")
if Events then
    Events:Register("BAG_UPDATE_COOLDOWN", function()
        if not buttonPool then return end
        if cooldownCaptureArmed then
            cooldownCaptureArmed = false
            -- After this handler has applied (or filtered) the cooldowns. pcall: a
            -- protected ("secret") cooldown value is itself the answer, so report it.
            C_Timer.After(0, function()
                local ok, err = pcall(RunCooldownCapture)
                if not ok then ns:Print("cdcheck failed: " .. tostring(err)) end
            end)
        end
        ItemButton:RefreshCooldowns()
    end, ItemButton)
end

-- Invalidate settings cache when relevant settings change
local slotRepaintQueued = false
if Events then
    Events:Register("SETTING_CHANGED", function(event, key, value)
        -- Invalidate cache for any setting that affects item buttons
        if key == "iconSize" or key == "bgAlpha" or key == "iconFontSize"
            or key == "grayoutJunk" or key == "equipmentBorders"
            or key == "otherBorders" or key == "markUnusableItems"
            or key == "markCombatGear" or key == "markEquipmentSets"
            or key == "showEquipSetCategories" or key == "showItemLevel" or key == "showCharges"
            or key == "showBoeLabel" or key == "showBoaLabel"
            or key == "markCosmeticItems" then
            ItemButton:InvalidateSettingsCache()
        elseif key == "lockPinIconScale" or key == "setMarkIconScale" then
            ItemButton:InvalidateSettingsCache()
            ItemButton:RefreshMarkerSizes()
        elseif key == "flatWindowColor" then
            -- Empty slots take darker shades of the Flat window color. The color
            -- picker fires this on every drag tick: repaint once per frame.
            if not slotRepaintQueued then
                slotRepaintQueued = true
                C_Timer.After(0, function()
                    slotRepaintQueued = false
                    ItemButton:ApplyThemeTextures()
                end)
            end
        end
    end, ItemButton)

    Events:Register("PROFILE_LOADED", function()
        cachedSettings = nil
        -- A held bank layout reopens without SetItem for unchanged items, so
        -- the new profile's marker scale would otherwise never reach it
        ItemButton:RefreshMarkerSizes()
    end, ItemButton)

    -- Combat start/end: flip only the overlay on worn gear. Touches no secure
    -- attributes and acquires nothing, so it is safe under lockdown (Rule 3).
    local function RefreshCombatGearOverlays()
        if not buttonPool then return end
        local settings = GetCachedSettings()
        if not settings.markCombatGear then return end
        for button in buttonPool:EnumerateActive() do
            local itemData = button.itemData
            if itemData and button.unusableOverlay and COMBAT_LOCKED_EQUIP[itemData.equipSlot] then
                ApplyUnusableOverlay(button, itemData, settings, button.itemOnCooldown)
            end
        end
    end

    Events:Register("PLAYER_REGEN_DISABLED", function()
        inCombat = true
        RefreshCombatGearOverlays()
    end, ItemButton)

    Events:Register("PLAYER_REGEN_ENABLED", function()
        inCombat = false
        RefreshCombatGearOverlays()
    end, ItemButton)
end

-- Debug: Get pool statistics
--
-- `inactive` comes from GetFreeCount, not a second count of its own: this used to
-- walk EnumerateInactive, which does not exist on every flavor, so the field silently
-- read 0 wherever it was missing -- a different answer to the same question
-- GetFreeCount already owns.
--
-- `orphaned` is how many active buttons carry no owner. ItemButton:Acquire always
-- stamps one, so an ownerless active button was taken straight from buttonPool
-- (BackgroundGrowPool does exactly that) and can never be handed back by
-- ReleaseAll(owner), which matches on owner. A non-zero count is a leak.
function ItemButton:GetPoolStats()
    if not buttonPool then
        return { active = 0, inactive = 0, total = 0, orphaned = 0 }
    end

    local inactive = self:GetFreeCount()
    local active, orphaned = 0, 0
    for button in buttonPool:EnumerateActive() do
        active = active + 1
        if button.owner == nil then orphaned = orphaned + 1 end
    end

    return {
        active = active,
        inactive = inactive,
        total = active + inactive,
        orphaned = orphaned,
    }
end
