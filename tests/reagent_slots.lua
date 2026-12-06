-- Harness: free reagent bag slots in category view (UI/BagFrame/LayoutEngine.lua).
-- Reagent bag free slots are never part of Empty's count; they get their own
-- Reagent pseudo item, placed after Empty in the Empty section, wearing the
-- reagent bag's icon. Live and saved (another character's) bags count the same.

local Stubs = dofile(os.getenv("GUDABAGS_PATH") .. "/tests/stubs.lua")
local ns, LoadFile = Stubs.NewAddon()
local T = Stubs.NewChecker()

local REAGENT_BAG = 5
local REAGENT_ICON = 4549254

-- Simulated bags: [bagID] = {size = N, [slot] = itemID}
local live = {}
C_Container.GetContainerNumSlots = function(bagID) return live[bagID] and live[bagID].size or 0 end
C_Container.GetContainerItemID = function(bagID, slot) return live[bagID] and live[bagID][slot] end
C_Container.GetContainerItemInfo = function(bagID, slot)
    local id = live[bagID] and live[bagID][slot]
    return id and {itemID = id} or nil
end

LoadFile("Core/Constants.lua")
ns.GetItemInfo = function() return nil end
ns.Constants.REAGENT_BAG = REAGENT_BAG

local settings = {groupIdenticalItems = false}
ns:RegisterModule("Database", {GetSetting = function(_, key) return settings[key] end})
ns:RegisterModule("BagFrame.BagClassifier", {GetBagType = function() return "regular" end})
local emptyEnabled = true
ns:RegisterModule("CategoryManager", {
    GetCategories = function()
        return {
            order = {"Miscellaneous", "Empty"},
            definitions = {
                Miscellaneous = {name = "Miscellaneous", enabled = true, isBuiltIn = true},
                Empty = {name = "Empty", enabled = emptyEnabled, isBuiltIn = true, isEmptyCategory = true},
            },
        }
    end,
    CategorizeItem = function() return "Miscellaneous" end,
})
ns.DefaultCategories = {GetLocalizedName = function(_, _, name) return name end}

LoadFile("UI/BagFrame/LayoutEngine.lua")
local LayoutEngine = ns:GetModule("BagFrame.LayoutEngine")

local bagsToShow = {
    {bagID = 0},
    {bagID = REAGENT_BAG, isReagentBag = true},
}

-- Backpack: 4 slots, 1 used. Reagent bag: 6 slots, 2 used.
local function SetLive(reagentUsed)
    live = {
        [0] = {size = 4, [1] = 1001},
        [REAGENT_BAG] = {size = 6},
    }
    for slot = 1, reagentUsed do live[REAGENT_BAG][slot] = 2000 + slot end
end

local function Saved(reagentUsed)
    local bags = {
        [0] = {numSlots = 4, slots = {[1] = {itemID = 1001, link = "item:1001"}}},
        [REAGENT_BAG] = {numSlots = 6, slots = {}, containerTexture = REAGENT_ICON},
    }
    for slot = 1, reagentUsed do bags[REAGENT_BAG].slots[slot] = {itemID = 2000 + slot} end
    return bags
end

local function EmptySection(sections)
    for _, s in ipairs(sections) do
        if s.categoryId == "Empty" then return s end
    end
end

print("reagent_slots:")

-- Live counting ---------------------------------------------------------------
SetLive(2)
local e, eBag, eSlot, _, _, _, _, _, _, r, rBag, rSlot = LayoutEngine:CountLiveEmptySlots(bagsToShow)
T.check("live: Empty counts regular bags only (3)", e == 3)
T.check("live: Empty points at the backpack", eBag == 0 and eSlot == 2)
T.check("live: Reagent counts reagent bag free slots (4)", r == 4)
T.check("live: Reagent points at the first free reagent slot", rBag == REAGENT_BAG and rSlot == 3)

SetLive(6)
_, _, _, _, _, _, _, _, _, r, rBag = LayoutEngine:CountLiveEmptySlots(bagsToShow)
T.check("live: full reagent bag counts 0 with no slot", r == 0 and rBag == nil)

