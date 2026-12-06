local addonName, ns = ...

local LayoutEngine = {}
ns:RegisterModule("BagFrame.LayoutEngine", LayoutEngine)

local Constants = ns.Constants

-- WoW: Forever has no global GetItemInfo -- it lives only in C_Item there.
-- Compatibility/API.lua resolves whichever this client has; cached as a local
-- because the section builders call it per item.
local GetItemInfo = ns.GetItemInfo

-- The keyring builds its item records here by hand rather than through
-- ItemScanner:ScanSlot, so it has to resolve icons the same way or it inherits the
-- nil-iconFileID blank slot that ScanSlot already guards against. Resolved lazily
-- to avoid load-order coupling.
local ItemScanner
local function ResolveKeyringIcon(itemInfo, itemTexture)
    ItemScanner = ItemScanner or ns:GetModule("ItemScanner")
    if ItemScanner and ItemScanner.ResolveIcon then
        return ItemScanner:ResolveIcon(itemInfo, itemTexture)
    end
    return itemInfo.iconFileID or itemTexture
end

-- How many keyring slots single/split view draws: up to the last slot holding a
-- key, so a 32-slot keyring with 2 keys is not a wall of empty cells. Gaps before
-- the last key stay (slot positions are real container slots). An empty keyring
-- still shows one slot, so opening it shows something to drop a key into.
-- 0 when the container has no slots at all. Category view needs none of this: it
-- never draws empty keyring slots.
function LayoutEngine:GetKeyringShownSlots(bagID, bagData, isViewingCached)
    local last = 0
    if isViewingCached then
        local numSlots = bagData and bagData.numSlots or 0
        if numSlots <= 0 then return 0 end
        local slots = bagData.slots
        if slots then
            for slot = numSlots, 1, -1 do
                if slots[slot] then
                    last = slot
                    break
                end
            end
        end
    else
        local numSlots = C_Container.GetContainerNumSlots(bagID) or 0
        if numSlots <= 0 then return 0 end
        for slot = numSlots, 1, -1 do
            if C_Container.GetContainerItemInfo(bagID, slot) then
                last = slot
                break
            end
        end
    end
    return math.max(last, 1)
end

-- Check if an interaction window is open (bank, trade, mail, merchant, auction)
-- When these are open, items should be shown ungrouped for easier interaction
local function IsInteractionWindowOpen()
    -- Bank - check native Blizzard frame first (more reliable timing)
    -- BankFrame is the default UI bank frame that's shown when interacting with bank NPC
    if _G.BankFrame and _G.BankFrame:IsShown() then
        return true
    end

    -- Also check our custom BankFrame module
    local GudaBankFrame = ns:GetModule("BankFrame")
    if GudaBankFrame and GudaBankFrame:IsShown() then
        return true
    end

    -- Guild Bank - check native Blizzard frame
    if _G.GuildBankFrame and _G.GuildBankFrame:IsShown() then
        return true
    end

    -- Also check our custom GuildBankFrame module
    local GudaGuildBankFrame = ns:GetModule("GuildBankFrame")
    if GudaGuildBankFrame and GudaGuildBankFrame:IsShown() then
        return true
    end

    -- Trade window
    if TradeFrame and TradeFrame:IsShown() then
        return true
    end

    -- Mail window
    if MailFrame and MailFrame:IsShown() then
        return true
    end

    -- Merchant/Vendor window
    if MerchantFrame and MerchantFrame:IsShown() then
        return true
    end

    -- Auction house (Classic)
    if AuctionFrame and AuctionFrame:IsShown() then
        return true
    end

    -- Auction house (Retail)
    if AuctionHouseFrame and AuctionHouseFrame:IsShown() then
        return true
    end

    -- Item Socketing UI
    if ItemSocketingFrame and ItemSocketingFrame:IsShown() then
        return true
    end

    return false
end

-- Whether identical items are merged into a single button in the layout built
-- right now. BuildCategorySections is the only place that acts on this, but the
-- answer has to be readable from outside too: in a grouped layout most slots
-- deliberately have no button of their own, so BagFrame:IncrementalUpdate cannot
-- tell a grouped-away slot from a genuinely undrawn one without it. One function
-- owns the question so the two can never disagree.
function LayoutEngine:ShouldGroupItems()
    local Database = ns:GetModule("Database")
    if not (Database and Database:GetSetting("groupIdenticalItems")) then
        return false
    end
    -- Interaction windows show items ungrouped so individual stacks stay clickable
    if IsInteractionWindowOpen() then
        return false
    end
    -- A/B suspect toggle: disable identical-item grouping to measure its cost.
    if ns.suspectDisabled and ns.suspectDisabled.grouping then
        return false
    end
    return true
end

-- Build display order from classified bags
-- Returns array of {bagID, needsSpacing, isKeyring, isSoulBag, isQuiverBag}
-- bags parameter is optional, used to check cached keyring data
-- showSoulBag parameter controls whether soul bags are included (default true)
-- showQuiverBag parameter controls whether quiver/ammo bags are included (default true)
function LayoutEngine:BuildDisplayOrder(classifiedBags, showKeyring, bags, showSoulBag, showQuiverBag)
    local bagsToShow = {}

    -- Regular bags first (no spacing)
    for _, bagID in ipairs(classifiedBags.regular or {}) do
        table.insert(bagsToShow, {bagID = bagID, needsSpacing = false})
    end

    -- Reagent bags (Retail only, with spacing)
    for i, bagID in ipairs(classifiedBags.reagent or {}) do
        table.insert(bagsToShow, {bagID = bagID, needsSpacing = (i == 1), isReagentBag = true})
    end

    -- Profession bags (with spacing before first bag of each type)
    local professionTypes = {"enchant", "herb", "engineering", "mining", "gem", "leatherworking", "inscription"}
    for _, bagType in ipairs(professionTypes) do
        local typeBags = classifiedBags[bagType] or {}
        for i, bagID in ipairs(typeBags) do
            table.insert(bagsToShow, {bagID = bagID, needsSpacing = (i == 1)})
        end
    end

    -- Soul bags (only if showSoulBag is true or not specified)
    if showSoulBag ~= false then
        for i, bagID in ipairs(classifiedBags.soul or {}) do
            table.insert(bagsToShow, {bagID = bagID, needsSpacing = (i == 1), isSoulBag = true})
        end
    end

    -- Quiver/Ammo bags (Hunter only, gated by showQuiverBag toggle)
    if showQuiverBag ~= false then
        for i, bagID in ipairs(classifiedBags.quiver or {}) do
            table.insert(bagsToShow, {bagID = bagID, needsSpacing = (i == 1), isQuiverBag = true})
        end
        for i, bagID in ipairs(classifiedBags.ammo or {}) do
            table.insert(bagsToShow, {bagID = bagID, needsSpacing = (i == 1), isQuiverBag = true})
        end
    end

    -- Keyring (if shown)
    if showKeyring then
        local keyringID = Constants.KEYRING_BAG_ID
        local numKeyringSlots = 0

        -- Check cached data first, then live data
        if bags and bags[keyringID] then
            numKeyringSlots = bags[keyringID].numSlots or 0
        else
            numKeyringSlots = C_Container.GetContainerNumSlots(keyringID) or 0
        end

        if numKeyringSlots > 0 then
            table.insert(bagsToShow, {bagID = keyringID, needsSpacing = true, isKeyring = true})
        end
    end

    return bagsToShow
end

