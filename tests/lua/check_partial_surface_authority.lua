local env = assert(dofile("tests/lua/appscout_fixture_env.lua"))
local original_get_inspect_specialization = GetInspectSpecialization
local original_unit_guid = UnitGUID
local original_unit_full_name = UnitFullName

GetNumGroupMembers = function() return 0 end
IsInRaid = function() return false end

local harness = env.load_addon({})
local entry = {
    activityIDs = { 401 },
    questID = 0,
    name = "Authority fixture",
    comment = "complete domains only",
}

local function wire_version(payload)
    return string.byte(payload, 5)
end

local function flags(payload)
    return string.byte(payload, 8)
end

local function install_applicant(member_count, missing_member, status)
    harness.SetApplicantTransportAdapters(
        function(rawID)
            return rawID, {
                applicantID = rawID,
                applicationStatus = status or "applied",
                numMembers = member_count,
            }, rawID
        end,
        function(rawID, memberIndex)
            if memberIndex == missing_member then return false end
            return true,
                string.format("Applicant%dMember%d-Realm", rawID, memberIndex),
                "MAGE",
                700,
                "DAMAGER",
                2500,
                63
        end
    )
end

install_applicant(3)
local complete = assert(harness.BuildPayload(entry, { 42 }, false))
assert(wire_version(complete) == 0x09, "complete applicants must remain v9")
assert(flags(complete) == 0, "complete applicants unexpectedly marked partial")
assert(complete:find("Applicant42Member2-Realm", 1, true), "complete member missing")

local duplicate_applicant = assert(harness.BuildPayload(entry, { 42, 42 }, false))
assert(wire_version(duplicate_applicant) == 0x0B and flags(duplicate_applicant) == 0x08,
    "duplicate applicant identity was published as authoritative")
assert(not duplicate_applicant:find("Applicant42Member2-Realm", 1, true),
    "duplicate applicant domain leaked member rows")

install_applicant(3, 2)
local missing_middle = assert(harness.BuildPayload(entry, { 42 }, false))
assert(wire_version(missing_middle) == 0x0B, "applicant partial must use v11")
assert(flags(missing_middle) == 0x08, "applicant partial flag missing")
assert(
    not missing_middle:find("Applicant42Member1-Realm", 1, true),
    "partial applicant domain leaked a valid-looking sibling"
)

harness.SetApplicantTransportAdapters(
    function(rawID)
        if rawID == 41 then return nil end
        return rawID, {
            applicantID = rawID,
            applicationStatus = "applied",
            numMembers = 1,
        }, rawID
    end,
    function(rawID)
        return true, "Later-Realm", "MAGE", 700, "DAMAGER", 2500, 63
    end
)
local missing_info = assert(harness.BuildPayload(entry, { 41, 42 }, false))
assert(wire_version(missing_info) == 0x0B, "missing applicant info must use v11")
assert(flags(missing_info) == 0x08, "missing applicant info flag missing")
assert(not missing_info:find("Later-Realm", 1, true), "partial applicant rows leaked")

install_applicant(1, nil, "declined")
local dead = assert(harness.BuildPayload(entry, { 42 }, false))
assert(wire_version(dead) == 0x09, "dead-status omission changed wire version")
assert(flags(dead) == 0, "dead-status omission must remain authoritative")

local secretStatus = {}
local originalSecretProbe = issecretvalue
issecretvalue = function(value)
    return value == secretStatus or originalSecretProbe(value)
end
for _, statusCase in ipairs({ {}, { "" }, { false }, { secretStatus }, { 42 } }) do
    harness.SetApplicantTransportAdapters(
        function(rawID)
            return rawID, {
                applicantID = rawID,
                applicationStatus = statusCase[1],
                numMembers = 1,
            }, rawID
        end,
        function()
            return true, "UnknownStatus-Realm", "MAGE", 700, "DAMAGER", 2500, 63
        end
    )
    local unknown = assert(harness.BuildPayload(entry, { 42 }, false))
    assert(wire_version(unknown) == 0x0B and flags(unknown) == 0x08,
        "unreadable applicant status was published as authoritative")
    assert(not unknown:find("UnknownStatus-Realm", 1, true),
        "an unreadable status was interpreted as an active applicant")
end
issecretvalue = originalSecretProbe

-- Preserve both the legacy API spelling and forward-compatible status strings.
harness.SetApplicantTransportAdapters(
    function(rawID)
        return rawID, {
            applicantID = rawID, applicantStatus = "applied", numMembers = 1,
        }, rawID
    end,
    function()
        return true, "LegacyStatus-Realm", "MAGE", 700, "DAMAGER", 2500, 63
    end
)
local legacy = assert(harness.BuildPayload(entry, { 42 }, false))
assert(wire_version(legacy) == 0x09 and flags(legacy) == 0,
    "the legacy applicant status fallback stopped being authoritative")
