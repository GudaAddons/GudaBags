local addonName, ns = ...

local ItemScanner = {}
ns:RegisterModule("ItemScanner", ItemScanner)

local Constants = ns.Constants

-- Numeric item classes: itemType/itemSubType from GetItemInfo are localized
local ITEM_CLASS = Constants.ITEM_CLASS

-- WoW: Forever has no global GetItemInfo -- it lives only in C_Item there.
-- Compatibility/API.lua resolves whichever this client has; cached as a local
-- because ScanSlot runs per slot.
local GetItemInfo = ns.GetItemInfo

-- Get inventory slot for bank bag (same logic as BankFooter for API consistency)
local function GetBankBagInvSlot(bankBagIndex)
    if ContainerIDToInventoryID then
        return ContainerIDToInventoryID(bankBagIndex + 4)
    elseif C_Container and C_Container.ContainerIDToInventoryID then
        return C_Container.ContainerIDToInventoryID(bankBagIndex + 4)
    else
        return BankButtonIDToInvSlotID(bankBagIndex)
    end
end

local scanningTooltip = CreateFrame("GameTooltip", "GudaBagsScanningTooltip", nil, "GameTooltipTemplate")
scanningTooltip:SetOwner(WorldFrame, "ANCHOR_NONE")

local durabilityPattern
if DURABILITY_TEMPLATE then
    durabilityPattern = string.gsub(DURABILITY_TEMPLATE, "%%[^%s]+", "(.+)")
end

-- Blizzard's placeholder shown (in red) while an item's data round-trips from
-- the server. A live SetBagItem can render this for many/all slots right after
-- a cache wipe + bulk re-scan; without this guard the red text falsely marks
-- every item unusable. Cached so we can compare it cheaply per tooltip line.
local RETRIEVING_ITEM_INFO = RETRIEVING_ITEM_INFO

-- Tooltip labels taken from Blizzard's globals, which the client already
-- returns in the player's language. Lowercased once here rather than per
-- tooltip line. Each keeps its English literal as a fallback so a missing or
-- renamed global degrades to the previous behaviour instead of breaking.
local function LowerGlobal(value)
    if type(value) == "string" and value ~= "" then
        return value:lower()
    end
    return nil
end

local TT_USE = LowerGlobal(ITEM_SPELL_TRIGGER_ONUSE)             -- "Use:"
local TT_EQUIP = LowerGlobal(ITEM_SPELL_TRIGGER_ONEQUIP)         -- "Equip:"
local TT_UNIQUE = LowerGlobal(ITEM_UNIQUE)                       -- "Unique"
local TT_UNIQUE_EQUIPPED = LowerGlobal(ITEM_UNIQUE_EQUIPPABLE)   -- "Unique-Equipped"
local TT_SELL_PRICE = LowerGlobal(SELL_PRICE)                    -- "Sell Price"
local TT_CRAFTING_REAGENT = LowerGlobal(PROFESSIONS_CRAFTING_REAGENT
    or ITEM_CRAFTING_REAGENT)                                    -- "Crafting Reagent"

-- "Duration: 15 minutes" — derive just the label from whichever duration
-- global this client defines. Kept in its original case so it can be matched
-- against the raw tooltip line without allocating a lowercased copy.
local TT_DURATION = "Duration:"
do
    local template = ITEM_DURATION_DAYS or ITEM_DURATION_HOURS
        or ITEM_DURATION_MIN or ITEM_DURATION_SEC
    local label = type(template) == "string" and template:match("^(.-:)")
    if label then
        TT_DURATION = label
    end
end

-- Plain (non-pattern) substring tests. Both use find(..., 1, true), which
-- allocates nothing — these run per tooltip line, per item.
local function HasLabel(text, localized, english)
    if localized and text:find(localized, 1, true) then
        return true
    end
    return text:find(english, 1, true) ~= nil
end

-- Same, but the label must start the line
local function StartsWithLabel(text, localized, english)
    if localized and text:find(localized, 1, true) == 1 then
        return true
    end
    return text:find(english, 1, true) == 1
end

-- Tooltip result caching to avoid repeated expensive scans
-- Cache by itemLink since the same item has the same properties
local tooltipCache = {}

local function GetCacheKey(itemLink, itemID)
    -- Use itemLink if available (more specific), otherwise itemID
    return itemLink or (itemID and tostring(itemID)) or nil
end

local function GetCachedTooltipResult(cacheKey)
    if cacheKey and tooltipCache[cacheKey] then
        return tooltipCache[cacheKey]
    end
    return nil
end

local function SetCachedTooltipResult(cacheKey, result)
    if not cacheKey then return end
    -- Just cache the result - no size limit needed for typical bag sizes
    -- A full bag scan is ~200 items max, well under memory concerns
    tooltipCache[cacheKey] = result
end

-- itemIDs a scan met before their data had loaded. GET_ITEM_INFO_RECEIVED fires
-- for every item the client resolves (auction house, quest log, other addons), so
-- the handler below only does work for these.
local pendingItemIDs = {}

