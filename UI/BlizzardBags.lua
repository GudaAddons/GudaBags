local addonName, ns = ...

-------------------------------------------------
-- Blizzard bag functions
-- GudaBags follows ToggleAllBags / OpenAllBags / CloseAllBags and the rest of
-- the family with hooksecurefunc and never replaces them. A replaced global
-- taints every Blizzard caller: Escape and full-screen panels run
-- CloseAllWindows, which calls CloseAllBags and then keeps managing UI panels,
-- so closing Edit Mode later ran tainted and the party frames errored on
-- secret health values (WoW Forever).
--
-- Blizzard's functions call each other (ToggleAllBags opens or closes every
-- bag, OpenBackpack can toggle, ToggleBackpack can close all), and a hook runs
-- after its function returns, so the outermost call's hook fires last. Each
-- hook only records its request; on the next frame the last request is handed
-- to the bag frame, with the context captured when it was made.
--
-- Blizzard's own bag windows still open, inside a hidden parent so they never
-- show, and are closed again after every request so CloseAllBags keeps
-- reporting that nothing was open.
-------------------------------------------------
local BlizzardBags = {}
ns:RegisterModule("BlizzardBags", BlizzardBags)

local REQUESTS = {
    ToggleAllBags = "toggle", ToggleBackpack = "toggle", ToggleBag = "toggle",
    OpenAllBags = "open", OpenBackpack = "open", OpenBag = "open",
    CloseAllBags = "close", CloseBackpack = "close", CloseBag = "close",
}
BlizzardBags.REQUESTS = REQUESTS

local hiddenParent = CreateFrame("Frame")
hiddenParent:Hide()

local handler, capture
local pending, pendingContext, scheduled = nil, nil, false
local adopted = {}  -- Blizzard container frames moved under hiddenParent

local function BlizzardContainers()
    local list = {}
    for i = 1, 20 do
        local f = _G["ContainerFrame" .. i]
        if f then list[#list + 1] = f end
    end
    if ContainerFrameCombinedBags then list[#list + 1] = ContainerFrameCombinedBags end
    return list
end

-- Protected frames can't be reparented or hidden by add-on code in combat
local function Blocked(f)
    return InCombatLockdown() and f.IsProtected and f:IsProtected()
end

local function Adopt()
    for _, f in ipairs(BlizzardContainers()) do
        if not adopted[f] and not Blocked(f) then
            f:SetParent(hiddenParent)
            adopted[f] = true
        end
    end
end

-- Hidden under an invisible parent, so no OnHide script or sound runs
local function CloseBlizzardContainers()
    for f in pairs(adopted) do
        if f:IsShown() and not Blocked(f) then f:Hide() end
    end
end

local function Flush()
    scheduled = false
    local request, context = pending, pendingContext
    pending, pendingContext = nil, nil
    CloseBlizzardContainers()
    if request and handler then handler(request, context) end
end

local function Record(request)
    pending = request
    pendingContext = capture and capture(request)
    if not scheduled then
        scheduled = true
        C_Timer.After(0, Flush)
    end
end

-- onRequest(request, context): request is "toggle", "open" or "close".
-- captureContext(request) runs when the Blizzard function is called.
function BlizzardBags:Install(onRequest, captureContext)
    if handler then return end
    handler, capture = onRequest, captureContext
    for name, request in pairs(REQUESTS) do
        if type(_G[name]) == "function" then
            hooksecurefunc(name, function() Record(request) end)
        end
    end
    Adopt()
    local events = CreateFrame("Frame")
    events:RegisterEvent("PLAYER_REGEN_ENABLED")
    events:SetScript("OnEvent", function()
        Adopt()
        CloseBlizzardContainers()
    end)
end
