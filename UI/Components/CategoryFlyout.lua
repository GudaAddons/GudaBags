local addonName, ns = ...

-- CategoryFlyout: while an item is dragged in category view, lists the empty
-- categories in columns beside the bag frame so the item can be assigned to one.
-- Lives outside the bag layout on purpose: the old in-layout drop targets pushed
-- the whole layout upward mid-drag, so quick drags missed their slot.
--
-- The bag frame drives it (drag detection in UI/BagFrame.lua): Show() on drag
-- start with the list from LayoutEngine:GetEmptyDropTargetCategories(), Hide() on
-- drag end. Rows are plain (non-secure) buttons created on first use out of
-- combat and reused after that; the bar never shows in combat.

local CategoryFlyout = {}
ns:RegisterModule("CategoryFlyout", CategoryFlyout)

-------------------------------------------------
-- Layout
-------------------------------------------------

local ROW_HEIGHT = 34
local ROW_SPACING = 3
local ICON_SIZE = 28
local ICON_HOVER_SIZE = 31     -- icon grows a little under the cursor
local COL_WIDTH = 180
local COL_SPACING = 6
local PADDING = 6
local FRAME_GAP = 2
-- Compact style: icon-only square tiles, the name lives in the tooltip
local COMPACT_SIZE = 40
local DEFAULT_ICON = "Interface\\AddOns\\GudaBags\\Assets\\plus.png"
local WHITE = "Interface\\Buttons\\WHITE8x8"

-- Gold accent shared by the border, the hover stripe and the hovered name.
local ACCENT_R, ACCENT_G, ACCENT_B = 1.0, 0.82, 0.2
-- Idle rows are dimmed (gray name, desaturated faded icon) so the row under
-- the dragged item stands out when it lights up in color.
local TEXT_R, TEXT_G, TEXT_B = 0.55, 0.55, 0.55
local IDLE_ICON_ALPHA = 0.55

local FADE_DURATION = 0.15
local ROW_STAGGER = 0.02       -- per-row fade delay, capped by ROW_STAGGER_MAX
local ROW_STAGGER_MAX = 0.2

-------------------------------------------------
-- State
-------------------------------------------------

local bar = nil
local rows = {}

local function HandleDrop(row)
    if not row.categoryId then return end
    local infoType, itemID = GetCursorInfo()
    if infoType ~= "item" or not itemID then return end
    ClearCursor()
    local CategoryManager = ns:GetModule("CategoryManager")
    if CategoryManager then
        CategoryManager:AssignItemToCategory(itemID, row.categoryId)
    end
    CategoryFlyout:Hide()
end

local function CreateBar()
    if bar then return bar end
    bar = CreateFrame("Frame", "GudaBagsCategoryFlyout", UIParent, "BackdropTemplate")
    bar:SetFrameStrata("FULLSCREEN_DIALOG")
    bar:SetFrameLevel(500)
    bar:SetBackdrop({
        bgFile = "Interface\\Buttons\\WHITE8x8",
        edgeFile = "Interface\\Buttons\\WHITE8x8",
        edgeSize = 1,
    })
    bar:SetBackdropColor(0.04, 0.04, 0.05, 0.95)
    bar:SetBackdropBorderColor(ACCENT_R, ACCENT_G, ACCENT_B, 0.55)

    -- Soft sheen across the top half
    local sheen = bar:CreateTexture(nil, "BORDER")
    sheen:SetTexture(WHITE)
    sheen:SetPoint("TOPLEFT", bar, "TOPLEFT", 1, -1)
    sheen:SetPoint("TOPRIGHT", bar, "TOPRIGHT", -1, -1)
    sheen:SetPoint("BOTTOM", bar, "CENTER")
    sheen:SetGradient("VERTICAL", CreateColor(1, 1, 1, 0), CreateColor(1, 1, 1, 0.05))

    -- Fade in on every Show (built once; plays only while the bar is shown)
    local fade = bar:CreateAnimationGroup()
    local alpha = fade:CreateAnimation("Alpha")
    alpha:SetFromAlpha(0)
    alpha:SetToAlpha(1)
    alpha:SetDuration(FADE_DURATION)
    alpha:SetSmoothing("OUT")
    bar.fade = fade

    bar:Hide()
    return bar
end

