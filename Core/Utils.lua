-- Guda Utility Functions

local addon = Guda

local Utils = {}
addon.Modules.Utils = Utils

--=============================================================================
-- Timer Frame Pool (prevents memory leaks from temporary timers)
-- Global function so all modules can use it
--=============================================================================
local timerPool = {}
local TIMER_POOL_MAX = 10  -- Limit pool size to prevent unbounded growth

-- Schedule `callback` to run once after `delay` seconds.
--
-- Returns a CANCEL HANDLE: a table with :Cancel() and :IsCancelled(). Callers
-- that may need to abandon a pending step should keep it and cancel rather
-- than relying on a generation counter to make a stale timer inert
-- (Sorting/BagReplacer.lua documents what that cost).
--
-- Built on ClassicAPI's C_Timer.NewTimer, which replaced a hand-rolled pool of
-- OnUpdate frames. Two deliberate differences from calling C_Timer directly:
--
--   1. ERRORS STILL PROPAGATE. C_Timer.After and NewTimer catch errors in the
--      callback and silently swallow them, so a fault inside a timer would
--      vanish -- exactly the failure Core/Events.lua was fixed to stop. We
--      pcall the callback ourselves and hand the error to geterrorhandler()
--      UNCHANGED, so it keeps its "file:line:" prefix and reaches BugSack.
--   2. The return is always a handle, even where C_Timer.After would do, so
--      every call site has the same contract.
function Guda_ScheduleTimer(delay, callback)
    if not callback then return nil end

    local function run()
        -- Pass the error on untouched: BugGrabber keeps a message only when it
        -- starts with "file:line:", so prefixing it loses the location and the
        -- text. See the same reasoning in Core/Events.lua.
        local ok, err = pcall(callback)
        if not ok then
            geterrorhandler()(err)
        end
    end

    if C_Timer and C_Timer.NewTimer then
        return C_Timer.NewTimer(delay, run)
    end

    -- Fallback: a pooled OnUpdate frame, as before. Reached only if the DLL
    -- predates C_Timer; classicapi_check.lua lists C_Timer.NewTimer as
    -- REQUIRED, so in a gated build this should be unreachable.
    local frame = table.remove(timerPool)
    if not frame then
        frame = CreateFrame("Frame")
    end

    local cancelled = false
    local handle = {
        Cancel = function(self) cancelled = true end,
        IsCancelled = function(self) return cancelled end,
    }

    frame.elapsed = 0
    frame.delay = delay
    frame.callback = run
    frame:SetScript("OnUpdate", function()
        this.elapsed = this.elapsed + arg1
        if this.elapsed >= this.delay then
            this:SetScript("OnUpdate", nil)
            this:Hide()
            -- Snapshot the callback BEFORE returning the frame to the pool.
            -- A callback that re-schedules would otherwise re-acquire this very
            -- frame and overwrite this.callback/this.delay while we are still
            -- inside it, so the re-scheduled timer would fire the wrong function.
            local cb = this.callback
            this.callback = nil
            -- Return frame to pool if not full
            if table.getn(timerPool) < TIMER_POOL_MAX then
                table.insert(timerPool, this)
            end
            if cb and not cancelled then cb() end
        end
    end)
    frame:Show()
    return handle
end

--=============================================================================
-- Tooltip Scan Caching
-- Caches results of expensive tooltip scanning operations
--=============================================================================
-- Only two scanners remain, so only two sub-caches are needed.
--
-- Removed: questItem (declared but never read or written, even before the
-- migration), specialText (HasSpecialTooltipText deleted), bindOnEquip and
-- uniqueItem (both now single field reads off the cached item record, which
-- needs no cache of its own).
local tooltipCache = {
    restoreTag = {},      -- GetConsumableRestoreTag results (Food vs Drink)
    fullText = {},        -- GetTooltipText results (full tooltip lowercased, for ~t: search)
}
local tooltipCacheStats = {
    hits = 0,
    misses = 0,
}

-- Clear all tooltip caches
function Utils:ClearTooltipCache()
    tooltipCache.restoreTag = {}
    tooltipCache.fullText = {}
    tooltipCacheStats.hits = 0
    tooltipCacheStats.misses = 0
    addon:Debug("Tooltip cache cleared")
end

-- Get tooltip cache statistics
function Utils:GetTooltipCacheStats()
    local total = tooltipCacheStats.hits + tooltipCacheStats.misses
    local hitRate = total > 0 and (tooltipCacheStats.hits / total * 100) or 0
    return {
        hits = tooltipCacheStats.hits,
        misses = tooltipCacheStats.misses,
        total = total,
        hitRate = hitRate,
    }
end

-- Generate cache key from item link.
-- Returns a NUMBER, matching Utils:ExtractItemID. This previously returned the
-- raw string capture, so the tooltip caches were keyed by "6948" while every
-- other cache used 6948 -- distinct keys for the same item.
local function GetTooltipCacheKey(itemLink)
    if not itemLink then return nil end
    local _, _, itemID = string.find(itemLink, "item:(%d+)")
    return itemID and tonumber(itemID) or nil
end

--=============================================================================
-- Frame Budget System (Baganator-inspired performance optimization)
-- Prevents any single operation from causing frame lag by spreading work
-- across multiple frames when operations exceed a time budget.
--=============================================================================

-- Frame budget configuration
-- One frame at 60fps. This is a *smoothing* budget: work is spread across
-- frames so no single frame stalls. The previous value of 0.1 (100ms) was
-- ~6 frames' worth, i.e. a visible hitch rather than smoothing.
local FRAME_BUDGET_SECONDS = 0.016
local lastEntryTime = 0
local workQueue = {}
local workQueueFrame = nil
local workQueuePaused = false  -- When true, new QueueWork calls enqueue but don't resume processing

-- Report that we're starting work (call at the beginning of expensive operations)
-- This resets the frame budget timer
function Utils:ReportEntry()
    lastEntryTime = GetTime()
end

-- Check if we've exceeded the frame budget
-- Returns true if we should defer remaining work to the next frame
function Utils:CheckTimeout()
    return (GetTime() - lastEntryTime) > FRAME_BUDGET_SECONDS
end

-- Queue work to be executed in the next frame
-- callback: function to call
-- context: optional context/owner for the callback (for debugging/cleanup)
function Utils:QueueWork(callback, context)
    if type(callback) ~= "function" then
        addon:Error("QueueWork: callback must be a function")
        return
    end

    table.insert(workQueue, {callback = callback, context = context or "unknown"})

    -- Create the work queue processor frame if it doesn't exist
    if not workQueueFrame then
        workQueueFrame = CreateFrame("Frame", "Guda_WorkQueueFrame", UIParent)
        workQueueFrame.elapsed = 0
        workQueueFrame:Hide()

        workQueueFrame:SetScript("OnUpdate", function()
            -- Process queued work with frame budget
            Utils:ReportEntry()

            local processedCount = 0
            local maxPerFrame = 50  -- Safety limit to prevent infinite loops

            while table.getn(workQueue) > 0 and processedCount < maxPerFrame do
                -- Check if we've exceeded frame budget
                if Utils:CheckTimeout() then
                    -- Still have work but exceeded budget, continue next frame
                    addon:Debug("Frame budget exceeded, deferring %d items to next frame", table.getn(workQueue))
                    return
                end

                local work = table.remove(workQueue, 1)
                if work and work.callback then
                    local success, err = pcall(work.callback)
                    if not success then
                        addon:Error("QueueWork callback error [%s]: %s", tostring(work.context), tostring(err))
                    end
                end
                processedCount = processedCount + 1
            end

            -- All work done, hide the frame to stop OnUpdate
            if table.getn(workQueue) == 0 then
                workQueueFrame:Hide()
            end
        end)
    end

    -- Show the frame to start processing (unless we're paused — new items
    -- stay in the queue and are drained when ResumeWorkQueue is called).
    if not workQueuePaused then
        workQueueFrame:Show()
    end
end

-- Clear all queued work (useful when frame is hidden)
function Utils:ClearWorkQueue()
    workQueue = {}
    if workQueueFrame then
        workQueueFrame:Hide()
    end
end

