-- Guda: native "AddOn Options" pages (Game Menu > AddOn Options > Guda)
--
-- Built with ClassicAPIOptionsKit (libs\ClassicAPIOptionsKit). These pages and
-- the older Guda_SettingsPopup both read and write Guda_CharDB.settings through
-- Modules.DB:GetSetting / SetSetting, so the two menus stay in sync and nothing
-- had to move out of the popup. The popup is still reachable from the bag
-- toolbar and from a button on the root page below: it owns the category editor
-- and the guide tab, which have no kit equivalent.
--
-- Child pages are listed ALPHABETICALLY by the Settings window (kit VERSION 5+
-- sorts them regardless of creation order): Bars, Categories, Hot Keys, Icons,
-- Layout.

local addon = Guda

local Options = {}
addon.Modules.Options = Options

--===========================================================================
-- Defaults
--
-- Core/Database.lua applies defaults as a long series of `if x == nil then`
-- blocks rather than from a table, so there is no existing defaults table for
-- the kit's Defaults button to reset to. This mirrors those values.
--
-- Keep in sync with Core/Database.lua:Initialize. Only scalar settings the
-- pages expose are listed: the table-valued ones (trackedItems, mergedGroups,
-- questBarPinnedItems) are data, not options, and resetting them here would
-- throw away the player's tracked items.
--===========================================================================
local DEFAULTS = {
    -- General
    autoOpenBags = false,
    autoCloseBags = false,
    lockBags = false,
    autoLoot = false,
    autoVendorJunk = true,
    autoOpenClams = false,
    openContainersClamsOnly = false,
    showTooltipCounts = true,
    autoLockSetItems = true,
    reverseStackSort = false,

    -- Layout
    bagColumns = 10,
    bankColumns = 10,
    theme = "guda",
    bgTransparency = 0.15,
    usePfUITransparency = false,
    hideBorders = false,
    hideBagline = true,
    hideFooter = false,

    -- Icons
    iconSize = 37,
    iconSpacing = 4,
    iconFontSize = 12,
    showQualityBorderEquipment = true,
    showQualityBorderOther = true,
    junkOpacity = 0.35,
    showNewItemGlow = true,
    markUnusableItems = true,
    showDurability = false,

    -- Bars
    showQuestBar = true,
    questBarSize = 37,
    trackedBarSize = 37,

    -- Categories
    bagViewType = "single",
    bankViewType = "single",
    showCategoryCount = true,
    showEquipSetCategories = true,
    markEquipmentSets = true,

    -- Search
    searchBarMode = "shown",
}

--===========================================================================
-- Apply
--
-- One function for every change, batched by the kit so several edits in a
-- frame redraw once. Mirrors what the popup's own handlers do.
--===========================================================================
local function ApplySettings()
    local DB = addon.Modules.DB
    if not DB then return end

    -- Theme and transparency first: they change the backdrops the frames below
    -- are about to be laid out against.
    if addon.Modules.Theme then
        addon.Modules.Theme:ApplyToAllFrames()
    end
    if Guda_ApplyBackgroundTransparency then
        Guda_ApplyBackgroundTransparency()
    end

    -- The client autoloot toggle has to be pushed out to the client.
    if addon.Modules.AutoLoot and addon.Modules.AutoLoot.Apply then
        addon.Modules.AutoLoot:Apply()
    end

    local bagFrame = getglobal("Guda_BagFrame")
    if bagFrame then
        if addon.Modules.BagFrame.UpdateBorderVisibility then
            addon.Modules.BagFrame:UpdateBorderVisibility()
        end
        if bagFrame:IsShown() then
            addon.Modules.BagFrame:Update()
        end
    end

    local bankFrame = getglobal("Guda_BankFrame")
    if bankFrame and bankFrame:IsShown() then
        addon.Modules.BankFrame:Update()
    end

    if addon.Modules.QuestItemBar and addon.Modules.QuestItemBar.Update then
        addon.Modules.QuestItemBar:Update()
    end
    if addon.Modules.TrackedItemBar and addon.Modules.TrackedItemBar.Update then
        addon.Modules.TrackedItemBar:Update()
    end

    -- If the old popup is open, pull its controls back into line so the two
    -- menus never disagree on screen.
    local popup = getglobal("Guda_SettingsPopup")
    if popup and popup:IsShown() and Guda_SettingsPopup_OnShow then
        local ok, err = pcall(Guda_SettingsPopup_OnShow, popup)
        if not ok then geterrorhandler()(err) end
    end
