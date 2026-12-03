-- Harness: following Blizzard's bag functions (UI/BlizzardBags.lua). They are
-- hooked, never replaced, and they call each other, so only the outermost
-- call may reach the bag frame -- once, on the next frame.

local Stubs = dofile(os.getenv("GUDABAGS_PATH") .. "/tests/stubs.lua")
local ns, LoadFile = Stubs.NewAddon()
local T = Stubs.NewChecker()

-- Frames ------------------------------------------------------------------
local eventFrames = {}
local function NewFrame()
    local f = {shown = true, parent = nil, protected = false, scripts = {}, events = {}}
    function f:Hide() self.shown = false end
    function f:Show() self.shown = true end
    function f:IsShown() return self.shown end
    function f:SetParent(p) self.parent = p end
    function f:IsProtected() return self.protected end
    function f:RegisterEvent(e) self.events[e] = true; eventFrames[#eventFrames + 1] = self end
    function f:SetScript(k, fn) self.scripts[k] = fn end
    return f
end
CreateFrame = function() return NewFrame() end

local combat = false
InCombatLockdown = function() return combat end
local function FireEvent(e)
    for _, f in ipairs(eventFrames) do
        if f.events[e] and f.scripts.OnEvent then f.scripts.OnEvent(f, e) end
    end
end

local queue = {}
C_Timer = {After = function(_, fn) queue[#queue + 1] = fn end}
local function NextFrame()
    local q = queue
    queue = {}
    for _, fn in ipairs(q) do fn() end
end

-- hooksecurefunc: the original runs first, then the hook; nested calls go
-- through the global name, so inner hooks fire before outer ones (as in WoW)
hooksecurefunc = function(name, hook)
    local original = _G[name]
    _G[name] = function(...)
        local r = original(...)
        hook(...)
        return r
    end
end

-- Blizzard's bag functions, shaped like WoW Forever's (individual bags) --
ContainerFrame1 = NewFrame(); ContainerFrame1:Hide()  -- backpack
ContainerFrame2 = NewFrame(); ContainerFrame2:Hide()
ContainerFrameCombinedBags = NewFrame(); ContainerFrameCombinedBags:Hide()
local calls = {}
local function Log(name) calls[#calls + 1] = name end

function OpenBag(id) Log("OpenBag"); (id == 0 and ContainerFrame1 or ContainerFrame2):Show() end
function CloseBag(id) Log("CloseBag"); local f = id == 0 and ContainerFrame1 or ContainerFrame2; local was = f:IsShown(); f:Hide(); return was end
function CloseBackpack() Log("CloseBackpack"); return CloseBag(0) end
function CloseAllBags() Log("CloseAllBags"); local a = CloseBackpack(); local b = CloseBag(1); return a or b end
function ToggleBag(id) Log("ToggleBag"); if (id == 0 and ContainerFrame1 or ContainerFrame2):IsShown() then CloseAllBags() else OpenBag(id) end end
function ToggleBackpack() Log("ToggleBackpack"); if ContainerFrame1:IsShown() then CloseAllBags() else ToggleBag(0) end end
function OpenBackpack() Log("OpenBackpack"); if not ContainerFrame1:IsShown() then ToggleBackpack() end end
function OpenAllBags() Log("OpenAllBags"); OpenBackpack(); OpenBag(1) end
function ToggleAllBags()
    Log("ToggleAllBags")
    if ContainerFrame1:IsShown() then CloseBackpack(); CloseBag(1) else OpenBackpack(); OpenBag(1) end
end
local originals = {}
for _, name in ipairs({"ToggleAllBags", "ToggleBackpack", "ToggleBag", "OpenAllBags", "OpenBackpack",
                       "OpenBag", "CloseAllBags", "CloseBackpack", "CloseBag"}) do
    originals[name] = _G[name]
end

-- Install -----------------------------------------------------------------
LoadFile("UI/BlizzardBags.lua")
local BlizzardBags = ns:GetModule("BlizzardBags")

local requests, interaction = {}, false
BlizzardBags:Install(function(request, context)
    requests[#requests + 1] = {request = request, context = context}
end, function() return interaction end)

local function Run(fn)
    requests = {}
    fn()
    local before = #requests
    NextFrame()
    return before, requests
end

print("Blizzard's functions are wrapped by hooks, not swapped for add-on code:")
for name, original in pairs(originals) do
    T.check(name .. " hooked", _G[name] ~= original)
end
T.check("Blizzard bag windows moved under a hidden parent",
    ContainerFrame1.parent ~= nil and ContainerFrame1.parent:IsShown() == false
    and ContainerFrameCombinedBags.parent == ContainerFrame1.parent)

print("")
print("Nested calls reach the bag frame once, as the outermost request:")
local before, got = Run(function() ToggleAllBags() end)
T.check("nothing happens until the next frame", before == 0)
T.check("ToggleAllBags (opens every bag inside) -> one toggle", #got == 1 and got[1].request == "toggle")
T.check("Blizzard's windows closed again afterwards", not ContainerFrame1:IsShown() and not ContainerFrame2:IsShown())

_, got = Run(function() OpenAllBags() end)
T.check("OpenAllBags (OpenBackpack -> ToggleBackpack inside) -> one open", #got == 1 and got[1].request == "open")

ContainerFrame1:Show()  -- Blizzard thinks the backpack is open
_, got = Run(function() ToggleBackpack() end)
T.check("ToggleBackpack (CloseAllBags inside) -> one toggle", #got == 1 and got[1].request == "toggle")

_, got = Run(function() CloseAllBags() end)
T.check("CloseAllBags (CloseBackpack, CloseBag inside) -> one close", #got == 1 and got[1].request == "close")

print("")
print("Interaction context is captured when Blizzard calls, not a frame later:")
interaction = true
requests = {}
CloseAllBags()
interaction = false  -- SmartAutoClose clears it before the deferred request runs
NextFrame()
T.check("close carries the interaction flag", #requests == 1 and requests[1].context == true)
_, got = Run(function() CloseAllBags() end)
T.check("outside an interaction it doesn't", #got == 1 and got[1].context == false)

print("")
print("Protected Blizzard windows are left alone in combat:")
ContainerFrame2.protected = true
combat = true
_, got = Run(function() OpenBag(1) end)
T.check("request still delivered", #got == 1 and got[1].request == "open")
T.check("protected window not hidden in combat", ContainerFrame2:IsShown())
combat = false
FireEvent("PLAYER_REGEN_ENABLED")
T.check("hidden once combat ends", not ContainerFrame2:IsShown())

print("")
print("The bag frame never assigns Blizzard's bag globals:")
local fh = io.open(os.getenv("GUDABAGS_PATH") .. "/UI/BagFrame.lua", "rb")
local src = fh:read("*a")
fh:close()
local assigned = {}
for name in pairs(originals) do
    if src:find("\n%s*" .. name .. "%s*=[^=]") or src:find("_G%." .. name .. "%s*=[^=]") then
        assigned[#assigned + 1] = name
    end
end
T.check("no assignments (" .. table.concat(assigned, ", ") .. ")", #assigned == 0)

T.finish("Blizzard's bag functions are followed, never replaced")