-- Hover look: gold stripe + tint, gold name, slightly larger icon.
local function SetRowHover(row, hovered)
    if hovered then
        row.accent:Show()
        row.hover:Show()
        row.text:SetTextColor(ACCENT_R, ACCENT_G, ACCENT_B)
        row.icon:SetSize(ICON_HOVER_SIZE, ICON_HOVER_SIZE)
        row.icon:SetDesaturated(false)
        row.icon:SetAlpha(1)
        row.iconBorder:SetVertexColor(ACCENT_R, ACCENT_G, ACCENT_B, 0.9)
    else
        row.accent:Hide()
        row.hover:Hide()
        row.text:SetTextColor(TEXT_R, TEXT_G, TEXT_B)
        row.icon:SetSize(ICON_SIZE, ICON_SIZE)
        row.icon:SetDesaturated(true)
        row.icon:SetAlpha(IDLE_ICON_ALPHA)
        row.iconBorder:SetVertexColor(0, 0, 0, 0.9)
    end
end

local function CreateRow(index)
    local row = CreateFrame("Button", nil, bar)
    row:SetSize(COL_WIDTH, ROW_HEIGHT)

    -- Background: fades out toward the right
    local bg = row:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints()
    bg:SetTexture(WHITE)
    bg:SetGradient("HORIZONTAL", CreateColor(1, 1, 1, 0.05), CreateColor(1, 1, 1, 0.01))

    -- Hover tint (gold, fading right) and left accent stripe
    local hover = row:CreateTexture(nil, "BACKGROUND", nil, 1)
    hover:SetAllPoints()
    hover:SetTexture(WHITE)
    hover:SetGradient("HORIZONTAL",
        CreateColor(ACCENT_R, ACCENT_G, ACCENT_B, 0.35), CreateColor(ACCENT_R, ACCENT_G, ACCENT_B, 0.04))
    hover:Hide()
    row.hover = hover

    local accent = row:CreateTexture(nil, "BORDER")
    accent:SetTexture(WHITE)
    accent:SetVertexColor(ACCENT_R, ACCENT_G, ACCENT_B, 1)
    accent:SetPoint("TOPLEFT", row, "TOPLEFT", 0, 0)
    accent:SetPoint("BOTTOMLEFT", row, "BOTTOMLEFT", 0, 0)
    accent:SetWidth(2)
    accent:Hide()
    row.accent = accent

    -- Framed icon: a 1px border behind a trimmed icon
    local iconHolder = CreateFrame("Frame", nil, row)
    iconHolder:SetSize(ICON_HOVER_SIZE + 2, ICON_HOVER_SIZE + 2)
    iconHolder:SetPoint("LEFT", row, "LEFT", 5, 0)
    row.iconHolder = iconHolder

    local iconBorder = row:CreateTexture(nil, "BORDER", nil, 1)
    iconBorder:SetTexture(WHITE)
    row.iconBorder = iconBorder

    local icon = row:CreateTexture(nil, "ARTWORK")
    icon:SetPoint("CENTER", iconHolder, "CENTER")
    icon:SetTexCoord(0.07, 0.93, 0.07, 0.93)
    row.icon = icon
    iconBorder:SetPoint("TOPLEFT", icon, "TOPLEFT", -1, 1)
    iconBorder:SetPoint("BOTTOMRIGHT", icon, "BOTTOMRIGHT", 1, -1)

    local text = row:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    local Font = ns:GetModule("Font")
    if Font then Font:Override(text) end
    text:SetPoint("LEFT", iconHolder, "RIGHT", 6, 0)
    text:SetPoint("RIGHT", row, "RIGHT", -6, 0)
    text:SetJustifyH("LEFT")
    text:SetWordWrap(false)  -- long names are cut off with "..."
    row.text = text

    -- Per-row fade, staggered in Show() so the list cascades in
    local fade = row:CreateAnimationGroup()
    local alpha = fade:CreateAnimation("Alpha")
    alpha:SetFromAlpha(0)
    alpha:SetToAlpha(1)
    alpha:SetDuration(FADE_DURATION)
    alpha:SetSmoothing("OUT")
    fade:SetToFinalAlpha(true)
    row.fade, row.fadeAlpha = fade, alpha

    SetRowHover(row, false)

    row:EnableMouse(true)
    row:RegisterForDrag("LeftButton")
    row:SetScript("OnMouseDown", function(self, mouseButton)
        if mouseButton == "LeftButton" then HandleDrop(self) end
    end)
    row:SetScript("OnReceiveDrag", HandleDrop)
    row:SetScript("OnEnter", function(self)
        SetRowHover(self, true)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:SetText(self.categoryName or "", 1, 1, 1)
        GameTooltip:AddLine(ns.L["DROP_HERE_TO_ASSIGN"], 0.7, 0.7, 0.7)
        GameTooltip:Show()
    end)
    row:SetScript("OnLeave", function(self)
        SetRowHover(self, false)
        GameTooltip:Hide()
    end)

    rows[index] = row
    return row
