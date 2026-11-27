# docs/

## `ClassicAPI.md`

Local copy of the ClassicAPI Lua reference, fetched from:

    https://raw.githubusercontent.com/brues-code/ClassicAPI/master/docs/API.md

Downloaded 2026-11-27. **1426 KB / 33,556 lines.**

### Read this file directly. Do not fetch a summary of it.

The document is far too large to summarise safely, and summarising it has
already caused three concrete errors in this project:

1. **`C_PlayerInfo` was omitted entirely** from a fetched digest, so the
   requirements check (`C_PlayerInfo.CanUseItem`) was missed. Work proceeded
   on `C_Item.IsUsableItem` instead, which answers a completely different
   question, and a feature request was drafted for an API that already existed.
2. **The `bindType` field was renamed to `m_bonding`** in a summary — that is
   the underlying C++ member, not the Lua key. A probe reading `m_bonding`
   would have returned nil for every item and produced a false negative.
3. **The bind enum was truncated** to `0=none 1=pickup 2=equip 3=use`, dropping
   `4=Quest` — the single most valuable value in it.

Grep or read the relevant section verbatim instead:

```bash
grep -n 'C_Item.GetItemData' docs/ClassicAPI.md
sed -n '5222,5340p' docs/ClassicAPI.md
```

### Refreshing

Re-download periodically to pick up new functions:

```bash
curl -sSL -o docs/ClassicAPI.md \
  https://raw.githubusercontent.com/brues-code/ClassicAPI/master/docs/API.md
```

Then diff against the previous copy and note anything new below.

### Change log

| Date | Note |
|---|---|
| 2026-07-28 | Initial download. `CLASSIC_API_VERSION = 10705` on this client. |
| 2026-11-27 | Refreshed: 13,405 -> 33,556 lines. The reference has grown 2.5x. New since the first copy, among much else: `C_Container.GetContainerItemQuestInfo`, `GetContainerItemEquipmentSetInfo`, `IsContainerItemOpenable`, `PlayerHasHearthstone` / `UseHearthstone`, `CalculateTotalNumberOfFreeBagSlots`, `SetItemSearch`, `GetContainerItemDurability`, the `C_AddOnProfiler` namespace, `texture:SetMask`, and the mouse-propagation widget methods. The AddOns root keeps two copies (`API.md` = previous release, `API-Latest.md` = newest) so releases can be diffed. |

---

## Key findings so far

Verified on this client (see `../PERF_BASELINE.md` for probe output).

### `C_Item.GetItemDataByID(item)` — the big one

Returns the whole cached item record in **one** call: `bindType`, `classID`,
`subclassID`, `flags`, `isOpenable`, `isLootable`, `bagFamily`, `maxCount`,
`requiredLevel`, `requiredSkill`, `allowableClass`, `allowableRace`,
`useSpellID`, `spells`, `lockID`, `startQuest`, `stats`, and much more.

Returns `nil` when the item is not cached — it does **not** warm the cache.
Pair with `C_Item.RequestLoadItemDataByID`.

**The load event is `ITEM_DATA_LOAD_RESULT(itemID, success)`** — the
`RequestLoadItemDataByID` section (line 6444) is explicit about it. Other
sections mention `GET_ITEM_INFO_RECEIVED` for the `GetItemInfo` family; both
exist and are used by different call paths. If in doubt, register both and log
which fires.

**`success` is `1` or `nil`, never `false`.** The engine's printf-style event
dispatcher has no boolean token, so `nil` encodes failure. `if success then`
works; `success == false` never matches.

**`RequestLoadItemDataByID` is ASYNCHRONOUS — it cannot fill the cache for the
current frame.** Fire-and-forget: the engine escalates after ~60 ticks and
hard-times-out at ~1200 ticks (20-40s). Code that needs an answer *now* still
needs a fallback for the gap; use the event to refresh afterwards.

**But inventory items are nearly always already cached.** Per line 5328, items
in the player's inventory "are typically populated by the engine's natural
prefetch before `PLAYER_ENTERING_WORLD` returns". Only quest rewards, AH
browse targets and link hovers arrive late. So for bag/bank contents the
uncached path is a rare edge case, not the common one.

Note also the warning at line 6481: calling `RequestLoadItemData` early
(addon-load / `PLAYER_ENTERING_WORLD`) can **race the engine's own prefetch and
leave an item permanently pending**. Do not bulk-warm at login.

Fields that map onto Guda's remaining tooltip scans:

| Guda property | Currently derived by | `GetItemData` field |
|---|---|---|
| Quest item | localized strings + `DB/QuestItems.lua` + Juju exclusion table | `bindType == 4` |
| **Quest starter** | `"begins a quest"` string match | **`startQuest ~= 0`** — exact |
| Bind on equip | `"binds when equipped"` scan | `bindType == 2` |
| Permanent enchant | `"permanently"` scan | `useSpellID` / `spells` |
| Quest usable | **RGB colour heuristic** on `"use:"` | `useSpellID ~= nil` |
| Unique | `^unique$` scan | `maxCount == 1` |
| Specialized bag type | `"soul bag"` / `"quiver"` scan | `bagFamily` bitmask |
| Openable (clams/lockboxes) | hardcoded 4-item `CLAM_IDS` table | `isOpenable` / `lockID` |
| Item category rules | English `class`/`subclass` string compares | `classID` / `subclassID` |

`startQuest` is notable: it is the exact answer to "does this item begin a
quest", which the addon currently guesses from tooltip phrasing in four
languages' worth of string patterns it does not have.

### Still with no API equivalent

- **Food vs Drink.** Both are subclass `"Food & Drink"`. Only the tooltip
  distinguishes them (`"while eating"` / `"while drinking"`), so
  `Utils:GetConsumableRestoreTag` stays.
- **Junk (white-equippable branch).** The heuristic asks whether a white item
  has any yellow `Use:`/`Equip:` line or green text worth keeping. `stats`
  being non-empty plus `useSpellID` may approximate it, but it is a judgement
  call rather than a lookup.

### Other confirmed behaviour

- `C_PlayerInfo.CanUseItem(itemID)` — class, race, level **and skill
  proficiency**. Replaced the entire red-text heuristic in Stage 2.
- `C_Item.IsUsableItem` means *"has an activatable on-use effect right now"*,
  **not** "meets requirements". Disagreed with the requirements check on 49 of
  78 items.
- `debugprofilestop()` returns **nanoseconds** on this client, not ms.
- `GetItemInfo(link)` returns **nil** — resolve by numeric itemID or name.
- Vanilla `GetItemInfo` and `C_Item.GetItemInfo` have **different field
  layouts**; vanilla has no `itemLevel` field.
