local env = assert(dofile("tests/lua/appscout_fixture_env.lua"))

env.unit_data.party2 = nil
env.unit_data.party3 = nil
env.unit_data.party4 = nil
GetNumGroupMembers = function() return 2 end
IsInRaid = function() return false end

local now = 1000
local inspect_requests = 0
local remote_spec_id = 0
GetTime = function() return now end
GetInspectSpecialization = function(unit)
    if unit == "player" then return 73 end
    return remote_spec_id
end
C_PaperDollInfo.GetInspectItemLevel = function() return 0 end
NotifyInspect = function(unit)
    assert(unit == "party1", "fixture should inspect only the unresolved party member")
    inspect_requests = inspect_requests + 1
end
ApplicantScoutDB = { enabled = true, debug = false }

local harness = env.load_addon()
env.start_session_quietly(harness)

assert(
    harness.EnsureRosterInspectBatchBeforeSnapshot() == true,
    "the first unresolved roster member should start one inspect"
)
assert(inspect_requests == 1, "expected exactly one initial inspect request")

now = 1005
assert(
    harness.EnsureRosterInspectBatchBeforeSnapshot() == false,
    "a timed-out inspect must release the roster snapshot"
)
assert(inspect_requests == 1, "timeout handling must not reissue immediately")
assert(
    harness.EnsureRosterInspectBatchBeforeSnapshot() == false,
    "the same GUID must remain suppressed during its retry cooldown"
)
assert(inspect_requests == 1, "cooldown must keep inspect requests bounded")

now = 1021
assert(
    harness.EnsureRosterInspectBatchBeforeSnapshot() == true,
    "the unresolved GUID should receive one bounded retry after cooldown"
)
assert(inspect_requests == 2, "expected exactly one post-cooldown retry")

now = 1026
assert(
    harness.EnsureRosterInspectBatchBeforeSnapshot() == false,
    "the second timeout must exhaust the GUID for this session"
)
now = 2000
assert(
    harness.EnsureRosterInspectBatchBeforeSnapshot() == false,
    "an exhausted GUID must not reopen another batch later in the same session"
)
assert(inspect_requests == 2, "session retry budget must remain bounded")

local payload = harness.BuildPayload(
    { activityIDs = { 401 }, questID = 0, name = "Inspect exhaustion fixture" },
    {},
    false,
    false
)
assert(type(payload) == "string" and #payload > 0, "partial roster payload must serialize")
assert(harness.LastPayloadRosterCount() == 0, "partial roster rows must be withheld")
assert(harness.LastPayloadRosterIncomplete(), "partial roster must lose authority")
assert(inspect_requests == 2, "payload construction must respect exhaustion state")

harness.EndSession()
env.start_session_quietly(harness)
remote_spec_id = 63
assert(
    harness.EnsureRosterInspectBatchBeforeSnapshot() == true,
    "a new listing session must reset the per-GUID retry budget"
)
assert(inspect_requests == 3, "new session should permit one fresh inspect")
harness.OnRosterInspectReady("Player-11")
assert(
    harness.EnsureRosterInspectBatchBeforeSnapshot() == false,
    "a partial inspect callback must enter the same retry cooldown"
)
assert(inspect_requests == 3, "partial callback cooldown must suppress immediate retry")

now = 2016
assert(
    harness.EnsureRosterInspectBatchBeforeSnapshot() == true,
    "a partial callback should receive one bounded retry after cooldown"
)
assert(inspect_requests == 4, "expected one retry after the partial callback")
harness.OnRosterInspectReady("Player-11")
now = 3000
assert(
    harness.EnsureRosterInspectBatchBeforeSnapshot() == false,
    "two partial callbacks must exhaust the GUID for the session"
)
assert(inspect_requests == 4, "partial callbacks must share the bounded request budget")

harness.EndSession()
env.install_raid_roster(6)
local requested_raid_units = {}
GetInspectSpecialization = function(unit)
    if unit == "raid1" then return 0 end
    return 63
end
C_PaperDollInfo.GetInspectItemLevel = function(unit)
    if unit == "raid1" or unit == "raid2" then return 0 end
    return 735
end
NotifyInspect = function(unit)
    requested_raid_units[#requested_raid_units + 1] = unit
end
env.start_session_quietly(harness)

local function build_raid_snapshot()
    assert(not harness.EnsureRosterInspectBatchBeforeSnapshot(),
        "raid snapshot waited for inspect")
    assert(harness.BuildPayload(nil, {}, false))
    assert(harness.LastPayloadRosterCount() == 6 and not harness.LastPayloadRosterIncomplete(),
        "unresolved inspect data blocked a raid roster snapshot")
end

local raid1_guid = env.unit_data.raid1.guid
build_raid_snapshot()
now = now + 3
build_raid_snapshot()
assert(#requested_raid_units == 1 and requested_raid_units[1] == "raid1",
    "pending raid inspect was reissued or replaced before timeout")
now = now + 2
build_raid_snapshot()
assert(harness.RosterInspectFailureState(raid1_guid).failures == 1,
    "raid timeout did not charge the first GUID")
assert(requested_raid_units[1] == "raid1" and requested_raid_units[2] == "raid2",
    "one silent raid member prevented further inspect requests")

now = now + 16
build_raid_snapshot()
now = now + 5
build_raid_snapshot()
now = now + 11
build_raid_snapshot()
assert(requested_raid_units[3] == "raid1" and requested_raid_units[4] == "raid2",
    "raid members did not receive one retry after cooldown")
now = now + 30
build_raid_snapshot()
assert(#requested_raid_units == 4 and harness.RosterInspectFailureState(raid1_guid).exhausted,
    "raid polling ignored the per-GUID inspect budget")
harness.EndSession()
env.start_session_quietly(harness)
build_raid_snapshot()
assert(requested_raid_units[5] == "raid1"
       and not harness.RosterInspectFailureState(raid1_guid).exhausted,
    "a new raid session did not rearm inspect for the same GUID")

harness.EndSession()
env.start_session_quietly(harness)
now = now + 5
requested_raid_units = {}
local raid1_checks = 0
CanInspect = function(unit)
    if unit ~= "raid1" then return true end
    raid1_checks = raid1_checks + 1
    return raid1_checks > 2
end
build_raid_snapshot()
local transient_failure = harness.RosterInspectFailureState(raid1_guid)
assert(transient_failure.failures == 0 and not transient_failure.exhausted
       and requested_raid_units[1] == "raid2",
    "uninspectable raid member consumed an actual request while the next could proceed")
harness.FireEvent("GROUP_ROSTER_UPDATE")
now = now + 5
build_raid_snapshot()
assert(#requested_raid_units == 1 and raid1_checks == 1, "an unchanged roster bypassed a cooldown")
now = now + 11
build_raid_snapshot()
assert(raid1_checks == 2 and harness.RosterInspectFailureState(raid1_guid).failures == 0,
    "two unavailable readiness checks consumed the raid inspect budget")
now = now + 16
build_raid_snapshot()
assert(raid1_checks == 3 and requested_raid_units[#requested_raid_units] == "raid1",
    "two transient CanInspect failures permanently suppressed the same member")

print("ok roster-inspect-exhaustion requests=" .. inspect_requests)
