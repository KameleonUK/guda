-- Guda Item Detection
-- Centralized item property detection with caching
-- Used by: CategoryManager, SortEngine, QuestItemBar, ItemButton, BagFrame, BankFrame

local addon = Guda

local ItemDetection = {}
addon.Modules.ItemDetection = ItemDetection

--=====================================================
-- Detection Result Caching
-- Caches tooltip scan results to avoid repeated scans
--=====================================================
local detectionCache = {}
local cacheHits = 0
local cacheMisses = 0

-- Clear the entire detection cache (use sparingly - only for major events)
-- For simple item moves, use InvalidateItem() or don't invalidate at all
function ItemDetection:ClearCache()
    detectionCache = {}
    cacheHits = 0
    cacheMisses = 0
end

-- Invalidate a specific item from cache (by itemLink)
-- Use this when a specific item's properties might have changed
function ItemDetection:InvalidateItem(itemLink)
    if itemLink then
        detectionCache[itemLink] = nil
    end
end

-- Invalidate multiple items from cache
-- Use this for batch operations
function ItemDetection:InvalidateItems(itemLinks)
    if itemLinks then
        for _, link in ipairs(itemLinks) do
            if link then
                detectionCache[link] = nil
            end
        end
    end
end

-- Check if we have cached data for an item (useful for debugging)
function ItemDetection:IsCached(itemLink)
    return itemLink and detectionCache[itemLink] ~= nil
end

-- Get cache statistics
function ItemDetection:GetCacheStats()
    local total = cacheHits + cacheMisses
    local hitRate = total > 0 and (cacheHits / total * 100) or 0
    local size = 0
    for _ in pairs(detectionCache) do size = size + 1 end
    return {
        hits = cacheHits,
        misses = cacheMisses,
        total = total,
        hitRate = hitRate,
        size = size,
    }
end

-- Generate cache key for an item
local function GetCacheKey(itemLink)
    if not itemLink then return nil end
    return itemLink
end

--=====================================================
-- Tooltip Scanning Helpers
-- Uses shared tooltip from Utils module
--=====================================================

-- Scan tooltip and return all text lines
local function ScanTooltipLinesInner(bagID, slotID, itemLink)
    -- Use shared tooltip from Utils module
    local tooltip, tooltipName = addon.Modules.Utils:GetScanTooltip()

    -- Ensure tooltip owner is set before each scan
    tooltip:SetOwner(WorldFrame, "ANCHOR_NONE")
    tooltip:ClearLines()

    -- Helper to safely call SetHyperlink (can fail with "Unknown link type")
    local function SafeSetHyperlink(tip, link)
        if not link then return false end
        -- Extract just the item:XXXX portion for SetHyperlink
        local _, _, itemString = string.find(link, "|H(item:[^|]+)|h")
        if itemString then
            local success = pcall(function() tip:SetHyperlink(itemString) end)
            return success
        end
        return false
    end

    -- Set tooltip based on what we have
    if bagID and slotID then
        if bagID == -1 then
            -- Bank main bag: SetInventoryItem doesn't work for bank slots
            -- Use SetHyperlink with the item link instead
            if not SafeSetHyperlink(tooltip, itemLink) then
                return {}
            end
        elseif bagID >= 5 and bagID <= 10 then
            -- Bank bags: Try SetBagItem first, it should work for bank bags
            tooltip:SetBagItem(bagID, slotID)
        else
            -- Regular bags (0-4): SetBagItem works reliably
            tooltip:SetBagItem(bagID, slotID)
        end
    elseif itemLink then
        if not SafeSetHyperlink(tooltip, itemLink) then
            return {}
        end
    else
        return {}
    end

    local lines = {}
    local numLines = tooltip:NumLines() or 0

    for i = 1, numLines do
        local leftLine = getglobal(tooltipName .. "TextLeft" .. i)
        local rightLine = getglobal(tooltipName .. "TextRight" .. i)

        local leftText = leftLine and leftLine:GetText() or ""
        local rightText = rightLine and rightLine:GetText() or ""

        -- Get left text colors (for detecting yellow/green/red text)
        local lr, lg, lb, la = 1, 1, 1, 1
        if leftLine and leftLine.GetTextColor then
            lr, lg, lb, la = leftLine:GetTextColor()
        end

        -- Get right text colors (for detecting red requirements)
        local rr, rg, rb, ra = 1, 1, 1, 1
        if rightLine and rightLine.GetTextColor then
            rr, rg, rb, ra = rightLine:GetTextColor()
        end

        table.insert(lines, {
            left = leftText,
            right = rightText,
            leftLower = leftText and string.lower(leftText) or "",
            rightLower = rightText and string.lower(rightText) or "",
            r = lr, g = lg, b = lb,
            rightR = rr, rightG = rg, rightB = rb,
        })
    end

    return lines