-- Clear tooltip cache (call when player stats change that could affect usability)
function ItemScanner:ClearTooltipCache()
    tooltipCache = {}
end

-- Only Blizzard's own restriction red counts. A loose "reddish" test also
-- caught colors other addons pick for their own lines (gear scores, ratings),
-- which say nothing about whether this character can use the item.
local RED_R, RED_G, RED_B = 1, 0.125, 0.125
if RED_FONT_COLOR and RED_FONT_COLOR.r then
    RED_R, RED_G, RED_B = RED_FONT_COLOR.r, RED_FONT_COLOR.g, RED_FONT_COLOR.b
end
local RED_TOLERANCE = 0.05
local math_abs = math.abs

local function IsRedColor(r, g, b)
    if not r or not g or not b then return false end
    return math_abs(r - RED_R) < RED_TOLERANCE
        and math_abs(g - RED_G) < RED_TOLERANCE
        and math_abs(b - RED_B) < RED_TOLERANCE
end

-- Raw tooltip data (Retail, Forever). Unlike a rendered tooltip it never holds
-- lines other addons append through tooltip post-calls. Clients without it
-- (Classic Era, TBC, MoP) fall back to the private scanning tooltip.
local C_TooltipInfo_GetBagItem = C_TooltipInfo and C_TooltipInfo.GetBagItem
local LINE_TYPE = Enum and Enum.TooltipDataLineType
local LINE_BLANK = LINE_TYPE and LINE_TYPE.Blank
local LINE_NESTED = LINE_TYPE and LINE_TYPE.NestedBlock
local LINE_LEARN = LINE_TYPE and LINE_TYPE.ItemSpellTriggerLearn

-- A recipe's tooltip carries a full copy of the item it teaches, after a blank
-- line (or a nested block in raw data). That copy's own "Requires" lines are red
-- whenever the crafted item is beyond the character, though the recipe itself
-- is learnable, so they are skipped. In a rendered tooltip the copy runs to the
-- end. Raw data (Forever) puts the recipe's own lines after it, starting with
-- its "Use: Teaches you how to craft ..." line (ItemSpellTriggerLearn), and
-- the recipe's "Requires <profession>" follows: reading resumes there.
local function IsSectionBreak(text, lineType)
    if lineType ~= nil and (lineType == LINE_BLANK or lineType == LINE_NESTED) then
        return true
    end
    return not text or text:find("%S") == nil
end

-- Resolved once per line index instead of concatenating the global name per
-- line per item.
local leftLines, rightLines = {}, {}
local function GetScanLine(i)
    local left = leftLines[i]
    if not left then
        left = _G["GudaBagsScanningTooltipTextLeft" .. i]
        leftLines[i] = left
    end
    local right = rightLines[i]
    if not right then
        right = _G["GudaBagsScanningTooltipTextRight" .. i]
        rightLines[i] = right
    end
    return left, right
end

-- Check for green color (special effects text)
local function IsGreenColor(r, g, b)
    if not r or not g or not b then return false end
    local threshold = Constants.COLOR_THRESHOLDS.GREEN
    return g > threshold.min_g and r < threshold.max_r and b < threshold.max_b
end

-- Check for yellow/gold color (flavor text, special properties)
local function IsYellowColor(r, g, b)
    if not r or not g or not b then return false end
    local threshold = Constants.COLOR_THRESHOLDS.YELLOW
    return r > threshold.min_r and g > threshold.min_g and b < threshold.max_b
end

-- Set when an in-combat scan saw red text it did not trust (see below). The
-- PLAYER_REGEN_ENABLED handler re-resolves usability once combat ends.
local combatRedDeferred = false

-- Per-scan state. A scan runs synchronously from start to finish, so these
-- module-level slots replace a state table per item (no allocation).
local scanUsable, scanQuestItem, scanQuestStarter
local scanSpecial, scanDuration, scanOpenable
local scanIsRecipe, scanPastRecipe, scanCraftedDone, scanQuestIgnored, scanNeedSpecial
-- Diagnostic sink, set only by ItemScanner:ExplainUsability. Receives every
-- red line with what the scan made of it, so the debug output and the verdict
-- can't drift.
local scanReport

