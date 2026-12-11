-- Harness: the guild bank "Blizzard layout" grid. Blizzard draws a tab as 14 columns
-- by 7 rows and fills DOWN each column first, so slot 2 sits under slot 1 and slot 8
-- starts the second column. A wrong mapping would quietly put every item in the
-- wrong spot, undoing how a guild organised its tabs.

local Stubs = dofile(os.getenv("GUDABAGS_PATH") .. "/tests/stubs.lua")
local ns, LoadFile = Stubs.NewAddon()
LoadFile("Core/Constants.lua")

local C = ns.Constants
local T = Stubs.NewChecker()
local slotAt = C.GuildBankGridToSlot

print("Grid cell (column,row, 0-based) to slot:")
T.check("top-left is slot 1", slotAt(0, 0) == 1)
T.check("under slot 1 is slot 2", slotAt(0, 1) == 2)
T.check("bottom of the first column is slot 7", slotAt(0, 6) == 7)
T.check("top of the second column is slot 8", slotAt(1, 0) == 8)
T.check("bottom of the second column is slot 14", slotAt(1, 6) == 14)
T.check("the second group starts at slot 15", slotAt(2, 0) == 15)
T.check("bottom-right is slot 98", slotAt(13, 6) == 98)

print("Whole grid:")
local seen, count, inRange = {}, 0, true
for col = 0, C.GUILD_BANK_GRID_COLUMNS - 1 do
    for row = 0, C.GUILD_BANK_GRID_ROWS - 1 do
        local slot = slotAt(col, row)
        if slot < 1 or slot > C.GUILD_BANK_SLOTS_PER_TAB then inRange = false end
        if not seen[slot] then count = count + 1 end
        seen[slot] = true
    end
end
T.check("every cell is a slot from 1 to 98", inRange)
T.check("no two cells share a slot, all 98 are used", count == C.GUILD_BANK_SLOTS_PER_TAB)
T.check("default is on", C.DEFAULTS.guildBankBlizzardLayout == true)

T.finish("guild bank slots map to Blizzard's grid")
