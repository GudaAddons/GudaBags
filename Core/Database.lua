local addonName, ns = ...

local Database = {}
ns:RegisterModule("Database", Database)

local Constants = ns.Constants
local Events = ns:GetModule("Events")

local playerFullName
local isFreshInstall = false
local legacyRecordsRemoved = false

local function DeepCopy(orig)
    if type(orig) ~= "table" then
        return orig
    end
    local copy = {}
    for k, v in pairs(orig) do
        copy[DeepCopy(k)] = DeepCopy(v)
    end
    return copy
end

-- WoW: Forever splits a character name into a first name and a surname, and
-- UnitName returns them as its two values (the second is NOT a realm there).
-- GetRealmName is not stable either: one character has reported two different
-- realm names and an empty one. A "Name-Realm" key therefore split one character
-- into several frozen records and merged characters sharing a first name, so on
-- Forever each record is keyed by the character's GUID instead.
local function HasSurnames()
    return ns.IsForever and RegionalUniqueNamesEnabled ~= nil and RegionalUniqueNamesEnabled() == true
end

local function SurnameSeparator()
    local consts = _G.Constants and _G.Constants.CharacterNameSeparatorConsts
    return consts and consts.CHARACTERNAME_SURNAME_SEPARATOR or " "
end

-- First name and surname, or nil while the client has no name yet
local function GetPlayerNameParts()
    local name, surname = UnitName("player")
    if not name or name == "" or name == "Unknown" then
        return nil
    end
    if HasSurnames() and type(surname) == "string" and surname ~= "" then
        return name, surname
    end
    return name, nil
end

-- The name a player sees: first name plus surname where the client has surnames
local function GetPlayerDisplayName()
    local name, surname = GetPlayerNameParts()
    if name and surname then
        return name .. SurnameSeparator() .. surname
    end
    return name
end

-- With surnames there are no realms to tell apart, only rulesets, and the realm
-- name itself changes between sessions. Store the ruleset as the realm so the
-- same-realm filter and the per-realm gold grouping stay stable.
local function GetRulesetName()
    local rules, isActive = Enum and Enum.GameRule, C_GameRules and C_GameRules.IsGameRuleActive
    if not (rules and isActive) then return nil end
    local function Active(rule) return rule ~= nil and isActive(rule) == true end
    local pvp, rp = Active(rules.PvPRuleset), Active(rules.RPRuleset)
    if pvp and rp then return "RPPvP" end
    if pvp then return "PvP" end
    if rp then return "RP" end
    if Active(rules.HardcoreRuleset) then return "HC" end
    return "PvE"
end

local function GetCharacterRealm()
    return HasSurnames() and GetRulesetName() or GetRealmName()
end

local function GetPlayerFullName()
    -- Don't use cached value if it was set incorrectly (nil name)
    if playerFullName and not playerFullName:match("^nil%-") then
        return playerFullName
    end

    local name = GetPlayerNameParts()

    -- Don't cache if name is not available yet
    if not name then
        return nil
    end

    if ns.IsForever then
        local guid = UnitGUID("player")
        if type(guid) ~= "string" or guid == "" then
            return nil
        end
        playerFullName = guid
        return playerFullName
    end

    playerFullName = name .. "-" .. GetRealmName()
    return playerFullName
end

local function InitializeGlobalDB()
    if not GudaBags_DB then
        GudaBags_DB = {
            version = ns.version,
            characters = {},
        }
    end

    if not GudaBags_DB.characters then
        GudaBags_DB.characters = {}
    end

    GudaBags_DB.profiles = GudaBags_DB.profiles or {}
    GudaBags_DB.goldBlacklist = GudaBags_DB.goldBlacklist or {}
end