-- Collect all slots from bags in display order
-- Returns array of {bagID, slot, itemData, needsSpacing}
-- If unifiedOrder is true (for Retail Single View), collect all slots sequentially by bag ID
-- without bag type separation, which matches Blizzard's native sorted display order
function LayoutEngine:CollectAllSlots(bagsToShow, bags, isViewingCached, unifiedOrder)
    local allSlots = {}

    -- On Retail Single View, collect all non-special bags in sequential order (0, 1, 2, 3, 4)
    -- This matches how C_Container.SortBags() organizes items across all bags
    -- Special bags (reagent, keyring) are shown separately with spacing
    if unifiedOrder then
        -- Collect unique bag IDs (excluding keyring and reagent bag) and sort them
        local bagIDs = {}
        local seenBags = {}
        local keyringInfo = nil
        local reagentBagInfo = nil
        -- Soul bags and quiver/ammo bags (WoW: Forever warlocks and hunters run this
        -- Retail path) keep their own section, like the reagent bag: native sort only
        -- ever puts shards/ammo in them, so merging them into the sequential run would
        -- just hide where they are.
        local classBagInfos = {}

        for _, bagInfo in ipairs(bagsToShow) do
            if bagInfo.isKeyring then
                keyringInfo = bagInfo  -- Save keyring for later
            elseif bagInfo.isSoulBag or bagInfo.isQuiverBag then
                table.insert(classBagInfos, bagInfo)  -- BuildDisplayOrder order: soul, quiver, ammo
            elseif bagInfo.isReagentBag then
                reagentBagInfo = bagInfo  -- Save reagent bag for later
            elseif not seenBags[bagInfo.bagID] then
                seenBags[bagInfo.bagID] = true
                table.insert(bagIDs, bagInfo.bagID)
            end
        end
        table.sort(bagIDs)

        -- Collect slots in bag ID order (no section spacing)
        for _, bagID in ipairs(bagIDs) do
            local bagData = bags[bagID]
            if bagData then
                for slot = 1, bagData.numSlots do
                    table.insert(allSlots, {
                        bagID = bagID,
                        slot = slot,
                        itemData = bagData.slots[slot],
                        needsSpacing = false,
                    })
                end
            end
        end

        -- Add reagent bag with spacing (if present)
        if reagentBagInfo then
            local bagID = reagentBagInfo.bagID
            local bagData = bags[bagID]
            if bagData then
                for slot = 1, bagData.numSlots do
                    local needsSpacing = (slot == 1)
                    table.insert(allSlots, {
                        bagID = bagID,
                        slot = slot,
                        itemData = bagData.slots[slot],
                        needsSpacing = needsSpacing,
                    })
                end
            end
        end

        -- Soul/quiver/ammo bags after the reagent bag, each type starting its own section
        -- (BuildDisplayOrder flags the first bag of each type with needsSpacing).
        for _, bagInfo in ipairs(classBagInfos) do
            local bagID = bagInfo.bagID
            local bagData = bags[bagID]
            if bagData then
                for slot = 1, bagData.numSlots do
                    table.insert(allSlots, {
                        bagID = bagID,
                        slot = slot,
                        itemData = bagData.slots[slot],
                        needsSpacing = bagInfo.needsSpacing and (slot == 1),
                    })
                end
            end
        end

        -- Add keyring at the end with spacing (if present)
        if keyringInfo then
            local bagID = keyringInfo.bagID
            local bagData = bags[bagID]
            if isViewingCached and bagData then
                for slot = 1, self:GetKeyringShownSlots(bagID, bagData, true) do
                    local needsSpacing = (slot == 1)
                    table.insert(allSlots, {
                        bagID = bagID,
                        slot = slot,
                        itemData = bagData.slots[slot],
                        needsSpacing = needsSpacing,
                    })
                end
            else
                local numSlots = self:GetKeyringShownSlots(bagID, nil, false)
                if numSlots > 0 then
                    for slot = 1, numSlots do
                        local needsSpacing = (slot == 1)
                        local itemInfo = C_Container.GetContainerItemInfo(bagID, slot)
                        local itemData = nil
                        if itemInfo then
                            local itemName, _, itemQuality, _, _, itemType, itemSubType,
                                  _, _, itemTexture, _, classID, subClassID = GetItemInfo(itemInfo.hyperlink or "")
                            itemData = {
                                bagID = bagID,
                                slot = slot,
                                link = itemInfo.hyperlink,
                                texture = ResolveKeyringIcon(itemInfo, itemTexture),
                                count = itemInfo.stackCount or 1,
                                quality = itemInfo.quality or 0,
                                name = itemName or "",
                                itemType = itemType or "",
                                itemSubType = itemSubType or "",
                                classID = classID,
                                subClassID = subClassID,
                                locked = itemInfo.isLocked,
                            }
                        end
                        table.insert(allSlots, {
                            bagID = bagID,
                            slot = slot,
                            itemData = itemData,
                            needsSpacing = needsSpacing,
                        })
                    end
                end
            end
        end

        return allSlots
    end

    -- Original behavior: collect in display order with bag type separation
    for _, bagInfo in ipairs(bagsToShow) do
        local bagID = bagInfo.bagID
        local bagData = bags[bagID]

        -- Handle keyring - use cached data if viewing cached character, otherwise live data
        if bagInfo.isKeyring then
            if isViewingCached and bagData then
                -- Use cached keyring data
                for slot = 1, self:GetKeyringShownSlots(bagID, bagData, true) do
                    local needsSpacing = bagInfo.needsSpacing and (slot == 1)
                    table.insert(allSlots, {
                        bagID = bagID,
                        slot = slot,
                        itemData = bagData.slots[slot],
                        needsSpacing = needsSpacing,
                    })
                end
            else
                -- Use live keyring data
                local numSlots = self:GetKeyringShownSlots(bagID, nil, false)
                if numSlots > 0 then
                    for slot = 1, numSlots do
                        local needsSpacing = bagInfo.needsSpacing and (slot == 1)
                        local itemInfo = C_Container.GetContainerItemInfo(bagID, slot)
                        local itemData = nil
                        if itemInfo then
                            local itemName, _, itemQuality, _, _, itemType, itemSubType,
                                  _, _, itemTexture, _, classID, subClassID = GetItemInfo(itemInfo.hyperlink or "")
                            itemData = {
                                bagID = bagID,
                                slot = slot,
                                link = itemInfo.hyperlink,
                                texture = ResolveKeyringIcon(itemInfo, itemTexture),
                                count = itemInfo.stackCount or 1,
                                quality = itemInfo.quality or 0,
                                name = itemName or "",
                                itemType = itemType or "",
                                itemSubType = itemSubType or "",
                                classID = classID,
                                subClassID = subClassID,
                                locked = itemInfo.isLocked,
                            }
                        end
                        table.insert(allSlots, {
                            bagID = bagID,
                            slot = slot,
                            itemData = itemData,
                            needsSpacing = needsSpacing,
                        })
                    end
                end
            end
        elseif bagData then
            for slot = 1, bagData.numSlots do
                local needsSpacing = bagInfo.needsSpacing and (slot == 1)
                table.insert(allSlots, {
                    bagID = bagID,
                    slot = slot,
                    itemData = bagData.slots[slot],
                    needsSpacing = needsSpacing,
                })
            end
        end
    end

    return allSlots
end

-- Calculate frame dimensions based on slots and settings
-- Returns frameWidth, frameHeight
function LayoutEngine:CalculateFrameSize(allSlots, settings)
    local columns = settings.columns
    local iconSize = settings.iconSize
    local spacing = settings.spacing
    local showSearchBar = settings.showSearchBar
    local showFilterChips = settings.showFilterChips
    local showFooter = settings.showFooter

    -- Calculate actual row count and section count for spacing
    -- Count rows directly to avoid overcounting with section breaks
    local totalRows = 0
    local sectionCount = 0
    local col = 0

    for _, slotInfo in ipairs(allSlots) do
        if slotInfo.needsSpacing then
            if col > 0 then
                totalRows = totalRows + 1  -- Complete the partial row
                col = 0
            end
            sectionCount = sectionCount + 1
        end
        col = col + 1
        if col >= columns then
            col = 0
            totalRows = totalRows + 1
        end
    end

    -- Account for final partial row
    if col > 0 then
        totalRows = totalRows + 1
    end
    if totalRows < 1 then totalRows = 1 end

    local contentWidth = (iconSize * columns) + (spacing * (columns - 1))
    local contentHeight = (iconSize * totalRows) + (spacing * (totalRows - 1)) + (Constants.SECTION_SPACING * sectionCount)

    local searchBarHeight = showSearchBar and ((settings.searchBarHeight or (Constants.FRAME.SEARCH_BAR_HEIGHT + ((showFilterChips and Constants.FRAME.CHIP_STRIP_HEIGHT + 1) or 0))) + 4) or 0
    local dynFooterHeight = settings.footerHeight or Constants.FRAME.FOOTER_HEIGHT
    local footerHeight = showFooter and (dynFooterHeight + Constants.FRAME.PADDING + 3) or Constants.FRAME.PADDING

    local frameWidth = math.max(contentWidth + (Constants.FRAME.PADDING * 2), Constants.FRAME.MIN_WIDTH)
    local frameHeight = math.max(
        contentHeight + (settings.headerHeight or Constants.FRAME.TITLE_HEIGHT) + searchBarHeight + footerHeight + Constants.FRAME.PADDING + 4,
        Constants.FRAME.MIN_HEIGHT
    )

    return frameWidth, frameHeight
end

