--===========================================================================
-- BagReplacer: Auto-replace occupied bags by evacuating items first
--===========================================================================
local addon = Guda
local BagReplacer = {}
addon.Modules.BagReplacer = BagReplacer

BagReplacer.inProgress = false
BagReplacer.slowMode = false -- true while replacing a bank bag (bank writes are server-validated and slower)

local C = addon.Constants

--===========================================================================
-- Run generation
--
-- Every deferred step in this module is a Guda_ScheduleTimer closure, and all
-- the state those closures touch (pendingSlots, bagUpdateCallback, ...) is
-- file-local and shared by every replacement. A timer left over from a
-- finished or aborted run could wake up during the NEXT run and act on it.
--
-- TWO defences, deliberately both:
--
--   1. CANCELLATION (primary). Guda_ScheduleTimer now returns a cancel handle
--      (C_Timer.NewTimer), so the two waits that own a safety timeout --
--      WaitForLocksCleared and WaitForBagUpdate -- cancel it when the event
--      they were waiting for arrives. A completed wait leaves no live timer.
--
--   2. RUN GENERATION (defence in depth). Each Execute bumps runID; every
--      deferred continuation captures the value current when it was scheduled
--      and returns early if it no longer matches. This still covers a timer
--      already mid-flight when Cancel lands, and the deferred steps that do
--      not hold a handle.
--
-- Guard 2 alone was the original fix for "bag swap works on the 3rd try". It
-- worked, but it made every stale timer fire and then decide to do nothing;
-- guard 1 stops them being scheduled into the next run at all.
--===========================================================================
local runID = 0

local function IsStale(myRun)
    return myRun ~= runID
end

--===========================================================================
-- Stage tracing (see DEBUG_COMMANDS.md)
--
-- STILL HERE ON PURPOSE. The timer mechanism underneath this state machine was
-- just replaced (pooled OnUpdate frames -> C_Timer.NewTimer with cancellation),
-- so this is the only way to see what a failing replacement actually did. It is
-- gated behind DEBUG_SORT (/guda debugsort) and costs nothing when off. Remove
-- it once extended play on the new timers has gone a while without a
-- recurrence -- not before.
--
-- Bag replacement is a multi-step, timer-driven state machine that mixes
-- cursor operations with atomic swaps. When it fails partway the symptom is
-- usually "it worked on the Nth attempt", which means state leaked between
-- runs. Log every stage boundary with the state we can actually observe, so a
-- failing run can be compared against a succeeding one.
--===========================================================================
local function Trace(stage, plan)
    if not addon.DEBUG_SORT then return end
    local cursorKind, cursorID = GetCursorInfo()
    local parts = "[BagReplacer/TRACE] " .. tostring(stage)
        .. " | run=" .. tostring(runID)
        .. " inProgress=" .. tostring(BagReplacer.inProgress)
        .. " slowMode=" .. tostring(BagReplacer.slowMode)
        .. " cursor=" .. tostring(cursorKind or "empty")
        .. (cursorID and (":" .. tostring(cursorID)) or "")
    if plan then
        parts = parts
            .. " | target=" .. tostring(plan.targetBagID)
            .. " stash=" .. tostring(plan.stashBag) .. "/" .. tostring(plan.stashSlot)
            .. " newBagID=" .. tostring(plan.newBagItemID)
            .. " moves=" .. tostring(plan.moves and table.getn(plan.moves) or 0)
        if plan.targetBagID then
            local remaining = 0
            for s = 1, (GetContainerNumSlots(plan.targetBagID) or 0) do
                if GetContainerItemInfo(plan.targetBagID, s) then remaining = remaining + 1 end
            end
            parts = parts .. " targetStillHas=" .. tostring(remaining)
        end
    end
    addon:Print(parts)
end

-- Time scaler: bank operations need longer debounce/timeout because the server
-- authoritatively validates every slot write (locks, bag updates) with round-trip delay.
local function T(seconds)
    if BagReplacer.slowMode then
        return seconds * 2.5
    end
    return seconds
end