local function CheckRedText(i, text, r, g, b)
    if not text or not r or not g or not b then return end
    if not IsRedColor(r, g, b) then
        -- Diagnostic only: a reddish line in a color other than Blizzard's
        -- (typically another addon's) is shown as ignored, so a report can tell
        -- it apart from a real restriction.
        if scanReport and r > 0.8 and g < 0.4 and b < 0.4 then
            scanReport("other", i, text, r, g, b)
        end
        return
    end
    if durabilityPattern and text:find(durabilityPattern) then
        if scanReport then scanReport("durability", i, text, r, g, b) end
    elseif scanPastRecipe then
        if scanReport then scanReport("crafted", i, text, r, g, b) end
    else
        scanUsable = false
        if scanReport then scanReport("red", i, text, r, g, b) end
    end
end

-- One tooltip line, from either source. Returns true when the tooltip is
-- still loading and the scan must stop without a verdict.
local function VisitLine(i, text, r, g, b, rightText, rr, rg, rb, lineType)
    if text and text == RETRIEVING_ITEM_INFO then
        return true
    end

    if scanIsRecipe then
        if scanPastRecipe then
            if lineType ~= nil and lineType == LINE_LEARN then
                scanPastRecipe = false
                scanCraftedDone = true
                if scanReport then scanReport("resume", i, text) end
            end
        elseif not scanCraftedDone and i > 1 and IsSectionBreak(text, lineType) then
            scanPastRecipe = true
            if scanReport then scanReport("cutoff", i, text) end
        end
    end

    -- Below a recipe's cutoff every line describes the crafted item, not the
    -- recipe: its duration, "<Right Click to Open>" or quest text must not
    -- flag the recipe either. Only the diagnostic keeps reading, to list the
    -- red lines it ignored.
    if scanPastRecipe and not scanReport then return false end

    CheckRedText(i, text, r, g, b)
    CheckRedText(i, rightText, rr, rg, rb)

    if scanPastRecipe or not text then return false end

    -- Openable loot container (chest/cache/box/lockbox): Blizzard adds
    -- the localized ITEM_OPENABLE line ("<Right Click to Open>"). This
    -- excludes equippable bags, which never show it.
    if not scanOpenable and ITEM_OPENABLE and text == ITEM_OPENABLE then
        scanOpenable = true
    end

    -- Check for quest item indicators (respect ignore list)
    if not scanQuestIgnored then
        if text == ITEM_BIND_QUEST or text:find("Quest Item") then
            scanQuestItem = true
        end
        if text == ITEM_STARTS_QUEST or text:find("This Item Begins a Quest") then
            scanQuestStarter = true
            scanQuestItem = true
        end
    end

    -- Check for item duration (e.g. "Duration: 1 hour")
    if not scanDuration and StartsWithLabel(text, TT_DURATION, "Duration:") then
        scanDuration = true
    end

    -- Check for special properties only for gray/white items (junk detection)
    if scanNeedSpecial and not scanSpecial then
        local textLower = text:lower()
        -- Use: or Equip: effects
        if HasLabel(textLower, TT_USE, "use:")
            or HasLabel(textLower, TT_EQUIP, "equip:") then
            scanSpecial = true
        -- Unique items
        elseif StartsWithLabel(textLower, TT_UNIQUE, "unique")
            or HasLabel(textLower, TT_UNIQUE_EQUIPPED, "unique-equipped") then
            scanSpecial = true
        -- Green text (special effects)
        elseif IsGreenColor(r, g, b) then
            scanSpecial = true
        -- Yellow/gold text (flavor text) - skip first line (item name)
        -- Also skip common non-special yellow text like "Crafting Reagent"
        elseif i > 1 and IsYellowColor(r, g, b) then
            -- Exclude common crafting/trade labels that aren't special
            if not HasLabel(textLower, TT_CRAFTING_REAGENT, "crafting reagent")
                and not HasLabel(textLower, TT_SELL_PRICE, "sell price") then
                scanSpecial = true
            end
        end
    end
    return false
end

-- Feeds every line of the slot's tooltip to VisitLine. Returns "loading" when
-- the tooltip was incomplete, otherwise the source used ("data" / "tooltip").
local function WalkTooltipLines(bagID, slot)
    if C_TooltipInfo_GetBagItem then
        local data = C_TooltipInfo_GetBagItem(bagID, slot)
        local lines = data and data.lines
        if lines then
            for i = 1, #lines do
                local line = lines[i]
                local lc, rc = line.leftColor, line.rightColor
                if VisitLine(i, line.leftText, lc and lc.r, lc and lc.g, lc and lc.b,
                        line.rightText, rc and rc.r, rc and rc.g, rc and rc.b, line.type) then
                    return "loading"
                end
            end
            return "data"
        end
    end

    scanningTooltip:SetOwner(WorldFrame, "ANCHOR_NONE")
    scanningTooltip:ClearLines()
    scanningTooltip:SetBagItem(bagID, slot)

    local numLines = scanningTooltip:NumLines() or 0
    for i = 1, numLines do
        local left, right = GetScanLine(i)
        local text, r, g, b, rightText, rr, rg, rb
        if left and left:IsShown() then
            text = left:GetText()
            r, g, b = left:GetTextColor()
        end
        if right and right:IsShown() then
            rightText = right:GetText()
            rr, rg, rb = right:GetTextColor()
        end
        if VisitLine(i, text, r, g, b, rightText, rr, rg, rb, nil) then
            return "loading"
        end
    end
    return "tooltip"
end

local function ResetScanState(classID, itemID, itemQuality)
    scanUsable = true
    scanQuestItem = false
    scanQuestStarter = false
    scanSpecial = false
    scanDuration = false
    scanOpenable = false
    scanPastRecipe = false
    scanCraftedDone = false
    scanIsRecipe = classID == ITEM_CLASS.RECIPE
    -- Only gray (0) and white (1) items need the special-properties check;
    -- they are the only ones where junk detection matters.
    scanNeedSpecial = itemQuality and (itemQuality == 0 or itemQuality == 1)
    scanQuestIgnored = itemID and Constants.QUEST_INDICATOR_IGNORE and Constants.QUEST_INDICATOR_IGNORE[itemID]
end

-- Scan tooltip once and extract all needed information
-- itemQuality: pass quality to skip hasSpecialProperties check for non-junk items
local function ScanTooltipForItem(bagID, slot, classID, itemID, itemLink, itemQuality, itemLoaded)
    local cacheKey = GetCacheKey(itemLink, itemID)
    local cached = GetCachedTooltipResult(cacheKey)
    if cached then
        ns:ProfileBump("tooltip.hit")
        return cached.isUsable, cached.isQuestItem, cached.isQuestStarter, cached.hasSpecialProperties, cached.hasDuration, cached.isOpenable
    end

    -- Item data not yet round-tripped from the server: the tooltip would be
    -- incomplete and red-coloured "Requires …" / loading text would falsely
    -- mark the item unusable. Defer the scan and don't cache. The bag/bank
    -- frames re-scan affected slots when GET_ITEM_INFO_RECEIVED arrives.
    if itemID and C_Item and C_Item.IsItemDataCachedByID
        and not C_Item.IsItemDataCachedByID(itemID) then
        pendingItemIDs[itemID] = true
        if C_Item.RequestLoadItemDataByID then
            C_Item.RequestLoadItemDataByID(itemID)
        end
        return true, false, false, false, false, false
    end

    -- GetItemInfo returned no name for this slot, so the item isn't resolved
    -- yet even if IsItemDataCachedByID reports its static data cached (that API
    -- doesn't reflect the live per-instance tooltip). Scanning now risks a red
    -- "Retrieving item information" line marking it unusable — defer, no cache.
    if itemLoaded == false then
        if itemID then pendingItemIDs[itemID] = true end
        return true, false, false, false, false, false
    end

    ResetScanState(classID, itemID, itemQuality)

    -- Check if item is a custom quest item (force show in quest bar)
    local isCustomQuestItem = itemID and Constants.CUSTOM_QUEST_ITEMS and Constants.CUSTOM_QUEST_ITEMS[itemID]
    if isCustomQuestItem then
        scanQuestItem = true
    end

    -- Mark items of the Quest item class as quest items (respect ignore list).
    -- Only flag poor/common quality items — green+ quality Quest-class items
    -- are typically glyphs, enchants, or other non-quest items misclassified by WoW.
    -- Uses classID rather than the localized itemType string.
    if not scanQuestIgnored and classID == ITEM_CLASS.QUEST and (not itemQuality or itemQuality < 2) then
        scanQuestItem = true
    end

    -- A/B suspect toggle: skip the (potentially expensive) tooltip render+parse
    -- entirely so the profiler can attribute its cost. Returns the pre-scan flags
    -- (quest-type/custom-quest detection above still applies); result is NOT cached
    -- so re-enabling restores full detection on the next scan.
    if ns.suspectDisabled and ns.suspectDisabled.tooltipscan then
        return true, scanQuestItem, false, false, false, false
    end

    ns:ProfileBump("tooltip.miss")
    ns:ProfileStart("tooltip.scan")

    -- The slot rendered Blizzard's loading placeholder: the tooltip is
    -- incomplete, so any red text is noise. Bail without caching (usable) —
    -- a later scan re-resolves once loaded.
    if WalkTooltipLines(bagID, slot) == "loading" then
        ns:ProfileStop("tooltip.scan")
        return true, scanQuestItem, scanQuestStarter, false, false, false
    end

    local isUsable, isQuestItem, isQuestStarter = scanUsable, scanQuestItem, scanQuestStarter
    local hasSpecialProperties, hasDuration, isOpenable = scanSpecial, scanDuration, scanOpenable

    -- WoW: Forever adds a red "can't change equipment in combat" line to gear
    -- while in combat. Its text is localized and has no known global, so in
    -- combat any red line is untrusted: report usable, skip the cache, and let
    -- PLAYER_REGEN_ENABLED re-resolve it.
    if not isUsable and InCombatLockdown() then
        combatRedDeferred = true
        ns:ProfileStop("tooltip.scan")
        return true, isQuestItem, isQuestStarter, hasSpecialProperties, hasDuration, isOpenable
    end

    ns:ProfileStop("tooltip.scan")

    -- Cache the result
    SetCachedTooltipResult(cacheKey, {
        isUsable = isUsable,
        isQuestItem = isQuestItem,
        isQuestStarter = isQuestStarter,
        hasSpecialProperties = hasSpecialProperties,
        hasDuration = hasDuration,
        isOpenable = isOpenable,
    })

    return isUsable, isQuestItem, isQuestStarter, hasSpecialProperties, hasDuration, isOpenable
end

-- Diagnostic for "why is this item marked unusable": re-reads the slot through
-- the same walker as the real scan (cache bypassed, nothing stored) and prints
-- each line that decided the verdict. Raw output for a bug report, not UI text.
function ItemScanner:ExplainUsability(bagID, slot)
    local itemLink = C_Container.GetContainerItemLink(bagID, slot)
    if not itemLink then
        ns:Print(string.format("unusable: bag %s slot %s is empty", tostring(bagID), tostring(slot)))
        return
    end
    local getInstant = (C_Item and C_Item.GetItemInfoInstant) or GetItemInfoInstant
    local itemID, _, _, _, _, classID = getInstant(itemLink)
    ns:Print(string.format("unusable: %s  bag %d slot %d  class %s", itemLink, bagID, slot, tostring(classID)))

    ResetScanState(classID, itemID, nil)
    scanReport = function(kind, i, text, r, g, b)
        if kind == "cutoff" then
            ns:Print(string.format("  line %d: recipe section ends, crafted-item lines ignored", i))
        elseif kind == "resume" then
            ns:Print(string.format("  line %d: recipe section resumes", i))
        else
            local verdict = (kind == "red" and "COUNTS")
                or (kind == "durability" and "skipped, durability")
                or (kind == "other" and "skipped, not Blizzard red")
                or "skipped, crafted item"
            ns:Print(string.format("  line %d: red \"%s\" (%.3f, %.3f, %.3f) %s",
                i, tostring(text), r, g, b, verdict))
        end
    end
    local ok, source = pcall(WalkTooltipLines, bagID, slot)
    scanReport = nil
    if not ok then
        ns:Print("  scan failed: " .. tostring(source))
        return
    end

    local cached = GetCachedTooltipResult(GetCacheKey(itemLink, itemID))
    ns:Print(string.format("  source %s, verdict %s, cached %s%s", source,
        source == "loading" and "deferred (still loading)" or (scanUsable and "usable" or "UNUSABLE"),
        cached and (cached.isUsable and "usable" or "UNUSABLE") or "none",
        InCombatLockdown() and " (in combat: red lines are not trusted)" or ""))
end

-- Get crafting quality tier (1-5) for Retail profession items, or nil.
-- Prefer GetItemCraftedQualityByItemInfo: that's the value Blizzard's tooltip
-- uses to draw the Professions-Icon-Quality-TierN icon — it reflects the
-- actual crafted instance's tier encoded in the link's bonus IDs. The other
-- API (GetItemReagentQualityByItemInfo) returns the item's role-as-reagent
-- classification, which for crafted reagents (e.g. Arcanoweave Bolt #239198)
-- collapses to the base tier and does NOT match the tooltip. Reagent is kept
-- as a fallback for pure raw reagents that have no crafted tier.
-- Get the exact bag-overlay atlas for an item's crafting-quality tier (Retail).
--
-- Item links on Retail embed Blizzard's quality icon as an atlas escape, e.g.
--   |A:Professions-ChatIcon-Quality-Tier1:17:15::1|a       (Dragonflight family)
--   |A:Professions-ChatIcon-Quality-12-Tier1:17:15::1|a    (War Within family)
--
-- The C_TradeSkillUI quality APIs return only a tier number (1..N) and lose
-- the expansion family qualifier ("12-"), so building the atlas name from the
-- tier alone produces the wrong icon for War Within items — e.g. Arcanoweave
-- Bolt (#239198) renders as Dragonflight Tier1 copper instead of the silver-
-- looking War Within Tier1 the tooltip shows.
--
-- Pulling the atlas directly out of the link and swapping ChatIcon → Icon
-- (the larger bag-overlay variant Blizzard ships alongside each chat icon)
-- guarantees the bag overlay always matches the tooltip, regardless of which
-- quality family a future expansion adds.
local function GetCraftingQualityAtlas(itemLink)
    if not itemLink or not ns.IsRetail then return nil end
    local chatAtlas = itemLink:match("|A:(Professions%-ChatIcon%-Quality%-[^:]+):")
    if not chatAtlas then return nil end
    return (chatAtlas:gsub("Professions%-ChatIcon%-Quality%-", "Professions-Icon-Quality-"))
end

-- Resolve a slot's icon, in decreasing order of freshness.
--
-- The container-slot record and GetItemInfo are separate client caches, and the
-- first can report a nil iconFileID for an item the second already knows the icon
-- for -- routinely so for a just-looted item on retail. Storing that nil paints a
-- slot with no icon at all, and nothing repairs it: change detection compares
-- itemID and link, both of which already match, so the blank survives every
-- repaint until the item moves or the bags are rescanned from scratch.
--
-- One function owns the question so no scan path can disagree with another --
-- including the keyring's live scans in LayoutEngine, which build records of the
-- same shape without going through ScanSlot.
function ItemScanner:ResolveIcon(itemInfo, itemTexture)
    if itemInfo.iconFileID then return itemInfo.iconFileID end
    if itemTexture then return itemTexture end
    if C_Item and C_Item.GetItemIconByID and itemInfo.itemID then
        return C_Item.GetItemIconByID(itemInfo.itemID)
    end
    return nil
end

-- Whether a cached slot record was built before the client had the item, and so
-- has to be re-scanned even though the slot's itemID and link look unchanged.
--
-- Scanners decide "did this slot change?" by comparing itemID and link. Both
-- already match for a record that was captured mid-load, so without this a
-- placeholder record is never revisited: the missing icon survives every
-- BAG_UPDATE and every repaint, and only reopening the bags (a full rescan) or
-- moving the item clears it. ItemScanner owns the record shape, so it owns the
-- question of whether one is finished.
function ItemScanner:IsRecordIncomplete(cachedItem)
    if not cachedItem then return false end
    return cachedItem.dataPending == true or cachedItem.texture == nil
end

-- Fast scan using cached tooltip data
-- Used when item moved slots - properties don't change, skip tooltip scan
function ItemScanner:ScanSlotFast(bagID, slot)
    local itemInfo = C_Container.GetContainerItemInfo(bagID, slot)

    if not itemInfo then
        return nil
    end

    -- No hyperlink means the item hasn't resolved, so there is nothing for the
    -- fast path to reuse and GetItemInfo below would have nothing to look up.
    -- Fall through to the full scan, which knows how to record a pending item.
    local itemLink = itemInfo.hyperlink
    if not itemLink then
        return nil
    end

    local cacheKey = GetCacheKey(itemLink, itemInfo.itemID)
    local cached = GetCachedTooltipResult(cacheKey)

    -- If we have cached tooltip data, use it (item moved, properties unchanged)
    if cached then
        local itemName, _, itemQuality, itemLevel, itemMinLevel, itemType, itemSubType, maxStack, equipSlot, itemTexture, _, classID, subClassID = GetItemInfo(itemLink)

        return {
            slot = slot,
            bagID = bagID,
            itemID = itemInfo.itemID,
            link = itemLink,
            name = itemName or "",
            texture = self:ResolveIcon(itemInfo, itemTexture),
            count = itemInfo.stackCount or 1,
            quality = itemQuality or itemInfo.quality or itemInfo.itemQuality or 0,
            locked = itemInfo.isLocked or false,
            isBound = itemInfo.isBound or false,
            hasNoValue = itemInfo.hasNoValue or false,
            itemLevel = itemLevel or 0,
            itemMinLevel = itemMinLevel or 0,
            itemType = itemType or "",
            itemSubType = itemSubType or "",
            equipSlot = equipSlot or "",
            maxStack = maxStack or 1,
            classID = classID or 15,
            subClassID = subClassID or 0,
            isUsable = cached.isUsable,
            isQuestItem = cached.isQuestItem,
            isQuestStarter = cached.isQuestStarter,
            hasSpecialProperties = cached.hasSpecialProperties,
            hasDuration = cached.hasDuration,
            isOpenable = cached.isOpenable,
            craftingQualityAtlas = GetCraftingQualityAtlas(itemLink),
        }
    end

    -- No cache hit - need full scan (new item)
    return nil
end

function ItemScanner:ScanSlot(bagID, slot)
    local itemInfo = C_Container.GetContainerItemInfo(bagID, slot)

    if not itemInfo then
        return nil
    end

    -- A slot holding an item the client has not resolved yet reports no
    -- hyperlink. Returning nil here is indistinguishable from "empty slot" to
    -- every caller -- the bag scanner stores nil, ScanContainer counts the slot as
    -- free, and the frame paints it with SetEmpty. The item then has no itemID on
    -- its button, so the GET_ITEM_INFO_RECEIVED repaint (which looks items up by
    -- itemID) can never find it either, and the slot stays blank until the whole
    -- bag is rescanned. Carry on with what the container API does give us and mark
    -- the record pending so the scanners know to look again.
    local itemLink = itemInfo.hyperlink
    local dataPending = not itemLink
    if dataPending and itemInfo.itemID then
        pendingItemIDs[itemInfo.itemID] = true
        if C_Item and C_Item.RequestLoadItemDataByID then
            C_Item.RequestLoadItemDataByID(itemInfo.itemID)
        end
    end

    local itemName, _, itemQuality, itemLevel, itemMinLevel, itemType, itemSubType, maxStack, equipSlot, itemTexture, sellPrice, classID, subClassID
    if itemLink then
        itemName, _, itemQuality, itemLevel, itemMinLevel, itemType, itemSubType, maxStack, equipSlot, itemTexture, sellPrice, classID, subClassID = GetItemInfo(itemLink)
    end
    -- Capture load state before the fallback overwrites itemName below: a nil
    -- name means the item hasn't resolved, so the usability scan can't be trusted.
    local itemLoaded = itemName ~= nil
    -- GetItemInfo can return nil if item data isn't cached yet
    if not itemName then
        -- Fallback to basic info from container API
        itemName = ""
        itemLevel = 0
        itemMinLevel = 0
        itemType = ""
        itemSubType = ""
        maxStack = 1
        equipSlot = ""
        classID = 15  -- Default to Miscellaneous
        subClassID = 0
    end

    -- Get quality from multiple sources (API differs between expansions)
    -- C_Container.GetContainerItemInfo may return quality as 'quality' or 'itemQuality'
    local quality = itemQuality or itemInfo.quality or itemInfo.itemQuality or 0

    -- Single optimized tooltip scan for all properties
    -- Pass quality so we only check hasSpecialProperties for gray/white items
    local isUsable, isQuestItem, isQuestStarter, hasSpecialProperties, hasDuration, isOpenable = ScanTooltipForItem(bagID, slot, classID, itemInfo.itemID, itemLink, quality, itemLoaded)

    return {
        slot = slot,
        bagID = bagID,
        itemID = itemInfo.itemID,
        link = itemLink,
        name = itemName or "",
        texture = self:ResolveIcon(itemInfo, itemTexture),
        -- Everything below the container API's own fields is a placeholder until
        -- the item resolves. Scanners re-scan a pending slot instead of trusting
        -- the itemID/link comparison, which would report "unchanged" forever.
        dataPending = dataPending or nil,
        count = itemInfo.stackCount or 1,
        quality = itemQuality or itemInfo.quality or itemInfo.itemQuality or 0,
        locked = itemInfo.isLocked or false,
        -- Soulbound/account-bound state of this copy. Part of the category cache
        -- key, so an item that binds (equipping a BoE) gets re-evaluated.
        isBound = itemInfo.isBound or false,
        hasNoValue = itemInfo.hasNoValue or false,
        itemLevel = itemLevel or 0,
        itemMinLevel = itemMinLevel or 0,
        itemType = itemType or "",
        itemSubType = itemSubType or "",
        equipSlot = equipSlot or "",
        maxStack = maxStack or 1,
        classID = classID or 15,  -- Default to Miscellaneous
        subClassID = subClassID or 0,
        isUsable = isUsable,
        isQuestItem = isQuestItem,
        isQuestStarter = isQuestStarter,
        hasSpecialProperties = hasSpecialProperties,
        hasDuration = hasDuration,
        isOpenable = isOpenable,
        craftingQualityAtlas = GetCraftingQualityAtlas(itemLink),
    }
end

function ItemScanner:GetBagType(bagID)
    if bagID == 0 or bagID == -1 then
        return "regular"
    end

    local numFreeSlots, bagFamily = C_Container.GetContainerNumFreeSlots(bagID)
    if bagFamily and bagFamily > 0 then
        if bit.band(bagFamily, 1) ~= 0 then return "quiver" end
        if bit.band(bagFamily, 2) ~= 0 then return "ammo" end
        if bit.band(bagFamily, 4) ~= 0 then return "soul" end
        if bit.band(bagFamily, 8) ~= 0 then return "leatherworking" end
        if bit.band(bagFamily, 16) ~= 0 then return "inscription" end
        if bit.band(bagFamily, 32) ~= 0 then return "herb" end
        if bit.band(bagFamily, 64) ~= 0 then return "enchant" end
        if bit.band(bagFamily, 128) ~= 0 then return "engineering" end
        if bit.band(bagFamily, 512) ~= 0 then return "gem" end
        if bit.band(bagFamily, 1024) ~= 0 then return "mining" end
    end

    return "regular"
end

function ItemScanner:ScanContainer(bagID)
    local numSlots = C_Container.GetContainerNumSlots(bagID)
    if not numSlots or numSlots == 0 then
        return nil
    end

    local containerItemID = nil
    local containerTexture = nil
    -- Ask the carried-bag set, not a numeric range. Carried ids overlap the bank
    -- range below -- the reagent bag is 5 on Retail and on WoW: Forever, and on the
    -- Classic flavors 5 is a BANK bag -- so any carried container that misses this
    -- branch resolves through GetBankBagInvSlot and comes back wearing a BANK bag's
    -- item and icon. IsPlayerBagID is built from the discovered BAG_IDS, so it stays
    -- correct as the layout changes; on Classic it excludes 5+, which really are
    -- bank bags there, and that flavor keeps falling through as before.
    if bagID > 0 and Constants.IsPlayerBagID(bagID) then
        local invSlot = C_Container.ContainerIDToInventoryID(bagID)
        if invSlot then
            containerItemID = GetInventoryItemID("player", invSlot)
            containerTexture = GetInventoryItemTexture("player", invSlot)
        end
    elseif bagID >= 5 and bagID <= 11 then
        local bankBagIndex = bagID - 4
        local invSlot = GetBankBagInvSlot(bankBagIndex)
        if invSlot then
            containerItemID = GetInventoryItemID("player", invSlot)
            containerTexture = GetInventoryItemTexture("player", invSlot)
        end
    end

    local bagData = {
        bagID = bagID,
        numSlots = numSlots,
        freeSlots = 0,
        bagType = self:GetBagType(bagID),
        containerItemID = containerItemID,
        containerTexture = containerTexture,
        slots = {},
    }

    for slot = 1, numSlots do
        local itemData = self:ScanSlot(bagID, slot)
        if itemData then
            bagData.slots[slot] = itemData
        else
            bagData.freeSlots = bagData.freeSlots + 1
        end
    end

    return bagData
end

function ItemScanner:GetScanningTooltip()
    return scanningTooltip
end

-- Clear tooltip cache when player stats change (affects usability)
local Events = ns:GetModule("Events")
if Events then
    -- Level, skill and learned-spell changes move an item's "Requires ..." line
    -- between red and white without touching the bags, so no BAG_UPDATE follows.
    -- Wiping the cache alone would leave the open (or held-hidden) frames showing
    -- the old overlay, so ITEM_USABILITY_CHANGED tells them to re-resolve.
    --
    -- Debounced so a burst (skill-up + learned spell, login) is one wipe and one
    -- repaint. Deferred out of combat: Classic weapon skills rise per hit, and a
    -- full re-scan per swing buys nothing.
    local usabilityDirty = false
    local usabilityTimer = nil
    local function FlushUsability()
        usabilityTimer = nil
        if InCombatLockdown() then
            usabilityDirty = true
            return
        end
        ItemScanner:ClearTooltipCache()
        Events:Fire("ITEM_USABILITY_CHANGED")
    end

    local function InvalidateUsability()
        if InCombatLockdown() then
            usabilityDirty = true
            return
        end
        if not usabilityTimer then
            usabilityTimer = C_Timer.NewTimer(0.5, FlushUsability)
        end
    end

    Events:Register("PLAYER_LEVEL_UP", InvalidateUsability, ItemScanner)
    -- Profession/fishing skill-ups and newly learned weapon skills or professions
    Events:Register("SKILL_LINES_CHANGED", InvalidateUsability, ItemScanner)

    -- Learned spells/recipes (riding requirements, "Already known"). The names
    -- differ per flavor, and RegisterEvent errors on one the client lacks.
    if C_EventUtils and C_EventUtils.IsEventValid then
        for _, event in ipairs({ "LEARNED_SPELL_IN_TAB", "LEARNED_SPELL_IN_SKILL_LINE",
                                 "NEW_RECIPE_LEARNED" }) do
            if C_EventUtils.IsEventValid(event) then
                Events:Register(event, InvalidateUsability, ItemScanner)
            end
        end
    end

    -- Equipment changes can affect stats and thus usability. In combat this
    -- fires on weapon/trinket swaps; wiping + bulk re-scanning then races the
    -- server's loading tooltips and can flash every item red. Defer the wipe to
    -- PLAYER_REGEN_ENABLED, when the open-bag repaint re-resolves usability.
    local equipmentCacheDirty = false
    Events:Register("PLAYER_EQUIPMENT_CHANGED", function()
        if InCombatLockdown() then
            equipmentCacheDirty = true
            return
        end
        ItemScanner:ClearTooltipCache()
    end, ItemScanner)

    Events:Register("PLAYER_REGEN_ENABLED", function()
        if equipmentCacheDirty then
            equipmentCacheDirty = false
            ItemScanner:ClearTooltipCache()
        end
        if usabilityDirty or combatRedDeferred then
            usabilityDirty = false
            combatRedDeferred = false
            InvalidateUsability()
        end
    end, ItemScanner)

    -- Drop the entries we may have populated while item data was still loading
    -- (the tooltip would have been incomplete; isUsable could be wrong).
    local categoryClearPending = false
    local categoryClearIDs = nil
    Events:Register("GET_ITEM_INFO_RECEIVED", function(_, itemID, success)
        if not success or not itemID then return end
        -- Unrelated items (AH browsing, quest log, other addons) have nothing of
        -- ours to drop: unresolved scans are never cached, so skip the sweep.
        if not pendingItemIDs[itemID] then return end
        pendingItemIDs[itemID] = nil
        local needle = "item:" .. itemID .. ":"
        for key in pairs(tooltipCache) do
            if type(key) == "string" and key:find(needle, 1, true) then
                tooltipCache[key] = nil
            end
        end
        tooltipCache[tostring(itemID)] = nil

        -- An item categorized before its data resolved was cached under the
        -- Miscellaneous fallback (ScanSlot substitutes classID 15 on a miss).
        -- Drop those items' cached categories so they re-evaluate; every other
        -- item's verdict stays warm. Coalesced to one sweep per frame: this event
        -- arrives in bursts at login.
        categoryClearIDs = categoryClearIDs or {}
        categoryClearIDs[itemID] = true
        if not categoryClearPending then
            categoryClearPending = true
            C_Timer.After(0, function()
                categoryClearPending = false
                local ids = categoryClearIDs
                categoryClearIDs = nil
                local CategoryManager = ns:GetModule("CategoryManager")
                if CategoryManager and ids then
                    CategoryManager:ClearCategoryCacheForItems(ids)
                end
            end)
        end
    end, ItemScanner)
end