-- Pause work queue processing (e.g. during a frame drag). Work stays queued
-- (including items QueueWork'd while paused); call ResumeWorkQueue to drain.
function Utils:PauseWorkQueue()
    workQueuePaused = true
    if workQueueFrame then
        workQueueFrame:Hide()
    end
end

function Utils:ResumeWorkQueue()
    workQueuePaused = false
    if workQueueFrame and table.getn(workQueue) > 0 then
        workQueueFrame:Show()
    end
end

-- Get the number of items in the work queue (for debugging)
function Utils:GetWorkQueueSize()
    return table.getn(workQueue)
end

-- Process items in batches with frame budget awareness
-- items: table of items to process
-- processor: function(item, index) called for each item
-- onComplete: optional function called when all items are processed
-- batchSize: optional number of items to process before checking timeout (default 10)
function Utils:ProcessWithBudget(items, processor, onComplete, batchSize)
    if not items or table.getn(items) == 0 then
        if onComplete then onComplete() end
        return
    end

    batchSize = batchSize or 10
    local index = 1
    local totalItems = table.getn(items)

    local function processNextBatch()
        Utils:ReportEntry()
        local batchCount = 0

        while index <= totalItems and batchCount < batchSize do
            if Utils:CheckTimeout() then
                -- Budget exceeded, queue continuation
                Utils:QueueWork(processNextBatch, "ProcessWithBudget")
                return
            end

            local item = items[index]
            if item then
                local success, err = pcall(processor, item, index)
                if not success then
                    addon:Error("ProcessWithBudget processor error at index %d: %s", index, tostring(err))
                end
            end

            index = index + 1
            batchCount = batchCount + 1
        end

        -- Check if we have more items
        if index <= totalItems then
            -- More items to process, queue next batch
            Utils:QueueWork(processNextBatch, "ProcessWithBudget")
        else
            -- All done
            if onComplete then
                local success, err = pcall(onComplete)
                if not success then
                    addon:Error("ProcessWithBudget onComplete error: %s", tostring(err))
                end
            end
        end
    end

    -- Start processing
    processNextBatch()
end

-- Performance metrics tracking
local performanceStats = {
    budgetExceededCount = 0,
    totalUpdates = 0,
    lastUpdateDuration = 0,
    averageUpdateDuration = 0,
}

--=============================================================================
-- Tagged Profiler (Guda.Perf)
--
-- Baseline instrumentation for the ClassicAPI migration: we need to be able to
-- prove that replacing tooltip scraping with real API calls actually helped,
-- rather than assuming it.
--
-- GetTime() on 1.12 is roughly frame-granular, so an individual call very often
-- measures as 0. Only the AGGREGATES are meaningful -- read `count` and `total`,
-- and treat `max` as indicative only.
--
-- Usage:
--   Guda.Perf:Begin("tag")  ... work ...  Guda.Perf:End("tag")
-- Begin/End nest per-tag via a depth counter, so a recursive or re-entrant
-- function accumulates its outermost span once rather than double-counting.
--=============================================================================
local perfTags = {}
local perfEnabled = true

local Perf = {}
addon.Perf = Perf

-- Clock selection.
--
-- GetTime() only advances ONCE PER FRAME on 1.12, so at 60fps everything it
-- measures quantises to ~16ms. That made short, frequently-called functions
-- unmeasurable: a tag would read 47ms / 62ms / 78ms across three runs of the
-- same code purely from where frame boundaries happened to fall.
--
-- debugprofilestop() gives real sub-frame resolution and exists on this client
-- (BetterCharacterStats and KLHThreatMeter both use it).
--
-- UNITS: despite the name and the usual Blizzard documentation, this client
-- returns NANOSECONDS, not milliseconds. Verified with /guda clockprobe:
--   * raw value ~47,836,760,138 (nanoseconds since client launch)
--   * two back-to-back reads differ by ~180-390 (sub-microsecond, as expected)
--   * a 200k-iteration Lua loop measured 6,198,382 => 6.2ms, plausible
--   * across one GetTime() frame tick (0.016s) it advanced 30,573,608
--     => 30.5ms for a >=16ms frame; same order, GetTime only resolves whole frames
-- Assuming milliseconds reported a bag open as "466,910,076ms".
--
-- Both branches below yield MILLISECONDS so Perf:Print never rescales.
local NS_PER_MS = 1000000
local now
if debugprofilestop then
    debugprofilestart()
    now = function() return debugprofilestop() / NS_PER_MS end
else
    now = function() return GetTime() * 1000 end
end

-- True when timings are frame-quantised and only call counts are trustworthy.
function Perf:IsLowResolution()
    return debugprofilestop == nil
end

function Perf:Begin(tag)
    if not perfEnabled or not tag then return end
    local t = perfTags[tag]
    if not t then
        t = { count = 0, total = 0, max = 0, depth = 0, started = 0 }
        perfTags[tag] = t
    end
    -- Only the outermost Begin starts the clock (re-entrancy guard)
    if t.depth == 0 then
        t.started = now()
    end
    t.depth = t.depth + 1
end

function Perf:End(tag)
    if not perfEnabled or not tag then return end
    local t = perfTags[tag]
    if not t or t.depth == 0 then return end
    t.depth = t.depth - 1
    if t.depth > 0 then return end  -- inner span, outer one is still timing

    local elapsed = now() - t.started
    if elapsed < 0 then elapsed = 0 end
    t.count = t.count + 1
    t.total = t.total + elapsed
    if elapsed > t.max then t.max = elapsed end
end

-- Increment a tag's counter without timing it (for pure call-count metrics)
function Perf:Count(tag)
    if not perfEnabled or not tag then return end
    local t = perfTags[tag]
    if not t then
        t = { count = 0, total = 0, max = 0, depth = 0, started = 0 }
        perfTags[tag] = t
    end
    t.count = t.count + 1
end

function Perf:Reset()
    perfTags = {}
end

function Perf:SetEnabled(enabled)
    perfEnabled = enabled and true or false
end

function Perf:IsEnabled()
    return perfEnabled
end

-- Returns an array of {tag, count, total, max} sorted by total time descending
function Perf:GetSorted()
    local list = {}
    for tag, t in pairs(perfTags) do
        table.insert(list, { tag = tag, count = t.count, total = t.total, max = t.max })
    end
    table.sort(list, function(a, b)
        if a.total == b.total then return a.tag < b.tag end
        return a.total > b.total
    end)
    return list
end

function Perf:Print()
    local list = self:GetSorted()
    if table.getn(list) == 0 then
        addon:Print("No profiler samples recorded. (Perf enabled: %s)", tostring(perfEnabled))
        return
    end
    if self:IsLowResolution() then
        addon:Print("=== Guda Profiler (LOW RES - counts only) ===")
        addon:Print("  debugprofilestop() unavailable; times are frame-quantised.")
    else
        addon:Print("=== Guda Profiler (by total time) ===")
    end
    for _, e in ipairs(list) do
        -- Keep each entry on ONE chat line. Long tags plus wide %-34s padding
        -- wrap in the default chat frame, which splits the tag from its numbers
        -- and makes stage-over-stage comparison unreadable. Drop the module
        -- prefix ("ItemDetection.ScanTooltipLines" -> "ScanTooltipLines") and
        -- pad narrowly instead.
        local short = e.tag
        local _, _, tail = string.find(short, "%.([^%.]+)$")
        if tail then short = tail end
        -- e.total / e.max are ALREADY in milliseconds (see the clock selection
        -- at the top of this section) -- do not rescale. Two decimals because
        -- debugprofilestop resolves well below 1ms.
        addon:Print("  %-20s n=%-5d %8.2fms (max %.2f)",
            short, e.count, e.total, e.max)
    end
end

-- Get the current frame budget setting (in seconds)
function Utils:GetFrameBudget()
    return FRAME_BUDGET_SECONDS
end

-- Set the frame budget (in seconds, min 0.016 = 60fps, max 0.5)
function Utils:SetFrameBudget(seconds)
    if type(seconds) ~= "number" then return end
    FRAME_BUDGET_SECONDS = math.max(0.016, math.min(0.5, seconds))
    addon:Debug("Frame budget set to %.3f seconds", FRAME_BUDGET_SECONDS)
end

-- Record the end of an update cycle for performance tracking
function Utils:RecordUpdateEnd()
    local duration = GetTime() - lastEntryTime
    performanceStats.lastUpdateDuration = duration
    performanceStats.totalUpdates = performanceStats.totalUpdates + 1

    -- Update rolling average
    local alpha = 0.1  -- Smoothing factor
    performanceStats.averageUpdateDuration = performanceStats.averageUpdateDuration * (1 - alpha) + duration * alpha

    if duration > FRAME_BUDGET_SECONDS then
        performanceStats.budgetExceededCount = performanceStats.budgetExceededCount + 1
    end
end

-- Get performance statistics
function Utils:GetPerformanceStats()
    return {
        frameBudget = FRAME_BUDGET_SECONDS,
        lastUpdateDuration = performanceStats.lastUpdateDuration,
        averageUpdateDuration = performanceStats.averageUpdateDuration,
        totalUpdates = performanceStats.totalUpdates,
        budgetExceededCount = performanceStats.budgetExceededCount,
        workQueueSize = table.getn(workQueue),
    }
end

-- Reset performance statistics
function Utils:ResetPerformanceStats()
    performanceStats.budgetExceededCount = 0
    performanceStats.totalUpdates = 0
    performanceStats.lastUpdateDuration = 0
    performanceStats.averageUpdateDuration = 0
end

-- Print current performance statistics (for debugging)
function Utils:PrintPerformanceStats()
    local stats = self:GetPerformanceStats()
    addon:Print(Guda_L["=== Guda Performance Stats ==="])
    addon:Print(Guda_L["Frame Budget: %.0fms"], stats.frameBudget * 1000)
    addon:Print(Guda_L["Last Update: %.1fms"], stats.lastUpdateDuration * 1000)
    addon:Print("Avg Update: %.1fms", stats.averageUpdateDuration * 1000)
    addon:Print(Guda_L["Total Updates: %d"], stats.totalUpdates)
    addon:Print(Guda_L["Budget Exceeded: %d times"], stats.budgetExceededCount)
    addon:Print("Work Queue: %d items", stats.workQueueSize)
end

--=============================================================================
-- SafeCall: Nil-safe module method invocation
-- Replaces verbose nil-checks like:
--   if addon and addon.Modules and addon.Modules.Utils and addon.Modules.Utils.Method then
--       return addon.Modules.Utils:Method(arg1, arg2)
--   end
-- With:
--   return Utils:SafeCall("Utils", "Method", arg1, arg2)
--=============================================================================

-- Call a method on a module safely, returns nil if module/method doesn't exist
-- Parameters:
--   moduleName: Name of the module in addon.Modules (e.g., "Utils", "DB", "BagFrame")
--   methodName: Name of the method to call (e.g., "GetQualityColor", "GetSetting")
--   ...: Arguments to pass to the method
-- Returns: The return value(s) of the method, or nil if not callable
function Utils:SafeCall(moduleName, methodName, ...)
    if not addon or not addon.Modules then
        return nil
    end

    local module = addon.Modules[moduleName]
    if not module then
        return nil
    end

    local method = module[methodName]
    if not method or type(method) ~= "function" then
        return nil
    end

    -- Call method with module as self (for : style calls)
    return method(module, unpack(arg))
end

-- Check if a module method exists without calling it
function Utils:HasMethod(moduleName, methodName)
    if not addon or not addon.Modules then
        return false
    end

    local module = addon.Modules[moduleName]
    if not module then
        return false
    end

    local method = module[methodName]
    return method ~= nil and type(method) == "function"
end

-- Get a module reference safely
function Utils:GetModule(moduleName)
    if not addon or not addon.Modules then
        return nil
    end
    return addon.Modules[moduleName]
end

-- Format money (copper to gold/silver/copper string) - WoW 1.12.1 version
function Utils:FormatMoney(copper, showZero, useColors)
    if not copper or copper == 0 then
        if useColors then
            return "|cFFFFFFFF" .. "0" .. "|r" .. "|cFFEDA55F" .. "c" .. "|r"
        else
            return "0c"
        end
    end

    local gold = math.floor(copper / 10000)
    local silver = math.floor(mod(copper, 10000) / 100)
    local bronze = mod(copper, 100)

    local str = ""

    if useColors then
        -- Colored version for tooltips - white numbers, colored g/s/c letters
        if gold > 0 then
            str = str .. "|cFFFFFFFF" .. gold .. "|r" .. "|cFFFFD700" .. "g" .. "|r "
        end
        if silver > 0 or gold > 0 then
            str = str .. "|cFFFFFFFF" .. silver .. "|r" .. "|cFFC7C7CF" .. "s" .. "|r "
        end
        str = str .. "|cFFFFFFFF" .. bronze .. "|r" .. "|cFFEDA55F" .. "c" .. "|r"
    else
        -- Plain text version
        if gold > 0 then
            str = str .. gold .. "g "
        end
        if silver > 0 or gold > 0 then
            str = str .. silver .. "s "
        end
        str = str .. bronze .. "c"
    end

    return str
end

-- Get item info with caching
local itemCache = {}

-- Extract itemID from itemLink (Lua 5.0 compatible)
-- Returns: itemID as number, or nil if extraction fails
function Utils:ExtractItemID(itemLink)
    if not itemLink then return nil end
    local _, _, itemID = string.find(itemLink, "item:(%d+)")
    return itemID and tonumber(itemID) or nil
end

-- Get item info with error handling (does not cache)
-- Returns C_Item.GetItemInfo's order, truncated at bindType:
--   itemName, itemLink, itemQuality, itemLevel, itemMinLevel, itemType,
--   itemSubType, itemStackCount, itemEquipLoc, itemTexture, itemSellPrice,
--   classID, subclassID, bindType
-- This is NOT the stock GetItemInfo order -- see the ORDER table on
-- Utils:GetItemInfoByID for the side-by-side comparison.
function Utils:GetItemInfoSafe(itemID)
    if not itemID then
        addon:Debug("GetItemInfoSafe: nil itemID")
        return nil
    end

    -- C_Item.GetItemInfo, not the stock global. This is a ClassicAPI-only
    -- build, so there is no reason to keep using the short vanilla tuple --
    -- and the two functions order their fields DIFFERENTLY, which was the
    -- source of a real bug (retail-shaped indices read off the stock global).
    -- See the ORDER note on Utils:GetItemInfoByID below.
    local itemName, itemLink, itemQuality, itemLevel, itemMinLevel, itemType,
          itemSubType, itemStackCount, itemEquipLoc, itemTexture, itemSellPrice,
          classID, subclassID, bindType = C_Item.GetItemInfo(itemID)

    if not itemName then
        addon:Debug("GetItemInfoSafe: C_Item.GetItemInfo failed for itemID %d", itemID)
        return nil
    end

    return itemName, itemLink, itemQuality, itemLevel, itemMinLevel, itemType,
           itemSubType, itemStackCount, itemEquipLoc, itemTexture, itemSellPrice,
           classID, subclassID, bindType
end

-- Get item info by itemID, cached.
--
-- Preferred entry point. Keying the cache on the numeric itemID rather than on
-- the full link means enchanted/suffixed variants of the same item share one
-- entry instead of each allocating their own -- the old link-keyed itemCache
-- grew unbounded for the whole session.
--
-- ORDER: this returns C_Item.GetItemInfo's order, which is NOT the stock
-- GetItemInfo order. C_Item.GetItemInfo inserts itemLevel at position 4, so
-- from 5 onwards the stock tuple sits ONE POSITION EARLIER. It is not a swap
-- of two fields; it is a shift, and it is a bug magnet. Spelled out:
--
--   #   C_Item.GetItemInfo (this)   stock GetItemInfo (10 returns)
--   1   name                        itemName
--   2   link                        itemString
--   3   quality                     itemQuality
--   4   itemLevel                   itemMinLevel    <-- stock has NO itemLevel
--   5   itemMinLevel                itemType
--   6   itemType                    itemSubType
--   7   itemSubType                 itemStackCount
--   8   itemStackCount              itemEquipLoc
--   9   itemEquipLoc                itemTexture
--  10   itemTexture                 itemValue (sellPrice)
--  11   sellPrice                   (absent)
--  12   classID                     (absent)
--  13   subclassID                  (absent)
--  14   bindType                    (absent)
--
-- Neither tuple has a separate "category" field: the localized class name is
-- itemType (6 here, 5 in the stock global).
--
-- Positions 12-14 are the locale-independent numeric class IDs and the bind
-- type; they are the reason this build uses C_Item.GetItemInfo rather than the
-- short stock tuple. Fields 15-18 (expansionID, setID, isCraftingReagent,
-- itemDescription) are not cached: on this client the first three are
-- constants and the description is unused.
--
-- Sources: the stock order is the Turtle WoW API documentation for
-- GetItemInfo (itemValue added in 1.18.1); the 18-value order is the
-- ClassicAPI reference, section C_Item.GetItemInfo.
--
-- NOTE: PERF_BASELINE.md's "Turtle 11-tuple" (itemCategory at 5, texture at 9,
-- equipLoc at 10) is WRONG on two counts -- there is no itemCategory, and
-- equipLoc/texture are at 8/9, not 9/10. Do not use it as a reference.
function Utils:GetItemInfoByID(itemID)
    if not itemID then return nil end

    local cached = itemCache[itemID]
    if cached then
        return cached[1], cached[2], cached[3], cached[4], cached[5], cached[6],
               cached[7], cached[8], cached[9], cached[10], cached[11],
               cached[12], cached[13], cached[14]
    end

    local itemName, retLink, itemQuality, itemLevel, itemMinLevel, itemType,
          itemSubType, itemStackCount, itemEquipLoc, itemTexture, itemSellPrice,
          classID, subclassID, bindType = self:GetItemInfoSafe(itemID)

    if itemName then
        itemCache[itemID] = {itemName, retLink, itemQuality, itemLevel, itemMinLevel,
                             itemType, itemSubType, itemStackCount, itemEquipLoc,
                             itemTexture, itemSellPrice, classID, subclassID, bindType}
        return itemName, retLink, itemQuality, itemLevel, itemMinLevel, itemType,
               itemSubType, itemStackCount, itemEquipLoc, itemTexture, itemSellPrice,
               classID, subclassID, bindType
    end

    return nil