--===========================================================================
-- Lock-wait mechanism (independent from SortEngine)
--===========================================================================
local replacerFrame = CreateFrame("Frame")
local pendingSlots = {}      -- flat array: {bagID1, slot1, bagID2, slot2, ...}
local pendingCount = 0
local pendingSet = {}         -- bagID*1000+slot -> true
local waitingForLocks = false
local onLocksCleared = nil
-- Cancel handle for the lock-wait timeout, so the event path can stop the
-- timer rather than leaving it to fire into a finished wait.
local lockTimeout = nil

local function AddPendingLock(bagID, slot)
    local key = bagID * 1000 + slot
    if not pendingSet[key] then
        pendingSet[key] = true
        pendingCount = pendingCount + 1
        pendingSlots[pendingCount * 2 - 1] = bagID
        pendingSlots[pendingCount * 2] = slot
    end
end

local function ClearPendingLocks()
    for k in pairs(pendingSet) do pendingSet[k] = nil end
    for i = 1, pendingCount * 2 do pendingSlots[i] = nil end
    pendingCount = 0
end

local function AnyPendingLocked()
    if pendingCount == 0 then return false end
    for i = 1, pendingCount do
        local bagID = pendingSlots[i * 2 - 1]
        local slot = pendingSlots[i * 2]
        if bagID and slot then
            local _, _, locked = GetContainerItemInfo(bagID, slot)
            if locked then return true end
        end
    end
    return false
end

replacerFrame:RegisterEvent("ITEM_LOCK_CHANGED")
replacerFrame:SetScript("OnEvent", function()
    if waitingForLocks and onLocksCleared then
        if not AnyPendingLocked() then
            waitingForLocks = false
            local cb = onLocksCleared
            onLocksCleared = nil
            -- The locks cleared via the event, so the safety timeout is no
            -- longer wanted: cancel it instead of letting it fire later and
            -- call ClearCursor() during whatever is running by then.
            if lockTimeout then
                lockTimeout:Cancel()
                lockTimeout = nil
            end
            ClearPendingLocks()
            cb()
        end
    end
end)

-- Wait for pending locks to clear, then continue.
--
-- The evacuation moves are now atomic (C_Container.SwapItems), so the lock
-- state is meaningful immediately -- check first and continue straight away
-- when nothing is locked. The old version always slept minDelay before even
-- looking, because a paired PickupContainerItem left the item on the cursor
-- and GetContainerItemInfo would not yet reflect the new state.
--
-- The minDelay parameter is retained: the cursor-based steps in this module
-- (pick up new bag, EquipCursorItem) still need settling time, and callers
-- pass an explicit value for those.
local function WaitForLocksCleared(callback, timeout, minDelay)
    timeout = timeout or T(1.5)

    -- Capture the run this wait belongs to. Both timers below outlive their
    -- run when it aborts or finishes early, and the timeout in particular
    -- calls ClearCursor() -- which would rip the new bag off the cursor of a
    -- subsequent attempt.
    local myRun = runID

    local function check()
        if IsStale(myRun) then return end
        if not AnyPendingLocked() then
            ClearPendingLocks()
            callback()
            return
        end
        waitingForLocks = true
        onLocksCleared = callback
        lockTimeout = Guda_ScheduleTimer(timeout, function()
            if IsStale(myRun) then return end
            if waitingForLocks then
                waitingForLocks = false
                onLocksCleared = nil
                ClearPendingLocks()
                ClearCursor()
                callback()
            end
        end)
    end

    if minDelay and minDelay > 0 then
        Guda_ScheduleTimer(minDelay, check)
    else
        check()
    end
end

-- Evacuation moves are atomic server-side operations, so there is no cursor
-- window to race and no need to trickle them out. Was BATCH_SIZE = 5.
local BATCH_SIZE = 100

--===========================================================================
-- Check if item can go in a specific bag (mirrors SortEngine logic)
--===========================================================================
-- NOTE: a CanItemGoInBag copy lived here, mirroring SortEngine's. It was
-- already unreachable -- BuildEvacuationPlan does its own routing by bucketing
-- free slots on fs.bagType and matching against
-- Utils:GetItemPreferredContainer, never calling this. Removed rather than
-- maintained; both of those helpers now derive from the BagFamily bitmask, so
-- the routing is locale-correct without it.