-- Calculate position for each slot button
-- Returns array of {x, y} positions corresponding to allSlots indices
function LayoutEngine:CalculateButtonPositions(allSlots, settings)
    local columns = settings.columns
    local iconSize = settings.iconSize
    local spacing = settings.spacing

    local positions = {}
    local row = 0
    local col = 0
    local currentSectionOffset = 0

    for i, slotInfo in ipairs(allSlots) do
        -- Start new row for specialized bag sections with extra spacing
        if slotInfo.needsSpacing then
            if col > 0 then
                row = row + 1
                col = 0
            end
            currentSectionOffset = currentSectionOffset + Constants.SECTION_SPACING
        end

        local x = col * (iconSize + spacing)
        local y = -(row * (iconSize + spacing)) - currentSectionOffset

        positions[i] = {x = x, y = y}

        col = col + 1
        if col >= columns then
            col = 0
            row = row + 1
        end
    end

    return positions
end

-- Get section spacing constant
function LayoutEngine:GetSectionSpacing()
    return Constants.SECTION_SPACING
end

-------------------------------------------------
-- Category View Support
-------------------------------------------------

local CATEGORY_HEADER_HEIGHT = Constants.CATEGORY_UI.HEADER_HEIGHT

-- Collect items for category view (skips empty slots but counts them)
-- Returns array of {bagID, slot, itemData}, emptyCount, firstEmptySlot, soulEmptyCount,
-- firstSoulEmptySlot, quiverEmptyCount, firstQuiverEmptySlot, reagentEmptyCount,
-- firstReagentEmptySlot ({bagID, slot, texture}: texture is the reagent bag's own icon)
-- forceSoulVisible: if true, overrides hideSoulItems setting (used by bank view)
function LayoutEngine:CollectItemsForCategoryView(bagsToShow, bags, isViewingCached, forceSoulVisible, forceQuiverVisible)
    local items = {}
    local emptyCount = 0
    local firstEmptySlot = nil  -- {bagID, slot} of first empty slot found
    local soulEmptyCount = 0
    local firstSoulEmptySlot = nil  -- {bagID, slot} of first soul bag empty slot
    local quiverEmptyCount = 0
    local firstQuiverEmptySlot = nil  -- {bagID, slot} of first quiver/ammo bag empty slot
    local reagentEmptyCount = 0
    local firstReagentEmptySlot = nil  -- {bagID, slot, texture} of first reagent bag empty slot

    -- Check if soul shard / quiver items should be hidden (category view toggles)
    -- Bank view always shows them (no toggle button in bank footer)
    local Database = ns:GetModule("Database")
    local hideSoulItems = not forceSoulVisible and Database and Database:GetSetting("hideSoulItems")
    local hideQuiverItems = not forceQuiverVisible and Database and Database:GetSetting("hideQuiverItems")

    -- Get BagClassifier for accurate bag type detection
    local BagClassifier = ns:GetModule("BagFrame.BagClassifier")

    for _, bagInfo in ipairs(bagsToShow) do
        local bagID = bagInfo.bagID
        local bagData = bags[bagID]
        -- Use bagInfo.isSoulBag if set, otherwise check via BagClassifier or bagData
        local isSoulBag = bagInfo.isSoulBag
        if isSoulBag == nil then
            if bagData and bagData.bagType then
                isSoulBag = (bagData.bagType == "soul")
            elseif BagClassifier then
                local bagType = BagClassifier:GetBagType(bagID)
                isSoulBag = (bagType == "soul")
            end
        end
        -- Quiver/ammo bag detection mirrors soul-bag detection (Hunter equivalent)
        local isQuiverBag = bagInfo.isQuiverBag
        if isQuiverBag == nil then
            if bagData and bagData.bagType then
                isQuiverBag = (bagData.bagType == "quiver" or bagData.bagType == "ammo")
            elseif BagClassifier then
                local bagType = BagClassifier:GetBagType(bagID)
                isQuiverBag = (bagType == "quiver" or bagType == "ammo")
            end
        end
        -- Reagent bag free slots only take reagents, so they are not "Empty" slots:
        -- counting them made Empty claim free space while the ordinary bags were full.
        -- They get their own Reagent pseudo item in the Empty section instead.
        local isReagentBag = bagInfo.isReagentBag

        if bagInfo.isKeyring then
            if isViewingCached and bagData then
                for slot = 1, bagData.numSlots do
                    local itemData = bagData.slots[slot]
                    if itemData then
                        table.insert(items, {
                            bagID = bagID,
                            slot = slot,
                            itemData = itemData,
                        })
                    else
                        emptyCount = emptyCount + 1
                        if not firstEmptySlot then
                            firstEmptySlot = {bagID = bagID, slot = slot}
                        end
                    end
                end
            else
                local numSlots = C_Container.GetContainerNumSlots(bagID)
                if numSlots and numSlots > 0 then
                    for slot = 1, numSlots do
                        local itemInfo = C_Container.GetContainerItemInfo(bagID, slot)
                        if itemInfo then
                            -- classID/subClassID are locale-independent and drive
                            -- the itemType rules; itemType/itemSubType are localized.
                            local itemName, _, itemQuality, _, _, itemType, itemSubType,
                                  _, _, itemTexture, _, classID, subClassID = GetItemInfo(itemInfo.hyperlink or "")
                            local itemData = {
                                bagID = bagID,
                                slot = slot,
                                link = itemInfo.hyperlink,
                                texture = ResolveKeyringIcon(itemInfo, itemTexture),
                                count = itemInfo.stackCount or 1,
                                quality = itemInfo.quality or 0,
                                name = itemName or "",
                                itemType = itemType or "",
                                itemSubType = itemSubType or "",
                                classID = classID,
                                subClassID = subClassID,
                                locked = itemInfo.isLocked,
                            }
                            table.insert(items, {
                                bagID = bagID,
                                slot = slot,
                                itemData = itemData,
                            })
                        end
                    end
                end
            end
        elseif bagData then
            for slot = 1, bagData.numSlots do
                local itemData = bagData.slots[slot]
                if itemData then
                    -- Mark soul shards from soul bags for special display
                    if isSoulBag then
                        itemData.isInSoulBag = true
                    end
                    -- Mark arrows/bullets from quiver/ammo bags for special display
                    if isQuiverBag then
                        itemData.isInQuiverBag = true
                    end
                    -- Skip soul/quiver bag items when hidden via footer toggle (empty slots still counted below)
                    if not (isSoulBag and hideSoulItems) and not (isQuiverBag and hideQuiverItems) then
                        table.insert(items, {
                            bagID = bagID,
                            slot = slot,
                            itemData = itemData,
                            isInSoulBag = isSoulBag,
                            isInQuiverBag = isQuiverBag,
                        })
                    end
                elseif isViewingCached then
                    -- Saved data only: a live view's counts come from CountLiveEmptySlots
                    -- below, so counting here too would be thrown away
                    if isSoulBag then
                        soulEmptyCount = soulEmptyCount + 1
                        if not firstSoulEmptySlot then
                            firstSoulEmptySlot = {bagID = bagID, slot = slot}
                        end
                    elseif isQuiverBag then
                        quiverEmptyCount = quiverEmptyCount + 1
                        if not firstQuiverEmptySlot then
                            firstQuiverEmptySlot = {bagID = bagID, slot = slot}
                        end
                    elseif isReagentBag then
                        reagentEmptyCount = reagentEmptyCount + 1
                        if not firstReagentEmptySlot then
                            firstReagentEmptySlot = {bagID = bagID, slot = slot}
                        end
                    else
                        emptyCount = emptyCount + 1
                        if not firstEmptySlot then
                            firstEmptySlot = {bagID = bagID, slot = slot}
                        end
                    end
                end
            end
        end
    end

    -- Live view: empty counts come from live data (accurate even if the scan cache is
    -- stale), through the same function IncrementalUpdate uses
    if not isViewingCached then
        local emptyBag, emptySlot, soulBag, soulSlot, quiverBag, quiverSlot, reagentBag, reagentSlot
        emptyCount, emptyBag, emptySlot, soulEmptyCount, soulBag, soulSlot,
            quiverEmptyCount, quiverBag, quiverSlot,
            reagentEmptyCount, reagentBag, reagentSlot = self:CountLiveEmptySlots(bagsToShow)
        firstEmptySlot = emptyBag and {bagID = emptyBag, slot = emptySlot} or nil
        firstSoulEmptySlot = soulBag and {bagID = soulBag, slot = soulSlot} or nil
        firstQuiverEmptySlot = quiverBag and {bagID = quiverBag, slot = quiverSlot} or nil
        firstReagentEmptySlot = reagentBag and {bagID = reagentBag, slot = reagentSlot} or nil
    end

    -- The Reagent pseudo item wears the reagent bag's own icon (saved with the bag, so
    -- it is there for another character's saved bags too)
    if firstReagentEmptySlot then
        local reagentBagData = bags[firstReagentEmptySlot.bagID]
        firstReagentEmptySlot.texture = reagentBagData and reagentBagData.containerTexture
    end

    return items, emptyCount, firstEmptySlot, soulEmptyCount, firstSoulEmptySlot, quiverEmptyCount, firstQuiverEmptySlot,
        reagentEmptyCount, firstReagentEmptySlot
end

-- Live free-slot counts behind the category view's Empty / Soul / Quiver pseudo items,
-- taken over exactly the containers a full rebuild rendered (its bagsToShow).
--
-- The full rebuild and both frames' IncrementalUpdate all count through here. They
-- used to keep their own loops, and the copies drifted: the bank's incremental loop
-- walked BANK_MAIN_BAG..BANK_BAG_MAX instead of the rendered containers, so on clients
-- where container -1 is not part of the bank view it added that container's free
-- slots to Empty on every deposit, and the bag loop disagreed with the rebuild about
-- profession bags. One function, one container list: the count can no longer change
-- just because a different path computed it.
--
-- Keyring and reagent bag free slots are never Empty (reagent slots only take
-- reagents; the keyring only takes keys). Reagent bag free slots are counted on
-- their own for the Reagent pseudo item; keyring slots are not counted at all.
-- Profession bags count as Empty, as they always have on a rebuild.
--
-- Returns emptyCount, firstEmptyBagID, firstEmptySlot, soulEmptyCount,
-- firstSoulBagID, firstSoulSlot, quiverEmptyCount, firstQuiverBagID, firstQuiverSlot,
-- reagentEmptyCount, firstReagentBagID, firstReagentSlot.
-- Plain values rather than {bagID, slot} tables: IncrementalUpdate runs per bag
-- event and must not allocate (Rule 2).
--
-- The bag TYPE is asked of BagClassifier live, not read from the bagsToShow entry's
-- isSoulBag/isQuiverBag flags. Those flags date from the last rebuild, and swapping a
-- soul bag or quiver for a regular bag of the same size does not change the capacity
-- signature, so no rebuild refreshes them.
function LayoutEngine:CountLiveEmptySlots(bagsToShow)
    local emptyCount, soulEmptyCount, quiverEmptyCount, reagentEmptyCount = 0, 0, 0, 0
    local firstEmptyBagID, firstEmptySlot
    local firstSoulBagID, firstSoulSlot
    local firstQuiverBagID, firstQuiverSlot
    local firstReagentBagID, firstReagentSlot

    local BagClassifier = ns:GetModule("BagFrame.BagClassifier")
    local GetContainerNumSlots = C_Container.GetContainerNumSlots
    -- Only "is this slot empty?" is asked: GetContainerItemID answers it without
    -- building an info table per slot. Fall back to the info call on a client without it.
    local SlotItem = C_Container.GetContainerItemID or C_Container.GetContainerItemInfo

    for _, bagInfo in ipairs(bagsToShow) do
        if not bagInfo.isKeyring then
            local bagID = bagInfo.bagID
            local isReagentBag = bagInfo.isReagentBag
            -- The reagent bag is a fixed slot, so it needs no live type check
            local isSoulBag, isQuiverBag
            if not isReagentBag then
                if BagClassifier then
                    local bagType = BagClassifier:GetBagType(bagID)
                    isSoulBag = (bagType == "soul")
                    isQuiverBag = (bagType == "quiver" or bagType == "ammo")
                else
                    isSoulBag = bagInfo.isSoulBag
                    isQuiverBag = bagInfo.isQuiverBag
                end
            end

            local numSlots = GetContainerNumSlots(bagID)
            if numSlots and numSlots > 0 then
                for slot = 1, numSlots do
                    if SlotItem(bagID, slot) == nil then
                        if isReagentBag then
                            reagentEmptyCount = reagentEmptyCount + 1
                            if not firstReagentBagID then
                                firstReagentBagID, firstReagentSlot = bagID, slot
                            end
                        elseif isSoulBag then
                            soulEmptyCount = soulEmptyCount + 1
                            if not firstSoulBagID then
                                firstSoulBagID, firstSoulSlot = bagID, slot
                            end
                        elseif isQuiverBag then
                            quiverEmptyCount = quiverEmptyCount + 1
                            if not firstQuiverBagID then
                                firstQuiverBagID, firstQuiverSlot = bagID, slot
                            end
                        else
                            emptyCount = emptyCount + 1
                            if not firstEmptyBagID then
                                firstEmptyBagID, firstEmptySlot = bagID, slot
                            end
                        end
                    end
                end
            end
        end
    end

    return emptyCount, firstEmptyBagID, firstEmptySlot, soulEmptyCount, firstSoulBagID, firstSoulSlot,
        quiverEmptyCount, firstQuiverBagID, firstQuiverSlot,
        reagentEmptyCount, firstReagentBagID, firstReagentSlot
end

-- True when BuildCategorySections would give this pseudo category ("Empty", "Soul",
-- "Quiver") a section: the category is enabled and in the order list. A pseudo button
-- only ever exists for an enabled category, so IncrementalUpdate must ask this before
-- treating "count > 0 but no button" as a layout change -- otherwise a disabled
-- category reads as permanently out of date and every bag event forces a rebuild.
-- Callers check it only when count > 0 and no button exists (an existing button proves
-- the category is enabled), so the short order walk runs only while a category with
-- free slots is disabled -- and allocates nothing.
function LayoutEngine:IsPseudoCategoryEnabled(categoryId)
    local CategoryManager = ns:GetModule("CategoryManager")
    if not CategoryManager then return false end
    local categories = CategoryManager:GetCategories()
    local def = categories.definitions and categories.definitions[categoryId]
    if not (def and def.enabled) then return false end
    for _, id in ipairs(categories.order or {}) do
        if id == categoryId then return true end
    end
    return false
end

-- Whether a pseudo category needs a button for this count: the same test
-- BuildCategorySections applies (count > 0 and the category is enabled).
function LayoutEngine:PseudoNeedsButton(categoryId, count, buttonExists)
    if count <= 0 then return false end
    return buttonExists or self:IsPseudoCategoryEnabled(categoryId)
end

-- Repaint an existing Empty / Soul / Quiver pseudo button in place: new count, and
-- the first free slot it routes clicks and drops to. Both frames' IncrementalUpdate
-- use this; keep it in step with the pseudo-item fields BuildCategorySections sets.
-- texture (optional): the Reagent button wears its bag's icon, and swapping in a
-- reagent bag of the same size does not rebuild the layout, so the icon is passed in.
function LayoutEngine:UpdatePseudoButton(button, count, bagID, slot, texture)
    if not button then return end
    SetItemButtonCount(button, count)
    local itemData = button.itemData
    if itemData then
        itemData.emptyCount = count
        itemData.count = count
        if texture and itemData.texture ~= texture then
            itemData.texture = texture
            SetItemButtonTexture(button, texture)
        end
        if bagID then
            itemData.bagID = bagID
            itemData.slot = slot
            button.wrapper:SetID(bagID)
            button:SetID(slot)
        end
    end
end

-- Build category sections from items
-- Returns { { categoryId, categoryName, categoryIcon, items = {} }, ... }
-- Groups with merge enabled show as single sections instead of individual categories
-- emptyCount: number of empty slots to show in "Empty" category
-- firstEmptySlot: {bagID, slot} of first empty slot for click handling
-- soulEmptyCount: number of soul bag empty slots
-- firstSoulEmptySlot: {bagID, slot} of first soul bag empty slot
-- reagentEmptyCount: number of reagent bag empty slots (shown in the Empty section)
-- firstReagentEmptySlot: {bagID, slot, texture} of first reagent bag empty slot
function LayoutEngine:BuildCategorySections(items, isViewingCached, emptyCount, firstEmptySlot, soulEmptyCount, firstSoulEmptySlot, forceSoulVisible, quiverEmptyCount, firstQuiverEmptySlot, reagentEmptyCount, firstReagentEmptySlot)
    local CategoryManager = ns:GetModule("CategoryManager")
    if not CategoryManager then
        return {{ categoryId = "All", categoryName = "All Items", categoryIcon = nil, items = items }}
    end

    local Database = ns:GetModule("Database")
    local mergedGroups = Database and Database:GetSetting("mergedGroups") or {}

    local categories = CategoryManager:GetCategories()
    local order = categories.order or {}

    -- Build category order index map for sorting
    local categoryOrderIndex = {}
    for i, catId in ipairs(order) do
        categoryOrderIndex[catId] = i
    end

    local sectionMap = {}
    local sections = {}
    local groupMap = {}  -- For merged groups

    for _, categoryId in ipairs(order) do
        local def = categories.definitions[categoryId]
        if def and def.enabled then
            local groupName = def.group
            local isGroupMerged = groupName and groupName ~= "" and mergedGroups[groupName]

            if isGroupMerged then
                -- This group is merged - combine categories into single section
                if groupMap[groupName] then
                    -- Add to existing group section
                    sectionMap[categoryId] = groupMap[groupName]
                else
                    -- Create new group section (use localized group name)
                    local localizedGroupName = ns.DefaultCategories:GetLocalizedGroupName(groupName)
                    local section = {
                        categoryId = "group_" .. groupName,
                        categoryName = localizedGroupName,
                        categoryIcon = def.icon,
                        items = {},
                        hideControls = def.hideControls,
                        isGroup = true,
                        group = groupName,
                    }
                    groupMap[groupName] = section
                    sectionMap[categoryId] = section
                    table.insert(sections, section)
                end
            else
                -- Category is not in a merged group - show as individual section
                -- Use localized name for built-in categories
                local displayName = def.isBuiltIn
                    and ns.DefaultCategories:GetLocalizedName(categoryId, def.name)
                    or def.name
                local section = {
                    categoryId = categoryId,
                    categoryName = displayName,
                    categoryIcon = def.icon,
                    items = {},
                    hideControls = def.hideControls,
                    group = groupName,  -- Include group for layout calculations
                }
                sectionMap[categoryId] = section
                table.insert(sections, section)
            end
        end
    end

    -- Categorize each item and store category order index for merged group sorting
    local soulCategoryEnabled = sectionMap["Soul"] ~= nil
    local quiverCategoryEnabled = sectionMap["Quiver"] ~= nil
    local hideSoulItems = not forceSoulVisible and Database and Database:GetSetting("hideSoulItems")
    for _, item in ipairs(items) do
        -- Quiver/ammo bag items go to the Quiver section when that category is enabled
        if quiverCategoryEnabled and item.isInQuiverBag then
            local quiverSection = sectionMap["Quiver"]
            if quiverSection then
                item.categoryOrderIndex = categoryOrderIndex["Quiver"] or 999
                table.insert(quiverSection.items, item)
            end
        -- Soul bag items go to the Soul section when that category is enabled
        elseif soulCategoryEnabled and item.isInSoulBag then
            -- Add soul bag items to the Soul section (unless hidden by footer toggle)
            if not hideSoulItems then
                local soulSection = sectionMap["Soul"]
                if soulSection then
                    item.categoryOrderIndex = categoryOrderIndex["Soul"] or 999
                    table.insert(soulSection.items, item)
                end
            end
        else
            local categoryId = CategoryManager:CategorizeItem(item.itemData, item.bagID, item.slot, isViewingCached)
            local section = sectionMap[categoryId]
            if section then
                -- Store category order index for sorting within merged groups
                item.categoryOrderIndex = categoryOrderIndex[categoryId] or 999
                table.insert(section.items, item)
            elseif sectionMap["Miscellaneous"] then
                item.categoryOrderIndex = categoryOrderIndex["Miscellaneous"] or 999
                table.insert(sectionMap["Miscellaneous"].items, item)
            end
        end
    end

    -- Add pseudo-item to "Empty" category if there are empty slots
    emptyCount = emptyCount or 0
    if emptyCount > 0 and sectionMap["Empty"] and firstEmptySlot then
        local emptySection = sectionMap["Empty"]
        -- Create a pseudo-item representing empty slots
        -- Use real bagID/slot so the button template's click handler works
        local emptyItem = {
            bagID = firstEmptySlot.bagID,
            slot = firstEmptySlot.slot,
            itemData = {
                bagID = firstEmptySlot.bagID,
                slot = firstEmptySlot.slot,
                isEmptySlots = true,
                pseudoOrder = 1,  -- before Reagent (CategorySortComparator)
                emptyCount = emptyCount,
                texture = "Interface\\PaperDoll\\UI-PaperDoll-Slot-Bag",
                count = emptyCount,
                name = "Empty Slots",
            },
        }
        table.insert(emptySection.items, emptyItem)
    end

    -- Add pseudo-item for free reagent bag slots right after it, in the same "Empty"
    -- section. Reagent slots only take reagents, so they are not part of Empty's count.
    reagentEmptyCount = reagentEmptyCount or 0
    if reagentEmptyCount > 0 and sectionMap["Empty"] and firstReagentEmptySlot then
        local reagentItem = {
            bagID = firstReagentEmptySlot.bagID,
            slot = firstReagentEmptySlot.slot,
            itemData = {
                bagID = firstReagentEmptySlot.bagID,
                slot = firstReagentEmptySlot.slot,
                isEmptySlots = true,
                isReagentSlots = true,
                pseudoOrder = 2,  -- after Empty (CategorySortComparator)
                emptyCount = reagentEmptyCount,
                texture = firstReagentEmptySlot.texture or "Interface\\PaperDoll\\UI-PaperDoll-Slot-Bag",
                count = reagentEmptyCount,
                name = "Reagent Bag Slots",
            },
        }
        table.insert(sectionMap["Empty"].items, reagentItem)
    end

    -- Add pseudo-item to "Soul" category if there are soul bag empty slots
    soulEmptyCount = soulEmptyCount or 0
    if soulEmptyCount > 0 and sectionMap["Soul"] and firstSoulEmptySlot then
        local soulSection = sectionMap["Soul"]
        -- Create a pseudo-item representing soul bag empty slots
        local soulItem = {
            bagID = firstSoulEmptySlot.bagID,
            slot = firstSoulEmptySlot.slot,
            itemData = {
                bagID = firstSoulEmptySlot.bagID,
                slot = firstSoulEmptySlot.slot,
                isEmptySlots = true,
                isSoulSlots = true,
                emptyCount = soulEmptyCount,
                texture = "Interface\\AddOns\\GudaBags\\Assets\\soul.png",
                count = soulEmptyCount,
                name = "Soul Bag Slots",
            },
        }
        table.insert(soulSection.items, soulItem)
    end

    -- Add pseudo-item to "Quiver" category if there are quiver/ammo bag empty slots
    quiverEmptyCount = quiverEmptyCount or 0
    if quiverEmptyCount > 0 and sectionMap["Quiver"] and firstQuiverEmptySlot then
        local quiverSection = sectionMap["Quiver"]
        -- Create a pseudo-item representing quiver/ammo bag empty slots
        local quiverItem = {
            bagID = firstQuiverEmptySlot.bagID,
            slot = firstQuiverEmptySlot.slot,
            itemData = {
                bagID = firstQuiverEmptySlot.bagID,
                slot = firstQuiverEmptySlot.slot,
                isEmptySlots = true,
                isQuiverSlots = true,
                emptyCount = quiverEmptyCount,
                texture = "Interface\\AddOns\\GudaBags\\Assets\\quiver.png",
                count = quiverEmptyCount,
                name = "Quiver/Ammo Slots",
            },
        }
        table.insert(quiverSection.items, quiverItem)
    end

    -- Group identical items into single slots with combined count (if setting enabled)
    local shouldGroup = self:ShouldGroupItems()
    if shouldGroup then
        for _, section in ipairs(sections) do
            local itemsByID = {}  -- { [itemID] = { items } }
            local itemOrder = {}  -- Track order of first occurrence

            for _, item in ipairs(section.items) do
                local itemID = item.itemData and item.itemData.itemID
                if itemID then
                    if not itemsByID[itemID] then
                        itemsByID[itemID] = {}
                        table.insert(itemOrder, itemID)
                    end
                    table.insert(itemsByID[itemID], item)
                else
                    -- Items without itemID (like pseudo-items) go through as-is
                    if not itemsByID["_noID"] then
                        itemsByID["_noID"] = {}
                        table.insert(itemOrder, "_noID")
                    end
                    table.insert(itemsByID["_noID"], item)
                end
            end

            -- Rebuild section items with grouped items
            local newItems = {}
            for _, itemID in ipairs(itemOrder) do
                local items = itemsByID[itemID]
                if itemID == "_noID" then
                    -- Pass through items without itemID unchanged
                    for _, item in ipairs(items) do
                        table.insert(newItems, item)
                    end
                elseif #items == 1 then
                    -- Single item, no grouping needed
                    table.insert(newItems, items[1])
                else
                    -- Multiple identical items - consolidate into one
                    local firstItem = items[1]
                    local totalCount = 0
                    local locations = {}

                    for _, item in ipairs(items) do
                        totalCount = totalCount + (item.itemData.count or 1)
                        table.insert(locations, {
                            bagID = item.bagID,
                            slot = item.slot,
                        })
                    end

                    local consolidatedItem = {
                        bagID = firstItem.bagID,
                        slot = firstItem.slot,
                        categoryOrderIndex = firstItem.categoryOrderIndex,
                        itemData = {
                            bagID = firstItem.bagID,
                            slot = firstItem.slot,
                            itemID = itemID,
                            link = firstItem.itemData.link,
                            texture = firstItem.itemData.texture,
                            count = totalCount,
                            quality = firstItem.itemData.quality,
                            name = firstItem.itemData.name,
                            itemType = firstItem.itemData.itemType,
                            itemSubType = firstItem.itemData.itemSubType,
                            classID = firstItem.itemData.classID,
                            subClassID = firstItem.itemData.subClassID,
                            -- Carried so the "Item Level" sort still works on
                            -- grouped stacks; it is constant per itemID, so the
                            -- first item's value describes the whole group.
                            itemLevel = firstItem.itemData.itemLevel,
                            -- Display/search fields, also constant per itemID. Without
                            -- them a grouped stack lost its quest border and "?" icon,
                            -- the unusable overlay and the crafting-quality pip, and
                            -- fell out of usable/openable/lvl:/s: searches. Per-slot
                            -- state (locked, location, count) stays out on purpose.
                            itemMinLevel = firstItem.itemData.itemMinLevel,
                            equipSlot = firstItem.itemData.equipSlot,
                            maxStack = firstItem.itemData.maxStack,
                            isUsable = firstItem.itemData.isUsable,
                            isQuestItem = firstItem.itemData.isQuestItem,
                            isQuestStarter = firstItem.itemData.isQuestStarter,
                            hasSpecialProperties = firstItem.itemData.hasSpecialProperties,
                            hasDuration = firstItem.itemData.hasDuration,
                            isOpenable = firstItem.itemData.isOpenable,
                            isBound = firstItem.itemData.isBound,
                            hasNoValue = firstItem.itemData.hasNoValue,
                            craftingQualityAtlas = firstItem.itemData.craftingQualityAtlas,
                            -- dataPending deliberately NOT copied: IncrementalUpdate
                            -- repaints a pending button from one slot's record, which
                            -- would change how grouped stacks take that path.
                            isGroupedStack = true,
                            groupedLocations = locations,
                        },
                    }
                    table.insert(newItems, consolidatedItem)
                end
            end
            section.items = newItems
        end
    end

    -- Remove empty sections (but keep empty custom categories so users can see them)
    local nonEmptySections = {}
    for _, section in ipairs(sections) do
        local def = categories.definitions[section.categoryId]
        local isCustomCategory = def and not def.isBuiltIn and not section.isGroup
        -- Also keep Empty/Soul/Quiver category if it has items (empty slots)
        local isEmptyCategory = section.categoryId == "Empty" and #section.items > 0
        local isSoulCategory = section.categoryId == "Soul" and #section.items > 0
        local isQuiverCategory = section.categoryId == "Quiver" and #section.items > 0
        if #section.items > 0 or isCustomCategory or isEmptyCategory or isSoulCategory or isQuiverCategory then
            table.insert(nonEmptySections, section)
        end
    end

    return nonEmptySections
end

-- Categories an item can be dragged into that currently have no items in
-- `sections` (the output of BuildCategorySections), in category order. Shown by
-- the CategoryFlyout bar beside the bag while an item is dragged in category
-- view. Returns a list of { categoryId, name, icon }. Drag-time only (not a hot
-- path).
function LayoutEngine:GetEmptyDropTargetCategories(sections)
    local result = {}
    local CategoryManager = ns:GetModule("CategoryManager")
    if not CategoryManager or not sections then return result end

    local categories = CategoryManager:GetCategories()
    local order = categories.order or {}

    -- Build set of categoryIds that already have items
    local populatedCategories = {}
    for _, section in ipairs(sections) do
        if #section.items > 0 then
            populatedCategories[section.categoryId] = true
            -- For merged groups, mark all member categories as populated
            if section.isGroup and section.group then
                for _, catId in ipairs(order) do
                    local catDef = categories.definitions[catId]
                    if catDef and catDef.group == section.group then
                        populatedCategories[catId] = true
                    end
                end
            end
        end
    end

    for _, categoryId in ipairs(order) do
        local def = categories.definitions[categoryId]
        if def and def.enabled
            and not populatedCategories[categoryId]
            and not def.hideControls
            and not def.isFallback
            and not def.isEquipSet
            and categoryId ~= "Recent"
            and categoryId ~= "Home"
            and categoryId ~= "Empty"
            and categoryId ~= "Soul"
            and categoryId ~= "Quiver"
            and categoryId ~= "Keyring"
            and categoryId ~= "Soul Bag"
            and categoryId ~= "Quiver Bag" then

            local displayName = def.isBuiltIn
                and ns.DefaultCategories:GetLocalizedName(categoryId, def.name)
                or def.name

            result[#result + 1] = { categoryId = categoryId, name = displayName, icon = def.icon }
        end
    end
    return result
end

-- Set by SortCategoryItems immediately before each table.sort. Module-level so
-- the sort does not allocate a fresh closure for every section on every pass.
--
-- Driven by the "categoryPriority" setting, which is the category VIEW's own
-- ordering. The similarly named "sortPriority" belongs to Sorting/SortEngine
-- and decides where items physically end up in the bags; the two were one
-- setting until they were split, so do not re-merge them.
local currentCategoryPriority = "default"
local currentIsMergedGroup = false

-- classID, subClassID, itemLevel and quality are all already on itemData
-- (ItemScanner:ScanSlot), including for cached characters, whose slot tables
-- come back out of SavedVariables intact. Reading them here instead of calling
-- GetItemInfo also lets them self-heal: GET_ITEM_INFO_RECEIVED re-runs the scan
-- and writes fresh data back, where a sort-key cache keyed by itemID would keep
-- serving the placeholder classID for the rest of the session.
local function CategorySortComparator(a, b)
    -- For merged groups, sort by category order first
    if currentIsMergedGroup then
        local aOrder = a.categoryOrderIndex or 999
        local bOrder = b.categoryOrderIndex or 999
        if aOrder ~= bOrder then
            return aOrder < bOrder
        end
    end

    local aData = a.itemData
    local bData = b.itemData

    -- Empty and Reagent share the Empty section; pseudoOrder keeps Reagent after
    -- Empty without leaning on their (English, unlocalized) names
    local aPseudo, bPseudo = aData.pseudoOrder, bData.pseudoOrder
    if aPseudo and bPseudo and aPseudo ~= bPseudo then
        return aPseudo < bPseudo
    end

    -- Pseudo slots (Empty/Soul/Quiver/Reagent) carry no itemID and no class.
    -- They have always skipped the class/subclass comparison, so keeping that
    -- guard leaves their position within the section unchanged.
    local bothTyped = aData.itemID ~= nil and bData.itemID ~= nil

    local aQuality = aData.quality or 0
    local bQuality = bData.quality or 0
    local aLevel = aData.itemLevel or 0
    local bLevel = bData.itemLevel or 0
    local aClass = aData.classID or 15  -- Default to Miscellaneous
    local bClass = bData.classID or 15
    local aSub = aData.subClassID or 0
    local bSub = bData.subClassID or 0

    if currentCategoryPriority == "type" then
        -- Type first, quality second, so an epic and a rare gem of the same cut
        -- stay adjacent instead of being split across separate quality blocks.
        if bothTyped then
            if aClass ~= bClass then return aClass < bClass end
            if aSub ~= bSub then return aSub < bSub end
        end
        if aQuality ~= bQuality then return aQuality > bQuality end
        if aLevel ~= bLevel then return aLevel > bLevel end
    elseif currentCategoryPriority == "ilvl" then
        -- Item level first (higher first)
        if aLevel ~= bLevel then return aLevel > bLevel end
        if aQuality ~= bQuality then return aQuality > bQuality end
    elseif currentCategoryPriority == "quality" then
        -- Quality first (higher first), then item level
        if aQuality ~= bQuality then return aQuality > bQuality end
        if aLevel ~= bLevel then return aLevel > bLevel end
    else
        -- Default: quality first, then class/subclass, then ilvl
        if aQuality ~= bQuality then return aQuality > bQuality end
    end

    -- "type" already applied class/subclass above, where they decide the order
    -- outright; reaching here in that mode means both are equal.
    if bothTyped and currentCategoryPriority ~= "type" then
        if aClass ~= bClass then
            return aClass < bClass
        end
        if aSub ~= bSub then
            return aSub < bSub
        end
        if currentCategoryPriority == "default" then
            if aLevel ~= bLevel then return aLevel > bLevel end
        end
    end

    -- Item type (fallback for items without classID)
    local aType = aData.itemType or ""
    local bType = bData.itemType or ""
    if aType ~= bType then
        return aType < bType
    end

    -- Item subtype
    local aSubType = aData.itemSubType or ""
    local bSubType = bData.itemSubType or ""
    if aSubType ~= bSubType then
        return aSubType < bSubType
    end

    -- Item ID
    local aID = aData.itemID or 0
    local bID = bData.itemID or 0
    if aID ~= bID then
        return aID < bID
    end

    -- Name
    local aName = aData.name or ""
    local bName = bData.name or ""
    if aName ~= bName then
        return aName < bName
    end

    -- Stack count (higher stacks first)
    return (aData.count or 1) > (bData.count or 1)
end

-- Sort items within a category section
-- For merged groups, items are sorted by category order first to maintain category grouping
function LayoutEngine:SortCategoryItems(items, isMergedGroup)
    local Database = ns:GetModule("Database")
    currentCategoryPriority = Database:GetSetting("categoryPriority") or "default"
    currentIsMergedGroup = isMergedGroup and true or false

    table.sort(items, CategorySortComparator)
end

-- Calculate gap between category blocks based on icon size
local function GetCategoryBlockGap(iconSize)
    if iconSize < Constants.CATEGORY_ICON_SIZE_THRESHOLD then
        return Constants.CATEGORY_GAP_SMALL_ICONS
    else
        return Constants.CATEGORY_GAP_LARGE_ICONS
    end
end

-- Shared layout iteration for both FrameSize and Positions
-- Calls visitor(section, blockCols, blockRows, blockWidth, blockHeight, x, y) for each block
local function IterateCategoryLayout(sections, settings, visitor)
    local columns = settings.columns
    local iconSize = settings.iconSize
    local spacing = settings.spacing
    local blockGap = GetCategoryBlockGap(iconSize)
    local totalWidth = (iconSize * columns) + (spacing * (columns - 1))

    local currentX = 0
    local currentY = 0
    local rowMaxHeight = 0
    local lastGroup = nil

    for _, section in ipairs(sections) do
        if #section.items > 0 then
            if section.group ~= lastGroup and currentX > 0 then
                currentX = 0
                currentY = currentY + rowMaxHeight
                rowMaxHeight = 0
            end
            lastGroup = section.group

            local blockCols = math.min(#section.items, columns)
            local blockRows = math.ceil(#section.items / columns)
            local blockWidth = (blockCols * iconSize) + (math.max(0, blockCols - 1) * spacing)
            local blockHeight = CATEGORY_HEADER_HEIGHT + (blockRows * iconSize) + (math.max(0, blockRows - 1) * spacing) + 5

            if currentX > 0 and currentX + blockWidth > totalWidth then
                currentX = 0
                currentY = currentY + rowMaxHeight
                rowMaxHeight = 0
            end

            visitor(section, blockCols, blockRows, blockWidth, blockHeight, currentX, currentY)

            if blockHeight > rowMaxHeight then rowMaxHeight = blockHeight end
            currentX = currentX + blockWidth + blockGap
        end
    end

    return currentY + rowMaxHeight
end

-- Calculate frame size for category view
function LayoutEngine:CalculateCategoryFrameSize(sections, settings)
    local showSearchBar = settings.showSearchBar
    local showFilterChips = settings.showFilterChips
    local showFooter = settings.showFooter
    local columns = settings.columns
    local iconSize = settings.iconSize
    local spacing = settings.spacing

    local contentHeight = IterateCategoryLayout(sections, settings, function() end)
    if contentHeight < iconSize then contentHeight = iconSize end

    local totalWidth = (iconSize * columns) + (spacing * (columns - 1))
    local searchBarHeight = showSearchBar and ((settings.searchBarHeight or (Constants.FRAME.SEARCH_BAR_HEIGHT + ((showFilterChips and Constants.FRAME.CHIP_STRIP_HEIGHT + 1) or 0))) + 4) or 0
    local dynFooterHeight = settings.footerHeight or Constants.FRAME.FOOTER_HEIGHT
    local footerHeight = showFooter and (dynFooterHeight + Constants.FRAME.PADDING + 3) or Constants.FRAME.PADDING

    local frameWidth = math.max(totalWidth + (Constants.FRAME.PADDING * 2), Constants.FRAME.MIN_WIDTH)
    local frameHeight = math.max(
        contentHeight + (settings.headerHeight or Constants.FRAME.TITLE_HEIGHT) + searchBarHeight + footerHeight + Constants.FRAME.PADDING + 4,
        Constants.FRAME.MIN_HEIGHT
    )

    return frameWidth, frameHeight
end

-- Calculate positions for category view
-- Returns { headers = { {section, x, y, width} }, items = { {item, x, y} } }
function LayoutEngine:CalculateCategoryPositions(sections, settings)
    local iconSize = settings.iconSize
    local spacing = settings.spacing

    local result = {
        headers = {},
        items = {},
    }

    local sortSelf = self
    IterateCategoryLayout(sections, settings, function(section, blockCols, blockRows, blockWidth, blockHeight, x, y)
        sortSelf:SortCategoryItems(section.items, section.isGroup)

        table.insert(result.headers, {
            section = section,
            x = x,
            y = -y,
            width = blockWidth,
        })

        local itemStartY = y + CATEGORY_HEADER_HEIGHT
        local col = 0
        local row = 0
        for _, item in ipairs(section.items) do
            table.insert(result.items, {
                item = item,
                x = x + (col * (iconSize + spacing)),
                y = -(itemStartY + (row * (iconSize + spacing))),
                categoryId = section.categoryId,
            })

            col = col + 1
            if col >= settings.columns then
                col = 0
                row = row + 1
            end
        end
    end)

    return result
end

function LayoutEngine:GetCategoryHeaderHeight()
    return CATEGORY_HEADER_HEIGHT
end

-------------------------------------------------
-- Split View Support
-------------------------------------------------

local SPLIT = Constants.SPLIT_VIEW

-- Get display info (name, icon) for a bag
function LayoutEngine:GetBagDisplayInfo(bagID, bagData, isViewingCached)
    local L = ns.L
    local name, icon

    -- Primary bags with known identities
    if bagID == Constants.PLAYER_BAG_MIN then
        name = L["BAG_NAME_BACKPACK"]
        icon = 130716 -- Interface\\Icons\\INV_Misc_Bag_07_Green (backpack)
    elseif bagID == Constants.BANK_MAIN_BAG then
        name = L["BAG_NAME_BANK"]
        icon = 130716
    elseif bagID == Constants.KEYRING_BAG_ID then
        name = L["BAG_NAME_KEYRING"]
        icon = 134237 -- Interface\\Icons\\INV_Misc_Key_04
    elseif Constants.REAGENT_BAG and bagID == Constants.REAGENT_BAG then
        name = L["BAG_NAME_REAGENT_BAG"]
        icon = 4548860 -- Reagent bag icon
    else
        -- Equipped bag - get info from containerItemID
        local containerItemID = bagData and bagData.containerItemID
        if containerItemID then
            local itemName, _, _, _, _, _, _, _, _, itemIcon = GetItemInfo(containerItemID)
            name = itemName
            icon = itemIcon or (C_Item.GetItemIconByID and C_Item.GetItemIconByID(containerItemID))
        end

        -- Fallback: try inventory slot for live bags
        if not name and not isViewingCached then
            -- IsPlayerBagID, not 1..PLAYER_BAG_MAX: that range stops at 4 and so
            -- skips Retail's reagent bag, leaving invSlot nil and this fallback
            -- silently unable to name it.
            local invSlot = nil
            if (bagID >= 1 and Constants.IsPlayerBagID(bagID)) or
               (bagID >= Constants.BANK_BAG_MIN and bagID <= Constants.BANK_BAG_MAX) then
                invSlot = C_Container.ContainerIDToInventoryID(bagID)
            end
            if invSlot then
                local itemID = GetInventoryItemID("player", invSlot)
                if itemID then
                    local itemName, _, _, _, _, _, _, _, _, itemIcon = GetItemInfo(itemID)
                    name = itemName
                    icon = itemIcon
                end
            end
        end

        -- Final fallback
        if not name then
            name = string.format("Bag %d", bagID)
        end
    end

    return { name = name, icon = icon }
end

-- Classify bags for split view into primary (full-width top), regular (multi-column), special (full-width bottom)
local function ClassifyBagsForSplitView(bagsToShow, bags, isViewingCached, settings)
    local BagClassifier = ns:GetModule("BagFrame.BagClassifier")
    local Database = ns:GetModule("Database")
    local fullWidthBackpack = Database:GetSetting("splitFullWidthBackpack") ~= false
    local fullWidthReagent = Database:GetSetting("splitFullWidthReagent") ~= false
    local fullWidthKeyring = Database:GetSetting("splitFullWidthKeyring") ~= false

    local primary = {}   -- Full-width at top (backpack, main bank)
    local regular = {}   -- Multi-column grid
    local special = {}   -- Full-width at bottom (keyring, reagent, soul, quiver, ammo, profession bags)

    for _, bagInfo in ipairs(bagsToShow) do
        local bagID = bagInfo.bagID
        local bagData = bags[bagID]

        -- Skip bags with no slots
        if bagData and bagData.numSlots and bagData.numSlots > 0 then
            if bagID == Constants.PLAYER_BAG_MIN or bagID == Constants.BANK_MAIN_BAG then
                if fullWidthBackpack then
                    table.insert(primary, bagInfo)
                else
                    table.insert(regular, bagInfo)
                end
            elseif bagInfo.isReagentBag then
                if fullWidthReagent then
                    table.insert(special, bagInfo)
                else
                    table.insert(regular, bagInfo)
                end
            elseif bagInfo.isKeyring then
                if fullWidthKeyring then
                    table.insert(special, bagInfo)
                else
                    table.insert(regular, bagInfo)
                end
            elseif bagInfo.isSoulBag then
                table.insert(special, bagInfo)
            else
                -- Check bag type for profession/quiver/ammo bags
                local bagType = "regular"
                if BagClassifier then
                    bagType = BagClassifier:GetBagTypeForBag(bagID, bagData, isViewingCached)
                end
                if bagType ~= "regular" then
                    table.insert(special, bagInfo)
                else
                    table.insert(regular, bagInfo)
                end
            end
        elseif not bagData and not isViewingCached then
            -- Live bag with no data yet - check if it has slots
            local numSlots = C_Container.GetContainerNumSlots(bagID)
            if numSlots and numSlots > 0 then
                if bagID == Constants.PLAYER_BAG_MIN or bagID == Constants.BANK_MAIN_BAG then
                    if fullWidthBackpack then
                        table.insert(primary, bagInfo)
                    else
                        table.insert(regular, bagInfo)
                    end
                else
                    table.insert(regular, bagInfo)
                end
            end
        end
    end

    return primary, regular, special
end

-- Build split view layout
-- Returns { sections = { {bagInfo, bagID, displayInfo, columns, rows, x, y, headerY, slotsStartY, isFullWidth} }, contentWidth, contentHeight }
function LayoutEngine:BuildSplitViewLayout(bagsToShow, bags, settings, isViewingCached)
    local iconSize = settings.iconSize
    local spacing = settings.spacing
    local columns = settings.columns

    local primary, regular, special = ClassifyBagsForSplitView(bagsToShow, bags, isViewingCached, settings)

    local splitColumns = settings.splitColumns or 2
    local contentWidth = (iconSize * columns) + (spacing * (columns - 1))
    local blockColumns = math.floor(columns / splitColumns)
    local blockWidth = (iconSize * blockColumns) + (spacing * math.max(0, blockColumns - 1))
    local blockGap = (contentWidth - (blockWidth * splitColumns)) / math.max(1, splitColumns - 1)
    if blockGap < SPLIT.BLOCK_GAP then
        blockGap = SPLIT.BLOCK_GAP
        -- Recalculate contentWidth so blocks + gaps fit with proper padding
        contentWidth = (blockWidth * splitColumns) + (blockGap * math.max(0, splitColumns - 1))
    end

    local sections = {}
    local currentY = 0

    -- Helper: add a full-width section
    local function AddFullWidthSection(bagInfo)
        local bagID = bagInfo.bagID
        local bagData = bags[bagID]
        local numSlots = bagData and bagData.numSlots or (not isViewingCached and C_Container.GetContainerNumSlots(bagID) or 0)
        if bagInfo.isKeyring then
            numSlots = self:GetKeyringShownSlots(bagID, bagData, isViewingCached)
        end
        if numSlots <= 0 then return end

        local displayInfo = self:GetBagDisplayInfo(bagID, bagData, isViewingCached)
        local rows = math.ceil(numSlots / columns)
        local sectionHeight = SPLIT.HEADER_HEIGHT + (rows * (iconSize + spacing))

        table.insert(sections, {
            bagInfo = bagInfo,
            bagID = bagID,
            displayInfo = displayInfo,
            columns = columns,
            rows = rows,
            numSlots = numSlots,
            x = 0,
            y = currentY,
            headerY = currentY,
            slotsStartY = currentY - SPLIT.HEADER_HEIGHT,
            isFullWidth = true,
            width = contentWidth,
        })

        currentY = currentY - sectionHeight - SPLIT.BLOCK_SPACING
    end

    -- Primary bags (full-width at top)
    for _, bagInfo in ipairs(primary) do
        AddFullWidthSection(bagInfo)
    end

    -- Regular bags (multi-column grid)
    local col = 0
    local rowStartY = currentY
    local rowMaxHeight = 0

    for _, bagInfo in ipairs(regular) do
        local bagID = bagInfo.bagID
        local bagData = bags[bagID]
        local numSlots = bagData and bagData.numSlots or (not isViewingCached and C_Container.GetContainerNumSlots(bagID) or 0)
        if bagInfo.isKeyring then
            numSlots = self:GetKeyringShownSlots(bagID, bagData, isViewingCached)
        end
        if numSlots > 0 then
            local displayInfo = self:GetBagDisplayInfo(bagID, bagData, isViewingCached)
            local rows = math.ceil(numSlots / blockColumns)
            local blockHeight = SPLIT.HEADER_HEIGHT + (rows * (iconSize + spacing))
            local x = col * (blockWidth + blockGap)

            table.insert(sections, {
                bagInfo = bagInfo,
                bagID = bagID,
                displayInfo = displayInfo,
                columns = blockColumns,
                rows = rows,
                numSlots = numSlots,
                x = x,
                y = rowStartY,
                headerY = rowStartY,
                slotsStartY = rowStartY - SPLIT.HEADER_HEIGHT,
                isFullWidth = false,
                width = blockWidth,
            })

            if blockHeight > rowMaxHeight then
                rowMaxHeight = blockHeight
            end

            col = col + 1
            if col >= splitColumns then
                col = 0
                rowStartY = rowStartY - rowMaxHeight - SPLIT.BLOCK_SPACING
                rowMaxHeight = 0
            end
        end
    end

    -- Complete the last partial row of regular bags
    if col > 0 then
        rowStartY = rowStartY - rowMaxHeight - SPLIT.BLOCK_SPACING
    end
    currentY = rowStartY

    -- Special bags (full-width at bottom)
    for _, bagInfo in ipairs(special) do
        AddFullWidthSection(bagInfo)
    end

    local containerHeight = -currentY
    if containerHeight < 1 then containerHeight = 1 end

    return {
        sections = sections,
        contentWidth = contentWidth,
        contentHeight = containerHeight,
    }
end

-- Calculate frame size for split view
function LayoutEngine:CalculateSplitFrameSize(layout, settings)
    local showSearchBar = settings.showSearchBar
    local showFilterChips = settings.showFilterChips
    local showFooter = settings.showFooter

    local searchBarHeight = showSearchBar and ((settings.searchBarHeight or (Constants.FRAME.SEARCH_BAR_HEIGHT + ((showFilterChips and Constants.FRAME.CHIP_STRIP_HEIGHT + 1) or 0))) + 4) or 0
    local dynFooterHeight = settings.footerHeight or Constants.FRAME.FOOTER_HEIGHT
    local footerHeight = showFooter and (dynFooterHeight + Constants.FRAME.PADDING + 3) or Constants.FRAME.PADDING

    local frameWidth = math.max(layout.contentWidth + (Constants.FRAME.PADDING * 2), Constants.FRAME.MIN_WIDTH)
    local frameHeight = math.max(
        layout.contentHeight + (settings.headerHeight or Constants.FRAME.TITLE_HEIGHT) + searchBarHeight + footerHeight + Constants.FRAME.PADDING + 4,
        Constants.FRAME.MIN_HEIGHT
    )

    return frameWidth, frameHeight
end