end

-------------------------------------------------
-- Public API
-------------------------------------------------

-- Style one row for the full (icon + name) or compact (icon tile) look.
local function ApplyRowStyle(row, compact, cellW, cellH)
    row:SetSize(cellW, cellH)
    row.iconHolder:ClearAllPoints()
    if compact then
        row.iconHolder:SetPoint("CENTER", row, "CENTER", 0, 0)
        row.text:Hide()
    else
        row.iconHolder:SetPoint("LEFT", row, "LEFT", 5, 0)
        row.text:Show()
    end
end

-- Position setting -> side of the bag ("left"/"right"/"top"/"bottom") and the
-- edge the panel lines up with along that side.
local POSITIONS = {
    left_top     = { side = "left",   align = "top" },
    left_bottom  = { side = "left",   align = "bottom" },
    right_top    = { side = "right",  align = "top" },
    right_bottom = { side = "right",  align = "bottom" },
    top_left     = { side = "top",    align = "left" },
    top_right    = { side = "top",    align = "right" },
    bottom_left  = { side = "bottom", align = "left" },
    bottom_right = { side = "bottom", align = "right" },
}
local OPPOSITE = { left = "right", right = "left", top = "bottom", bottom = "top" }

-- targets: list of { categoryId, name, icon } (LayoutEngine:GetEmptyDropTargetCategories)
function CategoryFlyout:Show(bagFrame, targets)
    if InCombatLockdown() then return end
    if not bagFrame or not targets or #targets == 0 then
        self:Hide()
        return
    end

    local Database = ns:GetModule("Database")
    local compact = Database and Database:GetSetting("categoryFlyoutCompact") and true or false
    local position = Database and Database:GetSetting("categoryFlyoutPosition") or "auto"

    CreateBar()
    local animate = not bar:IsShown()  -- fade in only on open, not on re-show mid-drag

    -- Match the bag frame's effective scale so its size is in our units.
    local bagScale = bagFrame:GetEffectiveScale()
    bar:SetScale(bagScale / UIParent:GetEffectiveScale())

    local cellW = compact and COMPACT_SIZE or COL_WIDTH
    local cellH = compact and COMPACT_SIZE or ROW_HEIGHT
    local gapX = compact and ROW_SPACING or COL_SPACING
    local gapY = ROW_SPACING

    -- Free space around the bag, in bag units
    local screenW = UIParent:GetRight() * UIParent:GetEffectiveScale() / bagScale
    local screenH = UIParent:GetTop() * UIParent:GetEffectiveScale() / bagScale
    local space = {
        left = bagFrame:GetLeft() or 0,
        right = screenW - (bagFrame:GetRight() or 0),
        bottom = bagFrame:GetBottom() or 0,
        top = screenH - (bagFrame:GetTop() or 0),
    }

    -- Above the bag, stack over the drag actions bar when it is showing.
    local topOffset = 0
    local DragFlyoutBar = ns:GetModule("DragFlyoutBar")
    local dragBar = DragFlyoutBar and DragFlyoutBar:GetShownBar()
    if dragBar then
        topOffset = dragBar:GetHeight() * dragBar:GetEffectiveScale() / bagScale + FRAME_GAP
    end
    space.top = space.top - topOffset

    local count = #targets

    -- Grid for a side: left/right stack columns as tall as the bag, top/bottom
    -- run rows as wide as the bag. Returns cols, rows, width, height.
    local function Measure(side)
        local vertical = side == "left" or side == "right"
        local usable = (vertical and bagFrame:GetHeight() or bagFrame:GetWidth()) - PADDING * 2
        local cell = vertical and (cellH + gapY) or (cellW + gapX)
        local maxPerLine = math.max(1, math.floor((usable + (vertical and gapY or gapX)) / cell))
        local lines = math.ceil(count / maxPerLine)
        local perLine = math.ceil(count / lines)  -- balance across lines
        local cols, nrows
        if vertical then cols, nrows = lines, perLine else cols, nrows = perLine, lines end
        local width = PADDING * 2 + cols * cellW + (cols - 1) * gapX
        local height = PADDING * 2 + nrows * cellH + (nrows - 1) * gapY
        return cols, nrows, width, height
    end

    local function Fits(side, width, height)
        local need = (side == "left" or side == "right") and width or height
        return space[side] >= need + FRAME_GAP
    end

    local side, align
    local fixed = POSITIONS[position]
    if fixed then
        side, align = fixed.side, fixed.align
        local _, _, w, h = Measure(side)
        if not Fits(side, w, h) then
            local other = OPPOSITE[side]
            local _, _, ow, oh = Measure(other)
            if Fits(other, ow, oh) then side = other end
        end
    else
        -- Auto: left of the bag unless there is no room there and more on the right.
        local _, _, w = Measure("left")
        side = (space.left >= w + FRAME_GAP or space.left >= space.right) and "left" or "right"
        align = "top"
    end

    local cols, nrows, width, height = Measure(side)
    bar:SetSize(width, height)
    local vertical = side == "left" or side == "right"

    for i, target in ipairs(targets) do
        local row = rows[i] or CreateRow(i)
        ApplyRowStyle(row, compact, cellW, cellH)
        -- line 0 is the column/row nearest the bag; pos runs along the bag edge
        local line, pos
        if vertical then
            line, pos = math.floor((i - 1) / nrows), (i - 1) % nrows
        else
            line, pos = math.floor((i - 1) / cols), (i - 1) % cols
        end
        local colIdx, rowIdx
        if vertical then
            colIdx = (side == "left") and (cols - 1 - line) or line
            rowIdx = pos
        else
            colIdx = pos
            rowIdx = (side == "top") and (nrows - 1 - line) or line
        end
        row:ClearAllPoints()
        row:SetPoint("TOPLEFT", bar, "TOPLEFT",
            PADDING + colIdx * (cellW + gapX),
            -(PADDING + rowIdx * (cellH + gapY)))
        row.categoryId = target.categoryId
        row.categoryName = target.name
        row.icon:SetTexture(target.icon or DEFAULT_ICON)
        row.text:SetText(target.name)
        SetRowHover(row, false)  -- a row hidden while hovered never got OnLeave
        row:Show()
        row.fade:Stop()
        if animate then
            row.fadeAlpha:SetStartDelay(math.min((i - 1) * ROW_STAGGER, ROW_STAGGER_MAX))
            row:SetAlpha(0)
            row.fade:Play()
        else
            row:SetAlpha(1)
        end
    end
    for i = count + 1, #rows do
        rows[i].categoryId = nil
        rows[i]:Hide()
    end

    bar:ClearAllPoints()
    if side == "left" then
        local edge = align == "bottom" and "BOTTOM" or "TOP"
        bar:SetPoint(edge .. "RIGHT", bagFrame, edge .. "LEFT", -FRAME_GAP, 0)
    elseif side == "right" then
        local edge = align == "bottom" and "BOTTOM" or "TOP"
        bar:SetPoint(edge .. "LEFT", bagFrame, edge .. "RIGHT", FRAME_GAP, 0)
    elseif side == "top" then
        local edge = align == "right" and "RIGHT" or "LEFT"
        bar:SetPoint("BOTTOM" .. edge, bagFrame, "TOP" .. edge, 0, FRAME_GAP + topOffset)
    else
        local edge = align == "right" and "RIGHT" or "LEFT"
        bar:SetPoint("TOP" .. edge, bagFrame, "BOTTOM" .. edge, 0, -FRAME_GAP)
    end
    bar:Show()
    if animate then
        bar.fade:Stop()
        bar.fade:Play()
    end
end

function CategoryFlyout:Hide()
    if bar and bar:IsShown() then
        bar:Hide()
        GameTooltip:Hide()
    end
end

function CategoryFlyout:IsShown()
    return bar and bar:IsShown()
end

-------------------------------------------------
-- Combat hide (matches DragFlyoutBar)
-------------------------------------------------

local Events = ns:GetModule("Events")
Events:Register("PLAYER_REGEN_DISABLED", function()
    CategoryFlyout:Hide()
end, CategoryFlyout)