local function InitializeCharDB()
    if not GudaBags_CharDB then
        isFreshInstall = true
        GudaBags_CharDB = {
            settings = {},
            settingsVersion = 0,
        }
    end

    -- Guarded like the tables below it. A CharDB that arrives without settings
    -- would otherwise make the defaults loop throw; the pcall around event
    -- handlers swallows that, so every migration below is skipped and every later
    -- SetSetting throws on the same nil index -- writes fail silently while reads
    -- keep returning defaults, which looks exactly like "settings never save".
    GudaBags_CharDB.settings = GudaBags_CharDB.settings or {}
    GudaBags_CharDB.pinnedSlots = GudaBags_CharDB.pinnedSlots or {}
    GudaBags_CharDB.lockedItems = GudaBags_CharDB.lockedItems or {}
    GudaBags_CharDB.setProtectionExceptions = GudaBags_CharDB.setProtectionExceptions or {}
    GudaBags_CharDB.markedJunk = GudaBags_CharDB.markedJunk or {}

    for key, default in pairs(Constants.DEFAULTS) do
        if GudaBags_CharDB.settings[key] == nil then
            -- Copied, never referenced. A table default assigned straight across
            -- IS the Constants.DEFAULTS table, and the call sites that mutate
            -- such a setting in place (mergedGroups, hiddenChips) would be
            -- rewriting the default itself for every character loaded this
            -- session.
            GudaBags_CharDB.settings[key] = DeepCopy(default)
        end
    end

    -- Migration: v1 - update iconSpacing to account for border width
    if (GudaBags_CharDB.settingsVersion or 0) < 1 then
        GudaBags_CharDB.settings.iconSpacing = Constants.DEFAULTS.iconSpacing
        GudaBags_CharDB.settingsVersion = 1
    end

    -- Migration: v2 - convert bgAlpha from 0-1 to 0-100
    if (GudaBags_CharDB.settingsVersion or 0) < 2 then
        local oldAlpha = GudaBags_CharDB.settings.bgAlpha
        if oldAlpha and oldAlpha <= 1 then
            GudaBags_CharDB.settings.bgAlpha = math.floor(oldAlpha * 100)
        end
        GudaBags_CharDB.settingsVersion = 2
    end

    -- Migration: v3 - split showQualityBorder into equipmentBorders and otherBorders
    if (GudaBags_CharDB.settingsVersion or 0) < 3 then
        local oldSetting = GudaBags_CharDB.settings.showQualityBorder
        if oldSetting ~= nil then
            GudaBags_CharDB.settings.equipmentBorders = oldSetting
            GudaBags_CharDB.settings.otherBorders = oldSetting
            GudaBags_CharDB.settings.showQualityBorder = nil
        end
        GudaBags_CharDB.settingsVersion = 3
    end

    -- Migration: v4 - rename columns to bagColumns
    if (GudaBags_CharDB.settingsVersion or 0) < 4 then
        if GudaBags_CharDB.settings.columns ~= nil then
            GudaBags_CharDB.settings.bagColumns = GudaBags_CharDB.settings.columns
            GudaBags_CharDB.settings.columns = nil
        end
        GudaBags_CharDB.settingsVersion = 4
    end

    -- Migration: v5 - enable showTooltipCounts (cross-character inventory) by default
    if (GudaBags_CharDB.settingsVersion or 0) < 5 then
        GudaBags_CharDB.settings.showTooltipCounts = true
        GudaBags_CharDB.settingsVersion = 5
    end

    -- Migration: v6 - convert "hide" settings to "show" settings (invert values)
    if (GudaBags_CharDB.settingsVersion or 0) < 6 then
        -- hideBorders -> showBorders (invert)
        if GudaBags_CharDB.settings.hideBorders ~= nil then
            GudaBags_CharDB.settings.showBorders = not GudaBags_CharDB.settings.hideBorders
            GudaBags_CharDB.settings.hideBorders = nil
        end
        -- hideFooter -> showFooter (invert)
        if GudaBags_CharDB.settings.hideFooter ~= nil then
            GudaBags_CharDB.settings.showFooter = not GudaBags_CharDB.settings.hideFooter
            GudaBags_CharDB.settings.hideFooter = nil
        end
        -- hideCategoryCount -> showCategoryCount (invert)
        if GudaBags_CharDB.settings.hideCategoryCount ~= nil then
            GudaBags_CharDB.settings.showCategoryCount = not GudaBags_CharDB.settings.hideCategoryCount
            GudaBags_CharDB.settings.hideCategoryCount = nil
        end
        GudaBags_CharDB.settingsVersion = 6
    end

    -- Migration: v7 - category view ordering split out of sortPriority into its
    -- own categoryPriority setting. Seed it from the old value so an existing
    -- player's category view keeps the order they already had; sortPriority now
    -- only drives the physical bag sort. The defaults loop above has already
    -- written the default, so this overwrite is what carries the old choice.
    if (GudaBags_CharDB.settingsVersion or 0) < 7 then
        if GudaBags_CharDB.settings.sortPriority ~= nil then
            GudaBags_CharDB.settings.categoryPriority = GudaBags_CharDB.settings.sortPriority
        end
        GudaBags_CharDB.settingsVersion = 7
    end
end

-- Forever records saved before the GUID key carry no guid. The ones that could be
-- this character (same first name, class and race, on any realm string) are frozen
-- copies or were shared with another character of the same first name, so their
-- data is not trusted: they are dropped, with their exclusion entries, and the live
-- scan rebuilds this character's record. Alts' old records stay until they log in.
-- Old records hold either the bare first name or "First Surname" with a space.
local function RemoveLegacyForeverRecords(fullName, charData)
    if not ns.IsForever then return end
    local characters = GudaBags_DB.characters
    local blacklist = GudaBags_DB.goldBlacklist
    local firstName = GetPlayerNameParts()
    if not firstName then return end
    for key, other in pairs(characters) do
        if key ~= fullName and type(other) == "table" and not other.guid
            and other.class == charData.class
            and other.race == charData.race
            and type(other.name) == "string"
            and other.name:match("^[^ ]+") == firstName then
            characters[key] = nil
            if blacklist then
                blacklist[key] = nil
            end
            legacyRecordsRemoved = true
            ns:Debug("Removed legacy Forever record", key, "for", fullName)
        end
    end
end

local function InitializeCharacterData()
    local fullName = GetPlayerFullName()
    if not fullName then
        ns:Debug("InitializeCharacterData: player name not available yet")
        return false
    end

    local _, classToken = UnitClass("player")
    local faction = UnitFactionGroup("player")

    if not GudaBags_DB.characters[fullName] then
        GudaBags_DB.characters[fullName] = {}
    end

    local charData = GudaBags_DB.characters[fullName]
    charData.name = GetPlayerDisplayName()
    charData.realm = GetCharacterRealm()
    if ns.IsForever then
        charData.guid = fullName
    end
    charData.class = classToken
    charData.faction = faction
    charData.level = UnitLevel("player")
    charData.race = select(2, UnitRace("player"))
    charData.sex = UnitSex("player")
    charData.lastUpdate = time()

    if not charData.bags then
        charData.bags = {}
    end

    if not charData.bank then
        charData.bank = {}
    end

    if not charData.money then
        charData.money = GetMoney()
    end

    if not charData.mailbox then
        charData.mailbox = {}
    end

    RemoveLegacyForeverRecords(fullName, charData)

    ns:Debug("Character data initialized for", fullName)
    return true
