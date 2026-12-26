local addonName, ns = ...

local Constants = {}
ns.Constants = Constants

-- Get Expansion module (loaded before Constants)
local Expansion = ns:GetModule("Expansion")

-- Feature flags (enable/disable features during development)
--
-- GUILD_BANK: guild banks arrived in TBC, so every flavor except Classic Era has
-- them. Keyed on the expansion flags, NOT on the interface version.
--
-- This used to read `InterfaceVersion >= 20000`, which silently disabled the
-- whole feature on WoW: Forever -- Forever reports 16001 (a Vanilla-shaped
-- number for a modern-API client), so the check failed and the scanner, the
-- frame, the header button and the setting all vanished on a client that does
-- have guild banks. The version number is exactly the signal Core/Expansion.lua
-- warns cannot be trusted on Forever; the flags already account for it.
--
-- Deliberately no API existence probe here. Constants.lua loads very early, so
-- probing GuildBankFrame_LoadUI or C_GuildBank at this point is load-order
-- dependent, and a false negative would turn off a working feature on the
-- flavors that already ship it. Graceful degradation is handled where it can be
-- judged safely: GuildBankScanner type-checks GuildBankFrame_LoadUI before
-- hooking it, and GuildBankFrame existence-guards its Blizzard interop.
local isGuildBankSupported = (Expansion
    and not Expansion.IsClassicEra
    and (Expansion.IsRetail or Expansion.IsTBC or Expansion.IsMoP)) and true or false

Constants.FEATURES = {
    BANK = true,
    GUILD_BANK = isGuildBankSupported,
    MAIL = true,
    CHARACTERS = true,
    SEARCH = true,
    SORT = true,
}

-- Guild Bank Constants (TBC and later)
Constants.GUILD_BANK_MAX_TABS = 6
Constants.GUILD_BANK_SLOTS_PER_TAB = 98  -- 14 columns x 7 rows

-- Blizzard's guild bank grid: 14 columns x 7 rows, drawn as 7 groups of 2 columns,
-- and slots fill DOWN each column first (1-7 is the leftmost column, 8-14 the next).
-- Guildmates organise by this grid, so the "Blizzard layout" option mirrors it.
Constants.GUILD_BANK_GRID_COLUMNS = 14
Constants.GUILD_BANK_GRID_ROWS = 7
Constants.GUILD_BANK_GRID_GROUP = 2  -- columns per visual group

-- Slot number (1-98) at a 0-based grid cell.
function Constants.GuildBankGridToSlot(col, row)
    return col * Constants.GUILD_BANK_GRID_ROWS + row + 1
end

-- Upper bound for probing Enum.BagIndex tab members. Retail defines 6 character
-- bank tabs and 5 account (warband) tabs; Forever defines 9 of each. Probing past
-- the end is free -- a missing member is simply nil -- so this only needs to stay
-- ahead of the client, not match it.
local MAX_BANK_TAB_PROBE = 12

