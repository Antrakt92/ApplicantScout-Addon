local env = assert(dofile("tests/lua/appscout_fixture_env.lua"))

local member_count = 2
local secret_guid = {}
local party_guids = { party1 = "Player-101" }
local scheduled = {}
local sent = 0
local lockdown = false
local raid_state = false
local fixture_print = print

GetNumGroupMembers = function() return member_count end
IsInRaid = function() return raid_state end
UnitGUID = function(unit) return party_guids[unit] or "" end
issecretvalue = function(value) return value == secret_guid end
C_Timer.After = function(delay, callback)
    scheduled[#scheduled + 1] = { delay = delay, callback = callback }
end
C_ChatInfo = {
    InChatMessagingLockdown = function() return lockdown end,
    SendChatMessage = function()
        sent = sent + 1
    end,
}
ApplicantScoutDB = {
    enabled = true,
    autoHiGreetNewPartyMembers = true,
    autoHiMessage = "hi",
}

local harness = env.load_addon({})
assert(type(harness.PrimeAutoHiPartyMembers) == "function")
assert(type(harness.ResetAutoHiPartyMembers) == "function")
assert(type(harness.ScheduleAutoHiForNewPartyMembers) == "function")
assert(type(harness.SyncAutoHiInitialGroupState) == "function")
assert(type(harness.SetEnabled) == "function")
assert(type(harness.AutoHiRetryState) == "function")

local function timer_count(delay)
    local count = 0
    for _, timer in ipairs(scheduled) do
        if timer.delay == delay then count = count + 1 end
    end
    return count
end

local function run_timer(delay)
    for index, timer in ipairs(scheduled) do
        if timer.delay == delay then
            table.remove(scheduled, index)
            timer.callback()
            return
        end
    end
    error("missing timer at delay " .. tostring(delay))
end

local function reset_case()
    harness.ResetAutoHiPartyMembers()
    scheduled = {}
    sent = 0
    lockdown = false
    raid_state = false
    member_count = 2
    party_guids = { party1 = "Player-101" }
end

-- An unreadable initial roster must be primed only after the first complete
-- sample. Existing members are not "new" merely because their GUID cleared.
party_guids.party1 = secret_guid
harness.PrimeAutoHiPartyMembers()
assert(timer_count(0.5) == 1, "incomplete initial sample did not schedule retry")
party_guids.party1 = "Player-101"
run_timer(0.5)
assert(timer_count(10) == 0, "initial incomplete sample greeted an existing member")

-- A transient unreadable sample must preserve the last complete baseline.
reset_case()
harness.PrimeAutoHiPartyMembers()
party_guids.party1 = secret_guid
harness.ScheduleAutoHiForNewPartyMembers()
party_guids.party1 = "Player-101"
run_timer(0.5)
assert(timer_count(10) == 0, "recovered GUID was treated as a new party member")

-- A join observed only as an incomplete sample is recovered without another
-- roster event and greeted exactly once.
member_count = 3
party_guids.party2 = secret_guid
harness.ScheduleAutoHiForNewPartyMembers()
assert(timer_count(0.5) == 1, "secret new member did not schedule a resample")
party_guids.party2 = "Player-102"
run_timer(0.5)
assert(timer_count(10) == 1, "recovered new member did not schedule a greeting")
harness.ScheduleAutoHiForNewPartyMembers()
assert(timer_count(10) == 1, "stable sample scheduled duplicate greetings")
run_timer(10)
assert(sent == 1, "recovered new member was not greeted exactly once")

-- A restricted group context is inconclusive, including on the retry itself.
for _, unknown in ipairs({"count", "raid", "raid-sized party"}) do
    reset_case()
    harness.PrimeAutoHiPartyMembers()
    if unknown == "count" then
        member_count = nil
    elseif unknown == "raid" then
        raid_state = nil
    else
        member_count = 6
    end
    harness.ScheduleAutoHiForNewPartyMembers()
    assert(timer_count(0.5) == 1, "unknown party " .. unknown .. " did not schedule a resample")
    run_timer(0.5)
    assert(timer_count(0.5) == 1, "unknown party retry discarded the baseline")
    member_count = 3
    raid_state = false
    party_guids.party2 = "Player-102"
    run_timer(0.5)
    run_timer(10)
    assert(sent == 1, "recovered party " .. unknown .. " swallowed a new member")
end

-- The delayed greeting also waits for an authoritative party context.
reset_case()
harness.PrimeAutoHiPartyMembers()
member_count = 3
party_guids.party2 = "Player-102"
harness.ScheduleAutoHiForNewPartyMembers()
raid_state = nil
run_timer(10)
assert(sent == 0 and timer_count(0.5) == 1, "unknown party context dropped a pending greeting")
raid_state = false
run_timer(0.5)
run_timer(10)
assert(sent == 1, "pending greeting did not recover after party context cleared")

-- A send retry is still a delayed send. A changed roster must be sampled
-- again even when the previous roster event could not read every GUID.
reset_case()
harness.PrimeAutoHiPartyMembers()
member_count = 3
party_guids.party2 = "Player-102"
harness.ScheduleAutoHiForNewPartyMembers()
lockdown = true
run_timer(10)
party_guids.party2 = "Player-103"
lockdown = false
run_timer(1.0)
assert(sent == 0 and timer_count(10) == 1, "send retry used a stale party sample")
run_timer(10)
assert(sent == 1, "replacement newcomer did not receive a confirmed greeting")

-- A clean resample may resume a chat attempt, but must keep the remaining
-- send budget for the same pending newcomers.
reset_case()
harness.PrimeAutoHiPartyMembers()
member_count = 3
party_guids.party2 = "Player-102"
harness.ScheduleAutoHiForNewPartyMembers()
lockdown = true
run_timer(10)
for _ = 1, 4 do
    party_guids.party2 = secret_guid
    run_timer(1.0)
    party_guids.party2 = "Player-102"
    run_timer(0.5)
    run_timer(10)
end
assert(sent == 0 and timer_count(1.0) == 0,
    "party resampling restarted the exhausted chat retry budget")

-- A clean join also remains exactly-once across repeated identical samples.
reset_case()
harness.PrimeAutoHiPartyMembers()
member_count = 3
party_guids.party2 = "Player-102"
harness.ScheduleAutoHiForNewPartyMembers()
harness.ScheduleAutoHiForNewPartyMembers()
assert(timer_count(10) == 1, "clean join scheduled duplicate greetings")
run_timer(10)
assert(sent == 1, "clean join was not greeted exactly once")

-- An incomplete sample defers a confirmed join without forgetting it.
reset_case()
harness.PrimeAutoHiPartyMembers()
member_count = 3
party_guids.party2 = "Player-102"
harness.ScheduleAutoHiForNewPartyMembers()
party_guids.party1 = secret_guid
harness.ScheduleAutoHiForNewPartyMembers()
assert(timer_count(10) == 1 and timer_count(0.5) == 1)
run_timer(10)
assert(sent == 0, "greeting sent while party composition was incomplete")
party_guids.party1 = "Player-101"
run_timer(0.5)
assert(timer_count(10) == 1, "confirmed pending join was not rescheduled")
run_timer(10)
assert(sent == 1, "confirmed pending join was lost after incomplete sample")

-- If that pending joiner has actually left, recovery must not greet anyone.
reset_case()
harness.PrimeAutoHiPartyMembers()
member_count = 3
party_guids.party2 = "Player-102"
harness.ScheduleAutoHiForNewPartyMembers()
party_guids.party1 = secret_guid
harness.ScheduleAutoHiForNewPartyMembers()
run_timer(10)
party_guids.party1 = "Player-101"
party_guids.party2 = nil
member_count = 2
run_timer(0.5)
assert(timer_count(10) == 0 and sent == 0,
    "departed pending member still produced a greeting")

-- Persistent secret values exhaust the short retry budget without corrupting
-- the baseline. Combat-end recovery can still observe and greet the real join.
reset_case()
harness.PrimeAutoHiPartyMembers()
member_count = 3
party_guids.party2 = secret_guid
harness.ScheduleAutoHiForNewPartyMembers()
for _ = 1, 5 do run_timer(0.5) end
assert(timer_count(0.5) == 0 and timer_count(10) == 0 and sent == 0,
    "persistent incomplete sample escaped its retry budget")
party_guids.party2 = "Player-102"
harness.FireEvent("PLAYER_REGEN_ENABLED")
assert(timer_count(10) == 1, "combat-end did not recover pending party sample")
run_timer(10)
assert(sent == 1, "combat-end recovery did not greet the confirmed join")

-- A stale chat retry from an older membership generation must not erase the
-- pending joiners or timer owned by the newer generation.
reset_case()
harness.PrimeAutoHiPartyMembers()
member_count = 3
party_guids.party2 = "Player-102"
harness.ScheduleAutoHiForNewPartyMembers()
lockdown = true
run_timer(10)
assert(timer_count(1.0) == 1, "lockdown did not schedule chat retry")
lockdown = false
member_count = 4
party_guids.party3 = "Player-103"
harness.ScheduleAutoHiForNewPartyMembers()
assert(timer_count(10) == 1, "new generation did not retain a greeting")
run_timer(1.0)
run_timer(10)
assert(sent == 1, "stale chat retry erased the newer pending generation")

-- A retry whose setting becomes inactive must invalidate both its token and
-- pending membership state instead of leaving a half-cleared attempt behind.
reset_case()
harness.PrimeAutoHiPartyMembers()
member_count = 3
party_guids.party2 = "Player-102"
harness.ScheduleAutoHiForNewPartyMembers()
lockdown = true
run_timer(10)
local inactiveBefore = harness.AutoHiRetryState("new-party")
assert(inactiveBefore.deadline ~= nil and inactiveBefore.generation ~= nil
       and inactiveBefore.pendingNewPartyMembers,
    "lockdown retry state was not fully scheduled")
ApplicantScoutDB.autoHiGreetNewPartyMembers = false
run_timer(1.0)
local inactiveAfter = harness.AutoHiRetryState("new-party")
assert(inactiveAfter.token ~= inactiveBefore.token
       and inactiveAfter.deadline == nil and inactiveAfter.generation == nil
       and not inactiveAfter.pendingNewPartyMembers,
    "inactive retry callback left partial attempt state")
ApplicantScoutDB.autoHiGreetNewPartyMembers = true

-- If the timer API disappears after the greeting delay was queued, a blocked
-- send still terminates the whole attempt instead of retaining a stale token.
reset_case()
harness.PrimeAutoHiPartyMembers()
member_count = 3
party_guids.party2 = "Player-102"
harness.ScheduleAutoHiForNewPartyMembers()
lockdown = true
local unavailableBefore = harness.AutoHiRetryState("new-party")
local timerAfter = C_Timer.After
C_Timer.After = nil
run_timer(10)
C_Timer.After = timerAfter
local unavailableAfter = harness.AutoHiRetryState("new-party")
assert(unavailableAfter.token ~= unavailableBefore.token
       and unavailableAfter.deadline == nil and unavailableAfter.generation == nil
       and not unavailableAfter.pendingNewPartyMembers,
    "retry-unavailable path left partial attempt state")

-- Re-entering the world with the same group state must reconcile rather than
-- re-prime away a join whose greeting is already delayed.
reset_case()
harness.SyncAutoHiInitialGroupState()
member_count = 3
party_guids.party2 = "Player-102"
harness.ScheduleAutoHiForNewPartyMembers()
harness.SyncAutoHiInitialGroupState()
assert(timer_count(10) == 1, "same-state world entry replaced pending baseline")
run_timer(10)
assert(sent == 1, "same-state world entry lost pending greeting")

-- Re-enable immediately primes the current party. A later join is therefore
-- compared with the enable-time baseline instead of being swallowed by it.
reset_case()
print = function() end
harness.SetEnabled(false)
scheduled = {}
harness.SetEnabled(true)
member_count = 3
party_guids.party2 = "Player-102"
harness.ScheduleAutoHiForNewPartyMembers()
assert(timer_count(10) == 1, "post-enable join was absorbed as initial baseline")
harness.SetEnabled(false)
run_timer(10)
assert(sent == 0, "disabled addon allowed a stale greeting timer to send")
scheduled = {}
harness.SetEnabled(true)
member_count = 4
party_guids.party3 = "Player-103"
harness.ScheduleAutoHiForNewPartyMembers()
run_timer(10)
assert(sent == 1, "re-enabled addon did not greet the next confirmed join")
print = fixture_print

-- Duplicate clean GUIDs cannot masquerade as a complete two-member sample.
reset_case()
harness.PrimeAutoHiPartyMembers()
member_count = 3
party_guids.party2 = "Player-101"
harness.ScheduleAutoHiForNewPartyMembers()
assert(timer_count(0.5) == 1 and timer_count(10) == 0,
    "duplicate GUID sample was accepted as complete")

-- A known follower slot is neither a newcomer nor missing identity evidence.
reset_case()
harness.PrimeAutoHiPartyMembers()
member_count = 3
party_guids.party2 = "Creature-0-1234-0-0-1-0000000000"
harness.ScheduleAutoHiForNewPartyMembers()
assert(timer_count(0.5) == 0 and timer_count(10) == 0,
    "follower NPC was treated as a player newcomer")
member_count = 4
party_guids.party3 = "Player-103"
harness.ScheduleAutoHiForNewPartyMembers()
run_timer(10)
assert(sent == 1, "the human newcomer was lost in a mixed follower party")

-- A party containing only followers cannot receive the join greeting.
reset_case()
member_count = 0
party_guids = {}
harness.SyncAutoHiInitialGroupState()
member_count = 2
party_guids.party1 = "Creature-0-1234-0-0-1-0000000000"
harness.ScheduleAutoHiIfGroupJoined()
if timer_count(5) > 0 then run_timer(5) end
assert(sent == 0, "joining a follower-only party sent a player greeting")
member_count = 0
harness.ScheduleAutoHiIfGroupJoined()
member_count = 2
party_guids.party1 = "Player-101"
harness.ScheduleAutoHiIfGroupJoined()
run_timer(5)
assert(sent == 1, "joining a human party no longer sent a greeting")

-- A genuine group join can be visible before its first member GUID resolves.
reset_case()
member_count = 0
harness.SyncAutoHiInitialGroupState()
member_count = 2
party_guids.party1 = secret_guid
harness.ScheduleAutoHiIfGroupJoined()
run_timer(5)
assert(sent == 0, "group join greeted while all player identities were unknown")
party_guids.party1 = "Player-101"
while timer_count(0.5) > 0 do run_timer(0.5) end
assert(sent == 1, "group greeting was lost after the identity became readable")

-- A persistently unreadable first member gets a finite number of samples.
reset_case()
member_count = 0
harness.SyncAutoHiInitialGroupState()
member_count = 2
party_guids.party1 = secret_guid
harness.ScheduleAutoHiIfGroupJoined()
run_timer(5)
local samples = 0
while timer_count(0.5) > 0 do
    samples = samples + 1
    assert(samples <= 10, "group join identity resampled without a bound")
    run_timer(0.5)
end
assert(sent == 0 and samples > 0, "unknown group join did not apply bounded resampling")

-- A transient unreadable identity must not cancel an active chat retry.
reset_case()
member_count = 0
harness.SyncAutoHiInitialGroupState()
member_count = 2
party_guids.party1 = "Player-101"
harness.ScheduleAutoHiIfGroupJoined()
lockdown = true
run_timer(5)
assert(timer_count(1.0) == 1, "initial chat lockdown did not queue the group retry")
lockdown = false
party_guids.party1 = secret_guid
run_timer(1.0)
assert(sent == 0 and timer_count(0.5) == 1,
    "temporary identity loss cancelled a valid group chat retry")
party_guids.party1 = "Player-101"
run_timer(0.5)
assert(sent == 1 and timer_count(1.0) == 0,
    "group chat retry did not send exactly once once identity recovered")

-- GROUP_LEFT can precede a clean zero count. Old timers must not deliver
-- greetings to a different party when the membership changes in between.
for _, count in ipairs({ 2, secret_guid }) do
    reset_case()
    member_count = 0
    harness.SyncAutoHiInitialGroupState()
    member_count = 2
    harness.ScheduleAutoHiIfGroupJoined()
    member_count = count
    harness.FireEvent("GROUP_LEFT", 1, "Party-1")
    member_count = 2
    party_guids.party1 = "Player-202"
    run_timer(5)
    assert(sent == 0, "old join greeting escaped to the next party")

    -- A later clean departure and genuine join still arm exactly once.
    member_count = 0
    harness.FireEvent("GROUP_LEFT", 1, "Party-2")
    member_count = 2
    harness.ScheduleAutoHiIfGroupJoined()
    run_timer(5)
    assert(sent == 1, "clean rejoin greeting did not recover")
end

fixture_print("auto-hi-party-sampling-ok")
