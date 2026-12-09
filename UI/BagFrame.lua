local addonName, ns = ...

local BagFrame = {}
ns:RegisterModule("BagFrame", BagFrame)

local Constants = ns.Constants
local L = ns.L
local Database = ns:GetModule("Database")
local Events = ns:GetModule("Events")
local Font = ns:GetModule("Font")
local BagScanner = ns:GetModule("BagScanner")
local ItemButton = ns:GetModule("ItemButton")
local Footer = ns:GetModule("Footer")
local SearchBar = ns:GetModule("SearchBar")
local Header = ns:GetModule("Header")
local BagClassifier = ns:GetModule("BagFrame.BagClassifier")
local LayoutEngine = ns:GetModule("BagFrame.LayoutEngine")
local BlizzardBags = ns:GetModule("BlizzardBags")
local Utils = ns:GetModule("Utils")

-- WoW: Forever has no global GetItemInfo/GetCoinTextureString; resolved in
-- Compatibility/API.lua.
local GetItemInfo = ns.GetItemInfo
local GetCoinTextureString = ns.GetCoinTextureString
local CategoryHeaderPool = ns:GetModule("CategoryHeaderPool")
local Theme = ns:GetModule("Theme")

local frame
local itemButtons = {}
local categoryHeaders = {}
local isInitialized = false
local viewingCharacter = nil -- nil = current character, or fullName string
local usabilityStale = false -- usability changed while viewing another character

-- Combat lockdown handling
-- ContainerFrameItemButtonTemplate is a secure template that cannot be created during combat
local pendingAction = nil  -- "show" when an in-combat open waits for combat end (see BagFrame:Show), or nil
local combatLockdownRegistered = false

-- Smart auto-open/auto-close state (see SmartAutoOpen / SmartAutoClose below)
local bagsAutoOpened = false   -- Did the addon open the bags for the current interaction?
local inInteraction  = false   -- True between any interaction-open and its matching close

-- Persist-across-close: instead of tearing down all buttons on Hide and fully
-- rebuilding on the next Show (~110ms/cycle, the rapid open/close stutter), we
-- keep the buttons + layout and just hide the frame. A reopen with nothing
-- changed is then near-instant. The retained layout is released (ReleaseHeld)
-- when it goes stale: inventory/settings changed while hidden, or another frame
-- that shares the ItemButton pool (bank/guild bank/mail) opens.
local heldHidden = false        -- frame is hidden but buttons/layout retained
local dirtyWhileHidden = false  -- bags/settings changed since being hidden
local heldFreeSlots = nil       -- live free-slot count when the layout was held

-- Live free slots across carried bags (a handful of API calls). Fast reopen
-- compares this against heldFreeSlots as a safety net: if the bags changed while
-- hidden and no dirty flag caught it, the retained layout is stale.
local function CountLiveFreeSlots()
    local free = 0
    for _, bagID in ipairs(Constants.BAG_IDS) do
        free = free + (C_Container.GetContainerNumFreeSlots(bagID) or 0)
    end
    return free
end