--===========================================================================
-- Build list of free slots across all bags except the target bag
-- Returns: { {bagID, slotID, bagType}, ... }
--===========================================================================
local function GetAvailableFreeSlots(excludeBagID, isBank)
    local freeSlots = {}
    local count = 0

    local function scan(bagID)
        if bagID == excludeBagID then return end
        local numSlots = GetContainerNumSlots(bagID)
        if not numSlots or numSlots == 0 then return end
        local bagType = addon.Modules.Utils:GetSpecializedBagType(bagID)
        for slot = 1, numSlots do
            local texture = GetContainerItemInfo(bagID, slot)
            if not texture then
                count = count + 1
                freeSlots[count] = { bagID = bagID, slot = slot, bagType = bagType }
            end
        end
    end

    if isBank then
        -- Main bank container + equipped bank bags
        scan(-1)
        for bagID = C.BANK_FIRST, C.BANK_LAST do scan(bagID) end
    else
        -- Backpack + inventory bags
        for bagID = 0, C.BAG_LAST do scan(bagID) end
    end

    return freeSlots, count
end

--===========================================================================
-- Get items in a bag
-- Returns: { {slot, itemLink}, ... }, count
--===========================================================================
local function GetBagItems(bagID)
    local items = {}
    local count = 0
    local numSlots = GetContainerNumSlots(bagID)

    if not numSlots or numSlots == 0 then
        return items, 0
    end

    for slot = 1, numSlots do
        local texture = GetContainerItemInfo(bagID, slot)
        if texture then
            local link = GetContainerItemLink(bagID, slot)
            count = count + 1
            items[count] = { slot = slot, itemLink = link }
        end
    end

    return items, count
end

--===========================================================================
-- BuildEvacuationPlan: assign each item to a free slot, reserve stash slot
-- Returns: plan table or nil, errorMsg
--===========================================================================
function BagReplacer:BuildEvacuationPlan(targetBagID, isBank)
    local items, itemCount = GetBagItems(targetBagID)
    addon:DebugSort("[BagReplacer] BuildEvacuationPlan: bag %d has %d items (isBank=%s)", targetBagID, itemCount, tostring(isBank))
    if itemCount == 0 then
        return { moves = {}, stashBag = nil, stashSlot = nil, itemCount = 0, isBank = isBank }, nil
    end

    local freeSlots, freeCount = GetAvailableFreeSlots(targetBagID, isBank)
    local needed = itemCount + 1 -- +1 for stashing the new bag from cursor
    addon:DebugSort("[BagReplacer] Need %d free slots (items+stash), have %d", needed, freeCount)

    if freeCount < needed then
        return nil, string.format(
            "Not enough free bag space. Need %d free slots, have %d.",
            needed, freeCount
        )
    end

    -- Separate free slots into specialized and regular
    local regularFree = {}
    local regularCount = 0
    local specializedFree = {} -- keyed by bagType
    for i = 1, freeCount do
        local fs = freeSlots[i]
        if fs.bagType then
            if not specializedFree[fs.bagType] then
                specializedFree[fs.bagType] = {}
            end
            local t = specializedFree[fs.bagType]
            t[table.getn(t) + 1] = fs
        else
            regularCount = regularCount + 1
            regularFree[regularCount] = fs
        end
    end

    local moves = {}
    local moveCount = 0
    local regularIdx = 1 -- next regular free slot to use

    -- Assign each item to a free slot
    for i = 1, itemCount do
        local item = items[i]
        local assigned = false

        -- Try specialized bag first if item has a preferred type
        if item.itemLink then
            local preferredType = addon.Modules.Utils:GetItemPreferredContainer(item.itemLink)
            if preferredType and specializedFree[preferredType] then
                local specSlots = specializedFree[preferredType]
                if table.getn(specSlots) > 0 then
                    local fs = specSlots[table.getn(specSlots)]
                    specSlots[table.getn(specSlots)] = nil
                    moveCount = moveCount + 1
                    moves[moveCount] = {
                        fromBag = targetBagID, fromSlot = item.slot,
                        toBag = fs.bagID, toSlot = fs.slot
                    }
                    addon:DebugSort("[BagReplacer] Plan move #%d: bag%d/slot%d -> bag%d/slot%d (specialized %s)", moveCount, targetBagID, item.slot, fs.bagID, fs.slot, preferredType)
                    assigned = true
                end
            end
        end

        -- Fall back to regular free slot
        if not assigned then
            if regularIdx <= regularCount then
                local fs = regularFree[regularIdx]
                regularIdx = regularIdx + 1
                moveCount = moveCount + 1
                moves[moveCount] = {
                    fromBag = targetBagID, fromSlot = item.slot,
                    toBag = fs.bagID, toSlot = fs.slot
                }
                addon:DebugSort("[BagReplacer] Plan move #%d: bag%d/slot%d -> bag%d/slot%d (regular)", moveCount, targetBagID, item.slot, fs.bagID, fs.slot)
                assigned = true
            end
        end

        if not assigned then
            addon:DebugSort("[BagReplacer] Failed to assign slot %d to a free slot", item.slot)
            return nil, string.format(
                "Not enough compatible bag space. Need %d free slots, have %d.",
                needed, freeCount
            )
        end
    end

    -- Reserve a regular free slot for stashing the new bag from cursor
    local stashBag, stashSlot
    if regularIdx <= regularCount then
        local fs = regularFree[regularIdx]
        stashBag = fs.bagID
        stashSlot = fs.slot
        addon:DebugSort("[BagReplacer] Stash slot: bag%d/slot%d", stashBag, stashSlot)
    else
        -- No regular free slot left for stash - check if any specialized slot works
        -- (new bag is a container item, needs a regular slot)
        return nil, string.format(
            "Not enough free bag space. Need %d free slots, have %d.",
            needed, freeCount
        )
    end

    return {
        moves = moves,
        stashBag = stashBag,
        stashSlot = stashSlot,
        itemCount = itemCount,
        targetBagID = targetBagID,
        isBank = isBank
    }, nil
