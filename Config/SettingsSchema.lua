local addonName, ns = ...

local SettingsSchema = {}
ns:RegisterModule("SettingsSchema", SettingsSchema)

-------------------------------------------------
-- General Tab Schema
-------------------------------------------------
function SettingsSchema.GetGeneral()
    local L = ns.L
    return {
        { type = "description", text = L["SETTINGS_GENERAL_DESCRIPTION"], height = 28 },
        { type = "separator", label = L["SETTINGS_SECTION_APPEARANCE"] },
        { type = "select", key = "theme", label = L["SETTINGS_THEME"], tooltip = L["SETTINGS_THEME_TIP"], options = (function()
            local opts = {
                { value = "guda", label = L["SETTINGS_THEME_GUDA"] },
                { value = "blizzard", label = L["SETTINGS_THEME_BLIZZARD"] },
                -- Texture-free, so it is offered on every client
                { value = "flat", label = L["SETTINGS_THEME_FLAT"] },
            }
            -- Offered wherever the client's own frame art is not already the
            -- modern metal look -- every Classic flavor, and WoW: Forever, which
            -- is modern-API on Vanilla art. On real Retail it would just
            -- duplicate the "blizzard" theme.
            if not ns.ExpansionFeatures.HasRetailFrameArt then
                table.insert(opts, { value = "retail", label = L["SETTINGS_THEME_RETAIL"] })
            end
            return opts
        end)()},
        -- Locale-aware: only fonts the client can actually render are offered,
        -- so a CJK/Korean player cannot pick a Latin-only font and turn every
        -- string in the addon into boxes.
        { type = "select", key = "fontFamily", label = L["SETTINGS_FONT"], tooltip = L["SETTINGS_FONT_TIP"],
          options = ns.Constants.GetFontOptions() },
        { type = "slider", key = "bgAlpha", label = L["SETTINGS_BG_OPACITY"], min = 0, max = 100, step = 5, format = "%" },
        { type = "row", children = {
            { type = "checkbox", key = "retailEmptySlots", label = L["SETTINGS_RETAIL_EMPTY_SLOTS"], tooltip = L["SETTINGS_RETAIL_EMPTY_SLOTS_TIP"],
              -- Same reasoning as the theme option: only pointless where the
              -- client's own slot art is already Retail's. Also moot under Flat,
              -- which always draws its own flat slots.
              hidden = function()
                  return ns.ExpansionFeatures.HasRetailFrameArt
                      or ns:GetModule("Database"):GetSetting("theme") == "flat"
              end },
            { type = "checkbox", key = "minimalEmptySlots", label = L["SETTINGS_MINIMAL_EMPTY_SLOTS"], tooltip = L["SETTINGS_MINIMAL_EMPTY_SLOTS_TIP"] },
            -- Flat only: the tab is rebuilt on every theme change, so this appears and
            -- disappears with the theme
            { type = "color", key = "flatWindowColor", label = L["SETTINGS_WINDOW_COLOR"],
              tooltip = L["SETTINGS_WINDOW_COLOR_TIP"],
              default = ns:GetModule("Theme"):GetDefaultFlatWindowColor(),
              hidden = function() return ns:GetModule("Database"):GetSetting("theme") ~= "flat" end },
        }},

        { type = "separator", label = L["SETTINGS_SECTION_OPTIONS"] },
        { type = "row", children = {
            { type = "checkbox", key = "locked", label = L["SETTINGS_LOCK_WINDOW"], tooltip = L["SETTINGS_LOCK_WINDOW_TIP"] },
            { type = "checkbox", key = "showBorders", label = L["SETTINGS_SHOW_BORDERS"], tooltip = L["SETTINGS_SHOW_BORDERS_TIP"] },
        }},

        { type = "row", children = {
            { type = "checkbox", key = "hoverBagline", label = L["SETTINGS_SHOW_ALL_BAGS"], tooltip = L["SETTINGS_SHOW_ALL_BAGS_TIP"] },
            { type = "checkbox", key = "showTooltipCounts", label = L["SETTINGS_INVENTORY_COUNTS"], tooltip = L["SETTINGS_INVENTORY_COUNTS_TIP"] },
        }},

        { type = "separator", label = L["SETTINGS_SECTION_SORT"] },
        { type = "row", children = {
            { type = "select", key = "sortPriority", label = L["SETTINGS_SORT_PRIORITY"], tooltip = L["SETTINGS_SORT_PRIORITY_TIP"], options = {
                { value = "default", label = L["SETTINGS_SORT_DEFAULT"] },
                { value = "ilvl", label = L["SETTINGS_SORT_ILVL"] },
                { value = "quality", label = L["SETTINGS_SORT_QUALITY"] },
                -- Reuses the category editor's "Item Type" label rather than
                -- translating the same word a second time in all 10 locales.
                { value = "type", label = L["RULE_ITEM_TYPE"] },
            }},
            -- Category view layout order. Same value set as sortPriority beside
            -- it, but applied when the view is drawn rather than when the bags
            -- are physically sorted.
            { type = "select", key = "categoryPriority", label = L["SETTINGS_CAT_PRIORITY"], tooltip = L["SETTINGS_CAT_PRIORITY_TIP"], options = {
                { value = "default", label = L["SETTINGS_SORT_DEFAULT"] },
                { value = "ilvl", label = L["SETTINGS_SORT_ILVL"] },
                { value = "quality", label = L["SETTINGS_SORT_QUALITY"] },
                { value = "type", label = L["RULE_ITEM_TYPE"] },
            }},
        }},
        { type = "row", children = {
            { type = "checkbox", key = "reverseStackSort", label = L["SETTINGS_REVERSE_STACK"], tooltip = L["SETTINGS_REVERSE_STACK_TIP"] },
            { type = "checkbox", key = "sortRightToLeft", label = L["SETTINGS_SORT_RTL"], tooltip = L["SETTINGS_SORT_RTL_TIP"],
              hidden = function() local Expansion = ns:GetModule("Expansion")
                if not (Expansion and Expansion.IsRetail) then return false end
                return not ns:GetModule("Database"):GetSetting("gudaSort") end },
        }},
        { type = "row", children = {
            { type = "checkbox", key = "smoothSort", label = L["SETTINGS_SMOOTH_SORT"], tooltip = L["SETTINGS_SMOOTH_SORT_TIP"],
              hidden = function() local Expansion = ns:GetModule("Expansion")
                if not (Expansion and Expansion.IsRetail) then return false end
                return not ns:GetModule("Database"):GetSetting("gudaSort") end },
            { type = "checkbox", key = "gudaSort", label = L["SETTINGS_GUDA_SORT"], tooltip = L["SETTINGS_GUDA_SORT_TIP"],
              hidden = function() local Expansion = ns:GetModule("Expansion") return not (Expansion and Expansion.IsRetail) end },
        }},

        { type = "separator", label = L["SETTINGS_SECTION_AUTOMATION"] },
        { type = "row", children = {
            { type = "checkbox", key = "autoOpenBags", label = L["SETTINGS_AUTO_OPEN_BAGS"], tooltip = L["SETTINGS_AUTO_OPEN_BAGS_TIP"] },
            { type = "checkbox", key = "autoCloseBags", label = L["SETTINGS_AUTO_CLOSE_BAGS"], tooltip = L["SETTINGS_AUTO_CLOSE_BAGS_TIP"] },
        }},
        { type = "row", children = {
            { type = "checkbox", key = "autoVendorJunk", label = L["SETTINGS_AUTO_VENDOR_JUNK"], tooltip = L["SETTINGS_AUTO_VENDOR_JUNK_TIP"] },
            { type = "checkbox", key = "autoRepair", label = L["SETTINGS_AUTO_REPAIR"], tooltip = L["SETTINGS_AUTO_REPAIR_TIP"] },
        }},
        { type = "row", children = {
            { type = "checkbox", key = "mailBulkAttach", label = L["SETTINGS_MAIL_BULK"], tooltip = L["SETTINGS_MAIL_BULK_TIP"] },
            { type = "checkbox", key = "tradeBulkAdd", label = L["SETTINGS_TRADE_BULK"], tooltip = L["SETTINGS_TRADE_BULK_TIP"] },
        }},
        { type = "row", children = {
            { type = "checkbox", key = "bankMailBulkMove", label = L["SETTINGS_BANK_MAIL_BULK"], tooltip = L["SETTINGS_BANK_MAIL_BULK_TIP"] },
        }},
    }
