-- Guda QuestLog
--
-- Maps bag items to the ACTIVE quests that need them.
--
-- Before this, quest items were identified only by what the item itself
-- claimed to be (bindType == 4, or previously a tooltip string match). That
-- answers "is this a quest item" but not "is it for a quest I am actually on",
-- so items for completed or abandoned quests looked identical to live ones.
--
-- ClassicAPI's C_QuestLog exposes the quest log properly:
--   * GetQuestIDForLogIndex -> walk the log
--   * GetQuestDetails       -> requirements[] (kind/id/count) and srcItemID
-- so we can build an exact itemID -> quest mapping rather than guessing.

local addon = Guda

local QuestLog = {}
addon.Modules.QuestLog = QuestLog

-- itemID -> { questID, title, needed, kind }
local itemToQuest = {}
-- questID -> title, for quests currently in the log
local activeQuests = {}
local scanPending = false

--=====================================================
-- Building the map
--=====================================================

-- Rebuild itemToQuest from the current quest log.
--
-- Cheap enough to run outright: vanilla caps the log at 20 quests and this
-- reads the engine's own cache, no tooltips involved.
function QuestLog:Rebuild()
    itemToQuest = {}
    activeQuests = {}

    if not (C_QuestLog and C_QuestLog.GetQuestIDForLogIndex) then return end

    local numEntries = GetNumQuestLogEntries and GetNumQuestLogEntries() or 0
    local missingData = false

    for index = 1, numEntries do
        local questID = C_QuestLog.GetQuestIDForLogIndex(index)
        -- Headers ("Elwynn Forest") occupy log indices too and have no questID.
        if questID and questID ~= 0 then
            local details = C_QuestLog.GetQuestDetails(questID)
            if not details then
                -- Static data not cached yet. Ask for it; QUEST_DATA_LOAD_RESULT
                -- will bring us back here.
                missingData = true
                if C_QuestLog.RequestLoadQuestByID then
                    C_QuestLog.RequestLoadQuestByID(questID)
                end
            else
                activeQuests[questID] = details.title or ("Quest " .. questID)

                -- Item objectives: "collect 8 Mor'shan Bear Pelts"
                if details.requirements then
                    for _, req in ipairs(details.requirements) do
                        if req.kind == "item" and req.id and req.id ~= 0 then
                            itemToQuest[req.id] = {
                                questID = questID,
                                title = activeQuests[questID],
                                needed = req.count,
                                kind = "objective",
                            }
                        end
                    end
                end

                -- The item the questgiver hands over on accept (read it, use
                -- it, hand it back). Not an objective, but very much a live
                -- quest item the player should not vendor.
                if details.srcItemID and details.srcItemID ~= 0 then
                    itemToQuest[details.srcItemID] = {
                        questID = questID,
                        title = activeQuests[questID],
                        needed = 1,
                        kind = "source",
                    }
                end
            end
        end
    end

    addon:Debug("QuestLog: %d active quests, %d mapped items%s",
        self:CountQuests(), self:CountItems(),
        missingData and " (some quest data still loading)" or "")
end

function QuestLog:CountQuests()
    local n = 0
    for _ in pairs(activeQuests) do n = n + 1 end
    return n
end

function QuestLog:CountItems()
    local n = 0
    for _ in pairs(itemToQuest) do n = n + 1 end
    return n
end

-- Debounced rebuild: several quest events can land in one frame (a turn-in
-- fires QUEST_TURNED_IN, QUEST_LOG_UPDATE and QUEST_REMOVED), and there is no
-- point rebuilding three times.
function QuestLog:ScheduleRebuild()
    if scanPending then return end
    scanPending = true
    Guda_ScheduleTimer(0.2, function()
        scanPending = false
        QuestLog:Rebuild()
        -- Refresh anything that displays quest state
        if addon.Modules.QuestItemBar and addon.Modules.QuestItemBar.Update then
            addon.Modules.QuestItemBar:Update()
        end
        if Guda_BagFrame and Guda_BagFrame:IsShown()
           and addon.Modules.BagFrame and addon.Modules.BagFrame.Update then
            addon.Modules.BagFrame:Update()
        end
    end)
end

--=====================================================
-- Queries
--=====================================================

-- Is this item required by a quest the player is currently on?
-- Returns: isActive, questTitle, questID, kind ("objective" or "source")
function QuestLog:GetQuestForItem(itemID)
    if not itemID then return false end
    local entry = itemToQuest[itemID]
    if not entry then return false end
    return true, entry.title, entry.questID, entry.kind
end

function QuestLog:IsActiveQuestItem(itemID)
    return itemToQuest[itemID] ~= nil
end

-- How many of this item the quest still wants, or nil if not tracked.
function QuestLog:GetRequiredCount(itemID)
    local entry = itemID and itemToQuest[itemID]
    return entry and entry.needed or nil
end

function QuestLog:GetActiveQuests()
    return activeQuests
end

--=====================================================
-- Initialization
--=====================================================

function QuestLog:Initialize()
    if not C_QuestLog then
        addon:Debug("QuestLog: C_QuestLog unavailable, quest linkage disabled")
        return
    end

    local Events = addon.Modules.Events

    -- IMPORTANT: QUEST_ACCEPTED and QUEST_REMOVED deliberately do NOT fire on
    -- login or character switch -- ClassicAPI suppresses the bulk resync so
    -- addons don't see 20 spurious accepts. So the initial map has to come
    -- from an explicit scan, not from events.
    Events:Register("PLAYER_ENTERING_WORLD", function()
        QuestLog:ScheduleRebuild()
    end, "QuestLog")

    Events:Register("QUEST_ACCEPTED", function()
        QuestLog:ScheduleRebuild()
    end, "QuestLog")

    -- Covers both turn-ins and abandons.
    Events:Register("QUEST_REMOVED", function()
        QuestLog:ScheduleRebuild()
    end, "QuestLog")

    -- Deliberately NOT registering QUEST_LOG_UPDATE: it fires constantly in
    -- vanilla (objective progress, zone changes, any log touch) and the map
    -- only depends on which quests are in the log, not on progress within
    -- them. ACCEPTED/REMOVED cover every membership change.

    -- Quest static data arriving late (RequestLoadQuestByID is async).
    Events:Register("QUEST_DATA_LOAD_RESULT", function()
        QuestLog:ScheduleRebuild()
    end, "QuestLog")

    QuestLog:ScheduleRebuild()
    addon:Debug("QuestLog module initialized")
end
