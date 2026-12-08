-- Guda Main Initialization
-- Sets up all modules and auto-save system

local addon = Guda
local L = Guda_L

local Main = {}
addon.Modules.Main = Main

-- Initialize addon
function Main:Initialize()
    -- Core/Init.lua sets this when the ClassicAPI gate fails. It has already
    -- printed the reason; bail out silently rather than erroring per-module.
    if addon.APIMissing then
        return
    end

    -- Wait for PLAYER_LOGIN to ensure saved variables are loaded
    addon.Modules.Events:OnPlayerLogin(function()
        addon:Print(L["Initializing..."])

        -- Initialize database
        addon.Modules.DB:Initialize()

        -- Initialize cross-account sharing (optional, requires GudaIO DLL)
        if addon.Modules.SharedData and addon.Modules.SharedData.Initialize then
            addon.Modules.SharedData:Initialize()
        end

        -- Initialize item detection (before scanners, as they may use it)
        if addon.Modules.ItemDetection then
            addon.Modules.ItemDetection:Initialize()
        end

        -- Initialize scanners
        addon.Modules.BagScanner:Initialize()
        addon.Modules.BankScanner:Initialize()
        addon.Modules.MailboxScanner:Initialize()
        addon.Modules.MoneyTracker:Initialize()
		addon.Modules.EquipmentScanner:Initialize()

        -- Quest log linkage: maps bag items to the quests that actually need
        -- them, so quest state can drive the UI instead of per-item guesses.
        if addon.Modules.QuestLog then
            addon.Modules.QuestLog:Initialize()
        end

        -- Initialize equipment sets (Outfitter/ItemRack integration)
        if addon.Modules.EquipmentSets then
            addon.Modules.EquipmentSets:Initialize()
        end

        -- Initialize UI
        addon:Print(L["Initializing UI..."])
        addon.Modules.BagFrame:Initialize()
        addon.Modules.BankFrame:Initialize()
        addon.Modules.MailboxFrame:Initialize()
        
        addon:Debug("Checking QuestItemBar module...")
        if addon.Modules.QuestItemBar and addon.Modules.QuestItemBar.isLoaded then
            addon:Debug("QuestItemBar module found and loaded, initializing...")
            local success, err = pcall(function() addon.Modules.QuestItemBar:Initialize() end)
            if not success then
                addon:Error("Failed to initialize QuestItemBar: %s", tostring(err))
            end
        else
            if not addon.Modules.QuestItemBar then
                addon:Error("QuestItemBar module table is MISSING from addon.Modules!")
            else
                addon:Error("QuestItemBar module file failed to load (isLoaded is nil)!")
            end
        end

        addon:Debug("Checking TrackedItemBar module...")
        if addon.Modules.TrackedItemBar and addon.Modules.TrackedItemBar.isLoaded then
            addon:Debug("TrackedItemBar module found and loaded, initializing...")
            local success, err = pcall(function() addon.Modules.TrackedItemBar:Initialize() end)
            if not success then
                addon:Error("Failed to initialize TrackedItemBar: %s", tostring(err))
            end
        end
        
        addon.Modules.SettingsPopup:Initialize()

        -- Apply initial transparency settings
        if Guda_ApplyBackgroundTransparency then
            Guda_ApplyBackgroundTransparency()
        end

        -- Initialize tooltip
        if addon.Modules.Tooltip then
            addon.Modules.Tooltip:Initialize()
        else
            addon:Error("Tooltip module not loaded!")
        end

        -- Initialize auto-loot handler (LOOT_OPENED listener)
        if addon.Modules.AutoLoot and addon.Modules.AutoLoot.Initialize then
            addon.Modules.AutoLoot:Initialize()
        end

        -- Initialize clam opener (registers BAG_UPDATE for auto-open)
        if addon.Modules.ClamOpener and addon.Modules.ClamOpener.Initialize then
            addon.Modules.ClamOpener:Initialize()
        end

        -- (CacheWarmer removed: it existed to pre-warm ~80 synchronous tooltip
        -- scans before the first bag open. Those scans are gone, and measuring
        -- with it disabled showed no difference in open time, scan count or
        -- cache hit rates.)

        -- Setup slash commands
        Main:SetupSlashCommands()

        -- Build the native AddOn Options pages LAST, and inside a pcall: an
        -- error while building the panel must not abort the rest of startup
        -- (the addon's real work is already done above, but anything added
        -- after this point would be skipped).
        if addon.Modules.Options and addon.Modules.Options.Build then
            local ok, err = pcall(addon.Modules.Options.Build, addon.Modules.Options)
            if not ok then
                -- Unchanged, so it keeps its "file:line:" and reaches BugSack.
                geterrorhandler()(err)
            end
        end

        -- Mark addon ready for keybind wrappers and process any pending toggles
        addon._ready = true
        if addon._pendingToggleBags then
            addon._pendingToggleBags = false
            if addon.Modules.BagFrame and addon.Modules.BagFrame.Toggle then
                addon.Modules.BagFrame:Toggle()
            end
        end
        if addon._pendingToggleBank then
            addon._pendingToggleBank = false
            if addon.Modules.BankFrame and addon.Modules.BankFrame.Toggle then
                addon.Modules.BankFrame:Toggle()
            end
        end

        addon:Debug("Initialization complete")
        addon:Print(L["Ready! Type /guda to open bags"])
    end, "Main")