end

--===========================================================================
-- Hot keys reference
--
-- Read from the handlers, not from the README: nine of these are documented
-- nowhere the player can see. Grouped by what you click rather than by
-- modifier, which is how someone looks them up.
--
-- Sources, so this can be re-checked when the handlers change:
--   UI/ItemButton.lua      bag and bank item buttons
--   UI/TrackedItemBar.lua  tracked item bar
--   UI/QuestItemBar.lua    quest item bar
--   UI/BagFrame.lua        bag window, money frame
--   UI/BankFrame.lua       bank money frame
--   UI/SettingsPopup.lua   category editor drop zone
--===========================================================================
local HOTKEYS = {
    {
        group = "Bag & bank items",
        rows = {
            { keys = "Ctrl + Right-Click",
              what = "Lock or unlock the item, so sorting skips it and it cannot be disenchanted. On an item in an equipment set (with set protection on) this toggles that item's exception instead." },
            { keys = "Alt + Right-Click",
              what = "Pin or unpin the slot. A pinned slot is left alone by sorting. Works on empty slots too." },
            { keys = "Alt + Left-Click",
              what = "Track the item. A unique quest item goes to the Quest Item Bar; anything else toggles on the Tracked Item Bar with a running count." },
            { keys = "Shift + Left-Click",
              what = "Put the item link in the chat box. For cached items: another character's bags, a read-only view, or the bank while it is closed." },
            { keys = "Ctrl + Click",
              what = "On a mailbox item, previews it. This is the only click a mailbox item accepts." },
            { keys = "Left-Drag",
              what = "Pick the item up. In category view, dropping it on another item moves it to that item's category." },
        },
    },
    {
        group = "Tracked Item Bar",
        rows = {
            { keys = "Left-Click",        what = "Use the item." },
            { keys = "Alt + Left-Click",  what = "Stop tracking the item and take it off the bar." },
            { keys = "Shift + Left-Drag", what = "Move the bar. Its position is saved." },
        },
    },
    {
        group = "Quest Item Bar",
        rows = {
            { keys = "Left-Click",        what = "Use the quest item. Carrying an item instead pins it into that slot." },
            { keys = "Right-Click",       what = "Use the quest item." },
            { keys = "Alt + Right-Click", what = "Clear the slot's pinned item." },
            { keys = "Shift + Left-Drag", what = "Move the bar. Its position is saved." },
            { keys = "Hover, then click", what = "Hovering a slot opens a list of your other quest items; clicking one pins it to that slot." },
        },
    },
    {
        group = "Windows",
        rows = {
            { keys = "Right-Click",  what = "On the money display, in bags or at the bank: opens the gold tracking menu, where characters can be shown, hidden or removed." },
            { keys = "Left-Drag",    what = "Move the bag window, by its body, toolbar, money area or item area. Blocked while \"Lock bag window position\" is on." },
        },
    },
}

local KEYBINDS = {
    { binding = "GUDA_TOGGLE_BAGS",        label = "Toggle bags" },
    { binding = "GUDA_TOGGLE_BANK",        label = "Toggle bank" },
    { binding = "GUDA_USE_QUEST_ITEM_1",   label = "Use quest item 1" },
    { binding = "GUDA_USE_QUEST_ITEM_2",   label = "Use quest item 2" },
}

-- Current binding for an action, or nil. 1.12 has GetBindingKey.
local function BindingText(binding)
    if not GetBindingKey then return nil end
    local k1, k2 = GetBindingKey(binding)
    if k1 and k2 then
        return k1 .. " / " .. k2
    end
    return k1
end