end

-- Instrumented wrapper. ScanTooltipLinesInner has several early returns, so
-- wrapping is safer than trying to close the span at each exit.
--
-- This is THE function the ClassicAPI migration is meant to eliminate: its call
-- count on a cold bag-open is the headline number for Stages 1-2 (see /guda perf).
local function ScanTooltipLines(bagID, slotID, itemLink)
    addon.Perf:Begin("ItemDetection.ScanTooltipLines")
    local lines = ScanTooltipLinesInner(bagID, slotID, itemLink)
    addon.Perf:End("ItemDetection.ScanTooltipLines")
    return lines
end

--=====================================================
-- Core Detection Functions
--=====================================================

-- Fetch the client's cached item record, or nil if it hasn't arrived yet.
--
-- Inventory items are populated by the engine's natural prefetch before
-- PLAYER_ENTERING_WORLD returns (see docs/ClassicAPI.md), so for bag/bank
-- contents this is effectively always a hit. Quest rewards and freshly looted
-- items are the exception; RequestLoadItemDataByID is fire-and-forget and
-- cannot fill the cache for the current frame, so callers must tolerate nil.
local function ItemRecord(itemData)
    local itemID = itemData and (itemData.itemID
                   or (itemData.link and addon.Modules.Utils:ExtractItemID(itemData.link)))
    if not itemID then return nil end

    local data = C_Item.GetItemDataByID(itemID)
    if not data and C_Item.RequestLoadItemDataByID then
        -- Not cached; ask for it. ITEM_DATA_LOAD_RESULT fires when it lands.
        C_Item.RequestLoadItemDataByID(itemID)
    end
    return data
end

-- Does the item have an activatable on-use effect?
--
-- ClassicAPI: useSpellID is the spellID of the first spell slot with
-- trigger == 0 (ON_USE) -- the same value C_Item.GetItemSpell returns.
--
-- Replaces an RGB heuristic that asked whether a tooltip line was "yellowish
-- or greenish" AND contained the substring "use:". That guessed at what the
-- client already knows, broke on any non-enUS client, and broke again if a UI
-- addon restyled tooltip text.
--
-- Returns nil when the record isn't cached, so callers can fall back.
local function DetectQuestUsableFromAPI(itemData)
    local data = ItemRecord(itemData)
    if not data then return nil end
    return data.useSpellID ~= nil
end

-- Is this a permanent enchant (enchanting scroll / vellum)?
--
-- Recipes and enchant scrolls carry their spell with trigger 6 (LEARN_SPELL)
-- rather than 0 (ON_USE), so useSpellID alone does not surface them -- the
-- spells table has to be walked. Replaces matching the word "permanently".
--
-- Returns nil when the record isn't cached.
local function DetectPermanentEnchantFromAPI(itemData)
    local data = ItemRecord(itemData)
    if not data then return nil end

    if type(data.spells) == "table" then
        for _, s in pairs(data.spells) do
            -- trigger 6 == LEARN_SPELL (see docs/ClassicAPI.md spell trigger table)
            if type(s) == "table" and s.trigger == 6 then
                return true
            end
        end
    end
    return false
end

