-- Guda Equipment Sets Module
-- Detects and tracks equipment sets from Outfitter and ItemRack addons
-- Provides API for checking if items belong to equipment sets

local addon = Guda

local EquipmentSets = {}
addon.Modules.EquipmentSets = EquipmentSets

-- Internal state
local setData = {}       -- { setName => { itemIDs = {[itemID] = true} } }
local itemToSets = {}    -- { [itemID] => { setName1 = true, setName2 = true } }
local initialized = false
local outfitterReady = false
local itemRackReady = false

-------------------------------------------
-- Public API
-------------------------------------------

-- Check if an item ID belongs to any equipment set
function EquipmentSets:IsInSet(itemID)
    if not itemID then return false end
    return itemToSets[itemID] ~= nil
end

-- Get set names that contain a specific item ID
-- Returns a table of set names or nil
function EquipmentSets:GetSetNames(itemID)
    if not itemID then return nil end
    local sets = itemToSets[itemID]
    if not sets then return nil end

    local names = {}
    for name in pairs(sets) do
        table.insert(names, name)
    end
    if table.getn(names) == 0 then return nil end
    return names
end

-- Get all known set names (sorted)
function EquipmentSets:GetAllSetNames()
    local names = {}
    for name in pairs(setData) do
        table.insert(names, name)
    end
    table.sort(names)
    return names
end

-------------------------------------------
-- Internal: Rebuild item-to-set index
-------------------------------------------

local function RebuildItemIndex()
    itemToSets = {}
    for setName, data in pairs(setData) do
        if data.itemIDs then
            for itemID in pairs(data.itemIDs) do
                if not itemToSets[itemID] then
                    itemToSets[itemID] = {}
                end
                itemToSets[itemID][setName] = true
            end
        end
    end
end

-------------------------------------------
-- Outfitter Integration
-------------------------------------------

-- Outfitter groups outfits into four built-in categories (Outfitter.lua:112-117):
-- "Complete", "Partial" are user-assembled gear; "Accessory" is trinket/ring
-- swap buttons; "Special" is prefab convenience outfits. Only the first two
-- represent real equipment sets that belong as Guda bag categories.
local kIgnoredOutfitterCategories = {
    Accessory = true,
    Special = true,
}

-- Scan the client's OWN equipment sets (ClassicAPI, O5).
--
-- This is a third source, independent of Outfitter and ItemRack. ClassicAPI
-- gives the 1.12 client a native equipment-set store (C_EquipmentSet), and
-- until now guda could not see those sets at all -- a player using native
-- sets and neither addon got no set categories and no set protection.
--
-- GetItemIDs(setID) returns { [slot] = value } over the 19 paperdoll slots,
-- where the value is an itemID, or one of three sentinels that are NOT item
-- IDs and must be filtered out:
--   0  -> the set saved this slot as empty
--   1  -> the slot is ignored
--  -1  -> itemID unknown (set saved before ClassicAPI stored itemIDs)
-- Filtering on "> 1" drops all three, which is why this does not use the
-- "> 0" test the Outfitter scanner uses.
--
-- Deliberately uses GetItemIDs, not GetItemLocations: locations only resolve
-- bank items while the bank window is open, and would go stale as soon as an
-- item moved. The itemID list is what the set actually remembers, and it is
-- what setData is keyed on.
local function ScanNativeEquipmentSets()
    if not C_EquipmentSet then return false end
    if not (C_EquipmentSet.GetEquipmentSetIDs and C_EquipmentSet.GetEquipmentSetInfo
            and C_EquipmentSet.GetItemIDs) then
        return false
    end

    local setIDs = C_EquipmentSet.GetEquipmentSetIDs()
    if not setIDs then return false end

    addon:Debug("EquipmentSets: Scanning native equipment sets...")

    local scannedSets = 0
    for _, setID in ipairs(setIDs) do
        local setName = C_EquipmentSet.GetEquipmentSetInfo(setID)
        if setName then
            local slotItems = C_EquipmentSet.GetItemIDs(setID)
            if slotItems then
                local itemIDs = {}
                local found = 0
                for _, value in pairs(slotItems) do
                    local itemID = tonumber(value)
                    -- > 1 rejects the 0 / 1 / -1 sentinels above.
                    if itemID and itemID > 1 then
                        itemIDs[itemID] = true
                        found = found + 1
                    end
                end

                -- An empty set would otherwise create a category that can
                -- never match anything.
                if found > 0 then
                    -- Name collision with an Outfitter or ItemRack set of the
                    -- same name: last writer wins, as it already does between
                    -- those two. Recorded in source so /guda debug shows which.
                    setData[setName] = { itemIDs = itemIDs, source = "Native" }
                    scannedSets = scannedSets + 1
                end
            end
        end
    end

    addon:Debug("EquipmentSets: Scanned %d native equipment sets", scannedSets)
    return scannedSets > 0
