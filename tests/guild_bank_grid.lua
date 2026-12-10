-- Harness: the guild bank "Blizzard layout" grid. Blizzard draws a tab as 14 columns
-- by 7 rows and fills DOWN each column first, so slot 2 sits under slot 1 and slot 8
-- starts the second column. A wrong mapping would quietly put every item in the
-- wrong spot, undoing how a guild organised its tabs.

local Stubs = dofile(os.getenv("GUDABAGS_PATH") .. "/tests/stubs.lua")
local ns, LoadFile = Stubs.NewAddon()
LoadFile("Core/Constants.lua")

local C = ns.Constants
local T = Stubs.NewChecker()

local function at(slot)
    local col, row = C.GuildBankSlotToGrid(slot)
    return col .. "," .. row
end

print("Slot to grid (column,row, 0-based):")
T.check("slot 1 is top-left", at(1) == "0,0")
T.check("slot 2 is under slot 1", at(2) == "0,1")
T.check("slot 7 is bottom of the first column", at(7) == "0,6")
T.check("slot 8 starts the second column", at(8) == "1,0")
T.check("slot 14 is bottom of the second column", at(14) == "1,6")
T.check("slot 15 starts the second group", at(15) == "2,0")
T.check("slot 98 is bottom-right", at(98) == "13,6")

print("Round trip:")
local seen, ok = {}, true
for col = 0, C.GUILD_BANK_GRID_COLUMNS - 1 do
    for row = 0, C.GUILD_BANK_GRID_ROWS - 1 do
        local slot = C.GuildBankGridToSlot(col, row)
        local c2, r2 = C.GuildBankSlotToGrid(slot)
        if seen[slot] or c2 ~= col or r2 ~= row then ok = false end
        seen[slot] = true
    end
end
T.check("every cell maps to its own slot and back", ok)
local count = 0
for slot in pairs(seen) do
    if slot >= 1 and slot <= C.GUILD_BANK_SLOTS_PER_TAB then count = count + 1 end
end
T.check("the grid covers exactly slots 1-98", count == C.GUILD_BANK_SLOTS_PER_TAB)
T.check("default is on", C.DEFAULTS.guildBankBlizzardLayout == true)

T.finish("guild bank slots map to Blizzard's grid")