-- Resolve an itemID from itemData without re-parsing the link when possible.
local function ItemIDOf(itemData)
    if not itemData then return nil end
    if itemData.itemID then return itemData.itemID end
    if itemData.link then
        return addon.Modules.Utils:ExtractItemID(itemData.link)
    end
    return nil
end

-- Check if item is a quest item and/or quest starter.
--
-- ClassicAPI: C_Item.GetItemDataByID exposes the client's own item record, so
-- both questions are answered exactly rather than inferred from tooltip text:
--   bindType == 4    -> quest item      (m_bonding, 0=none 1=BoP 2=BoE 3=BoU 4=Quest)
--   startQuest ~= 0  -> begins a quest  (the Quest.dbc row it starts)
--
-- This replaces localized string matching for "quest item", "begins a quest",
-- "starts a quest" and "quest starter" -- which only ever worked on enUS
-- clients -- plus the hand-maintained QUEST_CATEGORY_EXCLUSIONS list, which
-- existed solely to suppress items GetItemInfo misfiled as class "Quest".
--
-- Returns nil,nil when the item is not cached yet, so the caller can fall back
-- rather than treat "unknown" as "not a quest item".
local function DetectQuestItemFromAPI(itemData)
    local itemID = ItemIDOf(itemData)
    if not itemID then return nil, nil end

    local data = C_Item.GetItemDataByID(itemID)
    if not data then
        -- Not cached. Ask for it; a later refresh will get the real answer.
        if C_Item.RequestLoadItemDataByID then
            C_Item.RequestLoadItemDataByID(itemID)
        end
        return nil, nil
    end

    local isQuestStarter = (data.startQuest or 0) ~= 0
    local isQuestItem = (data.bindType == 4) or isQuestStarter
    return isQuestItem, isQuestStarter
end

-- Tooltip fallback, used only when the item record is not cached yet.
local function DetectQuestItem(lines, itemData)
    local isQuestItem = false
    local isQuestStarter = false

    -- Early exit: exclude known non-quest items misclassified by the API
    if itemData and itemData.link and addon.Constants and addon.Constants.QUEST_CATEGORY_EXCLUSIONS then
        local _, _, idStr = string.find(itemData.link, "item:(%d+)")
        if idStr then
            local id = tonumber(idStr)
            if id and addon.Constants.QUEST_CATEGORY_EXCLUSIONS[id] then
                return false, false
            end
        end
    end

    -- Check item category first
    if itemData and itemData.class == "Quest" then
        isQuestItem = true
    end

    -- Scan tooltip for quest-related text
    for _, line in ipairs(lines) do
        local text = line.leftLower

        -- Quest starter patterns (highest priority)
        if string.find(text, "quest starter") or
           string.find(text, "this item begins a quest") or
           string.find(text, "begins a quest") or
           string.find(text, "starts a quest") then
            isQuestItem = true
            isQuestStarter = true
        end

        -- Quest item patterns
        if string.find(text, "quest item") then
            isQuestItem = true
        end
    end

    return isQuestItem, isQuestStarter
end

-- Check if item is junk (poor quality).
--
-- Quality now comes from C_Container.GetContainerItemInfo, which is
-- authoritative, so this is a plain comparison.
--
-- The "White Items as Junk" option and its implementation were removed here.
-- That branch treated white weapons/armor as junk unless they looked special,
-- and decided "special" by scanning the tooltip for yellow "Use:"/"Equip:"
-- lines or any green text -- the last tooltip scan in this file. It also
-- carried a pile of English substring tests ("trinket", "ring", "neck",
-- "mining pick", "skinning knife", "fishing pole", "gnomish army knife")
-- which, like every other string heuristic in this addon, only worked on enUS
-- clients. It defaulted to off.
local function DetectJunk(itemData)
    if not itemData then return false end

    local quality = tonumber(itemData.quality)
    if quality == 0 then
        return true
    end

    -- Fallback for callers that supply a link but no resolved quality
    -- (gray = |cff9d9d9d).
    if quality == nil and itemData.link then
        return string.find(itemData.link, "|cff9d9d9d") ~= nil
    end

    return false
