-- GudaBags Bulk Mail Take
-- Shift+Right-Click an attachment in an open mail to take every attachment of the
-- same item from that mail. Other mails in the inbox are never touched.
--
-- Blizzard owns the open-mail window. Its attachment buttons send any modified
-- click to HandleModifiedItemClick (chat link) and take nothing, so a hook that
-- runs after Blizzard's OnClick can take the copies without a double take.
--
-- Takes are paced the way Blizzard's own Open All paces them: one at a time, the
-- next only after the attachment has left the mail (MAIL_INBOX_UPDATE), a short
-- gap later and once the server has no command pending -- a take sent while the
-- previous one is still being processed is dropped by the server. Before every
-- take the mail is read again and the highest matching attachment goes first, so
-- nothing depends on indexes saved at the start. Full bags (the client's own
-- error), a failed take (MAIL_FAILED), the mail closing or turning into another
-- mail, or no progress for TAKE_TIMEOUT (no answer, or a server that stays busy)
-- end the run. COD mail is never bulk-taken: every take costs money and Blizzard asks to
-- confirm each one.

local addonName, ns = ...

local MailBulkTake = {}
ns:RegisterModule("MailBulkTake", MailBulkTake)

local L = ns.L
local Database = ns:GetModule("Database")
local Events = ns:GetModule("Events")

local MAX_ATTACHMENTS = ATTACHMENTS_MAX_RECEIVE or 16
-- Gap between takes, and between checks while the server is busy (Open All's pace)
local TAKE_PACE = 0.15
-- Seconds the run may go without progress (a take answered) before it gives up
local TAKE_TIMEOUT = 3

-- { mailIndex, sender, subject, itemID, waiting = attachIndex or nil, deadline }
local run = nil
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

-- Who sent the mail at mailIndex and its subject: what tells the run's mail apart
-- from the one that slides into its index if the server deletes it
local function MailIdentity(mailIndex)
    local _, _, sender, subject = GetInboxHeaderInfo(mailIndex)
    return sender, subject
end

local function IsServerBusy()
    return C_Mail ~= nil and C_Mail.IsCommandPending ~= nil and C_Mail.IsCommandPending()
end

local function AttachmentItemID(mailIndex, attachIndex)
    local _, itemID = GetInboxItem(mailIndex, attachIndex)
    if type(itemID) == "number" then return itemID end
    local link = GetInboxItemLink(mailIndex, attachIndex)
    return link and tonumber(link:match("item:(%d+)")) or nil
end

-- The highest attachment index in mailIndex still holding itemID, or nil
local function LastAttachment(mailIndex, itemID)
    for i = MAX_ATTACHMENTS, 1, -1 do
        if AttachmentItemID(mailIndex, i) == itemID then return i end
    end
    return nil
end

-- Counts copies without a table: runs on every tooltip frame while hovering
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

local TakeNext

-- Run TakeNext after the pace gap, unless this run has ended or been replaced by then
local function ScheduleNext()
    local current = run
    C_Timer.After(TAKE_PACE, function()
        if run == current then TakeNext() end
    end)
end

TakeNext = function()
    if not run then return end
    if OpenMailIndex() ~= run.mailIndex or not IsMailboxOpen() then
        Finish()
        return
    end
    local sender, subject = MailIdentity(run.mailIndex)
    if sender ~= run.sender or subject ~= run.subject or GetTime() > run.deadline then
        Finish()
        return
    end
    if IsServerBusy() then
        ScheduleNext()
        return
    end

    local attachIndex = LastAttachment(run.mailIndex, run.itemID)
    if not attachIndex then
        Finish()
        return
    end

    run.waiting = attachIndex
    runToken = runToken + 1
    local token = runToken
    C_Timer.After(TAKE_TIMEOUT, function()
        if token == runToken then Finish() end
    end)
    TakeInboxItem(run.mailIndex, attachIndex)
end

local function OnInboxUpdate()
    if not (run and run.waiting) then return end
    if AttachmentItemID(run.mailIndex, run.waiting) == run.itemID then return end
    run.waiting = nil
    runToken = runToken + 1  -- answered: retire this take's timeout
    run.deadline = GetTime() + TAKE_TIMEOUT
    ScheduleNext()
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

    local sender, subject = MailIdentity(mailIndex)
    run = {
        mailIndex = mailIndex, sender = sender, subject = subject, itemID = itemID,
        deadline = GetTime() + TAKE_TIMEOUT,
    }
    Events:Register("MAIL_INBOX_UPDATE", OnInboxUpdate, "MailBulkTake")
    Events:Register("UI_ERROR_MESSAGE", OnUIError, "MailBulkTake")
    Events:Register("MAIL_FAILED", Finish, "MailBulkTake")
    Events:Register("MAIL_CLOSED", Finish, "MailBulkTake")
    TakeNext()
end

-- For tests: the click and the hint both read it through CanStart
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

-- Hint only where the shortcut does more than a plain click: 2+ copies, no COD.
-- Blizzard rebuilds the attachment tooltip every frame while hovering (the button's
-- OnUpdate calls OpenMailAttachment_OnEnter, whose SetOwner wipes it), so a line
-- added once from OnEnter vanishes a frame later. Hooking that function instead
-- re-adds the hint after every rebuild.
local function AddAttachmentHint(button)
    if GameTooltip:GetOwner() ~= button then return end
    local mailIndex = OpenMailIndex()
    if not MailBulkTake:CanStart(mailIndex) then return end
    local itemID = AttachmentItemID(mailIndex, button:GetID())
    if not itemID or CountAttachments(mailIndex, itemID) < 2 then return end
    GameTooltip:AddLine(L["HINT_MAIL_BULK_TAKE"], 0.7, 0.7, 0.7)
    GameTooltip:Show()
end

-- The buttons (static XML, OpenMailAttachmentButton1..16) and
-- OpenMailAttachment_OnEnter belong to Blizzard's mail UI, which is not load-on-
-- demand on the clients we ship for. Hooked once at login, not at file scope (dev
-- guide: availability is checked after login). Only hooks: Blizzard's own handlers
-- still run.
Events:OnPlayerLogin(function()
    for i = 1, MAX_ATTACHMENTS do
        local button = _G["OpenMailAttachmentButton" .. i]
        if button then
            button:HookScript("OnClick", OnAttachmentClick)
        end
    end
    if type(OpenMailAttachment_OnEnter) == "function" then
        hooksecurefunc("OpenMailAttachment_OnEnter", AddAttachmentHint)
    end
end, MailBulkTake)

return MailBulkTake