end

-- Get item info from a link (compatibility wrapper).
--
-- Kept for the call sites that only ever have a link (mail, merchant, chat
-- hyperlinks). Where a bag/slot is available prefer GetItemInfoByID with the
-- itemID from C_Container.GetContainerItemInfo -- it skips this parse entirely.
--
-- NOTE: this must extract the ID first. GetItemInfo(link) returns nil on this
-- client; it resolves by numeric itemID or name only.
function Utils:GetItemInfo(itemLink)
    if not itemLink then return nil end
    local itemID = self:ExtractItemID(itemLink)
    if not itemID then return nil end
    return self:GetItemInfoByID(itemID)
end

-- Create a single shared tooltip for all scanning operations
-- This tooltip is used by: Utils, ItemDetection, SortEngine
local scanTooltip = CreateFrame("GameTooltip", "GudaScanTooltip", nil, "GameTooltipTemplate")
scanTooltip:SetOwner(WorldFrame, "ANCHOR_NONE")
local SCAN_TOOLTIP_NAME = "GudaScanTooltip"

--=============================================================================
-- Scan instrumentation.
--
-- Every tooltip scan in the addon -- from Utils, ItemDetection, SortEngine and
-- QuestItemBar alike -- goes through this one tooltip object, so wrapping its
-- setters here counts ALL of them in a single place. This is the number the
-- ClassicAPI migration is judged on; see /guda scans.
--
-- Cost note: it is the SetBagItem/SetHyperlink call that is expensive (it can
-- block 50-500ms on an uncached item), not reading the resulting FontStrings,
-- which is why the counters live on the setters.
--=============================================================================
do
    local function wrapSetter(name, tag)
        if not scanTooltip[name] then return end

        -- Resolve the method through the GameTooltip metatable at CALL time
        -- rather than capturing it now.
        --
        -- Core/Tooltip.lua replaces GameTooltip.SetBagItem/SetHyperlink later in
        -- the load order, and GudaScanTooltip inherits those shared methods.
        -- Capturing the current value here would store the pre-hook function on
        -- this instance, permanently shadowing Tooltip.lua's version for the scan
        -- tooltip -- notably its SetHyperlink wrapper, which strips the |H...|h
        -- decoration the native call rejects. Late binding keeps whatever hook
        -- chain is in effect, so this stays pure instrumentation.
        --
        -- Called with an explicit self because GameTooltip[name] is the shared
        -- method, not a bound closure.
        --
        -- Count, not Begin/End: SetHyperlink raises on an unknown link type
        -- (ItemDetection's SafeSetHyperlink pcalls it to detect exactly that),
        -- and a Begin/End pair around a throwing call would leak an open span.
        -- Count is the metric that matters anyway -- scans eliminated per stage.
        -- For duration, read the enclosing ItemDetection.ScanTooltipLines tag.
        scanTooltip[name] = function(self, a1, a2, a3, a4)
            addon.Perf:Count(tag)
            return GameTooltip[name](self, a1, a2, a3, a4)
        end
    end

    wrapSetter("SetBagItem",       "TooltipScan.SetBagItem")
    wrapSetter("SetHyperlink",     "TooltipScan.SetHyperlink")
    wrapSetter("SetInventoryItem", "TooltipScan.SetInventoryItem")
end

-- Public getter for the shared scan tooltip (used by ItemDetection, SortEngine)
function Utils:GetScanTooltip()
    return scanTooltip, SCAN_TOOLTIP_NAME
end

-- Get item link from mailbox attachment (WoW 1.12.1 workaround)
function Utils:GetInboxItemLink(index, itemIndex)
    -- Try global function first (if it exists on this server/version)
    if GetInboxItemLink then
        -- Turtle WoW might support (index, itemIndex) for multiple attachments
        local link = GetInboxItemLink(index, itemIndex or 1)
        if link then return link end
        
        -- Fallback to single argument if that failed
        link = GetInboxItemLink(index)
        if link then return link end
    end

    -- In 1.12.1, GameTooltip:GetHyperlink() does not exist.
    -- Let's try to use GetItemInfo(name) as the primary way.
    local name, texture, count, quality = GetInboxItem(index, itemIndex or 1)
    if name then
        -- NOTE: the stock global, deliberately. C_Item.GetItemInfo does not accept
        -- an item NAME (no name -> ID resolver exists), and a name is all we have
        -- here. Positions 1 and 2 are name and link in both tuples, so this is
        -- safe as written.
        local itemName, link = GetItemInfo(name)
        if link then
            return link
        end
    end
    
    return nil
end

-- Get quality color
function Utils:GetQualityColor(quality)
    local color = addon.Constants.QUALITY_COLORS[quality] or addon.Constants.QUALITY_COLORS[1]
    return color.r, color.g, color.b
end

-- Extract RGB color from an item link's |cffRRGGBB prefix (the title color)
-- Returns r, g, b (0-1 floats) or nil if no color found
function Utils:GetLinkColor(itemLink)
    if not itemLink then return nil end
    -- Lua 5.0: use string.find with captures instead of string.match
    local _, _, hex = string.find(itemLink, "|c(%x%x%x%x%x%x%x%x)")
    if not hex then return nil end
    -- hex is AARRGGBB
    local r = tonumber(string.sub(hex, 3, 4), 16) / 255
    local g = tonumber(string.sub(hex, 5, 6), 16) / 255
    local b = tonumber(string.sub(hex, 7, 8), 16) / 255
    return r, g, b
end

-- Create colored text
function Utils:ColorText(text, r, g, b)
    local red = math.floor(r * 255)
    local green = math.floor(g * 255)
    local blue = math.floor(b * 255)
    return string.format("|cFF%02X%02X%02X%s|r", red, green, blue, text)
end

-- Deep copy table
function Utils:DeepCopy(orig)
    local orig_type = type(orig)
    local copy
    if orig_type == 'table' then
        copy = {}
        for orig_key, orig_value in next, orig, nil do
            copy[Utils:DeepCopy(orig_key)] = Utils:DeepCopy(orig_value)
        end
        setmetatable(copy, Utils:DeepCopy(getmetatable(orig)))
    else
        copy = orig
    end
    return copy
end

-- Class colors (cached at module level to avoid table creation per call)
local CLASS_COLORS = {
    WARRIOR = {r = 0.78, g = 0.61, b = 0.43},
    PALADIN = {r = 0.96, g = 0.55, b = 0.73},
    HUNTER = {r = 0.67, g = 0.83, b = 0.45},
    ROGUE = {r = 1.00, g = 0.96, b = 0.41},
    PRIEST = {r = 1.00, g = 1.00, b = 1.00},
    SHAMAN = {r = 0.00, g = 0.44, b = 0.87},
    MAGE = {r = 0.41, g = 0.80, b = 0.94},
    WARLOCK = {r = 0.58, g = 0.51, b = 0.79},
    DRUID = {r = 1.00, g = 0.49, b = 0.04},
    _default = {r = 0.5, g = 0.5, b = 0.5},
}

-- Get class color (uses cached table)
function Utils:GetClassColor(class)
    return CLASS_COLORS[class] or CLASS_COLORS._default
end

-- Format time ago
function Utils:FormatTimeAgo(timestamp)
    local diff = time() - timestamp
    if diff < 60 then
        return "Just now"
    elseif diff < 3600 then
        return math.floor(diff / 60) .. "m ago"
    elseif diff < 86400 then
        return math.floor(diff / 3600) .. "h ago"
    else
        return math.floor(diff / 86400) .. "d ago"
    end
end

-- Create hidden tooltip for scanning (only once)
local function GetScanTooltip()
    return scanTooltip
end

-- Helper: Check if a color is yellow/gold (Use:, Equip:, Chance on hit: effects)
-- Yellow in WoW tooltips can be various shades:
--   Gold: RGB ~(1, 0.82, 0) or (255, 209, 0)
--   Yellow: RGB ~(1, 1, 0)
--   Light gold: RGB ~(1, 0.85, 0.1)
local function IsYellowColor(r, g, b)
    if not r or not g or not b then return false end
    -- Yellow/Gold: high red (>0.8), medium-high green (>0.5), low blue (<0.4)
    return r > 0.8 and g > 0.5 and b < 0.4
end

-- Helper: Check if a color is green (set bonuses, special properties)
-- Green in WoW tooltips is typically RGB ~(0, 1, 0) or (0.12, 1, 0)
local function IsGreenColor(r, g, b)
    if not r or not g or not b then return false end
    -- Green: low red (<0.4), high green (>0.7), low blue (<0.4)
    return r < 0.4 and g > 0.7 and b < 0.4
end

-- Fast pattern lookup table for special text detection (Lua 5.0 optimized)
-- Uses prefix-based lookup to avoid iterating all patterns
local SPECIAL_TEXT_PREFIXES = {
    ["use"] = true,      -- use:, use :
    ["equ"] = true,      -- equip:, equip :
    ["cha"] = true,      -- chance on hit, chance to
    ["inc"] = true,      -- increases
    ["imp"] = true,      -- improves
    ["res"] = true,      -- restores, resistance
    ["reg"] = true,      -- regenerate
    ["gen"] = true,      -- generates
    ["abs"] = true,      -- absorbs
    ["red"] = true,      -- reduces
    ["gra"] = true,      -- grants
    ["giv"] = true,      -- gives
    ["tea"] = true,      -- teaches
    ["lea"] = true,      -- learn
    ["cre"] = true,      -- creates
    ["sum"] = true,      -- summons
    ["tel"] = true,      -- teleports
    ["ope"] = true,      -- opens
    ["act"] = true,      -- activates
    ["arm"] = true,      -- armor
    ["dam"] = true,      -- damage
    ["hea"] = true,      -- healing, health
    ["man"] = true,      -- mana
    ["spi"] = true,      -- spirit
    ["int"] = true,      -- intellect
    ["sta"] = true,      -- stamina
    ["str"] = true,      -- strength
    ["agi"] = true,      -- agility
}

-- Full patterns for validation after prefix match (only checked if prefix matches)
local SPECIAL_TEXT_PATTERNS = {
    "use:", "equip:", "chance on", "chance to",
    "increases", "improves", "restores", "regenerate", "generates",
    "absorbs", "reduces", "grants", "gives", "teaches", "learn",
    "creates", "summons", "teleports", "opens", "activates",
    "resistance", "armor", "damage", "healing", "mana", "health",
    "spirit", "intellect", "stamina", "strength", "agility",
}

-- Fast check if text contains special patterns (uses prefix lookup first)
local function HasSpecialTextPattern(textLower)
    -- Quick prefix check (3 chars) to avoid full pattern scan
    local prefix = string.sub(textLower, 1, 3)
    if not SPECIAL_TEXT_PREFIXES[prefix] then
        return false
    end
    -- Prefix matched - do full pattern check
    for _, pattern in ipairs(SPECIAL_TEXT_PATTERNS) do
        if string.find(textLower, pattern) then
            return true
        end
    end
    return false
end


-- Check if an item is a quest item by scanning its tooltip (internal helper)
-- Returns: isQuestItem, isQuestStarter
local function ScanTooltipForQuest(tooltip, tooltipName)
    local isQuestItem = false
    local isQuestStarter = false

    for i = 1, tooltip:NumLines() do
        local line = getglobal(tooltipName .. "TextLeft" .. i)
        if line then
            local text = line:GetText()
            if text then
                local tl = string.lower(text)
                -- Check for quest starter patterns first
                if string.find(tl, "quest starter") or
                   string.find(tl, "this item begins a quest") or
                   string.find(tl, "starts a quest") then
                    isQuestItem = true
                    isQuestStarter = true
                    break
                -- Check for regular quest item patterns
                elseif string.find(tl, "quest item") or
                       string.find(tl, "manual") then
                    isQuestItem = true
                    -- Don't break, might still find a quest starter pattern
                end
            end
        end
    end

    return isQuestItem, isQuestStarter
end

-- Check if item has "Permanently..." text (enchanting scrolls/vellums)
-- These should NOT be considered quest items even if they have Quest category
local function IsPermanentEnchantItem(tooltip, tooltipName)
    if not tooltip then return false end
    local numLines = tooltip:NumLines() or 0
    for i = 1, numLines do
        local line = getglobal(tooltipName .. "TextLeft" .. i)
        if line then
            local text = line:GetText()
            if text then
                local tl = string.lower(text)
                if string.find(tl, "permanently") then
                    return true
                end
            end
        end
    end
    return false
end

-- Consolidated quest item detection function
-- Handles tooltip scanning, category checks, equipment filtering, and QuestItemsDB lookup
-- Parameters:
--   bagID, slotID: Required for tooltip scanning (can be nil for other char items)
--   itemData: Optional item data table with link, class/category, type fields
--   isOtherChar: Boolean, true if checking an item from another character's saved data
--   isBank: Boolean, true if the item is in the bank
-- Returns: isQuestItem (boolean), isQuestStarter (boolean)
function Utils:IsQuestItem(bagID, slotID, itemData, isOtherChar, isBank)
    bagID = tonumber(bagID)
    slotID = tonumber(slotID)

    local isQuestItem = false
    local isQuestStarter = false

    -- Get item link and category info
    local itemLink = itemData and itemData.link
    local itemCategory = itemData and (itemData.class or itemData.category) or ""
    local itemType = itemData and itemData.type or ""
    local itemID

    -- For live items, query the link directly
    if not isOtherChar and bagID and slotID then
        itemLink = GetContainerItemLink(bagID, slotID)
    end

    if itemLink then
        itemID = self:ExtractItemID(itemLink)
        if itemID then
            -- C_Item.GetItemInfo order: 6 = itemType. The stock global had
            -- itemType at 5 and itemSubType at 6 (it has no itemLevel, so
            -- everything from 5 on sits one position earlier). There is no
            -- separate "category" field in either tuple, so category and
            -- type both take itemType.
            local _, _, _, _, _, typ = self:GetItemInfoSafe(itemID)
            itemCategory = typ or itemCategory
            itemType = typ or itemType
        end
    end

    -- Primary source: the client's own item record.
    --
    -- bindType == 4 means Quest, startQuest is the Quest.dbc row this item
    -- begins. Exact, locale-independent, and no tooltip involved. This
    -- replaced up to TWO tooltip scans per item (one to rule out enchant
    -- scrolls, one for quest-starter text) in a function that had no cache.
    local itemRecord = itemID and C_Item.GetItemDataByID(itemID) or nil
    if itemRecord then
        local starter = (itemRecord.startQuest or 0) ~= 0
        if itemRecord.bindType == 4 or starter then
            return true, starter
        end
        -- Record says it is not a quest item. Fall through only to the
        -- faction-specific override list below, never to a tooltip.
        isQuestItem = false
        isQuestStarter = false
    elseif itemID and C_Item.RequestLoadItemDataByID then
        -- Not cached yet; ask for it. Falls through to the tooltip path
        -- below so this frame still gets an answer.
        C_Item.RequestLoadItemDataByID(itemID)
    end

    -- Early exit: exclude known non-quest items that the API misclassifies as "Quest"
    if itemID and addon.Constants and addon.Constants.QUEST_CATEGORY_EXCLUSIONS and addon.Constants.QUEST_CATEGORY_EXCLUSIONS[itemID] then
        return false, false
    end

    -- Check if item is equipment (should not be classified as quest unless explicitly Quest category)
    local isEquipment = (itemCategory == "Weapon" or itemCategory == "Armor" or
                         itemType == "Weapon" or itemType == "Armor")
    local isQuestCategory = (itemCategory == "Quest" or itemType == "Quest")

    -- Fallback below runs only while the item record is still loading.
    local recordMissing = (itemRecord == nil)

    -- Priority 1: If explicitly categorized as Quest, check if it's actually an enchant item first
    if recordMissing and isQuestCategory then
        -- Check tooltip for "Permanently" (enchanting scrolls should not be quest items)
        if not isOtherChar and bagID and slotID then
            local tooltip = GetScanTooltip()
            tooltip:ClearLines()
            tooltip:SetBagItem(bagID, slotID)
            if IsPermanentEnchantItem(tooltip, "GudaScanTooltip") then
                return false, false  -- Not a quest item, it's an enchant scroll
            end
            -- Also scan for quest starter text
            local _, starterDetected = ScanTooltipForQuest(tooltip, "GudaScanTooltip")
            return true, starterDetected
        end
        return true, false
    end

    -- Priority 2: Tooltip scanning for current character items
    if recordMissing and not isOtherChar and bagID and slotID then
        local tooltip = GetScanTooltip()
        tooltip:ClearLines()

        -- Handle bank items differently
        if isBank and bagID == -1 then
            if tooltip.SetInventoryItem then
                tooltip:SetInventoryItem("player", 39 + slotID)
            else
                tooltip:SetBagItem(bagID, slotID)
            end
        else
            tooltip:SetBagItem(bagID, slotID)
        end

        isQuestItem, isQuestStarter = ScanTooltipForQuest(tooltip, "GudaScanTooltip")

        -- Filter out equipment that has quest-like text but isn't categorized as Quest
        if isQuestItem and isEquipment and not isQuestCategory then
            isQuestItem = false
            isQuestStarter = false
        end
    end

    -- Priority 3: Check QuestItemsDB for known faction-specific quest items.
    -- Retained: this is a hand-maintained list of items whose records do not
    -- carry the quest bind type but which are quest items in practice.
    if not isQuestItem and itemID and addon.IsQuestItemByID then
        local playerFaction = UnitFactionGroup("player")
        if addon:IsQuestItemByID(itemID, playerFaction) then
            isQuestItem = true
        end
    end

    return isQuestItem, isQuestStarter
end

-- Legacy compatibility wrapper - keep the old function name working
function Utils:IsQuestItemTooltip(bagID, slotID)
    local isQuest, _ = self:IsQuestItem(bagID, slotID, nil, false, false)
    return isQuest
end

-- Check if an item is poor (gray) quality.
--
-- Was: open a tooltip on the slot and look for the |cff9d9d9d colour code in
-- line 1. Now reads quality straight from the container info, falling back to
-- the link's colour code for saved/other-character items that have no slot.
function Utils:IsItemGrayTooltip(bagID, slotID, itemLink)
    -- Check link first if provided (works for other characters too)
    if itemLink and string.find(itemLink, "|cff9d9d9d") then
        return true
    end

    if not bagID or not slotID then return false end

    local info = C_Container.GetContainerItemInfo(bagID, slotID)
    return (info and info.quality == 0) or false
end

-- Get bag slot count
function Utils:GetBagSlotCount(bagID)
    if bagID == -1 then
        -- Bank has 24 slots in vanilla
        return 24
    elseif bagID == -2 then
        -- Keyring - vanilla WoW has 12-32 slots depending on version
        local slots = GetContainerNumSlots(bagID)
        if not slots or slots == 0 then
            -- Fallback: keyring typically has 12 slots in vanilla
            return 12
        end
        return slots
    else
        return GetContainerNumSlots(bagID) or 0
    end
end

-- Check if bag is valid
function Utils:IsBagValid(bagID)
    if bagID == 0 or bagID == -1 or bagID == -2 then
        return true
    end
    local slots = GetContainerNumSlots(bagID)
    return (slots and slots > 0) and true or false
end

-- Truncate text to length
function Utils:TruncateText(text, maxLen)
    if not text then return "" end
    if string.len(text) <= maxLen then
        return text
    end
    return string.sub(text, 1, maxLen - 3) .. "..."
end

-- Returns: "soul", "herb", "enchant", "quiver", "ammo", or nil
-- This is the consolidated bag type detection function with tooltip fallback
-- =============================================================================
-- Locale-independent type resolution
-- =============================================================================
-- WoW's GetItemInfo returns LOCALIZED type/subtype strings ("Quiver" on enUS,
-- "箭袋" on zhCN, etc.). We resolve the local-client strings at runtime by
-- querying a few reference itemIDs that exist in every WoW 1.12 client, so
-- the rest of the code can match against the local language without hardcoding.
local localizedProjectiles = {}  -- localized subType (any case) -> "arrow"/"bullet"
local localizedTypesResolved = false