end

-- Check if item is usable for a quest (has yellow "Use:" text related to quest)
local function DetectQuestUsable(lines)
    for _, line in ipairs(lines) do
        -- Check for yellow "Use:" text
        if line.r and line.g and line.b then
            local isYellow = (line.r > 0.9 and line.g > 0.75 and line.b < 0.2)
            if isYellow and line.leftLower and string.find(line.leftLower, "use:") then
                return true
            end
            -- Also check for green "Use:" text (some quest items have green use text)
            local isGreen = (line.r < 0.3 and line.g > 0.9 and line.b < 0.3)
            if isGreen and line.leftLower and string.find(line.leftLower, "use:") then
                return true
            end
        end
    end
    return false
end

-- Debug function to dump tooltip lines for an item
-- Usage: /script Guda.Modules.ItemDetection:DebugTooltip(bagID, slotID)
function ItemDetection:DebugTooltip(bagID, slotID)
    local itemLink = GetContainerItemLink(bagID, slotID)
    if not itemLink then
        addon:Print("No item at " .. bagID .. ":" .. slotID)
        return
    end

    addon:Print("=== Tooltip Debug for " .. bagID .. ":" .. slotID .. " ===")
    local lines = ScanTooltipLines(bagID, slotID, itemLink)
    addon:Print("Total lines: " .. table.getn(lines))

    for i, line in ipairs(lines) do
        local text = line.left or "(no text)"
        local r, g, b = line.r or 0, line.g or 0, line.b or 0
        addon:Print(string.format("[%d] r=%.2f g=%.2f b=%.2f: %s", i, r, g, b, text))
    end
    addon:Print("=== End Tooltip Debug ===")
end

-- NOTE: DetectUnusable / IsRequirementText / IsRedColor and the
-- DURABILITY_TEMPLATE regex used to live here (~100 lines).
--
-- They reconstructed "does the player meet this item's requirements" by
-- scanning the tooltip, reading GetTextColor() on every line, testing whether
-- the RGB was "red enough", and then string-matching the text against every
-- English class and race name to distinguish a real requirement from red
-- flavour text. It was locale-broken by construction (non-enUS clients matched
-- nothing and reported everything usable) and could not detect armor
-- proficiency restrictions at all.
--
-- C_PlayerInfo.CanUseItem answers the question directly. See
-- ItemDetection:IsUnusable below.

--=====================================================
-- Public API - Cached Detection
--=====================================================

