# In-game test status

What has actually been exercised on Turtle WoW 1.12.1 + ClassicAPI, and what
has not. Kept because the commit messages for `eac8e25` .. `6648c41` each say
"NOT yet tested in game", which is now wrong for most of it — this file is the
correction rather than a history rewrite.

Covers commits `eac8e25`, `b0e6bad`, `094229c`, `6648c41`.

## Passed

Tested 2026-12-09 against `6648c41`.

| Area | What was checked |
|---|---|
| AddOn Options pages | All six render (Guda + Hot Keys, Bars, Categories, Icons, Layout); checkboxes apply, persist, and survive `/reload` |
| Hot Keys page | Four groups listed; both "use item" rows read "Any click except Shift"; keybind list and "Open Key Bindings" work |
| Hot-key registry | Ctrl+Right lock, Alt+Right pin (incl. empty slots), Alt+Left track, Shift+Left link, Alt+Left untrack, Right-Click gold menu |
| **Ctrl+Right on mailbox item** | Previews. The button-agnostic case that a naive `CTRL-LeftButton` binding would have broken |
| **Ctrl+Left on Tracked Item Bar** | Uses the item. The negative-guard case (`not IsShiftKeyDown()`) that "Left-Click" would have broken |
| O1 live bank counts | Correct with the bank closed, and **updates immediately** after moving items in or out — previously showed the last bank visit's figure |
| O1 keyring | A key shows no phantom bank count, so the negative-difference guard holds |
| O4 quest markers | Unaccepted starter shows `!`; **accepting the quest turns it to `?`** with the golden border intact; plain quest items unchanged |

The two bindable-detection fixes found during batch 6 are confirmed by the
mailbox and Tracked Item Bar rows above: both would have regressed had the
combinations been taken from the old descriptive table instead of read out of
the handlers.

## Not yet tested

| Area | Commit | Blocked on |
|---|---|---|
| Durability bar (O6) | `b0e6bad` | Needs damaged equipment |
| O5 native equipment sets | `094229c` | `C_EquipmentSet.GetNumEquipmentSets()` returns 0 — no native sets saved yet |
| Bag replacement | `eac8e25` | Swapping an occupied bag; outstanding since the batch-3 timer change |

To check whether O5 is testable yet:

```
/script DEFAULT_CHAT_FRAME:AddMessage(C_EquipmentSet.GetNumEquipmentSets())
```

Greater than 0 means native sets exist: their names should appear as bag
categories, and creating or deleting one should update them without a
`/reload`.

## Known-unconverted

`questbar.clearQuestSlot` is marked `pendingConversion` in `Core/HotKeys.lua`.
Both handler sites in `UI/QuestItemBar.lua` split the combination across an
outer `arg1 == "RightButton"` and an inner `IsAltKeyDown()`, one falling
through via `elseif` to "use item". Converting it requires restructuring that
branch, which is a behaviour change — deferred to batch 7 deliberately, not
overlooked.
