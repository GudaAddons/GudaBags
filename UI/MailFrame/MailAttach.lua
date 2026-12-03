local addonName, ns = ...

-- MailAttach: right-click a bag item while the mailbox shows its Inbox tab to
-- switch to Send Mail and attach it.
--
-- On the Send Mail tab Blizzard's container button already attaches a
-- right-clicked item, and our buttons keep that handler. On the Inbox tab the
-- same click uses or equips the item, so ItemButton's PreClick/OnClick hooks
-- route a plain right-click here instead, for items the mailbox will accept.

local MailAttach = {}
ns:RegisterModule("MailAttach", MailAttach)

local Constants = ns.Constants

local function MaxAttachments()
    return ATTACHMENTS_MAX_SEND or 12
end

-- Mailbox open on a tab other than Send Mail (the Inbox)
local function IsInboxShown()
    if not (MailFrame and MailFrame:IsShown()) then return false end
    return not (SendMailFrame and SendMailFrame:IsShown())
end

-- Should a plain right-click on this bag item attach it to a new mail?
function MailAttach:ShouldInterceptRightClick(itemData)
    if InCombatLockdown() then return false end
    if not IsInboxShown() then return false end
    if not MailFrameTab2 or not ClickSendMailItemButton then return false end
    if not itemData or not itemData.itemID then return false end
    if not Constants.IsPlayerBagID(itemData.bagID) then return false end
    local SituationFade = ns:GetModule("SituationFade")
    return SituationFade and SituationFade:CanMail(itemData) or false
end

-- Switch to the Send Mail tab and drop the bag item into its first free slot.
function MailAttach:PlaceFromBag(bagID, slot)
    if InCombatLockdown() or not (MailFrame and MailFrame:IsShown()) then return end
    if SendMailFrame and not SendMailFrame:IsShown() then
        MailFrameTab2:Click()
    end
    local free
    for i = 1, MaxAttachments() do
        if not GetSendMailItem(i) then
            free = i
            break
        end
    end
    if not free then return end  -- all attachment slots taken
    -- Pick-up + drop, as Blizzard's own Send Mail slots do: UseContainerItem is
    -- blocked for add-ons here (see MailBulkSend).
    ClearCursor()
    C_Container.PickupContainerItem(bagID, slot)
    ClickSendMailItemButton(free)
    -- Anything still on the cursor (a refused item) goes back to its bag slot
    ClearCursor()
end
