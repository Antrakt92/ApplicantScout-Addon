local env = dofile("tests/lua/appscout_fixture_env.lua")

ApplicantScoutDB = {
    enabled = true,
    autoMPlusPlaystyle = "FunSerious",
}

local hooks = {}
hooksecurefunc = function(name, callback)
    if not hooks[name] then
        local original = assert(_G[name], "missing hooked function " .. name)
        hooks[name] = {}
        _G[name] = function(...)
            local results = { original(...) }
            for _, hook in ipairs(hooks[name]) do hook(...) end
            return unpack(results)
        end
    end
    table.insert(hooks[name], callback)
end

Enum = {
    LFGEntryGeneralPlaystyle = {
        None = 0,
        Learning = 101,
        FunRelaxed = 102,
        FunSerious = 103,
        Expert = 104,
    },
}

local clickHooks = {}
local nameHooks = {}
local nameText = "+12"
local panel = {
    selectedActivity = 42,
    generalPlaystyle = nil,
    PlayStyleDropdown = { GenerateMenu = function() end },
    ListGroupButton = {
        HookScript = function(_, event, handler) clickHooks[event] = handler end,
    },
    Name = {
        GetText = function() return nameText end,
        ClearFocus = function(self) self.focused = false end,
        HookScript = function(_, event, handler) nameHooks[event] = handler end,
    },
}
LFGListFrame = { EntryCreation = panel }
LFGListEntryCreation_IsEditMode = function() return false end
LFGListEntryCreation_UpdateValidState = function() end
LFGListEntryCreation_Select = function() end
LFGListEntryCreation_SetEditMode = function() end
LFGListEntryCreation_OnPlayStyleSelectedInternal = function(target, playstyle)
    target.generalPlaystyle = playstyle
end
securecallfunction = function(callable, ...)
    return callable(...)
end
LFGListEntryCreation_Show = function(target)
    LFGListEntryCreation_OnPlayStyleSelectedInternal(target, 101)
end
local activityReads = 0
C_LFGList.GetActivityInfoTable = function()
    activityReads = activityReads + 1
    return { isMythicPlusActivity = true }
end

local harness = env.load_addon()
local realPrint = print
print = function() end
harness.FireEvent("PLAYER_LOGIN")
print = realPrint
local drain = harness.ProcessLFGEntryCreationDeferredWork
assert(type(drain) == "function", "missing deferred work fixture hook")

-- Drain setup-time work so each scenario starts with no coalesced flags.
drain()
assert(panel.generalPlaystyle == 103, "setup did not apply the configured default")

-- Blizzard's selection inside Show belongs to initialization, but a manual
-- selection after Show returns is a later generation and must survive drain.
LFGListEntryCreation_Show(panel)
LFGListEntryCreation_OnPlayStyleSelectedInternal(panel, 102)
drain()
assert(panel.generalPlaystyle == 102,
    "deferred Show reset overwrote the later manual playstyle")

-- A non-empty value established by Blizzard is also authoritative. The addon
-- can no longer distinguish it safely from user input without hooking the
-- protected internal selector, so it must never overwrite either source.
LFGListEntryCreation_Show(panel)
drain()
assert(panel.generalPlaystyle == 101,
    "deferred default overwrote Blizzard's non-empty playstyle")

local function clickListGroup()
    clickHooks.OnClick(panel.ListGroupButton)
end

local readsBefore = activityReads
clickListGroup()
assert(activityReads == readsBefore + 1, "enabled listing hook did not capture form activity")
print = function() end
SlashCmdList.APSCOUT("off")
readsBefore = activityReads
clickListGroup()
assert(activityReads == readsBefore, "disabled listing hook still read the form activity")
SlashCmdList.APSCOUT("on")
C_LFGList.HasActiveEntryInfo = function() return true end
C_LFGList.GetActiveEntryInfo = function() return { activityIDs = { 42 } } end
assert(harness.CheckSessionTransition(true), "fixture could not observe the active listing")
assert(harness.GetListingKeystoneLevel(42, 0, "", "", nil) == 0,
    "re-enable promoted an unconfirmed form capture from before disable")

clickListGroup()
assert(activityReads == readsBefore + 1, "re-enabled listing hook did not resume form capture")
harness.CheckSessionTransition(true)
assert(harness.GetListingKeystoneLevel(42, 0, "", "", nil) == 12,
    "fresh form capture did not enrich the matching listing after re-enable")

local originalEpoch = harness.QRTransportState().activeListingGeneration
readsBefore = activityReads
nameText = "+14"
panel.Name.focused = true
-- The native Name OnEnterPressed only clears focus. No listing update occurs.
panel.Name:ClearFocus()
if nameHooks.OnEnterPressed then nameHooks.OnEnterPressed(panel.Name) end
assert(not panel.Name.focused, "enter did not clear the listing name focus")
harness.CheckSessionTransition(true)
assert(harness.GetListingKeystoneLevel(42, 0, "", "", nil) == 12
       and harness.QRTransportState().activeListingGeneration == originalEpoch,
    "pressing Enter replaced the active listing with an unsubmitted draft")
assert(activityReads == readsBefore, "enter-only focus change queried listing activity")

clickListGroup()
harness.CheckSessionTransition(true)
assert(harness.GetListingKeystoneLevel(42, 0, "", "", nil) == 14
       and harness.QRTransportState().activeListingGeneration == originalEpoch + 1,
    "List Group did not publish the matching edited key")

io.write("default-playstyle-deferred-touch-ok\n")