-- Collect + build, live view -------------------------------------------------
SetLive(2)
local savedForIcon = Saved(2)
local items, emptyCount, firstEmpty, sc, fs, qc, fq, reagentCount, firstReagent =
    LayoutEngine:CollectItemsForCategoryView(bagsToShow, savedForIcon, false)
T.check("collect live: reagent count 4", reagentCount == 4)
T.check("collect live: reagent icon from the saved bag", firstReagent and firstReagent.texture == REAGENT_ICON)

local sections = LayoutEngine:BuildCategorySections(items, false, emptyCount, firstEmpty, sc, fs, nil, qc, fq,
    reagentCount, firstReagent)
local empty = EmptySection(sections)
T.check("build: Empty section holds two pseudo items", empty and #empty.items == 2)
local a, b = empty.items[1], empty.items[2]
T.check("build: Empty pseudo first", a and a.itemData.isEmptySlots and not a.itemData.isReagentSlots
    and a.itemData.emptyCount == 3)
T.check("build: Reagent pseudo second", b and b.itemData.isEmptySlots and b.itemData.isReagentSlots
    and b.itemData.emptyCount == 4 and b.itemData.texture == REAGENT_ICON)

-- The section sorter must keep Reagent after Empty, whatever order it gets them in
-- and whatever the pseudo items are named (pseudoOrder, not the English names)
local reversed = {empty.items[2], empty.items[1]}
reversed[1].itemData.name, reversed[2].itemData.name = "A", "Z"
LayoutEngine:SortCategoryItems(reversed, false)
T.check("sort: Reagent stays after Empty", reversed[1].itemData.isReagentSlots ~= true
    and reversed[2].itemData.isReagentSlots == true)

-- In-place update: count, slot and (Reagent) icon follow without a rebuild
local painted = {}
SetItemButtonCount = function(btn, n) painted.count = n end
SetItemButtonTexture = function(btn, tex) painted.texture = tex end
local button = {itemData = {texture = REAGENT_ICON, emptyCount = 4, count = 4},
    wrapper = {SetID = function() end}, SetID = function() end}
LayoutEngine:UpdatePseudoButton(button, 3, REAGENT_BAG, 4, 12345)
T.check("update: count and icon follow a same-size bag swap",
    painted.count == 3 and painted.texture == 12345 and button.itemData.texture == 12345)
painted.texture = nil
LayoutEngine:UpdatePseudoButton(button, 3, REAGENT_BAG, 4, 12345)
T.check("update: unchanged icon is not repainted", painted.texture == nil)
LayoutEngine:UpdatePseudoButton(button, 2, REAGENT_BAG, 5)
T.check("update: no icon given leaves it alone", button.itemData.texture == 12345)

-- Full reagent bag: no Reagent pseudo
SetLive(6)
items, emptyCount, firstEmpty, sc, fs, qc, fq, reagentCount, firstReagent =
    LayoutEngine:CollectItemsForCategoryView(bagsToShow, Saved(6), false)
sections = LayoutEngine:BuildCategorySections(items, false, emptyCount, firstEmpty, sc, fs, nil, qc, fq,
    reagentCount, firstReagent)
empty = EmptySection(sections)
T.check("build: full reagent bag shows no Reagent pseudo", empty and #empty.items == 1
    and not empty.items[1].itemData.isReagentSlots)

-- No reagent bag in the view (other flavors): nothing changes
items, emptyCount, firstEmpty, sc, fs, qc, fq, reagentCount, firstReagent =
    LayoutEngine:CollectItemsForCategoryView({{bagID = 0}}, Saved(0), false)
T.check("no reagent bag: count 0", reagentCount == 0 and firstReagent == nil)

-- Bank caller passes no reagent arguments: no Reagent pseudo
sections = LayoutEngine:BuildCategorySections(items, false, emptyCount, firstEmpty, sc, fs, true, qc, fq)
empty = EmptySection(sections)
T.check("bank call shape: no Reagent pseudo", empty and #empty.items == 1)

-- Empty category disabled: no section, no Reagent pseudo either
emptyEnabled = false
SetLive(2)
items, emptyCount, firstEmpty, sc, fs, qc, fq, reagentCount, firstReagent =
    LayoutEngine:CollectItemsForCategoryView(bagsToShow, Saved(2), false)
sections = LayoutEngine:BuildCategorySections(items, false, emptyCount, firstEmpty, sc, fs, nil, qc, fq,
    reagentCount, firstReagent)
T.check("Empty disabled: no Empty section", EmptySection(sections) == nil)
emptyEnabled = true

-- Saved (another character's) bags --------------------------------------------
live = {}  -- live API must not be consulted
items, emptyCount, firstEmpty, sc, fs, qc, fq, reagentCount, firstReagent =
    LayoutEngine:CollectItemsForCategoryView(bagsToShow, Saved(1), true)
T.check("saved: Empty count 3", emptyCount == 3)
T.check("saved: Reagent count 5", reagentCount == 5)
T.check("saved: Reagent first slot 2 with icon", firstReagent and firstReagent.bagID == REAGENT_BAG
    and firstReagent.slot == 2 and firstReagent.texture == REAGENT_ICON)

-- Footer counts (Data/BagScanner.lua) ------------------------------------------
-- The reagent bag is found by its slot, whatever family the client reports for it,
-- and stays out of the regular count.
-- Bag 2 is a herb bag (profession: regular, as Empty counts it); bag 3 a soul bag.
local scans = {
    [0] = {numSlots = 16, freeSlots = 4, slots = {}},
    [1] = {numSlots = 10, freeSlots = 10, slots = {}},
    [2] = {numSlots = 20, freeSlots = 5, slots = {}},
    [3] = {numSlots = 24, freeSlots = 20, slots = {}},
    [REAGENT_BAG] = {numSlots = 36, freeSlots = 30, slots = {}},
}
local bagTypes = {[2] = "herb", [3] = "soul", [REAGENT_BAG] = "reagent"}
ns:GetModule("BagFrame.BagClassifier").GetBagType = function(_, bagID) return bagTypes[bagID] or "regular" end
ns:RegisterModule("ItemScanner", {ScanContainer = function(_, bagID) return scans[bagID] end})
ns:RegisterModule("Events", setmetatable({}, {__index = function() return function() end end}))
ns.Constants.BAG_IDS = {0, 1, 2, 3, REAGENT_BAG}
ns.Constants.KEYRING_BAG_ID = nil
local realIsPlayerBagID = ns.Constants.IsPlayerBagID
ns.Constants.IsPlayerBagID = function(bagID) return (bagID >= 0 and bagID <= 3) or bagID == REAGENT_BAG end
ns.L = setmetatable({BAG_NAME_REAGENT_BAG = "Reagent Bag"}, {__index = function(_, k) return k end})
LoadFile("Data/BagScanner.lua")
local BagScanner = ns:GetModule("BagScanner")
BagScanner:ScanAllBags()
local regularTotal, regularFree, specialBags = BagScanner:GetDetailedSlotCounts()
T.check("footer: regular count has backpack, bag and herb bag, not soul or reagent (46 slots, 19 free)",
    regularTotal == 46 and regularFree == 19)
T.check("footer: profession bag gets no tooltip line of its own", specialBags["Herb Bag"] == nil
    and specialBags.herb == nil)
T.check("footer: soul bag keeps its tooltip line 4/24", specialBags["Soul Bag"]
    and specialBags["Soul Bag"].total == 24 and specialBags["Soul Bag"].free == 20)
local reagent = specialBags.reagent
T.check("footer: reagent bag has its own tooltip entry 6/36",
    reagent and reagent.total == 36 and reagent.free == 30)
T.check("footer: reagent entry carries the localized label", reagent and reagent.name == "Reagent Bag")
ns.Constants.IsPlayerBagID = realIsPlayerBagID

T.finish("reagent_slots: all checks passed")