end

-------------------------------------------------
-- Layout Tab Schema
-------------------------------------------------
function SettingsSchema.GetLayout()
    local L = ns.L
    local viewOptions = {}
    for _, v in ipairs(ns.Constants.VIEW_TYPES) do
        viewOptions[#viewOptions + 1] = { value = v, label = L["SETTINGS_VIEW_" .. v:upper()] }
    end
    return {
        { type = "separator", label = L["SETTINGS_SECTION_VIEW"] },
        { type = "select", key = "bagViewType", label = L["SETTINGS_BAG_VIEW"], tooltip = L["SETTINGS_BAG_VIEW_TIP"], options = viewOptions },
        { type = "select", key = "bankViewType", label = L["SETTINGS_BANK_VIEW"], tooltip = L["SETTINGS_BANK_VIEW_TIP"], options = viewOptions },

        { type = "separator", label = L["SETTINGS_SECTION_SPLIT"],
          hidden = function() local Database = ns:GetModule("Database")
            return Database:GetSetting("bagViewType") ~= "split" and Database:GetSetting("bankViewType") ~= "split" end },
        { type = "slider", key = "splitBagColumns", label = L["SETTINGS_SPLIT_BAG_COLUMNS"], min = 1, max = 3, step = 1,
          hidden = function() local Database = ns:GetModule("Database") return Database:GetSetting("bagViewType") ~= "split" end },
        { type = "slider", key = "splitBankColumns", label = L["SETTINGS_SPLIT_BANK_COLUMNS"], min = 1, max = 4, step = 1,
          hidden = function() local Database = ns:GetModule("Database") return Database:GetSetting("bankViewType") ~= "split" end },
        { type = "row", hidden = function() local Database = ns:GetModule("Database")
            return Database:GetSetting("bagViewType") ~= "split" and Database:GetSetting("bankViewType") ~= "split" end,
          children = {
            { type = "checkbox", key = "splitFullWidthBackpack", label = L["SETTINGS_SPLIT_FULL_WIDTH_BACKPACK"], tooltip = L["SETTINGS_SPLIT_FULL_WIDTH_BACKPACK_TIP"] },
            { type = "checkbox", key = "splitFullWidthReagent", label = L["SETTINGS_SPLIT_FULL_WIDTH_REAGENT"], tooltip = L["SETTINGS_SPLIT_FULL_WIDTH_REAGENT_TIP"],
              hidden = function() local Expansion = ns:GetModule("Expansion") return not (Expansion and Expansion.IsRetail) end },
            { type = "checkbox", key = "splitFullWidthKeyring", label = L["SETTINGS_SPLIT_FULL_WIDTH_KEYRING"], tooltip = L["SETTINGS_SPLIT_FULL_WIDTH_KEYRING_TIP"],
              hidden = function() local Expansion = ns:GetModule("Expansion") return Expansion and Expansion.IsRetail end },
        }},

        { type = "separator", label = L["SETTINGS_SECTION_COLUMNS"] },
        { type = "slider", key = "bagColumns", label = L["SETTINGS_BAG_COLUMNS"], min = 5, max = 22, step = 1 },
        { type = "slider", key = "bankColumns", label = L["SETTINGS_BANK_COLUMNS"], min = 5, max = 36, step = 1 },
        { type = "checkbox", key = "guildBankBlizzardLayout", label = L["SETTINGS_GUILD_BANK_BLIZZARD_LAYOUT"],
          tooltip = L["SETTINGS_GUILD_BANK_BLIZZARD_LAYOUT_TIP"],
          hidden = function() return not ns.Constants.FEATURES.GUILD_BANK end },
        -- The Blizzard layout fixes the grid at 14 columns, so the slider only shows without it
        { type = "slider", key = "guildBankColumns", label = L["SETTINGS_GUILD_BANK_COLUMNS"], min = 10, max = 36, step = 1,
          hidden = function() return ns:GetModule("Database"):GetSetting("guildBankBlizzardLayout") end },

        { type = "separator", label = L["SETTINGS_SECTION_CATEGORY"],
          hidden = function() local Database = ns:GetModule("Database")
            return Database:GetSetting("bagViewType") ~= "category" and Database:GetSetting("bankViewType") ~= "category" end },
        { type = "row", hidden = function() local Database = ns:GetModule("Database")
            return Database:GetSetting("bagViewType") ~= "category" and Database:GetSetting("bankViewType") ~= "category" end,
          children = {
            { type = "checkbox", key = "showCategoryCount", label = L["SETTINGS_SHOW_CAT_COUNT"], tooltip = L["SETTINGS_SHOW_CAT_COUNT_TIP"] },
            { type = "checkbox", key = "showEquipSetCategories", label = L["SETTINGS_EQUIP_SET_CATEGORIES"], tooltip = L["SETTINGS_EQUIP_SET_CATEGORIES_TIP"] },
        }},
        { type = "row", hidden = function() local Database = ns:GetModule("Database")
            return Database:GetSetting("bagViewType") ~= "category" and Database:GetSetting("bankViewType") ~= "category" end,
          children = {
            { type = "checkbox", key = "groupIdenticalItems", label = L["SETTINGS_GROUP_IDENTICAL"], tooltip = L["SETTINGS_GROUP_IDENTICAL_TIP"] },
        }},
    }
end

-------------------------------------------------
-- Features Tab Schema
-------------------------------------------------
function SettingsSchema.GetFeatures()
    local L = ns.L
    -- The per-chip picker is meaningless while the strip itself is off.
    local chipsOff = function()
        local Database = ns:GetModule("Database")
        return not (Database and Database:GetSetting("showFilterChips"))
    end
    -- The category panel only exists in the bag's Category view; its position
    -- and compact style only matter while it is on.
    local notCategoryView = function()
        local Database = ns:GetModule("Database")
        return not (Database and Database:GetSetting("bagViewType") == "category")
    end
    local categoryFlyoutOff = function()
        local Database = ns:GetModule("Database")
        return notCategoryView() or not Database:GetSetting("showCategoryFlyout")
    end
    return {
        { type = "separator", label = L["SETTINGS_SECTION_HEADER_BUTTONS"] },
        { type = "row", children = {
            { type = "checkbox", key = "showHeaderCharacters", label = L["SETTINGS_SHOW_HEADER_CHARACTERS"], tooltip = L["SETTINGS_SHOW_HEADER_CHARACTERS_TIP"] },
            { type = "checkbox", key = "showHeaderBank", label = L["SETTINGS_SHOW_HEADER_BANK"], tooltip = L["SETTINGS_SHOW_HEADER_BANK_TIP"] },
        }},
        { type = "row", children = {
            { type = "checkbox", key = "showHeaderGuildBank", label = L["SETTINGS_SHOW_HEADER_GUILD_BANK"], tooltip = L["SETTINGS_SHOW_HEADER_GUILD_BANK_TIP"],
              hidden = function() return not (ns.Constants.FEATURES and ns.Constants.FEATURES.GUILD_BANK) end },
            { type = "checkbox", key = "showHeaderMail", label = L["SETTINGS_SHOW_HEADER_MAIL"], tooltip = L["SETTINGS_SHOW_HEADER_MAIL_TIP"] },
        }},
        { type = "row", children = {
            { type = "checkbox", key = "showHeaderSort", label = L["SETTINGS_SHOW_HEADER_SORT"], tooltip = L["SETTINGS_SHOW_HEADER_SORT_TIP"] },
            { type = "checkbox", key = "showHeaderSearch", label = L["SETTINGS_SHOW_HEADER_SEARCH"], tooltip = L["SETTINGS_SHOW_HEADER_SEARCH_TIP"] },
        }},
        { type = "row", children = {
            { type = "checkbox", key = "showHeaderViewCycle", label = L["SETTINGS_SHOW_HEADER_VIEW_CYCLE"], tooltip = L["SETTINGS_SHOW_HEADER_VIEW_CYCLE_TIP"] },
            { type = "checkbox", key = "showHeaderRecentToggle", label = L["SETTINGS_SHOW_HEADER_RECENT_TOGGLE"], tooltip = L["SETTINGS_SHOW_HEADER_RECENT_TOGGLE_TIP"] },
        }},

        { type = "separator", label = L["SETTINGS_SECTION_VISIBILITY"] },
        { type = "row", children = {
            { type = "checkbox", key = "showSearchBar", label = L["SETTINGS_SHOW_SEARCH"], tooltip = L["SETTINGS_SHOW_SEARCH_TIP"] },
            { type = "checkbox", key = "showFilterChips", label = L["SETTINGS_SHOW_FILTER_CHIPS"], tooltip = L["SETTINGS_SHOW_FILTER_CHIPS_TIP"] },
        }},
        { type = "row", children = {
            { type = "checkbox", key = "showFooter", label = L["SETTINGS_SHOW_FOOTER"], tooltip = L["SETTINGS_SHOW_FOOTER_TIP"] },
            { type = "checkbox", key = "showDragFlyout", label = L["SETTINGS_SHOW_DRAG_FLYOUT"], tooltip = L["SETTINGS_SHOW_DRAG_FLYOUT_TIP"] },
        }},
        { type = "row", children = {
            { type = "checkbox", key = "showCategoryFlyout", label = L["SETTINGS_SHOW_CATEGORY_FLYOUT"], tooltip = L["SETTINGS_SHOW_CATEGORY_FLYOUT_TIP"],
              hidden = notCategoryView },
            { type = "checkbox", key = "categoryFlyoutCompact", label = L["SETTINGS_CATEGORY_FLYOUT_COMPACT"], tooltip = L["SETTINGS_CATEGORY_FLYOUT_COMPACT_TIP"],
              hidden = categoryFlyoutOff },
        }},
        { type = "row", children = {
            { type = "select", key = "categoryFlyoutPosition", label = L["SETTINGS_CATEGORY_FLYOUT_POSITION"], tooltip = L["SETTINGS_CATEGORY_FLYOUT_POSITION_TIP"],
              hidden = categoryFlyoutOff, options = {
                { value = "auto", label = L["SETTINGS_POSITION_AUTO"] },
                { value = "left_top", label = L["SETTINGS_POSITION_LEFT_TOP"] },
                { value = "left_bottom", label = L["SETTINGS_POSITION_LEFT_BOTTOM"] },
                { value = "right_top", label = L["SETTINGS_POSITION_RIGHT_TOP"] },
                { value = "right_bottom", label = L["SETTINGS_POSITION_RIGHT_BOTTOM"] },
                { value = "top_left", label = L["SETTINGS_POSITION_TOP_LEFT"] },
                { value = "top_right", label = L["SETTINGS_POSITION_TOP_RIGHT"] },
                { value = "bottom_left", label = L["SETTINGS_POSITION_BOTTOM_LEFT"] },
                { value = "bottom_right", label = L["SETTINGS_POSITION_BOTTOM_RIGHT"] },
            }},
        }},

        { type = "separator", label = L["SETTINGS_SECTION_FILTER_CHIPS"], hidden = chipsOff },
        { type = "description", text = L["SETTINGS_CHIP_VISIBILITY_TIP"], height = 16, hidden = chipsOff },
        { type = "chiptoggles", hidden = chipsOff },
    }
end

-------------------------------------------------
-- Icons Tab Schema
-------------------------------------------------
function SettingsSchema.GetIcons()
    local L = ns.L
    return {
        { type = "separator", label = L["SETTINGS_SECTION_ICON"] },
        { type = "slider", key = "iconSize", label = L["SETTINGS_ICON_SIZE"], min = 22, max = 64, step = 1, format = "px" },
        { type = "slider", key = "iconFontSize", label = L["SETTINGS_ICON_FONT_SIZE"], min = 8, max = 20, step = 1, format = "px" },
        { type = "slider", key = "iconSpacing", label = L["SETTINGS_ICON_SPACING"], min = 0, max = 20, step = 1, format = "px" },
        { type = "slider", key = "lockPinIconScale", label = L["SETTINGS_LOCK_PIN_ICON_SIZE"], min = 50, max = 200, step = 10, format = "%" },
        { type = "slider", key = "setMarkIconScale", label = L["SETTINGS_SET_MARK_ICON_SIZE"], min = 50, max = 200, step = 10, format = "%" },
        { type = "select", key = "lockIconCorner", label = L["SETTINGS_LOCK_ICON_POSITION"], options = {
            { value = "BOTTOMRIGHT", label = L["SETTINGS_CORNER_BOTTOM_RIGHT"] },
            { value = "BOTTOMLEFT", label = L["SETTINGS_CORNER_BOTTOM_LEFT"] },
            { value = "TOPRIGHT", label = L["SETTINGS_CORNER_TOP_RIGHT"] },
            { value = "TOPLEFT", label = L["SETTINGS_CORNER_TOP_LEFT"] },
        }},

        { type = "separator", label = L["SETTINGS_SECTION_ICON_OPTIONS"] },
        { type = "row", children = {
            { type = "checkbox", key = "equipmentBorders", label = L["SETTINGS_QUALITY_BORDERS"], tooltip = L["SETTINGS_QUALITY_BORDERS_TIP"] },
            { type = "checkbox", key = "otherBorders", label = L["SETTINGS_OTHER_BORDERS"], tooltip = L["SETTINGS_OTHER_BORDERS_TIP"] },
        }},

        -- Row 2
        { type = "row", children = {
            { type = "checkbox", key = "markUnusableItems", label = L["SETTINGS_MARK_UNUSABLE"], tooltip = L["SETTINGS_MARK_UNUSABLE_TIP"] },
            { type = "checkbox", key = "grayoutJunk", label = L["SETTINGS_GRAYOUT_JUNK"], tooltip = L["SETTINGS_GRAYOUT_JUNK_TIP"] },
        }},

        -- Row 3 - Junk and equipment set options
        { type = "row", children = {
            { type = "checkbox", key = "whiteItemsJunk", label = L["SETTINGS_WHITE_JUNK"], tooltip = L["SETTINGS_WHITE_JUNK_TIP"] },
            { type = "checkbox", key = "showItemLevel", label = L["SETTINGS_SHOW_ITEM_LEVEL"], tooltip = L["SETTINGS_SHOW_ITEM_LEVEL_TIP"] },
        }},

        -- Row 4 - Equipment sets
        { type = "row", children = {
            { type = "checkbox", key = "markEquipmentSets", label = L["SETTINGS_MARK_EQUIP_SETS"], tooltip = L["SETTINGS_MARK_EQUIP_SETS_TIP"] },
            { type = "checkbox", key = "autoLockSetItems", label = L["SETTINGS_AUTO_LOCK_SET_ITEMS"], tooltip = L["SETTINGS_AUTO_LOCK_SET_ITEMS_TIP"] },
        }},

        -- Row 5 - Charges and BoE label
        { type = "row", children = {
            { type = "checkbox", key = "showCharges",  label = L["SETTINGS_SHOW_CHARGES"],   tooltip = L["SETTINGS_SHOW_CHARGES_TIP"] },
            { type = "checkbox", key = "showBoeLabel", label = L["SETTINGS_SHOW_BOE_LABEL"], tooltip = L["SETTINGS_SHOW_BOE_LABEL_TIP"] },
        }},

        -- Row 6 - BoA label (shares the corner with BoE; sits under it deliberately)
        { type = "row", children = {
            { type = "checkbox", key = "showBoaLabel", label = L["SETTINGS_SHOW_BOA_LABEL"], tooltip = L["SETTINGS_SHOW_BOA_LABEL_TIP"] },
            { type = "checkbox", key = "markCombatGear", label = L["SETTINGS_MARK_COMBAT_GEAR"], tooltip = L["SETTINGS_MARK_COMBAT_GEAR_TIP"] },
        }},

        -- Row 7 - Dim what the open window (auction house, vendor, mail, trade) can't take
        { type = "row", children = {
            { type = "checkbox", key = "fadeSituationalItems", label = L["SETTINGS_FADE_SITUATIONAL"], tooltip = L["SETTINGS_FADE_SITUATIONAL_TIP"] },
        }},

        -- Row 8 - Cosmetic items (hidden where the client has no cosmetic flag)
        { type = "row", hidden = function() return not ns.ExpansionFeatures.HasCosmeticItems end,
          children = {
            { type = "checkbox", key = "markCosmeticItems", label = L["SETTINGS_MARK_COSMETIC"], tooltip = L["SETTINGS_MARK_COSMETIC_TIP"] },
        }},
    }
end

-------------------------------------------------
-- Bar Tab Schema
-------------------------------------------------
function SettingsSchema.GetBar()
    local L = ns.L
    return {
        { type = "separator", label = L["SETTINGS_SECTION_QUEST_BAR"] },
        { type = "slider", key = "questBarSize", label = L["SETTINGS_QUEST_BAR_SIZE"], min = 22, max = 64, step = 1, format = "px" },
        { type = "slider", key = "questBarColumns", label = L["SETTINGS_QUEST_BAR_COLS"], min = 1, max = 5, step = 1 },
        { type = "slider", key = "questBarSpacing", label = L["SETTINGS_QUEST_BAR_SPACING"], min = 0, max = 12, step = 1, format = "px" },
        { type = "row", children = {
            { type = "checkbox", key = "showQuestBar", label = L["SETTINGS_SHOW_QUEST_BAR"], tooltip = L["SETTINGS_SHOW_QUEST_BAR_TIP"] },
            { type = "checkbox", key = "hideQuestBarInBGs", label = L["SETTINGS_HIDE_QUEST_BAR_BG"], tooltip = L["SETTINGS_HIDE_QUEST_BAR_BG_TIP"] },
        }},

        { type = "separator", label = L["SETTINGS_SECTION_TRACKED"] },
        { type = "slider", key = "trackedBarSize", label = L["SETTINGS_TRACKED_BAR_SIZE"], min = 22, max = 64, step = 1, format = "px" },
        { type = "slider", key = "trackedBarColumns", label = L["SETTINGS_TRACKED_BAR_COLS"], min = 2, max = 12, step = 1 },
        { type = "slider", key = "trackedBarSpacing", label = L["SETTINGS_TRACKED_BAR_SPACING"], min = 0, max = 12, step = 1, format = "px" },
    }
end

-- Backwards compatibility - these will be called as functions now
SettingsSchema.GENERAL = nil
SettingsSchema.LAYOUT = nil
SettingsSchema.ICONS = nil

return SettingsSchema
