local addonName, ns = ...

local EquipmentSets = {}
ns:RegisterModule("EquipmentSets", EquipmentSets)

local Events = ns:GetModule("Events")

-- Lookup table: itemID -> { setName1 = true, setName2 = true, ... }
local itemSets = {}

-- Track which sources are available
local hasItemRack = false
local hasOutfitter = false
local hasBlizzardSets = false

-------------------------------------------------
-- Rebuild helpers
-------------------------------------------------

-- Equip locations that can never be part of an equipment set: bags (Blackmaw Pouch)
-- and quivers sit in bag slots, the rest aren't equippable at all.
local NOT_A_GEAR_SLOT = {
    [""] = true,
    INVTYPE_NON_EQUIP = true,
    INVTYPE_NON_EQUIP_IGNORE = true,
    INVTYPE_BAG = true,
    INVTYPE_QUIVER = true,
}

-- A set source can hand back an item that isn't gear: WoW Forever resolves a set
-- from where its pieces were last seen, so right after set pieces move between
-- bank and bags the reported list can briefly name whatever now sits in one of
-- those spots (Dark Iron Residue, runecloth, a quest item). Such an item must
-- never be treated as a set item. An item the client doesn't know yet (no info)
-- is kept, so a real set piece is never dropped.
local function CanBeSetItem(itemID)
    local _, _, _, equipLoc = ns.GetItemInfoInstant(itemID)
    return equipLoc == nil or not NOT_A_GEAR_SLOT[equipLoc]
end

local function AddItem(itemID, setName)
    if not itemID or itemID <= 0 or not CanBeSetItem(itemID) then return end
    if not itemSets[itemID] then
        itemSets[itemID] = {}
    end
    itemSets[itemID][setName] = true
end

-------------------------------------------------
-- ItemRack (Classic Era / TBC)
-------------------------------------------------

local function ScanItemRack()
    if not ItemRackUser or not ItemRackUser.Sets then return end

    for setName, details in pairs(ItemRackUser.Sets) do
        -- Skip internal sets (prefixed with ~)
        if not setName:find("^~") and details.equip then
            for _, itemRef in pairs(details.equip) do
                -- ItemRack stores items as "itemID:enchant:gem1:gem2:..." strings
                -- or as numbers depending on version
                local itemID
                if type(itemRef) == "number" then
                    itemID = itemRef
                elseif type(itemRef) == "string" then
                    itemID = tonumber(itemRef:match("^(%d+)"))
                end
                AddItem(itemID, setName)
            end
        end
    end
end

-------------------------------------------------
-- Outfitter
-------------------------------------------------

local function ScanOutfitter()
    if not Outfitter_GetCategoryOrder or not Outfitter_GetOutfitsByCategoryID then return end

    local categories = Outfitter_GetCategoryOrder()
    if not categories then return end

    -- Outfitter builds its "Normal" outfit by itself from whatever the character
    -- wears on first login, so a brand-new character's starter clothes (or a main's
    -- gear from the day Outfitter was installed) would read as a set and be
    -- protected. Not a set the player made: skipped. Matched by Outfitter's own
    -- localized name, so a player who renames it has made it theirs.
    local autoOutfitName = Outfitter and Outfitter.cNormalOutfit

    for _, catID in ipairs(categories) do
        local outfits = Outfitter_GetOutfitsByCategoryID(catID)
        if outfits then
            for _, outfit in ipairs(outfits) do
                local name = outfit.GetName and outfit:GetName() or outfit.Name or "Outfit"
                local items = name ~= autoOutfitName and outfit.GetItems and outfit:GetItems()
                if items then
                    for _, item in pairs(items) do
                        if item and item.Code then
                            AddItem(tonumber(item.Code), name)
                        end
                    end
                end
            end
        end
    end
end

-------------------------------------------------
-- Blizzard Equipment Manager (Retail / Wrath+)
-------------------------------------------------

local function ScanBlizzardSets()
    if not C_EquipmentSet then return end

    local setIDs = C_EquipmentSet.GetEquipmentSetIDs()
    if not setIDs then return end

    for _, setID in ipairs(setIDs) do
        local name = C_EquipmentSet.GetEquipmentSetInfo(setID)
        if name then
            local itemIDs = C_EquipmentSet.GetItemIDs(setID)
            if itemIDs then
                for _, itemID in pairs(itemIDs) do
                    AddItem(itemID, name)  -- skips -1 (empty slot) and non-gear
                end
            end
        end
    end
end

-------------------------------------------------
-- Full rebuild from all sources
-------------------------------------------------

