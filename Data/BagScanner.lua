-- Guda Bag Scanner
-- Scans and stores bag contents with caching and event pending tracking

local addon = Guda

local BagScanner = {}
addon.Modules.BagScanner = BagScanner

-- Cache for bag data to avoid re-scanning all slots on every update
local bagCache = nil
local cacheValid = false

-- Event pending tracking (like Baganator's IsBagEventPending)
local eventPending = false
local dirtySlots = {}  -- Track specific slots that changed: dirtySlots[bagID][slotID] = true

--=====================================================
-- Item Data Pool (Baganator-inspired memory optimization)
-- Reuses item data tables instead of creating new ones
--=====================================================
local itemDataPool = {}
local ITEM_DATA_POOL_MAX = 200  -- Limit pool size to prevent unbounded growth

-- Acquire item data table from pool
local function AcquireItemData()
    return table.remove(itemDataPool) or {}
end

-- Release item data table back to pool
local function ReleaseItemData(data)
    if data and table.getn(itemDataPool) < ITEM_DATA_POOL_MAX then
        -- Clear all fields for reuse
        data.link = nil
        data.itemID = nil
        data.texture = nil
        data.count = nil
        data.quality = nil
        data.name = nil
        data.iLevel = nil
        data.type = nil
        data.class = nil
        data.subclass = nil
        data.equipSlot = nil
        data.locked = nil
        data.isBound = nil
        data.hasNoValue = nil
        table.insert(itemDataPool, data)
    end
end

-- Release all item data in a bag cache entry
local function ReleaseBagCacheData(bagData)
    if bagData and bagData.slots then
        for slotID, itemData in pairs(bagData.slots) do
            if itemData then
                ReleaseItemData(itemData)
            end
        end
    end
end

-- Clear the bag cache (releases pooled data)
function BagScanner:ClearCache()
    if bagCache then
        for bagID, bagData in pairs(bagCache) do
            ReleaseBagCacheData(bagData)
        end
    end
    bagCache = nil
    cacheValid = false
    dirtySlots = {}
end

-- Check if a bag event is pending (use before transfers)
function BagScanner:IsEventPending()
    return eventPending
end

-- Clear the pending flag (call after processing)
function BagScanner:ClearEventPending()
    eventPending = false
end

-- Mark a specific slot as dirty (incremental tracking)
function BagScanner:MarkSlotDirty(bagID, slotID)
    if not dirtySlots[bagID] then
        dirtySlots[bagID] = {}
    end
    dirtySlots[bagID][slotID] = true
    eventPending = true
end

-- Get dirty slots and clear them
function BagScanner:GetAndClearDirtySlots()
    local dirty = dirtySlots
    dirtySlots = {}
    return dirty
end

-- Get cached bag data, or scan if cache is invalid
function BagScanner:GetBagData()
    if cacheValid and bagCache then
        -- Process any dirty slots incrementally
        for bagID, slots in pairs(dirtySlots) do
            if bagID ~= nil and type(slots) == "table" then
                if bagCache[bagID] then
                    for slotID in pairs(slots) do
                        -- Validate slotID is a valid number
                        if type(slotID) == "number" and slotID >= 1 then
                            local oldData = bagCache[bagID].slots[slotID]
                            local newData = self:ScanSlot(bagID, slotID)
                            bagCache[bagID].slots[slotID] = newData

                            -- Update free slot count
                            local wasEmpty = (oldData == nil)
                            local isEmpty = (newData == nil)
                            if wasEmpty and not isEmpty then
                                bagCache[bagID].freeSlots = bagCache[bagID].freeSlots - 1
                            elseif not wasEmpty and isEmpty then
                                bagCache[bagID].freeSlots = bagCache[bagID].freeSlots + 1
                            end
                        end
                    end
                else
                    -- Bag not in cache, scan it
                    bagCache[bagID] = self:ScanBag(bagID)
                end
            end
        end
        dirtySlots = {}
        return bagCache
    end

    -- Cache miss - do full scan
    bagCache = self:ScanBags()
    cacheValid = true
    dirtySlots = {}
    return bagCache
end

-- Invalidate cache (force full re-scan on next update)
function BagScanner:InvalidateCache()
    cacheValid = false
end

-- Invalidate a specific bag in the cache
function BagScanner:InvalidateBag(bagID)
    if not bagCache then return end
    bagCache[bagID] = nil
end

-- Scan all bags and return data (full scan)
function BagScanner:ScanBags()
    local bagData = {}

    -- Scan regular bags
    for _, bagID in ipairs(addon.Constants.BAGS) do
        bagData[bagID] = self:ScanBag(bagID)
    end

    -- Also scan keyring (bagID -2)
    bagData[-2] = self:ScanBag(-2)

    return bagData
end

-- Scan a single bag
function BagScanner:ScanBag(bagID)
    addon.Perf:Begin("BagScanner.ScanBag")

    -- Determine bag type
    local bagType = addon.Modules.Utils:GetSpecializedBagType(bagID) or "regular"

    local bag = {
        slots = {},
        numSlots = addon.Modules.Utils:GetBagSlotCount(bagID),
        freeSlots = 0,
        bagType = bagType,
    }

    if not addon.Modules.Utils:IsBagValid(bagID) then
        addon.Perf:End("BagScanner.ScanBag")
        return bag
    end

    for slot = 1, bag.numSlots do
        local itemData = self:ScanSlot(bagID, slot)
        bag.slots[slot] = itemData
    end

    -- Free slots come straight from the API rather than being derived by
    -- counting nil results above. Keep the manual count as a fallback for
    -- the keyring (-2), which GetContainerNumFreeSlots does not report on.
    local free = C_Container.GetContainerNumFreeSlots(bagID)
    if free then
        bag.freeSlots = free
    else
        local counted = 0
        for slot = 1, bag.numSlots do
            if not bag.slots[slot] then counted = counted + 1 end
        end
        bag.freeSlots = counted
    end

    addon.Perf:End("BagScanner.ScanBag")
    return bag
end

-- Scan a single slot (uses item data pooling)
--
-- ClassicAPI: C_Container.GetContainerItemInfo returns a ContainerItemInfo
-- table rather than vanilla's tuple, which collapses four separate per-slot
-- operations into ONE call. Previously this function did:
--   GetContainerItemInfo  (texture/count/locked/quality)
--   GetContainerItemLink  (1.12 needs a second call for the link)
--   Utils:GetItemInfo     (link -> name/type/class/...)
--   ExtractItemID         (string.find on a link we already parsed)
-- The table supplies itemID, hyperlink, quality, stackCount, isLocked and
-- isBound directly. See PERF_BASELINE.md for the verified field list.
function BagScanner:ScanSlot(bagID, slot)
    -- Validate parameters to prevent API errors
    if bagID == nil or slot == nil or slot < 1 then
        return nil
    end

    -- Returns nil for empty or out-of-range slots
    local info = C_Container.GetContainerItemInfo(bagID, slot)
    if not info then
        return nil
    end

    local itemLink = info.hyperlink
    local itemID = info.itemID

    -- Static item data comes from C_Item.GetItemInfo via GetItemInfoByID. Pass
    -- the ITEM ID, never the link (GetItemInfo(link) returns nil on this
    -- client; verified by /guda apiprobe, also noted in
    -- Auctionator/AuctionatorCompat.lua).
    --
    -- Tuple positions are C_Item.GetItemInfo's -- see the ORDER table on
    -- Utils:GetItemInfoByID. Note 4=itemLevel here, where the old stock tuple
    -- had minLevel in that slot and no itemLevel at all; iLevel below is
    -- therefore the real item level for the first time.
    local name, iLevel, itemType, itemSubType, itemEquipLoc, classID, subclassID
    if itemID then
        local n, _, _, ilvl, _, typ, sub, _, equip, _, _, cid, scid =
            addon.Modules.Utils:GetItemInfoByID(itemID)
        name, iLevel, itemType, itemSubType, itemEquipLoc = n, ilvl, typ, sub, equip
        classID, subclassID = cid, scid
    end

    -- Use pooled item data table instead of creating new one
    local itemData = AcquireItemData()
    itemData.link = itemLink
    itemData.itemID = itemID
    itemData.texture = info.iconFileID
    itemData.count = info.stackCount or 1
    -- Quality now comes straight from the container info. Vanilla's tuple
    -- quality was unreliable (UI/ItemButton.lua re-derived it from GetItemInfo
    -- for exactly this reason); ClassicAPI's is authoritative.
    itemData.quality = info.quality or 0
    itemData.name = name or info.itemName
    itemData.iLevel = iLevel
    -- class and type both carry the localized class name ("Weapon", "Armor",
    -- "Consumable", "Quest"...). Neither tuple has a separate "category"
    -- field: the stock global put itemType at 5 and itemSubType at 6, and
    -- C_Item.GetItemInfo puts itemType at 6. Every consumer ORs class with
    -- type anyway (CategoryManager.lua:890), so both read itemType.
    itemData.type = itemType
    itemData.class = itemType
    -- classID/subclassID are the locale-independent numeric equivalents, which
    -- the string comparisons above cannot be on a non-enUS client.
    itemData.classID = classID
    itemData.subclassID = subclassID
    -- Override misclassified Quest items (e.g. Juju consumables) to Consumable
    if itemType == "Quest" and itemID and addon.Constants and addon.Constants.QUEST_CATEGORY_EXCLUSIONS then
        if addon.Constants.QUEST_CATEGORY_EXCLUSIONS[itemID] then
            itemData.class = "Consumable"
            itemData.type = "Consumable"
        end
    end
    itemData.subclass = itemSubType
    itemData.equipSlot = itemEquipLoc
    itemData.locked = info.isLocked
    itemData.isBound = info.isBound
    itemData.hasNoValue = info.hasNoValue
    return itemData
end

-- Save current bags to database
function BagScanner:SaveToDatabase()
    local bagData = self:ScanBags()
    addon.Modules.DB:SaveBags(bagData)
    addon:Debug("Bag data saved to database")
    -- (No tooltip cache to clear: Tooltip:ClearCache was a no-op stub and has
    -- been removed. Cross-character counts are read live from the DB.)
end

-- Initialize with event pending tracking
function BagScanner:Initialize()
    local eventFrame = CreateFrame("Frame")
    self.eventFrame = eventFrame

    -- Register bag update events for pending tracking
    eventFrame:RegisterEvent("BAG_UPDATE")
    eventFrame:RegisterEvent("BAG_UPDATE_DELAYED")
    eventFrame:SetScript("OnEvent", function()
        eventPending = true
        -- Mark the specific bag as having changes
        if arg1 then
            if not dirtySlots[arg1] then
                dirtySlots[arg1] = {}
            end
            -- We don't know which slot, so mark entire bag for rescan
            -- by invalidating it
            if bagCache and bagCache[arg1] then
                bagCache[arg1] = nil
            end
        end
    end)

    addon:Debug("Bag scanner initialized with event pending tracking")
end
