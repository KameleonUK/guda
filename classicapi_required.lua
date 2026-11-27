-- Loaded only by the plain Guda.toc, i.e. on a client WITHOUT ClassicAPI.
-- With ClassicAPI present, Guda_ClassicAPI.toc is loaded instead and this file never runs.
-- This build has no stock-client code path, so all it does is explain why nothing happens.
-- The plain TOC lists no SavedVariables, so a stock client never touches the user's saved data.

local f = CreateFrame('Frame')
f:RegisterEvent('PLAYER_LOGIN')
f:SetScript('OnEvent', function()
	DEFAULT_CHAT_FRAME:AddMessage('|cffff4040Guda requires the ClassicAPI DLL '
		.. '(https://github.com/brues-code/ClassicAPI). The addon is disabled.|r')
	this:UnregisterAllEvents()
end)