-- Locale-specific subType strings live in Localization.lua (Guda_LSubtypes).
-- Avoids GetItemInfo cache cold-start: lookups are pure table reads, populated
-- once on first use from the current client locale (with enUS as a fallback).
local function ResolveLocalizedTypes()
    if localizedTypesResolved then return end
    if not Guda_LSubtypes then return end
    local clientLocale = (GetLocale and GetLocale()) or "enUS"
    local map = Guda_LSubtypes[clientLocale] or Guda_LSubtypes.enUS
    local en  = Guda_LSubtypes.enUS or {}
    -- Merge enUS first (so English clients on a partial locale still work),
    -- then the active locale on top.
    local sources = { en, map }
    for i = 1, 2 do
        local src = sources[i]
        if src then
            -- Bag-type name resolution removed: bag families now come from the
            -- BagFamily bitmask (Utils:GetBagFamily), which is already
            -- locale-independent. Projectile types still need this mapping.
            if src.arrow   then localizedProjectiles[src.arrow]  = "arrow"  end
            if src.bullet  then localizedProjectiles[src.bullet] = "bullet" end
        end
    end
    localizedTypesResolved = true
end

--=============================================================================
-- Specialized bag families
--
-- ClassicAPI reports bag/item families as a bitmask: `1 << (familyID - 1)`.
-- Both C_Item.GetItemFamily(itemID) and the second return of
-- C_Container.GetContainerNumFreeSlots(bagID) use this SAME encoding, so an
-- item fits a bag iff their families intersect (see docs/ClassicAPI.md).
--
-- This replaced a tooltip scan that grepped bag names for "soul bag", "herb
-- bag", "quiver", "ammo pouch". That was uncached, ran per-bag on every full
-- scan (and up to 4x per bag in BankScanner), and only worked on enUS clients
-- -- on any other locale every bag read as "regular", so the sorter would
-- happily plan illegal moves into a soul bag.
--
-- Turtle adds four custom families beyond retail's vanilla set. Their bit
-- values collide with retail's meanings for Gem/Mining bags, which is
-- harmless here because we only ever compare Turtle items against Turtle bags
-- -- do NOT "correct" these to retail's numbering.
--=============================================================================
local BAG_FAMILY_QUIVER   = 1      -- 0x001  arrows
local BAG_FAMILY_AMMO     = 2      -- 0x002  bullets
local BAG_FAMILY_SOUL     = 4      -- 0x004  soul shards
local BAG_FAMILY_HERB     = 32     -- 0x020
local BAG_FAMILY_ENCHANT  = 64     -- 0x040
local BAG_FAMILY_ENGINEER = 128    -- 0x080
local BAG_FAMILY_KEYRING  = 256    -- 0x100
local BAG_FAMILY_MEAT     = 512    -- 0x200  Turtle
local BAG_FAMILY_FISH     = 1024   -- 0x400  Turtle
local BAG_FAMILY_LEATHER  = 2048   -- 0x800  Turtle
local BAG_FAMILY_MINING   = 4096   -- 0x1000 Turtle