end

local function ScanOutfitter()
    -- Check if Outfitter is loaded and initialized
    if not Outfitter_GetCategoryOrder then return false end

    addon:Debug("EquipmentSets: Scanning Outfitter outfits...")

    local categoryOrder = Outfitter_GetCategoryOrder()
    if not categoryOrder then return false end

    local scannedSets = 0
    for _, catID in ipairs(categoryOrder) do
        if not kIgnoredOutfitterCategories[catID] then
            local outfits = nil
            if Outfitter_GetOutfitsByCategoryID then
                outfits = Outfitter_GetOutfitsByCategoryID(catID)
            end
            if outfits then
                for _, outfit in ipairs(outfits) do
                    local setName = outfit.Name
                    if setName and outfit.Items then
                        local itemIDs = {}
                        for slotName, item in pairs(outfit.Items) do
                            if item then
                                local itemID = nil
                                -- Outfitter stores item codes
                                if item.Code then
                                    itemID = tonumber(item.Code)
                                elseif item.ItemID then
                                    itemID = tonumber(item.ItemID)
                                end
                                if itemID and itemID > 0 then
                                    itemIDs[itemID] = true
                                end
                            end
                        end

                        setData[setName] = { itemIDs = itemIDs, source = "Outfitter" }
                        scannedSets = scannedSets + 1
                    end
                end
            end
        end
    end

    addon:Debug("EquipmentSets: Scanned %d Outfitter outfits", scannedSets)
    return scannedSets > 0
end

local function HookOutfitterEvents()
    if not Outfitter_RegisterOutfitEvent then return end

    local events = { "ADD", "DELETE", "EDIT", "RENAME" }
    for _, eventName in ipairs(events) do
        local success, err = pcall(function()
            Outfitter_RegisterOutfitEvent(eventName, function()
                -- Rescan after a brief delay to let Outfitter finish its update
                addon:Debug("EquipmentSets: Outfitter event '%s', rescanning...", eventName)
                ScanOutfitter()
                RebuildItemIndex()
                -- Sync categories
                if addon.Modules.CategoryManager then
                    addon.Modules.CategoryManager:SyncEquipmentSetCategories()
                end
            end)
        end)
        if not success then
            addon:Debug("EquipmentSets: Failed to hook Outfitter event '%s': %s", eventName, tostring(err))
        end
    end
end

-------------------------------------------
-- ItemRack Integration
-------------------------------------------

local function ExtractItemRackID(value)
    -- Accepts a number, a bare-id string "12345", or an item link fragment
    -- like "item:12345:0:0:0". Returns numeric itemID or nil.
    if type(value) == "number" then
        return value > 0 and value or nil
    end
    if type(value) ~= "string" then return nil end
    local _, _, idStr = string.find(value, "item:(%d+)")
    if not idStr then
        _, _, idStr = string.find(value, "^(%d+)")
    end
    local itemID = tonumber(idStr)
    if itemID and itemID > 0 then return itemID end
    return nil
