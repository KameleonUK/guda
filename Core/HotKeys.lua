-- Guda Hot Keys Module
--
-- One registry for every modifier+click action in the addon. Both the click
-- handlers and the Hot Keys options page read it, so the page can never drift
-- out of step with what the handlers actually do -- which is what happened
-- while the two were maintained separately.
--
-- KEYED PER ACTION, not per combination. Each action owns its combo:
--
--     bindings["bagitem.lockItem"] = "CTRL-RightButton"
--
-- The alternative, keying a table by combination, cannot express what this
-- addon already does. "ALT-LeftButton" means "track this item" on a bag item
-- and "stop tracking it" on the Tracked Item Bar. Those are two actions
-- sharing one combo quite deliberately, and no player would call them a
-- conflict -- but a combination-keyed table holds one action per key and so
-- would force them to collide. Keying per action lets a combo repeat across
-- contexts while still being unique within one.
--
-- The cost is that conflicts have to be CHECKED FOR rather than prevented by
-- the structure. GetConflicts below is that check.
--
-- This module is DATA AND LOOKUP ONLY. It deliberately contains no click
-- handling and no saved-variable writes. Batch 6 introduces it and converts
-- the handlers to ask it whether a combo matched; rebinding (batch 7) adds the
-- storage and the dropdowns on top without touching the handlers again.

local addon = Guda

local HotKeys = {}
addon.Modules.HotKeys = HotKeys

--=============================================================================
-- Contexts
--=============================================================================
-- A context is the frame a click lands on. The same combination may appear
-- once in each context.

HotKeys.CONTEXT_BAGITEM    = "bagitem"
HotKeys.CONTEXT_TRACKEDBAR = "trackedbar"
HotKeys.CONTEXT_QUESTBAR   = "questbar"
HotKeys.CONTEXT_WINDOW     = "window"

-- Display order and labels for the options page.
HotKeys.CONTEXTS = {
    { id = "bagitem",    label = "Bag & bank items" },
    { id = "trackedbar", label = "Tracked Item Bar" },
    { id = "questbar",   label = "Quest Item Bar" },
    { id = "window",     label = "Windows" },
}

--=============================================================================
-- Combination strings
--=============================================================================
-- Format: zero or more modifiers in the fixed order ALT, CTRL, SHIFT, each
-- followed by "-", then the button. Matches the shape Blizzard's own binding
-- strings use ("ALT-CTRL-SHIFT-X"), so the fixed order is not arbitrary and
-- keeps one combo from having two spellings.
--
-- Buttons: LeftButton, RightButton, MiddleButton, Button4, Button5.
-- Drag is a separate gesture, not a click, so drags are described on the
-- options page but are NOT bindable actions and carry bindable = false.

HotKeys.MOD_ORDER = { "ALT", "CTRL", "SHIFT" }

HotKeys.BUTTONS = {
    { id = "LeftButton",   label = "Left-Click" },
    { id = "RightButton",  label = "Right-Click" },
    { id = "MiddleButton", label = "Middle-Click" },
    { id = "Button4",      label = "Mouse Button 4" },
    { id = "Button5",      label = "Mouse Button 5" },
}

local BUTTON_LABEL = {}
for _, b in ipairs(HotKeys.BUTTONS) do
    BUTTON_LABEL[b.id] = b.label
end

local MOD_LABEL = { ALT = "Alt", CTRL = "Ctrl", SHIFT = "Shift" }

-- Build a combination string from the modifiers currently held plus a button.
-- Returns nil without a button, so a caller can pass arg1 straight through.
function HotKeys:BuildCombo(button)
    if not button then return nil end
    local combo = ""
    if IsAltKeyDown() then combo = combo .. "ALT-" end
    if IsControlKeyDown() then combo = combo .. "CTRL-" end
    if IsShiftKeyDown() then combo = combo .. "SHIFT-" end
    return combo .. button
end

-- Turn a combination string into something readable: "Ctrl + Right-Click".
function HotKeys:ComboText(combo)
    if not combo or combo == "" then return "" end

    local parts = {}
    local rest = combo

    -- Walk the fixed modifier order rather than splitting on "-", because
    -- the button names contain no "-" but a future one might.
    for _, mod in ipairs(self.MOD_ORDER) do
        local prefix = mod .. "-"
        local plen = string.len(prefix)
        if string.sub(rest, 1, plen) == prefix then
            table.insert(parts, MOD_LABEL[mod] or mod)
            rest = string.sub(rest, plen + 1)
        end
    end

    table.insert(parts, BUTTON_LABEL[rest] or rest)
    return table.concat(parts, " + ")
end