-- Bitmask -> the string names the rest of the addon already branches on.
-- Kept as strings so the ~19 existing call sites are unchanged; the bitmask
-- is the source of truth and is exposed separately via GetBagFamily.
local BAG_FAMILY_NAMES = {
    [BAG_FAMILY_QUIVER]   = "quiver",
    [BAG_FAMILY_AMMO]     = "ammo",
    [BAG_FAMILY_SOUL]     = "soul",
    [BAG_FAMILY_HERB]     = "herb",
    [BAG_FAMILY_ENCHANT]  = "enchant",
    [BAG_FAMILY_ENGINEER] = "engineering",
    [BAG_FAMILY_MEAT]     = "meat",
    [BAG_FAMILY_FISH]     = "fish",
    [BAG_FAMILY_LEATHER]  = "leather",
    [BAG_FAMILY_MINING]   = "mining",
}

-- Raw BagFamily bitmask for a bag, or 0 for general-purpose / unknown.
--
-- GetContainerNumFreeSlots only answers for bags 0-4; bank bags and the
-- keyring return (0, 0) from it, so those resolve via the bag item instead.
function Utils:GetBagFamily(bagID)
    if bagID == nil or bagID == 0 then
        return 0  -- backpack is always general-purpose
    end

    if bagID >= 1 and bagID <= 4 then
        local _, family = C_Container.GetContainerNumFreeSlots(bagID)
        if family and family ~= 0 then
            return family
        end
        -- fall through: derive from the bag item if the slot reported nothing
    end

    -- Bank bags, keyring, or a bag whose family the container call didn't give.
    local invSlot = ContainerIDToInventoryID(bagID)
    if not invSlot then return 0 end
    local link = GetInventoryItemLink("player", invSlot)
    if not link then return 0 end
    local itemID = self:ExtractItemID(link)
    if not itemID then return 0 end

    return C_Item.GetItemFamily(itemID) or 0
