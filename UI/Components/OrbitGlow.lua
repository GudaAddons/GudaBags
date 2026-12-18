local addonName, ns = ...

-- "Shooting star" orbit glow: a static sunny-gold border plus N bright streaks
-- racing around the perimeter, each followed by dimmer trailing echoes.
-- Shared by the search-match highlight on item buttons (ItemButton's
-- EnsureSearchGlow) and the drag flyout targets (DragFlyoutBar) so the two
-- always look identical. Pure Lua, no Blizzard overlay textures, so it is
-- portable across all expansions.
local OrbitGlow = {}
ns:RegisterModule("OrbitGlow", OrbitGlow)

local math_max = math.max

local STREAK_COUNT     = 4       -- bright streaks evenly spaced around the loop
local STREAK_PERIOD    = 3.2     -- seconds per full lap
local STREAK_SIZE      = 4       -- px (primary)
local TRAIL_PER_STREAK = 2       -- dim echoes behind each bright streak
local TRAIL_PHASE_STEP = 0.035   -- phase spacing between echoes
local ORBIT_INSET      = 7       -- px inset of orbit path from glow frame edge
                                 --   (glow frame is +3 outside the parent, so with
                                 --   inset 7 the streaks ride ~4px inside the icon)
local ROUND_MASK       = "Interface\\CharacterFrame\\TempPortraitAlphaMask"
local WHITE_TEXTURE    = "Interface\\Buttons\\WHITE8x8"

-- Advance streaks along the perimeter based on frame delta. Installed as the
-- glow frame's own OnUpdate, so it only runs while the glow is visible: hiding
-- the glow (or its parent) is what stops the animation. Orbit path is inset
-- from the glow frame so the streaks ride inside the icon edge.
local function UpdateOrbitStreaks(glow, elapsed)
    glow.orbitPhase = ((glow.orbitPhase or 0) + elapsed / STREAK_PERIOD) % 1
    local fw, fh = glow:GetSize()
    local w, h = fw - 2 * ORBIT_INSET, fh - 2 * ORBIT_INSET
    if w <= 0 or h <= 0 then return end
    local perim = 2 * (w + h)
    local phase = glow.orbitPhase
    for _, streak in ipairs(glow.streaks) do
        local p = (phase + streak.phaseOffset) % 1
        local d = p * perim
        local x, y
        if d < w then
            x, y = d, 0
        elseif d < w + h then
            x, y = w, -(d - w)
        elseif d < 2 * w + h then
            x, y = w - (d - w - h), -h
        else
            x, y = 0, -(perim - d)
        end
        streak:SetPoint("CENTER", glow, "TOPLEFT", ORBIT_INSET + x, -ORBIT_INSET + y)
    end
end

-- Every lap restarts from the top-left when the glow reappears.
local function ResetPhase(glow)
    glow.orbitPhase = 0
end

---Build an orbit glow around `parent`. The glow is returned SHOWN (a new frame's
---default); a caller that wants it dormant until needed must Hide() it.
---@param parent Frame The button the glow wraps (extends 3px outside it)
---@param frameLevel number Absolute frame level for the glow; callers differ, so
---       each computes it from its own parent rather than this module guessing
---@return Frame glow
function OrbitGlow:Create(parent, frameLevel)
    local glow = CreateFrame("Frame", nil, parent, "BackdropTemplate")
    glow:SetPoint("TOPLEFT", parent, "TOPLEFT", -3, 3)
    glow:SetPoint("BOTTOMRIGHT", parent, "BOTTOMRIGHT", 3, -3)
    glow:SetFrameLevel(frameLevel)

    -- Static sunny-gold border
    glow:SetBackdrop({
        edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
        edgeSize = 10,
        insets = { left = 3, right = 3, top = 3, bottom = 3 },
    })
    glow:SetBackdropBorderColor(1.0, 0.85, 0.2, 0.95)

    -- Bright streaks + dimmer trailing echoes. Echoes are positioned behind
    -- each bright streak by multiples of TRAIL_PHASE_STEP (smaller phase =
    -- further back along the travel direction).
    glow.streaks = {}
    for i = 1, STREAK_COUNT do
        local basePhase = (i - 1) / STREAK_COUNT

        -- Primary bright streak (round via circular alpha mask)
        local primary = glow:CreateTexture(nil, "OVERLAY")
        primary:SetSize(STREAK_SIZE, STREAK_SIZE)
        primary:SetTexture(WHITE_TEXTURE)
        if primary.SetMask then primary:SetMask(ROUND_MASK) end
        primary:SetVertexColor(1.0, 0.95, 0.45, 1.0)
        primary:SetBlendMode("ADD")
        primary:SetPoint("CENTER", glow, "TOPLEFT", 0, 0)
        primary.phaseOffset = basePhase
        glow.streaks[#glow.streaks + 1] = primary

        -- Trailing echoes (dimmer, smaller, also rounded)
        for t = 1, TRAIL_PER_STREAK do
            local trail = glow:CreateTexture(nil, "OVERLAY")
            local size = math_max(2, STREAK_SIZE - t)  -- 3, 2, 2...
            trail:SetSize(size, size)
            trail:SetTexture(WHITE_TEXTURE)
            if trail.SetMask then trail:SetMask(ROUND_MASK) end
            trail:SetVertexColor(1.0, 0.85, 0.2, 1.0)
            trail:SetBlendMode("ADD")
            trail:SetAlpha(0.65 - t * 0.18)       -- 0.47, 0.29, 0.11
            trail:SetPoint("CENTER", glow, "TOPLEFT", 0, 0)
            trail.phaseOffset = (basePhase - t * TRAIL_PHASE_STEP) % 1
            glow.streaks[#glow.streaks + 1] = trail
        end
    end

    glow:SetScript("OnUpdate", UpdateOrbitStreaks)
    glow:SetScript("OnShow", ResetPhase)
    return glow
end

return OrbitGlow