--=============================================================================
-- Actions
--=============================================================================
-- Each entry:
--   id        unique within its context
--   context   which frame the click lands on
--   default   the combination string as the addon has always shipped it
--   label     short name, used by the rebinding dropdowns in batch 7
--   what      the description shown on the Hot Keys page
--   bindable  false for gestures that are documented but cannot be rebound
--             (drags, and hover interactions)
--
-- The order here is the order the options page lists them.

HotKeys.ACTIONS = {
    --- Bag & bank items ------------------------------------------------------
    {
        id = "lockItem", context = "bagitem",
        default = "CTRL-RightButton",
        label = "Lock or unlock item",
        what = "Lock or unlock the item, so sorting skips it and it cannot be disenchanted. On an item in an equipment set (with set protection on) this toggles that item's exception instead.",
    },
    {
        id = "pinSlot", context = "bagitem",
        default = "ALT-RightButton",
        label = "Pin or unpin slot",
        what = "Pin or unpin the slot. A pinned slot is left alone by sorting. Works on empty slots too.",
    },
    {
        id = "trackItem", context = "bagitem",
        default = "ALT-LeftButton",
        label = "Track item",
        what = "Track the item. A unique quest item goes to the Quest Item Bar; anything else toggles on the Tracked Item Bar with a running count.",
    },
    {
        id = "linkItem", context = "bagitem",
        default = "SHIFT-LeftButton",
        label = "Link item in chat",
        what = "Put the item link in the chat box. For cached items: another character's bags, a read-only view, or the bank while it is closed.",
    },
    {
        id = "previewMail", context = "bagitem",
        -- Button-agnostic by design: the handler tests IsControlKeyDown()
        -- with ANY button, so Ctrl plus either mouse button previews. Pinning
        -- it to CTRL-LeftButton would quietly stop Ctrl+Right-Click working
        -- on mail, so it is not bindable as a single combo.
        bindable = false,
        label = "Preview mailbox item",
        what = "On a mailbox item, previews it. This is the only click a mailbox item accepts.",
        gesture = "Ctrl + Click",
    },
    {
        id = "pickUpItem", context = "bagitem",
        default = "LeftButton",
        bindable = false,
        label = "Pick up item",
        what = "Pick the item up. In category view, dropping it on another item moves it to that item's category.",
        gesture = "Left-Drag",
    },

    --- Tracked Item Bar -----------------------------------------------------
    {
        id = "useItem", context = "trackedbar",
        -- Not a positive combo: the handler's test is "not IsShiftKeyDown()",
        -- so ANY click that is not Shift-held uses the item (Shift being
        -- reserved for dragging the bar). Binding it to a single combo would
        -- stop Ctrl- or Right-clicks using the item, which work today.
        bindable = false,
        label = "Use item",
        what = "Use the item.",
        gesture = "Any click except Shift",
    },
    {
        id = "untrackItem", context = "trackedbar",
        default = "ALT-LeftButton",
        label = "Stop tracking item",
        what = "Stop tracking the item and take it off the bar.",
    },
    {
        id = "moveBar", context = "trackedbar",
        default = "SHIFT-LeftButton",
        bindable = false,
        label = "Move the bar",
        what = "Move the bar. Its position is saved.",
        gesture = "Shift + Left-Drag",
    },

    --- Quest Item Bar -------------------------------------------------------
    {
        id = "useQuestItem", context = "questbar",
        -- Same negative guard as the Tracked Item Bar: left OR right click
        -- uses the item so long as Shift is not held. Left-click with an item
        -- on the cursor pins it instead.
        bindable = false,
        label = "Use quest item",
        what = "Use the quest item, with either mouse button. Carrying an item and left-clicking pins it into that slot instead.",
        gesture = "Any click except Shift",
    },
    {
        id = "clearQuestSlot", context = "questbar",
        default = "ALT-RightButton",
        label = "Clear pinned item",
        what = "Clear the slot's pinned item.",
        -- NOT yet routed through Matches(). Both handler sites in
        -- UI/QuestItemBar.lua split this combo across an outer
        -- `arg1 == "RightButton"` branch and an inner IsAltKeyDown(), and one
        -- of them falls through via elseif to "use item". Rebinding this to a
        -- left-click would never reach the inner test, so converting it means
        -- restructuring that branch -- a behaviour change, which batch 6 is
        -- not. Batch 7 does it alongside the storage.
        pendingConversion = true,
    },
    {
        id = "moveQuestBar", context = "questbar",
        default = "SHIFT-LeftButton",
        bindable = false,
        label = "Move the bar",
        what = "Move the bar. Its position is saved.",
        gesture = "Shift + Left-Drag",
    },
    {
        id = "pickQuestItem", context = "questbar",
        bindable = false,
        label = "Choose a quest item",
        what = "Hovering a slot opens a list of your other quest items; clicking one pins it to that slot.",
        gesture = "Hover, then click",
    },

    --- Windows --------------------------------------------------------------
    {
        id = "goldMenu", context = "window",
        default = "RightButton",
        label = "Gold tracking menu",
        what = "On the money display, in bags or at the bank: opens the gold tracking menu, where characters can be shown, hidden or removed.",
    },
    {
        id = "moveWindow", context = "window",
        default = "LeftButton",
        bindable = false,
        label = "Move the window",
        what = "Move the bag window, by its body, toolbar, money area or item area. Blocked while \"Lock bag window position\" is on.",
        gesture = "Left-Drag",
    },
}