end

-- Named bag type ("soul", "herb", "quiver", ...), or nil for general-purpose.
function Utils:GetSpecializedBagType(bagID)
    -- Keyring reports the keyring family; callers treat it as its own thing.
    if bagID == 0 or bagID == -1 or bagID == -2 then
        return nil
    end

    local family = self:GetBagFamily(bagID)
    if not family or family == 0 then
        return nil
    end
    return BAG_FAMILY_NAMES[family]
end

-- Simple helper to check if a bag is of a specific type
function Utils:IsBagType(bagID, bagType)
    return self:GetSpecializedBagType(bagID) == bagType
end

-- Convenience wrappers for common bag type checks
function Utils:IsAmmoQuiverBag(bagID)
    local bagType = self:GetSpecializedBagType(bagID)
    return bagType == "quiver" or bagType == "ammo"
end

function Utils:IsHerbBag(bagID)
    return self:IsBagType(bagID, "herb")
end

function Utils:IsSoulBag(bagID)
    return self:IsBagType(bagID, "soul")
end

-- Get container priority for sorting (higher = more important)
--
-- Any specialized bag outranks a general-purpose one: its slots can only hold
-- one family, so filling them first leaves the flexible slots free. The
-- Turtle-only families (meat/fish/leather/mining) are grouped with the other
-- profession bags rather than falling through to "regular", which is what
-- happened while bag types were derived from English tooltip strings.
function Utils:GetContainerPriority(bagID)
    local bagType = self:GetSpecializedBagType(bagID)
    if bagType == "enchant" then
        return 50
    elseif bagType == "herb" then
        return 45
    elseif bagType == "soul" then
        return 40
    elseif bagType == "engineering" or bagType == "meat" or bagType == "fish"
        or bagType == "leather" or bagType == "mining" then
        return 35
    elseif bagType == "quiver" then
        return 30
    elseif bagType == "ammo" then
        return 20
    else
        return 10  -- Regular bag
    end