assert(legacy:find("LegacyStatus-Realm", 1, true), "legacy applicant status lost its row")
install_applicant(1, nil, "future_active_status")
local future = assert(harness.BuildPayload(entry, { 42 }, false))
assert(wire_version(future) == 0x09 and flags(future) == 0,
    "a new readable status must keep forward-compatible active handling")

local unavailable = assert(harness.BuildPayload(entry, nil, false))
assert(wire_version(unavailable) == 0x0B, "unavailable applicant list must use v11")
assert(flags(unavailable) == 0x08, "unavailable applicant list flag missing")

GetNumGroupMembers = function() return 5 end
GetInspectSpecialization = function(unit)
    if unit == "party2" then return 0 end
    return original_get_inspect_specialization(unit)
end
install_applicant(1)
local roster_partial = assert(harness.BuildPayload(entry, { 42 }, false))
assert(wire_version(roster_partial) == 0x09, "roster-only partial must remain v9")
assert(flags(roster_partial) == 0x04, "roster partial flag missing")
assert(not roster_partial:find("Healer-Realm", 1, true), "partial roster rows leaked")

install_applicant(3, 2)
local both_partial = assert(harness.BuildPayload(entry, { 42 }, false))
assert(wire_version(both_partial) == 0x0B, "combined partial must use v11")
assert(flags(both_partial) == 0x0C, "combined applicant/roster flags missing")

install_applicant(1)
local lfg_and_roster = assert(harness.BuildPayload(entry, {}, false, true))
assert(wire_version(lfg_and_roster) == 0x09, "LFG/roster partial must remain v9")
assert(flags(lfg_and_roster) == 0x06, "combined LFG/roster flags missing")

GetInspectSpecialization = original_get_inspect_specialization
UnitGUID = function(unit)
    return original_unit_guid(unit == "party2" and "party1" or unit)
end
local duplicate_roster = assert(harness.BuildPayload(entry, { 42 }, false))
assert(flags(duplicate_roster) == 0x04,
    "duplicate roster identity was published as authoritative")
assert(not duplicate_roster:find("Healer-Realm", 1, true),
    "duplicate roster domain leaked member rows")
UnitGUID = original_unit_guid
local restricted_guid = {}
local original_secret_probe = issecretvalue
issecretvalue = function(value)
    return value == restricted_guid or original_secret_probe(value)
end
for _, unreadable in ipairs({ "nil", "secret", "error" }) do
    UnitGUID = function(unit)
        if unit ~= "party2" then return original_unit_guid(unit) end
        if unreadable == "error" then error("GUID unavailable") end
        if unreadable == "secret" then return restricted_guid end
        return nil
    end
    local missing_guid = assert(harness.BuildPayload(entry, { 42 }, false))
    assert(flags(missing_guid) == 0x04 and harness.LastPayloadRosterCount() == 0,
        unreadable .. " roster GUID was published as authoritative")
    assert(not missing_guid:find("Healer-Realm", 1, true),
        unreadable .. " roster GUID allowed member rows into the payload")
end
UnitGUID = original_unit_guid
issecretvalue = original_secret_probe
local resolved_guid = assert(harness.BuildPayload(entry, { 42 }, false))
assert(flags(resolved_guid) == 0 and harness.LastPayloadRosterCount() == 5,
    "authoritative roster did not recover after the GUID became readable")
UnitFullName = function(unit)
    return original_unit_full_name(unit == "party2" and "party1" or unit)
end
local duplicate_roster_name = assert(harness.BuildPayload(entry, { 42 }, false))
assert(flags(duplicate_roster_name) == 0x04,
    "duplicate roster display identity was published as authoritative")
UnitFullName = original_unit_full_name
GetNumGroupMembers = function() return 2 end
local excess_roster = assert(harness.BuildPayload(entry, { 42 }, false))
assert(flags(excess_roster) == 0x04,
    "roster with extra rows was published as authoritative")
GetNumGroupMembers = function() return 6 end
local raid_sized_party = assert(harness.BuildPayload(entry, { 42 }, false))
assert(flags(raid_sized_party) == 0x04,
    "roster with an inconsistent party size was published as authoritative")

local terminal = assert(harness.BuildPayload(entry, nil, true, true, true))
assert(wire_version(terminal) == 0x09, "terminal clear must retain v9")
assert(flags(terminal) == 0x01, "terminal clear leaked partial flags")

install_applicant(3)
GetNumGroupMembers = function() return 0 end
GetInspectSpecialization = original_get_inspect_specialization
local recovered = assert(harness.BuildPayload(entry, { 42 }, false))
assert(wire_version(recovered) == 0x09, "full recovery did not return to v9")
assert(flags(recovered) == 0, "full recovery retained partial flags")
assert(recovered:find("Applicant42Member2-Realm", 1, true), "recovery rows missing")

print("ok partial-surface-authority")
