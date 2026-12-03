local addonName, ns = ...

-- SituationFade: while an auction house, vendor, mailbox or trade window is open,
-- dim the bag items that window can't take.
--
-- The dimming is the search dimming: ItemButton:SetSearchState/ClearSearchState
-- ask ShouldFade, so an item is dimmed when either the search or this says so,
-- and every render path and re-apply picks it up without changes of its own.
-- Bags only: bank, guild bank and other characters' cached bags never fade.

local SituationFade = {}
ns:RegisterModule("SituationFade", SituationFade)

local Constants = ns.Constants

-- Windows open right now, newest last. Tracked from events: the frames are not
-- always shown yet when the event arrives.
local openStack = {}
local current = nil

-- Tooltip-backed verdicts (mail, trade), by bag:slot:link, for the open window
local verdicts = {}

-- "You may trade this item with players that were also eligible to loot this
-- item for the next %s." as a plain-text pattern, from the client's own string.
local tradeTimePattern = nil
local function GetTradeTimePattern()
    if tradeTimePattern == nil then
        local fmt = BIND_TRADE_TIME_REMAINING
        if type(fmt) == "string" and fmt ~= "" then
            local p = fmt:gsub("([%(%)%.%%%+%-%*%?%[%]%^%$])", "%%%1")
            p = p:gsub("%%%%s", ".+")
            tradeTimePattern = "^" .. p
        else
            tradeTimePattern = false
        end
    end
    return tradeTimePattern
end

-- Bound raid loot that can still be handed to the other eligible players
local function HasTradeTimer(bagID, slot)
    local pattern = GetTradeTimePattern()
    if not pattern then return false end
    local TooltipScanner = ns:GetModule("TooltipScanner")
    if not TooltipScanner or not TooltipScanner:SetBagItem(bagID, slot) then return false end
    return TooltipScanner:ScanLines(function(_, text)
        if text:find(pattern) then return true end
    end) and true or false
end

local function IsAccountBound(itemData, bagID, slot)
    local TooltipScanner = ns:GetModule("TooltipScanner")
    return TooltipScanner and TooltipScanner:IsWarbound(bagID, slot, itemData) or false
end

-- Does the open window refuse this item?
local function Refuses(situation, itemData, bagID, slot)
    if situation == "auction" then
        local AuctionSell = ns:GetModule("AuctionSell")
        return AuctionSell and not AuctionSell:IsAuctionable(itemData, bagID, slot) or false
    elseif situation == "merchant" then
        if itemData.hasNoValue then return true end
        local ItemButton = ns:GetModule("ItemButton")
        return ItemButton and ItemButton:IsItemProtected(itemData.itemID) or false
    elseif situation == "mail" then
        return itemData.isBound and not IsAccountBound(itemData, bagID, slot) or false
    elseif situation == "trade" then
        return itemData.isBound and not HasTradeTimer(bagID, slot) or false
    end
    return false
end

-- Will the mailbox take this bag item? (also used by right-click attach)
function SituationFade:CanMail(itemData)
    return not Refuses("mail", itemData, itemData.bagID, itemData.slot)
end

-- Should this bag item be dimmed for the window that is open?
function SituationFade:ShouldFade(itemData)
    if not current then return false end
    if not itemData or not itemData.itemID or itemData.isGuildBank then return false end
    local bagID, slot = itemData.bagID, itemData.slot
    if not bagID or not slot or not Constants.IsPlayerBagID(bagID) then return false end

    local Database = ns:GetModule("Database")
    if Database and not Database:GetSetting("fadeSituationalItems") then return false end

    -- Mail and trade answers come from tooltips: keep them for the open window
    if current == "mail" or current == "trade" then
        local key = bagID .. ":" .. slot .. ":" .. (itemData.link or itemData.itemID)
        local cached = verdicts[key]
        if cached == nil then
            cached = Refuses(current, itemData, bagID, slot)
            verdicts[key] = cached
        end
        return cached
    end
    return Refuses(current, itemData, bagID, slot)
end

function SituationFade:GetSituation()
    return current
end

local function Reapply()
    local BagFrame = ns:GetModule("BagFrame")
    if BagFrame and BagFrame.ReapplyItemStates then
        BagFrame:ReapplyItemStates()
    end
end

local function SetOpen(situation, isOpen)
    for i = #openStack, 1, -1 do
        if openStack[i] == situation then table.remove(openStack, i) end
    end
    if isOpen then table.insert(openStack, situation) end
    local newCurrent = openStack[#openStack]
    if newCurrent ~= current then
        current = newCurrent
        wipe(verdicts)
        -- Next frame: the window's own frame and any bag auto-open have settled
        C_Timer.After(0, Reapply)
    end
end

local Events = ns:GetModule("Events")
local WINDOW_EVENTS = {
    AUCTION_HOUSE_SHOW = { "auction", true },  AUCTION_HOUSE_CLOSED = { "auction", false },
    MERCHANT_SHOW      = { "merchant", true }, MERCHANT_CLOSED      = { "merchant", false },
    MAIL_SHOW          = { "mail", true },     MAIL_CLOSED          = { "mail", false },
    TRADE_SHOW         = { "trade", true },    TRADE_CLOSED         = { "trade", false },
}
for event, info in pairs(WINDOW_EVENTS) do
    Events:Register(event, function()
        SetOpen(info[1], info[2])
    end, SituationFade)
end

-- MAIL_CLOSED doesn't always reach add-ons (see the CloseAllBags note in
-- UI/BagFrame.lua), so the mailbox window hiding also counts as closing it.
if MailFrame and MailFrame.HookScript then
    MailFrame:HookScript("OnHide", function()
        SetOpen("mail", false)
    end)
end

-- Bag contents changed under an open mail/trade window: drop the tooltip answers
-- for slots whose item may have moved.
Events:Register("BAG_UPDATE_DELAYED", function()
    if current then wipe(verdicts) end
end, SituationFade)

Events:Register("SETTING_CHANGED", function(_, key)
    if key == "fadeSituationalItems" and current then
        Reapply()
    end
end, SituationFade)
