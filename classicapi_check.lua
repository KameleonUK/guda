-- First file in Guda_ClassicAPI.toc.
--
-- ClassicAPI selects that TOC, so the DLL is loaded by the time this runs; what this file checks is
-- that the DLL is new enough to provide every function Guda calls. If anything is missing, Main.lua's
-- entry point returns early (it checks GUDA_CLASSICAPI_MISSING) instead of erroring mid-use.
--
-- Keep REQUIRED in sync with the code. To re-derive it:
--     grep -rhoE 'C_[A-Za-z]+\.[A-Za-z_]+' --include=*.lua .
-- Widget and texture METHODS (texture:SetMask, frame:SetPassThroughButtons) cannot go in this list --
-- they are not globals. Guard those at the call site with `if obj.Method then`.

local REQUIRED = {
	-- Containers
	'C_Container.GetContainerItemInfo',
	'C_Container.GetContainerNumFreeSlots',
	'C_Container.GetContainerItemCharges',
	'C_Container.SwapItems',
	'C_Container.MoveItem',
	'C_Container.IsContainerItemOpenable',

	-- Items
	'C_Item.GetItemInfo',
	'C_Item.GetItemInfoInstant',
	'C_Item.GetItemDataByID',
	'C_Item.RequestLoadItemDataByID',
	'C_Item.IsItemDataCachedByID',
	'C_Item.GetItemFamily',
	'C_Item.GetItemSpell',
	'C_Item.GetItemCount',

	-- Player / usability
	'C_PlayerInfo.CanUseItem',

	-- New-item glow
	'C_NewItems.IsNewItem',
	'C_NewItems.RemoveNewItem',

	-- Timers (Guda_ScheduleTimer is built on NewTimer; see Core/Utils.lua)
	'C_Timer.NewTimer',
	'C_Timer.NewTicker',

	-- Quest log
	'C_QuestLog.GetQuestIDForLogIndex',
	'C_QuestLog.GetQuestDetails',
	'C_QuestLog.RequestLoadQuestByID',
}

local function resolve(path)
	local value = getfenv(0)
	for part in string.gfind(path, '[^%.]+') do
		if type(value) ~= 'table' then return nil end
		value = value[part]
	end
	return value
end

local missing = {}
if not CLASSIC_API_VERSION then
	tinsert(missing, 'CLASSIC_API_VERSION')
end
for _, path in ipairs(REQUIRED) do
	if type(resolve(path)) ~= 'function' then
		tinsert(missing, path)
	end
end

if getn(missing) > 0 then
	GUDA_CLASSICAPI_MISSING = missing
	local f = CreateFrame('Frame')
	f:RegisterEvent('PLAYER_LOGIN')
	f:SetScript('OnEvent', function()
		DEFAULT_CHAT_FRAME:AddMessage('|cffff4040Guda: your ClassicAPI is too old. Missing: '
			.. table.concat(missing, ', ') .. '. The addon is disabled.|r')
		this:UnregisterAllEvents()
	end)
end