end

-------------------------------------------------
-- Account copy of the per-character data
-------------------------------------------------
-- WoW: Forever (beta) writes SavedVariables at logout but does not load them back,
-- and the workaround players use (Forever Data Protect, which loads each addon's
-- account file as a plain addon file) only covers account-wide SavedVariables. So at
-- logout GudaBags_CharDB is also copied into GudaBags_DB.charCopies, keyed by the
-- character's GUID, and both are stamped with savedAt; at load the newer one wins.
-- Where SavedVariables load normally both carry the same stamp and nothing changes.

local function CharCopyKey()
    local guid = UnitGUID("player")
    if type(guid) == "string" and guid ~= "" then return guid end
    return GetPlayerFullName()
end

-- Before InitializeCharDB: the account copy replaces a missing or older CharDB
local function RestoreCharCopy()
    local copies = GudaBags_DB and GudaBags_DB.charCopies
    local key = copies and CharCopyKey()
    local copy = key and copies[key]
    if type(copy) ~= "table" then return end
    local own = GudaBags_CharDB
    if type(own) == "table" and (tonumber(own.savedAt) or 0) >= (tonumber(copy.savedAt) or 0) then return end
    GudaBags_CharDB = DeepCopy(copy)
    ns:Debug("Character settings restored from the account copy")
end

local function SaveCharCopy()
    if not (GudaBags_DB and GudaBags_CharDB) then return end
    -- Only Forever needs the copy. Elsewhere it doubled every character's data in the
    -- account file and deep-copied it on each logout/reload, so drop any old copies.
    if not ns.IsForever then
        GudaBags_DB.charCopies = nil
        return
    end
    local key = CharCopyKey()
    if not key then return end
    GudaBags_CharDB.savedAt = time()
    GudaBags_DB.charCopies = GudaBags_DB.charCopies or {}
    GudaBags_DB.charCopies[key] = DeepCopy(GudaBags_CharDB)
end

function Database:Initialize()
    InitializeGlobalDB()
    RestoreCharCopy()
    InitializeCharDB()
    -- Character data init moved to PLAYER_LOGIN for reliable player name
end

function Database:InitializeCharacter()
    if not InitializeCharacterData() then
        ns:Print("Warning: Could not initialize character data")
    end
    -- Once per character: its old records are gone after the first login. The bank
    -- is not scanned at login, so it stays empty until the next bank visit.
    if legacyRecordsRemoved then
        legacyRecordsRemoved = false
        ns:Print(ns.L["CMD_FOREVER_DATA_RESET"])
    end
end

-- Fresh-install defaults that depend on player state (level, expansion).
-- Must be called after PLAYER_LOGIN so UnitLevel/GetMaxPlayerLevel are reliable.
function Database:ResolveFreshInstallDefaults()
    if not isFreshInstall then return end
    isFreshInstall = false

    local atMaxLevel = UnitLevel("player") >= GetMaxPlayerLevel()
    if ns.IsRetail or atMaxLevel then
        GudaBags_CharDB.settings.showQuestBar = false
    end
end

function Database:GetSetting(key)
    if not GudaBags_CharDB or not GudaBags_CharDB.settings then
        -- Return default if DB not initialized yet
        return Constants.DEFAULTS and Constants.DEFAULTS[key] or nil
    end
    local value = GudaBags_CharDB.settings[key]
    -- Return default if value is nil (not explicitly set)
    if value == nil and Constants.DEFAULTS then
        return Constants.DEFAULTS[key]
    end
    return value
end

function Database:SetSetting(key, value)
    GudaBags_CharDB.settings[key] = value
end

-------------------------------------------------
-- Pinned Slots (per-character, slot-based)
-------------------------------------------------

function Database:IsPinnedSlot(bagID, slot)
    if not GudaBags_CharDB or not GudaBags_CharDB.pinnedSlots then return false end
    return GudaBags_CharDB.pinnedSlots[bagID * 1000 + slot] or false
end

function Database:TogglePinnedSlot(bagID, slot)
    if not GudaBags_CharDB then return false end
    GudaBags_CharDB.pinnedSlots = GudaBags_CharDB.pinnedSlots or {}
    local key = bagID * 1000 + slot
    if GudaBags_CharDB.pinnedSlots[key] then
        GudaBags_CharDB.pinnedSlots[key] = nil
        return false
    else
        GudaBags_CharDB.pinnedSlots[key] = true
        return true
    end
end

function Database:GetPinnedSlotSet()
    if not GudaBags_CharDB or not GudaBags_CharDB.pinnedSlots then return {} end
    return GudaBags_CharDB.pinnedSlots
end

function Database:ClearPinnedSlots()
    if GudaBags_CharDB then
        GudaBags_CharDB.pinnedSlots = {}
    end
end

-------------------------------------------------
-- Locked Items (per-character, itemID-based)
-------------------------------------------------