local function BuildHotKeysPage(Kit, bind)
    local page = Kit:NewPage({
        name = "Hot Keys",
        parent = "Guda",
        subtitle = "Every modifier and mouse-click Guda responds to. Reference only; these are not rebindable.",
        bind = bind,
    })

    for _, section in ipairs(HOTKEYS) do
        page:Header(section.group)
        for _, row in ipairs(section.rows) do
            -- Two Text blocks per row rather than one: the key combination in
            -- gold so the eye can run down the column, the description under
            -- it wrapped by the kit at the container's width.
            page:Text("|cffffd200" .. row.keys .. "|r")
            page:Text(row.what)
            page:Spacer()
        end
    end

    page:Header("Key bindings")
    page:Text("These four are real bindings and can be changed in the Key Bindings window, under the \"Guda\" section.")
    for _, kb in ipairs(KEYBINDS) do
        local key = BindingText(kb.binding)
        page:Text("|cffffd200" .. kb.label .. "|r   " .. (key or "|cff808080not bound|r"))
    end
    page:Button({
        label = "Open Key Bindings",
        onClick = function()
            -- Close the options window first: the bindings UI is a separate
            -- panel and the two do not stack well.
            if InterfaceOptionsFrame and InterfaceOptionsFrame:IsShown() then
                InterfaceOptionsFrame:Hide()
            end
            if KeyBindingFrame_LoadUI then KeyBindingFrame_LoadUI() end
            local f = getglobal("KeyBindingFrame")
            if f then
                f:Show()
            elseif ToggleGameMenu then
                -- No bindings frame on this client: fall back to the game menu.
                ToggleGameMenu()
            end
        end,
    })

    return page
end