end

-- Setup slash commands
function Main:SetupSlashCommands()
    SLASH_Guda1 = "/Guda"
    SLASH_Guda2 = "/guda"

    SlashCmdList["Guda"] = function(msg)
        msg = string.lower(msg or "")

        if msg == "" or msg == "bags" then
            -- Toggle bags
            addon.Modules.BagFrame:Toggle()

        elseif msg == "bank" then
            -- Toggle bank
            addon.Modules.BankFrame:Toggle()

        elseif msg == "mail" or msg == "mailbox" then
            -- Toggle mailbox
            addon.Modules.MailboxFrame:Toggle()

        elseif msg == "sort" then
            -- Route through the same handler as the Sort button. The handler
            -- carries logic this command used to skip entirely:
            --   * category view does a stack merge, not a reorder (reordering
            --     slots is invisible when CategoryManager controls the display)
            --   * refuses to sort another character's cached bags
            --   * runs the managed multi-pass loop via ExecuteSort so the sort
            --     actually converges
            -- No fallback: the old SortEngine:SortBags() duplicate was a
            -- single-pass implementation that ignored pinned slots, so falling
            -- back to it would silently do the wrong thing.
            if Guda_BagFrame_Sort then
                Guda_BagFrame_Sort()
            else
                addon:Print("Sort unavailable: bag frame not loaded.")
            end

        elseif msg == "sortbank" then
            -- Same reasoning as /guda sort above; the bank handler also checks
            -- that the bank window is actually open.
            if Guda_BankFrame_Sort then
                Guda_BankFrame_Sort()
            else
                addon:Print("Bank sort unavailable: bank frame not loaded.")
            end

        elseif msg == "sortdry" or msg == "sort dryrun" then
            -- Compute the full sort plan and print it WITHOUT moving anything.
            -- With no test harness available this is the closest thing to a
            -- dry run for the only code in the addon that mutates inventory.
            local SE = addon.Modules.SortEngine
            if not (SE and SE.SetDryRun) then
                addon:Print("Dry-run not available")
                return
            end
            -- Calls SortBagsPass directly, so note two differences from
            -- /guda sort and the Sort button:
            --   * ONE pass. The pass is synchronous, so its log is complete
            --     when it returns; the managed loop is timer-driven and would
            --     leave us printing an empty log. Later passes are not shown.
            --   * No view check. In category view the button merges stacks
            --     instead of reordering, whereas this always plans a reorder.
            SE:SetDryRun(true)
            local ok, err = pcall(function() SE:SortBagsPass() end)
            if not ok then
                SE:SetDryRun(false)
                addon:Print("Dry run failed: %s", tostring(err))
                return
            end
            local log = SE:GetDryRunLog() or {}
            addon:Print("=== sort dry run (one pass): %d planned moves ===", table.getn(log))
            for i, m in ipairs(log) do
                if i > 40 then
                    addon:Print("  ... %d more", table.getn(log) - 40)
                    break
                end
                if m.kind == "move" then
                    addon:Print("  move x%s  %d:%d -> %d:%d",
                        tostring(m.count), m.aBag, m.aSlot, m.bBag, m.bSlot)
                else
                    addon:Print("  swap     %d:%d <-> %d:%d",
                        m.aBag, m.aSlot, m.bBag, m.bSlot)
                end
            end
            SE:SetDryRun(false)
            addon:Print("=== nothing was moved ===")

        elseif msg == "opencontainers" or msg == "containers"
            or msg == "openclams" or msg == "clams" then
            -- Open every openable container in bags. The clam-era command
            -- names are kept as aliases so existing macros keep working.
            addon.Modules.ClamOpener:Open()

        elseif msg == "debug" then
            -- Toggle debug
            addon.DEBUG = not addon.DEBUG
            addon:Print(L["Debug mode: %s"], addon.DEBUG and L["ON"] or L["OFF"])

        elseif msg == "debugsort" then
            -- Toggle debug sort (verbose sorting output)
            addon.DEBUG_SORT = not addon.DEBUG_SORT
            addon:Print(L["Debug sort mode: %s"], addon.DEBUG_SORT and L["ON"] or L["OFF"])

        elseif msg == "debugcat" then
            -- Toggle debug category view (for troubleshooting layout issues)
            addon.DEBUG_CATEGORY = not addon.DEBUG_CATEGORY
            addon:Print(L["Debug category mode: %s"], addon.DEBUG_CATEGORY and L["ON"] or L["OFF"])

        elseif msg == "quest" then
            -- Toggle quest bar
            local show = not addon.Modules.DB:GetSetting("showQuestBar")
            addon.Modules.DB:SetSetting("showQuestBar", show)
            addon.Modules.QuestItemBar:Update()
            addon:Print(L["Quest bar: %s"], show and L["ON"] or L["OFF"])

        elseif msg == "track" then
            -- Toggle tracked items bar visibility
            local frame = Guda_TrackedItemBar
            if frame then
                if frame:IsShown() then
                    frame:Hide()
                else
                    frame:Show()
                end
            end

        elseif msg == "options" or msg == "config" then
            -- Open the native AddOn Options pages (Game Menu > AddOn Options).
            -- Falls back to Guda's own window if the panel did not build.
            if not (addon.Modules.Options and addon.Modules.Options:Open()) then
                if Guda_OpenSettings then
                    Guda_OpenSettings()
                else
                    addon:Print(L["Settings window not available"])
                end
            end

        elseif msg == "settings" then
            -- Guda's own settings window, which still owns the category editor
            -- and the guide. Kept separate from "options" so both are reachable.
            if Guda_OpenSettings then
                Guda_OpenSettings()
            elseif addon.Modules.SettingsPopup and addon.Modules.SettingsPopup.Toggle then
                addon.Modules.SettingsPopup:Toggle()
            else
                addon:Print(L["Settings window not available"])
            end

        elseif msg == "cleanup" then
            -- Cleanup old characters
            addon.Modules.DB:CleanupOldCharacters()

        elseif msg == "perf" or msg == "performance" then
            -- Show performance statistics
            if addon.Modules.Utils and addon.Modules.Utils.PrintPerformanceStats then
                addon.Modules.Utils:PrintPerformanceStats()
            else
                addon:Print(L["Performance stats not available"])
            end
            -- Also show category cache stats
            if addon.Modules.CategoryManager and addon.Modules.CategoryManager.GetCacheStats then
                local stats = addon.Modules.CategoryManager:GetCacheStats()
                addon:Print("Category Cache: %d hits, %d misses (%.1f%% hit rate)",
                    stats.hits, stats.misses, stats.hitRate)
            end
            -- Show tooltip cache stats
            if addon.Modules.Utils and addon.Modules.Utils.GetTooltipCacheStats then
                local stats = addon.Modules.Utils:GetTooltipCacheStats()
                addon:Print("Tooltip Cache: %d hits, %d misses (%.1f%% hit rate)",
                    stats.hits, stats.misses, stats.hitRate)
            end
            -- Show item detection cache stats
            if addon.Modules.ItemDetection and addon.Modules.ItemDetection.GetCacheStats then
                local stats = addon.Modules.ItemDetection:GetCacheStats()
                addon:Print("ItemDetection Cache: %d hits, %d misses (%.1f%% hit rate, %d items)",
                    stats.hits, stats.misses, stats.hitRate, stats.size)
            end
            -- Show button pool stats
            if Guda_GetButtonPoolStats then
                local stats = Guda_GetButtonPoolStats()
                addon:Print("Button Pool: %d total (%d shown, %d hidden, %d inUse, %d available, max %d)",
                    stats.total, stats.shown, stats.hidden, stats.inUse, stats.available, stats.maxSize)
            end
            -- Tagged profiler: the ClassicAPI migration baseline
            if addon.Perf then
                addon.Perf:Print()
            end

        elseif msg == "scans" then
            -- Tooltip scan counters + cache hit rates. This is the headline
            -- metric for the ClassicAPI migration: scans should fall stage
            -- over stage. Record the output before starting Stage 1.
            addon:Print("=== Guda Tooltip Scans ===")
            -- Short labels and narrow padding so each line fits one chat row.
            local total = 0
            if addon.Perf then
                for _, e in ipairs(addon.Perf:GetSorted()) do
                    if string.find(e.tag, "^TooltipScan%.") then
                        local _, _, short = string.find(e.tag, "%.([^%.]+)$")
                        addon:Print("  %-18s n=%d", short or e.tag, e.count)
                        total = total + e.count
                    end
                end
            end
            addon:Print("  TOTAL scans: %d", total)
            if addon.Modules.Utils and addon.Modules.Utils.GetTooltipCacheStats then
                local s = addon.Modules.Utils:GetTooltipCacheStats()
                addon:Print("Tooltip:  %d hit / %d miss (%.0f%%)", s.hits, s.misses, s.hitRate)
            end
            if addon.Modules.ItemDetection and addon.Modules.ItemDetection.GetCacheStats then
                local s = addon.Modules.ItemDetection:GetCacheStats()
                addon:Print("ItemDet:  %d hit / %d miss (%.0f%%, %d items)",
                    s.hits, s.misses, s.hitRate, s.size)
            end
            if addon.Modules.CategoryManager and addon.Modules.CategoryManager.GetCacheStats then
                local s = addon.Modules.CategoryManager:GetCacheStats()
                addon:Print("Category: %d hit / %d miss (%.0f%%)", s.hits, s.misses, s.hitRate)
            end


        elseif msg == "quests" then
            -- Show the item -> active quest map built from the quest log.
            local QL = addon.Modules.QuestLog
            if not QL then
                addon:Print("QuestLog module not loaded.")
                return
            end
            QL:Rebuild()
            local quests = QL:GetActiveQuests()
            addon:Print("=== Active quests (%d) ===", QL:CountQuests())
            for questID, title in pairs(quests) do
                addon:Print("  [%d] %s", questID, tostring(title))
            end
            addon:Print("=== Items linked to active quests (%d) ===", QL:CountItems())
            for bagID = 0, 4 do
                for slotID = 1, (GetContainerNumSlots(bagID) or 0) do
                    local info = C_Container.GetContainerItemInfo(bagID, slotID)
                    if info and info.itemID then
                        local active, title, _, kind = QL:GetQuestForItem(info.itemID)
                        if active then
                            addon:Print("  %s (%s) -> %s",
                                tostring(info.itemName), tostring(kind), tostring(title))
                        end
                    end
                end
            end

        elseif msg == "perfreset" then
            -- Reset performance statistics
            if addon.Modules.Utils and addon.Modules.Utils.ResetPerformanceStats then
                addon.Modules.Utils:ResetPerformanceStats()
                addon:Print(L["Performance stats reset"])
            end
            -- Also clear category cache
            if addon.Modules.CategoryManager and addon.Modules.CategoryManager.ClearCache then
                addon.Modules.CategoryManager:ClearCache()
            end
            -- Clear tooltip cache
            if addon.Modules.Utils and addon.Modules.Utils.ClearTooltipCache then
                addon.Modules.Utils:ClearTooltipCache()
            end
            -- Clear item detection cache
            if addon.Modules.ItemDetection and addon.Modules.ItemDetection.ClearCache then
                addon.Modules.ItemDetection:ClearCache()
            end
            -- Reset the tagged profiler
            if addon.Perf then
                addon.Perf:Reset()
                addon:Print("Profiler reset.")
            end

        elseif msg == "poolreset" then
            -- Reset button pool (only safe when no frames are visible)
            local bagFrame = getglobal("Guda_BagFrame")
            local bankFrame = getglobal("Guda_BankFrame")
            if (bagFrame and bagFrame:IsShown()) or (bankFrame and bankFrame:IsShown()) then
                addon:Print(L["Cannot reset pool while bag/bank frames are open. Close them first."])
            else
                if Guda_ResetButtonPool then
                    Guda_ResetButtonPool()
                    addon:Print(L["Button pool reset. Pool is now empty."])
                else
                    addon:Print(L["Button pool reset function not available."])
                end
            end

        elseif msg == "help" then
            -- Show help
            addon:Print(L["Commands:"])
            addon:Print(L["/guda - Toggle bags"])
            addon:Print(L["/guda bank - Toggle bank"])
            addon:Print(L["/guda mail - Toggle mailbox"])
            addon:Print(L["/guda settings - Open settings"])
            addon:Print(L["/guda sort - Sort bags"])
            addon:Print(L["/guda sortbank - Sort bank"])
            addon:Print(L["/guda openclams - Open all containers in bags"])
            addon:Print(L["/guda track - Toggle item tracking"])
            addon:Print(L["/guda debug - Toggle debug mode"])
            addon:Print(L["/guda debugsort - Toggle sort debug output"])
            addon:Print(L["/guda cleanup - Remove old characters"])
            addon:Print(L["/guda perf - Show performance stats"])
            addon:Print("/guda scans - Show tooltip scan counts and cache hit rates")
            addon:Print(L["/guda perfreset - Reset performance stats"])
            addon:Print(L["/guda poolreset - Reset button pool (debug)"])

        else
            addon:Print(L["Unknown command. Type /guda help for commands"])
        end
    end

    addon:Debug("Slash commands registered")
end

-- Run initialization
Main:Initialize()