function Database:IsItemLocked(itemID)
    if not itemID or not GudaBags_CharDB or not GudaBags_CharDB.lockedItems then return false end
    return GudaBags_CharDB.lockedItems[itemID] or false
end

function Database:ToggleItemLock(itemID)
    if not itemID or not GudaBags_CharDB then return false end
    GudaBags_CharDB.lockedItems = GudaBags_CharDB.lockedItems or {}
    if GudaBags_CharDB.lockedItems[itemID] then
        GudaBags_CharDB.lockedItems[itemID] = nil
        return false
    else
        GudaBags_CharDB.lockedItems[itemID] = true
        return true
    end
end

-------------------------------------------------
-- Marked Junk (per-character, itemID-based)
-------------------------------------------------

function Database:IsItemMarkedJunk(itemID)
    if not itemID or not GudaBags_CharDB or not GudaBags_CharDB.markedJunk then return false end
    return GudaBags_CharDB.markedJunk[itemID] or false
end

function Database:ToggleItemMarkedJunk(itemID)
    if not itemID or not GudaBags_CharDB then return false end
    GudaBags_CharDB.markedJunk = GudaBags_CharDB.markedJunk or {}
    if GudaBags_CharDB.markedJunk[itemID] then
        GudaBags_CharDB.markedJunk[itemID] = nil
        return false
    else
        GudaBags_CharDB.markedJunk[itemID] = true
        return true
    end
end

function Database:SetItemMarkedJunk(itemID, marked)
    if not itemID or not GudaBags_CharDB then return end
    GudaBags_CharDB.markedJunk = GudaBags_CharDB.markedJunk or {}
    GudaBags_CharDB.markedJunk[itemID] = marked and true or nil
end

function Database:GetMarkedJunkSet()
    if not GudaBags_CharDB or not GudaBags_CharDB.markedJunk then return {} end
    return GudaBags_CharDB.markedJunk
end

-------------------------------------------------
-- Set Protection Exceptions (per-character, itemID-based)
-------------------------------------------------

function Database:IsSetProtectionException(itemID)
    if not itemID or not GudaBags_CharDB or not GudaBags_CharDB.setProtectionExceptions then return false end
    return GudaBags_CharDB.setProtectionExceptions[itemID] or false
end

function Database:ToggleSetProtectionException(itemID)
    if not itemID or not GudaBags_CharDB then return false end
    GudaBags_CharDB.setProtectionExceptions = GudaBags_CharDB.setProtectionExceptions or {}
    if GudaBags_CharDB.setProtectionExceptions[itemID] then
        GudaBags_CharDB.setProtectionExceptions[itemID] = nil
        return false
    else
        GudaBags_CharDB.setProtectionExceptions[itemID] = true
        return true
    end
end

-- The one "is this item protected" check (lock icon, sell/disenchant blocks, auto-sell
-- junk, bulk mail/trade): a manual lock, or an equipment set item the user hasn't
-- unlocked while set protection is on.
function Database:IsItemProtected(itemID)
    if not itemID then return false end
    if self:IsItemLocked(itemID) then return true end
    if not self:GetSetting("autoLockSetItems") then return false end
    local EquipSets = ns:GetModule("EquipmentSets")
    return EquipSets ~= nil and EquipSets:IsInSet(itemID)
        and not self:IsSetProtectionException(itemID)
end

function Database:PruneSetProtectionExceptions(isInSetFunc)
    if not GudaBags_CharDB or not GudaBags_CharDB.setProtectionExceptions then return end
    for itemID in pairs(GudaBags_CharDB.setProtectionExceptions) do
        if not isInSetFunc(itemID) then
            GudaBags_CharDB.setProtectionExceptions[itemID] = nil
        end
    end
end

function Database:GetCurrentCharacter()
    local fullName = GetPlayerFullName()
    if not fullName then return nil end

    -- Auto-initialize character data if missing
    if not GudaBags_DB.characters[fullName] then
        InitializeCharacterData()
    end

    return GudaBags_DB.characters[fullName]
end

-- Record key of the current character ("Name-Realm", or the GUID on Forever)
function Database:GetPlayerFullName()
    return GetPlayerFullName()
end

-- Current character's name for display (with surname on Forever)
function Database:GetPlayerDisplayName()
    return GetPlayerDisplayName() or UnitName("player")
end

-- Record key of a known character from a typed name (mail recipient), or nil
function Database:FindCharacterKey(typedName)
    if type(typedName) ~= "string" or typedName == "" then return nil end
    local characters = GudaBags_DB and GudaBags_DB.characters
    if not characters then return nil end

    if ns.IsForever then
        -- Typed as "First Surname", stored with the client's surname separator
        local separator = SurnameSeparator():gsub("%p", "%%%0")
        local wanted = (typedName:gsub("%-.*$", "")):lower()
        for key, data in pairs(characters) do
            if type(data) == "table" and data.guid and type(data.name) == "string"
                and data.name:gsub(separator, " ", 1):lower() == wanted then
                return key
            end
        end
        return nil
    end

    local key = typedName
    if not typedName:find("-", 1, true) then
        key = typedName .. "-" .. GetRealmName()
    end
    return characters[key] and key or nil
end