-- Get all item properties at once (cached)
-- Returns: { isQuestItem, isQuestStarter, isQuestUsable, isJunk, isPermanentEnchant, isUnusable }
function ItemDetection:GetItemProperties(itemData, bagID, slotID)
    if not itemData then
        return {
            isQuestItem = false,
            isQuestStarter = false,
            isQuestUsable = false,
            isJunk = false,
            isPermanentEnchant = false,
            isUnusable = false,
        }
    end

    local itemLink = itemData.link
    local cacheKey = GetCacheKey(itemLink)

    -- Check cache
    if cacheKey and detectionCache[cacheKey] then
        cacheHits = cacheHits + 1
        return detectionCache[cacheKey]
    end
    cacheMisses = cacheMisses + 1

    -- Tooltip scanning is now LAZY. Every property below is answered from the
    -- client's own item record (C_Item.GetItemDataByID), which for bag/bank
    -- contents is populated before PLAYER_ENTERING_WORLD returns. The tooltip
    -- is scanned only when that record has not arrived yet -- freshly looted
    -- items, quest rewards -- because RequestLoadItemDataByID is asynchronous
    -- and cannot fill the cache for this frame.
    --
    -- This is what removes ~262ms from a cold bag-open: the scan used to run
    -- unconditionally, once per item, to derive properties the client already
    -- knew.
    local lines = nil
    local usedTooltip = false
    local function Lines()
        if not lines then
            usedTooltip = true
            lines = ScanTooltipLines(bagID, slotID, itemLink)
        end
        return lines
    end

    -- Quest item / starter: bindType == 4, startQuest ~= 0
    local isQuestItem, isQuestStarter = DetectQuestItemFromAPI(itemData)
    if isQuestItem == nil then
        isQuestItem, isQuestStarter = DetectQuestItem(Lines(), itemData)
    end

    -- Permanent enchant: a spell slot with trigger 6 (LEARN_SPELL).
    -- Tooltip fallback matches the word "permanently".
    local isPermanentEnchant = DetectPermanentEnchantFromAPI(itemData)
    if isPermanentEnchant == nil then
        isPermanentEnchant = false
        for _, line in ipairs(Lines()) do
            if string.find(line.leftLower, "permanently") then
                isPermanentEnchant = true
                break
            end
        end
    end

    -- Quest usable: has an ON_USE spell
    local isQuestUsable = DetectQuestUsableFromAPI(itemData)
    if isQuestUsable == nil then
        isQuestUsable = DetectQuestUsable(Lines())
    end

    -- Junk: quality alone, no tooltip involved
    local isJunk = DetectJunk(itemData)

    -- Usability: C_PlayerInfo.CanUseItem
    local isUnusable = self:IsUnusable(itemData, bagID, slotID)

    if usedTooltip and addon.DEBUG and table.getn(lines) == 0 then
        addon:Debug("ItemDetection: No tooltip lines for %s (bag=%s, slot=%s)",
            tostring(itemData.name or itemLink), tostring(bagID), tostring(slotID))
    end

    -- Debug: log junk detection for gray items
    if addon.DEBUG then
        local quality = tonumber(itemData.quality)
        local linkHasGray = itemLink and string.find(itemLink, "|cff9d9d9d")
        if quality == 0 or linkHasGray then
            addon:Debug("ItemDetection JUNK: %s quality=%s linkGray=%s isJunk=%s",
                tostring(itemData.name), tostring(quality), tostring(linkHasGray), tostring(isJunk))
        end
    end

    -- Permanent enchants are NOT quest items (even if categorized as Quest)
    if isPermanentEnchant then
        isQuestItem = false
        isQuestStarter = false
        isQuestUsable = false
    end

    local result = {
        isQuestItem = isQuestItem,
        isQuestStarter = isQuestStarter,
        isQuestUsable = isQuestUsable,
        isJunk = isJunk,
        isPermanentEnchant = isPermanentEnchant,
        isUnusable = isUnusable,
    }

    -- Cache only fully-derived results.
    --
    -- If we fell back to the tooltip, the item record had not arrived yet and
    -- the answer is PROVISIONAL. Caching it would freeze that guess forever --
    -- nothing revisits a cache entry, so the real record landing a moment
    -- later would never be consulted. Leaving it uncached costs one repeat
    -- scan on the next refresh, by which time the record is almost certainly
    -- present and the item caches properly.
    if cacheKey and not usedTooltip then
        detectionCache[cacheKey] = result
    end

    return result
end

-- Convenience functions for single property checks
function ItemDetection:IsQuestItem(itemData, bagID, slotID)
    local props = self:GetItemProperties(itemData, bagID, slotID)
    return props.isQuestItem, props.isQuestStarter
end

function ItemDetection:IsQuestStarter(itemData, bagID, slotID)
    local props = self:GetItemProperties(itemData, bagID, slotID)
    return props.isQuestStarter
end

function ItemDetection:IsQuestUsable(itemData, bagID, slotID)
    local props = self:GetItemProperties(itemData, bagID, slotID)
    return props.isQuestUsable
end

function ItemDetection:IsJunk(itemData, bagID, slotID)
    local props = self:GetItemProperties(itemData, bagID, slotID)
    return props.isJunk
end

function ItemDetection:IsPermanentEnchant(itemData, bagID, slotID)
    local props = self:GetItemProperties(itemData, bagID, slotID)
    return props.isPermanentEnchant
end