end

-- Soul Shard item ID
local SOUL_SHARD_ID = 6265

-- Check if item is a Soul Shard
function Utils:IsSoulShard(itemLink)
    if not itemLink then return false end
    local itemID = self:ExtractItemID(itemLink)
    return itemID == SOUL_SHARD_ID
end

-- Extract hyperlink from item link for tooltip scanning
local function ExtractHyperlink(itemLink)
    if not itemLink then return nil end
    local _, _, hyperlink = string.find(itemLink, "|H(.+)|h")
    return hyperlink
end

-- Detect if a consumable has 'Use: Restores' or mentions 'while eating'/'while drinking'
function Utils:GetConsumableRestoreTag(bagID, slotID, itemLink)
    if not bagID or not slotID then return nil end

    -- Get item link for cache key if not provided
    local cacheLink = itemLink or GetContainerItemLink(bagID, slotID)

    -- Check cache first
    local cacheKey = GetTooltipCacheKey(cacheLink)
    if cacheKey and tooltipCache.restoreTag[cacheKey] ~= nil then
        tooltipCacheStats.hits = tooltipCacheStats.hits + 1
        local cached = tooltipCache.restoreTag[cacheKey]
        -- Return nil if cached as false, otherwise return the tag
        return cached ~= false and cached or nil
    end
    tooltipCacheStats.misses = tooltipCacheStats.misses + 1

    local tooltip = GetScanTooltip()
    tooltip:ClearLines()
    tooltip:SetBagItem(bagID, slotID)
    local tag = nil
    for i = 1, tooltip:NumLines() do
        local line = getglobal("GudaScanTooltipTextLeft" .. i)
        if line then
            local text = line:GetText()
            if text then
                local tl = string.lower(text)
                if string.find(tl, "while eating") then
                    tag = "eat"
                    break
                elseif string.find(tl, "while drinking") then
                    tag = "drink"
                    break
                elseif string.find(tl, "use: restores") then
                    tag = "restore"
                end
            end
        end
    end

    -- Cache the result (nil becomes false for cache check purposes)
    if cacheKey then
        tooltipCache.restoreTag[cacheKey] = tag or false
    end

    return tag
end

-- Return the full tooltip text of an item as a single lowercase string, with
-- newlines between lines. Used by the ~t: keyword search filter — one scan
-- per item per session, cached by item ID so repeated searches are free.
-- Accepts (bagID, slotID) for live items or (nil, nil, itemLink) as a
-- link-only fallback (e.g. auction/mail items).
function Utils:GetTooltipText(bagID, slotID, itemLink)
    local cacheLink = itemLink or (bagID and slotID and GetContainerItemLink(bagID, slotID))
    local cacheKey = GetTooltipCacheKey(cacheLink)
    if cacheKey and tooltipCache.fullText[cacheKey] ~= nil then
        tooltipCacheStats.hits = tooltipCacheStats.hits + 1
        local cached = tooltipCache.fullText[cacheKey]
        return (cached ~= false) and cached or nil
    end
    tooltipCacheStats.misses = tooltipCacheStats.misses + 1

    local tooltip = GetScanTooltip()
    tooltip:ClearLines()
    local ok = false
    if bagID and slotID then
        pcall(function() tooltip:SetBagItem(bagID, slotID); ok = true end)
    end
    if not ok and cacheLink then
        local _, _, itemString = string.find(cacheLink, "|H(item:[^|]+)|h")
        if itemString then
            pcall(function() tooltip:SetHyperlink(itemString); ok = true end)
        end
    end
    if not ok then
        if cacheKey then tooltipCache.fullText[cacheKey] = false end
        return nil
    end

    local parts = {}
    local n = tooltip:NumLines() or 0
    for i = 1, n do
        local left = getglobal("GudaScanTooltipTextLeft" .. i)
        local right = getglobal("GudaScanTooltipTextRight" .. i)
        local lt = left and left:GetText() or nil
        local rt = right and right:GetText() or nil
        if lt and lt ~= "" then table.insert(parts, lt) end
        if rt and rt ~= "" then table.insert(parts, rt) end
    end

    -- Don't cache partial data: vanilla sometimes returns a 1-line tooltip
    -- before the client finishes loading the item record. 2+ lines means
    -- at least name + one stat/description line was present.
    if n < 2 then
        return nil
    end

    local joined = string.lower(table.concat(parts, "\n"))
    if cacheKey then
        tooltipCache.fullText[cacheKey] = joined
    end
    return joined
