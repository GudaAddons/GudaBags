-- Harness: mailbox scanning (Data/MailScanner.lua). Attachments keep their slot
-- when others are taken, so a mail's items can sit in any slot up to the max;
-- every item and every mail must still be recorded.

local Stubs = dofile(os.getenv("GUDABAGS_PATH") .. "/tests/stubs.lua")
local ns, LoadFile = Stubs.NewAddon()
local T = Stubs.NewChecker()

local handlers, saved, savedNotLoaded = {}, nil, nil
ns:RegisterModule("Events", {
    Register = function(_, event, fn) handlers[event] = fn end,
    OnPlayerLogin = function() end,
})
ns:RegisterModule("Database", {
    SaveMailbox = function(_, rows, notLoaded) saved, savedNotLoaded = rows, notLoaded end,
    GetMailbox = function() return {} end,
})
ns.GetItemInfo = function() return nil end
ns.Debug = function() end

ATTACHMENTS_MAX_RECEIVE = 16
C_Timer = {NewTimer = function(_, fn) return {Cancel = function() end, fn = fn} end}

-- inbox[mailIndex] = { slots = { [slot] = {itemID=, loaded=} }, money = }
local inbox = {}
function GetInboxNumItems() return #inbox end
function GetInboxHeaderInfo(i)
    local n = 0
    for _ in pairs(inbox[i].slots) do n = n + 1 end
    return nil, nil, "Sender" .. i, "Subject" .. i, inbox[i].money or 0, 0, 10, n, false
end
function GetInboxItem(i, slot)
    local a = inbox[i].slots[slot]
    if not a then return nil end
    if not a.loaded then return nil, nil, nil, 1, 0 end  -- name/itemID not ready yet
    return "Item" .. a.itemID, a.itemID, "tex", 1, 1
end
function GetInboxItemLink(i, slot)
    local a = inbox[i].slots[slot]
    return a and ("|Hitem:" .. a.itemID .. "::|h[x]|h") or nil
end

LoadFile("Data/MailScanner.lua")
local MailScanner = ns:GetModule("MailScanner")

inbox = {
    {slots = {[1] = {itemID = 101, loaded = true}, [2] = {itemID = 102, loaded = true}}},  -- packed from slot 1
    {slots = {[12] = {itemID = 201, loaded = true}}},                                       -- only slot 12
    {slots = {[2] = {itemID = 301, loaded = true}, [7] = {itemID = 302, loaded = true}}},  -- slot 1 taken
    {slots = {[1] = {itemID = 401, loaded = false}}},                                       -- data not loaded
    {slots = {}, money = 500},                                                              -- money only
}
handlers.MAIL_SHOW()
local rows = MailScanner:ScanMailbox()

local byMail, items = {}, {}
for _, r in ipairs(rows) do
    byMail[r.mailIndex] = (byMail[r.mailIndex] or 0) + 1
    if r.itemID then items[r.itemID] = r.attachmentIndex end
end

print("Every mail and every attachment is recorded:")
for i = 1, #inbox do T.check("mail " .. i .. " listed", byMail[i] ~= nil) end
T.check("packed mail: both items", items[101] == 1 and items[102] == 2)
T.check("item in slot 12 found", items[201] == 12)
T.check("slot 1 empty, items in slots 2 and 7 found", items[301] == 2 and items[302] == 7)
T.check("unloaded item read from its link", items[401] == 1)
T.check("money-only mail is one item-less row", byMail[5] == 1 and rows[#rows].hasItem == false and rows[#rows].money == 500)
T.check("no extra rows", #rows == 7)

print("")
print("A mail whose attachments can't be read is still listed:")
inbox = {{slots = {[3] = {itemID = 0, loaded = false}}}}
GetInboxItemLink = function() return nil end
rows = MailScanner:ScanMailbox()
T.check("one item-less row", #rows == 1 and rows[1].hasItem == false and rows[1].subject == "Subject1")

print("")
print("Mails held back beyond the inbox limit are counted and saved:")
T.check("nothing held back when the server sends all", MailScanner:GetNotLoadedCount() == 0)
GetInboxNumItems = function() return #inbox, #inbox + 12 end
handlers.MAIL_CLOSED()  -- final scan + save
T.check("12 more on server", MailScanner:GetNotLoadedCount() == 12)
T.check("saved with the mailbox", saved ~= nil and savedNotLoaded == 12)

T.finish("mail scanning finds every attachment")
