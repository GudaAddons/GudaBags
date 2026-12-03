-- Harness: auction house listability (UI/AuctionSell.lua) and the open-window
-- fade (UI/SituationFade.lua), against stubbed windows, tooltips and settings.

local Stubs = dofile(os.getenv("GUDABAGS_PATH") .. "/tests/stubs.lua")
local ns, LoadFile = Stubs.NewAddon()
local T = Stubs.NewChecker()

-- Timers run when the test flushes them
local timers = {}
C_Timer.After = function(_, fn) timers[#timers + 1] = fn end
local function FlushTimers()
    local due = timers
    timers = {}
    for _, fn in ipairs(due) do fn() end
end
function wipe(t) for k in pairs(t) do t[k] = nil end return t end

local handlers = {}
ns:RegisterModule("Events", {
    Register = function(_, event, fn, owner) handlers[event] = handlers[event] or {}; handlers[event][owner] = fn end,
})
local function Fire(event, ...)
    for _, fn in pairs(handlers[event] or {}) do fn(event, ...) end
end

local settings = {fadeSituationalItems = true}
ns:RegisterModule("Database", {GetSetting = function(_, key) return settings[key] end})

local protected = {}
ns:RegisterModule("ItemButton", {IsItemProtected = function(_, itemID) return protected[itemID] or false end})

-- Tooltip lines per bag:slot, and the scans made
local tooltipLines, scans = {}, 0
local current
ns:RegisterModule("TooltipScanner", {
    SetBagItem = function(_, bagID, slot)
        scans = scans + 1
        current = tooltipLines[bagID .. ":" .. slot] or {}
        return #current > 0
    end,
    ScanLines = function(_, fn)
        for i, text in ipairs(current) do
            local r = fn(i, text)
            if r then return r end
        end
    end,
    IsWarbound = function(_, bagID, slot)
        for _, text in ipairs(tooltipLines[bagID .. ":" .. slot] or {}) do
            if text == "Account Bound" then return true end
        end
        return false
    end,
})

local reapplied = 0
ns:RegisterModule("BagFrame", {ReapplyItemStates = function() reapplied = reapplied + 1 end})

BIND_TRADE_TIME_REMAINING = "You may trade this item with players that were also eligible to loot this item for the next %s."
function InCombatLockdown() return false end

LoadFile("Core/Constants.lua")
ns.Constants.IsPlayerBagID = function(bagID) return bagID >= 0 and bagID <= 4 end
LoadFile("UI/AuctionSell.lua")
-- Blizzard's mailbox window: its OnHide is the reliable mail-close signal
local mailOnHide
MailFrame = {HookScript = function(_, script, fn) if script == "OnHide" then mailOnHide = fn end end}

LoadFile("UI/SituationFade.lua")

local AuctionSell = ns:GetModule("AuctionSell")
local SituationFade = ns:GetModule("SituationFade")
local CLASS = ns.Constants.ITEM_CLASS

local function Item(fields)
    local item = {itemID = 100, bagID = 0, slot = 1, link = "|Hitem:100|h", classID = CLASS.ARMOR}
    for k, v in pairs(fields or {}) do item[k] = v end
    return item
end

print("Legacy auction house listability:")
T.check("plain item can be listed", AuctionSell:IsAuctionable(Item()) == true)
T.check("soulbound cannot", AuctionSell:IsAuctionable(Item({isBound = true})) == false)
T.check("quest item cannot", AuctionSell:IsAuctionable(Item({isQuestItem = true})) == false)
T.check("quest class cannot", AuctionSell:IsAuctionable(Item({classID = CLASS.QUEST})) == false)
T.check("temporary/conjured cannot", AuctionSell:IsAuctionable(Item({hasDuration = true})) == false)

print("")
print("Right-click intercept only on the legacy window:")
local legacyShown = false
AuctionFrame = {IsShown = function() return legacyShown end}
T.check("not while the window is closed", AuctionSell:ShouldInterceptRightClick(Item()) == false)
legacyShown = true
T.check("listable bag item is taken", AuctionSell:ShouldInterceptRightClick(Item()) == true)
T.check("soulbound item keeps normal right-click", AuctionSell:ShouldInterceptRightClick(Item({isBound = true})) == false)
T.check("bank item is left alone", AuctionSell:ShouldInterceptRightClick(Item({bagID = 6})) == false)
MerchantFrame = {IsShown = function() return true end}
T.check("vendor open keeps right-click = sell", AuctionSell:ShouldInterceptRightClick(Item()) == false)
MerchantFrame = nil
legacyShown = false

print("")
print("No window open:")
T.check("nothing fades", SituationFade:ShouldFade(Item({isBound = true})) == false)

print("")
print("Vendor:")
Fire("MERCHANT_SHOW")
FlushTimers()
T.check("bags re-dimmed when the window opens", reapplied == 1)
T.check("no sell price fades", SituationFade:ShouldFade(Item({hasNoValue = true})) == true)
protected[100] = true
T.check("locked item fades", SituationFade:ShouldFade(Item()) == true)
protected[100] = nil
T.check("sellable item stays", SituationFade:ShouldFade(Item()) == false)
T.check("bank item never fades", SituationFade:ShouldFade(Item({bagID = 6, hasNoValue = true})) == false)
settings.fadeSituationalItems = false
T.check("setting off: nothing fades", SituationFade:ShouldFade(Item({hasNoValue = true})) == false)
settings.fadeSituationalItems = true
Fire("MERCHANT_CLOSED")
FlushTimers()
T.check("closing restores", SituationFade:ShouldFade(Item({hasNoValue = true})) == false and reapplied == 2)

print("")
print("Mail:")
Fire("MAIL_SHOW")
tooltipLines["0:2"] = {"Heirloom Thing", "Account Bound"}
T.check("soulbound fades", SituationFade:ShouldFade(Item({isBound = true})) == true)
T.check("account-bound stays", SituationFade:ShouldFade(Item({isBound = true, slot = 2, itemID = 101, link = "|Hitem:101|h"})) == false)
T.check("unbound stays", SituationFade:ShouldFade(Item({slot = 3})) == false)
Fire("MAIL_CLOSED")

print("")
print("Trade:")
Fire("TRADE_SHOW")
tooltipLines["1:1"] = {"Raid Sword", "Soulbound",
    "You may trade this item with players that were also eligible to loot this item for the next 1 hour 52 min."}
local raidLoot = Item({isBound = true, bagID = 1, slot = 1, itemID = 102, link = "|Hitem:102|h"})
T.check("tradeable raid loot stays", SituationFade:ShouldFade(raidLoot) == false)
T.check("plain soulbound fades", SituationFade:ShouldFade(Item({isBound = true, bagID = 1, slot = 2})) == true)
local before = scans
SituationFade:ShouldFade(raidLoot)
T.check("tooltip answer reused while the window is open", scans == before)

print("")
print("Newest window wins, older one returns when it closes:")
Fire("MERCHANT_SHOW")
T.check("vendor on top of trade", SituationFade:GetSituation() == "merchant")
Fire("MERCHANT_CLOSED")
T.check("back to trade", SituationFade:GetSituation() == "trade")
Fire("TRADE_CLOSED")
T.check("none left", SituationFade:GetSituation() == nil)

print("")
print("Mailbox closing without MAIL_CLOSED still clears the fade:")
Fire("MAIL_SHOW")
T.check("mail open", SituationFade:GetSituation() == "mail")
local beforeReapply = reapplied
mailOnHide()
FlushTimers()
T.check("window hide closes mail", SituationFade:GetSituation() == nil)
T.check("bags re-dimmed (un-faded)", reapplied > beforeReapply)
Fire("MAIL_CLOSED")  -- a late event after the hide is harmless
T.check("still closed", SituationFade:GetSituation() == nil)

print("")
print("Right-click on the mailbox Inbox tab attaches mailable items:")
LoadFile("UI/MailFrame/MailAttach.lua")
local MailAttach = ns:GetModule("MailAttach")
local sendShown, attached, clicks = false, {}, 0
MailFrame.IsShown = function() return true end
SendMailFrame = {IsShown = function() return sendShown end}
MailFrameTab2 = {Click = function() clicks = clicks + 1; sendShown = true end}
local sendSlots = {}
function GetSendMailItem(i) return sendSlots[i] end
local cursor
function ClearCursor() cursor = nil end
C_Container = C_Container or {}
C_Container.PickupContainerItem = function(bag, slot) cursor = bag .. ":" .. slot end
function ClickSendMailItemButton(i) sendSlots[i] = cursor; attached[#attached + 1] = {i, cursor}; cursor = nil end

local plain = Item({bagID = 0, slot = 4})
local bound = Item({isBound = true, bagID = 0, slot = 5})
T.check("inbox: plain item intercepted", MailAttach:ShouldInterceptRightClick(plain) == true)
T.check("inbox: soulbound keeps normal right-click", MailAttach:ShouldInterceptRightClick(bound) == false)
MailAttach:PlaceFromBag(0, 4)
T.check("switched to Send Mail", clicks == 1)
T.check("attached into slot 1", attached[1] and attached[1][1] == 1 and attached[1][2] == "0:4")
T.check("send tab: template handles it", MailAttach:ShouldInterceptRightClick(plain) == false)
sendShown = false
for i = 1, 12 do sendSlots[i] = "x" end
MailAttach:PlaceFromBag(0, 6)
T.check("all slots full: nothing attached, cursor clear", #attached == 1 and cursor == nil)

T.finish("open-window fade and auction listing behave")