end

local function ScanItemRackStock(sets)
    -- Stock Gello ItemRack: ItemRackUser.Sets[name].equip[slot] = "itemID:..."
    -- Internal sets start with "~".
    local scanned = 0
    for setName, setInfo in pairs(sets) do
        if type(setName) == "string" and not string.find(setName, "^~") then
            local itemIDs = {}
            if type(setInfo) == "table" and setInfo.equip then
                for _, itemString in pairs(setInfo.equip) do
                    local itemID = ExtractItemRackID(itemString)
                    if itemID then itemIDs[itemID] = true end
                end
            end
            setData[setName] = { itemIDs = itemIDs, source = "ItemRack" }
            scanned = scanned + 1
        end
    end
    return scanned
end

local function ScanItemRackFork(sets)
    -- Turtle/Khalil ItemRack fork: Rack_User[user].Sets[name][slotNum] =
    -- { id = "item:<id>:<enchant>:<suffix>", name = "ItemName" }. Internal
    -- sets are prefixed "Rack-" or "ItemRack".
    local scanned = 0
    for setName, setInfo in pairs(sets) do
        if type(setName) == "string"
           and not string.find(setName, "^Rack%-")
           and not string.find(setName, "^ItemRack")
           and type(setInfo) == "table" then
            local itemIDs = {}
            for k, v in pairs(setInfo) do
                if type(k) == "number" and type(v) == "table" then
                    local itemID = ExtractItemRackID(v.id)
                    if itemID then itemIDs[itemID] = true end
                end
            end
            setData[setName] = { itemIDs = itemIDs, source = "ItemRack" }
            scanned = scanned + 1
        end
    end
    return scanned
end

local function IsItemRackLoaded()
    if ItemRackUser and ItemRackUser.Sets then return true end
    if Rack_User then
        local userKey = UnitName("player") .. " of " .. GetRealmName()
        if Rack_User[userKey] and Rack_User[userKey].Sets then return true end
    end
    return false
end

local function ScanItemRack()
    local scannedSets = 0

    if ItemRackUser and ItemRackUser.Sets then
        addon:Debug("EquipmentSets: Scanning ItemRack (stock) sets...")
        scannedSets = scannedSets + ScanItemRackStock(ItemRackUser.Sets)
    end

    if Rack_User then
        local userKey = UnitName("player") .. " of " .. GetRealmName()
        local userData = Rack_User[userKey]
        if userData and userData.Sets then
            addon:Debug("EquipmentSets: Scanning ItemRack (fork) sets for " .. userKey)
            scannedSets = scannedSets + ScanItemRackFork(userData.Sets)
        end
    end

    if scannedSets == 0 then return false end
    addon:Debug("EquipmentSets: Scanned %d ItemRack sets", scannedSets)
    return true
end

-------------------------------------------
-- Full Scan (all sources)
-------------------------------------------

local function FullScan()
    setData = {}

    -- Native sets scan first so a same-named addon set overrides them,
    -- keeping the previous behaviour for anyone already using Outfitter or
    -- ItemRack.
    local hasNative = ScanNativeEquipmentSets()
    local hasOutfitter = ScanOutfitter()
    local hasItemRack = ScanItemRack()

    RebuildItemIndex()

    -- Sync equipment set categories
    if addon.Modules.CategoryManager then
        addon.Modules.CategoryManager:SyncEquipmentSetCategories()
    end

    if hasNative or hasOutfitter or hasItemRack then
        addon:Debug("EquipmentSets: Full scan complete, %d total sets", table.getn(EquipmentSets:GetAllSetNames()))
    end
end

-- True when the client has native equipment sets available to read.
-- GetNumEquipmentSets loads the store on its first call after login.
local function HasNativeEquipmentSets()
    if not (C_EquipmentSet and C_EquipmentSet.GetNumEquipmentSets) then return false end
    local n = C_EquipmentSet.GetNumEquipmentSets()
    return (n or 0) > 0
