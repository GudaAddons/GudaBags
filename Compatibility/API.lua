-- GudaBags Compatibility API Layer
-- Provides API abstractions for cross-expansion compatibility

local addonName, ns = ...

local API = {}
ns:RegisterModule("Compatibility.API", API)

-------------------------------------------------
-- Relocated API resolution
--
-- WoW: Forever removed a swathe of legacy global functions. GetItemInfo,
-- GetItemSpell, GetItemQualityColor, GetCoinTextureString and others are nil
-- there; they exist only inside their modern namespace (C_Item, C_CurrencyInfo,
-- C_CVar, C_Spell, C_AddOns). Classic Era, TBC and MoP are the reverse -- they
-- ship the globals and only part of the namespaces. So neither source alone is
-- safe, and a bare global call is a guaranteed "attempt to call a nil value" on
-- Forever. That is exactly how this surfaced: an empty-bags crash in
-- ItemScanner, then a MERCHANT_SHOW crash on GetCoinTextureString.
--
-- Resolved once at load rather than per call, and exported on ns so hot paths
-- can cache a module-top local (Rule 2) instead of paying a GetModule lookup
-- per item. Every consumer just declares `local GetItemInfo = ns.GetItemInfo`
-- and its existing call sites keep working unchanged.
--
-- The global is preferred over the namespace deliberately: on the five flavors
-- that already shipped, this keeps calling exactly the function they call today,
-- so adding Forever support cannot quietly change what an existing user gets.
-- Only a client missing the global -- i.e. Forever -- takes the namespace branch.
--
-- Adding to this table is the fix for any further "attempt to call a nil value"
-- on a global; `/guda apicheck` names the ones a given client is missing.
-- (Core/Constants.lua resolves GetItemInfoInstant and GetItemClassInfo the same
-- way but inline, because it loads before this file.)
-------------------------------------------------

-- name -> the namespace that owns it on a modern client.
--
-- ONLY for names whose namespaced version takes the same arguments and returns
-- the same things as the global. A relocation that also changed shape must not go
-- in here -- aliasing it would turn a clean "nil value" error into wrong values,
-- which is far harder to spot. C_Spell.GetSpellCooldown is the example: it
-- returns one table where the global returned four values, so it is wrapped
-- explicitly below instead.
local RELOCATED = {
    GetItemInfo          = C_Item,
    GetItemInfoInstant   = C_Item,
    GetItemSpell         = C_Item,
    GetItemQualityColor  = C_Item,
    GetItemClassInfo     = C_Item,
    GetCoinTextureString = C_CurrencyInfo,
    GetCVar              = C_CVar,
    SetCVar              = C_CVar,
    IsAddOnLoaded        = C_AddOns,
    -- Both take no arguments and return nothing, so the relocation is shape-safe.
    -- Without this the bank stays open after the frame is hidden on a client that
    -- dropped the global: the addon parents Blizzard's bank frame away, so nothing
    -- else ends the banker session and the player has to walk out of range.
    CloseBankFrame       = C_Bank,
}

-- Stable order for printing, so /guda status output is comparable between runs.
API.resolvedNames = {
    "GetItemInfo", "GetItemInfoInstant", "GetItemSpell", "GetItemQualityColor",
    "GetItemClassInfo", "GetCoinTextureString", "GetCVar", "SetCVar",
    "IsAddOnLoaded", "CloseBankFrame", "GetSpellCooldown",
}

-- Which source each name resolved from, for /guda status. A MISSING line here is
-- the single most useful thing in a bug report from a client nobody has tested.
API.resolvedSource = {}

for name, namespace in pairs(RELOCATED) do
    -- Exported on ns only, not on API: these are plain functions, and putting
    -- them on the module table invites an API:GetItemInfo(link) call that would
    -- silently pass the module as the first argument.
    ns[name] = _G[name] or (namespace and namespace[name]) or nil
    API.resolvedSource[name] = _G[name] and "global"
        or (namespace and namespace[name] and "namespace")
        or "MISSING"
end

-- GetSpellCooldown changed shape, not just location: the global returns
-- start, duration, enabled, modRate, while C_Spell.GetSpellCooldown returns a
-- single SpellCooldownInfo table. Normalised to the global's multiple returns so
-- the existing call site keeps reading `local start, duration = ...`.
if GetSpellCooldown then
    ns.GetSpellCooldown = GetSpellCooldown
    API.resolvedSource.GetSpellCooldown = "global"
elseif C_Spell and C_Spell.GetSpellCooldown then
    ns.GetSpellCooldown = function(spellID)
        local info = C_Spell.GetSpellCooldown(spellID)
        if not info then return nil end
        return info.startTime, info.duration, info.isEnabled, info.modRate
    end
    API.resolvedSource.GetSpellCooldown = "namespace (normalised)"
else
    API.resolvedSource.GetSpellCooldown = "MISSING"
end