-- Can the player NOT use this item? (unmet class/race/level/skill requirement)
--
-- ClassicAPI: C_PlayerInfo.CanUseItem checks class, race, level AND skill
-- proficiency. It replaces a tooltip scan that read GetTextColor() per line,
-- tested whether the RGB was "red enough", then string-matched the text
-- against every English class and race name to tell a real requirement from
-- red flavour text. That heuristic was locale-broken by construction and could
-- not see armor-proficiency restrictions at all.
--
-- Verified against the old heuristic across a 78-item inventory: 77 agreed,
-- and the single disagreement was the API being RIGHT -- a Leather helm on a
-- Priest, which the heuristic missed because it has no pattern for "wrong
-- armor subclass for your class". Mail items at minLevel 1 are likewise
-- rejected correctly, which no level comparison could ever catch.
--
-- No cache: this is a cheap synchronous call, unlike the tooltip scan it
-- replaces. Requirements can also change under us (level up, skill learned),
-- and a live call means we never serve a stale verdict.
--
-- IMPORTANT: CanUseItem returns FALSE for items whose data is not yet cached,
-- not nil -- so "unknown" is indistinguishable from "unusable". Tinting on
-- that would make items flash red on a cold cache before their data arrives.
-- Guard by requiring the item's static data to be loaded first.
--
-- bagID/slotID are retained for call-site compatibility but unused: the check
-- is now per-item, not per-slot.
function ItemDetection:IsUnusable(itemData, bagID, slotID)
    local itemID = itemData and itemData.itemID
    if not itemID and itemData and itemData.link then
        itemID = addon.Modules.Utils:ExtractItemID(itemData.link)
    end
    if not itemID then return false end

    -- Item data not loaded yet: CanUseItem would report false regardless, so
    -- report "usable" rather than tinting something we cannot judge.
    if C_Item.IsItemDataCachedByID and not C_Item.IsItemDataCachedByID(itemID) then
        if C_Item.RequestLoadItemDataByID then
            C_Item.RequestLoadItemDataByID(itemID)
        end
        return false
    end

    return C_PlayerInfo.CanUseItem(itemID) == false
end

-- Backwards-compatible alias.
--
-- This used to be a cache-only variant returning nil on a cold cache, so the
-- bag-open layout path could skip tinting rather than block on ~80 tooltip
-- scans. IsUnusable is now a cheap live API call, so there is nothing to defer
-- and no cold-cache penalty -- callers can just use the real check.
function ItemDetection:IsUnusableCached(itemData)
    return self:IsUnusable(itemData)
end

-- Get per-item charges for a slot (e.g. 5 for a Wizard Oil).
--
-- ClassicAPI: C_Container.GetContainerItemCharges replaces a tooltip scan that
-- grepped for "^(%d+) charges?$". No cache is needed -- the call is cheap.
--
-- IMPORTANT semantic difference: the API returns TOTAL uses in the slot, i.e.
-- stackCount * usesPerItem. The UI displays PER-ITEM charges ("x5" on a stack
-- of oils), so divide by the stack size to preserve that. Items without
-- charges report 1 use per item, which we normalise to nil so the overlay
-- stays hidden.
function ItemDetection:GetCharges(itemData, bagID, slotID)
    if not bagID or not slotID then return nil end

    local totalUses = C_Container.GetContainerItemCharges(bagID, slotID)
    if not totalUses then return nil end

    local stack = 1
    local info = C_Container.GetContainerItemInfo(bagID, slotID)
    if info and info.stackCount and info.stackCount > 0 then
        stack = info.stackCount
    end

    local perItem = math.floor(totalUses / stack)
    -- 1 use per item means "not a charged item" -- don't render an overlay.
    if perItem <= 1 then return nil end
    return perItem
end

--=====================================================
-- Initialization
--=====================================================

function ItemDetection:Initialize()
    -- Clear cache when entering world (character switch)
    addon.Modules.Events:Register("PLAYER_ENTERING_WORLD", function()
        self:ClearCache()
    end, "ItemDetection")

    -- No charges cache to invalidate on BAG_UPDATE any more:
    -- C_Container.GetContainerItemCharges is a cheap live read.

    addon:Debug("ItemDetection module initialized")
end