-- Single/split button recycling across Refresh (mirrors BankFrame's bankRecycle)
local bagRecycle = nil          -- array of buttons available to reuse this refresh
local bagRecycleIdx = 0         -- how many have been handed out
local bagParked = {}            -- hidden surplus buttons kept for reuse
local lastRefreshViewType = nil -- recycle only within the same view type

-- Hand out a recycled button, or acquire a new one. Parked buttons were hidden,
-- so ensure the reused one is shown. Only reuse a button the bag frame still owns:
-- one that went back to the shared pool (ResetButton clears owner) may belong to
-- the bank now, and showing it here would paint the same button in two frames.
local function AcquireBagButton()
    if bagRecycle then
        bagRecycleIdx = bagRecycleIdx + 1
        local b = bagRecycle[bagRecycleIdx]
        if b and b.owner == frame.container then
            b:SetShown(true)
            if b.wrapper then b.wrapper:SetShown(true) end
            return b
        elseif b then
            ns:Debug("Bag recycle: skipped a button no longer owned by the bags")
        end
    end
    return ItemButton:Acquire(frame.container)
end

-- Park recycle-pool buttons that weren't reused (the slot count shrank): hide them
-- and keep them acquired, avoiding ResetButton + Masque churn now and the acquire
-- when the count grows back.
local function ParkBagRecycleLeftovers()
    if not bagRecycle then return end
    for i = bagRecycleIdx + 1, #bagRecycle do
        local b = bagRecycle[i]
        if b.owner == frame.container then
            b:SetShown(false)
            if b.wrapper then b.wrapper:SetShown(false) end
            bagParked[#bagParked + 1] = b
        end
    end
    bagRecycle = nil
    bagRecycleIdx = 0
end

-- Progressive category render. A full category rebuild sets up every item button
-- (SetItem plus addon decorations, Masque re-skin on fresh buttons). Done in one
-- frame, a full bag on a busy client trips the "script ran too long" watchdog --
-- reliably in dungeons, where loot invalidates the fast reopen on almost every
-- open. RefreshCategoryView lays everything out and draws headers at once, then
-- RunCategoryRender draws items for CATEGORY_RENDER_FIRST_BUDGET_MS and finishes
-- the rest at CATEGORY_RENDER_BUDGET_MS per frame. Ordinary bags still finish in
-- the first call. layoutCached stays false until the last item is drawn, so the
-- fast reopen and IncrementalUpdate never see a half-built layout.
--
-- Declared up here because ReleaseAllBagButtons must drop it: a render still in
-- flight holds buttons that the release hands back to the pool.
local CATEGORY_RENDER_FIRST_BUDGET_MS = 25
local CATEGORY_RENDER_BUDGET_MS = 8     -- same per-frame budget as BankFrame's render
local categoryRender = nil              -- state of the render in flight, or nil
local categoryRenderNeedsUpdate = false -- bags changed mid-render; reconcile at finish
local categoryRenderDriver = CreateFrame("Frame")
categoryRenderDriver:Hide()
local RenderCategoryItem, RunCategoryRender  -- defined after RefreshCategoryView

-- Stop a render in flight before a new rebuild. Kept buttons it had not reached
-- yet are in none of the tracking tables, so release them here or they leak.
local function CancelCategoryRender()
    local st = categoryRender
    if not st then return end
    categoryRender = nil
    categoryRenderNeedsUpdate = false  -- the rebuild that cancels this supersedes it
    categoryRenderDriver:Hide()
    for key, kept in pairs(st.buttonsToKeep) do
        for i = st.usedKept[key] + 1, #kept do
            ItemButton:Release(kept[i])
        end
    end
end

-- One owner for "hand every bag button back to the shared pool": releasing without
-- also dropping itemButtons/bagParked would leave this file holding freed buttons
-- that the next single/split Refresh would try to recycle.
local function ReleaseAllBagButtons()
    if not frame then return end
    categoryRender = nil
    categoryRenderNeedsUpdate = false
    categoryRenderDriver:Hide()
    ItemButton:ReleaseAll(frame.container)
    itemButtons = {}
    bagParked = {}
    bagRecycle = nil
    bagRecycleIdx = 0
end

-- Cached container anchor (UpdateFrameAppearance). Re-anchoring the container
-- moves the reference point for all ~190 child buttons, forcing a full relayout on
-- the next frame:Show(). We skip the SetPoint when the computed anchor is unchanged.
local lastContainerTop = nil
local lastContainerBottom = nil

-- Layout caching for incremental updates (Single View)
local buttonsBySlot = {}  -- Key: "bagID:slot" -> button reference
local buttonsByBag = {}   -- Key: bagID -> { slot -> button } for fast bag-specific lookups
local cachedItemData = {} -- Key: "bagID:slot" -> previous itemID (for comparison)
local cachedItemCount = {} -- Key: "bagID:slot" -> previous count (for stack updates)
local cachedItemCategory = {} -- Key: "bagID:slot" -> previous categoryId (for category view)
-- cachedItemCharges values: number (charges remaining), false (scanned, no charges), nil (unknown)
-- The `false` sentinel lets reused-button refresh skip GetCharges for non-charge items.
local cachedItemCharges = {} -- Key: "bagID:slot" -> previous charges value
local layoutCached = false -- True when layout is cached and can do incremental updates

-- Category View: Item-key-based button tracking for efficient reuse
-- This allows button reuse when items move, avoiding expensive SetItem calls
local buttonsByItemKey = {}  -- Key: itemKey -> {button1, button2, ...} (array for stacked items)
local buttonPositions = {}   -- Key: button -> {x, y, index} for reflow detection
local categoryViewItems = {} -- Array of {itemKey, bagID, slot, categoryId, count} for current layout
local lastCategoryLayout = nil -- Previous categoryViewItems for comparison
-- Containers the last category rebuild rendered. IncrementalUpdate counts Empty/Soul/
-- Quiver/Reagent over this same list (LayoutEngine:CountLiveEmptySlots) so its count cannot
-- disagree with the rebuild's. A container change rebuilds via the capacity guard.
local lastCategoryBagsToShow = nil
local lastButtonByCategory = {} -- Key: categoryId -> last item button (for drop indicator anchor)
-- Occupied bag slots as of the last category layout or incremental pass.
--
-- The unit matters and used to be wrong: its only reader compares it against
-- CountBaggedItems(), which counts SLOTS, while RefreshCategoryView filled it
-- with #categoryViewItems -- BUTTONS, pseudo slots included and identical stacks
-- merged into one. The two sides were different quantities, so which branch a
-- bag update took depended on which function had last written this, not on what
-- happened to the bags. Every writer now stores occupied slots.
local lastOccupiedSlotCount = 0
local pseudoItemButtons = {} -- Track Empty/Soul/Quiver/Reagent pseudo-item buttons for proper release
                             -- Keys are "Empty:<categoryId>", "Soul:<categoryId>", "Quiver:<categoryId>",
                             -- or "Reagent:<categoryId>" (free reagent bag slots, shown in the Empty section)

-- Drag state tracking (drag flyout bar + CategoryFlyout). A drag never changes
-- the layout: empty categories are offered in the CategoryFlyout bar beside the
-- frame, so nothing jumps while the item is being moved.
local isDraggingItem = false
local dragCheckTicker = nil
-- Sections of the last category render; the flyout derives its empty-category
-- list from these (LayoutEngine:GetEmptyDropTargetCategories).
local lastCategorySections = nil

-- Category view: coalesced structural refresh.
--
-- When IncrementalUpdate decides the layout must be rebuilt (new item types,
-- category changes, Empty/Soul/Quiver visibility flips) it paints ghost slots
-- immediately and defers the rebuild. The deferral exists so a burst of
-- BAG_UPDATEs collapses into one rebuild — not to delay the item appearing, so
-- keep it to a frame or two.
--
-- The timer handle is what actually does the coalescing: without it every
-- qualifying update queued its own independent timer, so a loot burst (or the
-- 0.2s lock self-heal watcher re-entering via ReconcileSlot) stacked N full
-- refreshes. Cancelled by Refresh() so a rebuild that already happened isn't
-- chased by a redundant one.
local CATEGORY_REFRESH_DELAY = 0.05
local categoryRefreshTimer = nil

-- Headroom added to the item count when sizing the in-combat pool check below.
-- A layout needs at most one button per carried item plus its pseudo slots: Empty,
-- Soul, Quiver and Reagent, one each. (A drag used to add a DropTarget per empty category,
-- which is what this margin was sized for; empty categories now live in the
-- CategoryFlyout bar instead.) The margin is deliberately left generous: being
-- generous only costs a deferral, while being short would let Refresh reach
-- CreateFrame mid-combat — the failure this check exists to prevent.
local PSEUDO_SLOT_MARGIN = 32

-- Category view: the layout is knowingly out of date because slots were freed.
--
-- A removal must NOT queue the rebuild above. Ghost slots exist precisely so the
-- layout does not reflow under the player while they vendor a bagful of greys
-- (Rule 1), so the rebuild is owed rather than scheduled: it runs on the next bag
-- toggle, Restack & Clean, Clean, or on any later update that actually has to
-- draw something new. Cleared by Refresh(), ReleaseHeld() and Clean().
local categoryLayoutStale = false

-- Whether the category layout currently on screen merged identical items into one
-- button. Recorded by RefreshCategoryView from LayoutEngine:ShouldGroupItems();
-- read by IncrementalUpdate, which otherwise cannot tell a slot that has no
-- button by design from one that was never drawn.
local lastLayoutWasGrouped = false

-- How many real items the player is currently carrying, from the scanner cache.
--
-- Constants.BAG_IDS, not NUM_BAG_SLOTS/PLAYER_BAG_MAX: those stop at 4 and so skip
-- the Retail reagent bag. Single owner for the question so the two callers
-- (OnBagsUpdated's removal check and rebuild gate, ScheduleCategoryRefresh's pool
-- check) cannot drift.
local function CountBaggedItems()
    local bags = BagScanner:GetCachedBags()
    if not bags then return 0 end
    local count = 0
    for _, bagID in ipairs(Constants.BAG_IDS) do
        local bagData = bags[bagID]
        if bagData and bagData.slots then
            for _, itemData in pairs(bagData.slots) do
                if itemData then count = count + 1 end
            end
        end
    end
    return count
end

-- Can the category layout be rebuilt right now without creating secure buttons?
--
-- True whenever we are not locked down, so callers read as a single test. One owner
-- for the question, so ScheduleCategoryRefresh and OnBagsUpdated's grouped branch --
-- which guard the same BagFrame:Refresh -- cannot drift.
--
-- #itemButtons is the whole set the frame is holding, pseudo slots included (they go
-- into the array unconditionally). Every one of them comes back to the rebuild:
-- Refresh releases the pseudo buttons and RefreshCategoryView releases-or-keeps each
-- real one by item key, all before the first Acquire. IncrementalUpdate neither
-- acquires nor releases, so the count stays exact between rebuilds.
--
-- CountBaggedItems is an upper bound on the real buttons the next layout needs --
-- grouping only ever merges slots into fewer buttons -- plus the pseudo margin.
--
-- Returns free/needed as well, only so the debug lines can report them.
local function CanRebuildCategoryInCombat()
    if not InCombatLockdown() then return true end
    local needed = CountBaggedItems() + PSEUDO_SLOT_MARGIN
    local ok, free = ItemButton:CanCoverRelayout(needed, #itemButtons)
    return ok, free, needed
end

-- Size the pool so the check above always passes in combat. A layout needs at most
-- one button per slot plus the pseudo margin, and slot counts cannot change in combat
-- (bags can't be swapped), so topping up to that out of combat covers every relayout
-- the fight can ask for -- a looted item must be visible and usable mid-fight. The
-- bank and guild bank hand their held buttons back at combat start. The keyring is
-- counted even when Constants.BAG_IDS already lists it: over-counting only costs a few
-- hidden buttons. Cheap (one slot-count call per container), so it runs on every bag
-- update; EnsureTotal is a no-op once the pool is big enough.
local function EnsureCombatPool()
    if InCombatLockdown() or not frame then return end
    local slots = 0
    for _, bagID in ipairs(Constants.BAG_IDS) do
        slots = slots + (C_Container.GetContainerNumSlots(bagID) or 0)
    end
    if Constants.KEYRING_BAG_ID then
        slots = slots + (C_Container.GetContainerNumSlots(Constants.KEYRING_BAG_ID) or 0)
    end
    ItemButton:EnsureTotal(frame.container, slots + PSEUDO_SLOT_MARGIN)
end

-- Helper to find a pseudo-item button by type (Empty or Soul)
local function FindPseudoItemButton(pseudoType)
    local prefix = pseudoType .. ":"
    for key, button in pairs(pseudoItemButtons) do
        if string.sub(key, 1, #prefix) == prefix then
            return button
        end
    end
    return nil
end

-- Whether a pseudo button (Empty, Quiver, Reagent) has to appear or disappear, for
-- IncrementalUpdate. categoryId is the category whose section holds the button
-- (Reagent sits in Empty's). Returns "refresh" (rebuild now), "defer" (ghosts hold
-- the freed slots; mark the layout stale) or nil (no change). See IncrementalUpdate
-- for why the two directions differ.
local function PseudoVisibilityChange(pseudoType, categoryId, count, slotsFreedThisPass)
    local buttonExists = FindPseudoItemButton(pseudoType) ~= nil
    local needsButton = LayoutEngine:PseudoNeedsButton(categoryId, count, buttonExists)
    if needsButton and not buttonExists then
        if slotsFreedThisPass > 0 then
            ns:Debug("CategoryView DEFER:", pseudoType, "slots owed, ghosts hold the freed slots")
            return "defer"
        end
        ns:Debug("CategoryView REFRESH:", pseudoType, "slots appeared without a removal")
        return "refresh"
    elseif not needsButton and buttonExists then
        ns:Debug("CategoryView REFRESH:", pseudoType, "slots no longer needed")
        return "refresh"
    end
    return nil
end

-- Delta layout tracking: Skip layout recalc if settings unchanged
local lastLayoutSettings = nil  -- { columns, iconSize, spacing, slotCount, viewType }
-- Capacity fingerprint (Utils:ContainerCapacitySig) of the bags this layout was built
-- for. Equipping, removing or swapping a bag changes slot COUNTS, not slot contents, so
-- no content event reveals it: IncrementalUpdate walks the layout it already rendered,
-- and a bag with no buttons yet has no buttonsByBag entry, so the fast path skips it.
-- Constants.BAG_IDS, not NUM_BAG_SLOTS: that global stops at 4 and would silently skip
-- Retail's reagent bag (5) — the same trap called out in GetCursorBagSlot.
local lastCapacitySig = nil

-- Use shared utility functions for key generation
local function GetItemKey(itemData)
    return Utils:GetItemKey(itemData)
end

local function GetSlotKey(bagID, slot)
    return Utils:GetSlotKey(bagID, slot)
end

-- Lazily resolved (TooltipScanner registers its module at file load; ns:GetModule
-- once per addon load is fine, but we cache it to avoid repeated lookups in
-- per-button hot paths).
local _tooltipScannerCached
local function GetTooltipScanner()
    if _tooltipScannerCached == nil then
        _tooltipScannerCached = ns:GetModule("TooltipScanner") or false
    end
    return _tooltipScannerCached or nil
end

-- Populate cachedItemCharges for a slot whose button was just (re)rendered via
-- ItemButton:SetItem. Stores number, false (scanned/no charges), or nil (cleared).
local function CacheChargesForSlot(slotKey, bagID, slot)
    if not Database:GetSetting("showCharges") then
        cachedItemCharges[slotKey] = nil
        return
    end
    local TS = GetTooltipScanner()
    if not TS then
        cachedItemCharges[slotKey] = nil
        return
    end
    cachedItemCharges[slotKey] = TS:GetCharges(bagID, slot) or false
end

-- Refresh the chargesText overlay on a button whose item didn't change identity
-- but may have had its charge count decrement (Wizard Oil, Sharpening Stone, etc.).
-- Short-circuits if the slot is known to have no charges, so this is free for
-- non-charge items in dirty bags.
local function RefreshChargesForReusedButton(button, bagID, slot, slotKey)
    local cachedCharges = cachedItemCharges[slotKey]
    if cachedCharges == false then return end
    if not Database:GetSetting("showCharges") then return end
    local TS = GetTooltipScanner()
    if not TS then return end
    local newCharges = TS:GetCharges(bagID, slot) or false
    if newCharges == cachedCharges then return end
    cachedItemCharges[slotKey] = newCharges
    if button.chargesText then
        if type(newCharges) == "number" and newCharges > 0 then
            button.chargesText:SetText("x" .. newCharges)
            button.chargesText:Show()
        else
            button.chargesText:Hide()
        end
    end
end

-- Forward declarations
local UpdateFrameAppearance
local SaveFramePosition
local RestoreFramePosition
local RegisterCombatEndCallback

-- Queue the category view's structural rebuild, coalescing repeat requests.
-- See CATEGORY_REFRESH_DELAY above for why this is short and why coalescing matters.
local function ScheduleCategoryRefresh()
    if categoryRefreshTimer then return end
    categoryRefreshTimer = C_Timer.NewTimer(CATEGORY_REFRESH_DELAY, function()
        categoryRefreshTimer = nil
        if not frame or not frame:IsShown() then return end
        if viewingCharacter then return end
        -- Rule 3 applies to *creating* the secure buttons, not to moving ones that
        -- already exist: Acquire only reaches CreateFrame when the pool runs dry.
        -- RefreshCategoryView hands its old buttons back before it acquires any, so
        -- the capacity is the free list PLUS what the frame is already holding --
        -- which is what CanRebuildCategoryInCombat counts. Comparing the free list
        -- alone (as this first shipped) demanded a pool twice the size of the bag
        -- contents and so deferred nearly every rebuild past ~83 carried items.
        --
        -- Blanket-deferring here instead is what made looted items invisible for the
        -- rest of a fight: this is the only structural rebuild category view has, and
        -- IncrementalUpdate returns before its own repaint pass once it has decided a
        -- rebuild is needed. When the pool cannot cover it we still fall back to
        -- PLAYER_REGEN_ENABLED, which refreshes open bags once combat ends.
        local canRebuild, free, needed = CanRebuildCategoryInCombat()
        if not canRebuild then
            local stats = ItemButton:GetPoolStats()
            ns:Debug("CategoryRefresh: deferred to combat end, pool free", free,
                "held", #itemButtons, "needed", needed,
                "| pool active", stats.active, "total", stats.total,
                "orphaned", stats.orphaned)
            RegisterCombatEndCallback()
            return
        end
        if InCombatLockdown() then
            ns:Debug("CategoryRefresh: rebuilding in combat, pool free", free,
                "held", #itemButtons, "needed", needed)
        end
        BagFrame:Refresh()
    end)
end

-- Transient search bar visibility (header toggle). Resets on Hide().
-- Installs IsSearchBarVisible / ToggleSearchBar / ResetSearchToggle methods on BagFrame.
-- Placed after forward declarations so UpdateFrameAppearance is an upvalue.
ns:GetModule("SearchBarToggle"):Apply(BagFrame, {
    getFrame = function() return frame end,
    onChanged = function()
        UpdateFrameAppearance(true)  -- Refresh below restyles buttons
        BagFrame:Refresh()
    end,
})

-------------------------------------------------
-- Category Header Pool (uses shared CategoryHeaderPool module)
-------------------------------------------------

local function AcquireCategoryHeader(parent)
    return CategoryHeaderPool:Acquire(parent)
end

local function ReleaseAllCategoryHeaders()
    if frame and frame.container then
        CategoryHeaderPool:ReleaseAll(frame.container)  -- Pass owner to release only this frame's headers
    end
    categoryHeaders = {}
end

-------------------------------------------------
-- Container Drop Handling (empty space acts as drop zone)
-------------------------------------------------

-- Handle drops on empty space in the bag container
function BagFrame:HandleContainerDrop()
    if InCombatLockdown() then return end
    local infoType, itemID = GetCursorInfo()
    if infoType ~= "item" or not itemID then return end

    -- Every carried container, not 0..NUM_BAG_SLOTS: that global is nil on some
    -- flavors, and it undercounts WoW: Forever's equipped bags, so a drop would skip
    -- free slots that exist.
    --
    -- Ordinary bags only, same predicate as ItemButton's FindCurrentEmptySlot. A
    -- specialised bag refuses an item it does not accept, and PickupContainerItem
    -- leaves it on the cursor -- this loop returns on the first free slot it finds,
    -- so offering one would strand the item instead of falling through to
    -- ClearCursor below.
    for _, bagID in ipairs(Constants.BAG_IDS) do
        local bagType = BagClassifier and BagClassifier:GetBagType(bagID) or "regular"
        local numSlots = (bagID == Constants.PLAYER_BAG_MIN or bagType == "regular")
            and C_Container.GetContainerNumSlots(bagID) or 0
        for slot = 1, numSlots do
            local itemInfo = C_Container.GetContainerItemInfo(bagID, slot)
            if not itemInfo then
                -- Empty slot found, place item here
                C_Container.PickupContainerItem(bagID, slot)
                return
            end
        end
    end

    -- If no empty slot found, clear cursor
    ClearCursor()
end

-- Locate the cursor item's source slot by scanning for the locked slot.
-- Returns bagID, slot, source ("bag"|"bank") or nil if not found.
function BagFrame:GetCursorBagSlot()
    -- Player bags. BAG_IDS, not 0..NUM_BAG_SLOTS: that stops at 4 and misses the
    -- Retail reagent bag (5), so dragging a reagent returned no source at all and
    -- DragFlyoutBar's `source ~= "bag"` gate silently swallowed the flyout.
    for _, bagID in ipairs(Constants.BAG_IDS) do
        local numSlots = C_Container.GetContainerNumSlots(bagID)
        for slot = 1, numSlots do
            local itemInfo = C_Container.GetContainerItemInfo(bagID, slot)
            if itemInfo and itemInfo.isLocked then
                return bagID, slot, "bag"
            end
        end
    end

    -- Bank slots
    local bankBags = {}
    if Constants.CHARACTER_BANK_TAB_IDS and #Constants.CHARACTER_BANK_TAB_IDS > 0 then
        for _, tabID in ipairs(Constants.CHARACTER_BANK_TAB_IDS) do
            table.insert(bankBags, tabID)
        end
    end
    if Constants.WARBAND_BANK_TAB_IDS and #Constants.WARBAND_BANK_TAB_IDS > 0 then
        for _, tabID in ipairs(Constants.WARBAND_BANK_TAB_IDS) do
            table.insert(bankBags, tabID)
        end
    end
    if #bankBags == 0 and Constants.BANK_BAG_IDS and #Constants.BANK_BAG_IDS > 0 then
        for _, bagID in ipairs(Constants.BANK_BAG_IDS) do
            table.insert(bankBags, bagID)
        end
    end
    for _, bagID in ipairs(bankBags) do
        local numSlots = C_Container.GetContainerNumSlots(bagID)
        if numSlots and numSlots > 0 then
            for slot = 1, numSlots do
                local itemInfo = C_Container.GetContainerItemInfo(bagID, slot)
                if itemInfo and itemInfo.isLocked then
                    return bagID, slot, "bank"
                end
            end
        end
    end
end

-- Separate container for secure item buttons - NOT a child of the bag frame
-- This prevents the bag frame from becoming protected
local secureButtonContainer = nil

local function CreateBagFrame()
    local f = CreateFrame("Frame", "GudaBagsBagFrame", UIParent, "BackdropTemplate")
    f:SetSize(400, 300)
    f:SetPoint("BOTTOMLEFT", UIParent, "BOTTOMLEFT", 20, 100)
    f:SetMovable(true)
    f:SetClampedToScreen(true)
    f:SetFrameStrata("HIGH")
    f:SetFrameLevel(Constants.FRAME_LEVELS.BASE)
    f:EnableMouse(true)

    -- Raise frame above BankFrame when clicked
    f:SetScript("OnMouseDown", function(self)
        self:SetFrameLevel(Constants.FRAME_LEVELS.RAISED)
        Theme:SyncBlizzardBgLevel(self)
        -- Keep secure container above frame backdrop
        if self.container then
            self.container:SetFrameLevel(Constants.FRAME_LEVELS.RAISED + Constants.FRAME_LEVELS.CONTAINER)
            ItemButton:SyncFrameLevels(self.container)
        end

        local BankFrameModule = ns:GetModule("BankFrame")
        if BankFrameModule and BankFrameModule:GetFrame() then
            local bankFrame = BankFrameModule:GetFrame()
            bankFrame:SetFrameLevel(Constants.FRAME_LEVELS.BASE)
            Theme:SyncBlizzardBgLevel(bankFrame)
            if bankFrame.container then
                bankFrame.container:SetFrameLevel(Constants.FRAME_LEVELS.BASE + Constants.FRAME_LEVELS.CONTAINER)
                ItemButton:SyncFrameLevels(bankFrame.container)
            end
        end

        local GuildBankFrameModule = ns:GetModule("GuildBankFrame")
        if GuildBankFrameModule and GuildBankFrameModule.GetFrame and GuildBankFrameModule:GetFrame() then
            local guildFrame = GuildBankFrameModule:GetFrame()
            guildFrame:SetFrameLevel(Constants.FRAME_LEVELS.BASE)
            Theme:SyncBlizzardBgLevel(guildFrame)
            if guildFrame.container then
                guildFrame.container:SetFrameLevel(Constants.FRAME_LEVELS.BASE + Constants.FRAME_LEVELS.CONTAINER)
                ItemButton:SyncFrameLevels(guildFrame.container)
            end
        end
    end)

    -- Ensure container stays above frame backdrop when mouse enters
    f:SetScript("OnEnter", function(self)
        if self.container then
            self.container:SetFrameLevel(self:GetFrameLevel() + Constants.FRAME_LEVELS.CONTAINER)
        end
    end)
    local backdrop = Theme:GetValue("backdrop")
    if backdrop then
        f:SetBackdrop(backdrop)
        local bgAlpha = Database:GetSetting("bgAlpha") / 100
        local bg = Theme:GetValue("frameBg")
        f:SetBackdropColor(bg[1], bg[2], bg[3], bgAlpha)
        local border = Theme:GetValue("frameBorder")
        f:SetBackdropBorderColor(border[1], border[2], border[3], border[4])
    end
    f:Hide()

    -- Create separate secure button container as child of UIParent (not f)
    -- This prevents f from becoming protected when secure buttons are added
    if not secureButtonContainer then
        secureButtonContainer = CreateFrame("Frame", "GudaBagsSecureContainer", UIParent)
        secureButtonContainer:SetFrameStrata("HIGH")
        secureButtonContainer:SetFrameLevel(Constants.FRAME_LEVELS.BASE + Constants.FRAME_LEVELS.CONTAINER)
        secureButtonContainer:Hide()  -- Start hidden
    end

    -- Initialize header component
    f.titleBar = Header:Init(f)
    Header:SetDragCallback(SaveFramePosition)

    -- Initialize search bar component
    f.searchBar = SearchBar:Init(f)
    SearchBar:SetSearchCallback(f, function(text)
        -- Search only dims buttons, so a live layout just needs its states re-applied
        if layoutCached and frame and frame:IsShown() then
            ItemButton:ApplySearchStates(frame, itemButtons)
        else
            BagFrame:Refresh()
        end
    end)

    -- Transfer button callbacks
    SearchBar:SetTransferTargetCallback(f, function()
        local GuildBankScanner = ns:GetModule("GuildBankScanner")
        if GuildBankScanner and GuildBankScanner:IsGuildBankOpen() then
            return {type = "guildbank", label = L["TRANSFER_TO_GUILD_BANK"]}
        end
        local BankScannerModule = ns:GetModule("BankScanner")
        if BankScannerModule and BankScannerModule:IsBankOpen() then
            -- Check if warband view is active (Retail only)
            local BankFooter = ns:GetModule("BankFrame.BankFooter")
            if ns.IsRetail and BankFooter then
                local bankType = BankFooter:GetCurrentBankType()
                if bankType == "warband" then
                    return {type = "warband", label = L["TRANSFER_TO_WARBAND"]}
                end
            end
            return {type = "bank", label = L["TRANSFER_TO_BANK"]}
        end
        return nil
    end)

    SearchBar:SetTransferCallback(f, function()
        BagFrame:TransferMatchedItems()
    end)

    -- Use the separate secure button container instead of creating one as child of f
    -- This keeps f unprotected so it can be shown during combat
    secureButtonContainer:SetPoint("TOPLEFT", f, "TOPLEFT", Constants.FRAME.PADDING, -(Header:GetHeight() + SearchBar:GetTotalHeight(f) + Constants.FRAME.PADDING + 6))
    secureButtonContainer:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -Constants.FRAME.PADDING, Constants.FRAME.FOOTER_HEIGHT + Constants.FRAME.PADDING + 6)
    f.container = secureButtonContainer
    f.container.masqueGroup = "Bags"

    -- Sync secure container visibility with main frame
    f:HookScript("OnShow", function() secureButtonContainer:Show() end)
    f:HookScript("OnHide", function()
        secureButtonContainer:Hide()
        -- Any close (X button, B key, /script CloseAllBags, ProfileManager, etc.)
        -- clears the addon's auto-opened claim so the next interaction-close won't
        -- close bags the user has manually reopened.
        bagsAutoOpened = false
        -- Clear search bar text and filters
        SearchBar:Clear(f)
        -- Reset to current character when bag closes
        if viewingCharacter then
            viewingCharacter = nil
            Header:SetViewingCharacter(nil, nil)
        end
        -- Close any open character dropdown
        local Characters = ns:GetModule("Header.Characters")
        if Characters then
            Characters:Hide()
        end

        local ProfessionButton = ns:GetModule("Footer.ProfessionButton")
        if ProfessionButton and ProfessionButton.HideAllInstantly then
            ProfessionButton:HideAllInstantly()
        end
    end)

    -- Enable container as drop zone for empty space
    secureButtonContainer:EnableMouse(true)

    secureButtonContainer:SetScript("OnMouseDown", function(self, button)
        if button == "LeftButton" then
            BagFrame:HandleContainerDrop()
        end
    end)

    secureButtonContainer:SetScript("OnReceiveDrag", function(self)
        BagFrame:HandleContainerDrop()
    end)

    -- Initialize footer component
    f.footer = Footer:Init(f)
    Footer:SetKeyringCallback(function(isVisible)
        BagFrame:Refresh()
    end)
    Footer:SetSoulBagCallback(function(isVisible)
        BagFrame:Refresh()
    end)
    Footer:SetQuiverBagCallback(function(isVisible)
        BagFrame:Refresh()
    end)
    Footer:SetBagVisibilityCallback(function()
        BagFrame:Refresh()
    end)
    Footer:SetBackCallback(function()
        BagFrame:ViewCharacter(nil, nil)
    end)

    -- Initialize character dropdown callback
    Header:SetCharacterCallback(function(fullName, charData)
        BagFrame:ViewCharacter(fullName, charData)
    end)

    -- Note: Responsive narrow mode is handled in Refresh() which pre-calculates
    -- expected frame width and applies narrow mode before sizing

    Font:RegisterFrame(f)
    return f
end

function BagFrame:RefreshPinIcons()
    for _, button in pairs(buttonsBySlot) do
        ItemButton:UpdatePinIcon(button)
    end
end

function BagFrame:RefreshLockIcons()
    for _, button in pairs(buttonsBySlot) do
        ItemButton:UpdateUserLockIcon(button)
    end
end

function BagFrame:Refresh()
    if not frame then return end

    -- Stamp the capacity this rebuild renders, up here rather than at the end so no early
    -- return can leave it stale — that would make IncrementalUpdate's capacity guard fire
    -- again on the next bag event, refreshing in a loop. Taken from the scanner cache,
    -- which is what the render below draws from, so a Refresh reached with a stale cache
    -- stamps what it actually drew and the guard corrects itself on the next event.
    lastCapacitySig = Utils:ContainerCapacitySig(Constants.BAG_IDS, BagScanner:GetCachedBags())

    ns:ProfileStart("Refresh")

    -- A category render still drawing the previous layout is superseded.
    CancelCategoryRender()

    -- A rebuild is happening now, so a queued one is redundant — and so is the
    -- one owed by any ghost slots this rebuild is about to collapse.
    if categoryRefreshTimer then
        categoryRefreshTimer:Cancel()
        categoryRefreshTimer = nil
    end
    categoryLayoutStale = false

    local viewType = Database:GetSetting("bagViewType") or "single"

    -- Detect view type change - must release all buttons when switching views
    local lastViewType = lastLayoutSettings and lastLayoutSettings.viewType
    local viewTypeChanged = lastViewType and lastViewType ~= viewType

    -- Single/split views reuse last refresh's buttons in place (plus parked surplus)
    -- instead of ReleaseAll + Acquire, same as BankFrame: SetItem/SetEmpty fully
    -- restyle a reused button and it keeps its Masque registration, so a search,
    -- settings or capacity Refresh no longer unregisters and re-skins every button.
    -- Tracked separately from lastLayoutSettings, which ReleaseHeld clears.
    local recycle = (viewType == "single" or viewType == "split")
        and lastRefreshViewType == viewType
    lastRefreshViewType = viewType
    if recycle then
        -- itemButtons is reset to {} below, so handing it over here is safe
        bagRecycle = itemButtons
        for i = 1, #bagParked do bagRecycle[#bagRecycle + 1] = bagParked[i] end
        bagParked = {}
        bagRecycleIdx = 0
        buttonsByItemKey = {}
    -- For category view (staying in category), preserve buttonsByItemKey for reuse optimization
    -- RefreshCategoryView will handle selective release/acquire
    -- But if switching TO category from another view, release all first
    elseif viewType ~= "category" or viewTypeChanged then
        ReleaseAllBagButtons()
        buttonsByItemKey = {}
    end
    -- else: RefreshCategoryView handles button release/acquire with key-based reuse

    ReleaseAllCategoryHeaders()

    itemButtons = {}

    -- Release pseudo-item buttons BEFORE clearing the table
    for _, button in pairs(pseudoItemButtons) do
        ItemButton:Release(button)
    end

    -- Clear layout cache for full refresh
    buttonsBySlot = {}
    buttonsByBag = {}
    cachedItemData = {}
    cachedItemCount = {}
    cachedItemCharges = {}
    cachedItemCategory = {}
    -- Note: buttonsByItemKey preserved for category view reuse (unless view type changed)
    buttonPositions = {}
    categoryViewItems = {}
    lastCategoryLayout = nil
    lastOccupiedSlotCount = 0
    pseudoItemButtons = {}
    layoutCached = false
    -- Note: lastLayoutSettings is preserved until end of Refresh to detect view type changes

    local isViewingCached = viewingCharacter ~= nil
    local bags

    if isViewingCached then
        bags = Database:GetNormalizedBags(viewingCharacter) or {}
    else
        bags = BagScanner:GetCachedBags()
    end

    local iconSize = Database:GetSetting("iconSize")
    local spacing = Database:GetSetting("iconSpacing")
    local columns = Database:GetSetting("bagColumns")
    local hasSearch = SearchBar:HasActiveFilters(frame)
    -- viewType already declared at top of function

    -- Pre-calculate expected frame width to determine responsive modes BEFORE sizing
    local expectedWidth = (iconSize * columns) + (spacing * (columns - 1)) + (Constants.FRAME.PADDING * 2)
    expectedWidth = math.max(expectedWidth, Constants.FRAME.MIN_WIDTH)
    -- < 260: visual compact (smaller chips, smaller font, shorter placeholder)
    -- < 220: layout reflow (footer 2-row, Types dropdown instead of chips)
    local isCompact = expectedWidth < 260
    local isNarrow = expectedWidth < 220

    -- Apply modes to all components before calculating heights
    Header:SetNarrowMode(isCompact)
    SearchBar:SetNarrowMode(frame, isCompact, isNarrow)
    Footer:SetNarrowMode(isNarrow)

    -- Calculate common settings
    local showSearchBar = BagFrame:IsSearchBarVisible()
    local showFooterSetting = Database:GetSetting("showFooter")
    local showFooter = showFooterSetting or isViewingCached
    local showCategoryCount = Database:GetSetting("showCategoryCount")

    -- Ask SearchBar, not the raw setting: it also accounts for the user having hidden
    -- every individual chip, which collapses the strip just like switching it off.
    local showFilterChips = SearchBar:AreChipsVisible()

    local splitColumns = Database:GetSetting("splitBagColumns") or 2

    local settings = {
        columns = columns,
        iconSize = iconSize,
        spacing = spacing,
        showSearchBar = showSearchBar,
        showFilterChips = showFilterChips,
        showFooter = showFooter,
        showCategoryCount = showCategoryCount,
        splitColumns = splitColumns,
        footerHeight = Footer:GetHeight(),
        searchBarHeight = SearchBar:GetTotalHeight(frame),
        headerHeight = Header:GetHeight(),
    }

    -- Classify bags by type
    ns:ProfileStart("Refresh.classify")
    local classifiedBags = BagClassifier:ClassifyBags(bags, isViewingCached)
    ns:ProfileStop("Refresh.classify")

    -- Build display order
    local showKeyring = Footer:IsKeyringVisible()
    local showSoulBag = Footer:IsSoulBagVisible()
    local showQuiverBag = Footer:IsQuiverBagVisible()
    ns:ProfileStart("Refresh.buildorder")
    local bagsToShow = LayoutEngine:BuildDisplayOrder(classifiedBags, showKeyring, bags, showSoulBag, showQuiverBag)
    ns:ProfileStop("Refresh.buildorder")

    -- Filter out hidden bags in single/split view mode (not when viewing cached character)
    if (viewType == "single" or viewType == "split") and not isViewingCached then
        local BagSlots = ns:GetModule("Footer.BagSlots")
        if BagSlots then
            local filteredBags = {}
            for _, bagInfo in ipairs(bagsToShow) do
                -- bagsToShow contains objects like {bagID = 0, needsSpacing = false}
                if not BagSlots:IsBagHidden(bagInfo.bagID) then
                    table.insert(filteredBags, bagInfo)
                end
            end
            bagsToShow = filteredBags
        end
    end

    ns:ProfileStart("Refresh.render")
    if viewType == "category" then
        self:RefreshCategoryView(bags, bagsToShow, settings, hasSearch, isViewingCached)
    elseif viewType == "split" then
        self:RefreshSplitView(bags, bagsToShow, settings, hasSearch, isViewingCached)
    else
        self:RefreshSingleView(bags, bagsToShow, settings, hasSearch, isViewingCached)
    end
    -- Hide + keep any reused buttons left over when the slot count shrank
    ParkBagRecycleLeftovers()
    ns:ProfileStop("Refresh.render")

    -- Update slot info (show regular bags only, special bags in tooltip)
    ns:ProfileStart("Refresh.footer")
    if isViewingCached then
        -- The reagent bag stays out of the count and gets its own tooltip line,
        -- as on the live footer (BagScanner:GetDetailedSlotCounts)
        local totalSlots = 0
        local usedSlots = 0
        local specialBags
        for bagID, bagData in pairs(bags) do
            if bagData.numSlots then
                if bagID == Constants.REAGENT_BAG then
                    specialBags = specialBags or {}
                    BagScanner:AddReagentSlotCounts(specialBags, bagData.numSlots, bagData.freeSlots)
                else
                    totalSlots = totalSlots + bagData.numSlots
                    usedSlots = usedSlots + (bagData.numSlots - (bagData.freeSlots or 0))
                end
            end
        end
        Footer:UpdateSlotInfo(usedSlots, totalSlots, totalSlots, totalSlots - usedSlots, specialBags)
    else
        local regularTotal, regularFree, specialBags = BagScanner:GetDetailedSlotCounts()
        local totalSlots, freeSlots = BagScanner:GetTotalSlots()
        Footer:UpdateSlotInfo(totalSlots - freeSlots, totalSlots, regularTotal, regularFree, specialBags)
    end

    -- Update footer (bag slots, hearthstone, money, keyring state)
    if not isViewingCached then
        Footer:Update()
    end
    ns:ProfileStop("Refresh.footer")

    -- Save current view type for detecting view switches
    lastLayoutSettings = { viewType = viewType }

    -- Font: no per-render sweep needed. The frame is registered once via
    -- Font:RegisterFrame; item buttons (Font:Apply) and headers (Font:Override)
    -- self-register on create, and a font-family change re-sweeps via ReapplyAll.
    -- Re-walking every bag button here cost ~tens of ms per Refresh for nothing.

    ns:ProfileStop("Refresh")
end

function BagFrame:RefreshSingleView(bags, bagsToShow, settings, hasSearch, isViewingCached)
    local iconSize = settings.iconSize

    -- Collect all slots
    -- On Retail, use unified order (sequential by bag ID) to match native sort behavior
    -- This ensures profession materials don't appear after junk from regular bags
    local unifiedOrder = ns.IsRetail and not isViewingCached
    local allSlots = LayoutEngine:CollectAllSlots(bagsToShow, bags, isViewingCached, unifiedOrder)

    -- Calculate frame size
    local frameWidth, frameHeight = LayoutEngine:CalculateFrameSize(allSlots, settings)
    frame:SetSize(frameWidth, frameHeight)

    -- Calculate button positions
    local positions = LayoutEngine:CalculateButtonPositions(allSlots, settings)

    -- Render buttons
    for i, slotInfo in ipairs(allSlots) do
        ns:ProfileStart("render.acquire")
        local button = AcquireBagButton()
        ns:ProfileStop("render.acquire")
        local slotKey = slotInfo.bagID .. ":" .. slotInfo.slot

        if slotInfo.itemData then
            ns:ProfileStart("render.setitem")
            ItemButton:SetItem(button, slotInfo.itemData, iconSize, isViewingCached)
            ns:ProfileStop("render.setitem")
            if hasSearch then
                ItemButton:SetSearchState(button, SearchBar:ItemMatchesFilters(frame, slotInfo.itemData))
            else
                ItemButton:ClearSearchState(button)
            end
            -- Cache item data for incremental updates
            cachedItemData[slotKey] = slotInfo.itemData.itemID
            cachedItemCount[slotKey] = slotInfo.itemData.count
            CacheChargesForSlot(slotKey, slotInfo.bagID, slotInfo.slot)
        else
            ns:ProfileStart("render.setempty")
            ItemButton:SetEmpty(button, slotInfo.bagID, slotInfo.slot, iconSize, isViewingCached)
            ns:ProfileStop("render.setempty")
            if hasSearch then
                ItemButton:SetSearchState(button, false)
            else
                ItemButton:ClearSearchState(button)
            end
            cachedItemData[slotKey] = nil
            cachedItemCount[slotKey] = nil
            cachedItemCharges[slotKey] = nil
        end

        -- Position the wrapper frame
        local pos = positions[i]
        button.wrapper:ClearAllPoints()
        button.wrapper:SetPoint("TOPLEFT", frame.container, "TOPLEFT", pos.x, pos.y)

        -- Store button by slot key for incremental updates
        buttonsBySlot[slotKey] = button
        table.insert(itemButtons, button)

        -- Store by bagID for fast bag-specific lookups
        local bagID = slotInfo.bagID
        if not buttonsByBag[bagID] then
            buttonsByBag[bagID] = {}
        end
        buttonsByBag[bagID][slotInfo.slot] = button
    end

    layoutCached = true
end

function BagFrame:RefreshSplitView(bags, bagsToShow, settings, hasSearch, isViewingCached)
    local iconSize = settings.iconSize
    local spacing = settings.spacing

    local layout = LayoutEngine:BuildSplitViewLayout(bagsToShow, bags, settings, isViewingCached)
    local frameWidth, frameHeight = LayoutEngine:CalculateSplitFrameSize(layout, settings)
    frame:SetSize(frameWidth, frameHeight)

    for _, section in ipairs(layout.sections) do
        -- Create header with bag icon + name
        local header = AcquireCategoryHeader(frame.container)
        header:SetWidth(section.width)
        header:ClearAllPoints()
        header:SetPoint("TOPLEFT", frame.container, "TOPLEFT", section.x, section.headerY)

        if section.displayInfo.icon then
            header.icon:SetTexture(section.displayInfo.icon)
            header.icon:SetSize(12, 12)
            header.icon:Show()
            header.text:ClearAllPoints()
            header.text:SetPoint("LEFT", header.icon, "RIGHT", 4, 0)
        else
            header.icon:Hide()
            header.text:ClearAllPoints()
            header.text:SetPoint("LEFT", header, "LEFT", 0, 0)
        end
        header.text:SetText(section.displayInfo.name or "")

        local _, _, fontFlags = header.text:GetFont()
        if iconSize < Constants.CATEGORY_ICON_SIZE_THRESHOLD then
            Font:Apply(header.text, Constants.CATEGORY_FONT_SMALL, fontFlags)
        else
            Font:Apply(header.text, Constants.CATEGORY_FONT_LARGE, fontFlags)
        end

        header.line:Show()
        header:EnableMouse(false)
        table.insert(categoryHeaders, header)

        -- Render item slots for this bag
        local bagID = section.bagID
        local bagData = bags[bagID]
        local sectionColumns = section.columns
        local numSlots = section.numSlots

        for slot = 1, numSlots do
            local itemData = bagData and bagData.slots and bagData.slots[slot]
            local button = AcquireBagButton()
            local slotKey = bagID .. ":" .. slot

            if itemData then
                ItemButton:SetItem(button, itemData, iconSize, isViewingCached)
                if hasSearch then
                    ItemButton:SetSearchState(button, SearchBar:ItemMatchesFilters(frame, itemData))
                else
                    ItemButton:ClearSearchState(button)
                end
                cachedItemData[slotKey] = itemData.itemID
                cachedItemCount[slotKey] = itemData.count
                CacheChargesForSlot(slotKey, bagID, slot)
            else
                ItemButton:SetEmpty(button, bagID, slot, iconSize, isViewingCached)
                if hasSearch then
                    ItemButton:SetSearchState(button, false)
                else
                    ItemButton:ClearSearchState(button)
                end
                cachedItemData[slotKey] = nil
                cachedItemCount[slotKey] = nil
                cachedItemCharges[slotKey] = nil
            end

            local col = (slot - 1) % sectionColumns
            local row = math.floor((slot - 1) / sectionColumns)
            local x = section.x + col * (iconSize + spacing)
            local y = section.slotsStartY - (row * (iconSize + spacing))

            button.wrapper:ClearAllPoints()
            button.wrapper:SetPoint("TOPLEFT", frame.container, "TOPLEFT", x, y)

            buttonsBySlot[slotKey] = button
            table.insert(itemButtons, button)

            if not buttonsByBag[bagID] then
                buttonsByBag[bagID] = {}
            end
            buttonsByBag[bagID][slot] = button
        end
    end

    layoutCached = true
end

function BagFrame:RefreshCategoryView(bags, bagsToShow, settings, hasSearch, isViewingCached)
    local iconSize = settings.iconSize
    lastCategoryBagsToShow = bagsToShow

    -- Collect items and count empty slots (including soul bag slots)
    ns:ProfileStart("cat.collect")
    local items, emptyCount, firstEmptySlot, soulEmptyCount, firstSoulEmptySlot, quiverEmptyCount, firstQuiverEmptySlot,
        reagentEmptyCount, firstReagentEmptySlot = LayoutEngine:CollectItemsForCategoryView(bagsToShow, bags, isViewingCached)
    ns:ProfileStop("cat.collect")

    -- Note: Search filtering removed - now uses alpha dimming like Single View
    -- Items stay in layout, non-matching items are dimmed to 0.3 alpha

    -- Phase 4: Key-based button reuse
    -- Build map of new items by key
    local newItemsByKey = {}
    local newItemsKeyList = {}  -- Ordered list of keys
    for _, item in ipairs(items) do
        local key = GetItemKey(item.itemData)
        if key then
            if not newItemsByKey[key] then
                newItemsByKey[key] = {}
                table.insert(newItemsKeyList, key)
            end
            table.insert(newItemsByKey[key], item)
        end
    end

    -- Find buttons to keep vs release
    local buttonsToKeep = {}  -- key -> {button, ...}
    local buttonsToRelease = {}

    for key, buttons in pairs(buttonsByItemKey) do
        local needed = newItemsByKey[key] and #newItemsByKey[key] or 0
        local available = #buttons

        if needed > 0 then
            -- Keep up to 'needed' buttons
            buttonsToKeep[key] = {}
            for i = 1, math.min(needed, available) do
                table.insert(buttonsToKeep[key], buttons[i])
            end
            -- Release excess buttons
            for i = needed + 1, available do
                table.insert(buttonsToRelease, buttons[i])
            end
        else
            -- Item no longer exists, release all buttons
            for _, button in ipairs(buttons) do
                table.insert(buttonsToRelease, button)
            end
        end
    end

    -- Release unused buttons
    ns:ProfileStart("cat.release")
    for _, button in ipairs(buttonsToRelease) do
        ItemButton:Release(button)
    end
    ns:ProfileStop("cat.release")

    -- Note: pseudo-item buttons are released in Refresh() before calling this function
    -- Just clear the table to rebuild fresh
    pseudoItemButtons = {}

    -- Clear tracking (will rebuild below)
    buttonsBySlot = {}
    buttonsByBag = {}
    cachedItemData = {}
    cachedItemCount = {}
    cachedItemCharges = {}
    cachedItemCategory = {}
    buttonsByItemKey = {}
    buttonPositions = {}
    categoryViewItems = {}
    itemButtons = {}

    -- Occupied slots, NOT #categoryViewItems: see the declaration. Read now, from
    -- the same scanner cache this layout is built from: the item render below can
    -- finish frames later, after the cache has moved on.
    local occupiedSlotCount = CountBaggedItems()

    -- Remember whether this render merges identical items. IncrementalUpdate has
    -- to know: a grouped layout renders one button per item key, so most slots
    -- legitimately have no button, and the state can flip under it at any time
    -- (opening a vendor ungroups everything).
    lastLayoutWasGrouped = LayoutEngine:ShouldGroupItems()

    -- Build category sections (include empty slot count for "Empty" and "Soul" categories)
    ns:ProfileStart("cat.build")
    local sections = LayoutEngine:BuildCategorySections(items, isViewingCached, emptyCount, firstEmptySlot, soulEmptyCount, firstSoulEmptySlot, nil, quiverEmptyCount, firstQuiverEmptySlot,
        reagentEmptyCount, firstReagentEmptySlot)
    ns:ProfileStop("cat.build")
    lastCategorySections = sections

    -- Calculate frame size
    local frameWidth, frameHeight = LayoutEngine:CalculateCategoryFrameSize(sections, settings)
    frame:SetSize(frameWidth, frameHeight)

    -- Calculate positions
    ns:ProfileStart("cat.positions")
    local layout = LayoutEngine:CalculateCategoryPositions(sections, settings)
    ns:ProfileStop("cat.positions")

    -- Render category headers
    ns:ProfileStart("cat.headers")
    for _, headerInfo in ipairs(layout.headers) do
        local header = AcquireCategoryHeader(frame.container)
        header:SetWidth(headerInfo.width)
        header:ClearAllPoints()
        header:SetPoint("TOPLEFT", frame.container, "TOPLEFT", headerInfo.x, headerInfo.y)

        -- No icons in category headers
        header.icon:Hide()
        header.text:ClearAllPoints()
        header.text:SetPoint("LEFT", header, "LEFT", 0, 0)

        -- Adjust font size based on icon size
        local _, _, fontFlags = header.text:GetFont()
        if iconSize < Constants.CATEGORY_ICON_SIZE_THRESHOLD then
            Font:Apply(header.text, Constants.CATEGORY_FONT_SMALL, fontFlags)
        else
            Font:Apply(header.text, Constants.CATEGORY_FONT_LARGE, fontFlags)
        end

        -- Responsive text truncation based on available width
        local displayName = headerInfo.section.categoryName
        local numItems = #headerInfo.section.items
        -- Show count unless disabled OR only 1 item (redundant to show "(1)")
        local showCount = settings.showCategoryCount and numItems > 1
        local countSuffix = showCount and (" (" .. numItems .. ")") or ""
        header.fullName = displayName
        header.isShortened = false

        -- When not showing count, truncate based on item count
        -- 1 item: max 6 chars, 2+ items: max 13 chars
        if not showCount then
            local maxChars = numItems == 1 and 6 or 13
            if string.len(displayName) > maxChars then
                header.isShortened = true
                header.text:SetText(string.sub(displayName, 1, maxChars) .. "...")
            else
                header.text:SetText(displayName)
            end
        else
            -- Calculate available width (header width minus line spacing)
            local availableWidth = headerInfo.width - 10

            -- Set full text first to measure
            header.text:SetText(displayName .. countSuffix)
            local textWidth = header.text:GetStringWidth()

            -- Truncate if text is too wide (only for names longer than 4 characters)
            if textWidth > availableWidth and string.len(displayName) > 4 then
                header.isShortened = true
                -- Binary search for best fit
                local maxChars = string.len(displayName)
                while textWidth > availableWidth and maxChars > 1 do
                    maxChars = maxChars - 1
                    header.text:SetText(string.sub(displayName, 1, maxChars) .. "..." .. countSuffix)
                    textWidth = header.text:GetStringWidth()
                end
            end
        end

        -- Hide separator line for single-item categories
        if numItems <= 1 then
            header.line:Hide()
        else
            header.line:Show()
        end

        -- Store category info on header for drag-drop
        header.categoryId = headerInfo.section.categoryId
        header:EnableMouse(true)

        -- Add tooltip for shortened names
        header:SetScript("OnEnter", function(self)
            if self.isShortened then
                GameTooltip:SetOwner(self, "ANCHOR_BOTTOMRIGHT")
                GameTooltip:SetText(self.fullName)
                GameTooltip:Show()
            end
        end)
        header:SetScript("OnLeave", function(self)
            GameTooltip:Hide()
        end)

        -- Handle click for Empty category: place item in first empty slot
        header:SetScript("OnMouseDown", function(self, button)
            if InCombatLockdown() then return end
            if button == "LeftButton" and self.categoryId == "Empty" then
                local cursorType = GetCursorInfo()
                if cursorType == "item" then
                    -- Find first empty bag slot. BAG_IDS picks up any extra equipped
                    -- bag; the bagType gate keeps specialised bags out, matching the
                    -- Empty category's own count below -- this IS the Empty
                    -- category's click handler, so the two must agree on which free
                    -- slots exist.
                    for _, bagID in ipairs(Constants.BAG_IDS) do
                        local bagType = BagClassifier and BagClassifier:GetBagType(bagID) or "regular"
                        local numSlots = (bagID == Constants.PLAYER_BAG_MIN or bagType == "regular")
                            and C_Container.GetContainerNumSlots(bagID) or 0
                        for slot = 1, numSlots do
                            local itemInfo = C_Container.GetContainerItemInfo(bagID, slot)
                            if not itemInfo then
                                -- Empty slot found, place item here
                                C_Container.PickupContainerItem(bagID, slot)
                                return
                            end
                        end
                    end
                end
            end
        end)

        table.insert(categoryHeaders, header)
    end
    ns:ProfileStop("cat.headers")

    -- Render item buttons with key-based reuse, spread across frames by
    -- RunCategoryRender. Track which kept buttons we've used per key.
    local usedKeptButtons = {}
    for key in pairs(buttonsToKeep) do
        usedKeptButtons[key] = 0
    end

    -- Reset last button tracking for drop indicator
    lastButtonByCategory = {}

    categoryRender = {
        items = layout.items,
        cursor = 1,
        buttonsToKeep = buttonsToKeep,
        usedKept = usedKeptButtons,
        reused = 0,
        acquired = 0,
        released = #buttonsToRelease,
        occupied = occupiedSlotCount,
        iconSize = iconSize,
        hasSearch = hasSearch,
        isViewingCached = isViewingCached,
    }
    -- This render draws from the current scanner cache, so it already covers any
    -- change a cancelled render was holding back.
    categoryRenderNeedsUpdate = false
    RunCategoryRender(CATEGORY_RENDER_FIRST_BUDGET_MS)
end

-- Draw one item of the category layout: reuse a kept button for its item key or
-- acquire one, then record it in the incremental-update tables. Pseudo items
-- (Empty/Soul/Quiver) go into pseudoItemButtons only, exactly as before (Rule 1).
RenderCategoryItem = function(st, index)
    local itemInfo = st.items[index]
    local iconSize = st.iconSize
    local itemData = itemInfo.item.itemData
    local slotKey = GetSlotKey(itemData.bagID, itemData.slot)
    local itemKey = GetItemKey(itemData)

    -- Try to reuse existing button for this item key
    local button
    local kept = itemKey and st.buttonsToKeep[itemKey]
    if kept then
        local used = st.usedKept[itemKey]
        if used < #kept then
            button = kept[used + 1]
            st.usedKept[itemKey] = used + 1
            st.reused = st.reused + 1
        end
    end

    -- Acquire new button if no reusable one found
    if not button then
        button = ItemButton:Acquire(frame.container)
        st.acquired = st.acquired + 1
    end

    -- Store category info before SetItem so it can use it for display logic
    button.categoryId = itemInfo.categoryId

    ItemButton:SetItem(button, itemData, iconSize, st.isViewingCached)

    -- Apply spotlight search highlighting
    if st.hasSearch then
        ItemButton:SetSearchState(button, SearchBar:ItemMatchesFilters(frame, itemData))
    else
        ItemButton:ClearSearchState(button)
    end

    -- Store layout position for drag-drop indicator
    button.iconSize = iconSize
    button.layoutX = itemInfo.x
    button.layoutY = itemInfo.y
    button.layoutIndex = index
    -- Not "containerFrame": the Forever template reads that field as a Blizzard bag
    -- frame (IsCombined -> IsCombinedBagContainer) when it clears an empty slot
    button.gudaContainer = frame.container

    button.wrapper:ClearAllPoints()
    button.wrapper:SetPoint("TOPLEFT", frame.container, "TOPLEFT", itemInfo.x, itemInfo.y)

    -- Don't track Empty/Soul category pseudo-item in incremental update structures
    -- It represents aggregated empty slots, not a real item slot
    -- But DO track it separately for proper release
    -- Use a unique key combining pseudo-item type and categoryId to avoid overwrites
    -- when multiple pseudo-items (Empty, Soul) are in the same merged group
    if itemData.isEmptySlots then
        local prefix
        if itemData.isSoulSlots then
            prefix = "Soul:"
        elseif itemData.isQuiverSlots then
            prefix = "Quiver:"
        elseif itemData.isReagentSlots then
            prefix = "Reagent:"
        else
            prefix = "Empty:"
        end
        local pseudoKey = prefix .. itemInfo.categoryId
        pseudoItemButtons[pseudoKey] = button
    else
        -- Store button by slot key for incremental updates (legacy)
        buttonsBySlot[slotKey] = button
        cachedItemData[slotKey] = itemData.itemID
        cachedItemCount[slotKey] = itemData.count
        cachedItemCategory[slotKey] = itemInfo.categoryId
        CacheChargesForSlot(slotKey, itemData.bagID, itemData.slot)

        -- Store by bagID for fast bag-specific lookups
        local bagID = itemData.bagID
        if not buttonsByBag[bagID] then
            buttonsByBag[bagID] = {}
        end
        buttonsByBag[bagID][itemData.slot] = button

        -- Store by item key for smart button reuse
        if itemKey then
            if not buttonsByItemKey[itemKey] then
                buttonsByItemKey[itemKey] = {}
            end
            table.insert(buttonsByItemKey[itemKey], button)
        end
    end

    -- Store button position for reflow detection
    buttonPositions[button] = {x = itemInfo.x, y = itemInfo.y, index = index}

    -- Store item info for incremental comparison
    table.insert(categoryViewItems, {
        itemKey = itemKey,
        bagID = itemData.bagID,
        slot = itemData.slot,
        slotKey = slotKey,
        categoryId = itemInfo.categoryId,
        count = itemData.count,
        x = itemInfo.x,
        y = itemInfo.y,
        index = index,
    })

    table.insert(itemButtons, button)

    -- Track last button per category (for drop indicator anchor)
    if itemInfo.categoryId then
        lastButtonByCategory[itemInfo.categoryId] = button
    end
end

-- Every item is drawn: publish the layout to IncrementalUpdate and the fast reopen.
local function FinishCategoryRender(st)
    categoryRender = nil
    categoryRenderDriver:Hide()

    ns:Debug(string.format("Category refresh: %d reused, %d acquired, %d released",
        st.reused, st.acquired, st.released))

    -- Save current layout for next incremental update comparison
    lastCategoryLayout = categoryViewItems
    lastOccupiedSlotCount = st.occupied

    layoutCached = true

    -- Bags changed while this render was drawing an older snapshot. Run the update
    -- now, through the same view-aware gate a live BAG_UPDATE takes.
    if categoryRenderNeedsUpdate then
        categoryRenderNeedsUpdate = false
        if frame and frame:IsShown() then
            ns.OnBagsUpdated(nil)
        end
    end
end

-- Draw items until budgetMs is spent, then let the driver resume next frame.
-- The budget holds in combat too. Bags are opened in combat all the time (unlike the
-- bank), and finishing in one go there is exactly the "script ran too long" this
-- render exists to avoid. Chunking changes only when each button is set up, not
-- which buttons are reused, acquired or moved, so it does nothing in combat that the
-- single pass did not.
RunCategoryRender = function(budgetMs)
    local st = categoryRender
    if not st then
        categoryRenderDriver:Hide()
        return
    end
    ns:ProfileStart("Refresh.categoryChunk")
    local startT = debugprofilestop()
    local n = #st.items
    while st.cursor <= n do
        RenderCategoryItem(st, st.cursor)
        st.cursor = st.cursor + 1
        -- Check the clock every few items to amortise the timer call.
        if st.cursor % 4 == 0 and st.cursor <= n
            and debugprofilestop() - startT > budgetMs then
            categoryRenderDriver:Show()
            ns:ProfileStop("Refresh.categoryChunk")
            return
        end
    end
    ns:ProfileStop("Refresh.categoryChunk")
    FinishCategoryRender(st)
end

categoryRenderDriver:SetScript("OnUpdate", function()
    RunCategoryRender(CATEGORY_RENDER_BUDGET_MS)
end)

-- PLAYER_REGEN_DISABLED fires before lockdown starts. A render in flight keeps its
-- per-frame budget into combat when the pool can cover the rest of it (EnsureCombatPool
-- sizes it to), so the pull never pays for a whole rebuild in one frame. Only when the
-- pool is short does it finish here, outside combat (Rule 3: don't create buttons once
-- combat has started). Same test as CanRebuildCategoryInCombat, asked directly because
-- InCombatLockdown() still reads false inside this handler.
Events:Register("PLAYER_REGEN_DISABLED", function()
    if not categoryRender then return end
    if ItemButton:CanCoverRelayout(CountBaggedItems() + PSEUDO_SLOT_MARGIN, #itemButtons) then
        return
    end
    ns:Debug("Combat start: pool short, finishing category render now")
    RunCategoryRender(math.huge)
end, categoryRenderDriver)

-- Register for combat end event to execute pending actions and refresh open bags
RegisterCombatEndCallback = function()
    if combatLockdownRegistered then return end
    combatLockdownRegistered = true

    Events:Register("PLAYER_REGEN_ENABLED", function()
        if pendingAction == "show" then
            pendingAction = nil
            BagFrame:Show()
        elseif frame and frame:IsShown() then
            -- Bags were already open during combat - refresh to catch any changes
            BagScanner:ScanAllBags()
            BagFrame:Refresh()
        end
    end, BagFrame)
end

function BagFrame:Toggle()
    if not frame then
        frame = CreateBagFrame()
        RestoreFramePosition()
    end

    ns:ProfileStart("Toggle")
    if frame:IsShown() then
        self:Hide()  -- keeps buttons for a fast reopen (see Hide)
    elseif pendingAction then
        pendingAction = nil  -- a second press while waiting for combat end cancels the open
    else
        self:Show()  -- takes the fast-reopen path when nothing changed
    end
    ns:ProfileStop("Toggle")
end

-- Re-apply per-button dimming (search + open-window fade) without a relayout.
-- SituationFade calls this when a vendor/auction/mail/trade window opens or
-- closes. A hidden frame is caught up on its next Show instead.
function BagFrame:ReapplyItemStates()
    if layoutCached and frame and frame:IsShown() then
        ItemButton:ApplySearchStates(frame, itemButtons)
    end
end

-- True when the frame is hidden but still holding a valid, unchanged layout, so
-- it can be re-shown without a scan/rebuild. Requires layoutCached (any layout
-- invalidation clears it) and no changes accumulated while hidden.
--
-- categoryLayoutStale is what makes a bag toggle collapse ghost slots: reopening
-- is the player's cue that they are done removing items, and it is the contract
-- Rule 1 documents ("visible until toggle / Restack & Clean"). Fast reopen still
-- applies whenever no ghosts are being held.
function BagFrame:CanFastReopen()
    return heldHidden
        and layoutCached
        and not dirtyWhileHidden
        and not categoryLayoutStale
        and not viewingCharacter
        and frame and not frame:IsShown()
end

-- Tear down the retained (held-while-hidden) layout: release buttons back to the
-- shared pool and clear layout caches. No-op when the frame is shown or not held,
-- so it is safe to call from other pool consumers (bank/guild bank/mail) on open.
function BagFrame:ReleaseHeld()
    if not heldHidden then return end
    heldHidden = false
    dirtyWhileHidden = false
    heldFreeSlots = nil
    if not frame then return end
    ReleaseAllBagButtons()
    ReleaseAllCategoryHeaders()
    buttonsBySlot = {}
    buttonsByBag = {}
    cachedItemData = {}
    cachedItemCount = {}
    cachedItemCharges = {}
    cachedItemCategory = {}
    buttonsByItemKey = {}
    buttonPositions = {}
    categoryViewItems = {}
    lastCategoryLayout = nil
    lastOccupiedSlotCount = 0
    pseudoItemButtons = {}
    itemButtons = {}
    layoutCached = false
    lastLayoutSettings = nil
    categoryLayoutStale = false
end

function BagFrame:Show()
    if not frame then
        frame = CreateBagFrame()
        RestoreFramePosition()
    end

    -- Restore the stock backpack open sound: Blizzard's bag windows open inside
    -- a hidden parent (UI/BlizzardBags.lua), so ContainerFrame never plays it.
    -- Guarded because OpenAllBags fires repeatedly during mail/vendor sessions.
    if not frame:IsShown() then
        PlaySound(SOUNDKIT and SOUNDKIT.IG_BACKPACK_OPEN or 862)
    end

    -- Fast reopen: the retained layout is still valid — just show it. This is the
    -- common rapid open/close case and skips the full scan + button rebuild.
    -- The free-slot check catches bag changes that slipped past dirtyWhileHidden.
    local canFast = self:CanFastReopen()
    if canFast and CountLiveFreeSlots() ~= heldFreeSlots then
        ns:Debug("BagFrame: free slots changed while hidden, rebuilding")
        canFast = false
        ns:ProfileBump("show.full.freeSlots")
    elseif not canFast and not frame:IsShown() then
        -- Why the fast reopen was skipped (perf logs)
        ns:ProfileBump(not heldHidden and "show.full.notHeld"
            or not layoutCached and "show.full.noLayout"
            or dirtyWhileHidden and "show.full.dirty"
            or categoryLayoutStale and "show.full.stale"
            or "show.full.other")
    end
    if canFast then
        heldHidden = false
        -- Lightweight appearance pass: reconciles search-bar/container/footer state
        -- (cheap, ~4ms) while skipping the per-button restyle loops (already styled).
        ns:ProfileStart("fast.appearance")
        UpdateFrameAppearance(true)
        ns:ProfileStop("fast.appearance")
        ns:ProfileStart("fast.show")
        frame:Show()
        ns:ProfileStop("fast.show")
        -- A vendor/auction/mail/trade window may have opened or closed while hidden
        ItemButton:ApplySearchStates(frame, itemButtons)
        -- Cooldown updates skip hidden buttons; catch up on any that started while closed
        ItemButton:RefreshCooldowns()
        return
    end

    -- Rule 3: the full path below acquires, and Acquire reaches CreateFrame on a secure
    -- template once the pool runs dry. Same gate as every other in-combat rebuild. When
    -- the pool cannot cover it, show the held layout and update it the way
    -- OnBagsUpdated does when the pool is short in combat (stacks joining shown items
    -- land now, new buttons at combat end). With nothing held, open at combat end.
    if not CanRebuildCategoryInCombat() then
        RegisterCombatEndCallback()
        if heldHidden and layoutCached and not viewingCharacter then
            ns:Debug("BagFrame: pool short in combat, showing held layout")
            heldHidden = false
            dirtyWhileHidden = false
            heldFreeSlots = nil
            UpdateFrameAppearance(true)
            frame:Show()
            BagScanner:ScanAllBags()
            self:IncrementalUpdate(nil)
            ItemButton:RefreshCooldowns()
        else
            ns:Debug("BagFrame: pool short in combat, opening at combat end")
            pendingAction = "show"
        end
        return
    end

    -- Full path: drop any stale retained buttons, then rescan and rebuild.
    -- show.total is the whole rebuild inside this one call, which is what the
    -- client's "script ran too long" limit measures. It includes the first
    -- category render chunk.
    ns:ProfileStart(InCombatLockdown() and "show.total.combat" or "show.total")
    ns:ProfileStart("show.releaseHeld")
    if heldHidden then ns:ProfileBump("show.releasedButtons", #itemButtons) end
    self:ReleaseHeld()
    ns:ProfileStop("show.releaseHeld")
    heldHidden = false
    dirtyWhileHidden = false

    usabilityStale = false  -- this scan re-resolves usability
    BagScanner:ScanAllBags()
    -- Clean up Recent items: both expired (time-based) and stale (no longer in bags)
    -- If any items were removed, force full button release to prevent texture artifacts
    local RecentItems = ns:GetModule("RecentItems")
    local needsFullRefresh = false
    ns:ProfileStart("show.recentCleanup")
    if RecentItems then
        -- Pass true to skip event firing since we'll refresh manually
        if RecentItems:Cleanup(true) then needsFullRefresh = true end
        if RecentItems:CleanupStale() then needsFullRefresh = true end
    end
    if needsFullRefresh then
        ns:ProfileBump("show.recentForcedRelease")
        ReleaseAllBagButtons()
        buttonsByItemKey = {}
    end
    ns:ProfileStop("show.recentCleanup")
    self:Refresh()
    ns:ProfileStart("show.appearance")
    UpdateFrameAppearance(true)  -- Refresh already styled every button
    frame:Show()
    ns:ProfileStop("show.appearance")
    ns:ProfileStop("show.total.combat")
    ns:ProfileStop("show.total")
end

function BagFrame:Hide()
    if not frame then return end

    -- Already hidden: nothing to do. Blizzard's CloseAllBags/CloseBag/CloseBackpack
    -- route here and fire while the bags are closed; re-running the hold logic then
    -- would reset dirtyWhileHidden and wipe changes looted while hidden, so the next
    -- open fast-reopens a stale layout.
    if not frame:IsShown() then return end

    PlaySound(SOUNDKIT and SOUNDKIT.IG_BACKPACK_CLOSE or 863)

    ns:ProfileStart("Hide")

    -- Capture state BEFORE frame:Hide(): the frame's OnHide hook clears the search
    -- and resets viewingCharacter, both of which would make a retained layout stale.
    -- A retained layout is only valid for the current character with no active search.
    local canHold = layoutCached
        and not viewingCharacter
        and not SearchBar:HasActiveFilters(frame)

    frame:Hide()
    -- Reset transient search toggle so next open starts collapsed
    self:ResetSearchToggle()

    -- Cancel drag state tracking
    isDraggingItem = false
    if dragCheckTicker then
        dragCheckTicker:Cancel()
        dragCheckTicker = nil
    end
    local DragFlyoutBar = ns:GetModule("DragFlyoutBar")
    if DragFlyoutBar then
        DragFlyoutBar:OnDragEnd()
    end
    local CategoryFlyout = ns:GetModule("CategoryFlyout")
    if CategoryFlyout then
        CategoryFlyout:Hide()
    end

    heldHidden = true
    if canHold then
        -- Keep buttons + layout so the next open is near-instant. Released later
        -- by ReleaseHeld if anything changes while hidden (see CanFastReopen).
        dirtyWhileHidden = false
        heldFreeSlots = CountLiveFreeSlots()
    else
        -- Stale/invalid layout — tear it down so the next open rebuilds cleanly.
        self:ReleaseHeld()
    end
    ns:ProfileStop("Hide")
end

function BagFrame:IsShown()
    return frame and frame:IsShown()
end

function BagFrame:InvalidateLayout()
    layoutCached = false
end

function BagFrame:GetFrame()
    return frame
end

function BagFrame:GetViewingCharacter()
    return viewingCharacter
end

-- Returning to the current character renders from the scanner cache, which still
-- holds the isUsable values from before a skill/level change that happened while
-- another character was on screen. Rescan first, while viewingCharacter is still
-- set, so nothing live-updates the other character's layout mid-scan.
local function RescanIfUsabilityStale()
    if usabilityStale then
        usabilityStale = false
        BagScanner:ScanAllBags()
    end
end

function BagFrame:ViewCharacter(fullName, charData)
    if not fullName then RescanIfUsabilityStale() end
    viewingCharacter = fullName
    Header:SetViewingCharacter(fullName, charData)

    UpdateFrameAppearance(true)  -- Refresh below restyles buttons
    self:Refresh()
end

function BagFrame:IsViewingCached()
    return viewingCharacter ~= nil
end

-- A rescan can flip an item's usable verdict while it never leaves its slot
-- (fresh scan after reopen, skill-up), so an unchanged itemID is not enough to
-- skip the repaint: the red overlay would keep the old verdict until the item moves.
local function UsabilityChanged(button, newItemData)
    local shown = button.itemData
    return newItemData ~= nil and shown ~= nil and shown.itemID ~= nil
        and shown.isUsable ~= newItemData.isUsable
end

-- Incremental update: only update changed slots without full layout recalculation
-- dirtyBags: optional table of {bagID = true} for bags that changed
function BagFrame:IncrementalUpdate(dirtyBags)
    if not frame or not frame:IsShown() then return end

    -- Never do incremental updates while viewing a cached character
    -- Live bag events should not affect cached character display
    if viewingCharacter then return end

    -- A category render is still drawing: its tables are half-built. Let it finish,
    -- then FinishCategoryRender runs the update against the complete layout.
    if categoryRender then
        categoryRenderNeedsUpdate = true
        return
    end

    -- Recent items removal is now handled by ghost slots in incremental update
    -- Just clear the flag so it doesn't accumulate
    local RecentItems = ns:GetModule("RecentItems")
    if RecentItems then
        RecentItems:WasItemRemoved()  -- Clear the flag, but don't force refresh
    end

    if not layoutCached then
        -- No cached layout, do full refresh
        self:Refresh()
        return
    end

    -- A bag was equipped, removed or swapped for a different size: the rendered layout
    -- has no cells for the new capacity and no per-slot reconciliation below can create
    -- them. Rebuild instead. viewingCharacter already returned above.
    if Utils:ContainerCapacitySig(Constants.BAG_IDS) ~= lastCapacitySig then
        -- Rule 3: Refresh acquires, and Acquire reaches CreateFrame on a secure template
        -- once the pool runs dry. The gate is not category-only: this guard is the first
        -- thing that makes single/split view rebuild mid-session, so the "single/split
        -- reach Refresh only on a first build" assumption in OnBagsUpdated no longer
        -- holds. CanRebuildCategoryInCombat returns true out of combat, so this costs
        -- nothing in the normal case.
        -- On failure keep the stale layout and let PLAYER_REGEN_ENABLED rebuild, but fall
        -- through to the repaint below rather than returning: dropping the whole update
        -- is what made looted items invisible for the rest of a fight.
        if not CanRebuildCategoryInCombat() then
            ns:Debug("Bag capacity changed - deferred to combat end")
            RegisterCombatEndCallback()
        else
            ns:Debug("Bag capacity changed - forcing rescan + full refresh")
            BagScanner:ScanAllBags()
            layoutCached = false
            self:Refresh()
            return
        end
    end

    local bags = BagScanner:GetCachedBags()
    -- Cache settings once at start (avoid repeated GetSetting calls)
    local iconSize = Database:GetSetting("iconSize")
    local hasSearch = SearchBar:HasActiveFilters(frame)
    local viewType = Database:GetSetting("bagViewType") or "single"
    local isCategoryView = viewType == "category"

    -- If no dirty bags specified, check all (fallback behavior)
    local checkAllBags = not dirtyBags or not next(dirtyBags)

    -- Single/split view draw the keyring only up to its last key
    -- (LayoutEngine:GetKeyringShownSlots). A key landing past that, or the last key
    -- leaving, changes how many cells it needs, and the per-slot repaint below only
    -- touches cells that exist. Rebuild, with the same combat guard as a capacity
    -- change above.
    local keyringID = Constants.KEYRING_BAG_ID
    if keyringID and not isCategoryView and Footer:IsKeyringVisible()
        and (checkAllBags or dirtyBags[keyringID]) then
        local drawn = 0
        if buttonsByBag[keyringID] then
            for _ in pairs(buttonsByBag[keyringID]) do drawn = drawn + 1 end
        end
        if drawn ~= LayoutEngine:GetKeyringShownSlots(keyringID, nil, false) then
            if not CanRebuildCategoryInCombat() then
                ns:Debug("Keyring size changed - deferred to combat end")
                RegisterCombatEndCallback()
            else
                ns:Debug("Keyring size changed - full refresh")
                layoutCached = false
                self:Refresh()
                return
            end
        end
    end

    -- Category view: Item-key-based button reuse for efficiency
    -- Buttons are tracked by item key, not by slot
    -- When items move, the SAME button follows - no expensive SetItem call needed
    if isCategoryView then
        local CategoryManager = ns:GetModule("CategoryManager")

        -- Build map of current items from bag data (by item key)
        -- Item keys present this pass. Only ever asked "does this key exist" and
        -- "how many keys", so a set + counter -- it used to hold a per-item entry
        -- table and a per-key array that nothing read.
        local currentItemKeys = {}     -- itemKey -> true
        local uniqueItemCount = 0
        local currentItemsBySlot = {}  -- slotKey -> {itemData, itemKey, category}
        local totalCurrentItems = 0

        -- Check soul/quiver bag status for category override (must match BuildCategorySections logic)
        local BagClassifier = ns:GetModule("BagFrame.BagClassifier")
        local Database = ns:GetModule("Database")
        local hideSoulItems = Database and Database:GetSetting("hideSoulItems")
        local hideQuiverItems = Database and Database:GetSetting("hideQuiverItems")
        local soulCategoryEnabled = false
        local quiverCategoryEnabled = false
        if CategoryManager then
            local cats = CategoryManager:GetCategories()
            local soulDef = cats and cats.definitions and cats.definitions["Soul"]
            soulCategoryEnabled = soulDef and soulDef.enabled
            local quiverDef = cats and cats.definitions and cats.definitions["Quiver"]
            quiverCategoryEnabled = quiverDef and quiverDef.enabled
        end

        local bagsToShow = Constants.BAG_IDS  -- Player bags
        for _, bagID in ipairs(bagsToShow) do
            local bagData = bags[bagID]
            if bagData and bagData.slots then
                -- Detect soul/quiver bags for category override
                local bagType = BagClassifier and BagClassifier:GetBagType(bagID) or "regular"
                local isSoulBag = (bagType == "soul")
                local isQuiverBag = (bagType == "quiver" or bagType == "ammo")

                for slot, itemData in pairs(bagData.slots) do
                    if itemData then
                        local itemKey = GetItemKey(itemData)
                        local slotKey = GetSlotKey(bagID, slot)
                        -- Quiver/ammo and Soul bag items use their pseudo-category overrides
                        -- (same as BuildCategorySections)
                        local category
                        if quiverCategoryEnabled and isQuiverBag and not hideQuiverItems then
                            category = "Quiver"
                        elseif soulCategoryEnabled and isSoulBag and not hideSoulItems then
                            category = "Soul"
                        else
                            category = CategoryManager and CategoryManager:CategorizeItem(itemData, bagID, slot, false) or "Miscellaneous"
                        end

                        if not currentItemKeys[itemKey] then
                            currentItemKeys[itemKey] = true
                            uniqueItemCount = uniqueItemCount + 1
                        end
                        currentItemsBySlot[slotKey] = {
                            itemData = itemData,
                            itemKey = itemKey,
                            category = category,
                        }
                        totalCurrentItems = totalCurrentItems + 1
                    end
                end
            end
        end

        -- The number a button draws, for the layout that is actually on screen.
        --
        -- Grouped, one button stands in for every slot in a category sharing an
        -- itemID, and the number it draws is the SUM across those slots
        -- (LayoutEngine builds a consolidated record whose count is that sum, and
        -- RefreshCategoryView caches that total). buttonsBySlot holds only the
        -- group's first slot, so reading one slot's count here either does
        -- nothing or repaints a grouped stack with a single stack's number --
        -- which is why crafting from a non-owning stack left the pre-craft total
        -- on screen until Restack & Clean dropped layoutCached.
        --
        -- Partitioned by (category, itemID) because that is exactly how
        -- BuildCategorySections groups: per section, keyed on itemData.itemID.
        -- Not by itemKey -- that is link:quality:isBound, which is both finer than
        -- itemID (two stacks of one itemID with different links would undercount)
        -- and blind to the section split, so the same itemID sitting in a soul or
        -- quiver bag -- which gets its own pseudo-category above -- would hand both
        -- of its buttons the combined total.
        --
        -- Built once on first use in a single O(slots) pass; a 200-slot bag must
        -- not re-walk a group once per member. Ungrouped layouts never build it.
        local groupTotals  -- category -> itemID -> summed count
        local function CountForSlot(currentSlot)
            local itemData = currentSlot.itemData
            if not lastLayoutWasGrouped then return itemData.count end
            local itemID = itemData.itemID
            if not itemID then return itemData.count end
            if not groupTotals then
                groupTotals = {}
                for _, slotInfo in pairs(currentItemsBySlot) do
                    local d = slotInfo.itemData
                    local id = d.itemID
                    if id then
                        local byID = groupTotals[slotInfo.category]
                        if not byID then
                            byID = {}
                            groupTotals[slotInfo.category] = byID
                        end
                        byID[id] = (byID[id] or 0) + (d.count or 1)
                    end
                end
            end
            local byID = groupTotals[currentSlot.category]
            return (byID and byID[itemID]) or itemData.count
        end

        -- Count available ghost slots (buttons that are or will become empty)
        -- This includes:
        -- 1. Buttons already showing empty (cachedItemData is nil)
        -- 2. Buttons for slots that are NOW empty in currentItemsBySlot (item was removed)
        local ghostSlots = {}  -- Array of {slotKey, button} for reuse
        -- Slots that lost their item in THIS pass. Distinct from #ghostSlots,
        -- which also counts holes left by earlier passes; the Empty/Quiver
        -- visibility check below needs to know whether the free slots it just
        -- noticed are the ones about to be painted as ghosts.
        local slotsFreedThisPass = 0
        for slotKey, button in pairs(buttonsBySlot) do
            if not cachedItemData[slotKey] then
                -- This button is already showing empty (ghost) - available for reuse
                table.insert(ghostSlots, {slotKey = slotKey, button = button})
            elseif not currentItemsBySlot[slotKey] then
                -- This button's slot is now empty (item was removed) - will become ghost
                table.insert(ghostSlots, {slotKey = slotKey, button = button})
                slotsFreedThisPass = slotsFreedThisPass + 1
            end
        end

        -- Check if we need full refresh:
        -- 1. If unique item count increased beyond available buttons + ghosts
        -- 2. If the Empty/Quiver pseudo-category has to disappear (or appear
        --    without a removal behind it)
        -- 3. If any item changed categories
        -- 4. If any occupied slot has nothing on screen drawing it
        local needsFullRefresh = false

        -- Count total cached buttons (excluding ghosts and slots that will become ghosts)
        local totalCachedButtons = 0
        for slotKey in pairs(buttonsBySlot) do
            if cachedItemData[slotKey] and currentItemsBySlot[slotKey] then
                -- Button has cached data AND slot still has an item (not becoming ghost)
                totalCachedButtons = totalCachedButtons + 1
            end
        end

        -- With item grouping, compare unique item types (keys) vs buttons, not slots vs buttons
        -- Multiple slots with same item share one button (uniqueItemCount counted above)

        -- If more unique items than buttons + ghosts, need full refresh
        local totalAvailable = totalCachedButtons + #ghostSlots
        ns:Debug("CategoryView check: items=", totalCurrentItems, "unique=", uniqueItemCount, "cached=", totalCachedButtons, "ghosts=", #ghostSlots, "total=", totalAvailable)
        if uniqueItemCount > totalAvailable then
            ns:Debug("CategoryView REFRESH: more unique items", uniqueItemCount, "than available slots", totalAvailable)
            needsFullRefresh = true
        end

        -- Live empty slot counts over the containers the last rebuild rendered, through
        -- the same function the rebuild used (see LayoutEngine:CountLiveEmptySlots).
        -- No rendered list means no trustworthy count: rebuild (deferred like every
        -- other needsFullRefresh, so combat stays safe) and skip the pseudo checks.
        local haveCounts = lastCategoryBagsToShow ~= nil
        local emptyCount, firstEmptyBagID, firstEmptySlot = 0, nil, nil
        local soulEmptyCount, firstSoulBagID, firstSoulSlot = 0, nil, nil
        local quiverEmptyCount, firstQuiverBagID, firstQuiverSlot = 0, nil, nil
        local reagentEmptyCount, firstReagentBagID, firstReagentSlot = 0, nil, nil
        if haveCounts then
            emptyCount, firstEmptyBagID, firstEmptySlot,
                soulEmptyCount, firstSoulBagID, firstSoulSlot,
                quiverEmptyCount, firstQuiverBagID, firstQuiverSlot,
                reagentEmptyCount, firstReagentBagID, firstReagentSlot =
                LayoutEngine:CountLiveEmptySlots(lastCategoryBagsToShow)
        else
            needsFullRefresh = true
        end

        -- Check if the Empty/Quiver pseudo-category has to appear or disappear.
        --
        -- Split by direction. The section DISAPPEARING means the last free slot
        -- just got filled — an addition, so rebuild now. The section APPEARING
        -- because slots were freed is the vendoring case, and rebuilding there is
        -- exactly what Rule 1 forbids: the freed slots are already on screen as
        -- ghost holes, so the section can wait for the player (bag toggle,
        -- Restack & Clean). Appearing with nothing freed this pass means the slots
        -- came from somewhere else — a larger bag was equipped — and there is no
        -- ghost standing in for them, so that still rebuilds immediately.
        --
        -- "Needs a button" also requires the category to be enabled (PseudoNeedsButton):
        -- a disabled category never gets one, and without that test every event would
        -- read it as missing and rebuild. The Reagent pseudo button lives in the Empty
        -- section, so it follows the Empty category's enabled state.
        if haveCounts then
            local emptyVerdict = PseudoVisibilityChange("Empty", "Empty", emptyCount, slotsFreedThisPass)
            local quiverVerdict = PseudoVisibilityChange("Quiver", "Quiver", quiverEmptyCount, slotsFreedThisPass)
            local reagentVerdict = PseudoVisibilityChange("Reagent", "Empty", reagentEmptyCount, slotsFreedThisPass)
            if emptyVerdict == "refresh" or quiverVerdict == "refresh" or reagentVerdict == "refresh" then
                needsFullRefresh = true
            end
            if emptyVerdict == "defer" or quiverVerdict == "defer" or reagentVerdict == "defer" then
                categoryLayoutStale = true
            end
        end

        -- Detect items whose category has become Soul/Quiver since the last layout.
        -- Two cases need a full refresh:
        --   1. Brand-new slot: an item was looted into a previously empty soul/quiver bag slot
        --      (tracked only by the pseudo button before).
        --   2. Re-classified slot: BagClassifier returned "regular" on first render (live
        --      bagFamily not yet ready), the slot was placed under "Reagent"/"Miscellaneous"
        --      etc., then on a later BAG_UPDATE the bag is correctly classified as soul/quiver.
        --      Without this check the section would stay empty until a manual view toggle.
        if not needsFullRefresh and lastCategoryLayout then
            local prevSlotCategory = {}
            for _, prevItem in ipairs(lastCategoryLayout) do
                if prevItem.slotKey then
                    prevSlotCategory[prevItem.slotKey] = prevItem.categoryId
                end
            end
            for slotKey, currentSlot in pairs(currentItemsBySlot) do
                if currentSlot.category == "Soul" or currentSlot.category == "Quiver" then
                    local prev = prevSlotCategory[slotKey]
                    if prev == nil or prev ~= currentSlot.category then
                        ns:Debug("CategoryView REFRESH: slot", slotKey,
                            "category changed", tostring(prev), "->", currentSlot.category)
                        needsFullRefresh = true
                        break
                    end
                end
            end
        end

        -- Update pseudo-item counters and slot references directly (if no full refresh needed)
        if not needsFullRefresh then
            LayoutEngine:UpdatePseudoButton(FindPseudoItemButton("Empty"), emptyCount, firstEmptyBagID, firstEmptySlot)
            LayoutEngine:UpdatePseudoButton(FindPseudoItemButton("Soul"), soulEmptyCount, firstSoulBagID, firstSoulSlot)
            LayoutEngine:UpdatePseudoButton(FindPseudoItemButton("Quiver"), quiverEmptyCount, firstQuiverBagID, firstQuiverSlot)
            -- The live icon, read only while the button exists: a same-size reagent bag
            -- swap keeps the layout, so the icon has to follow here
            local reagentButton = FindPseudoItemButton("Reagent")
            local reagentIcon = reagentButton and firstReagentBagID
                and GetInventoryItemTexture("player", C_Container.ContainerIDToInventoryID(firstReagentBagID))
            LayoutEngine:UpdatePseudoButton(reagentButton, reagentEmptyCount, firstReagentBagID, firstReagentSlot, reagentIcon)
        end

        -- totalCurrentItems is already an occupied-slot count, matching what
        -- RefreshCategoryView stores.
        lastOccupiedSlotCount = totalCurrentItems

        -- Check for category changes in existing items
        if not needsFullRefresh and lastCategoryLayout then
            for _, prevItem in ipairs(lastCategoryLayout) do
                local currentSlot = currentItemsBySlot[prevItem.slotKey]
                if currentSlot then
                    if prevItem.categoryId ~= currentSlot.category then
                        ns:Debug("CategoryView REFRESH: category changed at", prevItem.slotKey)
                        needsFullRefresh = true
                        break
                    end
                end
            end
        end

        -- An occupied slot that nothing on screen is drawing forces a full refresh.
        --
        -- Tested by identity, not by counting ghosts against a budget, because
        -- ghost reuse below is identity-based: the only branch that re-fills a
        -- ghost is the one keyed on this same slotKey ("Ghost slot getting an item
        -- back"), and nothing re-points a ghost at a different slot. Treating
        -- ghosts as N spare buttons lets a real case through — sell one item (one
        -- ghost at slot Y), loot into slot X while the vendor keeps grouping
        -- suppressed, and "1 > 1" is false, so the incremental passes run, they
        -- only ever walk buttonsBySlot, and the looted item is never drawn at all.
        --
        -- What counts as "nothing is drawing it" depends on the layout on screen.
        -- Ungrouped, every item owns a button, so a slot without one is undrawn.
        -- Grouped, one button stands in for every slot sharing an item key, so
        -- most slots have no button by design — demanding one there would send
        -- every vendor sale down the full-refresh path and wipe the ghosts this
        -- whole mechanism exists to keep.
        --
        -- The stand-in only counts while it survives this pass: buttonsByItemKey
        -- still lists a button that is about to be ghosted, so the test is
        -- "a button sitting at a slot that is still occupied", not "a button
        -- filed under the key". Sell the one stack of linen that happens to own
        -- the group's button and the remaining stacks would otherwise vanish.
        if not needsFullRefresh then
            local drawnItemKeys  -- built lazily; ungrouped layouts never need it
            for slotKey, currentSlot in pairs(currentItemsBySlot) do
                if not buttonsBySlot[slotKey] then
                    local drawn = false
                    if lastLayoutWasGrouped then
                        if not drawnItemKeys then
                            drawnItemKeys = {}
                            for otherSlotKey in pairs(buttonsBySlot) do
                                local other = currentItemsBySlot[otherSlotKey]
                                if other then
                                    drawnItemKeys[other.itemKey] = true
                                end
                            end
                        end
                        drawn = drawnItemKeys[currentSlot.itemKey] or false
                    end
                    if not drawn then
                        ns:Debug("CategoryView REFRESH: item at undrawn slot", slotKey)
                        needsFullRefresh = true
                        break
                    end
                end
            end
        end

        if needsFullRefresh then
            ns:Debug("CategoryView: full refresh needed — creating ghosts first")
            -- Clear removed items BEFORE the full refresh so a sold or moved item
            -- doesn't linger for the frame or two until the rebuild lands. These
            -- are short-lived, unlike the ghosts the incremental path creates:
            -- something has to be drawn here, so ScheduleCategoryRefresh below
            -- collapses the layout almost immediately.
            for slotKey, button in pairs(buttonsBySlot) do
                if not button.isEmptySlotButton then
                    local currentSlot = currentItemsBySlot[slotKey]
                    local oldItemID = cachedItemData[slotKey]
                    if not currentSlot and oldItemID then
                        local bID, sID = slotKey:match("^(-?%d+):(%d+)$")
                        bID = tonumber(bID)
                        sID = tonumber(sID)
                        if bID and sID then
                            ItemButton:SetEmpty(button, bID, sID, iconSize, false)
                            cachedItemData[slotKey] = nil
                            cachedItemCount[slotKey] = nil
                            cachedItemCharges[slotKey] = nil
                        end
                    end
                end
            end
            -- Also handle grouped items that disappeared entirely
            for itemKey, buttons in pairs(buttonsByItemKey) do
                if not currentItemKeys[itemKey] then
                    for _, button in ipairs(buttons) do
                        for slotKey, btn in pairs(buttonsBySlot) do
                            if btn == button and cachedItemData[slotKey] then
                                local bID, sID = slotKey:match("^(-?%d+):(%d+)$")
                                bID = tonumber(bID)
                                sID = tonumber(sID)
                                if bID and sID then
                                    ItemButton:SetEmpty(button, bID, sID, iconSize, false)
                                    cachedItemData[slotKey] = nil
                                    cachedItemCount[slotKey] = nil
                                    cachedItemCharges[slotKey] = nil
                                end
                                break
                            end
                        end
                    end
                end
            end
            -- Deferred full refresh to update layout structure (category changes,
            -- new items, etc.). Kept to a frame or two — a looted or split item
            -- must not sit invisible while the old layout is still on screen.
            -- Reaching here means something has to be DRAWN; a pass that only
            -- freed slots never gets this far, it leaves ghosts standing instead.
            ScheduleCategoryRefresh()
            -- Update footer and return
            local regularTotal, regularFree, specialBags = BagScanner:GetDetailedSlotCounts()
            local totalSlots, freeSlots = BagScanner:GetTotalSlots()
            Footer:UpdateSlotInfo(totalSlots - freeSlots, totalSlots, regularTotal, regularFree, specialBags)
            Footer:Update()
            return
        end

        -- No full refresh needed - do incremental updates
        ns:Debug("CategoryView: INCREMENTAL update starting, items=", totalCurrentItems, "ghosts=", #ghostSlots)
        local buttonsReused = 0
        local buttonsUpdated = 0
        local countUpdates = 0
        local ghostsCreated = 0
        local ghostsReused = 0

        -- First pass: Update existing slots (same slot, same or different item)
        for slotKey, button in pairs(buttonsBySlot) do
            -- Skip the Empty category pseudo-item button (it represents aggregated empty slots, not a real item)
            if not button.isEmptySlotButton then
                local currentSlot = currentItemsBySlot[slotKey]
                local oldItemID = cachedItemData[slotKey]

                if currentSlot then
                -- Slot has an item now
                local newItemData = currentSlot.itemData
                local newItemID = newItemData.itemID
                -- Same itemID can still be a different instance (ilvl/bonus swap);
                -- compare the displayed link so a same-name/different-ilvl swap
                -- isn't treated as "unchanged".
                local linkChanged = button.itemData and newItemData.link ~= button.itemData.link
                -- A button painted from a record captured mid-load has an icon
                -- that never arrived. Both links are nil in that case, so
                -- linkChanged is false and this pass would skip SetItem and leave
                -- the slot blank for good. Repaint until the record is finished --
                -- this only ever adds SetItem calls, it never releases a button or
                -- changes which slots have one.
                local wasIncomplete = button.itemData
                    and (button.itemData.dataPending or button.itemData.texture == nil)

                if oldItemID == newItemID and not linkChanged and not wasIncomplete
                    and not UsabilityChanged(button, newItemData) then
                    -- Same item - just check count. CountForSlot, not
                    -- newItemData.count: grouped, the cached value is the whole
                    -- group's total and one slot's count would never match it.
                    local oldCount = cachedItemCount[slotKey]
                    local newCount = CountForSlot(currentSlot)
                    if oldCount ~= newCount then
                        SetItemButtonCount(button, newCount)
                        cachedItemCount[slotKey] = newCount
                        countUpdates = countUpdates + 1
                    end
                    -- Item identity unchanged but charges may have decremented
                    -- (Wizard Oil, Sharpening Stone, scrolls, etc.)
                    RefreshChargesForReusedButton(button, newItemData.bagID, newItemData.slot, slotKey)
                    buttonsReused = buttonsReused + 1
                elseif oldItemID == nil then
                    -- Ghost slot getting an item back - update it
                    ItemButton:SetItem(button, newItemData, iconSize, false)
                    -- SetItem paints itemData.count, which is this slot's count.
                    -- Grouped, the button stands in for the whole group, so
                    -- repaint the total. newItemData is BagScanner's live
                    -- record -- never write .count on it, the scanner and the
                    -- saved DB read the same table.
                    local newCount = CountForSlot(currentSlot)
                    if newCount ~= newItemData.count then
                        SetItemButtonCount(button, newCount)
                    end
                    cachedItemData[slotKey] = newItemID
                    cachedItemCount[slotKey] = newCount
                    cachedItemCategory[slotKey] = currentSlot.category
                    CacheChargesForSlot(slotKey, newItemData.bagID, newItemData.slot)
                    ghostsReused = ghostsReused + 1

                    if hasSearch then
                        ItemButton:SetSearchState(button, SearchBar:ItemMatchesFilters(frame, newItemData))
                    else
                        ItemButton:ClearSearchState(button)
                    end
                else
                    -- Different item - update button
                    ItemButton:SetItem(button, newItemData, iconSize, false)
                    -- Same reason as the ghost branch above: SetItem paints this
                    -- slot's count, a grouped button owes the group total.
                    local newCount = CountForSlot(currentSlot)
                    if newCount ~= newItemData.count then
                        SetItemButtonCount(button, newCount)
                    end
                    cachedItemData[slotKey] = newItemID
                    cachedItemCount[slotKey] = newCount
                    cachedItemCategory[slotKey] = currentSlot.category
                    CacheChargesForSlot(slotKey, newItemData.bagID, newItemData.slot)
                    buttonsUpdated = buttonsUpdated + 1

                    if hasSearch then
                        ItemButton:SetSearchState(button, SearchBar:ItemMatchesFilters(frame, newItemData))
                    else
                        ItemButton:ClearSearchState(button)
                    end
                end
            else
                -- Slot is now empty - item was removed (sold/moved/deleted)
                if oldItemID then
                    -- Show ghost slot instead of full refresh
                    -- Parse bagID and slot from slotKey (format: "bagID:slot", bagID can be negative)
                    local bagID, slot = slotKey:match("^(-?%d+):(%d+)$")
                    bagID = tonumber(bagID)
                    slot = tonumber(slot)
                    if bagID and slot then
                        ItemButton:SetEmpty(button, bagID, slot, iconSize, false)
                        cachedItemData[slotKey] = nil
                        cachedItemCount[slotKey] = nil
                        cachedItemCharges[slotKey] = nil
                        if hasSearch then
                            ItemButton:SetSearchState(button, false)
                        else
                            ItemButton:ClearSearchState(button)
                        end
                        ghostsCreated = ghostsCreated + 1
                        -- The hole stays until the player collapses it; a reopen
                        -- must not fast-path past the rebuild it now owes.
                        categoryLayoutStale = true
                    end
                end
            end
            end  -- end if not button.isEmptySlotButton
        end

        -- There is deliberately no second pass over buttonsByItemKey here.
        --
        -- One used to sweep item keys that no longer exist and ghost their buttons,
        -- to catch grouped items whose primary slot was not the one removed. It could
        -- not work, and it actively broke the layout. buttonsByItemKey is only ever
        -- populated by RefreshCategoryView, never maintained incrementally, so after
        -- an item leaves the bags its buttons stay filed under the departed key. The
        -- sweep's own guard was `cachedItemData[slotKey]` -- but the loop above
        -- guarantees that is truthy exactly when the slot is occupied (it writes the
        -- new itemID on every occupied branch and nils it on every emptied one). So
        -- the only button the sweep could ever reach was one the loop above had just
        -- legitimately filled, and it painted that item straight back out as a ghost.
        --
        -- That was the "withdraw into a ghost slot and nothing appears until you
        -- toggle bags" bug: the item was drawn and erased within a single pass.
        -- Removals are already fully handled above, per slot.

        ns:Debug("CategoryView INCREMENTAL: reused=", buttonsReused, "updated=", buttonsUpdated, "counts=", countUpdates, "ghostsNew=", ghostsCreated, "ghostsReused=", ghostsReused)

        -- A ghost's cell was laid out for an item that has since left, so whatever
        -- arrives there is drawn in the departed item's position and under its
        -- categoryId (only ever assigned during a rebuild). The item is visible, but
        -- in the wrong place in its category -- and buttonsByItemKey still files the
        -- button under the old key. Hand off to the same coalesced rebuild an
        -- addition into an undrawn slot already uses, rather than rebuilding inline.
        -- First-wins coalescing keeps a multi-stack withdrawal to one rebuild, and
        -- Refresh cancels the timer it is satisfying.
        --
        -- Not while sorting: a sort empties and refills slots continuously, so this
        -- would be true on nearly every pass and queue a full rebuild every 50ms for
        -- the length of the sort. Sorting owns its own completion refresh (it fires
        -- BAGS_UPDATED when it finishes), same as the lock watcher's guard.
        if ghostsReused > 0 then
            local SortEngine = ns:GetModule("SortEngine")
            if not (SortEngine and (SortEngine:IsSorting() or SortEngine:IsRestacking())) then
                ScheduleCategoryRefresh()
            end
        end

        -- Update footer slot info (show regular bags only, special bags in tooltip)
        local regularTotal, regularFree, specialBags = BagScanner:GetDetailedSlotCounts()
        local totalSlots, freeSlots = BagScanner:GetTotalSlots()
        Footer:UpdateSlotInfo(totalSlots - freeSlots, totalSlots, regularTotal, regularFree, specialBags)
        Footer:Update()
        return
    end

    -- Single view: full incremental update (items stay in fixed slots)
    -- Optimized: Only iterate buttons in dirty bags using buttonsByBag index
    if checkAllBags then
        -- Fallback: check all bags
        for bagID, slotButtons in pairs(buttonsByBag) do
            local bagData = bags[bagID]
            for slot, button in pairs(slotButtons) do
                local slotKey = bagID .. ":" .. slot
                local newItemData = bagData and bagData.slots and bagData.slots[slot]
                local oldItemID = cachedItemData[slotKey]
                local newItemID = newItemData and newItemData.itemID or nil
                -- Same itemID can still be a different instance (ilvl/bonus swap);
                -- compare the displayed link too so an equip-swap of same-name,
                -- different-ilvl items repaints instead of being skipped.
                local linkChanged = newItemData and button.itemData and newItemData.link ~= button.itemData.link
                -- A button painted from a record captured mid-load has an icon
                -- that never arrived, and both links are nil, so neither test
                -- above fires and the slot would stay blank for good.
                local wasIncomplete = newItemData and button.itemData
                    and (button.itemData.dataPending or button.itemData.texture == nil)

                if oldItemID ~= newItemID or linkChanged or wasIncomplete
                    or UsabilityChanged(button, newItemData) then
                    if newItemData then
                        ItemButton:SetItem(button, newItemData, iconSize, false)
                        cachedItemData[slotKey] = newItemID
                        cachedItemCount[slotKey] = newItemData.count
                        CacheChargesForSlot(slotKey, bagID, slot)
                        if hasSearch then
                            ItemButton:SetSearchState(button, SearchBar:ItemMatchesFilters(frame, newItemData))
                        else
                            ItemButton:ClearSearchState(button)
                        end
                    else
                        ItemButton:SetEmpty(button, bagID, slot, iconSize, false)
                        cachedItemData[slotKey] = nil
                        cachedItemCount[slotKey] = nil
                        cachedItemCharges[slotKey] = nil
                        if hasSearch then
                            ItemButton:SetSearchState(button, false)
                        else
                            ItemButton:ClearSearchState(button)
                        end
                    end
                elseif newItemData then
                    -- Same item - only update if count changed (stacking)
                    local oldCount = cachedItemCount[slotKey]
                    if oldCount ~= newItemData.count then
                        SetItemButtonCount(button, newItemData.count)
                        cachedItemCount[slotKey] = newItemData.count
                    end
                    -- Item identity unchanged but charges may have decremented
                    RefreshChargesForReusedButton(button, bagID, slot, slotKey)
                end
            end
        end
    else
        -- Fast path: only check dirty bags (O(dirty bags) instead of O(all buttons))
        for bagID in pairs(dirtyBags) do
            local slotButtons = buttonsByBag[bagID]
            if slotButtons then
                local bagData = bags[bagID]
                for slot, button in pairs(slotButtons) do
                    local slotKey = bagID .. ":" .. slot
                    local newItemData = bagData and bagData.slots and bagData.slots[slot]
                    local oldItemID = cachedItemData[slotKey]
                    local newItemID = newItemData and newItemData.itemID or nil
                    -- Same itemID can still be a different instance (ilvl/bonus
                    -- swap); compare the displayed link too so an equip-swap of
                    -- same-name, different-ilvl items repaints instead of being
                    -- skipped as "unchanged".
                    local linkChanged = newItemData and button.itemData and newItemData.link ~= button.itemData.link
                    -- A button painted from a record captured mid-load has an
                    -- icon that never arrived, and both links are nil, so neither
                    -- test above fires and the slot would stay blank for good.
                    local wasIncomplete = newItemData and button.itemData
                        and (button.itemData.dataPending or button.itemData.texture == nil)

                    if oldItemID ~= newItemID or linkChanged or wasIncomplete
                        or UsabilityChanged(button, newItemData) then
                        -- Item actually changed - update button
                        if newItemData then
                            ItemButton:SetItem(button, newItemData, iconSize, false)
                            cachedItemData[slotKey] = newItemID
                            cachedItemCount[slotKey] = newItemData.count
                            CacheChargesForSlot(slotKey, bagID, slot)
                            if hasSearch then
                                ItemButton:SetSearchState(button, SearchBar:ItemMatchesFilters(frame, newItemData))
                            else
                                ItemButton:ClearSearchState(button)
                            end
                        else
                            ItemButton:SetEmpty(button, bagID, slot, iconSize, false)
                            cachedItemData[slotKey] = nil
                            cachedItemCount[slotKey] = nil
                            cachedItemCharges[slotKey] = nil
                            if hasSearch then
                                ItemButton:SetSearchState(button, false)
                            else
                                ItemButton:ClearSearchState(button)
                            end
                        end
                    elseif newItemData then
                        -- Same item - only update if count changed (stacking)
                        local oldCount = cachedItemCount[slotKey]
                        if oldCount ~= newItemData.count then
                            SetItemButtonCount(button, newItemData.count)
                            cachedItemCount[slotKey] = newItemData.count
                        end
                        -- Item identity unchanged but charges may have decremented
                        RefreshChargesForReusedButton(button, bagID, slot, slotKey)
                    end
                end
            end
        end
    end

    -- Update footer slot info (show regular bags only, special bags in tooltip)
    local regularTotal, regularFree, specialBags = BagScanner:GetDetailedSlotCounts()
    local totalSlots, freeSlots = BagScanner:GetTotalSlots()
    Footer:UpdateSlotInfo(totalSlots - freeSlots, totalSlots, regularTotal, regularFree, specialBags)
    Footer:Update()
end

-- Targeted charges-only refresh — walks already-rendered buttons and updates
-- chargesText for any slot whose charges differ from cache. Skips slots known
-- to have no charges (cache value `false`), so this is free for non-charge items.
-- Triggered by UNIT_SPELLCAST_SUCCEEDED for actions like applying Wizard Oil
-- where BAG_UPDATE may not fire reliably for charge-only state changes.
function BagFrame:RefreshChargesOnly()
    if not frame or not frame:IsShown() then return end
    if viewingCharacter then return end
    if not Database:GetSetting("showCharges") then return end
    local TS = GetTooltipScanner()
    if not TS then return end

    for slotKey, button in pairs(buttonsBySlot) do
        if not button.isEmptySlotButton and button.itemData and button.itemData.bagID then
            local cachedCharges = cachedItemCharges[slotKey]
            if cachedCharges ~= false then
                local bagID = button.itemData.bagID
                local slot = button.itemData.slot
                local newCharges = TS:GetCharges(bagID, slot) or false
                if newCharges ~= cachedCharges then
                    cachedItemCharges[slotKey] = newCharges
                    if button.chargesText then
                        if type(newCharges) == "number" and newCharges > 0 then
                            button.chargesText:SetText("x" .. newCharges)
                            button.chargesText:Show()
                        else
                            button.chargesText:Hide()
                        end
                    end
                end
            end
        end
    end
end

-- dirtyBags: table of {bagID = true} for bags that were updated
ns.OnBagsUpdated = function(dirtyBags)
    ns:Debug("OnBagsUpdated called, frame shown:", frame and frame:IsShown() or false)
    EnsureCombatPool()  -- a bag equipped out of combat raises the slot count
    -- Inventory changed while holding a hidden layout — invalidate the fast reopen.
    if heldHidden and not (frame and frame:IsShown()) then
        dirtyWhileHidden = true
    end
    -- Only auto-refresh when viewing current character
    if not viewingCharacter then
        -- Mid-render, layoutCached is false, so the gate below would restart the
        -- whole rebuild on every bag event (constant while looting). Defer to the
        -- render's finish instead.
        if categoryRender and frame and frame:IsShown() then
            categoryRenderNeedsUpdate = true
            return
        end
        if frame and frame:IsShown() then
            local viewType = Database:GetSetting("bagViewType") or "single"
            ns:Debug("OnBagsUpdated refreshing, viewType:", viewType)
            -- Use incremental update if layout is cached (for both single and category view)
            -- This preserves ghost slots when items are removed
            -- Exception: when groupIdenticalItems is actively grouping (enabled + no interaction
            -- window open), incremental updates can't handle regrouping — force full refresh.
            -- When interaction window IS open, grouping is disabled, so incremental works fine
            -- and preserves ghost slots.
            local groupItems = Database:GetSetting("groupIdenticalItems")
            local groupingActive = viewType == "category" and groupItems
            if groupingActive then
                -- Check if any interaction window suppresses grouping
                local BankFrameModule = ns:GetModule("BankFrame")
                local GuildBankFrameModule = ns:GetModule("GuildBankFrame")
                if (BankFrameModule and BankFrameModule:IsShown())
                    or (GuildBankFrameModule and GuildBankFrameModule:IsShown())
                    or (MerchantFrame and MerchantFrame:IsShown())
                    or (MailFrame and MailFrame:IsShown())
                    or (TradeFrame and TradeFrame:IsShown())
                    or (AuctionFrame and AuctionFrame:IsShown())
                    or (AuctionHouseFrame and AuctionHouseFrame:IsShown())
                    or (ItemSocketingFrame and ItemSocketingFrame:IsShown()) then
                    groupingActive = false  -- Grouping suppressed, incremental is safe
                end
            end
            -- Simple removals (equip/sell/delete) don't need regrouping — allow
            -- incremental update to preserve ghost slots even with grouping active
            if groupingActive and layoutCached and lastOccupiedSlotCount > 0 then
                if CountBaggedItems() < lastOccupiedSlotCount then
                    groupingActive = false  -- Removal only, incremental is safe
                end
            end
            if layoutCached and not groupingActive then
                ns:Debug("OnBagsUpdated: incremental")
                BagFrame:IncrementalUpdate(dirtyBags)
            elseif viewType ~= "category" or CanRebuildCategoryInCombat() then
                -- Rule 3: Refresh acquires, and Acquire reaches CreateFrame on a
                -- secure template once the pool runs dry, so a grouped rebuild must
                -- pass the same capacity test ScheduleCategoryRefresh applies. This
                -- branch used to call Refresh outright, with no combat guard at all.
                --
                -- Only category view is gated: the sizing above is a category-layout
                -- question, and single/split reach here only for a first build, which
                -- behaves exactly as before.
                ns:Debug("OnBagsUpdated: full rebuild")
                BagFrame:Refresh()
            elseif layoutCached then
                -- Grouped, locked down, and the pool cannot cover a rebuild. Do NOT
                -- just defer -- that is the "looted item invisible for the rest of the
                -- fight" bug. Refresh is the only thing that can regroup, but
                -- IncrementalUpdate paints a grouped button's whole-group total via
                -- CountForSlot, so the common loot case (another stack joining one
                -- already on screen) lands now. Anything structural re-queues through
                -- ScheduleCategoryRefresh, which owns the single deferral to
                -- PLAYER_REGEN_ENABLED -- no second queue.
                ns:Debug("OnBagsUpdated: pool short in combat, incremental only")
                BagFrame:IncrementalUpdate(dirtyBags)
            else
                -- No cached layout, so there is nothing to update incrementally.
                ns:Debug("OnBagsUpdated: pool short in combat, deferred to combat end")
                RegisterCombatEndCallback()
            end
        end
    end
end

-- skipButtonRestyle: when true, skip the per-button theme/font/alpha loops. These
-- iterate every active button and are redundant on a normal open — a full rebuild
-- already styles each button in Acquire/SetItem, and a fast reopen retains styling.
-- Only the appearance/hoverBagline SETTING_CHANGED paths (which don't rebuild) need
-- the restyle, so they call this without the flag.
UpdateFrameAppearance = function(skipButtonRestyle)
    if not frame then return end

    local isViewingCached = viewingCharacter ~= nil

    -- Background alpha
    local bgAlpha = Database:GetSetting("bgAlpha") / 100
    local showBorders = Database:GetSetting("showBorders")

    -- Apply theme background (ButtonFrameTemplate for Blizzard, backdrop for Guda)
    Theme:ApplyFrameBackground(frame, bgAlpha, showBorders)

    Header:SetBackdropAlpha(bgAlpha)

    -- Per-button restyle (skipped on the hot open paths — see note above)
    if not skipButtonRestyle then
        -- Update slot background alpha (item icons stay fully visible)
        ItemButton:UpdateSlotAlpha(bgAlpha)
        ItemButton:ApplyThemeTextures()
    end

    -- Update footer button theme colors
    local Footer = ns:GetModule("Footer")
    if Footer then Footer:UpdateTheme() end

    -- Update icon font size and the Tracked/Quest bars. These bars self-update via
    -- their own SETTING_CHANGED handlers, so refreshing them here is only needed
    -- when an appearance setting actually changed (skipButtonRestyle = false).
    if not skipButtonRestyle then
        ItemButton:UpdateFontSize()
        local TrackedBar = ns:GetModule("TrackedBar")
        if TrackedBar then
            TrackedBar:UpdateFontSize()
            TrackedBar:UpdateSize()
        end
        local QuestBar = ns:GetModule("QuestBar")
        if QuestBar then
            QuestBar:UpdateFontSize()
            QuestBar:UpdateSize()
        end
    end

    -- Show/Hide search bar (always hide for cached views)
    local showSearchBar = BagFrame:IsSearchBarVisible()
    local showFooter = Database:GetSetting("showFooter")
    -- Always show footer space for cached views (money display)
    local dynamicFooterHeight = Footer:GetHeight()
    local footerHeight = (not showFooter and not isViewingCached) and Constants.FRAME.PADDING or (dynamicFooterHeight + Constants.FRAME.PADDING + 6)

    local topOffset
    if showSearchBar then
        SearchBar:Show(frame)
        topOffset = -(Header:GetHeight() + SearchBar:GetTotalHeight(frame) + Constants.FRAME.PADDING + 6)
    else
        SearchBar:Hide(frame)
        topOffset = -(Header:GetHeight() + Constants.FRAME.PADDING + 2)
    end
    -- Only re-anchor when the offsets actually changed — an identical SetPoint still
    -- dirties layout and forces frame:Show() to relayout every child button.
    if lastContainerTop ~= topOffset or lastContainerBottom ~= footerHeight then
        frame.container:ClearAllPoints()
        frame.container:SetPoint("TOPLEFT", frame, "TOPLEFT", Constants.FRAME.PADDING, topOffset)
        frame.container:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", -Constants.FRAME.PADDING, footerHeight)
        lastContainerTop = topOffset
        lastContainerBottom = footerHeight
    end

    -- Footer visibility (always show money for cached views)
    if isViewingCached then
        Footer:ShowCached(viewingCharacter)
    elseif showFooter then
        Footer:Show()
    else
        Footer:Hide()
    end

end

-- Settings that only need appearance update (no full refresh)
local appearanceSettings = {
    bgAlpha = true,
    showBorders = true,
    iconFontSize = true,
    trackedBarSize = true,
    trackedBarColumns = true,
    trackedBarSpacing = true,
    questBarSize = true,
    questBarColumns = true,
    questBarSpacing = true,
    theme = true,
    retailEmptySlots = true,
    minimalEmptySlots = true,
}

-- Settings that need both appearance update AND resize
local resizeSettings = {
    showFooter = true,
    showSearchBar = true,
    showFilterChips = true,
    hiddenChips = true,  -- hiding the last chip collapses the strip, changing frame height
}

-- Debounce state for QuestBar toggle
local questBarDebounceTimer = nil
local questBarLastValue = nil
local QUESTBAR_DEBOUNCE_DELAY = 0.2

local accentRefreshQueued = false

local function OnSettingChanged(event, key, value)
    -- Window color: one cheap appearance pass per
    -- frame. The color picker fires this on every drag tick -- falling through to
    -- the full Refresh below would rebuild the bag dozens of times a second. While
    -- hidden, the fast reopen's own appearance pass picks it up.
    if key == "flatWindowColor" then
        if not accentRefreshQueued then
            accentRefreshQueued = true
            C_Timer.After(0, function()
                accentRefreshQueued = false
                if frame and frame:IsShown() then UpdateFrameAppearance(true) end
            end)
        end
        return
    end

    -- Handle QuestBar toggle instantly with debounce for rapid clicks
    if key == "showQuestBar" then
        local QuestBar = ns:GetModule("QuestBar")
        if not QuestBar then return end

        -- Cancel any pending debounce
        if questBarDebounceTimer then
            questBarDebounceTimer:Cancel()
            questBarDebounceTimer = nil
        end

        -- Show/hide instantly on first toggle
        if questBarLastValue == nil or questBarLastValue ~= value then
            if value then
                QuestBar:Show()
                QuestBar:Refresh()
            else
                QuestBar:Hide()
            end
            questBarLastValue = value
        end

        -- Debounce to reset state after rapid clicks settle
        questBarDebounceTimer = C_Timer.NewTimer(QUESTBAR_DEBOUNCE_DELAY, function()
            questBarDebounceTimer = nil
        end)
        return
    end

    -- A setting changed while holding a hidden layout invalidates the fast reopen
    -- (size/columns/view/appearance won't have been applied to the retained buttons).
    if heldHidden and not (frame and frame:IsShown()) then
        dirtyWhileHidden = true
    end

    if not frame or not frame:IsShown() then return end

    -- When changing view type while viewing another character, reset to current character
    if key == "bagViewType" and viewingCharacter then
        RescanIfUsabilityStale()
        viewingCharacter = nil
        Header:SetViewingCharacter(nil, nil)
    end

    if appearanceSettings[key] then
        UpdateFrameAppearance()
    elseif resizeSettings[key] then
        UpdateFrameAppearance(true)  -- Refresh below restyles buttons
        BagFrame:Refresh()
    elseif key == "hoverBagline" then
        -- Refresh footer layout for hover bagline mode (preserves cached view state)
        UpdateFrameAppearance()
    elseif key == "groupIdenticalItems" then
        -- Force full release when toggling item grouping to prevent visual artifacts
        -- Item structure changes fundamentally (grouped vs individual) but keys stay same
        ReleaseAllBagButtons()
        buttonsByItemKey = {}
        BagFrame:Refresh()
    else
        BagFrame:Refresh()
    end
end

SaveFramePosition = function()
    if not frame then return end
    local point, _, relativePoint, x, y = frame:GetPoint()
    Database:SetSetting("framePoint", point)
    Database:SetSetting("frameRelativePoint", relativePoint)
    Database:SetSetting("frameX", x)
    Database:SetSetting("frameY", y)
end

RestoreFramePosition = function()
    if not frame then return end
    local point = Database:GetSetting("framePoint")
    local relativePoint = Database:GetSetting("frameRelativePoint")
    local x = Database:GetSetting("frameX")
    local y = Database:GetSetting("frameY")

    frame:ClearAllPoints()
    if point and x and y then
        frame:SetPoint(point, UIParent, relativePoint, x, y)
    else
        -- Default position: bottom-right corner
        frame:SetPoint("BOTTOMRIGHT", UIParent, "BOTTOMRIGHT", -5, 5)
    end
end

-- Sort bags using SortEngine
function BagFrame:SortBags()
    local SortEngine = ns:GetModule("SortEngine")
    if SortEngine then
        SortEngine:SortBags()
    else
        ns:Print("SortEngine not loaded")
    end
end

-- Restack items and clean ghost slots (for category view)
-- This combines partial stacks without fully sorting the bags
function BagFrame:RestackAndClean()
    if not frame or not frame:IsShown() then return end

    -- Play sound feedback
    PlaySound(SOUNDKIT.IG_BACKPACK_OPEN)

    -- Use SortEngine's restack function (consolidates stacks without sorting)
    local SortEngine = ns:GetModule("SortEngine")
    if SortEngine then
        SortEngine:RestackBags(function()
            -- Callback when restack is complete - now clean ghost slots
            C_Timer.After(0.1, function()
                if frame and frame:IsShown() then
                    -- Release all buttons first (they would be orphaned otherwise)
                    ReleaseAllBagButtons()

                    -- Clear all layout caches (removes ghost slots)
                    buttonsBySlot = {}
                    buttonsByBag = {}
                    cachedItemData = {}
                    cachedItemCount = {}
                    cachedItemCharges = {}
                    cachedItemCategory = {}
                    buttonsByItemKey = {}
                    buttonPositions = {}
                    categoryViewItems = {}
                    lastCategoryLayout = nil
                    lastOccupiedSlotCount = 0
                    pseudoItemButtons = {}
                    layoutCached = false
                    lastLayoutSettings = nil
                
                    -- Rescan and refresh
                    BagScanner:ScanAllBags()
                    BagFrame:Refresh()
                end
            end)
        end)
    else
        -- Fallback if no SortEngine
        BagScanner:ScanAllBags()
        BagFrame:Refresh()
    end
end

-- Clean ghost slots without restacking (used when items are removed externally, e.g., leaving BG)
function BagFrame:Clean()
    if not frame then return end

    -- Release all buttons (they would be orphaned otherwise)
    ReleaseAllBagButtons()

    -- Clear all layout caches (removes ghost slots)
    buttonsBySlot = {}
    buttonsByBag = {}
    cachedItemData = {}
    cachedItemCount = {}
    cachedItemCharges = {}
    cachedItemCategory = {}
    buttonsByItemKey = {}
    buttonPositions = {}
    categoryViewItems = {}
    lastCategoryLayout = nil
    lastOccupiedSlotCount = 0
    pseudoItemButtons = {}
    layoutCached = false
    lastLayoutSettings = nil
    categoryLayoutStale = false

    -- Rescan and refresh
    BagScanner:ScanAllBags()
    if frame:IsShown() then
        BagFrame:Refresh()
    end
end

function BagFrame:TransferMatchedItems()
    if InCombatLockdown() then
        UIErrorsFrame:AddMessage(L["TRANSFER_COMBAT"], 1.0, 0.1, 0.1, 1.0)
        return
    end
    if not frame then return end

    local bags = BagScanner:GetCachedBags()
    if not bags then return end

    -- Determine target bank type for UseContainerItem
    local bankType = nil
    if ns.IsRetail then
        local BankFooter = ns:GetModule("BankFrame.BankFooter")
        if BankFooter then
            local currentBankType = BankFooter:GetCurrentBankType()
            if currentBankType == "warband" then
                bankType = Enum.BankType.Account
            end
        end
    end

    for bagID, bagData in pairs(bags) do
        if bagData.slots then
            for slot, itemData in pairs(bagData.slots) do
                if itemData and itemData.itemID and SearchBar:ItemMatchesFilters(frame, itemData) then
                    C_Container.UseContainerItem(bagID, slot, nil, bankType)
                end
            end
        end
    end
end

Events:Register("SETTING_CHANGED", OnSettingChanged, BagFrame)

-- Refresh when categories are updated (reordered, grouped, etc.)
-- Force full refresh by releasing all buttons since category assignments changed
Events:Register("CATEGORIES_UPDATED", function()
    if frame and frame:IsShown() then
        -- Release all buttons to force full refresh (category assignments changed)
        ReleaseAllBagButtons()
        buttonsByItemKey = {}
        BagFrame:Refresh()
    end
end, BagFrame)

-- Update money display when money changes
Events:Register("PLAYER_MONEY", function()
    if frame and frame:IsShown() then
        Footer:UpdateMoney()
        Database:SaveMoney(GetMoney())
    end
end, BagFrame)

-- Refresh charge counters after the player casts something. Applying Wizard
-- Oil, Sharpening Stones, scrolls, etc. fires UNIT_SPELLCAST_SUCCEEDED but
-- does not always fire BAG_UPDATE for the charge-only state change. The 50ms
-- delay lets the local item record settle before the tooltip is re-scanned.
-- Heavy combat fires this event many times per second; the pending flag
-- coalesces all casts in a 50ms window into a single refresh pass.
local chargesRefreshPending = false
Events:Register("UNIT_SPELLCAST_SUCCEEDED", function(event, unit)
    if unit ~= "player" then return end
    if not frame or not frame:IsShown() then return end
    if viewingCharacter then return end
    if chargesRefreshPending then return end
    chargesRefreshPending = true
    C_Timer.After(0.05, function()
        chargesRefreshPending = false
        BagFrame:RefreshChargesOnly()
    end)
end, BagFrame)

-- Lock self-heal watcher.
--
-- On retail, equipping/swapping an item briefly locks its bag slot, but the
-- *unlock* often does NOT emit ITEM_LOCK_CHANGED for that slot (verified: the
-- slot unlocks ~0.25-0.5s later with no event). Because GudaBags drives the
-- lock visual from events (its custom OnUpdate doesn't poll isLocked like
-- Blizzard's stock button), the slot stays desaturated until the next full
-- refresh (bag toggle). When a slot locks, briefly poll it until it unlocks,
-- then reconcile the visual against the live API.
local lockWatchActive = {}
local function ReconcileSlot(bagID, slotID)
    if not (frame and frame:IsShown() and not viewingCharacter) then return end
    local BagScanner = ns:GetModule("BagScanner")
    if BagScanner then
        BagScanner:ScanDirtyBags({ [bagID] = true })
        if ns.OnBagsUpdated then ns.OnBagsUpdated({ [bagID] = true }) end
    end
    -- IncrementalUpdate skips SetItem when the itemID is unchanged, so repaint
    -- the lock visual explicitly for the same-item case.
    ItemButton:UpdateLockForItem(bagID, slotID)
end

local function StartLockWatch(bagID, slotID)
    -- Sorting/restacking lock many slots rapidly and have their own completion
    -- handling; don't spawn watchers for those.
    local SortEngine = ns:GetModule("SortEngine")
    if SortEngine and (SortEngine:IsSorting() or SortEngine:IsRestacking()) then return end

    local key = bagID .. ":" .. slotID
    if lockWatchActive[key] then return end
    lockWatchActive[key] = true

    local ticks = 0
    local stableTicks = 0
    local startInfo = C_Container.GetContainerItemInfo(bagID, slotID)
    local lastItem = startInfo and startInfo.itemID
    local lastLocked = startInfo and startInfo.isLocked or false
    local lastLink = startInfo and startInfo.hyperlink

    C_Timer.NewTicker(0.2, function(self)
        ticks = ticks + 1
        local info = C_Container.GetContainerItemInfo(bagID, slotID)
        local item = info and info.itemID
        local locked = info and info.isLocked or false
        local link = info and info.hyperlink

        -- Treat a link change as a change too: a same-itemID/different-ilvl
        -- equip-swap keeps the itemID but changes the link.
        local changed = (item ~= lastItem) or (locked ~= lastLocked) or (link ~= lastLink)
        if changed then
            lastItem, lastLocked, lastLink = item, locked, link
            stableTicks = 0
            -- Reconcile the UI to whatever the API now reports (covers both the
            -- silent unlock and a late content swap that fired no BAG_UPDATE).
            ReconcileSlot(bagID, slotID)
        else
            stableTicks = stableTicks + 1
        end

        -- Stop once the slot has been unlocked and unchanged for ~0.6s, or after
        -- a generous timeout (slow servers can take seconds to settle a swap).
        if (not locked and stableTicks >= 3) or ticks >= 75 then
            lockWatchActive[key] = nil
            self:Cancel()
        end
    end)
end

-- GET_ITEM_INFO_RECEIVED fires once per itemID as async item data finishes
-- loading. When an item arrives, its tooltip scan (isUsable, isQuestItem,
-- hasSpecialProperties) becomes reliable; repaint any open buttons that show
-- it so the false-positive red overlay clears.
local pendingItemRefresh = {}
-- Items whose repaint this pass could not perform because they moved slots inside
-- the debounce window. Carried into the next pass exactly once: entries carried
-- over are marked RETRIED so a slot that keeps disagreeing cannot re-arm the timer
-- forever and turn this into a 0.15s poll.
local retryItemRefresh = {}
local RETRIED = "retry"
local ITEM_REFRESH_MAX = 200
local pendingItemRefreshCount = 0
local itemRefreshTimer
local ScheduleItemRefresh  -- defined below; ApplyItemInfoRefresh re-arms through it

-- One owner for "empty the pending set", so the count can never drift from the
-- table it is counting.
local function ResetPendingItemRefresh()
    wipe(pendingItemRefresh)
    pendingItemRefreshCount = 0
end

-- One owner for "add to the pending set", for the same reason. The cap bounds
-- GET_ITEM_INFO_RECEIVED bursts; uncapped callers are already bounded by the
-- buttons on screen. Returns false when the item was dropped.
local function QueueItemRefresh(itemID, uncapped)
    if pendingItemRefresh[itemID] == nil then
        if not uncapped and pendingItemRefreshCount >= ITEM_REFRESH_MAX then return false end
        pendingItemRefreshCount = pendingItemRefreshCount + 1
    end
    pendingItemRefresh[itemID] = true
    return true
end

local function ApplyItemInfoRefresh()
    itemRefreshTimer = nil
    if not (frame and frame:IsShown()) or viewingCharacter then
        ResetPendingItemRefresh()
        wipe(retryItemRefresh)
        return
    end
    -- No combat guard: this only repaints buttons that are already active, through
    -- the same ItemButton:SetItem that single view's incremental pass calls in combat
    -- already. It never acquires, so Rule 3 does not apply. Deferring it meant
    -- an item the client had never cached — a first-time boss drop, exactly the case
    -- this handler exists for — stayed a blank/placeholder slot for the whole fight.
    -- The 0.15s debounce and ITEM_REFRESH_MAX still bound the work per pass.

    local ItemScanner = ns:GetModule("ItemScanner")
    if not ItemScanner then
        ResetPendingItemRefresh()
        return
    end

    local iconSize = Database:GetSetting("iconSize")
    local hasSearch = SearchBar:HasActiveFilters(frame)
    local bags = BagScanner:GetCachedBags() or {}
    -- Repainting fixes the icon/overlay but not which section the item sits in.
    -- Now that its data has resolved it may categorize differently than it did
    -- when it was scanned with a nil name — if so the layout has to be rebuilt,
    -- otherwise it stays under the wrong header until an unrelated bag event.
    local isCategoryView = (Database:GetSetting("bagViewType") or "single") == "category"
    local CategoryManager = isCategoryView and ns:GetModule("CategoryManager") or nil
    local needsRelayout = false
    local repainted = 0
    for _, button in ipairs(itemButtons) do
        local oldData = button.itemData
        if oldData and oldData.itemID and pendingItemRefresh[oldData.itemID]
            and oldData.bagID and oldData.slot then
            local newData = ItemScanner:ScanSlot(oldData.bagID, oldData.slot)
            if not (newData and newData.itemID == oldData.itemID) then
                -- The item left this slot inside the debounce window, so its
                -- button is elsewhere and this pass can't repaint it. Keep the
                -- itemID for one more pass instead of losing it to the wipe below,
                -- or the arrival of its data is never applied anywhere. Only once:
                -- an entry that is already a retry is dropped.
                if pendingItemRefresh[oldData.itemID] ~= RETRIED then
                    retryItemRefresh[oldData.itemID] = true
                end
            else
                local bagData = bags[oldData.bagID]
                if bagData and bagData.slots then
                    bagData.slots[oldData.slot] = newData
                end
                if CategoryManager and not needsRelayout then
                    local slotKey = GetSlotKey(oldData.bagID, oldData.slot)
                    local prevCategory = cachedItemCategory[slotKey]
                    -- Soul/Quiver items are pinned to their section by bag type,
                    -- not by rules (see BuildCategorySections), so CategorizeItem
                    -- would never reproduce that value — comparing would report a
                    -- change on every arrival.
                    if prevCategory == "Soul" or prevCategory == "Quiver" then
                        prevCategory = nil
                    end
                    if prevCategory then
                        local newCategory = CategoryManager:CategorizeItem(
                            newData, oldData.bagID, oldData.slot, false)
                        if newCategory ~= prevCategory then
                            ns:Debug("BagFrame: category changed after item info at", slotKey,
                                tostring(prevCategory), "->", tostring(newCategory))
                            needsRelayout = true
                        end
                    end
                end
                ItemButton:SetItem(button, newData, iconSize, false)
                if hasSearch then
                    ItemButton:SetSearchState(button, SearchBar:ItemMatchesFilters(frame, newData))
                else
                    ItemButton:ClearSearchState(button)
                end
                repainted = repainted + 1
            end
        end
    end
    ResetPendingItemRefresh()
    -- Carry the skipped ones over exactly once. Bounded by ITEM_REFRESH_MAX, and
    -- marked RETRIED so the next pass drops rather than re-carries them.
    local carried = 0
    for itemID in pairs(retryItemRefresh) do
        if carried >= ITEM_REFRESH_MAX then break end
        pendingItemRefresh[itemID] = RETRIED
        carried = carried + 1
    end
    pendingItemRefreshCount = carried
    wipe(retryItemRefresh)
    if carried > 0 then
        ScheduleItemRefresh()
    end
    if repainted > 0 then
        ns:Debug("BagFrame: GET_ITEM_INFO_RECEIVED repainted", repainted, "buttons")
    end
    if needsRelayout then
        ScheduleCategoryRefresh()
    end
end

function ScheduleItemRefresh()
    if itemRefreshTimer then return end
    itemRefreshTimer = C_Timer.NewTimer(0.15, ApplyItemInfoRefresh)
end

Events:Register("GET_ITEM_INFO_RECEIVED", function(_, itemID, success)
    if not success or not itemID then return end
    if not (frame and frame:IsShown()) or viewingCharacter then return end
    -- This arrives in bursts at login and most of it is for items that aren't in
    -- the bags at all, so cap the set rather than let one burst size it. Anything
    -- dropped here is still picked up by the scan that a bag update or a reopen
    -- performs; the repaint is an optimisation, not the only path.
    if QueueItemRefresh(itemID) then
        ScheduleItemRefresh()
    end
end, BagFrame)

-- A skill-up, learned spell or level-up changed which items are usable, and
-- ItemScanner has dropped its tooltip cache. Nothing in the bags moved, so no
-- BAG_UPDATE will repaint: queue every shown item through the repaint above.
-- Uncapped: unlike the burst above, nothing else would pick up what the cap drops.
-- A held-hidden layout would fast-reopen with the old overlays, so drop it; a
-- layout of another character is rescanned on the way back (ViewCharacter).
Events:Register("ITEM_USABILITY_CHANGED", function()
    if not (frame and frame:IsShown()) then
        if heldHidden then dirtyWhileHidden = true end
        return
    end
    if viewingCharacter then
        usabilityStale = true
        return
    end
    for _, button in ipairs(itemButtons) do
        local itemID = button.itemData and button.itemData.itemID
        if itemID then
            QueueItemRefresh(itemID, true)
        end
    end
    ScheduleItemRefresh()
end, BagFrame)

-- Update item lock state (when picking up/putting down items)
Events:Register("ITEM_LOCK_CHANGED", function(event, bagID, slotID)
    -- Skip when viewing cached character - lock state is for current character only
    if viewingCharacter then return end
    -- Only this frame's own containers: bank slots are repainted by the bank
    -- frame's handler, so each event scans the button pool once, not twice.
    local isOwnBag = bagID and (Constants.IsPlayerBagID(bagID) or bagID == Constants.KEYRING_BAG_ID)
    if frame and frame:IsShown() and isOwnBag and slotID then
        ItemButton:UpdateLockForItem(bagID, slotID)
        -- Only watch when this is a lock (not an unlock); the unlock is what we
        -- may never be told about. No point watching while bags are closed.
        -- Only watch this frame's own containers: the watcher rescans through
        -- BagScanner, and a bank slot fed in there pollutes the bag cache (the
        -- bank frame has its own ITEM_LOCK_CHANGED handler).
        local info = C_Container.GetContainerItemInfo(bagID, slotID)
        if info and info.isLocked then
            StartLockWatch(bagID, slotID)
        end
    end

    -- A sort fires hundreds of these; the deferred drag check below would bail
    -- on IsSorting anyway, so don't allocate its timer closure for each one.
    local SortEngine = ns:GetModule("SortEngine")
    if SortEngine and (SortEngine:IsSorting() or SortEngine:IsRestacking()) then
        return
    end

    -- Detect drag start for showing the flyout drop bar (all views) and the
    -- CategoryFlyout of empty categories (category view only).
    -- Deferred by one frame to distinguish equip operations (cursor clears within
    -- the same frame) from actual user drags (cursor persists across frames).
    -- Without this, right-click equip triggers false drag detection because the
    -- WoW client briefly puts the item on the cursor during the internal swap,
    -- causing two full Refresh() calls that destroy ghost slots.
    if frame and frame:IsShown() and not viewingCharacter and not isDraggingItem then
        C_Timer.After(0, function()
            if isDraggingItem then return end
            if not frame or not frame:IsShown() then return end
            if viewingCharacter then return end
            -- Ignore lock events while the sort engine is moving items
            local SortEngine = ns:GetModule("SortEngine")
            if SortEngine and (SortEngine:IsSorting() or SortEngine:IsRestacking()) then
                return
            end
            local cursorType, cursorItemID = GetCursorInfo()
            if cursorType == "item" then
                isDraggingItem = true

                local sourceBag, sourceSlot, source = BagFrame:GetCursorBagSlot()

                local DragFlyoutBar = ns:GetModule("DragFlyoutBar")
                if DragFlyoutBar then
                    DragFlyoutBar:OnDragStart(cursorItemID, sourceBag, sourceSlot, source)
                end

                -- Empty categories are offered beside the frame; the layout itself
                -- is left untouched, so nothing moves under the cursor.
                local viewType = Database:GetSetting("bagViewType") or "single"
                if viewType == "category" and Database:GetSetting("showCategoryFlyout") then
                    local CategoryFlyout = ns:GetModule("CategoryFlyout")
                    if CategoryFlyout then
                        CategoryFlyout:Show(frame, LayoutEngine:GetEmptyDropTargetCategories(lastCategorySections))
                    end
                end

                -- Poll for cursor clear (item dropped/cancelled)
                dragCheckTicker = C_Timer.NewTicker(0.1, function()
                    if not CursorHasItem() then
                        isDraggingItem = false
                        if dragCheckTicker then
                            dragCheckTicker:Cancel()
                            dragCheckTicker = nil
                        end
                        local DragFlyoutBar = ns:GetModule("DragFlyoutBar")
                        if DragFlyoutBar then
                            DragFlyoutBar:OnDragEnd()
                        end
                        local CategoryFlyout = ns:GetModule("CategoryFlyout")
                        if CategoryFlyout then
                            CategoryFlyout:Hide()
                        end
                    end
                end)
            end
        end)
    end
end, BagFrame)

-- Clean ghost slots when entering world (leaving BG, instance, etc.)
-- This handles temporary items being removed (e.g., AV-only items when leaving AV)
Events:Register("PLAYER_ENTERING_WORLD", function()
    -- Small delay to let bag contents stabilize after zone transition
    C_Timer.After(0.5, function()
        BagFrame:Clean()
    end)
end, BagFrame)

-- Refresh when interaction windows open/close to toggle item grouping
-- Items are shown ungrouped when bank/trade/mail/merchant/auction is open
local function RefreshForInteractionWindow()
    if frame and frame:IsShown() then
        -- Defer during combat - PLAYER_REGEN_ENABLED will refresh open bags
        if InCombatLockdown() then
            RegisterCombatEndCallback()
            return
        end
        local viewType = Database:GetSetting("bagViewType") or "single"
        if viewType ~= "category" then return end
        -- The rebuild exists only to flip grouping on/off, and
        -- LayoutEngine:ShouldGroupItems() requires the setting before it looks at
        -- interaction windows at all. With the setting off the layout is identical
        -- either way, so rebuilding would buy nothing and cost two full renders per
        -- vendor session — plus every ghost slot the player accumulated while
        -- selling. Read the setting, not ShouldGroupItems(): that returns false
        -- *because* the window is open, which is exactly when we do want to rebuild.
        if not Database:GetSetting("groupIdenticalItems") then return end
        -- Force full refresh since grouping state changed
        ReleaseAllBagButtons()
        buttonsByItemKey = {}
        BagFrame:Refresh()
    end
end

-- Public entry point so external interaction modules (e.g. GuildBankFrame) route
-- through the same view-aware logic: only category view needs a re-render to
-- unstack/restack grouped items. In single view there is no grouping, so skipping
-- the refresh avoids a pointless ~80ms full bag render on every open/close.
function BagFrame:RefreshForInteraction()
    RefreshForInteractionWindow()
end

-- Trade window
Events:Register("TRADE_SHOW", RefreshForInteractionWindow, BagFrame)
Events:Register("TRADE_CLOSED", RefreshForInteractionWindow, BagFrame)

-- Mail window
Events:Register("MAIL_SHOW", RefreshForInteractionWindow, BagFrame)
Events:Register("MAIL_CLOSED", RefreshForInteractionWindow, BagFrame)

-- Merchant/Vendor window
Events:Register("MERCHANT_SHOW", RefreshForInteractionWindow, BagFrame)
Events:Register("MERCHANT_CLOSED", RefreshForInteractionWindow, BagFrame)

-- Auto-vendor items the category system classifies as "Junk".
-- Asks CategoryManager for the resolved category (which respects user
-- itemOverrides), so items the user manually moved to Junk get sold and items
-- they moved out of Junk are preserved — independent of the item's quality.
local function AutoVendorJunk()
    if not Database:GetSetting("autoVendorJunk") then return end

    local CategoryManager = ns:GetModule("CategoryManager")
    if not CategoryManager then return end

    local BagScanner = ns:GetModule("BagScanner")
    local cachedBags = BagScanner and BagScanner:GetCachedBags() or {}

    local totalPrice = 0
    local itemsSold = 0
    local EquipSets = ns:GetModule("EquipmentSets")
    local autoLockSets = Database:GetSetting("autoLockSetItems")

    -- BAG_IDS, not PLAYER_BAG_MIN..PLAYER_BAG_MAX: that range stops at 4 and so skips
    -- the Retail reagent bag (5), which lives in its own Constants.REAGENT_BAG.
    for _, bagID in ipairs(Constants.BAG_IDS) do
        local numSlots = C_Container.GetContainerNumSlots(bagID)
        for slot = 1, numSlots do
            local itemInfo = C_Container.GetContainerItemInfo(bagID, slot)
            if itemInfo and not Database:IsItemLocked(itemInfo.itemID)
                and not (autoLockSets and EquipSets and EquipSets:IsInSet(itemInfo.itemID)) then
                -- Prefer the scanner's full itemData (rich fields for rule
                -- evaluation); fall back to a minimal inline build if the
                -- cache is missing or stale for this slot. itemOverrides
                -- only need itemID, so the fallback is enough for the
                -- user-assignment path even before the scanner catches up.
                local cachedSlots = cachedBags[bagID] and cachedBags[bagID].slots
                local itemData = cachedSlots and cachedSlots[slot]
                if not itemData or itemData.itemID ~= itemInfo.itemID then
                    itemData = {
                        itemID = itemInfo.itemID,
                        quality = itemInfo.quality,
                        hyperlink = itemInfo.hyperlink,
                    }
                end

                if CategoryManager:CategorizeItem(itemData, bagID, slot, false) == "Junk" then
                    local _, _, _, _, _, _, _, _, _, _, sellPrice = GetItemInfo(itemInfo.hyperlink)
                    if sellPrice and sellPrice > 0 then
                        C_Container.UseContainerItem(bagID, slot)
                        totalPrice = totalPrice + sellPrice * itemInfo.stackCount
                        itemsSold = itemsSold + 1
                    end
                end
            end
        end
    end

    if itemsSold > 0 then
        ns:Print(string.format(L["AUTO_VENDOR_SOLD"], itemsSold, GetCoinTextureString(totalPrice)))
    end
end
Events:Register("MERCHANT_SHOW", AutoVendorJunk, "AutoVendor")

-- Auto-repair at repair-capable merchants
local function AutoRepair()
    if not Database:GetSetting("autoRepair") then return end
    if not CanMerchantRepair() then return end

    local repairCost, canRepair = GetRepairAllCost()
    if canRepair and repairCost > 0 then
        if GetMoney() >= repairCost then
            RepairAllItems()
            ns:Print(string.format(L["AUTO_REPAIR_COST"], GetCoinTextureString(repairCost)))
        else
            ns:Print(string.format(L["AUTO_REPAIR_NO_MONEY"], GetCoinTextureString(repairCost)))
        end
    end
end
Events:Register("MERCHANT_SHOW", AutoRepair, "AutoRepair")

-- Auction house
Events:Register("AUCTION_HOUSE_SHOW", RefreshForInteractionWindow, BagFrame)
Events:Register("AUCTION_HOUSE_CLOSED", RefreshForInteractionWindow, BagFrame)

-- Auto open/close bags on interaction windows.
--
--   * If the addon opened the bags for an interaction, it closes them when the
--     interaction ends.
--   * If the user already had the bags open (or opens them mid-interaction with
--     B / X), the addon leaves them alone — bagsAutoOpened is cleared by the
--     frame's OnHide hook the moment the user closes the bags.
--
-- Blizzard's stock MailFrame/MerchantFrame/etc. call OpenAllBags / CloseAllBags
-- around these events. We rely on two cooperating pieces:
--   * The "open" request from the OpenAllBags hook (BlizzardBags:Install,
--     further down) only claims bagsAutoOpened when it actually opens the
--     bags; bags the user already had open stay unclaimed.
--   * inInteraction is set by SmartAutoOpen and cleared by SmartAutoClose, so
--     Blizzard's CloseAllBags during MAIL_CLOSED defers to SmartAutoClose's
--     "did the addon open this?" check instead of hiding the bags.

local function SmartAutoOpen()
    inInteraction = true
    if not Database:GetSetting("autoOpenBags") then return end

    -- If Blizzard's MailFrame/MerchantFrame/etc. already called OpenAllBags in
    -- this same event dispatch, our override has already shown the bag and
    -- (if it was previously closed) set bagsAutoOpened. Nothing left to do.
    -- Otherwise (e.g. Blizzard's "Open Bags Automatically" option is off, or
    -- this is the bank/guild-bank path that doesn't call OpenAllBags), open
    -- the bag ourselves and claim it.
    if not frame or not frame:IsShown() then
        BagFrame:Show()
        bagsAutoOpened = true
    end
end

local function SmartAutoClose()
    if bagsAutoOpened and Database:GetSetting("autoCloseBags") then
        BagFrame:Hide()  -- OnHide hook clears bagsAutoOpened
    end
    -- Defer the inInteraction clear by one frame so the CloseAllBags / CloseBag /
    -- CloseBackpack hooks still capture it for ALL of Blizzard's interaction
    -- handlers in the current event dispatch, regardless of whether they run
    -- before or after this handler. The order between Blizzard's MerchantFrame
    -- (and MailFrame, etc.) OnEvent and our addon's eventFrame OnEvent is not
    -- guaranteed. Without this defer, when our handler wins the race,
    -- Blizzard's subsequent CloseAllBags (called from *_OnHide) would see
    -- inInteraction=false and forcibly hide the bags — breaking the
    -- "user-opened bags stay open" and "autoCloseBags=off" guarantees.
    C_Timer.After(0, function() inInteraction = false end)
end

-- Public hooks so GuildBankFrame (and any other future external interaction
-- module) can route through the same smart-open/close logic.
function BagFrame:OnAutoInteractionOpen()  SmartAutoOpen()  end
function BagFrame:OnAutoInteractionClose() SmartAutoClose() end

local function OnInteractionOpen()
    SmartAutoOpen()
    -- Keep bags at base level so the interaction frame stays on top (whether
    -- the addon or the user opened the bags).
    C_Timer.After(0, function()
        if frame and frame:IsShown() then
            frame:SetFrameLevel(Constants.FRAME_LEVELS.BASE)
            Theme:SyncBlizzardBgLevel(frame)
            if frame.container then
                frame.container:SetFrameLevel(Constants.FRAME_LEVELS.BASE + Constants.FRAME_LEVELS.CONTAINER)
                ItemButton:SyncFrameLevels(frame.container)
            end
        end
    end)
    -- Deferred refresh to unstack grouped items — interaction frame needs a frame to be fully shown
    -- so IsInteractionWindowOpen() can detect it. Routed through
    -- RefreshForInteractionWindow so one function owns "does grouping state
    -- actually change here?"; the MERCHANT_SHOW/MAIL_SHOW/... handlers registered
    -- above call the same thing, so with grouping off neither one rebuilds.
    C_Timer.After(0.05, RefreshForInteractionWindow)
end

local function OnInteractionClose()
    SmartAutoClose()
    -- Deferred refresh to re-enable grouping after interaction window fully closes
    C_Timer.After(0.05, RefreshForInteractionWindow)
end

local function OnBankOpen()
    SmartAutoOpen()
    -- Keep bags at base level and raise the bank frame above them (whether the
    -- addon or the user opened the bags).
    C_Timer.After(0, function()
        if frame and frame:IsShown() then
            frame:SetFrameLevel(Constants.FRAME_LEVELS.BASE)
            Theme:SyncBlizzardBgLevel(frame)
            if frame.container then
                frame.container:SetFrameLevel(Constants.FRAME_LEVELS.BASE + Constants.FRAME_LEVELS.CONTAINER)
                ItemButton:SyncFrameLevels(frame.container)
            end
        end
        local BankFrameModule = ns:GetModule("BankFrame")
        if BankFrameModule then
            local bankFrame = BankFrameModule:GetFrame()
            if bankFrame then
                bankFrame:SetFrameLevel(Constants.FRAME_LEVELS.RAISED)
                Theme:SyncBlizzardBgLevel(bankFrame)
                if bankFrame.container then
                    bankFrame.container:SetFrameLevel(Constants.FRAME_LEVELS.RAISED + Constants.FRAME_LEVELS.CONTAINER)
                    ItemButton:SyncFrameLevels(bankFrame.container)
                end
            end
        end
    end)
end

local function OnBankClose()
    SmartAutoClose()
end

Events:Register("TRADE_SHOW", OnInteractionOpen, "AutoOpenBags_Trade")
Events:Register("TRADE_CLOSED", OnInteractionClose, "AutoCloseBags_Trade")
Events:Register("MAIL_SHOW", OnInteractionOpen, "AutoOpenBags_Mail")
Events:Register("MAIL_CLOSED", OnInteractionClose, "AutoCloseBags_Mail")
Events:Register("MERCHANT_SHOW", OnInteractionOpen, "AutoOpenBags_Vendor")
Events:Register("MERCHANT_CLOSED", OnInteractionClose, "AutoCloseBags_Vendor")
Events:Register("AUCTION_HOUSE_SHOW", OnInteractionOpen, "AutoOpenBags_AH")
Events:Register("AUCTION_HOUSE_CLOSED", OnInteractionClose, "AutoCloseBags_AH")
-- Socketing UI — load-on-demand, so hook via SOCKET_INFO_UPDATE event
local socketFrameHooked = false
Events:Register("SOCKET_INFO_UPDATE", function()
    OnInteractionOpen()
    -- Hook OnHide for close detection (only once, after frame is created)
    if not socketFrameHooked and ItemSocketingFrame then
        socketFrameHooked = true
        ItemSocketingFrame:HookScript("OnHide", function()
            OnInteractionClose()
        end)
    end
end, "AutoOpenBags_Socket")
Events:Register("BANKFRAME_OPENED", OnBankOpen, "AutoOpenBags_Bank")
Events:Register("BANKFRAME_CLOSED", OnBankClose, "AutoCloseBags_Bank")

-- Bank window (our own bank frame showing affects grouping)
-- Small delay on open to ensure BankFrame is fully shown before checking
Events:Register("BANKFRAME_OPENED", function()
    C_Timer.After(0.05, function()
        RefreshForInteractionWindow()
        if frame then SearchBar:UpdateTransferState(frame) end
    end)
end, BagFrame)
Events:Register("BANKFRAME_CLOSED", function()
    RefreshForInteractionWindow()
    if frame then SearchBar:UpdateTransferState(frame) end
end, BagFrame)

-- Hovering one of Blizzard's own bag buttons (action-bar bag bar) highlights that bag's
-- items here, the same way our footer bag slots do. HookScript only: Blizzard's
-- tooltip and click-to-open keep running untouched, and nothing is written onto their
-- buttons. Missing frames are skipped, so the same list works on every flavor.
--
-- A bag button's GetID() is its INVENTORY slot, not the container ID. Blizzard's
-- GetBagID() converts it, but it returns garbage on the keyring button and is absent on
-- older clients, so map through ContainerIDToInventoryID against our own bag list
-- instead -- that also keeps the keyring/backpack IDs out of hardcoded literals.
local function HookBlizzardBagButtons()
    local ContainerIDToInventoryID = (C_Container and C_Container.ContainerIDToInventoryID)
        or _G.ContainerIDToInventoryID
    local bagIDByButton = {}

    local function ResolveBagID(button)
        local cached = bagIDByButton[button]
        if cached then return cached end
        local bagID
        if button == _G.KeyRingButton then
            bagID = Constants.KEYRING_BAG_ID
        elseif button == _G.MainMenuBarBackpackButton then
            bagID = Constants.BAG_IDS[1]  -- the backpack is always first
        elseif ContainerIDToInventoryID then
            local invSlot = button:GetID()
            for i = 2, #Constants.BAG_IDS do
                local id = Constants.BAG_IDS[i]
                if id ~= Constants.KEYRING_BAG_ID and ContainerIDToInventoryID(id) == invSlot then
                    bagID = id
                    break
                end
            end
        end
        bagIDByButton[button] = bagID
        return bagID
    end

    local function OnEnter(button)
        if not frame or not frame:IsShown() or viewingCharacter then return end
        local bagID = ResolveBagID(button)
        if bagID then ItemButton:HighlightBagSlots(bagID, frame.container) end
    end

    local function OnLeave()
        if not frame or not frame:IsShown() or viewingCharacter then return end
        ItemButton:ResetAllAlpha(frame.container)
    end

    local names = { "MainMenuBarBackpackButton", "CharacterReagentBag0Slot", "KeyRingButton" }
    for i = 0, 3 do names[#names + 1] = "CharacterBag" .. i .. "Slot" end
    for _, name in ipairs(names) do
        local button = _G[name]
        if button and button.HookScript then
            button:HookScript("OnEnter", OnEnter)
            button:HookScript("OnLeave", OnLeave)
        end
    end
end

Events:OnPlayerLogin(function()
    isInitialized = true
    HookBlizzardBagButtons()
    ns:Print(string.format(L["ADDON_LOADED"], ns.version))

    -- Pre-create the bag frame and pre-warm item button pool
    -- This must happen before combat to avoid taint issues when opening bags during combat
    -- (ContainerFrameItemButtonTemplate is a secure template that cannot be created during combat)
    if not frame then
        frame = CreateBagFrame()
        RestoreFramePosition()
    end
    ItemButton:PreWarm(frame.container, 200)
    EnsureCombatPool()  -- tops up past 200 when the bags hold more slots than that

    -- After login settles, grow the button pool in the background to cover a large
    -- bank's All-Tabs view (bags ~190 + bank ~550). Secure-frame creation is the bulk
    -- of the first big open's freeze; doing it across idle frames here makes the first
    -- bank open cheap. Aborts itself if a frame opens first; pauses during combat.
    C_Timer.After(3, function()
        if frame then ItemButton:BackgroundGrowPool(frame.container, 750) end
    end)

    -- Follow Blizzard's bag functions (ToggleAllBags, OpenAllBags, CloseAllBags
    -- and the rest). They are hooked, never replaced: a replaced global taints
    -- Blizzard's own callers (see UI/BlizzardBags.lua).
    --
    -- "open" (OpenAllBags / OpenBag / OpenBackpack):
    --   Gated by autoOpenBags so Blizzard's MailFrame/MerchantFrame calls
    --   respect the user's auto-open setting; macros calling these still work.
    --
    --   If the bags are already shown, do nothing. Blizzard's MailFrame calls
    --   OpenAllBags on every MAIL_INBOX_UPDATE (and similar refresh events)
    --   during a mail session. Calling frame:Show() on an already-shown frame
    --   can trigger a spurious OnHide → OnShow cycle on Classic Anniversary,
    --   which our OnHide hook interprets as the user closing bags — clearing
    --   bagsAutoOpened and breaking the smart-close path at MAIL_CLOSED.
    --
    --   If this call opens the bags, it is the addon-driven open for this
    --   interaction: mark bagsAutoOpened so SmartAutoClose closes them later.
    --
    -- "close" (CloseAllBags / CloseBag / CloseBackpack):
    --   During an interaction, Blizzard's *_OnHide handler calls CloseAllBags as
    --   part of its close path. Treat it as the interaction-close signal and
    --   apply the smart close ("did the addon open them?") instead of hiding.
    --   inInteraction is captured when CloseAllBags is called, before
    --   SmartAutoClose clears it. In Classic Anniversary MAIL_CLOSED is not
    --   dispatched to addon event frames (or fires too late), so this call is
    --   the only reliable close signal for mail. Outside an interaction
    --   (macros, Escape) the bags close normally.
    BlizzardBags:Install(function(request, duringInteraction)
        if request == "toggle" then
            BagFrame:Toggle()
        elseif request == "open" then
            if not Database:GetSetting("autoOpenBags") then return end
            if frame and frame:IsShown() then return end
            BagFrame:Show()
            bagsAutoOpened = true
        elseif duringInteraction then
            SmartAutoClose()
        else
            BagFrame:Hide()
        end
    end, function() return inInteraction end)
end, BagFrame)