end

-- Check if item is Arrow or Bullet (for Quiver routing).
-- Locale-independent: also matches against the local client's translated
-- subtype strings, resolved from reference vanilla items at runtime.
function Utils:IsArrowOrBullet(itemType)
	if not itemType then return false end
	if itemType == "Arrow" or itemType == "Bullet" then return true end
	ResolveLocalizedTypes()
	return localizedProjectiles[itemType] ~= nil
end

-- Check if item is Ammo (any type - for Ammo Pouch)
function Utils:IsAmmo(itemType)
	return self:IsArrowOrBullet(itemType)
end

-- Returns "arrow", "bullet", or nil for the given item subtype string.
function Utils:GetProjectileKind(itemType)
	if not itemType then return nil end
	if itemType == "Arrow" then return "arrow" end
	if itemType == "Bullet" then return "bullet" end
	ResolveLocalizedTypes()
	return localizedProjectiles[itemType]
end

-- Get preferred container type for an item
-- Returns: "soul", "herb", "enchant", "quiver", "ammo", or nil
function Utils:GetItemPreferredContainer(itemLink)
    if not itemLink then return nil end

    -- Check for soul shards first
    if self:IsSoulShard(itemLink) then
        return "soul"
    end

    -- Get item info using utility function
    local itemID = self:ExtractItemID(itemLink)
    if not itemID then return nil end

    -- C_Item.GetItemInfo order; see Utils:GetItemInfoByID.
    local itemName, _, itemRarity, itemLevel, _, itemType, itemSubType,
          itemStackCount, _, itemTexture = self:GetItemInfoSafe(itemID)
    if not itemType then return nil end

    -- Locale-independent projectile routing. Don't gate on itemCategory string
    -- (it's localized); the projectile kind lookup already covers both English
    -- and the local client's strings via runtime-resolved reference items.
    local projectileKind = self:GetProjectileKind(itemType)
    if projectileKind == "arrow" then
        return "quiver"
    elseif projectileKind == "bullet" then
        return "ammo"
    end

    -- Route herbs to herb bags (robust: category/subtype OR texture pattern fallback)
    if self:IsHerbItem(itemLink) then
        return "herb"
    end

    -- Route enchanting materials to enchanting bags
    if self:IsEnchantingItem(itemLink) then
        return "enchant"
    end

    return nil
end

-- Check if an item is "Binds when equipped".
--
-- ClassicAPI: bindType == 2 (0=none 1=BoP 2=BoE 3=BoU 4=Quest). Replaced a
-- tooltip scan matching the English phrase "binds when equipped", which meant
-- the BoE rule silently matched nothing on any non-enUS client.
--
-- No tooltipCache entry needed -- GetItemDataByID is a cached synchronous read.
function Utils:IsBindOnEquip(bagID, slotID, itemLink)
    local itemID
    if bagID and slotID then
        local info = C_Container.GetContainerItemInfo(bagID, slotID)
        itemID = info and info.itemID
    end
    if not itemID and itemLink then
        itemID = self:ExtractItemID(itemLink)
    end
    if not itemID then return false end

    local data = C_Item.GetItemDataByID(itemID)
    if not data then
        if C_Item.RequestLoadItemDataByID then
            C_Item.RequestLoadItemDataByID(itemID)
        end
        return false
    end
    return data.bindType == 2
end

-- Check if an item is "Unique" (you may carry only one).
--
-- ClassicAPI: maxCount is the per-character cap -- 0 = unlimited, 1 = unique,
-- anything else a specific limit. Replaced a tooltip scan matching the English
-- word "unique" while excluding "unique-equipped"; that comparison never
-- matched on a non-enUS client.
--
-- Note this now also reports items with a cap above 1 (e.g. "Unique (3)"),
-- which the old string match missed entirely.
function Utils:IsUniqueItem(bagID, slotID, itemLink)
    local itemID
    if bagID and slotID then
        local info = C_Container.GetContainerItemInfo(bagID, slotID)
        itemID = info and info.itemID
    end
    if not itemID and itemLink then
        itemID = self:ExtractItemID(itemLink)
    end
    if not itemID then return false end

    local data = C_Item.GetItemDataByID(itemID)
    if not data then
        if C_Item.RequestLoadItemDataByID then
            C_Item.RequestLoadItemDataByID(itemID)
        end
        return false
    end
    return (data.maxCount or 0) > 0
end

-- Check if an item is equipment (armor, weapon, or other equippable)
-- Returns: true if item is equipment, false otherwise
function Utils:IsEquipment(itemLink)
	if not itemLink then return false end

	local itemID = self:ExtractItemID(itemLink)
	if not itemID then return false end

	-- C_Item.GetItemInfo order; see Utils:GetItemInfoByID. 9 = equipLoc,
	-- 10 = texture (8 and 9 in the stock global, which has no itemLevel).
	local itemName, _, itemRarity, itemLevel, _, itemType, itemSubType,
	      itemStackCount, itemEquipLoc, itemTexture = self:GetItemInfoSafe(itemID)
	local itemCategory = itemType

	-- Check if item has an equip location (most reliable method)
	if itemEquipLoc and itemEquipLoc ~= "" and itemEquipLoc ~= "INVTYPE_BAG" then
		return true
	end

	-- Fallback: Check category (in case itemEquipLoc is not set)
	if itemCategory then
		local categoryLower = string.lower(itemCategory)
		if categoryLower == "armor" or categoryLower == "weapon" then
			return true
		end
	end

 return false
end

-- Determine if an item is a herb (for routing to herb bags)
-- NEW rule (per request): require BOTH
--   1) itemCategory == "Trade Goods"
--   2) texture contains "INV_Misc_Herb" (case-insensitive; prefix tolerated)
function Utils:IsHerbItem(itemLink)
    if not itemLink then return false end

    local itemID = self:ExtractItemID(itemLink)
    if not itemID then return false end

    -- C_Item.GetItemInfo order; see Utils:GetItemInfoByID. Texture is at 10
    -- here (9 in the stock global); reading 9 here gives equipLoc and would
    -- break the texture-path routing below.
    local name, _, quality, iLevel, _, itemType, itemSubType,
          itemStackCount, _, itemTexture = self:GetItemInfoSafe(itemID)

    if not itemTexture then
        return false
    end

    -- Texture path is locale-independent (English in every WoW client),
    -- so we don't need to gate on the localized "Trade Goods" category.
    local tex = string.lower(itemTexture)
    tex = string.gsub(tex, "^interface\\\\icons\\\\", "")

    if string.find(tex, "inv_misc_herb") or string.find(tex, "misc_herb") then
        return true
    end

    return false
end

-- Determine if an item is an enchanting material (for routing to enchanting bags)
-- Rules:
--   1) itemCategory == "Trade Goods"
--   2) (itemSubType == "Enchanting") OR texture contains "INV_Enchant" (case-insensitive)
function Utils:IsEnchantingItem(itemLink)
    if not itemLink then return false end

    local itemID = self:ExtractItemID(itemLink)
    if not itemID then return false end

    -- C_Item.GetItemInfo order; see Utils:GetItemInfoByID. Texture is at 10
    -- here (9 in the stock global).
    local name, _, quality, iLevel, _, itemType, itemSubType,
          itemStackCount, _, itemTexture = self:GetItemInfoSafe(itemID)

    -- Explicit English subtype (rare but possible on some servers)
    if itemType == "Enchanting" or itemSubType == "Enchanting" then
        return true
    end

    if not itemTexture then
        return false
    end

    -- Texture path is locale-independent — primary signal for non-English clients.
    local tex = string.lower(itemTexture)
    tex = string.gsub(tex, "^interface\\\\icons\\\\", "")

    if string.find(tex, "inv_enchant") or string.find(tex, "enchant") then
        return true
    end

    return false
end

-- Check if a bag is Enchanting Bag
function Utils:IsEnchantBag(bagID)
    return self:IsBagType(bagID, "enchant")
end