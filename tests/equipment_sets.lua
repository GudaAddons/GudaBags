-- Harness: equipment set lookups (Data/EquipmentSets.lua) and the one shared
-- protection check (Database:IsItemProtected). Set membership is by itemID, so an
-- item that is in no set (runecloth, a quest item) must never read as protected,
-- and an item the player unlocked must read as unprotected everywhere.

local Stubs = dofile(os.getenv("GUDABAGS_PATH") .. "/tests/stubs.lua")
local ns, LoadFile = Stubs.NewAddon()
local T = Stubs.NewChecker()

function wipe(t) for k in pairs(t) do t[k] = nil end return t end

local handlers, loginFns = {}, {}
ns:RegisterModule("Events", {
    Register = function(_, event, fn) handlers[event] = fn end,
    OnPlayerLogin = function(_, fn) loginFns[#loginFns + 1] = fn end,
    Fire = function() end,
})

-- Two Blizzard sets: "Tank" and "Healer" share item 100.
local sets = {}
C_EquipmentSet = {
    GetEquipmentSetIDs = function() local ids = {} for id in pairs(sets) do ids[#ids + 1] = id end return ids end,
    GetEquipmentSetInfo = function(id) return sets[id] and sets[id].name end,
    GetItemIDs = function(id) return sets[id] and sets[id].items end,
}
ns.IsAddOnLoaded = function() return false end

-- Equip location per itemID, as the client's instant lookup reports it
local EQUIP_LOC = {
    [100] = "INVTYPE_CHEST", [101] = "INVTYPE_HEAD", [102] = "INVTYPE_FINGER",
    [14047] = "",                    -- Runecloth
    [18945] = "",                    -- Dark Iron Residue
    [200] = "INVTYPE_BAG",           -- a pouch
}
ns.GetItemInfoInstant = function(id)
    if not EQUIP_LOC[id] then return nil end
    return id, "t", "s", EQUIP_LOC[id]
end

-- Database with only what IsItemProtected reads. Rebuilds must never touch the
-- player's set exceptions, so nothing here can delete one.
local settings = {autoLockSetItems = true}
local locked, exceptions = {}, {}
local Database = {
    GetSetting = function(_, key) return settings[key] end,
    IsItemLocked = function(_, id) return locked[id] or false end,
    IsSetProtectionException = function(_, id) return exceptions[id] or false end,
}
ns:RegisterModule("Database", Database)

-- Database:IsItemProtected is copied from the real file, so the test runs the shipped code
local src = io.open(os.getenv("GUDABAGS_PATH") .. "/Core/Database.lua"):read("*a")
local body = src:match("(function Database:IsItemProtected.-\nend)")
T.check("Database:IsItemProtected found", body ~= nil)
load("local ns, Database = ...\n" .. body)(ns, Database)

LoadFile("Data/EquipmentSets.lua")
local EquipmentSets = ns:GetModule("EquipmentSets")

print("Rebuilds keep the player's set unlocks:")
exceptions[100] = true
for _, fn in ipairs(loginFns) do fn() end
T.check("a login rebuild with no set data keeps them", exceptions[100] == true)
-- Forever mid-move: the set briefly reported without the unlocked piece
sets[1] = {name = "Tank", items = {101}}
handlers.EQUIPMENT_SETS_CHANGED()
T.check("a rebuild missing the unlocked piece keeps them", exceptions[100] == true)

-- Healer's list also names what Forever can report right after a bank move: a
-- non-gear item and a bag in a set piece's old spot, plus -1 for an empty slot.
sets[1] = {name = "Tank", items = {100, 101}}
sets[2] = {name = "Healer", items = {100, 102, 18945, 200, -1, 999}}
handlers.EQUIPMENT_SETS_CHANGED()

print("Non-gear in a set list:")
T.check("Dark Iron Residue is not a set item", not EquipmentSets:IsInSet(18945))
T.check("a bag is not a set item", not EquipmentSets:IsInSet(200))
T.check("-1 (empty slot) is not a set item", not EquipmentSets:IsInSet(-1))
T.check("an item the client doesn't know yet is kept", EquipmentSets:IsInSet(999))

print("Set lookups:")
T.check("set item is in a set", EquipmentSets:IsInSet(101))
T.check("runecloth (not in a set) is not", not EquipmentSets:IsInSet(14047))
T.check("item in its named set", EquipmentSets:IsInNamedSet(100, "Healer"))
T.check("item not in another set", not EquipmentSets:IsInNamedSet(101, "Healer"))
T.check("unknown item in no named set", not EquipmentSets:IsInNamedSet(14047, "Tank"))
T.check("shared item files under the alphabetically first set", EquipmentSets:GetPrimarySetName(100) == "Healer")
T.check("no primary set for a non-set item", EquipmentSets:GetPrimarySetName(14047) == nil)

print("Protection:")
exceptions = {}
T.check("set item is protected", Database:IsItemProtected(101))
T.check("runecloth is not protected", not Database:IsItemProtected(14047))
exceptions[101] = true
T.check("an unlocked set item is not protected", not Database:IsItemProtected(101))
locked[14047] = true
T.check("a manually locked item is protected", Database:IsItemProtected(14047))
settings.autoLockSetItems = false
T.check("set protection off: set item not protected", not Database:IsItemProtected(102))
T.check("set protection off: manual lock still counts", Database:IsItemProtected(14047))
T.check("nil itemID is not protected", not Database:IsItemProtected(nil))

-- Outfitter makes "Normal" by itself from a new character's starter clothes on
-- first login. Only outfits the player made count as sets.
print("Outfitter:")
EQUIP_LOC[300] = "INVTYPE_CHEST"   -- starter shirt, only in the auto "Normal"
EQUIP_LOC[301] = "INVTYPE_HEAD"    -- raid helm, in the player's own outfit
EQUIP_LOC[302] = "INVTYPE_LEGS"    -- in both
local function Outfit(name, codes)
    local items = {}
    for i, code in ipairs(codes) do items[i] = {Code = code} end
    return {GetName = function() return name end, GetItems = function() return items end}
end
local outfitterOutfits = {Outfit("Normal", {300, 302}), Outfit("Raid", {301, 302})}
Outfitter = {cNormalOutfit = "Normal"}
Outfitter_IsInitialized = function() return true end
Outfitter_RegisterOutfitEvent = function() end
Outfitter_GetCategoryOrder = function() return {"Complete"} end
Outfitter_GetOutfitsByCategoryID = function() return outfitterOutfits end
handlers.ADDON_LOADED("ADDON_LOADED", "Outfitter")
T.check("item only in Outfitter's auto Normal is not a set item", not EquipmentSets:IsInSet(300))
T.check("item in the player's own outfit is a set item", EquipmentSets:IsInNamedSet(301, "Raid"))
T.check("item in both files under the player's outfit only", EquipmentSets:IsInSet(302)
    and not EquipmentSets:IsInNamedSet(302, "Normal"))
T.check("no Normal category name", (function()
    for _, n in ipairs(EquipmentSets:GetAllSetNames()) do if n == "Normal" then return false end end
    return true
end)())
-- Renamed, the outfit is the player's own
outfitterOutfits[1] = Outfit("Leveling", {300, 302})
handlers.EQUIPMENT_SETS_CHANGED()
T.check("a renamed Normal counts as the player's set", EquipmentSets:IsInNamedSet(300, "Leveling"))

T.finish("equipment set lookups and protection")