--=============================================================================
-- Lookup
--=============================================================================

-- Index by "context.id" for direct access.
local byKey = {}
for _, action in ipairs(HotKeys.ACTIONS) do
    byKey[action.context .. "." .. action.id] = action
end

function HotKeys:GetAction(context, id)
    return byKey[context .. "." .. id]
end

-- The combination currently bound to an action.
--
-- Batch 6 always returns the default. Batch 7 adds the saved-variable lookup
-- here and nowhere else, so no handler changes a second time.
function HotKeys:GetCombo(context, id)
    local action = byKey[context .. "." .. id]
    if not action then return nil end
    return action.default
end

-- Does the click now in progress match this action?
--
-- This is what the click handlers call. It replaces hand-written modifier
-- tests, so a rebound combo takes effect everywhere at once.
--
-- Checks the combination ONLY. Every handler keeps its own guards (hasItem,
-- otherChar, isReadOnly and so on), because those are about whether the
-- action is legal on this slot, not about which keys are held.
function HotKeys:Matches(context, id, button)
    local combo = self:GetCombo(context, id)
    if not combo then return false end
    return self:BuildCombo(button) == combo
end

-- Readable text for an action's current combination, for the options page.
-- Gestures carry their own wording, since "Left-Drag" is not a combo string.
function HotKeys:GetComboText(context, id)
    local action = byKey[context .. "." .. id]
    if not action then return "" end
    if action.gesture then return action.gesture end
    return self:ComboText(self:GetCombo(context, id))
end

-- Actions in one context, in declaration order.
function HotKeys:GetActionsForContext(context)
    local list = {}
    for _, action in ipairs(self.ACTIONS) do
        if action.context == context then
            table.insert(list, action)
        end
    end
    return list
end

--=============================================================================
-- Conflicts
--=============================================================================

-- Every bindable combination not currently claimed, within one context.
-- Batch 7's dropdowns offer this list.
function HotKeys:GetAvailableCombos(context)
    local taken = {}
    for _, action in ipairs(self.ACTIONS) do
        if action.context == context and action.bindable ~= false then
            local combo = self:GetCombo(context, action.id)
            if combo then taken[combo] = true end
        end
    end

    local available = {}
    -- All 8 modifier subsets x each button. Built in the fixed MOD_ORDER so
    -- the generated strings match BuildCombo exactly.
    local prefixes = { "", "ALT-", "CTRL-", "SHIFT-",
                       "ALT-CTRL-", "ALT-SHIFT-", "CTRL-SHIFT-",
                       "ALT-CTRL-SHIFT-" }
    for _, button in ipairs(self.BUTTONS) do
        for _, prefix in ipairs(prefixes) do
            local combo = prefix .. button.id
            if not taken[combo] then
                table.insert(available, combo)
            end
        end
    end
    return available
end

-- Actions sharing a combination within the same context.
--
-- Returns a table of { context = , combo = , actions = { id, id } }, empty
-- when there are none. A combo repeated across DIFFERENT contexts is not a
-- conflict: that is the ALT-LeftButton case this registry exists to allow.
function HotKeys:GetConflicts()
    local conflicts = {}

    for _, ctx in ipairs(self.CONTEXTS) do
        local seen = {}
        for _, action in ipairs(self.ACTIONS) do
            if action.context == ctx.id and action.bindable ~= false then
                local combo = self:GetCombo(ctx.id, action.id)
                if combo then
                    if not seen[combo] then seen[combo] = {} end
                    table.insert(seen[combo], action.id)
                end
            end
        end

        for combo, ids in pairs(seen) do
            if table.getn(ids) > 1 then
                table.insert(conflicts, {
                    context = ctx.id,
                    combo = combo,
                    actions = ids,
                })
            end
        end
    end

    return conflicts
end