-- Tooltip item counts (CountItemAcrossCharacters), memoized per itemID. Counting
-- walks every character's bags/bank/mail plus the warband and guild banks, and
-- tooltips rebuild several times per hover (multiple hooks + Blizzard's ~5 Hz
-- refresh). Scanners mutate the saved tables in place and save on a debounce, so
-- the cache is cleared on the bag/equipment events and every Save* below, with a
-- short TTL as a backstop for anything else arriving between saves.
local itemCountCache = {}
local ITEM_COUNT_TTL = 2

local function InvalidateItemCounts()
    wipe(itemCountCache)
end

function Database:SaveBags(bagData)
    local charData = self:GetCurrentCharacter()
    if not charData then return end
    charData.bags = bagData
    charData.lastUpdate = time()
    InvalidateItemCounts()
end

function Database:GetBags(fullName)
    fullName = fullName or GetPlayerFullName()
    local charData = GudaBags_DB.characters[fullName]
    if charData then
        return charData.bags
    end
    return nil
end

-- Normalize cached container data (SavedVariables stores numeric keys as strings)
-- Shared helper for bags and bank normalization
local function NormalizeContainerData(rawData)
    if not rawData then return nil end

    local normalized = {}
    for bagKey, bagData in pairs(rawData) do
        -- Skip non-table entries (like lastUpdate timestamps or boolean flags)
        if type(bagData) == "table" then
            local normalizedBagID = tonumber(bagKey) or bagKey
            local normalizedBag = {
                bagID = bagData.bagID,
                numSlots = bagData.numSlots,
                freeSlots = bagData.freeSlots,
                bagType = bagData.bagType,
                containerItemID = bagData.containerItemID,
                containerTexture = bagData.containerTexture,
                slots = {},
            }
            if bagData.slots then
                for slotKey, slotData in pairs(bagData.slots) do
                    normalizedBag.slots[tonumber(slotKey) or slotKey] = slotData
                end
            end
            normalized[normalizedBagID] = normalizedBag
        end
    end

    return normalized
end

function Database:GetNormalizedBags(fullName)
    return NormalizeContainerData(self:GetBags(fullName))
end

function Database:SaveBank(bankData)
    local charData = self:GetCurrentCharacter()
    if not charData then return end
    charData.bank = bankData
    charData.lastUpdate = time()
    InvalidateItemCounts()
end

function Database:GetBank(fullName)
    fullName = fullName or GetPlayerFullName()
    local charData = GudaBags_DB.characters[fullName]
    if charData then
        return charData.bank
    end
    return nil
end

function Database:GetNormalizedBank(fullName)
    local bankData = self:GetBank(fullName)
    if not bankData then return nil end

    -- Check if this is the new Retail structure with tabs
    if bankData.isRetail and bankData.containers then
        return NormalizeContainerData(bankData.containers)
    end

    -- Legacy/Classic structure - just container data
    return NormalizeContainerData(bankData)
end

-- Get bank tabs for Retail (for offline viewing)
function Database:GetBankTabs(fullName)
    local bankData = self:GetBank(fullName)
    if bankData and bankData.tabs then
        return bankData.tabs
    end
    return nil
end

-- Check if bank data is from Retail (has tabs)
function Database:IsRetailBank(fullName)
    local bankData = self:GetBank(fullName)
    return bankData and bankData.isRetail == true
end

-------------------------------------------------
-- Warband Bank (Account-wide storage for Retail)
-------------------------------------------------

function Database:SaveWarbandBank(warbandData)
    if not GudaBags_DB then return end
    GudaBags_DB.warbandBank = warbandData
    GudaBags_DB.warbandBank.lastUpdate = time()
    InvalidateItemCounts()
end

function Database:GetWarbandBank()
    if not GudaBags_DB then return nil end
    return GudaBags_DB.warbandBank
end

function Database:GetNormalizedWarbandBank()
    local warbandData = self:GetWarbandBank()
    if not warbandData then return nil end

    if warbandData.containers then
        return NormalizeContainerData(warbandData.containers)
    end
    return nil
end

function Database:GetWarbandBankTabs()
    local warbandData = self:GetWarbandBank()
    if warbandData and warbandData.tabs then
        return warbandData.tabs
    end
    return nil
end

-------------------------------------------------
-- Mailbox
-------------------------------------------------

-- notLoaded: mails left on the server beyond the inbox limit at this visit
function Database:SaveMailbox(mailData, notLoaded)
    local charData = self:GetCurrentCharacter()
    if not charData then return end
    charData.mailbox = mailData
    charData.mailNotLoaded = (notLoaded and notLoaded > 0) and notLoaded or nil
    charData.lastUpdate = time()
    InvalidateItemCounts()
end

function Database:GetMailbox(fullName)
    fullName = fullName or GetPlayerFullName()
    local charData = GudaBags_DB.characters[fullName]
    if charData then
        return charData.mailbox or {}
    end
    return {}
end

function Database:GetMailNotLoadedCount(fullName)
    local charData = GudaBags_DB.characters[fullName or GetPlayerFullName()]
    return charData and charData.mailNotLoaded or 0
end

-------------------------------------------------
-- Equipment
-------------------------------------------------

function Database:ScanAndSaveEquipment()
    local charData = self:GetCurrentCharacter()
    if not charData then return end

    local equipped = {}
    for slot = 1, 19 do
        local itemID = GetInventoryItemID("player", slot)
        if itemID then
            equipped[slot] = itemID
        end
    end
    charData.equipped = equipped
    InvalidateItemCounts()