-- The player's per-item set exceptions (Database setProtectionExceptions) are never
-- pruned here: a rebuild can see a partial list (a source still loading at login,
-- Forever's report while set pieces move), and pruning against it silently re-locked
-- items. An exception only matters while its item is in a set, so a leftover is harmless.
local function RebuildAll()
    wipe(itemSets)

    if hasItemRack then
        ScanItemRack()
    end
    if hasOutfitter then
        ScanOutfitter()
    end
    if hasBlizzardSets then
        ScanBlizzardSets()
    end

    -- Sync persisted equipment set categories and invalidate caches
    local CategoryManager = ns:GetModule("CategoryManager")
    if CategoryManager then
        CategoryManager:SyncEquipmentSetCategories()
        CategoryManager:ClearCategoryCache()
        CategoryManager:InvalidatePriorityCache()
    end
    Events:Fire("CATEGORIES_UPDATED")
end

-------------------------------------------------
-- Public API
-------------------------------------------------

function EquipmentSets:IsInSet(itemID)
    if not itemID then return false end
    return itemSets[itemID] ~= nil
end

function EquipmentSets:IsInNamedSet(itemID, setName)
    local sets = itemID and itemSets[itemID]
    return sets ~= nil and sets[setName] == true
end

-- The set an item is filed under when it belongs to several: the alphabetically
-- first name, so the choice is stable. Builds no table (runs on every item draw).
function EquipmentSets:GetPrimarySetName(itemID)
    local sets = itemID and itemSets[itemID]
    if not sets then return nil end
    local first
    for name in pairs(sets) do
        if not first or name < first then first = name end
    end
    return first
end

function EquipmentSets:GetAllSetNames()
    local names = {}
    local seen = {}
    for _, sets in pairs(itemSets) do
        for name in pairs(sets) do
            if not seen[name] then
                seen[name] = true
                names[#names + 1] = name
            end
        end
    end
    table.sort(names)
    return names
end

-------------------------------------------------
-- Source initialization
-------------------------------------------------

local function InitOutfitter()
    if hasOutfitter then return end
    hasOutfitter = true

    RebuildAll()

    -- Listen for Outfitter's own change events
    if Outfitter_RegisterOutfitEvent then
        Outfitter_RegisterOutfitEvent("ADD_OUTFIT", RebuildAll)
        Outfitter_RegisterOutfitEvent("DELETE_OUTFIT", RebuildAll)
        Outfitter_RegisterOutfitEvent("EDIT_OUTFIT", RebuildAll)
        Outfitter_RegisterOutfitEvent("DID_RENAME_OUTFIT", RebuildAll)
    end
end

local function InitItemRack()
    if hasItemRack then return end
    hasItemRack = true

    RebuildAll()
end

-------------------------------------------------
-- Event registration
-------------------------------------------------

-- Blizzard Equipment Manager (available immediately if API exists)
if C_EquipmentSet and C_EquipmentSet.GetEquipmentSetIDs then
    hasBlizzardSets = true

    Events:Register("EQUIPMENT_SETS_CHANGED", function()
        RebuildAll()
    end, EquipmentSets)
end

-- Listen for addon loads (ItemRack, Outfitter may load after us)
Events:Register("ADDON_LOADED", function(event, loadedAddon)
    if loadedAddon == "ItemRack" then
        InitItemRack()
    elseif loadedAddon == "Outfitter" then
        -- Outfitter may not be fully initialized at ADDON_LOADED
        -- Must wait for OUTFITTER_INIT event before scanning
        if Outfitter_IsInitialized and Outfitter_IsInitialized() then
            InitOutfitter()
        elseif Outfitter_RegisterOutfitEvent then
            Outfitter_RegisterOutfitEvent("OUTFITTER_INIT", InitOutfitter)
        else
            InitOutfitter()
        end
    end
end, EquipmentSets)

-- On login, check if addons loaded before us (missed their ADDON_LOADED).
-- ns.IsAddOnLoaded (Compatibility/API.lua) is the global or, on clients without
-- it (Forever), C_AddOns.IsAddOnLoaded; nil only if neither exists.
local function IsLoaded(name)
    return ns.IsAddOnLoaded ~= nil and ns.IsAddOnLoaded(name) or false
end

Events:OnPlayerLogin(function()
    if IsLoaded("ItemRack") and not hasItemRack then
        InitItemRack()
    end

    if IsLoaded("Outfitter") and not hasOutfitter then
        if Outfitter_IsInitialized and Outfitter_IsInitialized() then
            InitOutfitter()
        elseif Outfitter_RegisterOutfitEvent then
            Outfitter_RegisterOutfitEvent("OUTFITTER_INIT", InitOutfitter)
        else
            InitOutfitter()
        end
    end

    if hasBlizzardSets then
        RebuildAll()
    end
end, EquipmentSets)

-- Sync equipment set categories when the setting is toggled
Events:Register("SETTING_CHANGED", function(event, key, value)
    if key == "showEquipSetCategories" then
        local CategoryManager = ns:GetModule("CategoryManager")
        if CategoryManager then
            CategoryManager:SyncEquipmentSetCategories()
            CategoryManager:ClearCategoryCache()
            CategoryManager:InvalidatePriorityCache()
        end
        Events:Fire("CATEGORIES_UPDATED")
    end
end, EquipmentSets)

Events:Register("PROFILE_LOADED", function()
    local CategoryManager = ns:GetModule("CategoryManager")
    if CategoryManager then
        CategoryManager:SyncEquipmentSetCategories()
    end
end, EquipmentSets)