-- Carried containers are discovered from the client, never hardcoded.
--
-- Retail is backpack + 4 equipped bags + reagent bag at 5. WoW: Forever is the
-- SAME, plus a keyring: main bag (0), four ordinary bags (1-4), a reagent bag (5),
-- keyring (-2). Confirmed in game 2026-09-21.
--
-- There is deliberately NO Forever branch here. An earlier session concluded
-- Forever had five ordinary bags and no reagent bag, and special-cased it to build
-- BAG_IDS from NUM_BAG_SLOTS alone while forcing REAGENT_BAG to nil. That was
-- wrong in both directions: where NUM_BAG_SLOTS is 4, container 5 was left out of
-- BAG_IDS entirely, so the reagent bag was never scanned and IsPlayerBagID(5)
-- rejected its BAG_UPDATEs; where it was included, it was mislabelled an ordinary
-- bag, so every reagent-specific path silently did nothing. The reagent-bag
-- strings in the binary (NumReagentBagSlots, PreferReagentBags, ReagentBagsFitIt,
-- ERR_REAGENTBAG_*) were dismissed as shared-engine leftovers; they were the
-- feature. Ask the client, and believe it.
--
-- NUM_TOTAL_EQUIPPED_BAG_SLOTS is the client's own count and includes the reagent
-- bag; NUM_BAG_SLOTS excludes it. Prefer the former, reconstruct from the latter,
-- and fall back to the historical Retail shape so a client with neither behaves
-- exactly as this file did before. Overshooting is cheap: GetContainerNumSlots
-- returns 0 for a container the client does not have, so a phantom id simply
-- yields nothing -- far cheaper than omitting a real one.
local function DiscoverCarriedBags()
    local hasReagentBag = Enum and Enum.BagIndex and Enum.BagIndex.ReagentBag ~= nil
    local equipped = NUM_TOTAL_EQUIPPED_BAG_SLOTS
        or ((NUM_BAG_SLOTS or 4) + (hasReagentBag and 1 or 0))

    local ids = { 0 }  -- backpack is container 0 on every flavor
    for bagID = 1, equipped do
        ids[#ids + 1] = bagID
    end
    return ids
end

-- Bag ID Ranges (differ between retail and classic)
Constants.PLAYER_BAG_MIN = 0
if Expansion and Expansion.IsRetail then
    Constants.BAG_IDS = DiscoverCarriedBags()

    -- The reagent bag's id is the client's answer to give, not ours to assume: 5 on
    -- Retail and on WoW: Forever, nil where the feature does not exist. No literal
    -- fallback -- Enum.BagIndex.ReagentBag shipped with the reagent bag itself, so a
    -- client without the member has no reagent bag to point at, and inventing one
    -- would make the addon scan a container that is not there.
    --
    -- Not special-cased for Forever: it has a reagent bag at 5 like Retail. Forcing
    -- this to nil there was what turned its reagent bag into an ordinary bag.
    Constants.REAGENT_BAG = Enum and Enum.BagIndex and Enum.BagIndex.ReagentBag or nil

    -- Last ordinary bag, i.e. excluding the reagent bag: 4 on Retail and Forever.
    -- Diagnostics only (/guda status); nothing branches on it, and nothing should --
    -- see the note on IsPlayerBagID below.
    local highest = Constants.BAG_IDS[#Constants.BAG_IDS]
    Constants.PLAYER_BAG_MAX = (highest == Constants.REAGENT_BAG) and (highest - 1) or highest

    -- Check if modern bank tabs are active (TWW and later)
    Constants.CHARACTER_BANK_TABS_ACTIVE = Enum and Enum.BagIndex and Enum.BagIndex.CharacterBankTab_1 ~= nil
    if Constants.CHARACTER_BANK_TABS_ACTIVE then
        -- Modern Retail: Each bank tab is a separate container
        Constants.BANK_BAG_MIN = Enum.BagIndex.CharacterBankTab_1
        -- Highest tab the client actually defines. Retail stops at 6; Forever ships
        -- CharacterBankTab_1..9, so a fixed _6-or-_5 ceiling would hide three tabs.
        -- math.max rather than last-one-wins: BANK_BAG_MIN..MAX is used as a range
        -- test, so it must be the true ceiling even if the enum is ever non-monotonic.
        Constants.BANK_BAG_MAX = Constants.BANK_BAG_MIN
        for i = 2, MAX_BANK_TAB_PROBE do
            local tabIndex = Enum.BagIndex["CharacterBankTab_" .. i]
            if tabIndex then
                Constants.BANK_BAG_MAX = math.max(Constants.BANK_BAG_MAX, tabIndex)
            end
        end
    else
        -- Older Retail: traditional bank + bank bags
        Constants.BANK_BAG_MIN = 6
        Constants.BANK_BAG_MAX = 12
    end
else
    -- Classic: bags 0-4 (backpack + 4 equipped bags)
    Constants.PLAYER_BAG_MAX = 4
    Constants.BANK_BAG_MIN = 5
    Constants.BANK_BAG_MAX = 11
    Constants.CHARACTER_BANK_TABS_ACTIVE = false
end
Constants.BANK_MAIN_BAG = -1

-- Warband Bank (Retail only)
Constants.WARBAND_BANK_ACTIVE = Expansion and Expansion.IsRetail
    and Enum and Enum.BagIndex and Enum.BagIndex.AccountBankTab_1 ~= nil
Constants.WARBAND_BANK_TAB_IDS = {}
if Constants.WARBAND_BANK_ACTIVE then
    for i = 1, MAX_BANK_TAB_PROBE do
        local tabIndex = Enum.BagIndex["AccountBankTab_" .. i]
        if tabIndex then
            table.insert(Constants.WARBAND_BANK_TAB_IDS, tabIndex)
        end
    end
end

-- Bank ID arrays. BAG_IDS was discovered above, alongside the ranges it derives.
if Expansion and Expansion.IsRetail then
    if Constants.CHARACTER_BANK_TABS_ACTIVE then
        -- Modern Retail: Bank tabs are separate containers
        Constants.BANK_BAG_IDS = {}
        Constants.CHARACTER_BANK_TAB_IDS = {}
        for i = 1, MAX_BANK_TAB_PROBE do
            local tabIndex = Enum.BagIndex["CharacterBankTab_" .. i]
            if tabIndex then
                table.insert(Constants.BANK_BAG_IDS, tabIndex)
                table.insert(Constants.CHARACTER_BANK_TAB_IDS, tabIndex)
            end
        end
    else
        -- Older Retail: traditional bank + bank bags
        Constants.BANK_BAG_IDS = {-1, 6, 7, 8, 9, 10, 11, 12}
    end
else
    -- Classic
    Constants.BAG_IDS = {0, 1, 2, 3, 4}
    Constants.BANK_BAG_IDS = {-1, 5, 6, 7, 8, 9, 10, 11}
end
Constants.BANK_BAG_ID = -1

-- Membership test for BAG_IDS, so "is this one of the player's carried bags?"
-- has one owner.
--
-- Writing that test as `bagID >= 1 and bagID <= PLAYER_BAG_MAX` is the recurring
-- bug this exists to stop. A numeric range cannot describe the carried set: which
-- ids exist, and what they mean, differ per flavor and move between builds. Retail
-- and Forever put the reagent bag at 5 and PLAYER_BAG_MAX at 4, so the range drops
-- it and the feature silently never fires for reagents; on the Classic flavors 5 is
-- a BANK bag, so the same range reaches into the wrong container set entirely. And
-- our own reading of a layout can be wrong -- Forever's was, for a while. Ask this
-- set instead: it is built from what the client reported, so it cannot disagree
-- with the containers that actually exist.
-- Excludes the keyring, which is not in BAG_IDS.
local BAG_ID_SET = {}
for _, bagID in ipairs(Constants.BAG_IDS) do
    BAG_ID_SET[bagID] = true
end

function Constants.IsPlayerBagID(bagID)
    return bagID ~= nil and BAG_ID_SET[bagID] == true
end

-- The same membership tests for the bank side: the character bank's containers
-- (BANK_BAG_IDS) and the Retail warband bank tabs. Built from the id lists above,
-- so they can never disagree with the containers the bank actually scans.
local BANK_BAG_ID_SET, WARBAND_TAB_ID_SET = {}, {}
for _, bagID in ipairs(Constants.BANK_BAG_IDS) do
    BANK_BAG_ID_SET[bagID] = true
end
for _, bagID in ipairs(Constants.WARBAND_BANK_TAB_IDS) do
    WARBAND_TAB_ID_SET[bagID] = true
end

function Constants.IsBankBagID(bagID)
    return bagID ~= nil and BANK_BAG_ID_SET[bagID] == true
end

function Constants.IsWarbandTabID(bagID)
    return bagID ~= nil and WARBAND_TAB_ID_SET[bagID] == true
end

-- Keyring bag ID, nil on flavors without one. Gated by Features.HasKeyring so the
-- list of keyring flavors has a single owner.
--
-- The id is the client's to give: Classic Era, TBC and MoP number the keyring -2
-- (with the main bank at -1), but the modern enum WoW: Forever uses moved it to -1
-- and gave -2 to the character bank tab. A hardcoded -2 scanned the wrong container
-- on Forever, found no slots, and the keyring never appeared. -2 stays the fallback
-- for clients whose Enum.BagIndex lacks the member.
Constants.KEYRING_BAG_ID = Expansion and Expansion.Features.HasKeyring
    and ((Enum and Enum.BagIndex and Enum.BagIndex.Keyring) or -2)
    or nil

-- Where the keyring took -1, there is no main bank container at -1 (that client's
-- bank is CharacterBankTab_N), so -1 must not be read as "the bank": a keyring item
-- would otherwise be treated as a bank slot by every BANK_MAIN_BAG test.
if Constants.KEYRING_BAG_ID ~= nil and Constants.KEYRING_BAG_ID == Constants.BANK_MAIN_BAG then
    Constants.BANK_MAIN_BAG = nil
    Constants.BANK_BAG_ID = nil
end

Constants.HEARTHSTONE_ID = 6948

-------------------------------------------------
-- Item Class / Subclass (locale-independent)
--
-- GetItemInfo returns itemType (index 6) and itemSubType (index 7) already
-- translated into the client's language, so comparing them against English
-- literals fails on every non-enUS client. classID (index 12) and subClassID
-- (index 13) are numeric and identical in every locale, so all type matching
-- keys off these instead.
--
-- The English names below stay the canonical values written to SavedVariables
-- (existing rules keep working, no migration). Only the *display* label is
-- localized, via GetItemClassInfo, which the client translates for us.
-------------------------------------------------

-- SINGLE SOURCE OF TRUTH: canonical English item type name -> classID.
-- Everything else in this section is derived from this table.
--
-- These are the game's own numeric item classes. They are hardcoded rather than
-- read from Enum.ItemClass because the .toc spans five flavors (Retail through
-- Classic Era) and Enum.ItemClass is absent or incomplete on the older ones.
Constants.ITEM_CLASS_BY_NAME = {
    ["Consumable"]     = 0,
    ["Container"]      = 1,
    ["Weapon"]         = 2,
    ["Gem"]            = 3,
    ["Armor"]          = 4,
    ["Reagent"]        = 5,
    ["Projectile"]     = 6,
    ["Trade Goods"]    = 7,
    ["Recipe"]         = 9,
    ["Quiver"]         = 11,
    ["Quest"]          = 12,
    ["Key"]            = 13,
    ["Miscellaneous"]  = 15,
    ["Glyph"]          = 16,
}

-- Derived: named constants so call sites read as WEAPON rather than 2.
-- "Trade Goods" -> TRADE_GOODS.
Constants.ITEM_CLASS = {}
local ITEM_CLASS_NAME_BY_ID = {}
for name, classID in pairs(Constants.ITEM_CLASS_BY_NAME) do
    Constants.ITEM_CLASS[(name:upper():gsub(" ", "_"))] = classID
    ITEM_CLASS_NAME_BY_ID[classID] = name
end

-- Canonical English subtype name -> {classID, subClassID}.
-- Covers the subtypes the built-in categories and heuristics rely on, plus the
-- ones a user is likely to type into the free-text "Item Subtype" rule.
Constants.ITEM_SUBCLASS_BY_NAME = {
    ["Soul Bag"]      = {1, 1},
    ["Fishing Poles"] = {2, 20},
    ["Fishing Pole"]  = {2, 20},
    ["Arrow"]         = {6, 2},
    ["Bullet"]        = {6, 3},
}

-- Derived: {classID, subClassID} pair for fishing poles (profession tools)
Constants.ITEM_SUBCLASS_FISHING_POLE = Constants.ITEM_SUBCLASS_BY_NAME["Fishing Poles"]

-- Trade Goods subclasses that are NOT crafting reagents
Constants.TRADE_GOODS_SUBCLASS = {
    EXPLOSIVES = 2,
    DEVICES    = 3,
}

-- Weapon subclass shared by most physical profession tools (mining picks,
-- blacksmith hammers, skinning knives, spanners). Resolved from a known tool
-- rather than hardcoded, so it stays correct on every flavor without anyone
-- having to look the number up.
--
-- Why this matters: tool detection otherwise falls back to English item-name
-- patterns, which never fire on a non-English client, so a tool could be
-- auto-marked as junk there but not on enUS. Matching the class/subclass
-- catches the whole family, including tools nobody has enumerated.
--
-- Left nil if it cannot be resolved, in which case callers skip the check and
-- fall back to the previous itemID + name behaviour (never a regression).
-- GetItemInfoInstant reads the client's static item DB, so it needs no server
-- round-trip and is safe to call at load.
Constants.TOOL_WEAPON_SUBCLASS = nil
do
    local getInstant = (C_Item and C_Item.GetItemInfoInstant) or GetItemInfoInstant
    -- Probe several tools: any single one may be missing on a given flavor.
    local probes = {5956, 2901, 7005, 6219}  -- Blacksmith Hammer, Mining Pick, Skinning Knife, Arclight Spanner
    if getInstant then
        for _, itemID in ipairs(probes) do
            local ok, _, _, _, _, _, classID, subClassID = pcall(getInstant, itemID)
            if ok and classID == Constants.ITEM_CLASS.WEAPON and subClassID then
                Constants.TOOL_WEAPON_SUBCLASS = subClassID
                break
            end
        end
    end
end

-- Localized display label for an item class, falling back to the English name.
-- GetItemClassInfo follows the game client's language, not the addon's test
-- locale, so this returns e.g. 护甲 on a zhCN client with no locale entries.
-- pcall'd because this runs while building the category editor's dropdown: a
-- classID missing on an older flavor (Reagent, Glyph) must not take the whole
-- editor down.
-- Resolved inline, not via Compatibility/API.lua, because that file loads after
-- this one. Same shape as the GetItemInfoInstant resolution above: WoW: Forever
-- has no global GetItemClassInfo, only C_Item.GetItemClassInfo, and the older
-- flavors are the other way round. Without this the label always falls back to
-- the English name on Forever.
local getClassInfo = GetItemClassInfo or (C_Item and C_Item.GetItemClassInfo)

function Constants.GetItemClassLabel(classID)
    if getClassInfo then
        local ok, label = pcall(getClassInfo, classID)
        if ok and label and label ~= "" then
            return label
        end
    end
    return ITEM_CLASS_NAME_BY_ID[classID] or tostring(classID)
end

-- Item IDs to ignore for quest item indicator
-- These items have itemType="Quest" but shouldn't show quest borders/icons
Constants.QUEST_INDICATOR_IGNORE = {
    -- Hakkari Bijou (Zul'Gurub reputation items)
    [19707] = true,  -- Blue Hakkari Bijou
    [19708] = true,  -- Bronze Hakkari Bijou
    [19709] = true,  -- Gold Hakkari Bijou
    [19710] = true,  -- Green Hakkari Bijou
    [19711] = true,  -- Orange Hakkari Bijou
    [19712] = true,  -- Purple Hakkari Bijou
    [19713] = true,  -- Red Hakkari Bijou
    [19714] = true,  -- Silver Hakkari Bijou
    [19715] = true,  -- Yellow Hakkari Bijou
}

-- Custom quest items to show in Quest Bar even without "Quest Item" tooltip text
-- These items are usable quest-related items that should appear in the quest bar
Constants.CUSTOM_QUEST_ITEMS = {
    -- Hellfire Peninsula
    [23361] = true,  -- Cleansing Vial
    [24287] = true,  -- Extinguishing Mixture
    [28110] = true,  -- Fat Gnome and Little Elf
    [28131] = true,  -- Reaver Buster Launcher
    -- Bloodmyst Isle
    [24278] = true,  -- Flare Gun
    -- Nagrand
    [24501] = true,  -- Gordawg's Boulder
    [27808] = true,  -- Jump-a-tron 4000 Key
    -- Terokkar Forest
    [24355] = true,  -- Ironvine Seeds
    [25465] = true,  -- Stormcrow Amulet
    -- Zangarmarsh / Nagrand
    [25552] = true,  -- Warmaul Ogre Banner
    [25555] = true,  -- Kil'sorrow Banner
    [25658] = true,  -- Damp Woolen Blanket
    -- Shadowmoon Valley
    [31108] = true,  -- Kor'kron Flare Gun (Horde)
    [31310] = true,  -- Wildhammer Flare Gun (Alliance)
    -- Blade's Edge Mountains
    [30652] = true,  -- Dertrok's Second Wand
    [31495] = true,  -- Grishnath Orb
    [31517] = true,  -- Dire Pinfeather
    [31518] = true,  -- Exorcism Feather
    [32578] = true,  -- Charged Crystal Focus (Ogri'la)
    -- Netherstorm
    [28038] = true,  -- Seaforium PU-36 Explosive Nether Modulator
    [28132] = true,  -- Area 52 Special
    -- Dungeons
    [25853] = true,  -- Pack of Incendiary Bombs (Old Hillsbrad Foothills)
    [32449] = true,  -- Essence-Infused Moonstone (Sethekk Halls)
}

Constants.QUALITY_COLORS = {
    [0] = {0.62, 0.62, 0.62},  -- Poor (gray)
    [1] = {1.00, 1.00, 1.00},  -- Common (white)
    [2] = {0.12, 1.00, 0.00},  -- Uncommon (green)
    [3] = {0.00, 0.44, 0.87},  -- Rare (blue)
    [4] = {0.64, 0.21, 0.93},  -- Epic (purple)
    [5] = {1.00, 0.50, 0.00},  -- Legendary (orange)
    [6] = {0.90, 0.80, 0.50},  -- Artifact (light gold)
    [7] = {0.00, 0.80, 1.00},  -- Heirloom (light blue)
}

Constants.COLORS = {
    GOLD = {1.00, 0.82, 0.00},
    SILVER = {0.75, 0.75, 0.75},
    COPPER = {0.72, 0.45, 0.20},
    RED = {1.00, 0.20, 0.20},
    GREEN = {0.20, 1.00, 0.20},
    CYAN = {0.00, 0.80, 1.00},
    GRAY = {0.50, 0.50, 0.50},
    WHITE = {1.00, 1.00, 1.00},
    QUEST = {1.00, 0.80, 0.00},  -- Quest item golden yellow
    QUEST_STARTER = {1.00, 0.60, 0.00},  -- Quest starter orange
}

Constants.FRAME = {
    TITLE_HEIGHT = 24,
    SEARCH_BAR_HEIGHT = 20,
    CHIP_STRIP_HEIGHT = 22,
    CHIP_SIZE = 14,
    CHIP_SPACING = 3,
    FOOTER_HEIGHT = 32,
    PADDING = 8,
    BORDER_SIZE = 2,
    MIN_WIDTH = 125,
    MAX_WIDTH = 800,
    MIN_HEIGHT = 150,
    MAX_HEIGHT = 600,
    BANK_MIN_HEIGHT = 260,
    BANK_MIN_HEIGHT_RETAIL = 340,
    GUILD_BANK_MIN_WIDTH = 260,
    GUILD_BANK_MIN_HEIGHT = 340,
}

-- Frame level hierarchy for z-ordering between bag/bank frames.
-- The gap between BASE and RAISED must exceed the total child offset
-- (CONTAINER + BUTTON + highest button child) so the inactive frame's
-- content never bleeds through the active frame's background.
-- Total child depth from container: wrapper(1) + BUTTON + max(BORDER,COOLDOWN,QUEST_ICON,ADDON_OVERLAY)
-- Must be strictly less than RAISED - BASE - CONTAINER so the inactive
-- frame's content never bleeds through the active frame's background.
Constants.FRAME_LEVELS = {
    BASE            = 50,  -- Inactive bag/bank frame
    CONTAINER       = 1,   -- Secure container / scroll child above its frame
    RAISED          = 60,  -- Active (focused) bag/bank frame
    -- Offsets relative to parent / button
    BUTTON          = 2,   -- Item button above its wrapper
    BORDER          = 1,   -- Quality border above its button
    COOLDOWN        = 2,   -- Cooldown sweep above border
    QUEST_ICON      = 3,   -- Quest icon above cooldown
    ADDON_OVERLAY   = 4,   -- Third-party overlays (CanIMogIt) above all our own children
    HEADER          = 5,   -- Header above blizzardBg NineSlice
}

Constants.BAG_SLOT_SIZE = 20
Constants.FLYOUT_BAG_SIZE = 32
Constants.BANK_BAG_SLOT_SIZE = 24
Constants.BANK_BAG_COUNT = 7
Constants.SECTION_SPACING = 6

-- Split view settings
Constants.SPLIT_VIEW = {
    BLOCK_GAP = 8,
    BLOCK_SPACING = 8,
    HEADER_HEIGHT = 20,
    BLOCK_BG_ALPHA = 0.04,
    BLOCK_BORDER_ALPHA = 0.1,
}

-- Category view settings
Constants.CATEGORY_GAP_SMALL_ICONS = 20  -- Gap when icon size < threshold
Constants.CATEGORY_GAP_LARGE_ICONS = 18  -- Gap when icon size >= threshold
Constants.CATEGORY_FONT_SMALL = 9        -- Font size when icon size < threshold
Constants.CATEGORY_FONT_LARGE = 10       -- Font size when icon size >= threshold
Constants.CATEGORY_ICON_SIZE_THRESHOLD = 28

-- Bag/bank view modes — single source of truth for the cycle order, the select
-- options in SettingsSchema, and the default values below.
Constants.VIEW_TYPES = { "single", "category", "split" }

Constants.DEFAULTS = {
    -- General
    theme = "guda",
    fontFamily = "Fonts\\ARIALN.TTF",  -- Font family used across all addon text
    bagColumns = 10,
    bankColumns = 15,
    guildBankColumns = 15,
    guildBankBlizzardLayout = true,  -- place slots where Blizzard's guild bank does
    splitBagColumns = 2,
    splitBankColumns = 2,
    splitFullWidthBackpack = true,
    splitFullWidthReagent = true,
    splitFullWidthKeyring = true,
    bgAlpha = 85,
    locked = false,
    showBorders = true,
    showSearchBar = true,
    showFilterChips = false,
    -- Chips the user hid from the filter strip, keyed "q:<0-7>" / "t:<typeKey>" /
    -- "s:<specialKey>". Absent = visible, so chips added in a later version ship
    -- enabled without needing a settings migration.
    hiddenChips = {},
    showQuestBar = true,
    hideQuestBarInBGs = true,
    -- "Show All Bags": bag/bank slots inline in the footer rather than collapsed
    -- behind a flyout.
    --
    -- Defaults ON for WoW: Forever only. Its bank draws the containers as a visible
    -- "Bag Slots" row -- that row IS the client's bank-container UI -- so collapsing
    -- it to a single icon hides the thing the player is looking for. Elsewhere the
    -- collapsed default stays, since changing it would move the footer for every
    -- existing character on a flavor that never asked for it.
    hoverBagline = (Expansion and Expansion.IsForever) or false,
    showFooter = true,
    showDragFlyout = true,
    -- Empty-category drop panel beside the bag while dragging (category view)
    showCategoryFlyout = true,
    categoryFlyoutPosition = "auto",
    categoryFlyoutCompact = true,
    showTooltipCounts = true,
    -- Header button visibility (see UI/Components/HeaderButtonVisibility.lua)
    showHeaderCharacters = true,
    showHeaderBank = true,
    showHeaderGuildBank = true,
    showHeaderMail = true,
    showHeaderSort = true,
    showHeaderSearch = true,
    showHeaderViewCycle = false,
    showHeaderRecentToggle = false,
    goldTrackAllRealms = false,  -- Show gold from all realms in money tooltip (Retail only)
    bagViewType = "single",
    bankViewType = "single",
    showCategoryCount = true,
    groupIdenticalItems = false,  -- Group identical items into single slot in category view
    showEquipSetCategories = true,  -- Show equipment set items as named categories
    mergedGroups = {},  -- Per-group merge settings: { ["Main"] = true, ["Other"] = false }
    recentDuration = 15,  -- Minutes items stay in Recent category
    hideQuiverItems = false,  -- Hide arrow/bullet items in category view (Hunter only)
    autoOpenBags = true,  -- Auto open bags when interacting with mail, trade, AH, bank, guild bank
    autoCloseBags = true,  -- Auto close bags when ending those interactions
    autoVendorJunk = true,  -- Auto sell gray items at merchants
    autoRepair = false,  -- Auto repair all items at repair-capable merchants
    mailBulkAttach = true,  -- Shift+Right-Click at a mailbox mails every copy of an item
    tradeBulkAdd = true,  -- Shift+Right-Click while trading adds every copy of an item to the trade
    bankMailBulkMove = true,  -- Shift+Right-Click moves every copy between bags and bank, or takes every copy from an open mail
    retailEmptySlots = false,  -- Retail-style empty slot textures; offered wherever
                               -- the client's own slot art is not already Retail's
                               -- (every Classic flavor, plus WoW: Forever)
    minimalEmptySlots = false,  -- Show empty slots as thin border outline instead of slot icon
    gudaSort = false,  -- Use GudaBags custom sort engine instead of Blizzard's (Retail only)

    -- Icons
    iconSize = 37,
    iconFontSize = 12,
    iconSpacing = 3,
    lockPinIconScale = 100,  -- Lock and pin icon size, % on top of the icon size
    setMarkIconScale = 100,  -- Equipment-set mark size, % on top of the icon size
    lockIconCorner = "BOTTOMRIGHT",  -- Padlock corner, so players can move it off the stack count
    questBarSize = 44,
    questBarColumns = 1,
    questBarSpacing = 2,
    trackedBarSize = 36,
    trackedBarColumns = 3,
    trackedBarSpacing = 3,
    grayoutJunk = true,
    -- Dim bag items the open auction house / vendor / mail / trade window can't take
    fadeSituationalItems = true,
    whiteItemsJunk = false,  -- Treat white equippable items as junk (off by default)
    equipmentBorders = true,
    otherBorders = true,
    markUnusableItems = true,
    markCombatGear = true,  -- Yellow tint on worn gear that can't be equipped during combat
    markEquipmentSets = true,
    autoLockSetItems = true,  -- Prevent selling/deleting equipment set items
    showItemLevel = true,
    showCharges = true,
    showBoeLabel = true,  -- Show "BoE" text on unbound bind-on-equip items, colored by item quality
    showBoaLabel = true,  -- Show cyan "BoA" text on account-bound items (warbound-until-equipped, heirlooms)
    markCosmeticItems = true,  -- Purple corner frame on cosmetic items
    reverseStackSort = false,
    sortRightToLeft = false,
    smoothSort = false,  -- Spread sort moves across frames to avoid stuttering
    -- Physical bag order, applied by Sorting/SortEngine when the player sorts.
    -- It has no "type" branch; that value falls back to its default branch,
    -- which is already class-first.
    sortPriority = "default",  -- "default", "ilvl", "quality", "type"
    -- Category view layout order, applied by LayoutEngine when the view is
    -- drawn. Split from sortPriority so the view can be arranged independently
    -- of where items physically sit; migration v7 seeds it from the old value.
    categoryPriority = "default",  -- "default", "ilvl", "quality", "type"

    -- Bag frame position
    framePoint = nil,
    frameRelativePoint = nil,
    frameX = nil,
    frameY = nil,

    -- Bank frame position
    bankFramePoint = nil,
    bankFrameRelativePoint = nil,
    bankFrameX = nil,
    bankFrameY = nil,

    -- Guild Bank frame position
    guildBankFramePoint = nil,
    guildBankFrameRelativePoint = nil,
    guildBankFrameX = nil,
    guildBankFrameY = nil,
}

-- Locale-aware font default: ARIALN/FRIZQT have no Cyrillic/CJK glyphs, so on
-- those clients localized text would render as boxes. Fall back to the client's
-- standard font (STANDARD_TEXT_FONT, set per-locale by Blizzard) instead.
do
    local nonLatin = { ruRU = true, koKR = true, zhCN = true, zhTW = true }
    if nonLatin[GetLocale()] then
        Constants.DEFAULTS.fontFamily = STANDARD_TEXT_FONT or "Fonts\\FRIZQT__.TTF"
    end
end

-------------------------------------------------
-- Font picker options (locale-aware)
--
-- The default above is locale-correct, but the picker must be too: offering
-- ARIALN/FRIZQT__/MORPHEUS/SKURRI on a CJK or Korean client lets the user turn
-- every string in the addon into boxes, with no obvious way back. Blizzard
-- ships a different font set per locale, so build the candidate list per
-- locale and validate each one against the client before offering it.
--
-- Labels are font names (proper nouns) plus the existing SETTINGS_SORT_DEFAULT
-- key, so this needs no new locale strings.
-------------------------------------------------
local FONT_CANDIDATES = {
    zhCN = {
        {"Fonts\\ARKai_T.ttf", "楷体"},
        {"Fonts\\ARHei.ttf",   "黑体"},
        {"Fonts\\ARKai_C.ttf", "楷体 (Chat)"},
    },
    zhTW = {
        {"Fonts\\bKAI00M.ttf",     "楷體"},
        {"Fonts\\bHEI00M.ttf",     "黑體"},
        {"Fonts\\bHEI01B.ttf",     "黑體 Bold"},
        {"Fonts\\arheiuhk_bd.ttf", "Arial Unicode HK Bold"},
    },
    koKR = {
        {"Fonts\\2002.TTF",      "2002"},
        {"Fonts\\2002B.TTF",     "2002 Bold"},
        {"Fonts\\K_Damage.TTF",  "K_Damage"},
        {"Fonts\\K_Pagetext.TTF","K_Pagetext"},
    },
    ruRU = {
        {"Fonts\\FRIZQT___CYR.TTF", "Friz Quadrata"},
        {"Fonts\\ARIALN.TTF",       "Arial Narrow"},
        {"Fonts\\MORPHEUS_CYR.TTF", "Morpheus"},
        {"Fonts\\SKURRI_CYR.TTF",   "Skurri"},
    },
}

local FONT_CANDIDATES_LATIN = {
    {"Fonts\\ARIALN.TTF",   "Arial Narrow"},
    {"Fonts\\FRIZQT__.TTF", "Friz Quadrata"},
    {"Fonts\\MORPHEUS.TTF", "Morpheus"},
    {"Fonts\\SKURRI.TTF",   "Skurri"},
    {"Fonts\\2002.TTF",     "2002"},
}

local fontProbe
local cachedFontOptions

-- A font path is only offered if the client actually loads it. SetFont leaves
-- the previous font in place when it fails, so verify by reading it back rather
-- than trusting the return value (which varies by flavor).
local function FontLoads(path)
    if not fontProbe then
        fontProbe = UIParent:CreateFontString(nil, "OVERLAY")
        fontProbe:Hide()
    end
    local ok = pcall(fontProbe.SetFont, fontProbe, path, 12)
    if not ok then return false end
    local applied = fontProbe:GetFont()
    return applied ~= nil and applied:lower() == path:lower()
end

function Constants.GetFontOptions()
    if cachedFontOptions then return cachedFontOptions end

    local options, seen = {}, {}
    local function add(path, label)
        if path and path ~= "" and not seen[path] and FontLoads(path) then
            seen[path] = true
            options[#options + 1] = { value = path, label = label }
        end
    end

    -- The client's own standard font first: always valid for this locale.
    local L = ns.L
    add(STANDARD_TEXT_FONT, L["SETTINGS_SORT_DEFAULT"])

    for _, entry in ipairs(FONT_CANDIDATES[GetLocale()] or FONT_CANDIDATES_LATIN) do
        add(entry[1], entry[2])
    end

    -- Never hand back an empty list, even if every probe somehow failed.
    if #options == 0 then
        options[1] = { value = Constants.DEFAULTS.fontFamily, label = "Default" }
    end

    cachedFontOptions = options
    return options
end

Constants.ICON = {
    BORDER_THICKNESS = 2,
}

Constants.BACKDROP = {
    bgFile = "Interface\\Buttons\\WHITE8x8",
    edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
    edgeSize = 14,
    insets = {left = 3, right = 3, top = 3, bottom = 3},
}

Constants.BACKDROP_SOLID = {
    bgFile = "Interface\\Buttons\\WHITE8x8",
    edgeFile = "Interface\\Buttons\\WHITE8x8",
    edgeSize = 1,
    insets = {left = 0, right = 0, top = 0, bottom = 0},
}

-------------------------------------------------
-- Textures
-------------------------------------------------
Constants.TEXTURES = {
    WHITE_8x8 = "Interface\\Buttons\\WHITE8x8",
    TOOLTIP_BORDER = "Interface\\Tooltips\\UI-Tooltip-Border",
    CURSOR_MOVE = "Interface\\CURSOR\\UI-Cursor-Move",
    GROUP_ICON = "Interface\\Icons\\INV_Misc_GroupLooking",
    COLLAPSE_EXPAND = "Interface\\Buttons\\UI-PlusButton-Up",
    COLLAPSE_EXPAND_MINUS = "Interface\\Buttons\\UI-MinusButton-Up",
}

-------------------------------------------------
-- Category UI Constants
-------------------------------------------------
Constants.CATEGORY_UI = {
    -- Row dimensions
    ROW_HEIGHT = 28,
    GROUP_HEADER_HEIGHT = 26,
    DROP_ZONE_HEIGHT = 12,
    HEADER_HEIGHT = 20,

    -- Settings popup
    POPUP_WIDTH = 620,
    -- Each schema row costs 32: HorizontalRow DEFAULT_HEIGHT (22) plus the
    -- VerticalStack spacing (10) used by CreateTabFromSchema. 560 + 32 for the
    -- Bulk mail attach row, + 32 for the bulk bank & mailbox row, both in the
    -- General tab's Automation section.
    -- The schema tabs do not scroll, so this height must cover the tallest tab.
    POPUP_HEIGHT = 624,
    POPUP_PADDING = 16,

    -- Editor
    EDITOR_WIDTH = 420,
    EDITOR_HEIGHT = 516,
    EDITOR_PADDING = 12,
    RULE_ROW_HEIGHT = 34,

    -- Timing
    SAVE_DEBOUNCE_TIME = 0.3,
}

-------------------------------------------------
-- Category UI Colors
-------------------------------------------------
Constants.CATEGORY_COLORS = {
    -- Drop indicator
    DROP_INDICATOR = {0.2, 0.6, 1, 0.8},
    DROP_ZONE_ACTIVE = {0.2, 0.5, 0.8, 0.3},

    -- Group headers
    GROUP_HEADER_BG = {0.15, 0.25, 0.4, 0.8},
    GROUP_HEADER_HOVER = {0.2, 0.35, 0.5, 0.9},
    GROUP_NAME_TEXT = {0.7, 0.9, 1, 1},

    -- Category rows
    ROW_EVEN = {0.12, 0.12, 0.12, 0.5},
    ROW_ODD = {0.08, 0.08, 0.08, 0.5},
    ROW_HOVER = {0.18, 0.18, 0.18, 0.7},
    ROW_DISABLED = {0.5, 0.5, 0.5, 1},

    -- Text
    CATEGORY_NAME = {1, 1, 1, 1},
    CATEGORY_NAME_DISABLED = {0.5, 0.5, 0.5, 1},
    BUILTIN_BADGE = {0.6, 0.6, 0.6, 1},
}

-------------------------------------------------
-- Category System Constants
-------------------------------------------------
Constants.CATEGORY = {
    -- Default priorities
    PRIORITY_HOME = 100,
    PRIORITY_CUSTOM = 95,
    PRIORITY_CLASS_ITEMS = 90,
    PRIORITY_JUNK = 85,
    PRIORITY_QUEST = 80,
    PRIORITY_BOE = 75,
    PRIORITY_EQUIPMENT = 70,
    PRIORITY_TOOLS = 60,
    PRIORITY_CONSUMABLE = 50,
    PRIORITY_CONTAINER = 45,
    PRIORITY_TRADE_GOODS = 40,
    PRIORITY_FALLBACK = 0,

    -- Default groups
    GROUP_MAIN = "Main",
    GROUP_OTHER = "Other",
    GROUP_CLASS = "Class",

    -- Match modes
    MATCH_ANY = "any",
    MATCH_ALL = "all",
}

-------------------------------------------------
-- Profession Tool Item IDs
-------------------------------------------------
Constants.PROFESSION_TOOL_IDS = {
    -- Mining
    [2901] = true,   -- Mining Pick
    [778] = true,    -- Kobold Mining Shovel
    -- Skinning
    [7005] = true,   -- Skinning Knife
    [12709] = true,  -- Finkle's Skinner
    -- Herbalism
    [19727] = true,  -- Blood Scythe
    -- Blacksmithing
    [5956] = true,   -- Blacksmith Hammer
    -- Engineering
    [6219] = true,   -- Arclight Spanner
    [10498] = true,  -- Gyromatic Micro-Adjustor
    -- Alchemy
    [9149] = true,   -- Philosopher's Stone
    [13503] = true,  -- Alchemist's Stone
    [31080] = true,  -- Mercurial Stone (TBC)
    -- Jewelcrafting
    [20815] = true,  -- Jeweler's Kit
    [20824] = true,  -- Simple Grinder
    -- Enchanting Rods
    [6218] = true,   -- Runed Copper Rod
    [6339] = true,   -- Runed Silver Rod
    [11130] = true,  -- Runed Golden Rod
    [11145] = true,  -- Runed Truesilver Rod
    [16207] = true,  -- Runed Arcanite Rod
    [22461] = true,  -- Runed Fel Iron Rod
    [22462] = true,  -- Runed Adamantite Rod
    [22463] = true,  -- Runed Eternium Rod
}

-------------------------------------------------
-- Valuable Equip Slots (never considered junk)
-------------------------------------------------
Constants.VALUABLE_EQUIP_SLOTS = {
    ["INVTYPE_TRINKET"] = true,
    ["INVTYPE_FINGER"] = true,
    ["INVTYPE_NECK"] = true,
    ["INVTYPE_HOLDABLE"] = true,
    ["INVTYPE_RELIC"] = true,
    ["INVTYPE_BODY"] = true,      -- Shirt
    ["INVTYPE_TABARD"] = true,    -- Tabard
}

-------------------------------------------------
-- Color Thresholds (for tooltip text analysis)
-------------------------------------------------
Constants.COLOR_THRESHOLDS = {
    GREEN = { max_r = 0.2, min_g = 0.9, max_b = 0.2 },
    YELLOW = { min_r = 0.9, min_g = 0.7, max_b = 0.2 },
}

-------------------------------------------------
-- Pickup Sound IDs (muted during sorting)
-------------------------------------------------
Constants.PICKUP_SOUND_IDS = {
    -- Standard pickup sounds
    567542, 567543, 567544, 567545, 567546, 567547, 567548, 567549,
    567550, 567551, 567552, 567553, 567554, 567555, 567556, 567557,
    567558, 567559, 567560, 567561, 567562, 567563, 567564, 567565,
    567566, 567567, 567568, 567569, 567570, 567571, 567572, 567573,
    567574, 567575, 567576, 567577,
    -- Additional pickup sounds
    2308876, 2308881, 2308889, 2308894, 2308901, 2308907, 2308914, 2308920,
    2308925, 2308930, 2308935, 2308942, 2308948, 2308956, 2308962, 2308968,
    2308974, 2308985, 2308992, 2309001, 2309006, 2309013, 2309025, 2309036,
    2309051, 2309057, 2309070, 2309078, 2309089, 2309100, 2309109, 2309120,
    2309126, 2309132, 2309137, 2309141
}