end

function Database:GetEquipment(fullName)
    fullName = fullName or GetPlayerFullName()
    local charData = GudaBags_DB.characters[fullName]
    if charData then
        return charData.equipped or {}
    end
    return {}
end

-------------------------------------------------
-- Guild Bank (TBC and later)
-------------------------------------------------

function Database:SaveGuildBank(guildName, guildBankData)
    if not GudaBags_DB then return end
    if not guildName then return end

    if not GudaBags_DB.guildBanks then
        GudaBags_DB.guildBanks = {}
    end

    GudaBags_DB.guildBanks[guildName] = guildBankData
    GudaBags_DB.guildBanks[guildName].lastUpdate = time()
    InvalidateItemCounts()
end

function Database:GetGuildBank(guildName)
    if not GudaBags_DB or not GudaBags_DB.guildBanks then return nil end
    if not guildName then return nil end

    return GudaBags_DB.guildBanks[guildName]
end

function Database:GetNormalizedGuildBank(guildName)
    local guildBankData = self:GetGuildBank(guildName)
    if not guildBankData then return nil end

    if not guildBankData.tabs then return nil end

    -- Normalize tab data (numeric keys may be stored as strings in SavedVariables)
    local normalized = {}
    for tabKey, tabData in pairs(guildBankData.tabs) do
        if type(tabData) == "table" then
            local normalizedTabIndex = tonumber(tabKey) or tabKey
            local normalizedTab = {
                tabIndex = tabData.tabIndex,
                name = tabData.name,
                icon = tabData.icon,
                numSlots = tabData.numSlots,
                freeSlots = tabData.freeSlots,
                slots = {},
            }
            if tabData.slots then
                for slotKey, slotData in pairs(tabData.slots) do
                    normalizedTab.slots[tonumber(slotKey) or slotKey] = slotData
                end
            end
            normalized[normalizedTabIndex] = normalizedTab
        end
    end

    return normalized
end

function Database:GetGuildBankTabInfo(guildName)
    local guildBankData = self:GetGuildBank(guildName)
    if guildBankData and guildBankData.tabInfo then
        return guildBankData.tabInfo
    end
    return nil
end