end

-------------------------------------------
-- Initialization
-------------------------------------------

function EquipmentSets:Initialize()
    if initialized then return end
    initialized = true

    -- Register for ADDON_LOADED to catch late-loading addons
    addon.Modules.Events:Register("ADDON_LOADED", function(event, addonName)
        if addonName == "Outfitter" then
            -- Outfitter needs its INIT event before scanning
            outfitterReady = true
            addon:Debug("EquipmentSets: Outfitter loaded, waiting for INIT...")
        elseif addonName == "ItemRack" then
            itemRackReady = true
            addon:Debug("EquipmentSets: ItemRack loaded, scanning...")
            FullScan()
        end
    end, "EquipmentSets")

    -- Register for PLAYER_ENTERING_WORLD to catch already-loaded addons
    addon.Modules.Events:Register("PLAYER_ENTERING_WORLD", function()
        -- Check if Outfitter is already loaded
        if Outfitter_GetCategoryOrder or gOutfitter_Initialized then
            outfitterReady = true
            HookOutfitterEvents()
            FullScan()
        end

        -- Check if ItemRack is already loaded (stock or fork)
        if IsItemRackLoaded() then
            itemRackReady = true
            FullScan()
        end

        -- Native sets need no addon, so nothing above would trigger a scan
        -- for a player who uses only the client's own equipment sets.
        if HasNativeEquipmentSets() then
            FullScan()
        end
    end, "EquipmentSets")

    -- Hook Outfitter's INIT event if available (fires after Outfitter finishes setup)
    -- This uses a frame to check periodically since OUTFITTER_INIT is a custom event
    -- Poll once a second for 30 seconds, waiting for Outfitter to finish its
    -- own setup (it has no public "ready" event we can register for).
    --
    -- Was a hand-rolled OnUpdate frame accumulating arg1 and counting its own
    -- iterations. C_Timer.NewTicker does the interval and the iteration cap
    -- itself, and the handle auto-cancels when the count is exhausted.
    local checks = 0
    C_Timer.NewTicker(1, function(ticker)
        checks = checks + 1

        -- Outfitter became available: scan and stop polling.
        if not outfitterReady and (gOutfitter_Initialized or Outfitter_GetCategoryOrder) then
            outfitterReady = true
            HookOutfitterEvents()
            FullScan()
            ticker:Cancel()
            return
        end

        -- Last iteration: final scan in case an addon loaded without events.
        if checks >= 30 then
            if Outfitter_GetCategoryOrder or IsItemRackLoaded() then
                FullScan()
            end
        end
    end, 30)

    -- Initial scan: PLAYER_LOGIN runs after PLAYER_ENTERING_WORLD and any
    -- ADDON_LOADED for addons that loaded before Guda, so the handlers
    -- registered above would miss the initial session for already-loaded
    -- ItemRack/Outfitter. Catch them here.
    if Outfitter_GetCategoryOrder or gOutfitter_Initialized then
        outfitterReady = true
        HookOutfitterEvents()
    end
    if IsItemRackLoaded() then
        itemRackReady = true
    end
    if outfitterReady or itemRackReady or HasNativeEquipmentSets() then
        FullScan()
    end

    -- Native sets can be created, saved, renamed or deleted at any time
    -- during play. EQUIPMENT_SETS_CHANGED is the client's own notification
    -- that its store changed, so the set categories follow along instead of
    -- being stuck with whatever existed at login.
    if addon.Modules.Events and C_EquipmentSet then
        addon.Modules.Events:Register("EQUIPMENT_SETS_CHANGED", function()
            addon:Debug("EquipmentSets: EQUIPMENT_SETS_CHANGED, rescanning")
            FullScan()
        end, "EquipmentSets")
    end

    addon:Debug("EquipmentSets: Module initialized")
end

-- Force a rescan of all equipment set sources
function EquipmentSets:Rescan()
    FullScan()
end
