local addonName, ns = ...

local Characters = {}
ns:RegisterModule("Header.Characters", Characters)

local CharacterDropdown = ns:GetModule("CharacterDropdown")

-- No hasDataFunc: the bag list never marks a character as having no data
local dropdown = CharacterDropdown:Create({
    frameName = "GudaBagsCharacterDropdown",
    width = 140,
    inlineLevel = true,
    getViewingCharacter = function()
        local BagFrame = ns:GetModule("BagFrame")
        return BagFrame:GetViewingCharacter()
    end,
})

function Characters:Show(anchor)
    dropdown:Show(anchor)
end

function Characters:Hide()
    dropdown:Hide()
end

function Characters:Toggle(anchor)
    dropdown:Toggle(anchor)
end

function Characters:SetCallback(callback)
    dropdown:SetCallback(callback)
end

function Characters:IsShown()
    return dropdown:IsShown()
end