-- Guild banks are saved per guild and were kept forever, so a guild you left
-- stayed in the account file -- and in every tooltip's item counts -- for good.
-- Drop the ones nobody has opened in GUILD_BANK_MAX_AGE. keepGuild (the current
-- character's guild) is never dropped: its bank is viewable offline. A bank that
-- is opened again is simply saved again. Returns how many were removed.
local GUILD_BANK_MAX_AGE = 90 * 24 * 60 * 60

function Database:PruneOldGuildBanks(keepGuild)
    local banks = GudaBags_DB and GudaBags_DB.guildBanks
    if not banks then return 0 end

    local now = time()
    local removed = 0
    for guildName, data in pairs(banks) do
        if guildName ~= keepGuild and type(data) == "table" then
            local lastUpdate = tonumber(data.lastUpdate)
            if not lastUpdate then
                -- Saved before stamps existed: start its clock now rather than
                -- deleting a bank whose age we cannot know
                data.lastUpdate = now
            elseif now - lastUpdate > GUILD_BANK_MAX_AGE then
                banks[guildName] = nil
                removed = removed + 1
            end
        end
    end

    if removed > 0 then
        InvalidateItemCounts()
    end
    return removed
end

function Database:GetAllGuildBanks()
    if not GudaBags_DB or not GudaBags_DB.guildBanks then
        return {}
    end
    return GudaBags_DB.guildBanks
end

function Database:SaveMoney(copper)
    local charData = self:GetCurrentCharacter()
    if not charData then return end
    charData.money = copper
end

function Database:GetMoney(fullName)
    fullName = fullName or GetPlayerFullName()
    local charData = GudaBags_DB.characters[fullName]
    if charData then
        return charData.money or 0
    end
    return 0
end

-------------------------------------------------
-- Currencies (account-wide alt counts; MoP/Retail only)
-------------------------------------------------

-- currencies: { [currencyID] = quantity } for the current character
function Database:SaveCurrencies(currencies)
    local charData = self:GetCurrentCharacter()
    if not charData then return end
    charData.currencies = currencies
end

-- Count a currency across characters. Returns: totalCount, characterCounts
-- (array of {name, class, race, sex, quantity, isCurrent}, current char first then alpha).
-- Characters the user excluded (gold blacklist) are skipped unless includeExcluded is set.
-- The current character is always counted -- excluding yourself must never hide the
-- currency you are actually holding.
function Database:CountCurrencyAcrossCharacters(currencyID, includeExcluded)
    if not currencyID then return 0, {} end

    local currentFullName = GetPlayerFullName()
    local characterCounts = {}
    local totalCount = 0
    local blacklist = GudaBags_DB.goldBlacklist

    for fullName, charData in pairs(GudaBags_DB.characters) do
        local isCurrent = (fullName == currentFullName)
        if isCurrent or includeExcluded or not (blacklist and blacklist[fullName]) then
            local cur = charData.currencies
            -- Numeric SavedVariables keys deserialize as strings after a reload, so
            -- accept either the numeric or the string form of the currencyID.
            local qty = cur and (cur[currencyID] or cur[tostring(currencyID)]) or 0
            if qty > 0 then
                table.insert(characterCounts, {
                    fullName = fullName,
                    name = charData.name,
                    class = charData.class,
                    race = charData.race,
                    sex = charData.sex,
                    quantity = qty,
                    isCurrent = isCurrent,
                })
                totalCount = totalCount + qty
            end
        end
    end

    table.sort(characterCounts, function(a, b)
        if a.isCurrent ~= b.isCurrent then
            return a.isCurrent
        end
        return (a.name or "") < (b.name or "")
    end)

    return totalCount, characterCounts
end

function Database:GetAllCharacters(sameFactionOnly, sameRealmOnly)
    local characters = {}
    local currentFaction = UnitFactionGroup("player")
    local currentRealm = GetCharacterRealm()

    for fullName, data in pairs(GudaBags_DB.characters) do
        local factionMatch = not sameFactionOnly or data.faction == currentFaction
        local realmMatch = not sameRealmOnly or data.realm == currentRealm
        if factionMatch and realmMatch then
            table.insert(characters, {
                fullName = fullName,
                name = data.name,
                realm = data.realm,
                class = data.class,
                race = data.race,
                sex = data.sex,
                faction = data.faction,
                level = data.level,
                money = data.money or 0,
                lastUpdate = data.lastUpdate,
            })
        end
    end

    table.sort(characters, function(a, b)
        return a.name < b.name
    end)

    return characters
end

-- Same as GetAllCharacters but drops characters the user has excluded (gold blacklist).
-- Used by the character-switcher dropdowns so excluded alts are hidden everywhere.
function Database:GetVisibleCharacters(sameFactionOnly, sameRealmOnly)
    local characters = self:GetAllCharacters(sameFactionOnly, sameRealmOnly)
    if not GudaBags_DB.goldBlacklist then return characters end
    local filtered = {}
    for _, char in ipairs(characters) do
        if not GudaBags_DB.goldBlacklist[char.fullName] then
            table.insert(filtered, char)
        end
    end
    return filtered
end

function Database:GetTotalMoney(sameFactionOnly, sameRealmOnly)
    local total = 0
    local characters = self:GetAllCharacters(sameFactionOnly, sameRealmOnly)
    for _, char in ipairs(characters) do
        total = total + (char.money or 0)
    end
    return total
end

function Database:IsGoldBlacklisted(fullName)
    if not GudaBags_DB.goldBlacklist then return false end
    return GudaBags_DB.goldBlacklist[fullName] or false
end

function Database:ToggleGoldBlacklist(fullName)
    if not GudaBags_DB.goldBlacklist then
        GudaBags_DB.goldBlacklist = {}
    end
    if GudaBags_DB.goldBlacklist[fullName] then
        GudaBags_DB.goldBlacklist[fullName] = nil
    else
        GudaBags_DB.goldBlacklist[fullName] = true
    end
    InvalidateItemCounts()
end

-- Count items in a container collection (bags or bank)
local function CountItemsInContainers(containers, itemID)
    local count = 0
    if containers then
        for bagKey, bagData in pairs(containers) do
            -- Skip non-table entries (like lastUpdate timestamps or boolean flags)
            if type(bagData) == "table" and bagData.slots then
                for slotKey, slotData in pairs(bagData.slots) do
                    if slotData.itemID == itemID then
                        count = count + (slotData.count or 1)
                    end
                end
            end
        end
    end
    return count
end

-- Count items by itemID across characters (bags + bank + mail + equipped, plus the
-- account-wide warband and guild banks).
-- Characters the user excluded (gold blacklist) are skipped unless includeExcluded is set;
-- the current character is always counted, so excluding yourself can never hide the item
-- sitting in the bag you are looking at. Account-wide banks are never per-character, so
-- they are unaffected by the exclusion.
-- Returns: totalCount, characterCounts (table of {name, class, count, bagCount, bankCount, ...}), warbandCount
function Database:CountItemAcrossCharacters(itemID, includeExcluded)
    if not itemID then return 0, {}, 0 end

    -- Callers only read the returned tables. includeExcluded (/guda count) is rare
    -- and answers differently, so it always recomputes.
    if not includeExcluded then
        local cached = itemCountCache[itemID]
        if cached and (GetTime() - cached.time) < ITEM_COUNT_TTL then
            return cached.total, cached.chars, cached.warband, cached.guilds
        end
    end

    local currentFullName = GetPlayerFullName()
    local characterCounts = {}
    local totalCount = 0
    local blacklist = GudaBags_DB.goldBlacklist

    for fullName, charData in pairs(GudaBags_DB.characters) do
        local isCurrent = (fullName == currentFullName)
        if isCurrent or includeExcluded or not (blacklist and blacklist[fullName]) then
            local bagCount = CountItemsInContainers(charData.bags, itemID)

            -- On Retail, bank data is wrapped: {containers = {...}, tabs = {...}, isRetail = true}
            local bankContainers = charData.bank
            if bankContainers and bankContainers.isRetail then
                bankContainers = bankContainers.containers
            end
            local bankCount = CountItemsInContainers(bankContainers, itemID)

            local mailCount = 0
            if charData.mailbox then
                for _, row in ipairs(charData.mailbox) do
                    if row.itemID == itemID then
                        mailCount = mailCount + (row.count or 1)
                    end
                end
            end

            -- Count equipped items (live scan for current char, cached for others)
            local equippedCount = 0
            if isCurrent then
                for slot = 1, 19 do
                    if GetInventoryItemID("player", slot) == itemID then
                        equippedCount = equippedCount + 1
                    end
                end
            elseif charData.equipped then
                for _, equippedItemID in pairs(charData.equipped) do
                    if equippedItemID == itemID then
                        equippedCount = equippedCount + 1
                    end
                end
            end

            local charCount = bagCount + bankCount + mailCount + equippedCount

            if charCount > 0 then
                table.insert(characterCounts, {
                    fullName = fullName,
                    name = charData.name,
                    class = charData.class,
                    race = charData.race,
                    sex = charData.sex,
                    count = charCount,
                    bagCount = bagCount,
                    bankCount = bankCount,
                    mailCount = mailCount,
                    equippedCount = equippedCount,
                    isCurrent = isCurrent,
                })
                totalCount = totalCount + charCount
            end
        end
    end

    -- Count warband bank (account-wide, not per-character)
    local warbandCount = 0
    local warbandBank = GudaBags_DB.warbandBank
    if warbandBank then
        local warbandContainers = warbandBank.containers or warbandBank
        warbandCount = CountItemsInContainers(warbandContainers, itemID)
        totalCount = totalCount + warbandCount
    end

    -- Count guild banks (account-wide, stored per guild by name). Each guild's
    -- tabs each expose a .slots table, which CountItemsInContainers handles.
    local guildBankCounts = {}
    if GudaBags_DB.guildBanks then
        for guildName, guildBankData in pairs(GudaBags_DB.guildBanks) do
            if type(guildBankData) == "table" and guildBankData.tabs then
                local gbCount = CountItemsInContainers(guildBankData.tabs, itemID)
                if gbCount > 0 then
                    table.insert(guildBankCounts, { guildName = guildName, count = gbCount })
                    totalCount = totalCount + gbCount
                end
            end
        end
        table.sort(guildBankCounts, function(a, b) return a.guildName < b.guildName end)
    end

    table.sort(characterCounts, function(a, b)
        if a.isCurrent ~= b.isCurrent then
            return a.isCurrent
        end
        return a.name < b.name
    end)

    if not includeExcluded then
        itemCountCache[itemID] = {
            time = GetTime(), total = totalCount, chars = characterCounts,
            warband = warbandCount, guilds = guildBankCounts,
        }
    end

    return totalCount, characterCounts, warbandCount, guildBankCounts
end

-- Bank/mail/guild changes are covered by their Save* calls and the TTL.
for _, event in ipairs({"BAG_UPDATE", "PLAYER_EQUIPMENT_CHANGED"}) do
    Events:Register(event, InvalidateItemCounts, itemCountCache)
end

-------------------------------------------------
-- Tracked Items
-------------------------------------------------

function Database:GetTrackedItems()
    local charData = self:GetCurrentCharacter()
    if charData then
        return charData.trackedItems or {}
    end
    return {}
end

function Database:SetTrackedItems(items)
    local charData = self:GetCurrentCharacter()
    if charData then
        charData.trackedItems = items
    end
end

-------------------------------------------------
-- Categories
-------------------------------------------------

function Database:GetCategories()
    return GudaBags_CharDB.categories
end

function Database:SetCategories(categories)
    GudaBags_CharDB.categories = categories
end

-------------------------------------------------
-- Database API Methods
-------------------------------------------------

-- Check if the database is fully initialized
function Database:IsInitialized()
    return GudaBags_DB ~= nil and GudaBags_CharDB ~= nil
end

-- Get all character data (for slash commands)
function Database:GetAllCharacterData()
    if not GudaBags_DB or not GudaBags_DB.characters then
        return {}
    end
    return GudaBags_DB.characters
end

-- Get a global setting (from GudaBags_DB.settings)
function Database:GetGlobalSetting(key)
    if not GudaBags_DB or not GudaBags_DB.settings then
        return nil
    end
    return GudaBags_DB.settings[key]
end

-- Set a global setting
function Database:SetGlobalSetting(key, value)
    if not GudaBags_DB then return end
    if not GudaBags_DB.settings then
        GudaBags_DB.settings = {}
    end
    GudaBags_DB.settings[key] = value
end

Events:OnAddonLoaded(function()
    Database:Initialize()
end, Database)

-- Initialize character data on PLAYER_LOGIN when player name is reliable
Events:OnPlayerLogin(function()
    Database:InitializeCharacter()
    Database:ScanAndSaveEquipment()

    -- Prune stale guild banks a little after login: GetGuildInfo is often still
    -- nil at PLAYER_LOGIN, and the current guild must be known to be protected.
    -- In a guild whose name hasn't arrived yet, skip this session entirely.
    C_Timer.After(15, function()
        local guildName = GetGuildInfo and GetGuildInfo("player")
        if IsInGuild and IsInGuild() and not guildName then return end
        local removed = Database:PruneOldGuildBanks(guildName)
        if removed > 0 then
            ns:Debug("Pruned", removed, "guild bank(s) not opened in 90 days")
        end
    end)
end, Database)

-- Also fires on /reload, just before the game writes SavedVariables
Events:Register("PLAYER_LOGOUT", function()
    SaveCharCopy()
end, Database)

-- Update cached equipment when gear changes
Events:Register("PLAYER_EQUIPMENT_CHANGED", function()
    Database:ScanAndSaveEquipment()
end, Database)
