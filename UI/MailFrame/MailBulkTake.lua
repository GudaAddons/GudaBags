-- GudaBags Bulk Mail Take
-- Shift+Right-Click an attachment in an open mail to take every attachment of the
-- same item from that mail. Other mails in the inbox are never touched.
--
-- Blizzard owns the open-mail window. Its attachment buttons send any modified
-- click to HandleModifiedItemClick (chat link) and take nothing, so a hook that
-- runs after Blizzard's OnClick can take the copies without a double take.
--
-- Takes go one at a time: each waits until its attachment has left the mail
-- (MAIL_INBOX_UPDATE) before the next, because the server answers every take on
-- its own. Full bags (the client's own error), the mail closing or a stalled
-- answer end the run. COD mail is never bulk-taken: every take costs money and
-- Blizzard asks to confirm each one.

local addonName, ns = ...

local MailBulkTake = {}
ns:RegisterModule("MailBulkTake", MailBulkTake)

local L = ns.L
local Database = ns:GetModule("Database")
local Events = ns:GetModule("Events")

local MAX_ATTACHMENTS = ATTACHMENTS_MAX_RECEIVE or 16
-- Seconds to wait for the server to answer one take before giving up
local TAKE_TIMEOUT = 3

local run = nil      -- { mailIndex, itemID, queue = { attachIndex, ... }, pos, waiting }
local runToken = 0   -- bumped per take, so a stale timeout never ends a newer one

-------------------------------------------------
-- Mail reads
-------------------------------------------------

local function OpenMailIndex()
    local index = InboxFrame and InboxFrame.openMailID
    if index and index > 0 then return index end
    return nil
end

local function IsMailboxOpen()
    local MailScanner = ns:GetModule("MailScanner")
    return MailScanner ~= nil and MailScanner:IsMailboxOpen()
end

local function IsCOD(mailIndex)
    local _, _, _, _, _, codAmount = GetInboxHeaderInfo(mailIndex)
    return codAmount ~= nil and codAmount > 0
end

local function AttachmentItemID(mailIndex, attachIndex)
    local _, itemID = GetInboxItem(mailIndex, attachIndex)
    if type(itemID) == "number" then return itemID end
    local link = GetInboxItemLink(mailIndex, attachIndex)
    return link and tonumber(link:match("item:(%d+)")) or nil
end

-- Attachment indexes in mailIndex holding itemID, in attachment order
function MailBulkTake:CollectAttachments(mailIndex, itemID)
    local list = {}
    for i = 1, MAX_ATTACHMENTS do
        if AttachmentItemID(mailIndex, i) == itemID then
            list[#list + 1] = i
        end
    end
    return list
end

-- Same count without a table: runs on every attachment tooltip
local function CountAttachments(mailIndex, itemID)
    local n = 0
    for i = 1, MAX_ATTACHMENTS do
        if AttachmentItemID(mailIndex, i) == itemID then n = n + 1 end
    end
    return n
end

function MailBulkTake:CanStart(mailIndex)
    if not Database:GetSetting("bankMailBulkMove") then return false end
    if run or InCombatLockdown() then return false end
    if not (mailIndex and IsMailboxOpen()) then return false end
    return not IsCOD(mailIndex)
end

-------------------------------------------------
-- The run
-------------------------------------------------

local function Finish()
    run = nil
    runToken = runToken + 1
    Events:UnregisterAll("MailBulkTake")
end

local function TakeNext()
    if not run then return end
    if OpenMailIndex() ~= run.mailIndex or not IsMailboxOpen() then
        Finish()
        return
    end

    -- Skip attachments that are already gone (taken by hand meanwhile)
    while run.pos <= #run.queue
        and AttachmentItemID(run.mailIndex, run.queue[run.pos]) ~= run.itemID do
        run.pos = run.pos + 1
    end
    if run.pos > #run.queue then
        Finish()
        return
    end

    run.waiting = run.queue[run.pos]
    runToken = runToken + 1
    local token = runToken
    C_Timer.After(TAKE_TIMEOUT, function()
        if token == runToken then Finish() end
    end)
    TakeInboxItem(run.mailIndex, run.waiting)
end

local function OnInboxUpdate()
    if not (run and run.waiting) then return end
    if AttachmentItemID(run.mailIndex, run.waiting) == run.itemID then return end
    run.waiting = nil
    run.pos = run.pos + 1
    TakeNext()
end

-- Bags full: the client has already said so; stop instead of asking again
local function OnUIError(_, _, message)
    if run and (message == ERR_INV_FULL or message == ERR_ITEM_MAX_COUNT) then
        Finish()
    end
end

function MailBulkTake:Start(mailIndex, attachIndex)
    if not self:CanStart(mailIndex) then return end
    local itemID = AttachmentItemID(mailIndex, attachIndex)
    if not itemID then return end

    local queue = self:CollectAttachments(mailIndex, itemID)
    if #queue == 0 then return end

    run = { mailIndex = mailIndex, itemID = itemID, queue = queue, pos = 1 }
    Events:Register("MAIL_INBOX_UPDATE", OnInboxUpdate, "MailBulkTake")
    Events:Register("UI_ERROR_MESSAGE", OnUIError, "MailBulkTake")
    Events:Register("MAIL_CLOSED", Finish, "MailBulkTake")
    TakeNext()
end

function MailBulkTake:IsRunning()
    return run ~= nil
end

-------------------------------------------------
-- Blizzard attachment buttons
-------------------------------------------------

local function OnAttachmentClick(button, mouseButton)
    if mouseButton ~= "RightButton" or not IsShiftKeyDown()
        or IsControlKeyDown() or IsAltKeyDown() then
        return
    end
    MailBulkTake:Start(OpenMailIndex(), button:GetID())
end

-- Hint only where the shortcut does more than a plain click: 2+ copies, no COD
local function OnAttachmentEnter(button)
    local mailIndex = OpenMailIndex()
    if not MailBulkTake:CanStart(mailIndex) then return end
    if GameTooltip:GetOwner() ~= button then return end
    local itemID = AttachmentItemID(mailIndex, button:GetID())
    if not itemID or CountAttachments(mailIndex, itemID) < 2 then return end
    GameTooltip:AddLine(L["HINT_MAIL_BULK_TAKE"], 0.7, 0.7, 0.7)
    GameTooltip:Show()
end

-- The buttons belong to Blizzard's mail UI. On modern clients (WoW: Forever) that
-- is the Blizzard_MailFrame addon, which the client loads on the first MAIL_SHOW --
-- possibly after our own MAIL_SHOW handler ran, so the buttons may not exist yet.
-- Each button is hooked once, whenever it is first found, and every chance is
-- taken: at load (older clients), when Blizzard_MailFrame loads, and on MAIL_SHOW
-- both now and a frame later. Only hooks: Blizzard's own handlers still run.
local hookedButtons = {}
local function HookAttachmentButtons()
    local array = OpenMailFrame and OpenMailFrame.OpenMailAttachments
    for i = 1, MAX_ATTACHMENTS do
        local button = _G["OpenMailAttachmentButton" .. i] or (array and array[i])
        if button and not hookedButtons[button] then
            hookedButtons[button] = true
            button:HookScript("OnClick", OnAttachmentClick)
            button:HookScript("OnEnter", OnAttachmentEnter)
        end
    end
end

HookAttachmentButtons()
Events:Register("ADDON_LOADED", function(_, loadedAddon)
    if loadedAddon == "Blizzard_MailFrame" then HookAttachmentButtons() end
end, MailBulkTake)
Events:Register("MAIL_SHOW", function()
    HookAttachmentButtons()
    C_Timer.After(0, HookAttachmentButtons)
end, MailBulkTake)

return MailBulkTake