end

--===========================================================================
-- Abort: cleanup on failure
--===========================================================================
-- Forward declaration: defined with the BAG_UPDATE wait below, but Abort and
-- FinalizeReplacement both need it and sit above that point.
local ClearBagUpdateWait

function BagReplacer:Abort(reason)
    addon:DebugSort("[BagReplacer] Abort: %s", reason or "unknown")
    Trace("X-abort")
    ClearCursor()
    ClearPendingLocks()
    waitingForLocks = false
    onLocksCleared = nil
    -- Aborting mid-equip used to leave bagUpdateCallback set, so the NEXT
    -- attempt's BAG_UPDATE would fire this run's FinalizeReplacement over
    -- this run's stale plan.
    ClearBagUpdateWait()
    -- Retire this run's ID so any timer still in flight becomes inert.
    runID = runID + 1
    self.inProgress = false
    self.slowMode = false
    if reason then
        addon:Print(reason)
    end
    -- Refresh UI
    if addon.Modules.BagFrame and addon.Modules.BagFrame.Update then
        addon.Modules.BagFrame:Update()
    end
end

--===========================================================================
-- FinishReplacement: pick up new bag from stash, equip it, handle old bag
--===========================================================================
local function FinalizeReplacement(plan)
    Trace("7-finalize", plan)
    ClearPendingLocks()
    waitingForLocks = false
    onLocksCleared = nil
    ClearBagUpdateWait()
    -- Retire this run's ID: the success path leaves just as many uncancellable
    -- timers in flight as the failure path.
    runID = runID + 1
    BagReplacer.inProgress = false
    BagReplacer.slowMode = false
    addon:Print(Guda_L["Bag replaced successfully!"])

    -- Invalidate scanner cache BEFORE update so it does a full rescan
    -- (bag slot count changed, incremental update can't handle that)
    if addon.Modules.BagScanner and addon.Modules.BagScanner.InvalidateCache then
        addon.Modules.BagScanner:InvalidateCache()
    end
    if plan and plan.isBank
       and addon.Modules.BankScanner and addon.Modules.BankScanner.InvalidateCache then
        addon.Modules.BankScanner:InvalidateCache()
    end
    -- Refresh UI
    if addon.Modules.BagFrame and addon.Modules.BagFrame.Update then
        addon.Modules.BagFrame:Update()
    end
    if plan and plan.isBank
       and addon.Modules.BankFrame and addon.Modules.BankFrame.Update then
        addon.Modules.BankFrame:Update()
    end
end

-- Wait for BAG_UPDATE on the target bag to confirm the server processed the equip,
-- then run the completion callback. Safety timeout if event never fires.
local bagUpdateFrame = CreateFrame("Frame")
local bagUpdateCallback = nil
local bagUpdateTarget = nil
local bagUpdateRun = nil
-- Cancel handle for the safety timeout, so clearing the wait also stops the
-- timer instead of leaving it to fire and check whether it is still relevant.
local bagUpdateTimeout = nil

-- Assignment to the forward local declared above. Note this is NOT
-- `local function` / `function ClearBagUpdateWait()` -- the first would shadow
-- the forward declaration, the second would create a global and leave the
-- forward local nil.
ClearBagUpdateWait = function()
    bagUpdateFrame:UnregisterEvent("BAG_UPDATE")
    bagUpdateCallback = nil
    bagUpdateTarget = nil
    bagUpdateRun = nil
    -- Stop the safety timeout outright. Guda_ScheduleTimer returns a cancel
    -- handle (C_Timer.NewTimer), so a wait that completes normally no longer
    -- leaves a live timer behind to wake up during a later run.
    if bagUpdateTimeout then
        bagUpdateTimeout:Cancel()
        bagUpdateTimeout = nil
    end
end

bagUpdateFrame:SetScript("OnEvent", function()
    -- bagUpdateRun pins this wait to the run that armed it. Without it, a
    -- BAG_UPDATE arriving for a run that has already finished would fire
    -- whatever callback happens to be installed now.
    if bagUpdateCallback and arg1 == bagUpdateTarget and not IsStale(bagUpdateRun) then
        addon:DebugSort("[BagReplacer] BAG_UPDATE received for bag %d", arg1)
        local cb = bagUpdateCallback
        local myRun = bagUpdateRun
        ClearBagUpdateWait()
        -- Small delay to let all related events settle
        Guda_ScheduleTimer(T(0.15), function()
            if IsStale(myRun) then return end
            cb()
        end)
    end
end)

local function WaitForBagUpdate(targetBagID, callback)
    local myRun = runID
    bagUpdateCallback = callback
    bagUpdateTarget = targetBagID
    bagUpdateRun = myRun
    bagUpdateFrame:RegisterEvent("BAG_UPDATE")

    -- Safety timeout, now CANCELLABLE: ClearBagUpdateWait cancels it, so a
    -- completed or aborted wait cannot leave a live timer behind at all.
    --
    -- The myRun / bagUpdateRun checks below are kept as defence in depth. They
    -- were the original fix for "bag swap works on the 3rd try": a leftover
    -- timer from a previous attempt saw the CURRENT attempt's callback
    -- installed, unregistered BAG_UPDATE, and ran that callback early --
    -- finalizing a replacement the server had not yet confirmed. Cancellation
    -- now prevents that by construction; the guards cost nothing and still
    -- cover the window between Cancel() and a timer already mid-flight.
    bagUpdateTimeout = Guda_ScheduleTimer(T(1.5), function()
        if IsStale(myRun) then return end
        if bagUpdateCallback and bagUpdateRun == myRun then
            addon:DebugSort("[BagReplacer] BAG_UPDATE timeout for bag %d, proceeding", targetBagID)
            local cb = bagUpdateCallback
            ClearBagUpdateWait()
            cb()
        end
    end)
end

function BagReplacer:FinishReplacement(invSlot, plan)
    local stashBag, stashSlot, targetBagID = plan.stashBag, plan.stashSlot, plan.targetBagID
    addon:DebugSort("[BagReplacer] FinishReplacement: picking up new bag from bag%d/slot%d, equipping to invSlot %d (bag %d, isBank=%s)", stashBag, stashSlot, invSlot, targetBagID, tostring(plan.isBank))
    -- Verify new bag is still in stash slot
    local stashTexture = GetContainerItemInfo(stashBag, stashSlot)
    if not stashTexture then
        self:Abort("Bag replacement failed: stashed bag is missing.")
        return
    end

    -- Pick up new bag from stash
    Trace("4-beforePickupNewBag", plan)
    PickupContainerItem(stashBag, stashSlot)
    AddPendingLock(stashBag, stashSlot)

    -- Wait briefly for pickup, then equip
    local myRun = runID
    Guda_ScheduleTimer(T(0.15), function()
        -- A stale copy of this timer would call EquipCursorItem on whatever
        -- the user happens to be holding.
        if IsStale(myRun) then return end
        Trace("5-afterPickupNewBag", plan)
        if CursorHasItem and CursorHasItem() then
            addon:DebugSort("[BagReplacer] Equipping new bag to invSlot %d", invSlot)
            EquipCursorItem(invSlot)

            -- Wait for BAG_UPDATE to confirm server processed the bag change
            WaitForBagUpdate(targetBagID, function()
                Trace("6-afterEquip", plan)
                if CursorHasItem and CursorHasItem() then
                    addon:DebugSort("[BagReplacer] Old bag on cursor, finding free slot to place it")
                    -- Old bag is on cursor - try to find a free slot for it
                    -- Use the same pool (bank or inventory) as the replacement
                    local freeSlots, freeCount = GetAvailableFreeSlots(-999, plan.isBank)
                    for i = 1, freeCount do
                        local fs = freeSlots[i]
                        if not fs.bagType then -- regular slot only
                            addon:DebugSort("[BagReplacer] Placing old bag into bag%d/slot%d", fs.bagID, fs.slot)
                            PickupContainerItem(fs.bagID, fs.slot)
                            ClearCursor()
                            break
                        end
                    end
                    -- If still on cursor, that's fine - user can place manually
                end

                FinalizeReplacement(plan)
            end)
        else
            BagReplacer:Abort("Bag replacement failed: could not pick up new bag.")
        end
    end)
end

--===========================================================================
-- ExecuteNextBatch: move items in batches for speed
--===========================================================================
function BagReplacer:ExecuteNextBatch(plan, index, invSlot)
    local moves = plan.moves
    local totalMoves = table.getn(moves)

    -- Skip any already-empty source slots
    while index <= totalMoves do
        local sourceTexture = GetContainerItemInfo(moves[index].fromBag, moves[index].fromSlot)
        if sourceTexture then break end
        addon:DebugSort("[BagReplacer] Source slot empty, skipping move %d", index)
        index = index + 1
    end

    -- All moves done - finish replacement
    if index > totalMoves then
        addon:DebugSort("[BagReplacer] All %d moves complete, finishing replacement", totalMoves)
        Trace("3-evacuationDone", plan)
        self:FinishReplacement(invSlot, plan)
        return
    end

    -- Check if first item in batch is locked (wait if so)
    local firstMove = moves[index]
    local _, _, locked = GetContainerItemInfo(firstMove.fromBag, firstMove.fromSlot)
    if locked then
        addon:DebugSort("[BagReplacer] Source bag%d/slot%d locked, waiting", firstMove.fromBag, firstMove.fromSlot)
        AddPendingLock(firstMove.fromBag, firstMove.fromSlot)
        WaitForLocksCleared(function()
            BagReplacer:ExecuteNextBatch(plan, index, invSlot)
        end)
        return
    end

    -- Execute a batch of moves
    local batchEnd = index + BATCH_SIZE - 1
    if batchEnd > totalMoves then batchEnd = totalMoves end
    local moved = 0

    for i = index, batchEnd do
        local move = moves[i]

        -- Verify source still has an item
        local sourceTexture = GetContainerItemInfo(move.fromBag, move.fromSlot)
        if sourceTexture then
            local _, _, sLocked = GetContainerItemInfo(move.fromBag, move.fromSlot)
            if not sLocked then
                -- Atomic server-side swap: no cursor step, so the item cannot
                -- be stranded mid-move and the destination cannot be clobbered
                -- by a mistimed second pickup.
                C_Container.SwapItems(move.fromBag, move.fromSlot, move.toBag, move.toSlot)
                AddPendingLock(move.fromBag, move.fromSlot)
                AddPendingLock(move.toBag, move.toSlot)
                moved = moved + 1
                addon:DebugSort("[BagReplacer] Moved %d/%d: bag%d/slot%d -> bag%d/slot%d", i, totalMoves, move.fromBag, move.fromSlot, move.toBag, move.toSlot)
            else
                addon:DebugSort("[BagReplacer] Slot %d locked mid-batch, stopping batch", i)
                batchEnd = i - 1
                break
            end
        else
            addon:DebugSort("[BagReplacer] Source slot %d empty, skipping", i)
        end
    end

    local nextIndex = batchEnd + 1
    addon:DebugSort("[BagReplacer] Batch done: %d items moved, next index %d/%d", moved, nextIndex, totalMoves)

    if moved > 0 then
        -- Wait for batch locks to clear, then next batch
        WaitForLocksCleared(function()
            BagReplacer:ExecuteNextBatch(plan, nextIndex, invSlot)
        end)
    else
        -- Nothing moved (all empty/locked), try next batch immediately
        BagReplacer:ExecuteNextBatch(plan, nextIndex, invSlot)
    end
end

--===========================================================================
-- Execute: main entry point
--===========================================================================
function BagReplacer:Execute(targetBagID, invSlot, isBank)
    addon:DebugSort("[BagReplacer] Execute: targetBagID=%d, invSlot=%d, isBank=%s", targetBagID, invSlot, tostring(isBank))
    -- State at entry. If attempt N+1 succeeds where N failed, the difference
    -- shows up here.
    Trace("0-enter")

    -- Guard: already in progress
    if self.inProgress then
        addon:DebugSort("[BagReplacer] Blocked: replacement already in progress")
        addon:Print(Guda_L["Cannot replace bag: another replacement is in progress."])
        return
    end

    -- Guard: sorting in progress
    local SortEngine = addon.Modules.SortEngine
    if SortEngine and SortEngine.sortingInProgress then
        addon:DebugSort("[BagReplacer] Blocked: sorting in progress")
        addon:Print(Guda_L["Cannot replace bag while sorting is in progress."])
        return
    end

    -- Guard: combat
    if UnitAffectingCombat("player") then
        addon:DebugSort("[BagReplacer] Blocked: in combat")
        addon:Print(Guda_L["Cannot replace bag during combat."])
        return
    end

    -- Guard: bank must be open for bank-bag swaps (server rejects bank writes otherwise)
    if isBank and addon.Modules.BankScanner
       and not addon.Modules.BankScanner:IsBankOpen() then
        addon:DebugSort("[BagReplacer] Blocked: bank not open")
        addon:Print("Cannot replace bank bag: bank is not open.")
        return
    end

    -- Check if bag is empty (normal equip works)
    local _, itemCount = GetBagItems(targetBagID)
    if itemCount == 0 then
        addon:DebugSort("[BagReplacer] Bag is empty, using normal equip")
        if EquipCursorItem then
            EquipCursorItem(invSlot)
        elseif PutItemInBag then
            PutItemInBag(invSlot)
        end
        return
    end

    -- Build evacuation plan
    local plan, errorMsg = self:BuildEvacuationPlan(targetBagID, isBank)
    if not plan then
        addon:DebugSort("[BagReplacer] Plan failed: %s", errorMsg)
        addon:Print(errorMsg)
        return -- cursor untouched, user keeps holding new bag
    end

    -- Start replacement.
    --
    -- Claim a fresh run ID and wipe any state a previous run left behind.
    -- Timers from that run are still in flight and cannot be cancelled, but
    -- they now carry a stale ID and will no-op instead of interfering.
    runID = runID + 1
    local myRun = runID
    ClearPendingLocks()
    waitingForLocks = false
    onLocksCleared = nil
    ClearBagUpdateWait()

    self.inProgress = true
    self.slowMode = isBank and true or false
    plan.targetBagID = targetBagID
    plan.runID = myRun
    Trace("1-planBuilt", plan)
    addon:Print(string.format("Replacing bag: moving %d items...", plan.itemCount))
    addon:DebugSort("[BagReplacer] Starting replacement: %d moves, stash at bag%d/slot%d", table.getn(plan.moves), plan.stashBag, plan.stashSlot)

    -- Step 1: Stash the new bag from cursor into the reserved free slot.
    --
    -- Pre-flight checks first. PickupContainerItem SWAPS the cursor contents
    -- with the slot, so it silently does the wrong thing if the cursor is
    -- empty or the reserved slot has been filled since the plan was built.
    -- Both used to surface as the same unhelpful "could not stash new bag".
    if not (CursorHasItem and CursorHasItem()) then
        self.inProgress = false
        runID = runID + 1 -- retire this run; nothing was moved
        addon:Print("Bag replacement failed: no bag on the cursor. Pick up the replacement bag first.")
        return
    end

    -- Record which item is on the cursor BEFORE dropping it. The engine may
    -- place it in a different slot than we ask for, so verification has to
    -- search for this specific itemID rather than trusting plan.stashSlot.
    local cursorKind, cursorItemID = GetCursorInfo()
    if cursorKind == "item" then
        plan.newBagItemID = cursorItemID
    end

    local occupied = GetContainerItemInfo(plan.stashBag, plan.stashSlot)
    if occupied then
        self.inProgress = false
        runID = runID + 1 -- retire this run; nothing was moved
        addon:Print(string.format(
            "Bag replacement failed: the slot reserved for the new bag (bag %d slot %d) is no longer empty. Try again.",
            plan.stashBag, plan.stashSlot))
        return
    end

    addon:DebugSort("[BagReplacer] Stashing cursor item to bag%d/slot%d (cursorHasItem=%s, slotEmpty=%s, stashBagFamily=%s)",
        plan.stashBag, plan.stashSlot,
        tostring(CursorHasItem and CursorHasItem()),
        tostring(GetContainerItemInfo(plan.stashBag, plan.stashSlot) == nil),
        tostring(addon.Modules.Utils:GetBagFamily(plan.stashBag)))
    PickupContainerItem(plan.stashBag, plan.stashSlot)
    -- This places cursor item (new bag) into stashSlot
    AddPendingLock(plan.stashBag, plan.stashSlot)

    -- Wait for stash to complete, then start evacuating.
    -- Explicit minDelay: this follows a CURSOR-based PickupContainerItem, not
    -- an atomic swap, so the slot genuinely needs settling time before
    -- GetContainerItemInfo reflects the drop.
    WaitForLocksCleared(function()
        -- Verify the new bag was stashed.
        --
        -- Do NOT assume it landed in plan.stashSlot. PickupContainerItem with a
        -- full cursor asks the engine to place the item, and the engine picks
        -- its own destination within the bag -- observed dropping into slot 24
        -- when slot 23 was requested and empty. The old code checked only the
        -- requested slot, so a perfectly successful stash was reported as
        -- "could not stash new bag" and the whole replacement aborted.
        --
        -- Find where it actually went by locating the bag we just dropped.
        if plan.newBagItemID and not GetContainerItemInfo(plan.stashBag, plan.stashSlot) then
            local relocated = nil
            for s = 1, (GetContainerNumSlots(plan.stashBag) or 0) do
                local info = C_Container.GetContainerItemInfo(plan.stashBag, s)
                if info and info.itemID == plan.newBagItemID then
                    relocated = s
                    break
                end
            end
            if relocated then
                addon:DebugSort("[BagReplacer] Stash landed in slot %d, not requested %d - adopting it",
                    relocated, plan.stashSlot)
                local freedSlot = plan.stashSlot
                plan.stashSlot = relocated

                -- The engine chose a slot the evacuation plan may already be
                -- targeting. Redirect any such move to the slot we reserved and
                -- did not use, or the evacuated item would land on top of the
                -- new bag.
                for _, mv in ipairs(plan.moves) do
                    if mv.toBag == plan.stashBag and mv.toSlot == relocated then
                        addon:DebugSort("[BagReplacer] Move to bag%d/slot%d collides with stash - redirecting to slot %d",
                            mv.toBag, mv.toSlot, freedSlot)
                        mv.toSlot = freedSlot
                    end
                end
            end
        end

        local stashTexture = GetContainerItemInfo(plan.stashBag, plan.stashSlot)
        if not stashTexture then
            -- Genuinely nowhere to be found in that bag.
            -- Note Abort() calls ClearCursor(), which in 1.12 returns a held
            -- item to where it came from rather than destroying it, so the bag
            -- is not lost.
            BagReplacer:Abort(string.format(
                "Bag replacement failed: could not place the new bag into bag %d. Your bag has been returned - nothing was moved.",
                plan.stashBag))
            return
        end
        addon:DebugSort("[BagReplacer] Stash confirmed, beginning evacuation")
        Trace("2-stashConfirmed", plan)
        -- Begin moving items out of target bag
        BagReplacer:ExecuteNextBatch(plan, 1, invSlot)
    end, nil, T(0.15))
end