--===========================================================================
-- Pages
--===========================================================================
function Options:Build()
    local Kit = ClassicAPIOptionsKit
    if not Kit then return end

    local DB = addon.Modules.DB
    if not DB then return end

    -- The kit's Binder wants the saved table itself. Guda's settings live one
    -- level down (Guda_CharDB.settings) and are reached through DB:GetSetting /
    -- SetSetting, which also create the table when called early. Returning the
    -- inner table keeps `key` working while leaving those accessors in charge
    -- of creating it.
    local bind = Kit.Binder(
        function()
            if not Guda_CharDB then Guda_CharDB = {} end
            if not Guda_CharDB.settings then Guda_CharDB.settings = {} end
            return Guda_CharDB.settings
        end,
        DEFAULTS,
        Kit.Defer(ApplySettings))

    local L = Guda_L or {}
    local function T(s) return L[s] or s end

    --=======================================================================
    -- Root: Guda
    --=======================================================================
    local root = Kit:NewPage({
        name = "Guda",
        subtitle = "All-in-one bag and bank management. Settings are per character.",
        bind = bind,
    })

    root:Header("Opening and closing")
    root:Checkbox({ key = "autoOpenBags", label = T("Auto Open Bags"),
        tooltip = "Open at vendors, mail and bank" })
    root:Checkbox({ key = "autoCloseBags", label = T("Auto Close Bags"),
        tooltip = "Close when those windows close" })
    root:Checkbox({ key = "lockBags", label = T("Lock Bags"),
        tooltip = "Stop the window being dragged" })

    root:Header("Automation")
    root:Checkbox({ key = "autoLoot", label = T("Auto Loot"),
        tooltip = "Loot everything automatically" })
    root:Checkbox({ key = "autoVendorJunk", label = T("Auto Vendor Junk"),
        tooltip = "Sell grey items at a vendor" })
    root:Checkbox({ key = "autoOpenClams", label = T("Auto Open Containers"),
        tooltip = "Open looted containers" })
    root:Checkbox({ key = "openContainersClamsOnly", label = T("Clams only"),
        tooltip = "Clams, not lockboxes or sacks",
        indent = true,
        enabledIf = function() return DB:GetSetting("autoOpenClams") and true or false end })

    root:Header("Items")
    root:Checkbox({ key = "showTooltipCounts", label = T("Show Tooltip Counts"),
        tooltip = "Totals across all characters" })
    root:Checkbox({ key = "autoLockSetItems", label = T("Protect Equipment Sets"),
        tooltip = "Treat set items as locked" })
    root:Checkbox({ key = "reverseStackSort", label = T("Reverse Stack Sort"),
        tooltip = "Small stacks first when sorting" })

    root:Header("Search")
    root:Dropdown({ key = "searchBarMode", label = T("Search Bar"),
        tooltip = "When to show the search box",
        options = {
            { value = "shown",  text = "Always shown" },
            { value = "toggle", text = "Toggle with the search button" },
            { value = "hidden", text = "Hidden" },
        } })

    root:Spacer()
    root:Header("More")
    root:Text("The category editor and the in-game guide live in Guda's own settings window.")
    root:Button({
        label = "Open Guda's settings window",
        onClick = function()
            if InterfaceOptionsFrame and InterfaceOptionsFrame:IsShown() then
                InterfaceOptionsFrame:Hide()
            end
            if Guda_OpenSettings then Guda_OpenSettings() end
        end,
    })

    --=======================================================================
    -- Bars
    --=======================================================================
    local bars = Kit:NewPage({ name = "Bars", parent = "Guda",
        subtitle = "The Quest Item Bar and the Tracked Item Bar.", bind = bind })

    bars:Header("Quest Item Bar")
    bars:Checkbox({ key = "showQuestBar", label = T("Show Quest Bar"),
        tooltip = "Show usable quest items on a bar" })
    bars:Slider({ key = "questBarSize", label = T("Quest Bar Size"),
        min = 22, max = 64, step = 1,
        enabledIf = function() return DB:GetSetting("showQuestBar") and true or false end })

    bars:Header("Tracked Item Bar")
    bars:Slider({ key = "trackedBarSize", label = T("Tracked Bar Size"),
        min = 22, max = 64, step = 1 })
    bars:Text("Track an item with Alt + Left-Click on it in your bags. See the Hot Keys page.")

    bars:Spacer()
    bars:Header("Positions")
    bars:Text("Move either bar with Shift + Left-Drag. These reset them to the default position.")
    bars:Button({ label = "Reset Quest Bar position", onClick = function()
        DB:SetSetting("questBarPosition", nil)
        if addon.Modules.QuestItemBar and addon.Modules.QuestItemBar.Update then
            addon.Modules.QuestItemBar:Update()
        end
        ReloadUI()
    end })
    bars:Button({ label = "Reset Tracked Bar position", onClick = function()
        DB:SetSetting("trackedBarPosition", nil)
        if addon.Modules.TrackedItemBar and addon.Modules.TrackedItemBar.Update then
            addon.Modules.TrackedItemBar:Update()
        end
        ReloadUI()
    end })

    --=======================================================================
    -- Categories
    --=======================================================================
    local cats = Kit:NewPage({ name = "Categories", parent = "Guda",
        subtitle = "Grouping items by category in the bag and bank windows.", bind = bind })

    cats:Header("View")
    cats:Dropdown({ key = "bagViewType", label = T("Bag View"),
        tooltip = "One list, or grouped by category",
        options = {
            { value = "single",   text = "Single list" },
            { value = "category", text = "By category" },
        } })
    cats:Dropdown({ key = "bankViewType", label = T("Bank View"),
        tooltip = "One list, or grouped by category",
        options = {
            { value = "single",   text = "Single list" },
            { value = "category", text = "By category" },
        } })

    cats:Header("Display")
    cats:Checkbox({ key = "showCategoryCount", label = T("Show Category Count"),
        tooltip = "Item count beside each heading" })

    cats:Header("Equipment sets")
    cats:Text("Equipment sets are read from Outfitter and ItemRack when either is installed.")
    cats:Checkbox({ key = "showEquipSetCategories", label = T("Show Equipment Set Categories"),
        tooltip = "A category per equipment set" })
    cats:Checkbox({ key = "markEquipmentSets", label = T("Mark Equipment Sets"),
        tooltip = "Badge items that belong to a set" })

    cats:Spacer()
    cats:Text("Custom categories and their rules are edited in Guda's own settings window.")
    cats:Button({
        label = "Open the category editor",
        onClick = function()
            if InterfaceOptionsFrame and InterfaceOptionsFrame:IsShown() then
                InterfaceOptionsFrame:Hide()
            end
            if Guda_OpenSettings then Guda_OpenSettings() end
            if Guda_SettingsPopup_SelectTab then Guda_SettingsPopup_SelectTab("categories") end
        end,
    })

    --=======================================================================
    -- Hot Keys
    --=======================================================================
    BuildHotKeysPage(Kit, bind)

    --=======================================================================
    -- Icons
    --=======================================================================
    local icons = Kit:NewPage({ name = "Icons", parent = "Guda",
        subtitle = "Size, spacing and the markings on item buttons.", bind = bind })

    icons:Header("Size")
    icons:Slider({ key = "iconSize", label = T("Icon Size"), min = 22, max = 64, step = 1 })
    icons:Slider({ key = "iconSpacing", label = T("Icon Spacing"), min = 0, max = 20, step = 1 })
    icons:Slider({ key = "iconFontSize", label = T("Icon Font Size"), min = 8, max = 20, step = 1 })

    icons:Header("Quality borders")
    icons:Checkbox({ key = "showQualityBorderEquipment", label = T("Quality Border: Equipment"),
        tooltip = "Colour weapon and armour borders" })
    icons:Checkbox({ key = "showQualityBorderOther", label = T("Quality Border: Other Items"),
        tooltip = "Colour all other item borders" })

    icons:Header("Markings")
    icons:Checkbox({ key = "showNewItemGlow", label = T("New Item Glow"),
        tooltip = "Pulse newly looted items" })
    icons:Checkbox({ key = "markUnusableItems", label = T("Mark Unusable Items"),
        tooltip = "Tint items you cannot use" })
    icons:Checkbox({ key = "showDurability", label = T("Show Durability"),
        tooltip = "Bar on damaged equipment" })
    icons:Slider({ key = "junkOpacity", label = T("Junk Opacity"),
        min = 0.1, max = 1.0, step = 0.05,
        format = function(v) return string.format("%d%%", v * 100) end })
    icons:Text("The durability bar covers your own bags. Bank slots report durability only while the bank window is open.")

    --=======================================================================
    -- Layout
    --=======================================================================
    local layout = Kit:NewPage({ name = "Layout", parent = "Guda",
        subtitle = "Window size, theme and borders.", bind = bind })

    layout:Header("Columns")
    layout:Slider({ key = "bagColumns", label = T("Bag Columns"), min = 5, max = 20, step = 1 })
    layout:Slider({ key = "bankColumns", label = T("Bank Columns"), min = 5, max = 20, step = 1 })

    layout:Header("Theme")
    layout:Dropdown({ key = "theme", label = T("Theme"),
        tooltip = "Window style",
        options = {
            { value = "guda",     text = "Guda" },
            { value = "blizzard", text = "Blizzard" },
            { value = "pfui",     text = "pfUI" },
        },
        -- Switching theme is more than a stored value: it saves and restores
        -- the border and transparency the other themes were using. Route it
        -- through the popup's own handler so both menus behave identically.
        onSet = function(value)
            if Guda_SettingsPopup_ApplyTheme then
                Guda_SettingsPopup_ApplyTheme(value)
            end
        end })

    layout:Header("Background")
    layout:Slider({ key = "bgTransparency", label = T("Background Transparency"),
        min = 0.0, max = 1.0, step = 0.05,
        format = function(v) return string.format("%d%%", v * 100) end,
        enabledIf = function()
            -- pfUI's own transparency wins while that option is on.
            return not DB:GetSetting("usePfUITransparency")
        end })
    layout:Checkbox({ key = "usePfUITransparency", label = T("Use pfUI Transparency"),
        tooltip = "Match pfUI's panel transparency" })

    layout:Header("Borders and chrome")
    layout:Checkbox({ key = "hideBorders", label = T("Hide Borders"),
        tooltip = "Thin borders instead of the frame" })
    layout:Checkbox({ key = "hideBagline", label = T("Hide Bagline"),
        tooltip = "Hide the bag slot row" })
    layout:Checkbox({ key = "hideFooter", label = T("Hide Footer"),
        tooltip = "Hide the bottom toolbar" })

    Options.root = root
    return root
end

-- Open the options window at Guda's root page.
function Options:Open()
    local Kit = ClassicAPIOptionsKit
    if Kit and Options.root then
        Kit:Open(Options.root)
        return true
    end
    return false
end
