-- ApplicantScout — encodes M+ applicant snapshots as a QR code rendered into a
-- visible QR frame and triggers Screenshot() so the companion (external Python
-- tool) can decode the resulting JPG via pyzbar and show WCL N/H/M/M+
-- percentiles for each applicant. The QR defaults to TOPLEFT but can be moved
-- with /apscout qrmove.
--
-- WHY raw frame, not Ace3: Ace3 shares CallbackHandler-1.0 with other addons
-- (BetterBags, AlterEgo, ...); their taint contaminates our handler stack and
-- can block protected-mode APIs. Raw frame + NewTicker drains the dirty flag
-- from a clean C-side scheduler, immune to peer-addon taint propagation.
--
-- WHY screenshot transport, not chatlog/SendChatMessage: WoW chatlog delivery
-- is buffered and unsuitable for real-time addon-to-companion transport in
-- Midnight 12.x. Screenshot() is unprotected in 12.x and produces a JPG within
-- ~0.5s synchronously, with no taint propagation, no chat anti-spam, no file
-- buffer.
--
-- WHY QR over custom pixel marker: Reed-Solomon ECC built in (15% recovery at
-- level M); industry-standard finder/alignment patterns survive any DPI scale,
-- rotation, partial occlusion. Custom marker had zero error correction and
-- broke on dark-terrain backgrounds + non-integer DPI scales.

local addonName = ...
local ADDON_VERSION = (C_AddOns and C_AddOns.GetAddOnMetadata or GetAddOnMetadata)(addonName, "Version") or "?"

local AUTO_MPLUS_PLAYSTYLE_DISABLED = "disabled"
local AUTO_MPLUS_PLAYSTYLE_DEFAULT = "FunSerious"
local AUTO_MPLUS_PLAYSTYLE_OPTIONS = {
    { token = AUTO_MPLUS_PLAYSTYLE_DISABLED, fallback = "Off" },
    { token = "Learning", labelGlobal = "GROUP_FINDER_GENERAL_PLAYSTYLE1", fallback = "Learning" },
    { token = "FunRelaxed", labelGlobal = "GROUP_FINDER_GENERAL_PLAYSTYLE2", fallback = "Relaxed" },
    { token = "FunSerious", labelGlobal = "GROUP_FINDER_GENERAL_PLAYSTYLE3", fallback = "Competitive" },
    { token = "Expert", labelGlobal = "GROUP_FINDER_GENERAL_PLAYSTYLE4", fallback = "Carry Offered" },
}
local AUTO_MPLUS_PLAYSTYLE_ALIASES = {
    off = AUTO_MPLUS_PLAYSTYLE_DISABLED,
    disabled = AUTO_MPLUS_PLAYSTYLE_DISABLED,
    none = AUTO_MPLUS_PLAYSTYLE_DISABLED,
    learning = "Learning",
    relaxed = "FunRelaxed",
    funrelaxed = "FunRelaxed",
    competitive = "FunSerious",
    serious = "FunSerious",
    funserious = "FunSerious",
    carry = "Expert",
    expert = "Expert",
}

local DB_DEFAULTS = {
    enabled = true,
    debug = false,
    setupDismissed = false,
    setupAutoHidden = false,
    autoMPlusPlaystyle = AUTO_MPLUS_PLAYSTYLE_DEFAULT,
    -- Empty string disables auto greeting. User text is normalized on load and
    -- when edited; the addon never sends a default chat message silently.
    autoHiMessage = "",
    -- Opt-in extra greeting for replacements/new joins in 5-player parties.
    -- Raids are intentionally excluded to avoid noisy roster churn greetings.
    autoHiGreetNewPartyMembers = false,
    -- Persistent support override for `/apscout qrvisible`. Disabling the
    -- addon clears it so an intentionally stopped transport stays invisible.
    qrAlwaysVisible = false,
    -- One-shot migration sentinel. Existing installs may have `debug=true`
    -- stuck from a prior `/apscout debug on` (default flipped from "on-stuck"
    -- to "off after explicit toggle" in this version). When the key is
    -- absent we force `debug=false` exactly once, then mark migrated so
    -- subsequent user toggles persist normally.
    debugDefaultMigrated = false,
    -- Pre-capture screenshot CVar values. Each QR screenshot takes a short
    -- JPG/quality lease and restores these values immediately afterwards;
    -- persistence lets the next load recover if a reload interrupts a lease.
    -- nil = no value currently owned by ApplicantScout.
    priorScreenshotQuality = nil,
    priorScreenshotFormat = nil,
    -- QR frame position. nil = default TOPLEFT. Stored as canonical top-left
    -- offsets relative to UIParent: {x=number, y=number}. y is normally <= 0.
    qrFramePosition = nil,
}

-- Session lifecycle. INVARIANT: isSessionActive == true ⇔ the addon has a
-- transport-visible state to publish (active LFG listing OR real group roster).
local isSessionActive = false
local sessionGen = 0             -- bumped in StartSession; deferred cleanups verify match

-- Set by event handlers (pure boolean assignment; primitives can't carry
-- taint to readers). Drained by scan-tick from a clean native-scheduler frame.
local scanDirty = false

-- ───────────────────────────────────────────────────────────
-- QR Code transport
--
-- Companion side decodes via pyzbar (zbar lib — battle-tested QR reader, ships
-- bundled libzbar-64.dll on Windows via pip). Earlier opencv-based decoder was
-- swapped out: cv2.QRCodeDetector empirically fails on QR Version ≥25 produced
-- by 30-applicant payloads at typical 3-4 px module sizes; pyzbar handles them.
--
-- WHY row-RLE rendering: a Version 25 QR has 117x117 = 13689 modules. One
-- texture per module crashes WoW's renderer (verified empirically with the
-- prior 23400-tile pixel-marker design — UI hard-froze on Show). Row-based
-- run-length encoding folds adjacent black modules into single rectangle
-- textures. Large QR versions with high-entropy byte payloads can still reach
-- several thousand runs. Matrix analysis and texture painting are therefore
-- chunked across frames; BuildQRMatrix rejects only modes whose total pooled
-- texture count would exceed QR_TEXTURE_RENDER_BUDGET.
--
-- WHY transient QR uses a settle lease, not alpha-flicker: Screenshot() in the
-- After(0) callback empirically fired before SetAlpha(1) reached the GPU
-- framebuffer on real-world WoW setups, capturing alpha=0 (= no QR on JPG, no
-- APS1 marker, companion logs "skip — no APS1 marker" forever). The QR is now
-- normally hidden, but a changed snapshot Show()s it, waits
-- QR_RENDER_SETTLE_S, captures, then releases the lease immediately after the
-- screenshot. This keeps the timing guard without leaving the QR over the UI
-- for the whole LFG-hosting duration.
--
-- 3 physical px/module is a balance between screen footprint and JPG-quantization
-- robustness. At 4 px the frame for 20 applicants was ~500 px (covered minimap
-- + buff bar). At 3 px the same payload fits in ~375 px. Reed-Solomon ECC at
-- level M (15% recovery) handles JPG noise on 3×3 module blocks reliably; 2 px
-- modules decoded unreliably in early prototypes (JPG DCT artifacts blurred
-- 1-pixel-wide runs). screenshotQuality=8 (set in EnsureScreenshotCVars)
-- provides headroom for the smaller modules. PixelUtil conversion below is
-- load-bearing: treating this as raw UI units makes physical module widths
-- alternate under UI scaling, and dense valid QRs can become undecodable.
local QR_MODULE_PX = 3                 -- physical screen pixels per QR module
local QR_RENDER_SETTLE_S = 0.3         -- lets QR paint reach framebuffer before Screenshot()
-- Keep the standard four-module quiet zone. Dense QR/JPG captures have proven
-- that zbar's tolerance for a two-module border is not a delivery guarantee.
local QR_QUIET_ZONE = 4                -- modules of white border around QR
local QR_EC_LEVEL = 2                  -- error correction: 1=L 2=M 3=Q 4=H. M=15% recovery

---@type any
local qrFrame = nil                    -- containing frame
local qrTexturePool = {}               -- pool of black-module rectangle textures (reused)
local qrTextureUsed = 0                -- count of textures CURRENTLY shown (rest hidden)
local qrFrameCreated = false           -- one-shot init guard
local qrCurrentSize = 0                -- current frame side length in UI units (0 = unknown)

-- forward-decl locals so helpers and consumers can reference each other regardless
-- of definition order; assignment via `name = function(...)` lands on the LOCAL slot.
-- WHY MaybeTriggerScreenshot here: EndSession calls it before MaybeTriggerScreenshot
-- is defined further down. Without the forward-decl, Lua resolves the name as
-- _G.MaybeTriggerScreenshot (= nil) and call fails with "attempt to call a nil value".
local SafeStr, APSPrint, InitDB, StartSession, EndSession, CheckSessionTransition,
      MarkDirty, MaybeTriggerScreenshot, IsChatMessagingLockdown,
      -- Shared settings setters used by slash commands and the setup window.
      _SetEnabled, _SetDebug, _SetAutoMPlusPlaystyle,
      _SetWidgetTooltip, _SyncAutoMPlusPlaystyleDropdown,
      -- Visibility coordinator + interaction-frame tracking. Replaces direct
      -- qrFrame:Show/Hide calls so a single function decides visibility from
      -- three orthogonal axes: isSessionActive (auto), _qrSuppressedByInteraction
      -- (auto, see below), qrAlwaysVisible (manual debug override).
      _RefreshQRVisibility, _RefreshQRMouse, _RecomputeInteractionSuppression,
      _TryHookInfoPanels, _OnInteractionEvent,
      -- PVEFrame movement (Phase 2). Forward-decl'd so PLAYER_LOGIN handler
      -- and the movement initialization path can both reference it
      -- before the body is defined further down.
      _SetupPVEFrameMovement,
      -- Group Finder creation hooks. Kept separate from QR/session state.
      _SetupLFGEntryCreationHooks,
      _MaybeAutoSelectDefaultPlaystyle
-- Forward-decl mutable state used by StartSession/EndSession/reset. WHY: those
-- functions assign via bare `x = ...`; without forward-decl, the `local` keyword
-- on declarations later in this file would shadow them and the bare assignments
-- silently target globals.
-- qrAlwaysVisible is forward-decl'd here so EndSession (above the slash handler
-- that owns the toggle) can preserve the user's debug visibility setting when
-- session ends.
-- qrMoveMode is opt-in mouse/drag mode. Normal visible QR must not capture
-- mouse input because it sits over gameplay HUD while hosting.
-- _qrSuppressedByInteraction: orthogonal to session/debug — true while any
-- tracked Blizzard interaction frame (vendor, NPC, quest, mail, bank, taxi,
-- character, map, etc.) is open. It grants a short transport grace so the QR
-- does not immediately cover a panel, but must never stop applicant updates
-- for the entire lifetime of that panel.
-- qrForceVisibleForShot is a transport-only visibility lease for force shots
-- such as EndSession's final clear while an interaction frame has hidden QR.
local lastSnapshotHash, lastShotTime, pendingShotDirty,
      qrAlwaysVisible, qrMoveMode, suppressShotsUntil,
      _qrSuppressedByInteraction, qrForceVisibleForShot,
      qrForceVisibleShotGen, lastQREncodeMode, lastQREncodeBytes,
      lastQREncodeError

-- The settings section is created lazily inside the shared setup window.
local settingsFrame, enabledCheckbox,
      autoMPlusPlaystyleDropdown,
      autoMPlusPlaystyleFallbackText
local settingsFrameAttached = false

local lfgEntryCreationHookState = {
    hooksSetup = false,
    hookError = nil,
}
local lfgEntryCreationKeyCaptureHooked = setmetatable({}, { __mode = "k" })
local entryCreationKeyState = {
    settingsFrameAttachWatcher = nil,
    END_SESSION_CLEAR_RETRY_DELAY_S = QR_RENDER_SETTLE_S * 2,
    TERMINAL_CLEAR_MAX_DISPATCHES = 2,
    TERMINAL_CLEAR_MAX_PRECAPTURE_FAILURES = 2,
    terminalClearDispatchCount = 0,
    terminalClearPreCaptureFailureCount = 0,
    terminalClearSessionGen = nil,
    terminalClearRetryScheduled = false,
    DISABLE_CVAR_RESTORE_AFTER_CLEAR_DELAY_S = QR_RENDER_SETTLE_S * 3,
    entryCreationKeyLevelCache = nil,
    pendingEntryCreationKeyLevelCache = nil,
    activeListingCacheContext = nil,
    activeListingGeneration = 0,
    activeListingMaybeChanged = false,
    lfgEntryCreationKeyCapturePending = false,
    lfgDefaultPlaystylePending = false,
    entryCreationKeyLevelCacheDecision = "none",
    lastPayloadApplicantCount = 0,
    lastPayloadRosterCount = 0,
    lastPayloadRosterIncomplete = false,
    lastEmittedApplicantCount = 0,
    rosterChangedSinceLastPayload = false,
    ROSTER_CHANGE_PREFLIGHT_DEADLINE_S = 2.0,
    ROSTER_INSPECT_RETRY_COOLDOWN_S = 15.0,
    ROSTER_INSPECT_MAX_TIMEOUTS_PER_SESSION = 2,
    -- Retry the expensive roster/RaiderIO builder only on a bounded backoff.
    -- The 0.5s transport poll must keep listing/applicant state fresh without
    -- rebuilding a roster surface that is already known to be incomplete.
    ROSTER_LOAD_RETRY_DELAYS_S = { 0.5, 2.0, 5.0, 15.0 },
    rosterLoadRetryAttempt = 0,
    rosterLoadRetryReady = true,
    rosterLoadRetryExhausted = false,
    rosterChangePreflightDeadline = nil,
    rosterChangePreflightToken = 0,
    pendingTtl = 10,
    NONTERMINAL_SNAPSHOT_MIN_SENDS = 2,
    lastDeliverySnapshotHash = nil,
    lastDeliverySnapshotSendCount = 0,
    -- Overflow snapshots are transmitted as bounded APS1 v10 fragment
    -- envelopes containing one frozen, complete logical payload. Keep this state on
    -- the existing table: the file is close to Lua 5.1's 200-local limit.
    QR_OVERFLOW_WIRE_VERSION = 0x0A,
    QR_OVERFLOW_FRAGMENT_BYTES = 640,
    QR_OVERFLOW_MAX_FRAGMENTS = 128,
    QR_OVERFLOW_MIN_SENDS = 2,
    QR_OVERFLOW_SHOT_INTERVAL_S = 1.05,
    qrOverflowStreamID = nil,
    qrOverflowGenerationCounter = 0,
    qrOverflowState = nil,
    qrOverflowSupersededCount = 0,
    qrOverflowLastFailure = nil,
    -- Interaction panels get a brief visual grace, not an indefinite transport
    -- veto. Users can keep a vendor, map, or character panel open while they
    -- continue monitoring applicants in the companion.
    QR_INTERACTION_MAX_DEFER_S = 1.0,
    qrInteractionSuppressionStartedAt = nil,
    qrInteractionCaptureUntrusted = false,
    qrInteractionOverflowTaintedGeneration = nil,
    -- Gameplay suppression is separate from interaction suppression. It is a
    -- hard transport gate: combat, an active Mythic+ challenge, or a raid boss
    -- encounter must not build, paint, reveal, or capture QR work.
    qrGameplaySuppressed = false,
    qrGameplayCombatActive = false,
    qrGameplayCombatEventActive = false,
    qrGameplayCombatAPIConfirmedActive = false,
    qrGameplayChallengeActive = false,
    qrGameplayChallengeEventActive = false,
    qrGameplayChallengeAPIConfirmedActive = false,
    -- An active challenge is stricter than the general combat/loading gate.
    -- Stop the periodic scanner and invalidate optional background helpers so
    -- ApplicantScout is effectively dormant until the run ends.
    challengeDormant = false,
    challengeDormantRosterDirty = false,
    challengeResumeCheckToken = 0,
    CHALLENGE_RESUME_CHECK_DELAYS_S = { 0.25, 0.5, 1.0, 2.0 },
    challengeDormantOptionalEventsRegistered = true,
    challengeDormantOptionalEvents = {
        "ADDON_LOADED",
        "PARTY_LEADER_CHANGED",
        "GROUP_ROSTER_UPDATE",
        "GROUP_LEFT",
        "CHAT_MSG_ADDON",
        "PLAYER_SPECIALIZATION_CHANGED",
        "INSPECT_READY",
        "PLAYER_INTERACTION_MANAGER_FRAME_SHOW",
        "PLAYER_INTERACTION_MANAGER_FRAME_HIDE",
    },
    eventFrame = nil,
    scanTicker = nil,
    scanTickerStartCount = 0,
    scanTickerStopCount = 0,
    qrGameplayEncounterActive = false,
    qrGameplayEncounterEventActive = false,
    qrGameplayEncounterAPIConfirmedActive = false,
    -- Loading can already be in progress before this addon receives events.
    -- LOADING_SCREEN_DISABLED is the only authority that the framebuffer is
    -- visible again; PLAYER_ENTERING_WORLD fires slightly earlier.
    qrGameplayLoadingActive = true,
    qrGameplayLoadingResumeGen = 0,
    QR_LOADING_RESUME_DELAY_S = 0.30,
    qrGameplaySuppressionReason = "none",
    qrTransportJobForce = false,
    lastPayloadBuildError = nil,
    lastPayloadTotalBytes = 0,
    groupTransportGen = 0,
    rioMPlusSummaryCache = {},
    cleanUnknownLabel = nil,
    cleanUnknownObjectLabel = nil,
    -- Read-only by convention: payload builders only serialize these zero fields.
    emptyRaiderIOMPlusSummary = {
        currentScore = 0,
        mainScore = 0,
        hasProfile = false,
        bestKey = 0,
        bestDungeonKey = 0,
        timedAtOrAbove = 0,
        timedAtOrAboveMinus1 = 0,
        timedAtOrAboveMinus2 = 0,
        completedAtOrAboveMinus1 = 0,
        dungeonCount = 0,
    },
    qrPaintJobGen = 0,
    qrPaintInProgress = false,
    qrCaptureInProgress = false,
    qrPaintDirtyDuringPaint = false,
    qrTransportJobStartedAt = nil,
    qrTransportJobCaptureRequestedAt = nil,
    qrTransportJobTerminalClear = false,
    qrTransportJobTerminalClearDispatchRefunded = false,
    qrTransportJobTerminalClearPreCaptureFailureRecorded = false,
    qrTransportJobInteractionActiveAtCapture = false,
    qrTransportJobOverflowGeneration = nil,
    qrTransportJobLFGReadsAllowed = true,
    SCREENSHOT_CVAR_RESTORE_DELAY_S = 0.05,
    screenshotCVarLeaseGeneration = 0,
    SCREENSHOT_FAILURE_MAX_ATTEMPTS = 2,
    screenshotFailureHash = nil,
    screenshotFailureAttemptCount = 0,
    screenshotAwaitingResult = false,
    screenshotAwaitingJobGen = nil,
    screenshotAwaitingSuperseded = false,
    screenshotAwaitingStarted = false,
    screenshotResultHandler = nil,
    screenshotExternalInProgress = false,
    screenshotExternalStartedAt = nil,
    screenshotExternalPendingCount = 0,
    screenshotExternalOrphaned = false,
    screenshotOverlapAmbiguous = false,
    EXTERNAL_SCREENSHOT_TIMEOUT_S = 8.0,
    screenshotPendingForce = false,
    screenshotPendingTerminalClear = false,
    screenshotPendingSessionGen = nil,
    screenshotPendingLFGReadsAllowed = true,
    screenshotLastResult = "never",
    QR_TRANSPORT_JOB_TIMEOUT_S = 8.0,
    QR_RECOVERY_NOTICE_COOLDOWN_S = 30,
    qrTransportRecoveryCount = 0,
    qrTransportLastRecoveryReason = "never",
    qrTransportLastRecoveryPrintAt = nil,
    qrTextureVisibleHighWater = 0,
    qrRenderedPayload = nil,
    transportDirtyGeneration = 0,
    LEADER_KEY_TTL_S = 60,
    LEADER_KEY_REQUEST_THROTTLE_S = 3,
    LEADER_KEY_REQUEST_RETRY_DELAY_S = 1.0,
    LEADER_KEY_REQUEST_MAX_RETRIES = 5,
    leaderKeystone = nil,
    leaderKeystoneLastRequestAt = 0,
    leaderKeystoneLastRequestStatus = "never",
    leaderKeystoneRequestRetryToken = 0,
    leaderKeystoneRequestRetryDeadline = nil,
    leaderKeystoneRequestRetryGeneration = nil,
    leaderKeystoneRefreshToken = 0,
    leaderKeystoneRefreshDeadline = nil,
    leaderKeystoneRefreshGeneration = nil,
    leaderKeystoneContextCombatDeferred = false,
    leaderKeystoneCallbackRegistered = false,
    leaderKeystoneLib = nil,
    leaderKeystoneCallbackOwner = {},
    libKeystonePrefixRegistered = false,
    libKeystoneShim = nil,
    libKeystoneShimCallbacks = {},
    libKeystoneLastSendStatus = "never",
    LIB_KEYSTONE_RESPONSE_RETRY_DELAY_S = 1.0,
    LIB_KEYSTONE_RESPONSE_MAX_RETRIES = 3,
    libKeystoneResponseRetryToken = 0,
    libKeystoneResponseRetryDeadline = nil,
    libKeystoneResponseRetryGeneration = nil,
    -- WARNING: keep Auto Hi state on this existing table instead of adding
    -- top-level locals; this file is near Lua 5.1's 200-local chunk limit.
    AUTO_HI_DELAY_S = 5,
    AUTO_HI_NEW_PARTY_MEMBER_DELAY_S = 10,
    AUTO_HI_RETRY_DELAY_S = 1.0,
    AUTO_HI_MAX_RETRIES = 5,
    -- Preserve the existing 160-character ASCII UX as a UTF-8 byte budget,
    -- safely below WoW's 255-byte single-message protocol ceiling.
    AUTO_HI_MAX_BYTES = 160,
    AUTO_HI_PARTY_SAMPLE_RETRY_DELAY_S = 0.5,
    AUTO_HI_PARTY_SAMPLE_MAX_RETRIES = 5,
    autoHiLastSendStatus = "never",
    autoHiGroupStateKnown = false,
    autoHiWasInGroup = false,
    autoHiWasInSoloGroup = false,
    autoHiGroupGen = 0,
    autoHiGroupRetryToken = 0,
    autoHiGroupRetryDeadline = nil,
    autoHiGroupRetryGeneration = nil,
    autoHiKnownPartyGUIDs = {},
    autoHiKnownPartyMembersPrimed = false,
    autoHiPendingNewPartyGUIDs = {},
    autoHiNewPartyGreetingScheduledGeneration = nil,
    autoHiPartySampleRetryToken = 0,
    autoHiPartySampleRetryScheduled = false,
    autoHiPartySamplePending = false,
    autoHiNewPartyMemberGen = 0,
    autoHiNewPartyRetryToken = 0,
    autoHiNewPartyRetryDeadline = nil,
    autoHiNewPartyRetryGeneration = nil,
    rosterInspectIlvlByGUID = {},
    rosterInspectKnownGUIDs = {},
}

entryCreationKeyState.ClearScreenshotFailureState = function()
    entryCreationKeyState.screenshotFailureHash = nil
    entryCreationKeyState.screenshotFailureAttemptCount = 0
end

entryCreationKeyState.ScreenshotFailureBudgetExhausted = function(hash)
    return entryCreationKeyState.screenshotFailureHash == hash
        and (entryCreationKeyState.screenshotFailureAttemptCount or 0)
            >= entryCreationKeyState.SCREENSHOT_FAILURE_MAX_ATTEMPTS
end

entryCreationKeyState.RecordScreenshotFailure = function(hash)
    if entryCreationKeyState.screenshotFailureHash ~= hash then
        entryCreationKeyState.screenshotFailureHash = hash
        entryCreationKeyState.screenshotFailureAttemptCount = 0
    end
    entryCreationKeyState.screenshotFailureAttemptCount =
        (entryCreationKeyState.screenshotFailureAttemptCount or 0) + 1
    return not entryCreationKeyState.ScreenshotFailureBudgetExhausted(hash)
end

-- ───────────────────────────────────────────────────────────
-- helpers

local function IsSecretValue(v)
    local issv = _G.issecretvalue
    if issv == nil then return false end
    if type(issv) ~= "function" then return true end
    local ok, isSecret = pcall(issv, v)
    if not ok then return true end
    return isSecret == true
end

entryCreationKeyState.ClearPendingForcedScreenshot = function()
    entryCreationKeyState.screenshotPendingForce = false
    entryCreationKeyState.screenshotPendingTerminalClear = false
    entryCreationKeyState.screenshotPendingSessionGen = nil
    entryCreationKeyState.screenshotPendingLFGReadsAllowed = true
end

entryCreationKeyState.QueuePendingForcedScreenshot = function(
    terminalClear,
    lfgReadsAllowed
)
    entryCreationKeyState.screenshotPendingForce = true
    if terminalClear then
        entryCreationKeyState.screenshotPendingTerminalClear = true
    end
    entryCreationKeyState.screenshotPendingSessionGen = sessionGen
    entryCreationKeyState.screenshotPendingLFGReadsAllowed =
        lfgReadsAllowed ~= false
end

entryCreationKeyState.TakePendingForcedScreenshot = function()
    local pending = entryCreationKeyState.screenshotPendingForce == true
    local terminalClear =
        entryCreationKeyState.screenshotPendingTerminalClear == true
    local pendingSessionGen = entryCreationKeyState.screenshotPendingSessionGen
    local lfgReadsAllowed =
        entryCreationKeyState.screenshotPendingLFGReadsAllowed ~= false
    entryCreationKeyState.ClearPendingForcedScreenshot()
    return pending, terminalClear, pendingSessionGen, lfgReadsAllowed
end

-- Shared forced-or-dirty branch for the MaybeTriggerScreenshot early-outs:
-- forced work is queued for the next safe ticker, normal work stays dirty.
-- extraFlag also flags paint-dirty for the in-flight-screenshot path.
local function queueForcedOrMarkDirty(force, terminalClear, lfgReadsAllowed, extraFlag)
    if force then
        entryCreationKeyState.QueuePendingForcedScreenshot(
            terminalClear,
            lfgReadsAllowed
        )
    else
        pendingShotDirty = true
        if extraFlag then
            entryCreationKeyState.qrPaintDirtyDuringPaint = true
        end
    end
end

entryCreationKeyState.TerminalClearOwnsTransport = function()
    if isSessionActive
       or entryCreationKeyState.terminalClearSessionGen ~= sessionGen then
        return false
    end
    return entryCreationKeyState.screenshotPendingTerminalClear == true
        or entryCreationKeyState.qrTransportJobTerminalClear == true
        or entryCreationKeyState.terminalClearRetryScheduled == true
end

entryCreationKeyState.RefundTerminalClearDispatchForCurrentJob = function()
    if entryCreationKeyState.qrTransportJobTerminalClear ~= true
       or entryCreationKeyState.qrTransportJobTerminalClearDispatchRefunded
       or (entryCreationKeyState.terminalClearDispatchCount or 0) <= 0 then
        return false
    end
    entryCreationKeyState.terminalClearDispatchCount =
        entryCreationKeyState.terminalClearDispatchCount - 1
    entryCreationKeyState.qrTransportJobTerminalClearDispatchRefunded = true
    return true
end

entryCreationKeyState.RecordTerminalClearPreCaptureFailureForCurrentJob = function()
    if entryCreationKeyState.qrTransportJobTerminalClear ~= true
       or entryCreationKeyState.qrTransportJobTerminalClearPreCaptureFailureRecorded then
        return false
    end
    entryCreationKeyState.terminalClearPreCaptureFailureCount =
        (entryCreationKeyState.terminalClearPreCaptureFailureCount or 0) + 1
    entryCreationKeyState.qrTransportJobTerminalClearPreCaptureFailureRecorded = true
    return true
end

entryCreationKeyState.TerminalClearRetryBudgetRemaining = function()
    return (entryCreationKeyState.terminalClearDispatchCount or 0)
            < entryCreationKeyState.TERMINAL_CLEAR_MAX_DISPATCHES
        and (entryCreationKeyState.terminalClearPreCaptureFailureCount or 0)
            < entryCreationKeyState.TERMINAL_CLEAR_MAX_PRECAPTURE_FAILURES
end

entryCreationKeyState.DispatchPendingForcedScreenshot = function()
    local pendingForce, pendingTerminalClear,
          pendingSessionGen, pendingLFGReadsAllowed =
        entryCreationKeyState.TakePendingForcedScreenshot()
    if not pendingForce or pendingSessionGen ~= sessionGen then
        return false
    end
    if pendingTerminalClear then
        if not isSessionActive
           and entryCreationKeyState.terminalClearSessionGen
               == pendingSessionGen then
            MaybeTriggerScreenshot(true, nil, true)
            return true
        end
        return false
    end
    if entryCreationKeyState.TerminalClearOwnsTransport() then
        return false
    end
    local currentLFGReadsAllowed = pendingLFGReadsAllowed
        and not IsChatMessagingLockdown()
    return MaybeTriggerScreenshot(true, nil, nil, currentLFGReadsAllowed) ~= false
end

entryCreationKeyState.CleanUnitAPIBoolean = function(api, ...)
    if type(api) ~= "function" then return nil end
    local ok, value = pcall(api, ...)
    if not ok then return nil end
    local okSecret, isSecret = pcall(IsSecretValue, value)
    if not okSecret or isSecret then return nil end
    local okTrue, isTrue = pcall(function() return value == true end)
    if okTrue and isTrue then return true end
    local okFalse, isFalse = pcall(function() return value == false end)
    if okFalse and isFalse then return false end
    return nil
end

entryCreationKeyState.CleanUnitIsGroupLeader = function(unit)
    return entryCreationKeyState.CleanUnitAPIBoolean(UnitIsGroupLeader, unit)
end

entryCreationKeyState.NoteRosterIdentityReadUnknown = function(reason)
    entryCreationKeyState.rosterInspectBatchLastBlockReason = reason
    if entryCreationKeyState.CleanUnitAPIBoolean(InCombatLockdown) == true then
        entryCreationKeyState.rosterInspectBatchCombatDeferred = true
    end
end

entryCreationKeyState.CleanRosterGUIDValue = function(guid)
    local okSecret, isSecret = pcall(IsSecretValue, guid)
    if not okSecret or isSecret then return "", true end
    if guid == nil or guid == "" then return "", false end
    if type(guid) ~= "string" then return "", true end
    return guid, false
end

entryCreationKeyState.UnitGUIDForRoster = function(unit)
    if not UnitGUID then
        entryCreationKeyState.NoteRosterIdentityReadUnknown("unit-guid-unknown")
        return ""
    end
    local ok, guid = pcall(UnitGUID, unit)
    if not ok then
        entryCreationKeyState.NoteRosterIdentityReadUnknown("unit-guid-unknown")
        return ""
    end
    local cleanGUID, blocked = entryCreationKeyState.CleanRosterGUIDValue(guid)
    if blocked then
        entryCreationKeyState.NoteRosterIdentityReadUnknown("unit-guid-unknown")
    end
    return cleanGUID
end

SafeStr = function(v, secretFallback)
    -- Boundary cleanse for C_LFGList field reads. Secret detection must be
    -- the first operation on potential API values: even tostring(secret), type
    -- checks after stringification, or string ops can propagate secret-taint.
    if IsSecretValue(v) then
        if secretFallback ~= nil then return secretFallback end
        return "?"
    end
    if v == nil then return "" end
    if type(v) == "boolean" then return v and "1" or "0" end
    local s = tostring(v)
    -- ~ historically used as field separator in chatlog era; kept as defensive
    -- substitution since some companion code paths still parse on it as a
    -- delimiter when displaying free-text fields.
    s = s:gsub("~", "-")
    s = s:gsub("|c%x%x%x%x%x%x%x%x", "")  -- color start |cAARRGGBB
    s = s:gsub("|c%x%x%x%x%x%x", "")      -- short color |cRRGGBB
    s = s:gsub("|r", "")                   -- color reset
    s = s:gsub("|K[^|]*|k", "")            -- protected player link text
    s = s:gsub("|H[^|]*|h", "")            -- link start
    s = s:gsub("|h", "")                   -- link end
    s = s:gsub("|T[^|]*|t", "")            -- texture
    s = s:gsub("|t", "")                   -- texture end
    s = s:gsub("|n", " ")                  -- newline → space
    s = s:gsub("|", "")                    -- any remaining bare | (defensive)
    -- Newlines/tabs in clipboard-pasted comments would corrupt our binary
    -- length-prefixed encoding (the count byte covers utf-8 bytes, but companion
    -- displays the string verbatim — multi-line comments look broken in overlay).
    s = s:gsub("[\r\n\t]+", " ")
    return s
end

local function SafeDiag(v)
    if IsSecretValue(v) then return "<secret>" end
    if v == nil then return "nil" end
    return tostring(v)
end

local function SafeNumber(v, default)
    if IsSecretValue(v) then return default or 0 end
    if v == nil then return default or 0 end
    local tv = type(v)
    if tv ~= "number" and tv ~= "string" then return default or 0 end
    local n = tonumber(v)
    if n == nil or n ~= n or n == math.huge or n == -math.huge then
        return default or 0
    end
    return n
end

local function SafeRoundedNumber(v, default)
    return math.floor(SafeNumber(v, default) + 0.5)
end

local function SafeTable(v)
    if IsSecretValue(v) then return nil end
    if type(v) == "table" then return v end
    return nil
end

local function SafeEnumKey(v, default)
    if IsSecretValue(v) then return default end
    local tv = type(v)
    if tv == "string" or tv == "number" then return v end
    return default
end

-- Secret-safe group-size read with explicit nil semantics (same pattern as
-- CleanUnitAPIBoolean, which only covers booleans). Returns a clean count or
-- nil when the API is missing, fails, or returns a secret value. Callers must
-- handle nil explicitly: unknown size fails closed, never as solo/empty.
-- Defined here (not next to CleanUnitAPIBoolean) so the SafeNumber upvalue
-- is in scope; see the local/upvalue budget warning below.
entryCreationKeyState.CleanGroupMemberCount = function()
    if type(GetNumGroupMembers) ~= "function" then return nil end
    local ok, value = pcall(GetNumGroupMembers)
    if not ok or IsSecretValue(value) then return nil end
    local count = SafeNumber(value, -1)
    if count < 0 or count > 40 or count ~= math.floor(count) then return nil end
    return count
end

IsChatMessagingLockdown = function()
    local api = C_ChatInfo and C_ChatInfo.InChatMessagingLockdown
    if type(api) ~= "function" then return false end
    -- Unknown/protected lockdown state fails closed for LFG reads. Roster-only
    -- transport can still proceed with the explicit unavailable flag.
    return entryCreationKeyState.CleanUnitAPIBoolean(api) ~= false
end

local function _NormalizeAutoMPlusPlaystyleToken(token)
    if IsSecretValue(token) or type(token) ~= "string" then
        return AUTO_MPLUS_PLAYSTYLE_DEFAULT
    end
    if token == AUTO_MPLUS_PLAYSTYLE_DISABLED then
        return token
    end
    for _, option in ipairs(AUTO_MPLUS_PLAYSTYLE_OPTIONS) do
        if token == option.token then
            return token
        end
    end
    return AUTO_MPLUS_PLAYSTYLE_DEFAULT
end

local function _NormalizeAutoMPlusPlaystyleCommand(token)
    if IsSecretValue(token) or type(token) ~= "string" then return nil end
    token = token:lower():gsub("^%s+", ""):gsub("%s+$", "")
    if token == "" then return nil end
    return AUTO_MPLUS_PLAYSTYLE_ALIASES[token]
end

local function _GetAutoMPlusPlaystyleLabel(token)
    token = _NormalizeAutoMPlusPlaystyleToken(token)
    for _, option in ipairs(AUTO_MPLUS_PLAYSTYLE_OPTIONS) do
        if token == option.token then
            if option.labelGlobal and _G[option.labelGlobal] then
                return _G[option.labelGlobal]
            end
            return option.fallback
        end
    end
    return "Competitive"
end

local function _GetAutoMPlusPlaystyleStatusText()
    local token = _NormalizeAutoMPlusPlaystyleToken(
        ApplicantScoutDB and ApplicantScoutDB.autoMPlusPlaystyle)
    local label = _GetAutoMPlusPlaystyleLabel(token)
    if token == AUTO_MPLUS_PLAYSTYLE_DISABLED then
        return label
    end
    return label .. " (" .. token .. ")"
end

local function _GetConfiguredMPlusPlaystyleEnum()
    local token = _NormalizeAutoMPlusPlaystyleToken(
        ApplicantScoutDB and ApplicantScoutDB.autoMPlusPlaystyle)
    if token == AUTO_MPLUS_PLAYSTYLE_DISABLED then return nil, token end

    local enum = _G.Enum
    local generalPlaystyleEnum = enum and enum.LFGEntryGeneralPlaystyle
    local value = generalPlaystyleEnum and generalPlaystyleEnum[token]
    if value == nil or IsSecretValue(value) then return nil, token end
    return value, token
end

-- Return a prefix no longer than maxBytes that never ends inside a UTF-8
-- sequence. Lua 5.1 has byte strings and no native utf8 library.
entryCreationKeyState.TruncateUTF8Bytes = function(str, maxBytes)
    if #str <= maxBytes then return str end

    local start = maxBytes
    while start > 0 do
        local b = string.byte(str, start)
        if not (b and b >= 128 and b <= 191) then
            break
        end
        start = start - 1
    end

    if start <= 0 then return "" end

    local b = string.byte(str, start)
    local len
    if b <= 127 then
        len = 1
    elseif b >= 194 and b <= 223 then
        len = 2
    elseif b >= 224 and b <= 239 then
        len = 3
    elseif b >= 240 and b <= 244 then
        len = 4
    else
        return str:sub(1, start - 1)
    end

    local endsAt = start + len - 1
    if endsAt > maxBytes then
        return str:sub(1, start - 1)
    end

    for i = start + 1, endsAt do
        local cb = string.byte(str, i)
        if not (cb and cb >= 128 and cb <= 191) then
            return str:sub(1, start - 1)
        end
    end

    return str:sub(1, maxBytes)
end

entryCreationKeyState.NormalizeAutoHiMessage = function(value)
    if type(value) ~= "string" then return "" end
    local text = value:gsub("[%c]", " ")
    text = text:gsub("^%s+", ""):gsub("%s+$", "")
    text = entryCreationKeyState.TruncateUTF8Bytes(
        text,
        entryCreationKeyState.AUTO_HI_MAX_BYTES
    )
    return text:gsub("%s+$", "")
end

entryCreationKeyState.NormalizeSavedBoolean = function(value)
    if IsSecretValue(value) then return false end
    local valueType = type(value)
    if valueType == "boolean" then return value end
    if valueType == "number" then
        if value ~= value then return false end
        return value == 1
    end
    if valueType == "string" then
        local token = value:gsub("^%s+", ""):gsub("%s+$", ""):lower()
        return token == "true" or token == "1"
            or token == "on" or token == "yes"
    end
    return false
end

InitDB = function()
    if type(ApplicantScoutDB) ~= "table" then ApplicantScoutDB = {} end
    -- Old releases saved this position across reloads. That made the native
    -- panel appear in its default slot before our ticker moved it on screen.
    ApplicantScoutDB.pveFramePosition = nil
    if ApplicantScoutDB.autoMPlusPlaystyle == nil
       and ApplicantScoutDB.autoCompetitivePlaystyle ~= nil then
        local legacyCompetitive =
            entryCreationKeyState.NormalizeSavedBoolean(
                ApplicantScoutDB.autoCompetitivePlaystyle
            )
        ApplicantScoutDB.autoMPlusPlaystyle =
            legacyCompetitive and AUTO_MPLUS_PLAYSTYLE_DEFAULT
            or AUTO_MPLUS_PLAYSTYLE_DISABLED
    end
    for k, v in pairs(DB_DEFAULTS) do
        if ApplicantScoutDB[k] == nil then ApplicantScoutDB[k] = v end
    end
    -- Canonicalize a persisted QR position written by another build: anything
    -- that is not a finite {x,y} pair reverts to the default sentinel (nil),
    -- mirroring _NormalizeQRPosition's validation (kept inline: that helper
    -- is defined further down and InitDB must stay callable from ADDON_LOADED
    -- without new chunk-level locals). Unknown keys are preserved for forward
    -- compatibility — nothing is dropped here.
    do
        local persistedQRPosition = ApplicantScoutDB.qrFramePosition
        if persistedQRPosition ~= nil then
            local qrX, qrY
            if type(persistedQRPosition) == "table" then
                qrX, qrY = persistedQRPosition.x, persistedQRPosition.y
            end
            local function isFiniteQRCoord(v)
                return type(v) == "number" and v == v
                    and v > -100000 and v < 100000
            end
            if not (isFiniteQRCoord(qrX) and isFiniteQRCoord(qrY)) then
                ApplicantScoutDB.qrFramePosition = nil
            end
        end
    end
    ApplicantScoutDB.autoMPlusPlaystyle =
        _NormalizeAutoMPlusPlaystyleToken(ApplicantScoutDB.autoMPlusPlaystyle)
    ApplicantScoutDB.autoHiMessage =
        entryCreationKeyState.NormalizeAutoHiMessage(ApplicantScoutDB.autoHiMessage)
    ApplicantScoutDB.enabled =
        entryCreationKeyState.NormalizeSavedBoolean(ApplicantScoutDB.enabled)
    ApplicantScoutDB.setupAutoHidden =
        entryCreationKeyState.NormalizeSavedBoolean(ApplicantScoutDB.setupAutoHidden)
    -- Older completion buttons did not represent an explicit reminder preference.
    ApplicantScoutDB.setupDismissed = ApplicantScoutDB.setupAutoHidden
    ApplicantScoutDB.debug =
        entryCreationKeyState.NormalizeSavedBoolean(ApplicantScoutDB.debug)
    ApplicantScoutDB.autoHiGreetNewPartyMembers =
        entryCreationKeyState.NormalizeSavedBoolean(
            ApplicantScoutDB.autoHiGreetNewPartyMembers
        )
    entryCreationKeyState.SetQRAlwaysVisible(entryCreationKeyState.NormalizeSavedBoolean(
        ApplicantScoutDB.qrAlwaysVisible
    ))
    ApplicantScoutDB.debugDefaultMigrated =
        entryCreationKeyState.NormalizeSavedBoolean(
            ApplicantScoutDB.debugDefaultMigrated
        )
    ApplicantScoutDB.autoCompetitivePlaystyle = nil
    if not ApplicantScoutDB.debugDefaultMigrated then
        ApplicantScoutDB.debug = false
        ApplicantScoutDB.debugDefaultMigrated = true
    end
end

APSPrint = function(msg)
    print("|cff00ff7fApplicantScout|r " .. msg)
end

-- ───────────────────────────────────────────────────────────
-- Transport-session lifecycle: active while either the player's own LFG
-- listing or a real group roster exists. A listing can end and be recreated
-- inside one roster-backed transport session; that narrower boundary resets
-- listing delivery state without emitting a terminal clear for the party.
--   StartSession: invariant transition false→true. Resets snapshot dedup
--                 state for fresh full snapshot.
--   EndSession:   invariant transition true→false. Force-emits final empty
--                 snapshot (clears companion overlay state).
--   sessionGen:   monotonic counter — verified by EndSession's deferred
--                 terminal-clear capture and Hide callbacks so a fast
--                 Start→End→Start sequence doesn't let the prior End mutate
--                 a fresh session.

StartSession = function()
    if isSessionActive then return end
    isSessionActive = true
    sessionGen = sessionGen + 1
    entryCreationKeyState.applicantMemberInfoCache = nil
    entryCreationKeyState.ClearPendingForcedScreenshot()

    -- QR transport state reset: force fresh full snapshot at session start.
    -- BuildPayload emits VERSION on every shot so companion-launched-mid-session
    -- still receives region/realm info from the freshest backlog snapshot.
    lastSnapshotHash = nil
    lastShotTime = 0
    entryCreationKeyState.lastEmittedApplicantCount = 0
    entryCreationKeyState.lastEmittedRosterIncomplete = false
    entryCreationKeyState.lastDeliverySnapshotHash = nil
    entryCreationKeyState.lastDeliverySnapshotSendCount = 0
    entryCreationKeyState.qrInteractionCaptureUntrusted = false
    entryCreationKeyState.qrInteractionOverflowTaintedGeneration = nil
    entryCreationKeyState.ClearQROverflowTransport("session-start")
    entryCreationKeyState.qrOverflowLastFailure = nil
    entryCreationKeyState.ClearScreenshotFailureState()
    entryCreationKeyState.terminalClearDispatchCount = 0
    entryCreationKeyState.terminalClearPreCaptureFailureCount = 0
    entryCreationKeyState.terminalClearSessionGen = nil
    entryCreationKeyState.terminalClearRetryScheduled = false
    pendingShotDirty = false
    lastQREncodeMode = "never"
    lastQREncodeBytes = 0
    lastQREncodeError = nil
    if entryCreationKeyState.screenshotAwaitingResult then
        -- SCREENSHOT_* has no request identity. Keep the old handler armed so
        -- its eventual event/timeout can be consumed without resolving a new
        -- session capture.
        entryCreationKeyState.screenshotAwaitingSuperseded = true
    else
        entryCreationKeyState.qrPaintJobGen = (entryCreationKeyState.qrPaintJobGen or 0) + 1
        entryCreationKeyState.ClearQRTransportJob()
    end
    qrForceVisibleShotGen = (qrForceVisibleShotGen or 0) + 1
    qrForceVisibleForShot = false
    if qrFrame then qrFrame:SetFrameStrata("DIALOG") end
    entryCreationKeyState.rioMPlusSummaryCache = {}
    entryCreationKeyState.lastQuietFullPartySignature = nil
    entryCreationKeyState.lastPayloadQuietFullPartySignature = nil
    entryCreationKeyState.MarkRosterCompositionChanged()
    entryCreationKeyState.ClearRosterInspectBatchState()
    entryCreationKeyState.ClearRosterInspectFailureState()
    entryCreationKeyState.ResetRosterInspectDataCache()
    entryCreationKeyState.ReconcileRosterInspectMembership()
    entryCreationKeyState.RequestLeaderKeystone(true)

    -- QR is no longer shown for the entire session. The first changed snapshot
    -- will paint the QR, take a short visibility lease, wait QR_RENDER_SETTLE_S,
    -- capture, and hide it again. Manual debug/move modes still flow through
    -- the same visibility coordinator.
    suppressShotsUntil = 0
    _RefreshQRVisibility()
    -- Single user-visible confirmation per session start. Transport is one-way
    -- (screenshots out, nothing back), so this line is the only in-game proof
    -- that the companion should start updating its overlay.
    APSPrint("session started — emitting; overlay should update in the companion")
end

EndSession = function()
    if not isSessionActive then return end
    isSessionActive = false  -- claim the transition; further scans early-return

    scanDirty = false
    -- Force-shot path bypasses suppressShotsUntil via force=true, but clear
    -- the gate explicitly so a fresh StartSession that happens before the
    -- old gate would have expired starts with a clean render-settle window.
    suppressShotsUntil = 0

    -- Final force-shot: terminalClear makes BuildPayload emit has_listing=0,
    -- 0 applicants, and roster_count=0. Companion treats no-listing + roster
    -- as valid Party state, so teardown must explicitly omit roster rows.
    -- Bypasses dedup + throttle (force=true). Completion schedules one serialized
    -- resend so an async first job cannot be cancelled by an absolute retry timer.
    entryCreationKeyState.ClearRosterInspectBatchState()
    entryCreationKeyState.ClearRosterInspectFailureState()
    entryCreationKeyState.ClearRosterLoadRetryState()
    entryCreationKeyState.ClearRosterCompositionChanged()
    if entryCreationKeyState.screenshotAwaitingResult then
        -- Do not orphan an identity-free SCREENSHOT_* result. The terminal
        -- request below is queued behind this physical capture.
        entryCreationKeyState.screenshotAwaitingSuperseded = true
    else
        entryCreationKeyState.qrPaintJobGen = (entryCreationKeyState.qrPaintJobGen or 0) + 1
        entryCreationKeyState.ClearQRTransportJob()
    end
    qrForceVisibleShotGen = (qrForceVisibleShotGen or 0) + 1
    qrForceVisibleForShot = false
    if qrFrame then
        qrFrame:SetFrameStrata("DIALOG")
        _RefreshQRVisibility()
    end
    entryCreationKeyState.terminalClearDispatchCount = 0
    entryCreationKeyState.terminalClearPreCaptureFailureCount = 0
    entryCreationKeyState.terminalClearSessionGen = sessionGen
    entryCreationKeyState.terminalClearRetryScheduled = false
    -- Terminal clear is a small complete v9 frame and is an ordering barrier.
    -- Cancel any in-flight multipart generation before it can finish later.
    entryCreationKeyState.ClearQROverflowTransport("terminal-clear")
    MaybeTriggerScreenshot(true, nil, true)
    entryCreationKeyState.lastQuietFullPartySignature = nil
    entryCreationKeyState.lastPayloadQuietFullPartySignature = nil
    -- Defensive: force-shot path resets pendingShotDirty on success, but if it
    -- early-returned (qrFrame missing, QR encode failure) the flag could persist
    -- across sessions and trigger empty drains in the scan ticker. Clear here.
    pendingShotDirty = false
    entryCreationKeyState.lastEmittedApplicantCount = 0
    entryCreationKeyState.lastDeliverySnapshotHash = nil
    entryCreationKeyState.lastDeliverySnapshotSendCount = 0
    entryCreationKeyState.qrInteractionCaptureUntrusted = false
    entryCreationKeyState.qrInteractionOverflowTaintedGeneration = nil
    entryCreationKeyState.entryCreationKeyLevelCache = nil
    entryCreationKeyState.rioMPlusSummaryCache = {}

    -- Schedule deferred Hide AFTER the final clear-shot has had a chance to
    -- fire. The screenshot path inside MaybeTriggerScreenshot waits the render
    -- settle window before capture after every successful QR repaint. Hiding
    -- synchronously here would make the screenshot capture an empty screen (no QR),
    -- companion never sees the clear signal, overlay stuck showing pre-end
    -- applicants.
    -- All gating (qrAlwaysVisible, new-session-started) re-checked at fire
    -- time so the deferred Hide respects the latest toggle state — important
    -- for /apscout off which resets qrAlwaysVisible right after EndSession.
    if qrFrame then
        local genAtSchedule = sessionGen
        C_Timer.After(QR_RENDER_SETTLE_S, function()
            -- Re-enter the visibility coordinator only if we're still in the
            -- same gen AND the session has actually ended. _RefreshQRVisibility
            -- handles qrAlwaysVisible (debug override stays visible across
            -- session boundaries). Without the gen check a fast Start→End→Start
            -- sequence would apply this old End's "hide" decision atop a fresh
            -- session's StartSession-driven Show.
            if sessionGen == genAtSchedule and not isSessionActive then
                _RefreshQRVisibility()
            end
        end)
    end
end

entryCreationKeyState.ResetListingTransportState = function()
    if not isSessionActive then return false end
    entryCreationKeyState.applicantMemberInfoCache = nil

    -- A same-party delist/relist is not a full transport-session restart, but
    -- every delivery decision owned by the old listing must be retired. In
    -- particular, never finish a multipart applicant snapshot after Blizzard
    -- has replaced the listing that produced it.
    entryCreationKeyState.ClearPendingForcedScreenshot()
    lastSnapshotHash = nil
    lastShotTime = 0
    pendingShotDirty = true
    entryCreationKeyState.lastEmittedApplicantCount = 0
    entryCreationKeyState.lastDeliverySnapshotHash = nil
    entryCreationKeyState.lastDeliverySnapshotSendCount = 0
    entryCreationKeyState.qrInteractionCaptureUntrusted = false
    entryCreationKeyState.qrInteractionOverflowTaintedGeneration = nil
    entryCreationKeyState.ClearQROverflowTransport("listing-change")
    entryCreationKeyState.qrOverflowLastFailure = nil
    entryCreationKeyState.ClearScreenshotFailureState()
    lastQREncodeMode = "never"
    lastQREncodeBytes = 0
    lastQREncodeError = nil

    if entryCreationKeyState.screenshotAwaitingResult then
        -- SCREENSHOT_* has no request identity. Consume the physical result,
        -- but prevent its callback from committing old-listing delivery state.
        entryCreationKeyState.screenshotAwaitingSuperseded = true
    else
        entryCreationKeyState.qrPaintJobGen =
            (entryCreationKeyState.qrPaintJobGen or 0) + 1
        entryCreationKeyState.ClearQRTransportJob()
    end
    qrForceVisibleShotGen = (qrForceVisibleShotGen or 0) + 1
    qrForceVisibleForShot = false
    if qrFrame then qrFrame:SetFrameStrata("DIALOG") end

    entryCreationKeyState.rioMPlusSummaryCache = {}
    entryCreationKeyState.lastQuietFullPartySignature = nil
    entryCreationKeyState.lastPayloadQuietFullPartySignature = nil
    entryCreationKeyState.ClearRosterLoadRetryState()
    suppressShotsUntil = 0
    _RefreshQRVisibility()
    MarkDirty("listingchange")
    return true
end

local function _HasGroupRosterForTransport()
    -- Unknown size cannot start a session or confirm that an existing one ended.
    local groupMemberCount = entryCreationKeyState.AutoHiGroupMemberCount()
    if groupMemberCount == nil then return nil end
    return groupMemberCount > 0
end

entryCreationKeyState.AutoHiGroupMemberCount = function()
    -- Secret-safety: raw GetNumGroupMembers() can raise or return a secret
    -- value in combat; unknown size returns nil and every caller fails
    -- closed (never as solo/empty). Mirrors AutoHiChatChannel.
    return entryCreationKeyState.CleanGroupMemberCount()
end

entryCreationKeyState.ReadActiveLFGEntry = function()
    local lfgAPI = C_LFGList
    if type(lfgAPI) ~= "table" then return nil, false end
    local hasEntry = entryCreationKeyState.CleanUnitAPIBoolean(
        lfgAPI.HasActiveEntryInfo
    )
    if hasEntry == false then return nil, true end
    if hasEntry ~= true or type(lfgAPI.GetActiveEntryInfo) ~= "function" then
        return nil, false
    end
    local ok, rawEntry = pcall(lfgAPI.GetActiveEntryInfo)
    if not ok then return nil, false end
    local entry = SafeTable(rawEntry)
    if not entry then return nil, false end
    local _listingContext, identityKnown =
        entryCreationKeyState.EntryListingCacheContext(entry)
    if not identityKnown then
        -- Presence is cleanly true, but the listing identity is not authoritative.
        -- Preserve the existing epoch and retry instead of treating activity 0 as
        -- a recreated listing. Returning the table lets diagnostics describe the
        -- partial surface while the second result keeps transport fail-closed.
        return entry, false
    end
    return entry, true
end

entryCreationKeyState.IsGroupedForAutoHi = function()
    local players, complete, isParty = entryCreationKeyState.CollectAutoHiPartyMemberGUIDs()
    return next(players) ~= nil, isParty ~= false and not complete
end

entryCreationKeyState.AutoHiChatChannel = function()
    -- Secret-safety: raw IsInGroup()/IsInRaid() can return secret booleans in
    -- combat; branching on them taints this stack (channel choice runs before
    -- the pcall-protected send). Unknown reads fail closed to PARTY.
    local homeCategory = _G.LE_PARTY_CATEGORY_HOME or 1
    local instanceCategory = _G.LE_PARTY_CATEGORY_INSTANCE or 2
    local inHomeGroup = entryCreationKeyState.CleanUnitAPIBoolean(IsInGroup, homeCategory) == true
    local inInstanceGroup = entryCreationKeyState.CleanUnitAPIBoolean(IsInGroup, instanceCategory) == true
    if inInstanceGroup and not inHomeGroup then
        return "INSTANCE_CHAT"
    end
    if entryCreationKeyState.CleanUnitAPIBoolean(IsInRaid) == true then return "RAID" end
    return "PARTY"
end

entryCreationKeyState.SendAutoHiChatMessage = function(message)
    if IsChatMessagingLockdown() then return false, "lockdown" end
    local channel = entryCreationKeyState.AutoHiChatChannel()
    if C_ChatInfo and type(C_ChatInfo.SendChatMessage) == "function" then
        local ok = pcall(function()
            C_ChatInfo.SendChatMessage(message, channel)
        end)
        if ok then return true end
        return false, "send-failed"
    end
    if type(SendChatMessage) == "function" then
        local ok = pcall(function()
            SendChatMessage(message, channel)
        end)
        if ok then return true end
        return false, "send-failed"
    end
    return false, "missing-chat-api"
end

entryCreationKeyState.IsAutoHiSendRetryable = function(reason)
    return reason == "lockdown" or reason == "send-failed"
end

entryCreationKeyState.AutoHiRetryFields = function(kind)
    if kind == "group" then
        return "autoHiGroupRetryToken", "autoHiGroupRetryDeadline", "autoHiGroupRetryGeneration"
    end
    if kind == "new-party" then
        return "autoHiNewPartyRetryToken", "autoHiNewPartyRetryDeadline", "autoHiNewPartyRetryGeneration"
    end
    return nil, nil, nil
end

entryCreationKeyState.ClearAutoHiSendRetry = function(kind)
    local tokenField, deadlineField, generationField =
        entryCreationKeyState.AutoHiRetryFields(kind)
    if not (tokenField and deadlineField and generationField) then return end
    entryCreationKeyState[tokenField] =
        (entryCreationKeyState[tokenField] or 0) + 1
    entryCreationKeyState[deadlineField] = nil
    entryCreationKeyState[generationField] = nil
    if kind == "new-party" then entryCreationKeyState.autoHiNewPartyNextSendAttempt = nil end
end

entryCreationKeyState.ClearAutoHiRuntimeState = function()
    entryCreationKeyState.ClearAutoHiAttemptState("group")
    entryCreationKeyState.autoHiGroupGen =
        entryCreationKeyState.autoHiGroupGen + 1
    entryCreationKeyState.autoHiGroupStateKnown = false
    entryCreationKeyState.autoHiWasInGroup = false
    entryCreationKeyState.autoHiWasInSoloGroup = false
    entryCreationKeyState.ResetAutoHiPartyMembers()
end

entryCreationKeyState.IsAutoHiTrackingEnabled = function()
    -- Sampling can schedule retries before a greeting reaches its send guard.
    -- Manual enable and world/resume entrypoints must obey the same pause.
    return ApplicantScoutDB and ApplicantScoutDB.enabled
        and not entryCreationKeyState.challengeDormant
end

entryCreationKeyState.AutoHiContextReady = function(kind, generation)
    if not entryCreationKeyState.IsAutoHiTrackingEnabled() then return false end
    if kind == "group" then
        if generation ~= entryCreationKeyState.autoHiGroupGen then return false end
        return entryCreationKeyState.IsGroupedForAutoHi()
    end
    if kind == "new-party" then
        if generation ~= entryCreationKeyState.autoHiNewPartyMemberGen then return false end
        if not ApplicantScoutDB.autoHiGreetNewPartyMembers then return false end
        return entryCreationKeyState.IsPartyForAutoHiNewMembers()
    end
    return false
end

entryCreationKeyState.ScheduleAutoHiSendRetry = function(kind, generation, attempt, reason, sampleAttempt)
    if not entryCreationKeyState.IsAutoHiSendRetryable(reason) then
        entryCreationKeyState.autoHiLastSendStatus =
            kind .. " failed: " .. tostring(reason or "unknown")
        entryCreationKeyState.ClearAutoHiAttemptState(kind)
        return false
    end
    attempt = math.floor(SafeNumber(attempt, 1))
    if attempt >= entryCreationKeyState.AUTO_HI_MAX_RETRIES then
        entryCreationKeyState.autoHiLastSendStatus =
            kind .. " exhausted: " .. tostring(reason or "unknown")
        entryCreationKeyState.ClearAutoHiAttemptState(kind)
        return false
    end
    if not (C_Timer and C_Timer.After) then
        entryCreationKeyState.autoHiLastSendStatus = kind .. " retry unavailable"
        entryCreationKeyState.ClearAutoHiAttemptState(kind)
        return false
    end
    local ready, identityUnknown = entryCreationKeyState.AutoHiContextReady(kind, generation)
    if not ready and not identityUnknown then
        entryCreationKeyState.ClearAutoHiAttemptState(kind)
        return false
    end

    local tokenField, deadlineField, generationField =
        entryCreationKeyState.AutoHiRetryFields(kind)
    if not (tokenField and deadlineField and generationField) then return false end
    local now = GetTime and GetTime() or 0
    local delay = entryCreationKeyState.AUTO_HI_RETRY_DELAY_S
    local due = now + delay
    local existingDeadline = entryCreationKeyState[deadlineField]
    if existingDeadline
       and entryCreationKeyState[generationField] == generation
       and existingDeadline <= due then
        return true
    end

    entryCreationKeyState[tokenField] =
        (entryCreationKeyState[tokenField] or 0) + 1
    local retryToken = entryCreationKeyState[tokenField]
    entryCreationKeyState[deadlineField] = due
    entryCreationKeyState[generationField] = generation
    entryCreationKeyState.autoHiLastSendStatus =
        kind .. " retry scheduled: " .. tostring(reason or "unknown")
    C_Timer.After(delay, function()
        if retryToken ~= entryCreationKeyState[tokenField] then return end
        entryCreationKeyState[deadlineField] = nil
        entryCreationKeyState.TrySendAutoHiWithRetry(kind, generation, attempt + 1, sampleAttempt)
    end)
    return true
end

entryCreationKeyState.TrySendAutoHiWithRetry = function(kind, generation, attempt, sampleAttempt)
    if kind == "new-party"
       and entryCreationKeyState.IsAutoHiTrackingEnabled()
       and generation == entryCreationKeyState.autoHiNewPartyMemberGen
       and ApplicantScoutDB.autoHiGreetNewPartyMembers
       and not entryCreationKeyState.ConfirmAutoHiPendingPartyMembers() then
        return false
    end
    local ready, identityUnknown = entryCreationKeyState.AutoHiContextReady(kind, generation)
    if not ready then
        sampleAttempt = sampleAttempt or 0
        if identityUnknown
           and sampleAttempt < entryCreationKeyState.AUTO_HI_PARTY_SAMPLE_MAX_RETRIES
           and C_Timer and C_Timer.After then
            -- A group identity resample must not consume or restart a chat retry.
            C_Timer.After(entryCreationKeyState.AUTO_HI_PARTY_SAMPLE_RETRY_DELAY_S, function()
                if generation ~= entryCreationKeyState.autoHiGroupGen then return end
                entryCreationKeyState.TrySendAutoHiWithRetry(kind, generation, attempt, sampleAttempt + 1)
            end)
            return false, "identity-pending"
        end
        entryCreationKeyState.ClearAutoHiAttemptState(kind)
        return false, "inactive"
    end
    local message = entryCreationKeyState.NormalizeAutoHiMessage(
        ApplicantScoutDB.autoHiMessage
    )
    if message == "" then
        entryCreationKeyState.ClearAutoHiAttemptState(kind)
        return false, "empty-message"
    end
    local ok, reason = entryCreationKeyState.SendAutoHiChatMessage(message)
    if ok then
        entryCreationKeyState.autoHiLastSendStatus = kind .. " sent"
        entryCreationKeyState.ClearAutoHiAttemptState(kind)
        return true
    end
    if kind == "new-party" then
        entryCreationKeyState.autoHiNewPartyNextSendAttempt = attempt + 1
    end
    return entryCreationKeyState.ScheduleAutoHiSendRetry(
        kind,
        generation,
        attempt,
        reason,
        sampleAttempt
    )
end

entryCreationKeyState.IsPartyForAutoHiNewMembers = function()
    -- Secret-safety: raw IsInRaid()/GetNumGroupMembers() can raise or return
    -- secret values in combat. Unknown raid state or size fails closed.
    -- Mirrors AutoHiChatChannel.
    if entryCreationKeyState.CleanUnitAPIBoolean(IsInRaid) ~= false then return false end
    local groupMemberCount = entryCreationKeyState.AutoHiGroupMemberCount()
    if groupMemberCount == nil then return false end
    return groupMemberCount > 1
end

entryCreationKeyState.CollectAutoHiPartyMemberGUIDs = function()
    local guids = {}
    local groupMemberCount = entryCreationKeyState.AutoHiGroupMemberCount()
    local isRaid = entryCreationKeyState.CleanUnitAPIBoolean(IsInRaid)
    if groupMemberCount == 0 or isRaid == true then return guids, false, false end
    -- Only a confirmed exit discards the complete party baseline.
    if groupMemberCount == nil or groupMemberCount > 5 or isRaid == nil then
        return guids, false, nil
    end
    local expectedPartyMembers = groupMemberCount - 1
    local complete = true
    local seenGUIDs = {}
    for i = 1, expectedPartyMembers do
        local guid = entryCreationKeyState.UnitGUIDForRoster("party" .. i)
        if guid == "" or seenGUIDs[guid] then
            complete = false
        else
            seenGUIDs[guid] = true
            -- Followers occupy party slots but never receive Auto Hi.
            if guid:find("^Player%-") then guids[guid] = true end
        end
    end
    return guids, complete, true
end

entryCreationKeyState.HasPendingAutoHiNewPartyMembers = function()
    for _ in pairs(entryCreationKeyState.autoHiPendingNewPartyGUIDs) do
        return true
    end
    return false
end

entryCreationKeyState.ClearAutoHiPendingNewPartyMembers = function()
    entryCreationKeyState.autoHiPendingNewPartyGUIDs = {}
    entryCreationKeyState.autoHiNewPartyGreetingScheduledGeneration = nil
end

entryCreationKeyState.ClearAutoHiAttemptState = function(kind)
    entryCreationKeyState.ClearAutoHiSendRetry(kind)
    if kind == "new-party" then
        entryCreationKeyState.ClearAutoHiPendingNewPartyMembers()
    end
end

entryCreationKeyState.ClearAutoHiPartySampleRetry = function()
    entryCreationKeyState.autoHiPartySampleRetryToken =
        entryCreationKeyState.autoHiPartySampleRetryToken + 1
    entryCreationKeyState.autoHiPartySampleRetryScheduled = false
    entryCreationKeyState.autoHiPartySamplePending = false
end

entryCreationKeyState.ScheduleAutoHiPartySampleRetry = function(attempt)
    if not entryCreationKeyState.IsAutoHiTrackingEnabled() then return false end
    entryCreationKeyState.autoHiPartySamplePending = true
    if entryCreationKeyState.autoHiPartySampleRetryScheduled then return true end
    attempt = math.floor(SafeNumber(attempt, 0))
    if attempt >= entryCreationKeyState.AUTO_HI_PARTY_SAMPLE_MAX_RETRIES then
        return false
    end
    if not (C_Timer and C_Timer.After) then return false end

    entryCreationKeyState.autoHiPartySampleRetryToken =
        entryCreationKeyState.autoHiPartySampleRetryToken + 1
    local retryToken = entryCreationKeyState.autoHiPartySampleRetryToken
    entryCreationKeyState.autoHiPartySampleRetryScheduled = true
    C_Timer.After(entryCreationKeyState.AUTO_HI_PARTY_SAMPLE_RETRY_DELAY_S, function()
        if retryToken ~= entryCreationKeyState.autoHiPartySampleRetryToken then
            return
        end
        if not entryCreationKeyState.IsAutoHiTrackingEnabled() then
            entryCreationKeyState.ClearAutoHiPartySampleRetry()
            return
        end
        entryCreationKeyState.autoHiPartySampleRetryScheduled = false
        entryCreationKeyState.ScheduleAutoHiForNewPartyMembers(attempt + 1)
    end)
    return true
end

entryCreationKeyState.ResetAutoHiPartyMembers = function()
    entryCreationKeyState.ClearAutoHiPartySampleRetry()
    entryCreationKeyState.ClearAutoHiAttemptState("new-party")
    entryCreationKeyState.autoHiKnownPartyGUIDs = {}
    entryCreationKeyState.autoHiKnownPartyMembersPrimed = false
    entryCreationKeyState.autoHiNewPartyMemberGen =
        entryCreationKeyState.autoHiNewPartyMemberGen + 1
end

entryCreationKeyState.PrimeAutoHiPartyMembers = function()
    if not entryCreationKeyState.IsAutoHiTrackingEnabled() then return false end
    local currentGUIDs, sampleComplete, isParty =
        entryCreationKeyState.CollectAutoHiPartyMemberGUIDs()
    if isParty == false then
        entryCreationKeyState.ResetAutoHiPartyMembers()
        return
    end
    if not sampleComplete then
        entryCreationKeyState.ScheduleAutoHiPartySampleRetry(0)
        return false
    end
    entryCreationKeyState.ClearAutoHiPartySampleRetry()
    entryCreationKeyState.ClearAutoHiAttemptState("new-party")
    entryCreationKeyState.autoHiKnownPartyGUIDs = currentGUIDs
    entryCreationKeyState.autoHiKnownPartyMembersPrimed = true
    entryCreationKeyState.autoHiNewPartyMemberGen =
        entryCreationKeyState.autoHiNewPartyMemberGen + 1
    return true
end

entryCreationKeyState.UpdateAutoHiPartyMembers = function(currentGUIDs)
    local previousGUIDs = entryCreationKeyState.autoHiKnownPartyGUIDs or {}
    local pendingNewGUIDs = entryCreationKeyState.autoHiPendingNewPartyGUIDs
    local changed = false
    for guid in pairs(currentGUIDs) do
        if not previousGUIDs[guid] then
            changed = true
            pendingNewGUIDs[guid] = true
        end
    end
    for guid in pairs(previousGUIDs) do
        if not currentGUIDs[guid] then
            changed = true
            pendingNewGUIDs[guid] = nil
        end
    end
    entryCreationKeyState.autoHiKnownPartyGUIDs = currentGUIDs
    if changed then
        entryCreationKeyState.ClearAutoHiSendRetry("new-party")
        entryCreationKeyState.autoHiNewPartyMemberGen =
            entryCreationKeyState.autoHiNewPartyMemberGen + 1
        entryCreationKeyState.autoHiNewPartyGreetingScheduledGeneration = nil
    end
    return changed
end

entryCreationKeyState.ConfirmAutoHiPendingPartyMembers = function()
    local guids, complete, isParty = entryCreationKeyState.CollectAutoHiPartyMemberGUIDs()
    if isParty == false then
        entryCreationKeyState.ResetAutoHiPartyMembers()
        return false
    end
    if not complete then
        entryCreationKeyState.ScheduleAutoHiPartySampleRetry(0)
        return false
    end
    entryCreationKeyState.ClearAutoHiPartySampleRetry()
    if entryCreationKeyState.UpdateAutoHiPartyMembers(guids) then
        entryCreationKeyState.ScheduleAutoHiForNewPartyMembers()
        return false
    end
    return entryCreationKeyState.HasPendingAutoHiNewPartyMembers()
end

entryCreationKeyState.SyncAutoHiInitialGroupState = function()
    if not entryCreationKeyState.IsAutoHiTrackingEnabled() then return end
    local groupMemberCount = entryCreationKeyState.AutoHiGroupMemberCount()
    -- Unknown size preserves existing state; treating it as solo/empty
    -- would corrupt the join baseline on a tainted roster read.
    if groupMemberCount == nil then return end
    local isGrouped = groupMemberCount > 1
    local isSoloGroup = groupMemberCount == 1
    if entryCreationKeyState.autoHiGroupStateKnown
       and entryCreationKeyState.autoHiWasInGroup == isGrouped
       and entryCreationKeyState.autoHiWasInSoloGroup == isSoloGroup then
        if entryCreationKeyState.autoHiKnownPartyMembersPrimed then
            entryCreationKeyState.ScheduleAutoHiForNewPartyMembers()
        else
            entryCreationKeyState.PrimeAutoHiPartyMembers()
        end
        return
    end
    entryCreationKeyState.autoHiGroupStateKnown = true
    entryCreationKeyState.autoHiWasInGroup = isGrouped
    entryCreationKeyState.autoHiWasInSoloGroup = isSoloGroup
    entryCreationKeyState.autoHiGroupGen =
        entryCreationKeyState.autoHiGroupGen + 1
    entryCreationKeyState.PrimeAutoHiPartyMembers()
end

entryCreationKeyState.ScheduleAutoHiIfGroupJoined = function()
    if not entryCreationKeyState.IsAutoHiTrackingEnabled() then return end
    local groupMemberCount = entryCreationKeyState.AutoHiGroupMemberCount()
    -- Unknown size preserves existing state and schedules nothing; the
    -- GROUP_ROSTER_UPDATE event will retry on the next clean read.
    if groupMemberCount == nil then return end
    if groupMemberCount <= 0 then
        if entryCreationKeyState.autoHiWasInGroup
           or entryCreationKeyState.autoHiWasInSoloGroup then
            entryCreationKeyState.autoHiGroupGen =
                entryCreationKeyState.autoHiGroupGen + 1
        end
        entryCreationKeyState.autoHiGroupStateKnown = true
        entryCreationKeyState.autoHiWasInGroup = false
        entryCreationKeyState.autoHiWasInSoloGroup = false
        entryCreationKeyState.ResetAutoHiPartyMembers()
        return
    end
    if groupMemberCount == 1 then
        if entryCreationKeyState.autoHiWasInGroup then
            entryCreationKeyState.autoHiGroupGen =
                entryCreationKeyState.autoHiGroupGen + 1
        end
        entryCreationKeyState.autoHiGroupStateKnown = true
        entryCreationKeyState.autoHiWasInGroup = false
        entryCreationKeyState.autoHiWasInSoloGroup = true
        entryCreationKeyState.PrimeAutoHiPartyMembers()
        return
    end
    if not entryCreationKeyState.autoHiGroupStateKnown then
        entryCreationKeyState.SyncAutoHiInitialGroupState()
        return
    end
    if entryCreationKeyState.autoHiWasInGroup then return end
    if entryCreationKeyState.autoHiWasInSoloGroup then
        entryCreationKeyState.autoHiWasInGroup = true
        entryCreationKeyState.autoHiWasInSoloGroup = false
        entryCreationKeyState.autoHiGroupGen =
            entryCreationKeyState.autoHiGroupGen + 1
        return
    end
    entryCreationKeyState.autoHiWasInGroup = true
    entryCreationKeyState.autoHiWasInSoloGroup = false
    entryCreationKeyState.autoHiGroupGen =
        entryCreationKeyState.autoHiGroupGen + 1
    entryCreationKeyState.PrimeAutoHiPartyMembers()

    -- Raids never schedule the join greeting (consistent with the newcomer
    -- path); state above still tracks so leaving the raid re-arms cleanly.
    if entryCreationKeyState.CleanUnitAPIBoolean(IsInRaid) ~= false then return end
    if not (ApplicantScoutDB and ApplicantScoutDB.enabled) then return end
    if entryCreationKeyState.NormalizeAutoHiMessage(
        ApplicantScoutDB.autoHiMessage
    ) == "" then return end
    if not (C_Timer and C_Timer.After) then return end

    local groupGen = entryCreationKeyState.autoHiGroupGen
    C_Timer.After(entryCreationKeyState.AUTO_HI_DELAY_S, function()
        if groupGen ~= entryCreationKeyState.autoHiGroupGen then return end
        if not entryCreationKeyState.IsAutoHiTrackingEnabled() then return end
        entryCreationKeyState.TrySendAutoHiWithRetry("group", groupGen, 1)
    end)
end

entryCreationKeyState.ScheduleAutoHiForNewPartyMembers = function(sampleAttempt)
    if not entryCreationKeyState.IsAutoHiTrackingEnabled() then return end
    local currentGUIDs, sampleComplete, isParty =
        entryCreationKeyState.CollectAutoHiPartyMemberGUIDs()
    if isParty == false then
        entryCreationKeyState.ResetAutoHiPartyMembers()
        return
    end
    if not sampleComplete then
        -- Preserve both the last complete baseline and any clean pending
        -- joiners. A bounded retry handles ordinary unit-token propagation;
        -- PLAYER_REGEN_ENABLED provides another recovery edge for combat
        -- secret GUIDs after the short retry budget is exhausted.
        entryCreationKeyState.ScheduleAutoHiPartySampleRetry(sampleAttempt or 0)
        return
    end
    entryCreationKeyState.ClearAutoHiPartySampleRetry()
    if not entryCreationKeyState.autoHiKnownPartyMembersPrimed then
        entryCreationKeyState.ClearAutoHiAttemptState("new-party")
        entryCreationKeyState.autoHiKnownPartyGUIDs = currentGUIDs
        entryCreationKeyState.autoHiKnownPartyMembersPrimed = true
        entryCreationKeyState.autoHiNewPartyMemberGen =
            entryCreationKeyState.autoHiNewPartyMemberGen + 1
        return
    end
    entryCreationKeyState.UpdateAutoHiPartyMembers(currentGUIDs)
    if not entryCreationKeyState.HasPendingAutoHiNewPartyMembers() then return end

    if not (ApplicantScoutDB and ApplicantScoutDB.enabled) then
        entryCreationKeyState.ClearAutoHiPendingNewPartyMembers()
        return
    end
    if not ApplicantScoutDB.autoHiGreetNewPartyMembers then
        entryCreationKeyState.ClearAutoHiPendingNewPartyMembers()
        return
    end
    if entryCreationKeyState.NormalizeAutoHiMessage(
        ApplicantScoutDB.autoHiMessage
    ) == "" then
        entryCreationKeyState.ClearAutoHiPendingNewPartyMembers()
        return
    end
    if not (C_Timer and C_Timer.After) then
        entryCreationKeyState.ClearAutoHiPendingNewPartyMembers()
        return
    end

    local groupGen = entryCreationKeyState.autoHiNewPartyMemberGen
    if entryCreationKeyState.autoHiNewPartyGreetingScheduledGeneration
       == groupGen or entryCreationKeyState.autoHiNewPartyRetryDeadline ~= nil then return end
    entryCreationKeyState.autoHiNewPartyGreetingScheduledGeneration = groupGen
    C_Timer.After(entryCreationKeyState.AUTO_HI_NEW_PARTY_MEMBER_DELAY_S, function()
        if groupGen ~= entryCreationKeyState.autoHiNewPartyMemberGen then return end
        if entryCreationKeyState.autoHiNewPartyGreetingScheduledGeneration
           ~= groupGen then return end
        entryCreationKeyState.autoHiNewPartyGreetingScheduledGeneration = nil
        if not entryCreationKeyState.IsAutoHiTrackingEnabled() then
            entryCreationKeyState.ClearAutoHiPendingNewPartyMembers()
            return
        end
        if not ApplicantScoutDB.autoHiGreetNewPartyMembers then
            entryCreationKeyState.ClearAutoHiPendingNewPartyMembers()
            return
        end
        -- A delayed resample can resume a retry for the same membership.
        local attempt = entryCreationKeyState.autoHiNewPartyNextSendAttempt or 1
        entryCreationKeyState.TrySendAutoHiWithRetry("new-party", groupGen, attempt)
    end)
end

CheckSessionTransition = function(lfgReadsAllowed)
    if lfgReadsAllowed == nil then lfgReadsAllowed = true end
    -- Deliberately no arena/pvp session gate here (GetInstanceInfo instance
    -- types "arena"/"pvp" do not suspend StartSession). Suspending the
    -- session drops transport data, not just capture: applicants applying
    -- while the group zones through PvP would be lost, and a listed group
    -- can exist while members are in arena-adjacent staging. Combat already
    -- pauses capture via gameplay suppression, so an extra data gate has no
    -- proven benefit. See tests/lua/check_arena_pvp_session_decision.lua,
    -- which locks this behavior; revisit only with live evidence that
    -- arena sessions emit harmful or useless snapshots.
    local hasRoster = _HasGroupRosterForTransport()
    local entry = nil
    local listingStateKnown = false
    local hosting = false
    local listingChanged = false
    if lfgReadsAllowed then
        entry, listingStateKnown = entryCreationKeyState.ReadActiveLFGEntry()
        if listingStateKnown then
            hosting = entry ~= nil
            local listingContext =
                entryCreationKeyState.EntryListingCacheContext(entry)
            listingChanged =
                entryCreationKeyState.ReconcileEntryCreationKeyCache(listingContext)
        else
            -- A protected, secret, or transiently unavailable LFG read is not
            -- evidence that the listing ended. Preserve the current session
            -- and cache, then let the clean poller retry on the next tick.
            pendingShotDirty = true
        end
    end
    local transportActive = hosting or hasRoster
        or (isSessionActive and (not listingStateKnown or hasRoster == nil))

    if transportActive and not isSessionActive then
        StartSession()
    elseif not transportActive and isSessionActive then
        if listingStateKnown then
            EndSession()
        end
    elseif listingChanged and isSessionActive then
        entryCreationKeyState.ResetListingTransportState()
    end
    -- Returns the active LFG entry (or nil) so the scan-tick caller can pass
    -- it straight to MaybeTriggerScreenshot — saves a second
    -- C_LFGList.GetActiveEntryInfo() call per scan.
    return entry, listingStateKnown
end

-- ───────────────────────────────────────────────────────────
-- event dispatch (raw frame; rationale at top)

-- Single transition logger: clean→dirty fires the debug print once per
-- scan cycle (avoids spam during applicant bursts where 30+ events fire <1s
-- apart). All events funnel here; behavior decisions live in ScanAndEmit /
-- CheckSessionTransition — DRY-locked.
MarkDirty = function(reason)
    local wasClean = not scanDirty
    scanDirty = true
    entryCreationKeyState.transportDirtyGeneration =
        (entryCreationKeyState.transportDirtyGeneration or 0) + 1
    if wasClean and ApplicantScoutDB and ApplicantScoutDB.debug then
        print("|cff999999[APS-debug]|r DIRTY reason=" .. tostring(reason))
    end
end

-- ───────────────────────────────────────────────────────────
-- QR frame setup
--
-- One containing frame, sized to whatever QR version we just generated
-- (adaptive). White background covers the entire frame; row-RLE pool of
-- black-rectangle textures draws the QR data.
local function _IsFinitePositionNumber(v)
    local POSITION_LIMIT = 100000
    return not IsSecretValue(v) and type(v) == "number" and v == v
           and v > -POSITION_LIMIT and v < POSITION_LIMIT
end

local function _NormalizeQRPosition(pos)
    if type(pos) ~= "table" then return 0, 0, false end
    local x, y = pos.x, pos.y
    if not (_IsFinitePositionNumber(x) and _IsFinitePositionNumber(y)) then
        return 0, 0, false
    end
    return x, y, true
end

entryCreationKeyState.GetQRParentToFrameScale = function()
    if not (qrFrame and UIParent and qrFrame.GetEffectiveScale
            and UIParent.GetEffectiveScale) then return nil end
    local parentScale, frameScale = UIParent:GetEffectiveScale(), qrFrame:GetEffectiveScale()
    if not (_IsFinitePositionNumber(parentScale) and parentScale > 0
            and _IsFinitePositionNumber(frameScale) and frameScale > 0) then
        return nil
    end
    -- SetPoint offsets and the QR frame's bounds use the QR frame's own units.
    local scale = parentScale / frameScale
    if _IsFinitePositionNumber(scale) and scale > 0 then return scale end
    return nil
end

local function _ClampQRPosition(x, y, frameSize, parentToFrameScale)
    if not parentToFrameScale then return x, y end
    frameSize = _IsFinitePositionNumber(frameSize) and frameSize or 64
    local parentW, parentH = UIParent:GetWidth(), UIParent:GetHeight()
    if _IsFinitePositionNumber(parentW) and parentW > 0 then
        x = math.min(x, math.max(0, parentW * parentToFrameScale - frameSize))
    end
    if _IsFinitePositionNumber(parentH) and parentH > 0 then
        y = math.max(y, math.min(0, frameSize - parentH * parentToFrameScale))
    end
    return math.max(0, x), math.min(0, y)
end

local function _GetQRFrameSize()
    if qrFrame then
        local w = qrFrame:GetWidth()
        if _IsFinitePositionNumber(w) and w > 0 then return w end
    end
    return qrCurrentSize > 0 and qrCurrentSize or 64
end

local function _ApplyQRFramePosition()
    if not qrFrame then return end
    local x, y = _NormalizeQRPosition(ApplicantScoutDB and ApplicantScoutDB.qrFramePosition)
    x, y = _ClampQRPosition(x, y, _GetQRFrameSize(), entryCreationKeyState.GetQRParentToFrameScale())
    qrFrame:ClearAllPoints()
    qrFrame:SetPoint("TOPLEFT", UIParent, "TOPLEFT", x, y)
end

local function _SaveQRFramePositionFromFrame()
    if not (qrFrame and ApplicantScoutDB) then return false end
    local parentToFrameScale = entryCreationKeyState.GetQRParentToFrameScale()
    if not parentToFrameScale then return false end
    local frameLeft, frameTop = qrFrame:GetLeft(), qrFrame:GetTop()
    local parentLeft, parentTop = UIParent:GetLeft(), UIParent:GetTop()
    if not (_IsFinitePositionNumber(frameLeft) and _IsFinitePositionNumber(frameTop)
            and _IsFinitePositionNumber(parentLeft) and _IsFinitePositionNumber(parentTop)) then
        return false
    end
    local x = frameLeft - parentLeft * parentToFrameScale
    local y = frameTop - parentTop * parentToFrameScale
    if not (_IsFinitePositionNumber(x) and _IsFinitePositionNumber(y)) then return false end
    x, y = _ClampQRPosition(x, y, _GetQRFrameSize(), parentToFrameScale)
    if x == 0 and y == 0 then
        ApplicantScoutDB.qrFramePosition = nil
    else
        ApplicantScoutDB.qrFramePosition = { x = x, y = y }
    end
    _ApplyQRFramePosition()
    return true
end

local function _ResetQRFramePosition()
    if ApplicantScoutDB then ApplicantScoutDB.qrFramePosition = nil end
    _ApplyQRFramePosition()
end

local function _CurrentQRPositionText()
    if not qrFrame then return "(frame missing)" end
    local x, y, valid = _NormalizeQRPosition(ApplicantScoutDB and ApplicantScoutDB.qrFramePosition)
    x, y = _ClampQRPosition(x, y, _GetQRFrameSize(), entryCreationKeyState.GetQRParentToFrameScale())
    local saved = valid and "saved" or "default"
    return string.format("%s @ (%.0f, %.0f)", saved, x, y)
end

local function _OnQRFrameDragStart(self)
    if not qrMoveMode or not IsAltKeyDown() then return end
    local ok = pcall(self.StartMoving, self)
    if ok then self.apsMoving = true end
end

local function _OnQRFrameDragStop(self)
    if not self.apsMoving then return end
    local ok = pcall(self.StopMovingOrSizing, self)
    self.apsMoving = false
    if ok and _SaveQRFramePositionFromFrame() then
        APSPrint("QR position saved: " .. _CurrentQRPositionText())
    else
        APSPrint("QR position not saved — frame anchor unavailable")
    end
end

local function CreateQRFrame()
    if qrFrameCreated then return end
    qrFrame = CreateFrame("Frame", "ApplicantScoutQRFrame", UIParent)
    qrFrame:SetIgnoreParentScale(true)
    -- DIALOG strata: above gameplay HUD but below modal popups (StaticPopup,
    -- ColorPicker, dropdowns). Avoids FULLSCREEN_DIALOG which has been
    -- empirically observed to interfere with input chain on heavy renders.
    qrFrame:SetFrameStrata("DIALOG")
    qrFrame:SetSize(64, 64)  -- placeholder; PaintQR resizes per-snapshot
    qrFrame:SetMovable(true)
    qrFrame:SetClampedToScreen(true)
    qrFrame:RegisterForDrag("LeftButton")
    qrFrame:SetScript("OnDragStart", _OnQRFrameDragStart)
    qrFrame:SetScript("OnDragStop", _OnQRFrameDragStop)
    _ApplyQRFramePosition()

    -- White background — single texture covering the whole frame, BACKGROUND
    -- layer. Black module textures (BORDER layer above) overlay it. pyzbar's
    -- QR detector relies on black-on-white contrast — this gives it the
    -- canonical look.
    local qrBackground = qrFrame:CreateTexture(nil, "BACKGROUND")
    qrBackground:SetColorTexture(1, 1, 1, 1)
    qrBackground:SetAllPoints(qrFrame)

    -- Move-mode affordance: thin gold edge + "Alt+drag" caption above the
    -- frame, stored on the frame (no chunk-local budget spent). Both start
    -- hidden; _RefreshQRVisibility toggles them so paint/capture leases never
    -- include affordance pixels in a screenshot the companion decodes.
    local moveEdges = {}
    local function addMoveEdge(anchorA, anchorB, xA, yA, xB, yB)
        local edge = qrFrame:CreateTexture(nil, "OVERLAY")
        edge:SetColorTexture(1, 0.82, 0, 1)
        edge:SetPoint(anchorA, qrFrame, anchorA, xA, yA)
        edge:SetPoint(anchorB, qrFrame, anchorB, xB, yB)
        edge:Hide()
        moveEdges[#moveEdges + 1] = edge
    end
    addMoveEdge("TOPLEFT", "TOPRIGHT", 0, 0, 0, -2)
    addMoveEdge("BOTTOMLEFT", "BOTTOMRIGHT", 0, 2, 0, 0)
    addMoveEdge("TOPLEFT", "BOTTOMLEFT", 0, 0, 2, 0)
    addMoveEdge("TOPRIGHT", "BOTTOMRIGHT", -2, 0, 0, 0)
    qrFrame.apsMoveEdges = moveEdges
    local moveCaption = qrFrame:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    moveCaption:SetPoint("BOTTOM", qrFrame, "TOP", 0, 4)
    moveCaption:SetText("")
    qrFrame.apsMoveCaption = moveCaption

    qrFrameCreated = true
    -- Hidden by default unless the persisted support override is enabled.
    -- Screenshot dispatch otherwise takes a temporary visibility lease only
    -- after a changed payload has been painted.
    if _RefreshQRMouse then _RefreshQRMouse() end
    qrFrame:Hide()
    if _RefreshQRVisibility then _RefreshQRVisibility() end
end

-- /apscout qrvisible state — forces frame to stay visible regardless of session
-- state (debug aid for visual inspection). Forward-declared at top so EndSession
-- can respect the toggle when hiding the frame.
qrAlwaysVisible = false
qrMoveMode = false

-- Keep the runtime visibility decision and SavedVariable atomic. Visibility
-- refresh is deliberately owned by the caller so disable cleanup can clear
-- qrMoveMode before deciding whether the frame should remain shown.
entryCreationKeyState.SetQRAlwaysVisible = function(flag)
    local enabled = flag == true
    qrAlwaysVisible = enabled
    if ApplicantScoutDB then ApplicantScoutDB.qrAlwaysVisible = enabled end
    return enabled
end

-- ───────────────────────────────────────────────────────────
-- QR auto-fade on Blizzard interaction frames
--
-- WHY: dense applicant snapshots can produce a QR wide enough to obscure
-- Blizzard panels (vendor, gossip, quest text, mail, bank, taxi, etc.).
-- A newly opened panel gets a short grace before QR capture so it can settle
-- without an immediate overlay. The grace is deliberately bounded: a vendor,
-- map, or character panel may remain open while the user continues monitoring
-- applicants in the companion. _RefreshQRVisibility re-arms suppressShotsUntil on each
-- hidden→shown transition so the next Screenshot() doesn't capture an
-- unpainted post-Hide frame.
--
-- WHY hybrid event + polling: vendor-class frames have dedicated
-- events (MERCHANT_SHOW etc) that fire even when third-party addons replace
-- the Blizzard frame entirely (BetterMerchant, custom gossip overlays).
-- Info panels (CharacterFrame, WorldMapFrame, EncounterJournalFrame, etc.)
-- have no dedicated events, so the scan ticker samples their shown state.
-- Avoid hooking their OnShow/OnHide stacks; some Blizzard panels read secret
-- fields while showing/sorting, and addon callbacks there can make unrelated
-- protected comparisons inherit ApplicantScout taint.
--
-- WHY ADDON_LOADED-driven re-scan: many info panels live in load-on-demand
-- addons (Blizzard_AchievementUI, Blizzard_EncounterJournal, etc.) and don't
-- exist at PLAYER_LOGIN. Re-scan on every ADDON_LOADED catches them as their
-- addons load. _trackedInfoPanels keeps scans idempotent.

-- Each value is { slot kind, desired active state }. Keeping both fields in
-- one map prevents registration and state transitions from drifting apart.
local INTERACTION_EVENTS = {
    MERCHANT_SHOW          = { "vendor", true },
    MERCHANT_CLOSED        = { "vendor", false },
    GOSSIP_SHOW            = { "gossip", true },
    GOSSIP_CLOSED          = { "gossip", false },
    QUEST_DETAIL           = { "quest", true },
    QUEST_GREETING         = { "quest", true },
    QUEST_PROGRESS         = { "quest", true },
    QUEST_COMPLETE         = { "quest", true },
    QUEST_FINISHED         = { "quest", false },
    MAIL_SHOW              = { "mail", true },
    MAIL_CLOSED            = { "mail", false },
    BANKFRAME_OPENED       = { "bank", true },
    BANKFRAME_CLOSED       = { "bank", false },
    GUILDBANKFRAME_OPENED  = { "guildbank", true },
    GUILDBANKFRAME_CLOSED  = { "guildbank", false },
    -- VOID_STORAGE_* removed in Midnight 12.x — `Frame:RegisterEvent` warns
    -- "Attempt to register unknown event" 3x. Void storage UI no longer fires
    -- those events; the frame uses different mechanics. No replacement event
    -- is needed (companion's QR fade-on-interaction list isn't user-facing).
    TAXIMAP_OPENED         = { "taxi", true },
    TAXIMAP_CLOSED         = { "taxi", false },
    BARBER_SHOP_OPEN       = { "barber", true },
    BARBER_SHOP_CLOSE      = { "barber", false },
    TRADE_SHOW             = { "trade", true },
    TRADE_CLOSED           = { "trade", false },
    AUCTION_HOUSE_SHOW     = { "auctionhouse", true },
    AUCTION_HOUSE_CLOSED   = { "auctionhouse", false },
    TRADE_SKILL_SHOW       = { "professions", true },
    TRADE_SKILL_CLOSE      = { "professions", false },
}

-- Frames without dedicated events. Track them when the frame becomes available;
-- _TryHookInfoPanels re-runs on ADDON_LOADED/ticker to catch LoD panels.
local INFO_PANEL_FRAMES = {
    "WorldMapFrame", "EncounterJournalFrame", "SpellBookFrame",
    "PlayerSpellsFrame", "CharacterFrame", "CollectionsJournal",
    "AchievementFrame", "CommunitiesFrame", "FriendsFrame",
    "ProfessionsFrame", "FlightMapFrame", "SettingsPanel",
}

local _interactionSlots = {}  -- kind → bool (only set when active; nil = inactive)
local _trackedInfoPanels = {} -- frame name → true once available for polling

-- Current Retail exposes one authoritative interaction manager for NPC-backed
-- panels. Keep its enum mapping on the existing state table (rather than adding
-- more file-scope locals in this Lua 5.1-sized file) and use it to repair both
-- missed close events and missed show events during the normal poll.
entryCreationKeyState.RefreshInteractionTypeMappings = function()
    local playerInteractionType = _G.Enum and _G.Enum.PlayerInteractionType
    if type(playerInteractionType) ~= "table" then return false end

    local typeKinds = {}
    local kindTypes = {}
    local function Add(kind, enumName)
        local interactionType = playerInteractionType[enumName]
        if type(interactionType) ~= "number" or IsSecretValue(interactionType) then
            return
        end
        typeKinds[interactionType] = kind
        local types = kindTypes[kind]
        if not types then
            types = {}
            kindTypes[kind] = types
        end
        types[#types + 1] = interactionType
    end

    Add("vendor", "Merchant")
    Add("vendor", "Vendor")
    Add("gossip", "Gossip")
    Add("quest", "QuestGiver")
    Add("mail", "MailInfo")
    Add("bank", "Banker")
    Add("bank", "CharacterBanker")
    Add("bank", "AccountBanker")
    Add("guildbank", "GuildBanker")
    Add("taxi", "TaxiNode")
    Add("barber", "BarbersChoice")
    Add("trade", "TradePartner")
    Add("auctionhouse", "Auctioneer")
    Add("professions", "Professions")
    Add("professions", "ProfessionsCraftingOrder")
    Add("professions", "ProfessionsCustomerOrder")
    Add("professions", "ProfessionsCustomerOrders")

    entryCreationKeyState.interactionTypeKinds = typeKinds
    entryCreationKeyState.interactionKindTypes = kindTypes
    return true
end

-- A loading-screen/world transition cannot preserve an event-owned merchant,
-- bank, trade, auction, taxi, or quest interaction. If Blizzard omits a paired
-- *_CLOSED event during that transition, retaining the slot would suppress
-- every later non-force transport until /reload. Polled info panels are not
-- cleared; the recompute below still observes their actual IsVisible state.
entryCreationKeyState.ResetInteractionSlotsForWorldTransition = function()
    for kind in pairs(_interactionSlots) do
        _interactionSlots[kind] = nil
    end
    _RecomputeInteractionSuppression()
end

-- Single visibility decision. Three axes:
--   qrForceVisibleForShot       — auto: changed snapshot is being captured
--   qrAlwaysVisible             — manual: /apscout qrvisible debug override
--   qrMoveMode                  — manual: /apscout qrmove drag/debug mode
-- Debug override/move mode wins over normal idle/interaction-hidden state (user
-- explicitly said "show me"). Gameplay suppression remains a hard safety gate;
-- combat and active run/encounter state hide every QR mode, including debug.
_RefreshQRMouse = function()
    if not qrFrame then return end
    if not qrMoveMode then _OnQRFrameDragStop(qrFrame) end
    qrFrame:EnableMouse(qrMoveMode and true or false)
end

_RefreshQRVisibility = function()
    if not qrFrame then return end
    local wasShown = qrFrame:IsShown()
    local shouldShow = not entryCreationKeyState.qrGameplaySuppressed
                       and (qrAlwaysVisible
                            or qrMoveMode
                            or qrForceVisibleForShot)
    if shouldShow and not wasShown then
        qrFrame:SetAlpha(1)
        qrFrame:Show()
        -- WHY QR_RENDER_SETTLE_S grace on every hidden→shown transition (not just session
        -- start): the GPU framebuffer needs paint time after Show, same race
        -- as session-start. Without this, a vendor-close → fast Screenshot
        -- captures the post-Hide unpainted frame → companion logs "no APS1".
        -- Reuses the existing suppression mechanism — no parallel state.
        suppressShotsUntil = GetTime() + QR_RENDER_SETTLE_S
        pendingShotDirty = true  -- scan-tick drain retries post-grace
    elseif not shouldShow and wasShown then
        _OnQRFrameDragStop(qrFrame)
        qrFrame:Hide()
    end
    -- Move-mode affordance ("Alt+drag" caption + gold edge). Visible only for
    -- manual positioning: hidden while a paint/capture job owns the frame so
    -- affordance pixels can never land in a decoded screenshot.
    local showMoveHint = qrMoveMode
        and not entryCreationKeyState.qrPaintInProgress
        and not entryCreationKeyState.qrCaptureInProgress
    local moveCaption = qrFrame.apsMoveCaption
    if moveCaption then
        moveCaption:SetText(showMoveHint and "Alt+drag to move" or "")
    end
    local moveEdges = qrFrame.apsMoveEdges
    if moveEdges then
        for i = 1, #moveEdges do
            if showMoveHint then moveEdges[i]:Show() else moveEdges[i]:Hide() end
        end
    end
end

entryCreationKeyState.SuspendQRTransportForGameplay = function()
    local wasForce = entryCreationKeyState.qrTransportJobForce == true
    local wasTerminalClear =
        entryCreationKeyState.qrTransportJobTerminalClear == true

    if wasForce then
        entryCreationKeyState.QueuePendingForcedScreenshot(
            wasTerminalClear,
            entryCreationKeyState.qrTransportJobLFGReadsAllowed
        )
    elseif isSessionActive then
        pendingShotDirty = true
    end

    -- A multipart snapshot belongs to the state before suppression began. A
    -- later resume always rebuilds the newest complete logical snapshot.
    entryCreationKeyState.ClearQROverflowTransport("gameplay-suppressed")
    if wasTerminalClear then
        -- A gameplay-obscured physical result is no more trustworthy than a
        -- pre-capture cancellation. Refund exactly once per job so the resumed
        -- terminal clear still gets both bounded safe deliveries.
        entryCreationKeyState.RefundTerminalClearDispatchForCurrentJob()
    end
    if entryCreationKeyState.screenshotAwaitingResult then
        -- SCREENSHOT_* has no request identity. Consume this physical result,
        -- but prevent it from committing delivery state after gameplay began.
        entryCreationKeyState.screenshotAwaitingSuperseded = true
    elseif entryCreationKeyState.qrPaintInProgress
       or entryCreationKeyState.qrCaptureInProgress then
        entryCreationKeyState.qrPaintJobGen =
            (entryCreationKeyState.qrPaintJobGen or 0) + 1
        entryCreationKeyState.ClearQRTransportJob()
    end

    qrForceVisibleShotGen = (qrForceVisibleShotGen or 0) + 1
    qrForceVisibleForShot = false
    if qrFrame then qrFrame:SetFrameStrata("DIALOG") end
    _RefreshQRVisibility()
end

entryCreationKeyState.SetChallengeDormantOptionalEventsRegistered = function(registered)
    local eventFrame = entryCreationKeyState.eventFrame
    registered = registered == true
    if not eventFrame
       or entryCreationKeyState.challengeDormantOptionalEventsRegistered
           == registered then
        return false
    end

    local method = registered and eventFrame.RegisterEvent or eventFrame.UnregisterEvent
    if type(method) ~= "function" then return false end
    for _, event in ipairs(entryCreationKeyState.challengeDormantOptionalEvents) do
        method(eventFrame, event)
    end
    for event in pairs(INTERACTION_EVENTS) do
        method(eventFrame, event)
    end
    entryCreationKeyState.challengeDormantOptionalEventsRegistered = registered
    return true
end

entryCreationKeyState.CancelChallengeDormancyResumeCheck = function()
    entryCreationKeyState.challengeResumeCheckToken =
        entryCreationKeyState.challengeResumeCheckToken + 1
end

entryCreationKeyState.EnterChallengeDormancy = function()
    if entryCreationKeyState.challengeDormant then
        if type(entryCreationKeyState.StopScanTicker) == "function" then
            entryCreationKeyState.StopScanTicker()
        end
        return false
    end

    entryCreationKeyState.challengeDormant = true
    entryCreationKeyState.CancelChallengeDormancyResumeCheck()
    -- We intentionally stop observing roster/spec events below. Reconcile the
    -- current party once on exit instead of spending work on intermediate state.
    entryCreationKeyState.challengeDormantRosterDirty = true
    if type(entryCreationKeyState.StopScanTicker) == "function" then
        entryCreationKeyState.StopScanTicker()
    end
    entryCreationKeyState.SetChallengeDormantOptionalEventsRegistered(false)
    local settingsWatcher = entryCreationKeyState.settingsFrameAttachWatcher
    if settingsWatcher then
        settingsWatcher:UnregisterAllEvents()
        settingsWatcher:SetScript("OnEvent", nil)
        entryCreationKeyState.settingsFrameAttachWatcher = nil
    end

    -- Every delayed helper owns a generation/token. Clearing the runtime state
    -- makes already-scheduled C_Timer.After callbacks cheap no-ops in the key.
    entryCreationKeyState.ClearAutoHiRuntimeState()
    entryCreationKeyState.ClearRosterInspectBatchState()
    entryCreationKeyState.ClearRosterLoadRetryState()
    entryCreationKeyState.ClearRosterCompositionChanged()
    entryCreationKeyState.AdvanceGroupTransportGeneration()
    entryCreationKeyState.ClearLeaderKeystone()
    entryCreationKeyState.lfgEntryCreationKeyCapturePending = false
    entryCreationKeyState.lfgDefaultPlaystylePending = false
    return true
end

entryCreationKeyState.ExitChallengeDormancy = function()
    if not entryCreationKeyState.challengeDormant then return false end

    entryCreationKeyState.challengeDormant = false
    entryCreationKeyState.CancelChallengeDormancyResumeCheck()
    entryCreationKeyState.SetChallengeDormantOptionalEventsRegistered(true)
    CreateQRFrame()
    entryCreationKeyState.RefreshInteractionTypeMappings()
    entryCreationKeyState.ResetInteractionSlotsForWorldTransition()
    entryCreationKeyState.SyncAutoHiInitialGroupState()
    if entryCreationKeyState.challengeDormantRosterDirty then
        -- Spec/gear changes may have happened while their events were paused,
        -- even when the same GUIDs are still present in the party.
        entryCreationKeyState.ResetRosterInspectDataCache()
        entryCreationKeyState.ClearRosterInspectFailureState()
        entryCreationKeyState.ReconcileRosterInspectMembership()
        entryCreationKeyState.MarkRosterCompositionChanged()
    end
    entryCreationKeyState.challengeDormantRosterDirty = false
    entryCreationKeyState.RequestLeaderKeystone(true)
    _SetupPVEFrameMovement()
    _SetupLFGEntryCreationHooks()
    _TryHookInfoPanels()
    MarkDirty("challenge-resume")
    if type(entryCreationKeyState.StartScanTicker) == "function" then
        entryCreationKeyState.StartScanTicker()
    end
    return true
end

entryCreationKeyState.ScheduleChallengeDormancyResumeCheck = function()
    entryCreationKeyState.CancelChallengeDormancyResumeCheck()
    if not entryCreationKeyState.challengeDormant
       or entryCreationKeyState.qrGameplayChallengeEventActive
       or not (C_Timer and C_Timer.After) then
        return false
    end

    -- The end/reset event can precede the current-state API flip. The scanner
    -- is stopped, so give only that terminal edge a bounded recovery window.
    local token = entryCreationKeyState.challengeResumeCheckToken
    local attempt = 0
    local function ScheduleNext()
        attempt = attempt + 1
        local delay = entryCreationKeyState.CHALLENGE_RESUME_CHECK_DELAYS_S[attempt]
        if not delay then return end
        C_Timer.After(delay, function()
            if token ~= entryCreationKeyState.challengeResumeCheckToken
               or not entryCreationKeyState.challengeDormant
               or entryCreationKeyState.qrGameplayChallengeEventActive then
                return
            end
            entryCreationKeyState.RefreshQRGameplaySuppression()
            if entryCreationKeyState.challengeDormant then ScheduleNext() end
        end)
    end
    ScheduleNext()
    return true
end

entryCreationKeyState.ResolveGameplayActivityState = function(
    eventActive,
    api,
    apiConfirmedActive,
    worldTransition
)
    local current = entryCreationKeyState.CleanUnitAPIBoolean(api)
    if worldTransition then
        -- World arrival ends the old start-edge grace, not the activity itself.
        -- Carry trusted event/API evidence through an unreadable world load;
        -- a clean current false may release it even if the end event was missed.
        apiConfirmedActive = apiConfirmedActive == true or eventActive == true
        eventActive = false
    end
    if eventActive then
        if current == true then
            return true, true, false
        end
        if current == false and apiConfirmedActive then
            -- The API was observed active after this start edge and is now
            -- cleanly inactive. Reconcile a missed completion/end event once.
            return false, false, true
        end
        -- A positive gameplay event is authoritative until either its matching
        -- end event arrives or the current-state API first confirms active and
        -- later confirms inactive. This prevents a one-frame clean-false API lag
        -- from exposing/capturing QR work immediately after the start event.
        return true, apiConfirmedActive == true, false
    end
    if current ~= nil then
        -- Current-state APIs recover missed start events and `/reload`.
        return current, current == true, false
    end
    -- Once an activity is confirmed, a later secret/error result is not
    -- evidence that it ended. Keep the trusted activity
    -- latch until either a matching end event clears it or the API returns a
    -- clean false. Otherwise one transient protected poll can expose and
    -- capture QR work in the middle of combat, a key, or a raid boss.
    return apiConfirmedActive == true, apiConfirmedActive == true, false
end

entryCreationKeyState.RefreshQRGameplaySuppression = function(worldTransition)
    local combatActive, combatAPIConfirmed, combatReconciledEnd =
        entryCreationKeyState.ResolveGameplayActivityState(
        entryCreationKeyState.qrGameplayCombatEventActive,
        InCombatLockdown,
        entryCreationKeyState.qrGameplayCombatAPIConfirmedActive,
        worldTransition
    )
    entryCreationKeyState.qrGameplayCombatAPIConfirmedActive = combatAPIConfirmed
    if combatReconciledEnd or worldTransition then
        entryCreationKeyState.qrGameplayCombatEventActive = false
    end

    local challengeAPI = _G.C_ChallengeMode
    local challengeActive, challengeAPIConfirmed, challengeReconciledEnd =
        entryCreationKeyState.ResolveGameplayActivityState(
        entryCreationKeyState.qrGameplayChallengeEventActive,
        challengeAPI and challengeAPI.IsChallengeModeActive,
        entryCreationKeyState.qrGameplayChallengeAPIConfirmedActive,
        worldTransition
    )
    entryCreationKeyState.qrGameplayChallengeAPIConfirmedActive =
        challengeAPIConfirmed
    if challengeReconciledEnd or worldTransition then
        entryCreationKeyState.qrGameplayChallengeEventActive = false
    end

    local encounterAPI = _G.C_InstanceEncounter
    local encounterActive, encounterAPIConfirmed, encounterReconciledEnd =
        entryCreationKeyState.ResolveGameplayActivityState(
        entryCreationKeyState.qrGameplayEncounterEventActive,
        encounterAPI and encounterAPI.IsEncounterInProgress,
        entryCreationKeyState.qrGameplayEncounterAPIConfirmedActive,
        worldTransition
    )
    entryCreationKeyState.qrGameplayEncounterAPIConfirmedActive =
        encounterAPIConfirmed
    if encounterReconciledEnd or worldTransition then
        entryCreationKeyState.qrGameplayEncounterEventActive = false
    end

    local loadingActive = entryCreationKeyState.qrGameplayLoadingActive == true
    local suppressed = loadingActive or combatActive or challengeActive or encounterActive
    local reason = "none"
    if loadingActive then
        reason = "loading-screen"
    elseif challengeActive then
        reason = "mythic-plus"
    elseif encounterActive then
        reason = "raid-encounter"
    elseif combatActive then
        reason = "combat"
    end

    local changed = suppressed ~= entryCreationKeyState.qrGameplaySuppressed
    entryCreationKeyState.qrGameplayCombatActive = combatActive
    entryCreationKeyState.qrGameplayChallengeActive = challengeActive
    entryCreationKeyState.qrGameplayEncounterActive = encounterActive
    entryCreationKeyState.qrGameplaySuppressionReason = reason
    entryCreationKeyState.qrGameplaySuppressed = suppressed

    if suppressed then
        if changed
           or entryCreationKeyState.qrPaintInProgress
           or entryCreationKeyState.qrCaptureInProgress
           or qrForceVisibleForShot then
            entryCreationKeyState.SuspendQRTransportForGameplay()
        end
    elseif changed then
        pendingShotDirty = isSessionActive or pendingShotDirty
        MarkDirty("gameplay-resume")
        _RefreshQRVisibility()
    end
    if challengeActive then
        entryCreationKeyState.EnterChallengeDormancy()
    elseif entryCreationKeyState.challengeDormant then
        entryCreationKeyState.ExitChallengeDormancy()
    end
    if entryCreationKeyState.RefreshCompanionSetupForGameplay then
        entryCreationKeyState.RefreshCompanionSetupForGameplay()
    end
    if entryCreationKeyState.RefreshSelfTestWindowForGameplay then
        entryCreationKeyState.RefreshSelfTestWindowForGameplay()
    end
    return suppressed
end

entryCreationKeyState.SetQRLoadingScreenActive = function(active)
    entryCreationKeyState.qrGameplayLoadingResumeGen =
        (entryCreationKeyState.qrGameplayLoadingResumeGen or 0) + 1
    local resumeGen = entryCreationKeyState.qrGameplayLoadingResumeGen
    if active then
        entryCreationKeyState.qrGameplayLoadingActive = true
        entryCreationKeyState.RefreshQRGameplaySuppression()
        return
    end

    -- The overlay disappears just after LOADING_SCREEN_DISABLED. Keep a short
    -- render grace so the first capture cannot preserve the final loading frame.
    C_Timer.After(entryCreationKeyState.QR_LOADING_RESUME_DELAY_S, function()
        if resumeGen ~= entryCreationKeyState.qrGameplayLoadingResumeGen then
            return
        end
        entryCreationKeyState.qrGameplayLoadingActive = false
        entryCreationKeyState.RefreshQRGameplaySuppression()
        -- The new world's challenge API can settle after the loading overlay.
        -- Dormancy has stopped the scanner, so this edge owns bounded recovery.
        entryCreationKeyState.ScheduleChallengeDormancyResumeCheck()
    end)
end

-- A detected interaction delays ordinary QR work only briefly. This preserves
-- the panel-open race protection without turning a long-lived vendor/map frame
-- into a permanent transport latch.
entryCreationKeyState.ShouldDeferQRForInteraction = function(now)
    if not _qrSuppressedByInteraction then return false end
    now = now or GetTime()
    local startedAt = entryCreationKeyState.qrInteractionSuppressionStartedAt
    if startedAt == nil then
        startedAt = now
        entryCreationKeyState.qrInteractionSuppressionStartedAt = startedAt
    end
    return now - startedAt < entryCreationKeyState.QR_INTERACTION_MAX_DEFER_S
end

-- Aggregator: walks events table + tracked info panels to determine if any
-- interaction frame is currently open. Calls _RefreshQRVisibility only when
-- the suppression boolean actually flips — avoids redundant Show/Hide calls
-- on every event burst.
_RecomputeInteractionSuppression = function(skipManagerReconcile)
    local managerStates = nil
    local interactionManager = _G.C_PlayerInteractionManager
    local isInteracting = interactionManager
        and interactionManager.IsInteractingWithNpcOfType
    if not skipManagerReconcile and type(isInteracting) == "function" then
        if type(entryCreationKeyState.interactionTypeKinds) ~= "table" then
            entryCreationKeyState.RefreshInteractionTypeMappings()
        end
        managerStates = {}
        for interactionType in pairs(entryCreationKeyState.interactionTypeKinds or {}) do
            local active = entryCreationKeyState.CleanUnitAPIBoolean(
                isInteracting,
                interactionType
            )
            managerStates[interactionType] = active
            if active == true then
                _interactionSlots[interactionType] = true
            elseif active == false then
                _interactionSlots[interactionType] = nil
            end
        end

        -- Legacy events remain useful for third-party replacement panels, but
        -- a missing *_CLOSED must not become a permanent latch. Clear a legacy
        -- kind only when every mapped manager query returned a clean false.
        for kind in pairs(entryCreationKeyState.interactionKindTypes or {}) do
            if _interactionSlots[kind] then
                local mappedTypes = entryCreationKeyState.interactionKindTypes
                    and entryCreationKeyState.interactionKindTypes[kind]
                local allKnownInactive = mappedTypes and #mappedTypes > 0
                for _, interactionType in ipairs(mappedTypes or {}) do
                    if managerStates[interactionType] ~= false then
                        allKnownInactive = false
                        break
                    end
                end
                if allKnownInactive then
                    _interactionSlots[kind] = nil
                end
            end
        end
    end

    local anyActive = false
    for _, active in pairs(_interactionSlots) do
        if active then anyActive = true; break end
    end
    if not anyActive then
        for name in pairs(_trackedInfoPanels) do
            local frame = _G[name]
            if frame
               and entryCreationKeyState.CleanUnitAPIBoolean(frame.IsVisible, frame) == true then
                anyActive = true; break
            end
        end
    end
    local wasActive = _qrSuppressedByInteraction == true
    if anyActive ~= wasActive then
        _qrSuppressedByInteraction = anyActive
        entryCreationKeyState.qrInteractionSuppressionStartedAt =
            anyActive and GetTime() or nil
        _RefreshQRVisibility()
        if wasActive and not anyActive and isSessionActive then
            local awaitingPanelOpenCapture =
                entryCreationKeyState.screenshotAwaitingResult
                and entryCreationKeyState.qrTransportJobInteractionActiveAtCapture
                and entryCreationKeyState.qrTransportJobForce ~= true
                and entryCreationKeyState.qrTransportJobTerminalClear ~= true
            local hasUntrustedCapture = awaitingPanelOpenCapture
                or entryCreationKeyState.qrInteractionCaptureUntrusted == true
            local taintedOverflowGeneration =
                entryCreationKeyState.qrInteractionOverflowTaintedGeneration
            if awaitingPanelOpenCapture
               and entryCreationKeyState.qrTransportJobOverflowGeneration then
                taintedOverflowGeneration =
                    entryCreationKeyState.qrTransportJobOverflowGeneration
            end
            local overflowState = entryCreationKeyState.qrOverflowState
            local overflowGeneration =
                overflowState and overflowState.generation or nil
            local restartOverflow = overflowGeneration ~= nil
                and taintedOverflowGeneration == overflowGeneration
            local activeJobBelongsToOverflow = restartOverflow
                and entryCreationKeyState.qrTransportJobOverflowGeneration
                    == overflowGeneration
            entryCreationKeyState.qrInteractionCaptureUntrusted = false
            entryCreationKeyState.qrInteractionOverflowTaintedGeneration = nil
            if hasUntrustedCapture then
                -- Captures attempted after the bounded grace can still be obscured
                -- by same-strata Blizzard tooltips. Resend the unchanged latest
                -- snapshot once the panel closes instead of trusting those pixels.
                if awaitingPanelOpenCapture then
                    -- SCREENSHOT_* has no request identity. A late success from the
                    -- panel-open framebuffer must not consume the one safe resend.
                    entryCreationKeyState.screenshotAwaitingSuperseded = true
                end
                if restartOverflow then
                    -- A fragmented generation is useful only when the companion
                    -- can assemble every fragment. Restart from fragment zero;
                    -- suffix-only clean captures after panel close are insufficient.
                    entryCreationKeyState.ClearQROverflowTransport(
                        "interaction-close"
                    )
                    if activeJobBelongsToOverflow
                       and not entryCreationKeyState.screenshotAwaitingResult then
                        entryCreationKeyState.qrPaintJobGen =
                            (entryCreationKeyState.qrPaintJobGen or 0) + 1
                        entryCreationKeyState.ClearQRTransportJob()
                        qrForceVisibleShotGen = (qrForceVisibleShotGen or 0) + 1
                        qrForceVisibleForShot = false
                        if qrFrame then qrFrame:SetFrameStrata("DIALOG") end
                        _RefreshQRVisibility()
                    end
                elseif lastSnapshotHash ~= nil
                   and entryCreationKeyState.lastDeliverySnapshotHash
                       == lastSnapshotHash then
                    entryCreationKeyState.lastDeliverySnapshotSendCount =
                        math.min(
                            entryCreationKeyState.lastDeliverySnapshotSendCount or 0,
                            entryCreationKeyState.NONTERMINAL_SNAPSHOT_MIN_SENDS - 1
                        )
                end
                pendingShotDirty = true
                MarkDirty("interaction-resume")
            end
        end
    end
end

-- Event-driven slot updater. Idempotent: repeated set-true for the same kind
-- writes the same slot. desired=nil events filtered upstream by EVENT_HANDLERS
-- registration (only events present in INTERACTION_EVENTS are bound).
_OnInteractionEvent = function(event)
    if entryCreationKeyState.challengeDormant then return end
    local config = INTERACTION_EVENTS[event]
    if not config then return end
    local kind, desired = config[1], config[2]
    -- Sparse storage: false → nil to keep the table minimal; aggregator's
    -- pairs() loop only walks active slots.
    _interactionSlots[kind] = desired or nil
    -- The legacy SHOW event can precede the manager's state flip in the same
    -- frame. Trust this event immediately; the next poll performs repair.
    _RecomputeInteractionSuppression(desired == true)
end

entryCreationKeyState.OnPlayerInteractionManagerEvent = function(event, interactionType)
    if entryCreationKeyState.challengeDormant then return end
    if type(interactionType) ~= "number" or IsSecretValue(interactionType) then return end
    if event == "PLAYER_INTERACTION_MANAGER_FRAME_SHOW" then
        _interactionSlots[interactionType] = true
    elseif event == "PLAYER_INTERACTION_MANAGER_FRAME_HIDE" then
        _interactionSlots[interactionType] = nil
    else
        return
    end
    _RecomputeInteractionSuppression(event == "PLAYER_INTERACTION_MANAGER_FRAME_SHOW")
end

-- Lazy tracker. Called at PLAYER_LOGIN, ADDON_LOADED, and the scan ticker.
-- Idempotent via _trackedInfoPanels — once a frame is seen, later calls skip it.
-- Frames not yet existing (LoD that hasn't loaded) are silently skipped;
-- next ADDON_LOADED/ticker pass triggers another scan.
_TryHookInfoPanels = function()
    local newlyTrackedVisible = false
    for _, name in ipairs(INFO_PANEL_FRAMES) do
        if not _trackedInfoPanels[name] then
            local frame = _G[name]
            if frame and type(frame.IsVisible) == "function" then
                _trackedInfoPanels[name] = true
                if entryCreationKeyState.CleanUnitAPIBoolean(frame.IsVisible, frame) == true then
                    newlyTrackedVisible = true
                end
            end
        end
    end
    if newlyTrackedVisible then
        _RecomputeInteractionSuppression()
    end
end

-- ───────────────────────────────────────────────────────────
-- PVEFrame movement (window drag, current UI session only)
--
-- Drag surfaces move only PVEFrame. Independent root panels docked to it
-- keep their screen positions; its child controls and companion tooltips follow.
-- Protected movement may fail during combat transitions, so interrupted stops
-- and position repairs are retried outside combat without hooking Show/Hide.
--
-- Drag registration uses the client's movement threshold, so ordinary clicks
-- keep their handlers. Text selection, sliders and existing native drag
-- controls keep ownership of their gestures.
--
-- WHY pcall on initial SetMovable: future Blizzard policy change could
-- protect this method on PVEFrame. Pcall fails soft → user falls back to
-- BlizzMove. No addon-load crash.
--
-- WHY BlizzMove cohabitation: if user has BlizzMove installed, defer
-- entirely (early return). Avoids two competing drag handlers fighting over
-- the same frame.
--
-- WARNING: do not hook PVEFrame OnShow. GroupFinder reads secret applicant
-- fields while its panels Show()/sort; addon code on that stack can make
-- Blizzard's own comparisons fault as tainted. Position restore is polled from
-- ApplicantScout's ticker after Blizzard layout has finished instead.
local PVE_VALID_POINTS = {
    CENTER = true,
    TOP = true,
    BOTTOM = true,
    LEFT = true,
    RIGHT = true,
    TOPLEFT = true,
    TOPRIGHT = true,
    BOTTOMLEFT = true,
    BOTTOMRIGHT = true,
}

local function _NormalizePVEFramePosition(pos)
    if type(pos) ~= "table" then return nil, nil, 0, 0, false end
    local point, x, y = pos.point, pos.x, pos.y
    if type(point) ~= "string" or not PVE_VALID_POINTS[point] then
        return nil, nil, 0, 0, false
    end
    local relativePoint = pos.relativePoint
    if relativePoint == nil then relativePoint = point end
    if type(relativePoint) ~= "string"
       or not PVE_VALID_POINTS[relativePoint] then
        return nil, nil, 0, 0, false
    end
    if not (_IsFinitePositionNumber(x) and _IsFinitePositionNumber(y)) then
        return nil, nil, 0, 0, false
    end
    return point, relativePoint, x, y, true
end

local function _ClearInvalidPVEFramePosition()
    entryCreationKeyState.pveFramePosition = nil
end

local function _SavePVEFramePositionFromFrame(frame)
    if not frame then return end
    -- WARNING: GetPoint() returns nil if no anchor set. Invalid parts should
    -- not clobber a prior valid position or poison the next restore/status.
    local point, relativeTo, relativePoint, x, y = frame:GetPoint()
    if IsSecretValue(point) or IsSecretValue(relativeTo)
       or IsSecretValue(relativePoint) or IsSecretValue(x)
       or IsSecretValue(y) then return end
    if relativeTo and relativeTo ~= UIParent and relativeTo ~= "UIParent" then
        return
    end
    local savedPoint, savedRelativePoint, savedX, savedY, ok =
        _NormalizePVEFramePosition({
            point = point, relativePoint = relativePoint, x = x, y = y,
        })
    if not ok then return end
    entryCreationKeyState.pveFramePosition = {
        point = savedPoint,
        relativePoint = savedRelativePoint,
        x = savedX,
        y = savedY,
    }
end

-- A skin can anchor an otherwise independent UIPanel to the Finder, sometimes
-- through a companion tooltip. Moving only PVEFrame then drags that panel too.
-- Walk anchors as well as parents, but never detach the Finder's own children.
entryCreationKeyState.PVEPanelDependsOn = function(frame, parentsOnly, seen, depth)
    if IsSecretValue(frame) then return false end
    if type(frame) == "string" then frame = _G[frame] end
    if not frame or frame == UIParent then return false end
    if frame == PVEFrame then return true end
    if depth >= 8 or seen[frame] then return false end
    seen[frame] = true
    if frame.IsForbidden and frame:IsForbidden() then return false end
    if frame.GetParent and entryCreationKeyState.PVEPanelDependsOn(
        frame:GetParent(), parentsOnly, seen, depth + 1
    ) then return true end
    if parentsOnly or not frame.GetPoint then return false end
    local count = frame.GetNumPoints and frame:GetNumPoints() or 1
    if IsSecretValue(count) or not _IsFinitePositionNumber(count)
       or count < 0 or count > 8 then return false end
    for i = 1, count do
        local _, relativeTo = frame:GetPoint(i)
        if entryCreationKeyState.PVEPanelDependsOn(
            relativeTo, false, seen, depth + 1
        ) then return true end
    end
    return false
end

entryCreationKeyState.ReadPVEPanelScreenPosition = function(frame)
    local left, top, scale = frame:GetLeft(), frame:GetTop(), frame:GetEffectiveScale()
    if IsSecretValue(left) or IsSecretValue(top) or IsSecretValue(scale)
       or not _IsFinitePositionNumber(left) or not _IsFinitePositionNumber(top)
       or not _IsFinitePositionNumber(scale) or scale <= 0 then return end
    return left * scale, top * scale, scale
end

entryCreationKeyState.CapturePVEDockedPanels = function(panels)
    panels = panels or {}
    if InCombatLockdown() then return panels end
    local knownPanels = entryCreationKeyState.pveIndependentPanels or {}
    entryCreationKeyState.pveIndependentPanels = knownPanels
    -- Other window managers can remove roots from UIPanelWindows while their
    -- frames and skin anchors remain active. Include escape-close roots too.
    local candidates = {}
    local function addNamedPanel(name)
        if IsSecretValue(name) or type(name) ~= "string" then return end
        local panel = _G[name]
        if not IsSecretValue(panel) and panel then candidates[panel] = true end
    end
    for name in pairs(_G.UIPanelWindows or {}) do
        addNamedPanel(name)
    end
    for _, name in ipairs(UISpecialFrames or {}) do
        addNamedPanel(name)
    end
    addNamedPanel("CharacterFrame")
    for panel in pairs(knownPanels) do candidates[panel] = true end
    for panel in pairs(candidates) do
        if panel and panel ~= PVEFrame and not panels[panel] then
            -- A forbidden/restricted or incompletely loaded panel is not ours
            -- to position. Do not turn a skin compatibility issue into an error.
            local ok, x, y = pcall(function()
                if not panel:IsShown()
                   or (panel.IsForbidden and panel:IsForbidden())
                   or entryCreationKeyState.PVEPanelDependsOn(panel, true, {}, 0)
                   or (not knownPanels[panel]
                       and not entryCreationKeyState.PVEPanelDependsOn(panel, false, {}, 0)) then
                    return
                end
                return entryCreationKeyState.ReadPVEPanelScreenPosition(panel)
            end)
            if ok and x and y then
                panels[panel] = { x = x, y = y }
                knownPanels[panel] = true
            end
        end
    end
    return panels
end

entryCreationKeyState.RestorePVEDockedPanels = function(panels)
    if not panels then return true end
    if InCombatLockdown() then return false end
    local restored = true
    for panel, position in pairs(panels) do
        local ok, applied = pcall(function()
            if not panel:IsShown() then
                panels[panel] = nil
                return true
            end
            local x, y, scale = entryCreationKeyState.ReadPVEPanelScreenPosition(panel)
            local rootX, rootY = entryCreationKeyState.ReadPVEPanelScreenPosition(UIParent)
            if not x or not y or not rootX or not rootY then return end
            if math.abs(x - position.x) < 0.5 and math.abs(y - position.y) < 0.5
               and not entryCreationKeyState.PVEPanelDependsOn(panel, false, {}, 0) then
                return true
            end
            local offsetX, offsetY = (position.x - rootX) / scale,
                                     (position.y - rootY) / scale
            if not _IsFinitePositionNumber(offsetX)
               or not _IsFinitePositionNumber(offsetY) then return end
            local positioner = entryCreationKeyState.pvePanelPositioner
            if not positioner then
                positioner = CreateFrame("Frame", nil, UIParent, "SecureHandlerBaseTemplate")
                entryCreationKeyState.pvePanelPositioner = positioner
            end
            positioner:SetFrameRef("panel", panel)
            positioner:SetFrameRef("root", UIParent)
            positioner:SetAttribute("x", offsetX)
            positioner:SetAttribute("y", offsetY)
            positioner:SetAttribute("applied", false)
            local originalPoints = {}
            local count = panel.GetNumPoints and panel:GetNumPoints() or 1
            if IsSecretValue(count) or not _IsFinitePositionNumber(count)
               or count < 1 or count > 8 then return false end
            for i = 1, count do originalPoints[i] = { panel:GetPoint(i) } end
            -- Restricted frame handles use the native frame methods, as in
            -- BlizzMove's positioning helper. Calling panel:SetPoint here would
            -- run a skin's instance hook and immediately dock the panel again.
            local positioned = pcall(positioner.Execute, positioner, [[
                local panel = self:GetFrameRef("panel")
                local root = self:GetFrameRef("root")
                if panel and root then
                    panel:ClearAllPoints()
                    panel:SetPoint("TOPLEFT", root, "TOPLEFT",
                        self:GetAttribute("x"), self:GetAttribute("y"))
                    self:SetAttribute("applied", true)
                end
            ]])
            if not positioned or not positioner:GetAttribute("applied") then
                -- A rejected secure write must not leave a root panel without
                -- anchors. Restore the original relationship and abort dragging.
                panel:ClearAllPoints()
                for _, point in ipairs(originalPoints) do
                    panel:SetPoint(unpack(point))
                end
                return false
            end
            return not entryCreationKeyState.PVEPanelDependsOn(panel, false, {}, 0)
        end)
        if not ok or not applied then restored = false end
    end
    return restored
end

entryCreationKeyState.MaybeRestorePVEFramePositionFromTicker = function()
    if not _G.PVEFrame then return end
    if PVEFrame.apsMovementSetup and PVEFrame:IsShown() and not InCombatLockdown() then
        entryCreationKeyState.RefreshPVEDragSurfaces()
    end
    if PVEFrame.apsStopPending then
        if InCombatLockdown() then return end
        if not pcall(PVEFrame.StopMovingOrSizing, PVEFrame) then return end
        PVEFrame.apsStopPending = nil
        _SavePVEFramePositionFromFrame(PVEFrame)
    end
    if not PVEFrame.apsMoving and entryCreationKeyState.pveDragPanels then
        if not entryCreationKeyState.RestorePVEDockedPanels(entryCreationKeyState.pveDragPanels) then
            return
        end
        entryCreationKeyState.pveDragPanels = nil
    end
    -- A failed or interrupted drag may leave StartMoving's native flag set.
    -- Retry without changing any other UIPanel's state.
    if PVEFrame.apsWasUserPlaced ~= nil and not PVEFrame.apsMoving then
        if pcall(PVEFrame.SetUserPlaced, PVEFrame,
                 PVEFrame.apsWasUserPlaced) then
            PVEFrame.apsWasUserPlaced = nil
        end
    end
    if not (PVEFrame.apsMovementSetup and PVEFrame:IsShown()) then
        return
    end

    local saved = entryCreationKeyState.pveFramePosition
    if not saved then return end
    local point, relativePoint, x, y, ok = _NormalizePVEFramePosition(saved)
    if not ok then
        _ClearInvalidPVEFramePosition()
        return
    end
    if InCombatLockdown() or PVEFrame.apsMoving then return end
    -- Blizzard's UIPanel manager can re-anchor PVEFrame after every tab/show
    -- layout. Compare the actual point, not the previous restore attempt.
    local currentPoint, currentRelativeTo, currentRelativePoint, currentX,
          currentY = PVEFrame:GetPoint()
    if IsSecretValue(currentPoint) or IsSecretValue(currentRelativeTo)
       or IsSecretValue(currentRelativePoint) or IsSecretValue(currentX)
       or IsSecretValue(currentY) then return end
    if currentPoint == point
       and (currentRelativeTo == nil or currentRelativeTo == UIParent
            or currentRelativeTo == "UIParent")
       and (currentRelativePoint or currentPoint) == relativePoint
       and _IsFinitePositionNumber(currentX)
       and _IsFinitePositionNumber(currentY)
       and math.abs(currentX - x) < 0.5
       and math.abs(currentY - y) < 0.5 then
        return
    end

    -- Preserve dependent root panels across the SetPoint hooks a skin may run.
    -- Never change UIPanelWindows/xoffset: those values position other panels.
    local dockedPanels = entryCreationKeyState.CapturePVEDockedPanels()
    local restored = pcall(function()
        PVEFrame:ClearAllPoints()
        PVEFrame:SetPoint(point, UIParent, relativePoint, x, y)
    end)
    if not restored and currentPoint then
        -- Restore the panel's previous anchor if the client rejects ours.
        pcall(function()
            PVEFrame:ClearAllPoints()
            PVEFrame:SetPoint(currentPoint, currentRelativeTo,
                              currentRelativePoint, currentX, currentY)
        end)
    end
    if not entryCreationKeyState.RestorePVEDockedPanels(dockedPanels) then
        entryCreationKeyState.pveDragPanels = dockedPanels
    end
    -- Session state owns this position; keep Blizzard's native panel flag unchanged.
end

local function _OnPVEFrameDragStart()
    if InCombatLockdown() or PVEFrame.apsStopPending or PVEFrame.apsMoving then return end
    local okPlaced, wasUserPlaced = pcall(PVEFrame.IsUserPlaced, PVEFrame)
    if not okPlaced then return end
    -- Preserve a failed previous repair until its original coordinates can be
    -- restored; a new drag must not adopt the displaced position as its baseline.
    entryCreationKeyState.pveDragPanels = entryCreationKeyState.CapturePVEDockedPanels(
        entryCreationKeyState.pveDragPanels
    )
    if not entryCreationKeyState.RestorePVEDockedPanels(entryCreationKeyState.pveDragPanels) then
        APSPrint("Could not detach a window docked to Group Finder; drag cancelled.")
        return
    end
    PVEFrame.apsWasUserPlaced = wasUserPlaced
    if not pcall(PVEFrame.StartMoving, PVEFrame) then
        if not pcall(PVEFrame.StopMovingOrSizing, PVEFrame) then
            PVEFrame.apsStopPending = true
        end
        if pcall(PVEFrame.SetUserPlaced, PVEFrame, wasUserPlaced) then
            PVEFrame.apsWasUserPlaced = nil
        end
        return
    end
    -- StartMoving marks the panel user-placed. Keep Blizzard's original flag.
    if not pcall(PVEFrame.SetUserPlaced, PVEFrame, wasUserPlaced) then
        if not pcall(PVEFrame.StopMovingOrSizing, PVEFrame) then
            PVEFrame.apsStopPending = true
        end
        return
    end
    PVEFrame.apsMoving = true
    entryCreationKeyState.pveDragWatcherPos = nil
    if entryCreationKeyState.pveDragWatcher then
        entryCreationKeyState.pveDragWatcher:Show()
    end
end

local function _OnPVEFrameDragStop()
    if not PVEFrame.apsMoving then return end
    entryCreationKeyState.pveActiveDragSurface = nil
    local stopped = pcall(PVEFrame.StopMovingOrSizing, PVEFrame)
    PVEFrame.apsMoving = false
    PVEFrame.apsStopPending = not stopped or nil
    if stopped and not InCombatLockdown() then
        -- Capture the dragged point before restoring the native flag; that
        -- restore may cause Blizzard to recalculate panel slots.
        _SavePVEFramePositionFromFrame(PVEFrame)
    end
    if PVEFrame.apsWasUserPlaced ~= nil
       and pcall(PVEFrame.SetUserPlaced, PVEFrame,
                 PVEFrame.apsWasUserPlaced) then
        PVEFrame.apsWasUserPlaced = nil
    end
    if stopped
       and entryCreationKeyState.RestorePVEDockedPanels(entryCreationKeyState.pveDragPanels) then
        entryCreationKeyState.pveDragPanels = nil
    end
    entryCreationKeyState.pveDragWatcherPos = nil
    if entryCreationKeyState.pveDragWatcher then
        entryCreationKeyState.pveDragWatcher:Hide()
    end
end

entryCreationKeyState.RefreshPVEDragSurfaces = function()
    if InCombatLockdown() or not _G.PVEFrame then return end
    local hooked = entryCreationKeyState.pveDragSurfaces or {}
    entryCreationKeyState.pveDragSurfaces = hooked
    local remaining = 2048
    local function visit(surface, depth)
        if not surface or depth > 16 or remaining <= 0 then return end
        remaining = remaining - 1
        if surface == settingsFrame
           or (surface.GetName and surface:GetName() == "ApplicantScoutSettingsFrame")
           or (surface.IsForbidden and surface:IsForbidden()) then return end
        if surface ~= PVEFrame and surface ~= PVEFrame.TitleContainer
           and surface.IsShown and not surface:IsShown() then return end
        -- Exclude whole control subtrees: a slider thumb or edit-box child
        -- must not become a competing drag surface.
        if surface.IsObjectType and (surface:IsObjectType("EditBox")
           or surface:IsObjectType("Slider")) then return end
        -- Modern scrollbars are Frames with anonymous Button thumbs. They
        -- implement dragging through OnMouseDown rather than OnDragStart.
        if type(surface.GetThumb) == "function"
           and type(surface.OnThumbMouseDown) == "function" then return end
        if surface.EditBox and surface.EditBox.IsObjectType
           and surface.EditBox:IsObjectType("EditBox") then return end
        if not hooked[surface] and surface.GetScript then
            for _, script in ipairs({ "OnDragStart", "OnDragStop", "OnReceiveDrag" }) do
                if (not surface.HasScript or surface:HasScript(script))
                   and surface:GetScript(script) then return end
            end
        end
        local mouseEnabled = surface == PVEFrame or surface == PVEFrame.TitleContainer
            or (surface.IsMouseEnabled and surface:IsMouseEnabled())
        if mouseEnabled and not hooked[surface] and surface.RegisterForDrag
           and surface.HookScript then
            -- Parent checks matter for pooled rows that another panel may reuse.
            local function stillInFinder()
                local ancestor = surface
                for _ = 0, 16 do
                    if IsSecretValue(ancestor) then return false end
                    if ancestor == PVEFrame then return true end
                    if not ancestor or not ancestor.GetParent then return false end
                    ancestor = ancestor:GetParent()
                end
                return false
            end
            local ok = pcall(function()
                surface:RegisterForDrag("LeftButton")
                surface:HookScript("OnDragStart", function(_, button)
                    if not PVEFrame.apsMoving
                       and (not button or button == "LeftButton") and stillInFinder() then
                        _OnPVEFrameDragStart()
                        if PVEFrame.apsMoving then
                            entryCreationKeyState.pveActiveDragSurface = surface
                        end
                    end
                end)
                surface:HookScript("OnDragStop", function()
                    if entryCreationKeyState.pveActiveDragSurface == surface then
                        _OnPVEFrameDragStop()
                        entryCreationKeyState.pveActiveDragSurface = nil
                    end
                end)
            end)
            if ok then hooked[surface] = true end
        end
        if surface.GetChildren then
            for _, child in ipairs({ surface:GetChildren() }) do
                -- Restricted descendants are isolated from the rest of the tree.
                pcall(visit, child, depth + 1)
            end
        end
    end
    pcall(visit, PVEFrame, 0)
    -- Some skins expose the title separately from the usual child tree.
    pcall(visit, PVEFrame.TitleContainer, 1)
end

_SetupPVEFrameMovement = function()
    if not _G.PVEFrame then return end
    if PVEFrame.apsMovementSetup then return end  -- idempotent

    -- BlizzMove cohabitation: it owns the frame, no-op our setup.
    if C_AddOns and C_AddOns.IsAddOnLoaded
       and C_AddOns.IsAddOnLoaded("BlizzMove") then
        return
    end

    -- Defensive: future Blizzard patch might protect SetMovable on PVEFrame.
    -- Pcall fail-soft so addon load doesn't crash.
    local ok, err = pcall(PVEFrame.SetMovable, PVEFrame, true)
    if not ok then
        APSPrint("|cffff8888warning|r could not enable LFG window movement: "
                 .. tostring(err) .. " — install BlizzMove if you need this")
        return
    end
    PVEFrame:SetClampedToScreen(true)

    PVEFrame:EnableMouse(true)
    if PVEFrame.TitleContainer then PVEFrame.TitleContainer:EnableMouse(true) end
    entryCreationKeyState.RefreshPVEDragSurfaces()

    local watcher = CreateFrame("Frame")
    watcher:Hide()
    watcher:SetScript("OnUpdate", function()
        local activeSurface = entryCreationKeyState.pveActiveDragSurface
        if not PVEFrame.apsMoving or not PVEFrame:IsShown() or InCombatLockdown()
           or (activeSurface and activeSurface.IsVisible and not activeSurface:IsVisible()) then
            _OnPVEFrameDragStop()
            watcher:Hide()
            return
        end
        -- A full Capture+Restore pass over every docked panel each frame is
        -- wasted while the dragged frame sits still (mouse held down at 60+
        -- fps). Re-run the repair only once the dragged position changed;
        -- unreadable positions fail open to the historical always-run path.
        local left, top = PVEFrame:GetLeft(), PVEFrame:GetTop()
        if not IsSecretValue(left) and not IsSecretValue(top)
           and _IsFinitePositionNumber(left) and _IsFinitePositionNumber(top) then
            local last = entryCreationKeyState.pveDragWatcherPos
            if last and left == last.left and top == last.top then
                return
            end
            entryCreationKeyState.pveDragWatcherPos = { left = left, top = top }
        else
            entryCreationKeyState.pveDragWatcherPos = nil
        end
        entryCreationKeyState.pveDragPanels = entryCreationKeyState.CapturePVEDockedPanels(
            entryCreationKeyState.pveDragPanels
        )
        if not entryCreationKeyState.RestorePVEDockedPanels(entryCreationKeyState.pveDragPanels) then
            _OnPVEFrameDragStop()
        end
    end)
    entryCreationKeyState.pveDragWatcher = watcher

    PVEFrame.apsMovementSetup = true
end

-- Screenshot-CVar stick warnings fire from every capture while a CVar refuses
-- to stick. Rate-limit them like QR encode failures so a locked CVar does not
-- spam chat on every transport poll.
entryCreationKeyState.ShouldPrintScreenshotCVarWarn = function()
    local now = GetTime()
    local lastPrintAt = entryCreationKeyState.lastScreenshotCVarWarnAt
    if lastPrintAt
       and now - lastPrintAt < entryCreationKeyState.QR_FAILURE_NOTICE_COOLDOWN_S then
        return false
    end
    entryCreationKeyState.lastScreenshotCVarWarnAt = now
    return true
end

entryCreationKeyState.NormalizeScreenshotQuality = function(value)
    local quality = SafeNumber(value, -1)
    if quality >= 1 and quality <= 10 and quality == math.floor(quality) then
        return quality
    end
end

entryCreationKeyState.NormalizeScreenshotFormat = function(value)
    local format = SafeEnumKey(value, "")
    if type(format) ~= "string" then return nil end
    format = format:lower()
    if format == "jpg" or format == "jpeg" or format == "png" or format == "tga" then
        return format
    end
end

-- Lease screenshot format. Reed-Solomon ECC handles JPG quantization noise on
-- 3-px QR modules but tolerance shrinks vs 4 px — bump quality floor to 8
-- (~75% JPG quality) for safety with the smaller modules. SetCVar persists in
-- Config.wtf, so every capture restores the prior values after Screenshot().
local function EnsureScreenshotCVars(quiet)
    if not (SetCVar and GetCVar and ApplicantScoutDB) then return false end
    local q = entryCreationKeyState.NormalizeScreenshotQuality(GetCVar("screenshotQuality"))
    local currentFormat = entryCreationKeyState.NormalizeScreenshotFormat(GetCVar("screenshotFormat"))
    -- Read both original values before writing either so the lease is reversible.
    if not (q and currentFormat) then return false end
    -- Outside the forced values, a verified read supersedes any older lease.
    if q < 8 then
        ApplicantScoutDB.priorScreenshotQuality = q
        SetCVar("screenshotQuality", "8")
        -- Verify the write took effect — CVar can be locked / addon load order
        -- can interfere. If readback diverges, JPG quality could affect
        -- decoder reliability silently; loud warn lets user notice.
        local verify = entryCreationKeyState.NormalizeScreenshotQuality(GetCVar("screenshotQuality")) or 0
        if verify < 8 then
            if APSPrint and entryCreationKeyState.ShouldPrintScreenshotCVarWarn() then
                APSPrint("WARN: screenshotQuality SetCVar didn't stick (read back " ..
                         verify .. "); QR decode reliability may suffer at 3-px modules")
            end
        elseif APSPrint and not quiet then
            APSPrint("set screenshotQuality=8 (was " .. q ..
                     ") for QR-decode reliability with 3-px modules")
        end
    elseif q > 8 then
        ApplicantScoutDB.priorScreenshotQuality = nil
    end
    if currentFormat ~= "jpg" then
        ApplicantScoutDB.priorScreenshotFormat = currentFormat
        SetCVar("screenshotFormat", "jpg")
        local verifyFormat = entryCreationKeyState.NormalizeScreenshotFormat(GetCVar("screenshotFormat"))
        if verifyFormat ~= "jpg" then
            if APSPrint and entryCreationKeyState.ShouldPrintScreenshotCVarWarn() then
                APSPrint("WARN: screenshotFormat SetCVar didn't stick (read back " ..
                         (verifyFormat or "unavailable") .. "); QR transport expects JPG screenshots"
                         .. " — set screenshotFormat back to jpg (another addon may force it); see /apscout setup")
            end
        elseif APSPrint and not quiet then
            APSPrint("set screenshotFormat=jpg (was " .. currentFormat ..
                     ") for QR screenshot transport")
        end
    end
    -- A non-throwing SetCVar can still be ignored. Only verified settings may
    -- reach Screenshot(), otherwise an unreadable capture could commit dedup.
    local finalQuality = entryCreationKeyState.NormalizeScreenshotQuality(GetCVar("screenshotQuality"))
    local finalFormat = entryCreationKeyState.NormalizeScreenshotFormat(GetCVar("screenshotFormat"))
    return finalQuality ~= nil and finalQuality >= 8 and finalFormat == "jpg"
end

-- Restore the user's pre-capture screenshot CVars. Each stash is restored
-- independently so one missing prior value never blocks the other. This runs
-- after every QR screenshot and also from /off or the next load as recovery.
-- Clearing stashes lets the next capture record the then-current values.
local function RestoreScreenshotCVars(quiet)
    if not (SetCVar and GetCVar) then return end
    if not ApplicantScoutDB then return end

    -- Keep the persisted value until readback confirms restoration. A failed
    -- read/write must not prevent the other CVar from recovering independently.
    local function RestoreOwnedValue(name, normalize, prior, forcedValue)
        local ok, restored = pcall(function()
            local current = normalize(GetCVar(name))
            if current == nil then return false end
            if current ~= forcedValue then
                if APSPrint and not quiet then
                    APSPrint("kept " .. name .. "=" .. tostring(current) ..
                             " (changed after ApplicantScout forced " .. forcedValue .. ")")
                end
                return true
            end
            SetCVar(name, tostring(prior))
            if normalize(GetCVar(name)) ~= prior then return false end
            if APSPrint and not quiet then
                APSPrint("restored " .. name .. "=" .. prior .. " (pre-ApplicantScout value)")
            end
            return true
        end)
        return ok and restored
    end

    if ApplicantScoutDB.priorScreenshotQuality ~= nil then
        local normalize = entryCreationKeyState.NormalizeScreenshotQuality
        local prior = normalize(ApplicantScoutDB.priorScreenshotQuality)
        if not prior or RestoreOwnedValue("screenshotQuality", normalize, prior, 8) then
            ApplicantScoutDB.priorScreenshotQuality = nil
        end
    end

    if ApplicantScoutDB.priorScreenshotFormat ~= nil then
        local normalize = entryCreationKeyState.NormalizeScreenshotFormat
        local prior = normalize(ApplicantScoutDB.priorScreenshotFormat)
        if not prior or RestoreOwnedValue("screenshotFormat", normalize, prior, "jpg") then
            ApplicantScoutDB.priorScreenshotFormat = nil
        end
    end
end

local function AcquireScreenshotCVarLease()
    entryCreationKeyState.screenshotCVarLeaseGeneration =
        (entryCreationKeyState.screenshotCVarLeaseGeneration or 0) + 1
    local leaseGeneration = entryCreationKeyState.screenshotCVarLeaseGeneration
    local ok, ready = pcall(EnsureScreenshotCVars, true)
    if not ok or not ready then
        -- Setup can fail after changing the first CVar, before the caller has
        -- scheduled its lease release. Roll back partial writes immediately.
        RestoreScreenshotCVars(true)
    end
    return leaseGeneration, ok and ready == true
end

local function ReleaseScreenshotCVarLease(leaseGeneration, delay)
    local function releaseIfCurrent()
        if entryCreationKeyState.screenshotCVarLeaseGeneration ~= leaseGeneration then
            return
        end
        RestoreScreenshotCVars(true)
    end

    if delay and delay > 0 and C_Timer and C_Timer.After then
        C_Timer.After(delay, releaseIfCurrent)
    else
        releaseIfCurrent()
    end
end

local function RestoreScreenshotCVarsWhenSafe(delay, requiredSessionGen)
    local function restoreIfStillDisabled()
        if not ApplicantScoutDB or ApplicantScoutDB.enabled then return end
        if isSessionActive then return end
        if requiredSessionGen and sessionGen ~= requiredSessionGen then return end
        RestoreScreenshotCVars()
    end

    if delay and delay > 0 and C_Timer and C_Timer.After then
        C_Timer.After(delay, restoreIfStillDisabled)
    else
        restoreIfStillDisabled()
    end
end

-- ───────────────────────────────────────────────────────────
-- Payload encoder + QR painter
--
-- Wire format (binary, big-endian; unchanged from prior pixel transport — QR
-- is purely a transport upgrade, the same bytes flow end-to-end):
--   Header:    "APS1" magic + version byte + uint16 length + flags + reserved
--   Listing:   has_listing byte; if 1: uint32 activityID + uint16 categoryID +
--              uint16 difficultyID + key_level byte +
--              len-prefixed dungeonName/listingName/comment (uint8 len + utf8)
--   Version:   has_version byte; if 1: len-prefixed addonVer/gameVer +
--              region_id byte + len-prefixed playerName
--   LeaderKey: has_leader_key byte; if 1: uint8 keyLevel +
--              uint16 challengeMapID + len-prefixed leaderName
--   Apps:      uint16 count; per applicant: uint32 id + uint8 member_idx +
--              uint8 classID + uint16 specID + uint16 ilvl + uint16 score +
--              uint16 mainScore + uint8 rioProfile + uint8 rioBestKey +
--              uint8 rioBestDungeonKey + uint8 rioTimedAtTarget +
--              uint8 rioTimedAtMinus1 + uint8 rioTimedAtMinus2 +
--              uint8 rioCompletedAtMinus1 + uint8 rioDungeonCount +
--              uint8 role + uint8 nameLen + utf8 name (CLAMPED to 255 bytes)
--   Roster:    uint16 count; per current party/raid member: uint8 unitIndex +
--              uint8 flags + uint8 subgroup + same class/spec/score/RIO/role
--              tail as applicant rows, then nameLen + utf8 name.
--              Flags: 0x01 self, 0x02 raid, 0x10 raid context observed;
--              0x0c difficulty bits: 0 unknown, 4 Normal, 8 Heroic, 12 Mythic.
--              Older readers ignore the added bits; row sizes stay unchanged.
--   Trailer:   uint32 CRC32 (IEEE 802.3) over [magic..last roster byte]
--
-- WHY keep the magic + CRC even though QR has its own ECC: the magic gives the
-- companion a quick "is this really our payload" check that catches
-- false-positive QR hits (e.g. user runs the companion against a folder with
-- random QR codes from another addon). CRC catches the rare corner where QR's
-- ECC reports success but a few bits flipped — empirically rare but
-- belt-and-suspenders.
--
-- Applicants sorted by ID before serialization → identical state produces
-- identical bytes → snapshot-hash dedup works reliably.

-- WoW classID 1-13 (retail Midnight). Inverse of LOCALIZED_CLASS_NAMES_MALE.
local CLASS_NAME_TO_ID = {
    WARRIOR=1, PALADIN=2, HUNTER=3, ROGUE=4, PRIEST=5, DEATHKNIGHT=6,
    SHAMAN=7, MAGE=8, WARLOCK=9, MONK=10, DRUID=11, DEMONHUNTER=12, EVOKER=13,
}
local ROLE_NAME_TO_BYTE = { TANK=0, HEALER=1, DAMAGER=2 }

-- LFG status values that mean "applicant gone" (won't appear in companion).
-- Whitelist-by-exclusion: enum names shifted across patches; safer than positive
-- match.
local APP_DEAD_STATUSES = {
    cancelled=true, declined=true, failed=true, timedout=true,
    invitedeclined=true, declined_full=true, declined_delisted=true,
    invited=true, inviteaccepted=true, none=true,
}

local function _GetApplicantApplicationStatus(info)
    -- Current C_LFGList.GetApplicantInfo uses applicationStatus. Keep the older
    -- applicantStatus spelling as a compatibility fallback for stubs/build drift.
    local status = SafeEnumKey(info and info.applicationStatus, nil)
    if status == nil or status == "" then
        status = SafeEnumKey(info and info.applicantStatus, "")
    end
    return status
end

entryCreationKeyState.GetApplicantInfoForTransport = function(rawID)
    if not (C_LFGList and type(C_LFGList.GetApplicantInfo) == "function") then
        return nil, nil, nil
    end
    -- WHY: in Midnight applicant IDs can be secret/opaque tokens. Passing the
    -- token back to Blizzard APIs is safe, but arithmetic/comparison on it is
    -- not. Read the info table first, then use its clean applicantID for our
    -- own wire identity.
    local ok, info = pcall(C_LFGList.GetApplicantInfo, rawID)
    if not ok then return nil, nil, nil end
    info = SafeTable(info)
    if not info then return nil, nil, nil end

    local cleanID = math.floor(SafeNumber(info.applicantID, 0))
    local apiID = info.applicantID
    if cleanID <= 0 then
        cleanID = math.floor(SafeNumber(rawID, 0))
        apiID = rawID
    end
    if cleanID <= 0 then return nil, nil, nil end
    return cleanID, info, apiID
end

entryCreationKeyState.GetApplicantMemberInfoForTransport = function(apiID, memberIndex)
    if not (C_LFGList and type(C_LFGList.GetApplicantMemberInfo) == "function") then
        return false
    end
    local ok, name, class, _, _, ilvl, _, _, _, _, role, _, score, _, _, _, specID =
        pcall(C_LFGList.GetApplicantMemberInfo, apiID, memberIndex)
    if not ok then return false end
    return true, name, class, ilvl, role, score, specID
end

-- Big-endian uint packing
local function _Uint32BE(n)
    n = math.floor(SafeNumber(n, 0)) % 4294967296
    return string.char(
        math.floor(n / 16777216) % 256,
        math.floor(n / 65536) % 256,
        math.floor(n / 256) % 256,
        n % 256
    )
end
local function _Uint16BE(n)
    n = math.floor(SafeNumber(n, 0)) % 65536
    return string.char(math.floor(n / 256), n % 256)
end

local function _ClampUInt16(n)
    n = math.floor(SafeNumber(n, 0))
    if n < 0 then return 0 end
    if n > 65535 then return 65535 end
    return n
end

local function _ClampUInt8(n)
    n = math.floor(SafeNumber(n, 0))
    if n < 0 then return 0 end
    if n > 255 then return 255 end
    return n
end

-- Append one already-SafeStr-cleaned value. CLAMPS to 255 bytes (safety).
local function _PackCleanLenStr(out, str)
    if #str > 255 then
        str = entryCreationKeyState.TruncateUTF8Bytes(str, 255)
    end
    table.insert(out, string.char(#str))
    table.insert(out, str)
end

local function _NormalizeKeystoneLevel(value)
    local n = math.floor(SafeNumber(value, 0))
    if n >= 2 and n <= 50 then return n end
    return 0
end

local function _ExtractKeystoneLevelFromText(value)
    local s = SafeStr(value, "")
    if s == "" then return 0 end
    local m = s:match("%+(%d+)")
    return _NormalizeKeystoneLevel(m)
end

local function _ExtractKeystoneLevelFromShortKeyText(value)
    local keyLevel = _ExtractKeystoneLevelFromText(value)
    if keyLevel > 0 then return keyLevel end

    local s = SafeStr(value, "")
    if s == "" then return 0 end
    s = s:gsub("^%s+", ""):gsub("%s+$", "")
    -- Localized UI text can use width or symbol variants of the plus sign.
    -- Accept those only as a leading key marker; stripping arbitrary text down
    -- to digits turns titles such as "weekly in 15 minutes" into false keys.
    if #s > 40 then return 0 end
    local digits = s:match("^＋%s*(%d%d?)%f[%D]")
        or s:match("^﹢%s*(%d%d?)%f[%D]")
        or s:match("^➕%s*(%d%d?)%f[%D]")
    if not digits then return 0 end
    return _NormalizeKeystoneLevel(digits)
end

local function _ReadCleanWidgetText(widget)
    if not (widget and type(widget.GetText) == "function") then return "" end
    local ok, text = pcall(widget.GetText, widget)
    if not ok or IsSecretValue(text) then return "" end
    return SafeStr(text, "")
end

entryCreationKeyState.ReadActivityInfoTable = function(activityID, questID)
    local lfgAPI = C_LFGList
    local api = lfgAPI and lfgAPI.GetActivityInfoTable
    if type(api) ~= "function" then return nil, false end
    activityID = math.floor(SafeNumber(activityID, 0))
    if activityID <= 0 then return nil, true end
    questID = math.floor(SafeNumber(questID, 0))
    local ok, rawInfo
    if questID > 0 then
        ok, rawInfo = pcall(api, activityID, questID)
    else
        ok, rawInfo = pcall(api, activityID)
    end
    if not ok then return nil, false end
    return SafeTable(rawInfo), true
end

entryCreationKeyState.EntryListingCacheContext = function(entry)
    entry = SafeTable(entry)
    if not entry then return nil, true end
    local activityIDs = SafeTable(entry.activityIDs)
    local activityIDValue = activityIDs and activityIDs[1]
    local activityID = math.floor(SafeNumber(activityIDValue, 0))
    if activityID <= 0 then
        activityID = math.floor(SafeNumber(entry.activityID, 0))
    end
    if activityID <= 0 then
        return nil, false
    end
    if IsSecretValue(entry.questID) then
        return nil, false
    end
    local questID = math.floor(SafeNumber(entry.questID, 0))
    if questID < 0 then questID = 0 end
    return { activityID = activityID, questID = questID }, true
end

local function _EntryCreationCacheFresh(cache)
    local ENTRY_CREATION_KEY_CACHE_TTL = 3600
    cache = SafeTable(cache)
    if not cache then return false end
    if GetTime and (GetTime() - SafeNumber(cache.at, 0)) > ENTRY_CREATION_KEY_CACHE_TTL then
        return false
    end
    return true
end

local function _EntryCreationCacheMatchesListing(cache, listingContext)
    if not _EntryCreationCacheFresh(cache) then return false end
    listingContext = SafeTable(listingContext)
    if not listingContext then return false end

    local activityID = math.floor(SafeNumber(listingContext.activityID, 0))
    if activityID <= 0 then return false end

    local cacheActivityID = math.floor(SafeNumber(cache.activityID, 0))
    if cacheActivityID <= 0 or cacheActivityID ~= activityID then
        return false
    end

    local questID = math.floor(SafeNumber(listingContext.questID, 0))
    local cacheQuestID = math.floor(SafeNumber(cache.questID, 0))
    if cacheQuestID > 0 and questID > 0 and cacheQuestID ~= questID then
        return false
    end
    return true
end

local function _SameEntryListingCacheContext(a, b)
    a = SafeTable(a)
    b = SafeTable(b)
    if not a or not b then return false end
    return math.floor(SafeNumber(a.activityID, 0)) == math.floor(SafeNumber(b.activityID, 0))
       and math.floor(SafeNumber(a.questID, 0)) == math.floor(SafeNumber(b.questID, 0))
end

local function _ClearEntryCreationKeyLevelCache(reason)
    entryCreationKeyState.entryCreationKeyLevelCache = nil
    entryCreationKeyState.pendingEntryCreationKeyLevelCache = nil
    entryCreationKeyState.entryCreationKeyLevelCacheDecision = reason or "cleared"
end

local function _PublishPendingEntryCreationKeyLevelCache(listingContext)
    if GetTime
       and entryCreationKeyState.pendingEntryCreationKeyLevelCache
       and (GetTime() - SafeNumber(entryCreationKeyState.pendingEntryCreationKeyLevelCache.at, 0))
           > entryCreationKeyState.pendingTtl then
        entryCreationKeyState.pendingEntryCreationKeyLevelCache = nil
        entryCreationKeyState.entryCreationKeyLevelCacheDecision = "ignored: pending submit expired"
        return false
    end
    if not _EntryCreationCacheMatchesListing(entryCreationKeyState.pendingEntryCreationKeyLevelCache, listingContext) then
        entryCreationKeyState.pendingEntryCreationKeyLevelCache = nil
        return false
    end
    entryCreationKeyState.entryCreationKeyLevelCache = entryCreationKeyState.pendingEntryCreationKeyLevelCache
    entryCreationKeyState.pendingEntryCreationKeyLevelCache = nil
    entryCreationKeyState.entryCreationKeyLevelCacheDecision = "promoted pending submit"
    return true
end

entryCreationKeyState.ResolveCachedEntryCreationKeystoneLevel = function(activityID, questID)
    activityID = math.floor(SafeNumber(activityID, 0))
    if activityID <= 0 then
        return 0, "ignored: active activity unknown", false
    end
    local cache = entryCreationKeyState.entryCreationKeyLevelCache
    if not cache then return 0, nil, false end
    if not _EntryCreationCacheFresh(cache) then
        return 0, "ignored: expired", true
    end

    questID = math.floor(SafeNumber(questID, 0))
    if cache.activityID <= 0 or cache.activityID ~= activityID then
        return 0, "ignored: activity mismatch", false
    end
    if cache.questID > 0 and questID > 0 and cache.questID ~= questID then
        return 0, "ignored: quest mismatch", false
    end
    return _NormalizeKeystoneLevel(cache.keyLevel), "used", false
end

entryCreationKeyState.PeekCachedEntryCreationKeystoneLevel = function(activityID, questID)
    local level = entryCreationKeyState.ResolveCachedEntryCreationKeystoneLevel(activityID, questID)
    return level
end

local function _GetCachedEntryCreationKeystoneLevel(activityID, questID)
    local level, decision, clearExpired =
        entryCreationKeyState.ResolveCachedEntryCreationKeystoneLevel(activityID, questID)
    if clearExpired then
        entryCreationKeyState.entryCreationKeyLevelCache = nil
    end
    if decision then
        entryCreationKeyState.entryCreationKeyLevelCacheDecision = decision
    end
    return level
end

local function _ClearEntryCreationKeystoneLevelCache(activityID, questID)
    activityID = math.floor(SafeNumber(activityID, 0))
    questID = math.floor(SafeNumber(questID, 0))
    local listingContext = { activityID = activityID, questID = questID }
    if _EntryCreationCacheMatchesListing(entryCreationKeyState.pendingEntryCreationKeyLevelCache, listingContext) then
        entryCreationKeyState.pendingEntryCreationKeyLevelCache = nil
    end
    if _EntryCreationCacheMatchesListing(entryCreationKeyState.entryCreationKeyLevelCache, listingContext) then
        entryCreationKeyState.entryCreationKeyLevelCache = nil
        entryCreationKeyState.entryCreationKeyLevelCacheDecision = "cleared: form key unreadable"
    end
end

entryCreationKeyState.PrintDiagnostics = function(output)
    local print = output or print
    print("  entry creation hooks: " .. tostring(lfgEntryCreationHookState.hooksSetup)
          .. (lfgEntryCreationHookState.hookError
              and (" (error: " .. lfgEntryCreationHookState.hookError .. ")")
              or ""))
    local pendingCache = SafeTable(entryCreationKeyState.pendingEntryCreationKeyLevelCache)
    local publishedCache = SafeTable(entryCreationKeyState.entryCreationKeyLevelCache)
    print("  pendingEntryCreationCache.keyLevel: "
          .. tostring(pendingCache and pendingCache.keyLevel or 0))
    print("  pendingEntryCreationCache.activityID: "
          .. tostring(pendingCache and pendingCache.activityID or 0))
    print("  pendingEntryCreationCache.questID: "
          .. tostring(pendingCache and pendingCache.questID or 0))
    print("  publishedEntryCreationCache.keyLevel: "
          .. tostring(publishedCache and publishedCache.keyLevel or 0))
    print("  publishedEntryCreationCache.activityID: "
          .. tostring(publishedCache and publishedCache.activityID or 0))
    print("  publishedEntryCreationCache.questID: "
          .. tostring(publishedCache and publishedCache.questID or 0))
    print("  activeListingCache.generation: "
          .. tostring(entryCreationKeyState.activeListingGeneration))
    print("  activeListingCache.activityID: "
          .. tostring(entryCreationKeyState.activeListingCacheContext
                     and entryCreationKeyState.activeListingCacheContext.activityID or 0))
    print("  activeListingCache.questID: "
          .. tostring(entryCreationKeyState.activeListingCacheContext
                     and entryCreationKeyState.activeListingCacheContext.questID or 0))
    print("  listing cache decision: "
          .. tostring(entryCreationKeyState.entryCreationKeyLevelCacheDecision))
end

entryCreationKeyState.ReconcileEntryCreationKeyCache = function(listingContext)
    listingContext = SafeTable(listingContext)
    if not listingContext then
        local listingChanged = entryCreationKeyState.activeListingCacheContext ~= nil
        if listingChanged then
            entryCreationKeyState.activeListingGeneration = entryCreationKeyState.activeListingGeneration + 1
            _ClearEntryCreationKeyLevelCache("listing-ended")
        else
            entryCreationKeyState.entryCreationKeyLevelCache = nil
            entryCreationKeyState.entryCreationKeyLevelCacheDecision = "idle"
        end
        entryCreationKeyState.activeListingCacheContext = nil
        entryCreationKeyState.activeListingMaybeChanged = false
        return listingChanged
    end

    if math.floor(SafeNumber(listingContext.activityID, 0)) <= 0 then
        local listingChanged = entryCreationKeyState.activeListingMaybeChanged
           or not _SameEntryListingCacheContext(
               entryCreationKeyState.activeListingCacheContext,
               listingContext
           )
        entryCreationKeyState.activeListingCacheContext = listingContext
        if listingChanged then
            entryCreationKeyState.activeListingGeneration =
                entryCreationKeyState.activeListingGeneration + 1
        end
        entryCreationKeyState.activeListingMaybeChanged = false
        _ClearEntryCreationKeyLevelCache("ignored: active activity unknown")
        return listingChanged
    end

    local listingChanged = entryCreationKeyState.activeListingMaybeChanged
       or not _SameEntryListingCacheContext(entryCreationKeyState.activeListingCacheContext, listingContext)
    if listingChanged then
        entryCreationKeyState.activeListingGeneration = entryCreationKeyState.activeListingGeneration + 1
        entryCreationKeyState.activeListingCacheContext = listingContext
        if not _PublishPendingEntryCreationKeyLevelCache(listingContext) then
            _ClearEntryCreationKeyLevelCache("stale-after-entry-update")
        end
        entryCreationKeyState.activeListingMaybeChanged = false
        return true
    end

    entryCreationKeyState.activeListingCacheContext = listingContext
    if entryCreationKeyState.pendingEntryCreationKeyLevelCache then
        _PublishPendingEntryCreationKeyLevelCache(listingContext)
    end
    entryCreationKeyState.activeListingMaybeChanged = false
    return false
end

local function _RememberEntryCreationKeystoneLevel(panel)
    if not (ApplicantScoutDB and ApplicantScoutDB.enabled) then return false end
    -- List Group is our same-activity submit signal. The clean ticker
    -- validates the live entry before using the captured key level.
    entryCreationKeyState.activeListingMaybeChanged = true
    if not panel then return false end

    local activityID = panel.selectedActivity
    if IsSecretValue(activityID) then return false end
    activityID = math.floor(SafeNumber(activityID, 0))
    if activityID <= 0 then return false end

    local activityInfo = nil
    activityInfo = entryCreationKeyState.ReadActivityInfoTable(activityID)
    if not activityInfo then return false end
    local isMythicPlusActivity = activityInfo.isMythicPlusActivity
    if IsSecretValue(isMythicPlusActivity)
       or IsSecretValue(activityInfo.categoryID) then
        return false
    end
    if isMythicPlusActivity ~= true
       and math.floor(SafeNumber(activityInfo.categoryID, 0)) ~= 2 then
        return false
    end

    local nameText = _ReadCleanWidgetText(panel.Name)
    local commentText = _ReadCleanWidgetText(panel.Description)
    local keyLevel = _ExtractKeystoneLevelFromShortKeyText(nameText)
    if keyLevel == 0 then
        keyLevel = _ExtractKeystoneLevelFromText(commentText)
    end
    local questID = math.floor(SafeNumber(panel.questID, 0))
    if keyLevel == 0 then
        _ClearEntryCreationKeystoneLevelCache(activityID, questID)
        return false
    end

    entryCreationKeyState.pendingEntryCreationKeyLevelCache = {
        activityID = activityID,
        questID = questID,
        keyLevel = keyLevel,
        at = GetTime and GetTime() or 0,
    }
    if ApplicantScoutDB and ApplicantScoutDB.debug then
        print("|cff999999[APS-debug]|r LFG submitted key captured: +" .. tostring(keyLevel))
    end
    return true
end

local function _HookEntryCreationKeyCapture(panel)
    if not panel or lfgEntryCreationKeyCaptureHooked[panel] then return end
    lfgEntryCreationKeyCaptureHooked[panel] = true

    local button = panel.ListGroupButton
    if button and type(button.HookScript) == "function" then
        button:HookScript("OnClick", function()
            _RememberEntryCreationKeystoneLevel(panel)
        end)
    end
end

local function _ApplicationViewerTextCandidates(viewer)
    return {
        { label = "EntryName", fontString = viewer.EntryName },
        {
            label = "DescriptionFrame.Text",
            fontString = viewer.DescriptionFrame and viewer.DescriptionFrame.Text,
        },
    }
end

local function _GetVisibleApplicationViewerKeystoneLevel()
    local lfgFrame = _G.LFGListFrame
    local viewer = lfgFrame and lfgFrame.ApplicationViewer
    if not viewer then return 0 end
    if type(viewer.IsShown) == "function" and not viewer:IsShown() then return 0 end

    for _, candidate in ipairs(_ApplicationViewerTextCandidates(viewer)) do
        local fontString = candidate.fontString
        if fontString and type(fontString.GetText) == "function" then
            local ok, text = pcall(fontString.GetText, fontString)
            if ok and not IsSecretValue(text) then
                local keyLevel = _ExtractKeystoneLevelFromShortKeyText(text)
                if keyLevel > 0 then
                    return keyLevel
                end
            end
        end
    end
    return 0
end

local function _GetVisibleApplicationViewerKeystoneDiagnostics()
    local lines = {}
    local lfgFrame = _G.LFGListFrame
    local viewer = lfgFrame and lfgFrame.ApplicationViewer
    lines[#lines + 1] = "  visibleFrame.viewer: " .. tostring(viewer ~= nil)
    if not viewer then return lines end

    local shown = "n/a"
    if type(viewer.IsShown) == "function" then
        local ok, result = pcall(viewer.IsShown, viewer)
        shown = ok and tostring(result) or "<error>"
    end
    lines[#lines + 1] = "  visibleFrame.viewerShown: " .. shown

    for _, candidate in ipairs(_ApplicationViewerTextCandidates(viewer)) do
        local label = candidate.label
        local fontString = candidate.fontString
        if fontString and type(fontString.GetText) == "function" then
            local ok, text = pcall(fontString.GetText, fontString)
            if ok then
                local isSecret = IsSecretValue(text)
                local keyLevel = isSecret and 0 or _ExtractKeystoneLevelFromShortKeyText(text)
                lines[#lines + 1] = "  visibleFrame." .. label
                    .. ": " .. SafeDiag(text)
                    .. " secret=" .. tostring(isSecret)
                    .. " key=" .. tostring(keyLevel)
            else
                lines[#lines + 1] = "  visibleFrame." .. label .. ": <error>"
            end
        else
            lines[#lines + 1] = "  visibleFrame." .. label .. ": nil"
        end
    end
    return lines
end

local function _GetActivityInfoForListing(activityID, questID)
    activityID = math.floor(SafeNumber(activityID, 0))
    if activityID <= 0 then return nil end
    questID = math.floor(SafeNumber(questID, 0))
    if questID > 0 then
        local info = entryCreationKeyState.ReadActivityInfoTable(
            activityID,
            questID
        )
        if info then return info end
    end
    return entryCreationKeyState.ReadActivityInfoTable(activityID)
end

local function _ActivityInfoListingName(activityInfo)
    activityInfo = SafeTable(activityInfo)
    if not activityInfo then return "?" end
    local shortName = SafeStr(activityInfo.shortName, "?")
    if shortName ~= "" and shortName ~= "?" then
        return shortName
    end
    local fullName = SafeStr(activityInfo.fullName, "?")
    return (fullName ~= "" and fullName) or "?"
end

entryCreationKeyState.ListingAllowsKeystoneTarget = function(activityInfo)
    if not activityInfo or SafeNumber(activityInfo.categoryID, 0) ~= 2 then
        return false
    end
    local isMythicPlus = activityInfo.isMythicPlusActivity
    local flagReadable = not IsSecretValue(isMythicPlus)
    if flagReadable and isMythicPlus == false then return false end
    local difficultyID = SafeNumber(activityInfo.difficultyID, 0)
    return difficultyID == 8 or (difficultyID == 0 and flagReadable and isMythicPlus == true)
end

entryCreationKeyState.IsGenericKeystoneListing = function(activityInfo, dungeonName)
    local mapID = SafeNumber(activityInfo.mapID, -1)
    return mapID == 0 or (mapID < 0 and dungeonName == "Mythic+")
end

entryCreationKeyState.LeaderKeystoneMatchesListing = function(leaderKeystone, activityInfo, dungeonName)
    if not leaderKeystone or leaderKeystone.level <= 0 then return false end
    if entryCreationKeyState.IsGenericKeystoneListing(activityInfo, dungeonName) then
        return true
    end

    local mapID = SafeNumber(activityInfo.mapID, 0)
    local getMapInfo = C_ChallengeMode and C_ChallengeMode.GetMapUIInfo
    if mapID <= 0 or type(getMapInfo) ~= "function" then return false end
    -- LibKeystone reports a challenge map ID. Group Finder reports a map ID.
    local ok, _, _, _, _, _, leaderMapID = pcall(getMapInfo, leaderKeystone.challengeMapID)
    return ok and SafeNumber(leaderMapID, 0) == mapID
end

local function _GetOwnedKeystoneListingInfo()
    if not (C_LFGList and C_LFGList.GetOwnedKeystoneActivityAndGroupAndLevel) then
        return 0, 0, 0, nil
    end
    local ok, ownedActivityID, ownedGroupID, ownedLevel = pcall(
        C_LFGList.GetOwnedKeystoneActivityAndGroupAndLevel
    )
    if not ok then return 0, 0, 0, nil end
    ownedActivityID = math.floor(SafeNumber(ownedActivityID, 0))
    ownedGroupID = math.floor(SafeNumber(ownedGroupID, 0))
    ownedLevel = _NormalizeKeystoneLevel(ownedLevel)
    local ownedInfo = nil
    if ownedActivityID > 0 then
        ownedInfo = _GetActivityInfoForListing(ownedActivityID, 0)
    end
    return ownedActivityID, ownedGroupID, ownedLevel, ownedInfo
end

entryCreationKeyState.CanUseOwnedKeystoneForListingFallback = function()
    -- Secret-safety: clean false stays solo (owned key usable); unknown
    -- group state fails closed (no fallback) instead of assuming solo.
    local grouped = entryCreationKeyState.CleanUnitAPIBoolean(IsInGroup)
    if grouped == false then return true end
    if grouped ~= true then return false end
    if entryCreationKeyState.CleanUnitIsGroupLeader("player") == true then return true end
    return false
end

local function _GetListingKeystoneLevel(activityID, questID, listingName, listingComment, activityInfo)
    -- WARNING: C_LFGList.GetKeystoneForActivity can report the host's owned
    -- key for this dungeon instead of the active posted listing level.
    local keyLevel = _ExtractKeystoneLevelFromShortKeyText(listingName)
    if keyLevel == 0 then
        keyLevel = _ExtractKeystoneLevelFromText(listingComment)
    end
    if keyLevel == 0 then
        keyLevel = _GetVisibleApplicationViewerKeystoneLevel()
    end
    if keyLevel == 0 then
        keyLevel = _GetCachedEntryCreationKeystoneLevel(activityID, questID)
    end
    activityInfo = SafeTable(activityInfo)
    if keyLevel == 0 and activityInfo then
        local activityShortName = SafeStr(activityInfo.shortName, "")
        keyLevel = _ExtractKeystoneLevelFromText(activityShortName)
    end
    if keyLevel == 0 and activityInfo then
        local activityFullName = SafeStr(activityInfo.fullName, "")
        keyLevel = _ExtractKeystoneLevelFromText(activityFullName)
    end
    return keyLevel
end

local function _RaiderIODungeonMatchesActivity(dungeon, listingActivityID)
    dungeon = SafeTable(dungeon)
    listingActivityID = math.floor(SafeNumber(listingActivityID, 0))
    if not dungeon or listingActivityID <= 0 then return false end

    local lfdActivityIDs = SafeTable(dungeon.lfd_activity_ids)
    if lfdActivityIDs then
        for _, rawActivityID in ipairs(lfdActivityIDs) do
            if math.floor(SafeNumber(rawActivityID, 0)) == listingActivityID then
                return true
            end
        end
    end

    return math.floor(SafeNumber(dungeon.keystone_instance, 0)) == listingActivityID
end

local function _EmptyRaiderIOMPlusSummary(currentScore, mainScore)
    return {
        currentScore = _ClampUInt16(currentScore),
        mainScore = _ClampUInt16(mainScore),
        hasProfile = false,
        bestKey = 0,
        bestDungeonKey = 0,
        timedAtOrAbove = 0,
        timedAtOrAboveMinus1 = 0,
        timedAtOrAboveMinus2 = 0,
        completedAtOrAboveMinus1 = 0,
        dungeonCount = 0,
    }
end

local function _RaiderIOProfileLookupNameFromCleanName(memberName, playerRealm)
    if memberName == "" or memberName == "?" or memberName:find("-", 1, true) then
        return memberName
    end
    if playerRealm == nil then
        -- Secret-safety: this lookup runs on the snapshot hot path. The raw
        -- UnitFullName("player") read is pcall-guarded and SafeStr-cleaned so
        -- a combat-secret or failing API cannot taint the transport.
        local okPlayer, _, resolvedRealm = pcall(function()
            return UnitFullName("player")
        end)
        playerRealm = (okPlayer and SafeStr(resolvedRealm, "")) or ""
    end
    if playerRealm == "" then return memberName end
    -- WHY: LFG may emit same-realm applicants as bare "Name"; RaiderIO profile
    -- lookups need the realm-qualified key to expose per-dungeon history.
    return memberName .. "-" .. playerRealm
end

local function _GetRaiderIOMPlusSummaryForCleanName(memberName, listingActivityID, targetKey)
    -- RaiderIO is optional. Callers pass only a SafeStr-cleaned applicant name:
    -- the raw LFG name can be secret-tagged, and RaiderIO's public API performs
    -- string parsing internally.
    if memberName == "" or memberName == "?" then
        return entryCreationKeyState.emptyRaiderIOMPlusSummary
    end
    local rio = SafeTable(_G.RaiderIO)
    if not rio or type(rio.GetProfile) ~= "function" then
        return entryCreationKeyState.emptyRaiderIOMPlusSummary
    end

    listingActivityID = math.floor(SafeNumber(listingActivityID, 0))
    targetKey = _NormalizeKeystoneLevel(targetKey)
    local rioSummaryCache = entryCreationKeyState.rioMPlusSummaryCache
    if not rioSummaryCache then
        rioSummaryCache = {}
        entryCreationKeyState.rioMPlusSummaryCache = rioSummaryCache
    end
    local cacheKey = memberName .. "\031" .. tostring(listingActivityID)
        .. "\031" .. tostring(targetKey)
    local cachedSummary = rioSummaryCache[cacheKey]
    if cachedSummary then return cachedSummary end

    local ok, profile = pcall(rio.GetProfile, memberName)
    if not ok or IsSecretValue(profile) then
        return entryCreationKeyState.emptyRaiderIOMPlusSummary
    end
    profile = SafeTable(profile)
    if not profile then return entryCreationKeyState.emptyRaiderIOMPlusSummary end
    local function StoreRaiderIOSummary(summary)
        rioSummaryCache[cacheKey] = summary
        return summary
    end

    local keystoneProfile = SafeTable(profile.mythicKeystoneProfile)
    if not keystoneProfile then
        return StoreRaiderIOSummary(entryCreationKeyState.emptyRaiderIOMPlusSummary)
    end
    if IsSecretValue(keystoneProfile.blocked) or keystoneProfile.blocked then
        return StoreRaiderIOSummary(entryCreationKeyState.emptyRaiderIOMPlusSummary)
    end

    local current = SafeTable(keystoneProfile.mplusCurrent)
    local currentScore = keystoneProfile.currentScore
    if current then
        currentScore = current.score
    end
    local mainCurrent = SafeTable(keystoneProfile.mplusMainCurrent)
    local mainScore = keystoneProfile.mainCurrentScore
    if mainCurrent then
        mainScore = mainCurrent.score
    end
    local summary = _EmptyRaiderIOMPlusSummary(currentScore, mainScore)

    local sortedDungeons = SafeTable(keystoneProfile.sortedDungeons)
    if not sortedDungeons then return StoreRaiderIOSummary(summary) end

    local targetMinus1 = targetKey > 0 and math.max(2, targetKey - 1) or 0
    local targetMinus2 = targetKey > 0 and math.max(2, targetKey - 2) or 0
    summary.hasProfile = true

    for _, sortedDungeon in ipairs(sortedDungeons) do
        local entry = SafeTable(sortedDungeon)
        if entry then
            local keyLevel = _NormalizeKeystoneLevel(entry.level)
            if keyLevel > 0 then
                local chests = math.floor(SafeNumber(entry.chests, 0))
                local timed = chests > 0
                local dungeon = SafeTable(entry.dungeon)
                summary.dungeonCount = summary.dungeonCount + 1
                if timed and keyLevel > summary.bestKey then
                    summary.bestKey = keyLevel
                end
                if timed
                   and _RaiderIODungeonMatchesActivity(dungeon, listingActivityID)
                   and keyLevel > summary.bestDungeonKey then
                    summary.bestDungeonKey = keyLevel
                end
                if targetKey > 0 and timed and keyLevel >= targetKey then
                    summary.timedAtOrAbove = summary.timedAtOrAbove + 1
                end
                if targetMinus1 > 0 then
                    if timed and keyLevel >= targetMinus1 then
                        summary.timedAtOrAboveMinus1 =
                            summary.timedAtOrAboveMinus1 + 1
                    end
                    if keyLevel >= targetMinus1 then
                        summary.completedAtOrAboveMinus1 =
                            summary.completedAtOrAboveMinus1 + 1
                    end
                end
                if targetMinus2 > 0 and timed and keyLevel >= targetMinus2 then
                    summary.timedAtOrAboveMinus2 =
                        summary.timedAtOrAboveMinus2 + 1
                end
            end
        end
    end

    summary.bestKey = _ClampUInt8(summary.bestKey)
    summary.bestDungeonKey = _ClampUInt8(summary.bestDungeonKey)
    summary.timedAtOrAbove = _ClampUInt8(summary.timedAtOrAbove)
    summary.timedAtOrAboveMinus1 = _ClampUInt8(summary.timedAtOrAboveMinus1)
    summary.timedAtOrAboveMinus2 = _ClampUInt8(summary.timedAtOrAboveMinus2)
    summary.completedAtOrAboveMinus1 =
        _ClampUInt8(summary.completedAtOrAboveMinus1)
    summary.dungeonCount = _ClampUInt8(summary.dungeonCount)
    return StoreRaiderIOSummary(summary)
end

entryCreationKeyState.AppendRaiderIOMPlusSummary = function(out, summary)
    table.insert(out, _Uint16BE(summary.mainScore))
    table.insert(out, string.char(summary.hasProfile and 1 or 0))
    table.insert(out, string.char(summary.bestKey))
    table.insert(out, string.char(summary.bestDungeonKey))
    table.insert(out, string.char(summary.timedAtOrAbove))
    table.insert(out, string.char(summary.timedAtOrAboveMinus1))
    table.insert(out, string.char(summary.timedAtOrAboveMinus2))
    table.insert(out, string.char(summary.completedAtOrAboveMinus1))
    table.insert(out, string.char(summary.dungeonCount))
end

local function _IsPlaceholderCleanUnitName(name)
    local sep = name:find("-", 1, true)
    local base = sep and name:sub(1, sep - 1) or name
    if base == "" or base == "?" then return true end
    local unknownObject = entryCreationKeyState.cleanUnknownObjectLabel
    if unknownObject == nil and type(_G.UNKNOWNOBJECT) == "string" then
        unknownObject = SafeStr(_G.UNKNOWNOBJECT, "")
        entryCreationKeyState.cleanUnknownObjectLabel = unknownObject
    end
    if unknownObject ~= "" and base == unknownObject then return true end
    local unknown = entryCreationKeyState.cleanUnknownLabel
    if unknown == nil and type(_G.UNKNOWN) == "string" then
        unknown = SafeStr(_G.UNKNOWN, "")
        entryCreationKeyState.cleanUnknownLabel = unknown
    end
    if unknown ~= "" and base == unknown then return true end
    return base == "Unknown" or base == "UNKNOWN" or base == "UNKNOWNOBJECT"
end

local function _UnitFullNameForTransport(unit, fallbackRealm)
    -- readsClean tracks whether at least one identity API returned a clean
    -- (non-secret) result. Only clean reads can establish placeholder
    -- evidence; failing or secret reads stay "unknown" so both share
    -- identical fail-closed bytes downstream.
    local name, realm, readsClean = "", "", false
    if UnitFullName then
        local ok, unitName, unitRealm = pcall(UnitFullName, unit)
        if ok and not IsSecretValue(unitName) and not IsSecretValue(unitRealm) then
            name = SafeStr(unitName, "")
            realm = SafeStr(unitRealm, "")
            readsClean = true
        end
    end
    if name == "" and GetUnitName then
        local ok, unitName = pcall(GetUnitName, unit, true)
        if ok and not IsSecretValue(unitName) then
            name = SafeStr(unitName, "")
            readsClean = true
        end
    end
    if name == "" then
        if readsClean then return "", "placeholder" end
        return "", "unknown"
    end
    -- Second return is the resolution reason ("ok", "placeholder",
    -- "unknown"). Single-value callers ignore it; the roster builder uses it
    -- to subtract stable placeholder/offline rows from its expected count
    -- while keeping secret/failed reads incomplete (withheld).
    if _IsPlaceholderCleanUnitName(name) then return "", "placeholder" end
    if name:find("-", 1, true) then return name, "ok" end
    if realm == "" then
        if fallbackRealm ~= nil then
            -- Hoisted caller realm: already SafeStr-cleaned, so no new API
            -- read can taint this path. "" means the host realm is unknown.
            realm = SafeStr(fallbackRealm, "")
        elseif UnitFullName then
            local okPlayer, _playerName, playerRealm = pcall(UnitFullName, "player")
            if okPlayer then realm = SafeStr(playerRealm, "") end
        end
    end
    if realm ~= "" then return name .. "-" .. realm, "ok" end
    return name, "ok"
end

local function _UnitClassIDForRoster(unit)
    if not UnitClass then return 0 end
    local ok, _localized, classToken, classID = pcall(UnitClass, unit)
    if not ok then return 0 end
    classID = math.floor(SafeNumber(classID, 0))
    if classID > 0 then return classID end
    classToken = SafeEnumKey(classToken, "")
    return CLASS_NAME_TO_ID[classToken] or 0
end

local rosterInspectSpecByGUID = {}
local rosterInspectPendingGUID = nil
local rosterInspectLastRequestTime = 0
local ROSTER_INSPECT_THROTTLE_S = 1.0
local ROSTER_INSPECT_TIMEOUT_S = 4.0

local function _UnitExistsForRoster(unit)
    if unit == "player" then return true end
    local exists = entryCreationKeyState.CleanUnitAPIBoolean(UnitExists, unit)
    if exists == nil then
        entryCreationKeyState.NoteRosterIdentityReadUnknown("unit-exists-unknown")
    end
    return exists == true
end

local function _UnitIsSelfForRoster(unit)
    if unit == "player" then return true end
    return entryCreationKeyState.CleanUnitAPIBoolean(UnitIsUnit, unit, "player") == true
end

local function _ForEachRosterUnit(callback)
    if type(callback) ~= "function" then return end
    -- Secret-safety: raw GetNumGroupMembers()/IsInRaid() can raise or return
    -- secret values in combat. Unknown size or raid state iterates nothing;
    -- callers already treat zero visits as incomplete via expected counts.
    local groupCount = entryCreationKeyState.CleanGroupMemberCount()
    if groupCount == nil or groupCount <= 0 then return end

    local inRaid = entryCreationKeyState.CleanUnitAPIBoolean(IsInRaid)
    if inRaid == nil then return end
    if inRaid == true then
        if groupCount > 40 then groupCount = 40 end
        for i = 1, groupCount do
            if callback("raid" .. i) then return end
        end
        return
    end

    if callback("player") then return end
    for i = 1, 4 do
        local unit = "party" .. i
        if _UnitExistsForRoster(unit) and callback(unit) then return end
    end
end

local function _FindRosterUnitByGUID(guid)
    guid = SafeStr(guid, "")
    if guid == "" then return nil end
    local found = nil
    _ForEachRosterUnit(function(unit)
        if entryCreationKeyState.UnitGUIDForRoster(unit) == guid then
            found = unit
            return true
        end
        return false
    end)
    return found
end

entryCreationKeyState.ReleaseOwnedRosterInspect = function()
    if not rosterInspectPendingGUID then return false end
    rosterInspectPendingGUID = nil
    if ClearInspectPlayer then pcall(ClearInspectPlayer) end
    return true
end

entryCreationKeyState.RecordOwnedRosterInspectTimeout = function(now)
    local guid = rosterInspectPendingGUID
    entryCreationKeyState.ReleaseOwnedRosterInspect()
    entryCreationKeyState.MarkRosterInspectAttemptFailed(guid, now)
end

entryCreationKeyState.ClearRosterInspectDataForGUID = function(guid)
    guid = SafeStr(guid, "")
    if guid == "" then return end
    rosterInspectSpecByGUID[guid] = nil
    entryCreationKeyState.rosterInspectIlvlByGUID[guid] = nil
    if rosterInspectPendingGUID == guid then
        entryCreationKeyState.ReleaseOwnedRosterInspect()
    end
    entryCreationKeyState.ClearRosterInspectFailureForGUID(guid)
end

entryCreationKeyState.ResetRosterInspectDataCache = function()
    rosterInspectSpecByGUID = {}
    entryCreationKeyState.rosterInspectIlvlByGUID = {}
    entryCreationKeyState.rosterInspectKnownGUIDs = {}
    entryCreationKeyState.ReleaseOwnedRosterInspect()
end

entryCreationKeyState.ReconcileRosterInspectMembership = function()
    local currentGUIDs = {}
    local expectedCount = entryCreationKeyState.CleanGroupMemberCount()
    local visitedCount = 0
    local complete = true
    _ForEachRosterUnit(function(unit)
        visitedCount = visitedCount + 1
        local guid = entryCreationKeyState.UnitGUIDForRoster(unit)
        if guid == "" or currentGUIDs[guid] then
            complete = false
        else
            currentGUIDs[guid] = true
        end
        return false
    end)
    if visitedCount ~= expectedCount then complete = false end

    if not complete then
        -- A secret/unavailable unit identity makes selective reconciliation
        -- unsafe. Prefer fresh inspection work over emitting stale member data.
        entryCreationKeyState.ResetRosterInspectDataCache()
        entryCreationKeyState.ClearRosterInspectFailureState()
    else
        for guid in pairs(entryCreationKeyState.rosterInspectKnownGUIDs) do
            if not currentGUIDs[guid] then
                entryCreationKeyState.ClearRosterInspectDataForGUID(guid)
            end
        end
    end
    entryCreationKeyState.rosterInspectKnownGUIDs = currentGUIDs
    return complete
end

local function _InvalidateRosterSpecCacheForUnit(unit)
    local guid = entryCreationKeyState.UnitGUIDForRoster(unit)
    if guid ~= "" then
        entryCreationKeyState.ClearRosterInspectDataForGUID(guid)
        return
    end
    entryCreationKeyState.ResetRosterInspectDataCache()
    entryCreationKeyState.ClearRosterInspectFailureState()
end

local function _MaybeRequestRosterInspect(unit, guid, isSelf)
    if not (NotifyInspect and CanInspect) then return false, "api" end
    if isSelf == nil then isSelf = _UnitIsSelfForRoster(unit) end
    if isSelf then return false, "self" end
    guid = SafeStr(guid, "")
    if guid == "" then return false, "guid" end
    if entryCreationKeyState.RosterUnitHasResolvedInspectData(unit, guid, isSelf) then
        return false, "cached"
    end

    local now = GetTime and GetTime() or 0
    if entryCreationKeyState.RosterInspectRetryBlocked(guid, now) then
        return false, "retry-budget"
    end
    if rosterInspectPendingGUID == guid
       and (now - rosterInspectLastRequestTime) < ROSTER_INSPECT_TIMEOUT_S then
        return false, "pending"
    end
    if rosterInspectPendingGUID
       and rosterInspectPendingGUID ~= guid
       and (now - rosterInspectLastRequestTime) < ROSTER_INSPECT_TIMEOUT_S then
        return false, "pending"
    end
    if rosterInspectPendingGUID then
        -- Raid rows request inspection without waiting on the party batch.
        -- Retire and charge the previous request before replacing its owner.
        local retryingTimedOutGUID = rosterInspectPendingGUID == guid
        entryCreationKeyState.RecordOwnedRosterInspectTimeout(now)
        if retryingTimedOutGUID then return false, "retry-budget" end
    end
    if (now - rosterInspectLastRequestTime) < ROSTER_INSPECT_THROTTLE_S then
        return false, "throttle"
    end
    -- Secret-safety: NotifyInspect is protected. Unknown combat state fails
    -- closed to the combat-deferral path (the caller arms bounded retry),
    -- exactly like a clean combat lockdown.
    if entryCreationKeyState.CleanUnitAPIBoolean(InCombatLockdown) ~= false then
        return false, "combat"
    end

    if entryCreationKeyState.CleanUnitAPIBoolean(CanInspect, unit) ~= true then
        if entryCreationKeyState.CleanUnitAPIBoolean(IsInRaid) == false then
            entryCreationKeyState.MarkRosterInspectAttemptFailed(guid, now)
        else
            -- An out-of-range raid member can become inspectable later. Limit
            -- readiness polling without charging a request that never began.
            entryCreationKeyState.rosterInspectRetryAfterByGUID[guid] =
                now + entryCreationKeyState.ROSTER_INSPECT_RETRY_COOLDOWN_S
        end
        return false, "uninspectable"
    end
    local ok = pcall(NotifyInspect, unit)
    if ok then
        rosterInspectPendingGUID = guid
        rosterInspectLastRequestTime = now
        return true, "requested"
    end
    entryCreationKeyState.MarkRosterInspectAttemptFailed(guid, now)
    return false, "notify"
end

-- WARNING: keep these as entryCreationKeyState fields instead of new top-level
-- locals; this large Lua 5.1 file is already at local/upvalue limits.
entryCreationKeyState.rosterInspectBatchDirtyPending = false
entryCreationKeyState.rosterInspectBatchSkippedGUIDs = nil
-- WHY: batch state is cleared after each partial snapshot, so unresolved GUID
-- budgets must live for the whole listing session or every poll retries forever.
entryCreationKeyState.rosterInspectFailuresByGUID = {}
entryCreationKeyState.rosterInspectRetryAfterByGUID = {}
entryCreationKeyState.rosterInspectExhaustedGUIDs = {}
entryCreationKeyState.rosterInspectBatchRetryToken = 0
entryCreationKeyState.rosterInspectBatchRetryDeadline = nil
entryCreationKeyState.rosterInspectBatchRetrySessionGen = nil
entryCreationKeyState.rosterInspectBatchCombatDeferred = false
entryCreationKeyState.rosterInspectBatchLastBlockReason = nil
entryCreationKeyState.CachedRosterInspectItemLevel = function(guid)
    guid = SafeStr(guid, "")
    if guid == "" then return 0 end
    return _ClampUInt16(SafeRoundedNumber(entryCreationKeyState.rosterInspectIlvlByGUID[guid], 0))
end
entryCreationKeyState.ReadRosterInspectItemLevel = function(unit)
    if not (C_PaperDollInfo and type(C_PaperDollInfo.GetInspectItemLevel) == "function") then
        return 0
    end
    local ok, ilvl = pcall(C_PaperDollInfo.GetInspectItemLevel, unit)
    if not ok or IsSecretValue(ilvl) then return 0 end
    return _ClampUInt16(SafeRoundedNumber(ilvl, 0))
end
entryCreationKeyState.RosterUnitHasResolvedInspectData = function(unit, guid, isSelf)
    if isSelf == nil then isSelf = _UnitIsSelfForRoster(unit) end
    if isSelf then return true end
    guid = SafeStr(guid, "")
    if guid == "" then return false end

    local hasSpec = false
    local cachedSpecID = _ClampUInt16(SafeNumber(rosterInspectSpecByGUID[guid], 0))
    if cachedSpecID > 0 then
        hasSpec = true
    elseif GetInspectSpecialization then
        local ok, specID = pcall(GetInspectSpecialization, unit)
        specID = ok and _ClampUInt16(SafeNumber(specID, 0)) or 0
        if specID > 0 then
            rosterInspectSpecByGUID[guid] = specID
            hasSpec = true
        end
    end

    local hasIlvl = true
    if C_PaperDollInfo and type(C_PaperDollInfo.GetInspectItemLevel) == "function" then
        hasIlvl = entryCreationKeyState.CachedRosterInspectItemLevel(guid) > 0
        if not hasIlvl then
            local ilvl = entryCreationKeyState.ReadRosterInspectItemLevel(unit)
            if ilvl > 0 then
                entryCreationKeyState.rosterInspectIlvlByGUID[guid] = ilvl
                hasIlvl = true
            end
        end
    end

    local resolved = hasSpec and hasIlvl
    if resolved then
        entryCreationKeyState.ClearRosterInspectFailureForGUID(guid)
    end
    return resolved
end
entryCreationKeyState.ClearRosterInspectFailureForGUID = function(guid)
    guid = SafeStr(guid, "")
    if guid == "" then return end
    entryCreationKeyState.rosterInspectFailuresByGUID[guid] = nil
    entryCreationKeyState.rosterInspectRetryAfterByGUID[guid] = nil
    entryCreationKeyState.rosterInspectExhaustedGUIDs[guid] = nil
end
entryCreationKeyState.ClearRosterInspectFailureState = function()
    entryCreationKeyState.rosterInspectFailuresByGUID = {}
    entryCreationKeyState.rosterInspectRetryAfterByGUID = {}
    entryCreationKeyState.rosterInspectExhaustedGUIDs = {}
end
entryCreationKeyState.MarkRosterInspectAttemptFailed = function(guid, now)
    guid = SafeStr(guid, "")
    if guid == "" then return 0 end
    now = SafeNumber(now, 0)
    local failureCount = math.floor(SafeNumber(
        entryCreationKeyState.rosterInspectFailuresByGUID[guid],
        0
    )) + 1
    entryCreationKeyState.rosterInspectFailuresByGUID[guid] = failureCount
    if failureCount >= entryCreationKeyState.ROSTER_INSPECT_MAX_TIMEOUTS_PER_SESSION then
        entryCreationKeyState.rosterInspectRetryAfterByGUID[guid] = nil
        entryCreationKeyState.rosterInspectExhaustedGUIDs[guid] = true
    else
        entryCreationKeyState.rosterInspectRetryAfterByGUID[guid] =
            now + entryCreationKeyState.ROSTER_INSPECT_RETRY_COOLDOWN_S
    end
    return failureCount
end
entryCreationKeyState.RosterInspectRetryBlocked = function(guid, now)
    guid = SafeStr(guid, "")
    if guid == "" then return true end
    if entryCreationKeyState.rosterInspectExhaustedGUIDs[guid] then return true end
    local retryAfter = SafeNumber(
        entryCreationKeyState.rosterInspectRetryAfterByGUID[guid],
        0
    )
    if retryAfter <= 0 then return false end
    now = SafeNumber(now, 0)
    if now < retryAfter then return true end
    entryCreationKeyState.rosterInspectRetryAfterByGUID[guid] = nil
    return false
end
entryCreationKeyState.ClearRosterInspectBatchState = function()
    entryCreationKeyState.rosterInspectBatchDirtyPending = false
    entryCreationKeyState.rosterInspectBatchSkippedGUIDs = nil
    entryCreationKeyState.rosterInspectBatchCombatDeferred = false
    entryCreationKeyState.rosterInspectBatchLastBlockReason = nil
    entryCreationKeyState.rosterInspectBatchRetryDeadline = nil
    entryCreationKeyState.rosterInspectBatchRetrySessionGen = nil
    entryCreationKeyState.rosterInspectBatchRetryToken =
        (entryCreationKeyState.rosterInspectBatchRetryToken or 0) + 1
    entryCreationKeyState.ReleaseOwnedRosterInspect()
end
entryCreationKeyState.ClearRosterLoadRetryState = function()
    entryCreationKeyState.rosterLoadRetryDeadline = nil
    entryCreationKeyState.rosterLoadRetrySessionGen = nil
    entryCreationKeyState.rosterLoadRetryAttempt = 0
    entryCreationKeyState.rosterLoadRetryReady = true
    entryCreationKeyState.rosterLoadRetryExhausted = false
    entryCreationKeyState.rosterLoadRetryToken =
        (entryCreationKeyState.rosterLoadRetryToken or 0) + 1
end
entryCreationKeyState.ShouldAttemptRosterLoad = function()
    return entryCreationKeyState.rosterLoadRetryReady == true
        and not entryCreationKeyState.rosterLoadRetryExhausted
end
entryCreationKeyState.ClearRosterCompositionChanged = function()
    entryCreationKeyState.rosterChangedSinceLastPayload = false
    entryCreationKeyState.rosterChangePreflightDeadline = nil
    entryCreationKeyState.rosterChangePreflightToken =
        (entryCreationKeyState.rosterChangePreflightToken or 0) + 1
end
entryCreationKeyState.MarkRosterCompositionChanged = function()
    -- A real roster event is new evidence. Cancel any stale timer/exhaustion so
    -- the next clean transport tick gets one fresh bounded attempt immediately.
    entryCreationKeyState.ClearRosterLoadRetryState()
    entryCreationKeyState.rosterChangedSinceLastPayload = true
    entryCreationKeyState.transportDirtyGeneration =
        (entryCreationKeyState.transportDirtyGeneration or 0) + 1
    local now = GetTime and GetTime() or 0
    local delay = entryCreationKeyState.ROSTER_CHANGE_PREFLIGHT_DEADLINE_S
    entryCreationKeyState.rosterChangePreflightDeadline = now + delay
    entryCreationKeyState.rosterChangePreflightToken =
        (entryCreationKeyState.rosterChangePreflightToken or 0) + 1
    local retryToken = entryCreationKeyState.rosterChangePreflightToken
    local retrySessionGen = sessionGen
    if C_Timer and C_Timer.After then
        C_Timer.After(delay, function()
            if retryToken ~= entryCreationKeyState.rosterChangePreflightToken then
                return
            end
            if retrySessionGen ~= sessionGen then return end
            if not entryCreationKeyState.rosterChangedSinceLastPayload then return end
            if not (ApplicantScoutDB and ApplicantScoutDB.enabled) then return end
            if not isSessionActive then return end
            pendingShotDirty = true
            MarkDirty("rosterdeadline")
        end)
    end
end
entryCreationKeyState.ShouldDeferRosterChangeForPreflight = function()
    if not entryCreationKeyState.rosterChangedSinceLastPayload then return true end
    local deadline = entryCreationKeyState.rosterChangePreflightDeadline
    if not deadline then return false end
    local now = GetTime and GetTime() or 0
    return now < deadline
end
entryCreationKeyState.CountRosterInspectBatch = function()
    -- Counts only (GUID keys never leave as values). Shared by the chat
    -- diagnostics below and the selftest export so both read one source.
    local skipped, cooling, exhausted = 0, 0, 0
    if entryCreationKeyState.rosterInspectBatchSkippedGUIDs then
        for _ in pairs(entryCreationKeyState.rosterInspectBatchSkippedGUIDs) do
            skipped = skipped + 1
        end
    end
    for _, retryAfter in pairs(entryCreationKeyState.rosterInspectRetryAfterByGUID) do
        if SafeNumber(retryAfter, 0) > GetTime() then
            cooling = cooling + 1
        end
    end
    for _ in pairs(entryCreationKeyState.rosterInspectExhaustedGUIDs) do
        exhausted = exhausted + 1
    end
    return skipped, cooling, exhausted
end
entryCreationKeyState.PrintRosterInspectBatchDiagnostics = function(output)
    local print = output or print
    local skippedInspectCount, inspectCooldownCount, exhaustedInspectCount =
        entryCreationKeyState.CountRosterInspectBatch()
    local pendingInspectAge = "n/a"
    if rosterInspectPendingGUID and rosterInspectLastRequestTime > 0 then
        pendingInspectAge = string.format("%.1fs", GetTime() - rosterInspectLastRequestTime)
    end
    local retryText = "no"
    if entryCreationKeyState.rosterInspectBatchRetryDeadline then
        retryText = string.format(
            "yes (%.2fs)",
            math.max(0, entryCreationKeyState.rosterInspectBatchRetryDeadline - GetTime())
        )
    end
    local loadRetryText = "no"
    if entryCreationKeyState.rosterLoadRetryDeadline then
        loadRetryText = string.format(
            "yes (%.2fs)",
            math.max(0, entryCreationKeyState.rosterLoadRetryDeadline - GetTime())
        )
    end
    print("  roster inspect batch:")
    print("    batch pending: "
          .. tostring(entryCreationKeyState.rosterInspectBatchDirtyPending))
    print("    pending inspect: " .. tostring(rosterInspectPendingGUID ~= nil)
          .. " (age: " .. pendingInspectAge .. ")")
    print("    retry scheduled: " .. retryText)
    print("    combat deferred: "
          .. tostring(entryCreationKeyState.rosterInspectBatchCombatDeferred))
    print("    last block reason: "
          .. tostring(entryCreationKeyState.rosterInspectBatchLastBlockReason or "none"))
    print("    skipped count: " .. tostring(skippedInspectCount))
    print("    retry cooldown count: " .. tostring(inspectCooldownCount))
    print("    exhausted count: " .. tostring(exhaustedInspectCount))
    print("    quiet full-party suppression: cached="
          .. tostring(entryCreationKeyState.lastQuietFullPartySignature ~= nil)
          .. ", payload="
          .. tostring(entryCreationKeyState.lastPayloadQuietFullPartySignature ~= nil))
    print("  roster load retry: " .. loadRetryText
          .. ", attempt: "
          .. tostring(entryCreationKeyState.rosterLoadRetryAttempt or 0)
          .. ", exhausted: "
          .. tostring(entryCreationKeyState.rosterLoadRetryExhausted == true)
          .. ", incomplete payload: "
          .. tostring(entryCreationKeyState.lastPayloadRosterIncomplete))
end
entryCreationKeyState.ScheduleRosterInspectBatchRetry = function(delay)
    if not (C_Timer and C_Timer.After) then return false end
    local now = GetTime and GetTime() or 0
    delay = SafeNumber(delay, 0)
    if delay < 0 then delay = 0 end
    local due = now + delay
    local existingDeadline = entryCreationKeyState.rosterInspectBatchRetryDeadline
    if existingDeadline
       and entryCreationKeyState.rosterInspectBatchRetrySessionGen == sessionGen
       and existingDeadline <= due then
        return true
    end
    entryCreationKeyState.rosterInspectBatchRetryToken =
        (entryCreationKeyState.rosterInspectBatchRetryToken or 0) + 1
    local retryToken = entryCreationKeyState.rosterInspectBatchRetryToken
    local retrySessionGen = sessionGen
    entryCreationKeyState.rosterInspectBatchRetryDeadline = due
    entryCreationKeyState.rosterInspectBatchRetrySessionGen = retrySessionGen
    C_Timer.After(delay, function()
        if retryToken ~= entryCreationKeyState.rosterInspectBatchRetryToken then
            return
        end
        if retrySessionGen ~= sessionGen then return end
        entryCreationKeyState.rosterInspectBatchRetryDeadline = nil
        entryCreationKeyState.rosterInspectBatchRetrySessionGen = nil
        if not (ApplicantScoutDB and ApplicantScoutDB.enabled) then return end
        if not isSessionActive then return end
        if entryCreationKeyState.rosterInspectBatchDirtyPending
           and not entryCreationKeyState.FlushOrContinueRosterInspectBatch() then
            MarkDirty("inspect")
        end
    end)
    return true
end
entryCreationKeyState.ScheduleRosterLoadRetry = function()
    local now = GetTime and GetTime() or 0
    local existingDeadline = entryCreationKeyState.rosterLoadRetryDeadline
    if existingDeadline
       and entryCreationKeyState.rosterLoadRetrySessionGen == sessionGen then
        return true
    end
    if entryCreationKeyState.rosterLoadRetryExhausted then return true end

    local attempt = math.floor(SafeNumber(
        entryCreationKeyState.rosterLoadRetryAttempt,
        0
    )) + 1
    local delay = SafeNumber(
        entryCreationKeyState.ROSTER_LOAD_RETRY_DELAYS_S[attempt],
        0
    )
    if delay <= 0 or not (C_Timer and C_Timer.After) then
        entryCreationKeyState.rosterLoadRetryDeadline = nil
        entryCreationKeyState.rosterLoadRetrySessionGen = nil
        entryCreationKeyState.rosterLoadRetryReady = false
        entryCreationKeyState.rosterLoadRetryExhausted = true
        return true
    end

    local due = now + delay
    entryCreationKeyState.rosterLoadRetryAttempt = attempt
    entryCreationKeyState.rosterLoadRetryReady = false
    entryCreationKeyState.rosterLoadRetryToken =
        (entryCreationKeyState.rosterLoadRetryToken or 0) + 1
    local retryToken = entryCreationKeyState.rosterLoadRetryToken
    local retrySessionGen = sessionGen
    entryCreationKeyState.rosterLoadRetryDeadline = due
    entryCreationKeyState.rosterLoadRetrySessionGen = retrySessionGen
    C_Timer.After(delay, function()
        if retryToken ~= entryCreationKeyState.rosterLoadRetryToken then
            return
        end
        if retrySessionGen ~= sessionGen then return end
        entryCreationKeyState.rosterLoadRetryDeadline = nil
        entryCreationKeyState.rosterLoadRetrySessionGen = nil
        entryCreationKeyState.rosterLoadRetryReady = true
        if not (ApplicantScoutDB and ApplicantScoutDB.enabled) then return end
        if not isSessionActive then return end
        pendingShotDirty = true
        MarkDirty("rosterload")
    end)
    return true
end

entryCreationKeyState.FlushOrContinueRosterInspectBatch = function()
    if not entryCreationKeyState.rosterInspectBatchDirtyPending then return true end

    local now = GetTime and GetTime() or 0
    if rosterInspectPendingGUID then
        if not _FindRosterUnitByGUID(rosterInspectPendingGUID) then
            local missingGUID = rosterInspectPendingGUID
            entryCreationKeyState.ReleaseOwnedRosterInspect()
            entryCreationKeyState.rosterInspectBatchSkippedGUIDs =
                entryCreationKeyState.rosterInspectBatchSkippedGUIDs or {}
            entryCreationKeyState.rosterInspectBatchSkippedGUIDs[missingGUID] = true
        end
    end
    if rosterInspectPendingGUID then
        local timeoutLeft = ROSTER_INSPECT_TIMEOUT_S - (now - rosterInspectLastRequestTime)
        if timeoutLeft > 0 then
            return entryCreationKeyState.ScheduleRosterInspectBatchRetry(timeoutLeft)
        end
        local timedOutGUID = rosterInspectPendingGUID
        entryCreationKeyState.RecordOwnedRosterInspectTimeout(now)
        entryCreationKeyState.rosterInspectBatchSkippedGUIDs =
            entryCreationKeyState.rosterInspectBatchSkippedGUIDs or {}
        entryCreationKeyState.rosterInspectBatchSkippedGUIDs[timedOutGUID] = true
    end

    local throttleLeft = ROSTER_INSPECT_THROTTLE_S - (now - rosterInspectLastRequestTime)

    local requested = false
    local requestReason = nil
    _ForEachRosterUnit(function(unit)
        if not _UnitExistsForRoster(unit) then return false end
        local guid = entryCreationKeyState.UnitGUIDForRoster(unit)
        if guid == ""
           or (entryCreationKeyState.rosterInspectBatchSkippedGUIDs
               and entryCreationKeyState.rosterInspectBatchSkippedGUIDs[guid])
           or entryCreationKeyState.RosterUnitHasResolvedInspectData(unit, guid)
           or entryCreationKeyState.RosterInspectRetryBlocked(guid, now) then
            return false
        end
        local didRequest, reason = _MaybeRequestRosterInspect(unit, guid)
        if didRequest then
            requested = true
            requestReason = reason
            return true
        end
        if reason == "combat" then
            requestReason = reason
            return true
        end
        if reason == "throttle" then
            requestReason = requestReason or reason
        elseif reason == "uninspectable"
            or reason == "notify"
            or reason == "api" then
            -- A missing API is only counted by the batch. Request failures
            -- with the API available are already charged by the shared path.
            entryCreationKeyState.rosterInspectBatchSkippedGUIDs =
                entryCreationKeyState.rosterInspectBatchSkippedGUIDs or {}
            entryCreationKeyState.rosterInspectBatchSkippedGUIDs[guid] = true
            if reason == "api" then
                entryCreationKeyState.MarkRosterInspectAttemptFailed(guid, now)
            end
        end
        return false
    end)
    if requestReason == "throttle"
       and throttleLeft > 0
       and rosterInspectLastRequestTime > 0
       and entryCreationKeyState.ScheduleRosterInspectBatchRetry(throttleLeft) then
        return true
    end
    if requestReason == "combat" then
        entryCreationKeyState.rosterInspectBatchDirtyPending = true
        entryCreationKeyState.rosterInspectBatchCombatDeferred = true
        entryCreationKeyState.rosterInspectBatchLastBlockReason = "combat"
        return true
    end
    if requested then
        entryCreationKeyState.rosterInspectBatchCombatDeferred = false
        entryCreationKeyState.rosterInspectBatchLastBlockReason = nil
        entryCreationKeyState.ScheduleRosterInspectBatchRetry(ROSTER_INSPECT_TIMEOUT_S)
        return true
    end

    entryCreationKeyState.ClearRosterInspectBatchState()
    return false
end

entryCreationKeyState.EnsureRosterInspectBatchBeforeSnapshot = function()
    -- Secret-safety: unknown size fails closed (no batch); unknown raid
    -- state also bails since this batch only supports non-raid parties.
    local groupCount = entryCreationKeyState.CleanGroupMemberCount()
    if groupCount == nil or groupCount <= 0 or groupCount > 5 then return false end
    if entryCreationKeyState.CleanUnitAPIBoolean(IsInRaid) ~= false then return false end
    if not entryCreationKeyState.rosterInspectBatchDirtyPending then
        local seeded = false
        local now = GetTime and GetTime() or 0
        _ForEachRosterUnit(function(unit)
            if not _UnitExistsForRoster(unit) then return false end
            local guid = entryCreationKeyState.UnitGUIDForRoster(unit)
            if guid ~= ""
               and not entryCreationKeyState.RosterUnitHasResolvedInspectData(unit, guid)
               and not entryCreationKeyState.RosterInspectRetryBlocked(guid, now) then
                entryCreationKeyState.rosterInspectBatchDirtyPending = true
                entryCreationKeyState.rosterInspectBatchSkippedGUIDs = nil
                entryCreationKeyState.rosterInspectBatchLastBlockReason = "preflight"
                seeded = true
                return true
            end
            return false
        end)
        if not seeded then return false end
    end
    return entryCreationKeyState.FlushOrContinueRosterInspectBatch()
end

local function _OnRosterInspectReady(guid)
    local ownedGUID = entryCreationKeyState.CleanRosterGUIDValue(
        rosterInspectPendingGUID
    )
    if ownedGUID == "" then return false end
    guid = entryCreationKeyState.CleanRosterGUIDValue(guid)
    if guid == "" then return false end
    if guid ~= ownedGUID then return false end

    if not (ApplicantScoutDB and ApplicantScoutDB.enabled) then
        entryCreationKeyState.ClearRosterInspectBatchState()
        return false
    end

    local unit = _FindRosterUnitByGUID(guid)
    if not unit then
        entryCreationKeyState.ReleaseOwnedRosterInspect()
        if entryCreationKeyState.rosterInspectBatchDirtyPending then
            if entryCreationKeyState.FlushOrContinueRosterInspectBatch() then
                return false
            end
            MarkDirty("inspect")
        end
        return false
    end
    if not GetInspectSpecialization then return false end
    local wasPendingInspect = rosterInspectPendingGUID == guid
    local ok, specID = pcall(GetInspectSpecialization, unit)
    specID = ok and _ClampUInt16(SafeNumber(specID, 0)) or 0
    local ilvl = entryCreationKeyState.ReadRosterInspectItemLevel(unit)
    local resolved = false
    if specID > 0 then
        rosterInspectSpecByGUID[guid] = specID
        resolved = true
    end
    if ilvl > 0 then
        entryCreationKeyState.rosterInspectIlvlByGUID[guid] = ilvl
        resolved = true
    end
    if resolved
       and wasPendingInspect
       and not entryCreationKeyState.RosterUnitHasResolvedInspectData(unit, guid) then
        entryCreationKeyState.MarkRosterInspectAttemptFailed(guid, GetTime())
    end
    if resolved then
        entryCreationKeyState.ReleaseOwnedRosterInspect()
        -- WHY: a freshly assembled group can resolve one inspected spec per
        -- callback. Batch follow-up inspect requests so the user sees one final
        -- QR refresh instead of a visible flash for every party member.
        entryCreationKeyState.rosterInspectBatchDirtyPending = true
        entryCreationKeyState.rosterInspectBatchSkippedGUIDs = nil
        if entryCreationKeyState.FlushOrContinueRosterInspectBatch() then
            return true
        end
        MarkDirty("inspect")
    end
    return resolved
end

local function _UnitSpecIDForRoster(unit, guid, isSelf)
    if guid ~= "" then
        local cachedSpecID = _ClampUInt16(SafeNumber(rosterInspectSpecByGUID[guid], 0))
        if cachedSpecID > 0 then return cachedSpecID end
    end

    if isSelf then
        if GetSpecialization and GetSpecializationInfo then
            local okSpec, specIndex = pcall(GetSpecialization)
            specIndex = okSpec and math.floor(SafeNumber(specIndex, 0)) or 0
            if specIndex > 0 then
                local okInfo, specID = pcall(GetSpecializationInfo, specIndex)
                if okInfo then return _ClampUInt16(SafeNumber(specID, 0)) end
            end
        end
    end
    if GetInspectSpecialization then
        local ok, specID = pcall(GetInspectSpecialization, unit)
        specID = ok and _ClampUInt16(SafeNumber(specID, 0)) or 0
        if specID > 0 then
            if guid ~= "" then rosterInspectSpecByGUID[guid] = specID end
            return specID
        end
    end
    _MaybeRequestRosterInspect(unit, guid, isSelf)
    return 0
end

local function _UnitItemLevelForRoster(unit, guid, isSelf)
    if not isSelf then
        if guid ~= "" then
            -- Gear can change without a new GUID or specialization event.
            local ilvl = entryCreationKeyState.ReadRosterInspectItemLevel(unit)
            if ilvl > 0 then
                entryCreationKeyState.rosterInspectIlvlByGUID[guid] = ilvl
                return ilvl
            end
            local cachedIlvl = entryCreationKeyState.CachedRosterInspectItemLevel(guid)
            if cachedIlvl > 0 then return cachedIlvl end
            _MaybeRequestRosterInspect(unit, guid, isSelf)
        end
        return 0
    end
    if not GetAverageItemLevel then return 0 end
    local ok, overall, equipped = pcall(GetAverageItemLevel)
    if not ok then return 0 end
    local ilvl = SafeNumber(equipped, 0)
    if ilvl <= 0 then ilvl = SafeNumber(overall, 0) end
    return _ClampUInt16(SafeRoundedNumber(ilvl, 0))
end

local function _UnitRoleTokenForRoster(unit, specID)
    local roleToken = ""
    if UnitGroupRolesAssigned then
        local ok, assigned = pcall(UnitGroupRolesAssigned, unit)
        if ok then roleToken = SafeEnumKey(assigned, "") end
    end
    if (roleToken == "" or roleToken == "NONE")
       and specID > 0 and GetSpecializationRoleByID then
        local ok, specRole = pcall(GetSpecializationRoleByID, specID)
        if ok then roleToken = SafeEnumKey(specRole, "") end
    end
    if roleToken == "TANK" or roleToken == "HEALER" or roleToken == "DAMAGER" then
        return roleToken
    end
    return "DAMAGER"
end

local function _BuildRosterRow(unit, unitIndex, subgroup, isRaid, fallbackRealm)
    if not _UnitExistsForRoster(unit) then return nil end
    local name, nameReason = _UnitFullNameForTransport(unit, fallbackRealm)
    if name == "" then return nil, nameReason end
    local guid = entryCreationKeyState.UnitGUIDForRoster(unit)
    if guid == "" then return nil, "unknown" end
    -- Follower-dungeon NPCs can occupy real party slots with Creature- (or
    -- similar non-player) GUIDs. Only Player- GUIDs transport as roster
    -- members; empty GUIDs stay unknown (withheld), not skipped. NPC rows
    -- reuse the placeholder reason so they leave the expected count instead
    -- of voiding the roster. The cleansed GUID is a plain string here, so
    -- the prefix match cannot taint the transport.
    if not guid:find("^Player%-") then return nil, "placeholder" end
    local isSelf = _UnitIsSelfForRoster(unit)
    local specID = _UnitSpecIDForRoster(unit, guid, isSelf)
    local roleToken = _UnitRoleTokenForRoster(unit, specID)
    local flags = 0
    if isSelf then flags = flags + 1 end
    if isRaid then flags = flags + 2 end
    return {
        unitIndex = unitIndex,
        flags = flags,
        subgroup = subgroup,
        classID = _UnitClassIDForRoster(unit),
        specID = specID,
        ilvl = _UnitItemLevelForRoster(unit, guid, isSelf),
        role = ROLE_NAME_TO_BYTE[roleToken] or 2,
        name = name,
        guid = guid,
    }
end

entryCreationKeyState.GetLibKeystone = function()
    local libStub = _G and _G.LibStub
    if type(libStub) == "table" or type(libStub) == "function" then
        local ok, lib = pcall(function()
            -- LibStub exposes GetLibrary on a callable table in normal installs.
            if type(libStub) == "table" then
                if type(libStub.GetLibrary) == "function" then
                    return libStub:GetLibrary("LibKeystone", true)
                end
                return nil
            end
            return libStub("LibKeystone", true)
        end)
        if ok
           and type(lib) == "table"
           and type(lib.Register) == "function"
           and type(lib.Request) == "function" then
            return lib
        end
    end
    return entryCreationKeyState.GetLibKeystoneShim()
end

entryCreationKeyState.IsLibKeystoneShimResponderOwner = function()
    local provider = entryCreationKeyState.leaderKeystoneLib
        or entryCreationKeyState.GetLibKeystone()
    return provider ~= nil and provider == entryCreationKeyState.libKeystoneShim
end

entryCreationKeyState.RegisterLibKeystonePrefix = function()
    if entryCreationKeyState.libKeystonePrefixRegistered then return true end
    if not (C_ChatInfo and type(C_ChatInfo.RegisterAddonMessagePrefix) == "function") then
        return false
    end
    local ok, result = pcall(function()
        return C_ChatInfo.RegisterAddonMessagePrefix("LibKS")
    end)
    if not ok then return false end
    if type(result) == "number" and result > 1 then return false end
    entryCreationKeyState.libKeystonePrefixRegistered = true
    return true
end

entryCreationKeyState.IsLibKeystoneSendRetryable = function(reason)
    return reason == "lockdown"
        or reason == "send-failed"
        or reason == "request-error"
        or reason == "request-failed"
end

entryCreationKeyState.IsLibKeystoneTransportEnabled = function()
    return ApplicantScoutDB and ApplicantScoutDB.enabled
        and not entryCreationKeyState.challengeDormant
end

entryCreationKeyState.SendLibKeystoneAddonMessage = function(payload, channel)
    if not entryCreationKeyState.IsLibKeystoneTransportEnabled() then
        return false, "disabled"
    end
    if channel ~= "PARTY" then return false, "bad-channel" end
    -- Secret-safety: a raw IsInGroup() read can return a secret boolean on a
    -- tainted stack. Clean false stays "not-grouped" (not retried); an
    -- unknown read fails closed with a retryable reason so the existing
    -- C_Timer retry path re-attempts the send from a clean state.
    local groupedForSend = entryCreationKeyState.CleanUnitAPIBoolean(IsInGroup)
    if groupedForSend == false then return false, "not-grouped" end
    if groupedForSend ~= true then return false, "request-failed" end
    if IsChatMessagingLockdown() then return false, "lockdown" end
    if not entryCreationKeyState.RegisterLibKeystonePrefix() then
        return false, "prefix-unavailable"
    end
    if not (C_ChatInfo and type(C_ChatInfo.SendAddonMessage) == "function") then
        return false, "missing-chat-api"
    end
    local ok, result = pcall(function()
        return C_ChatInfo.SendAddonMessage("LibKS", payload, channel)
    end)
    if not ok then return false, "send-failed" end
    if result ~= nil and result ~= 0 then return false, "send-failed" end
    return true
end

entryCreationKeyState.ReadOwnLibKeystoneInfo = function()
    local keyLevel, challengeMapID, playerRating = 0, 0, 0
    local keyLevelAvailable, challengeMapIDAvailable = false, false
    if C_MythicPlus then
        if type(C_MythicPlus.GetOwnedKeystoneLevel) == "function" then
            local ok, value = pcall(C_MythicPlus.GetOwnedKeystoneLevel)
            if ok and not IsSecretValue(value) and type(value) == "number" then
                keyLevel = math.floor(SafeNumber(value, 0))
                keyLevelAvailable = true
            end
        end
        if type(C_MythicPlus.GetOwnedKeystoneChallengeMapID) == "function" then
            local ok, value = pcall(C_MythicPlus.GetOwnedKeystoneChallengeMapID)
            if ok and not IsSecretValue(value) and type(value) == "number" then
                challengeMapID = math.floor(SafeNumber(value, 0))
                challengeMapIDAvailable = true
            end
        end
    end
    if C_PlayerInfo and type(C_PlayerInfo.GetPlayerMythicPlusRatingSummary) == "function" then
        local ok, summary = pcall(C_PlayerInfo.GetPlayerMythicPlusRatingSummary, "player")
        summary = ok and SafeTable(summary) or nil
        playerRating = math.floor(SafeNumber(summary and summary.currentSeasonScore, 0))
    end
    return keyLevel, challengeMapID, playerRating,
        keyLevelAvailable and challengeMapIDAvailable
end

entryCreationKeyState.NotifyLibKeystoneShimCallbacks = function(keyLevel, challengeMapID, playerRating, playerName, channel)
    for _, callback in pairs(entryCreationKeyState.libKeystoneShimCallbacks) do
        if type(callback) == "function" then
            pcall(callback, keyLevel, challengeMapID, playerRating, playerName, channel)
        end
    end
end

entryCreationKeyState.SendLibKeystoneShimInfo = function(channel)
    local keyLevel, challengeMapID, playerRating = entryCreationKeyState.ReadOwnLibKeystoneInfo()
    local payload = string.format("%d,%d,%d", keyLevel, challengeMapID, playerRating)
    local ok, reason = entryCreationKeyState.SendLibKeystoneAddonMessage(payload, channel)
    entryCreationKeyState.libKeystoneLastSendStatus =
        ok and "response sent" or ("response failed: " .. tostring(reason or "unknown"))
    return ok, reason
end

entryCreationKeyState.ScheduleLibKeystoneResponseRetry = function(channel, reason, attempt)
    if not entryCreationKeyState.IsLibKeystoneSendRetryable(reason) then
        return false
    end
    if not entryCreationKeyState.IsLibKeystoneTransportEnabled() then
        return false
    end
    if not entryCreationKeyState.IsLibKeystoneShimResponderOwner() then
        return false
    end
    attempt = math.floor(SafeNumber(attempt, 1))
    if attempt >= entryCreationKeyState.LIB_KEYSTONE_RESPONSE_MAX_RETRIES then
        entryCreationKeyState.libKeystoneLastSendStatus =
            "response exhausted: " .. tostring(reason or "unknown")
        return false
    end
    if not (C_Timer and C_Timer.After) then return false end
    -- Secret-safety: unknown group state fails closed (no schedule).
    if entryCreationKeyState.CleanUnitAPIBoolean(IsInGroup) ~= true then return false end

    local now = GetTime and GetTime() or 0
    local delay = entryCreationKeyState.LIB_KEYSTONE_RESPONSE_RETRY_DELAY_S
    local due = now + delay
    local retryGroupGen = entryCreationKeyState.groupTransportGen
    local existingDeadline = entryCreationKeyState.libKeystoneResponseRetryDeadline
    if existingDeadline
       and entryCreationKeyState.libKeystoneResponseRetryGeneration == retryGroupGen
       and existingDeadline <= due then
        return true
    end

    entryCreationKeyState.libKeystoneResponseRetryToken =
        (entryCreationKeyState.libKeystoneResponseRetryToken or 0) + 1
    local retryToken = entryCreationKeyState.libKeystoneResponseRetryToken
    entryCreationKeyState.libKeystoneResponseRetryDeadline = due
    entryCreationKeyState.libKeystoneResponseRetryGeneration = retryGroupGen
    C_Timer.After(delay, function()
        if retryToken ~= entryCreationKeyState.libKeystoneResponseRetryToken then
            return
        end
        entryCreationKeyState.libKeystoneResponseRetryDeadline = nil
        entryCreationKeyState.libKeystoneResponseRetryGeneration = nil
        if retryGroupGen ~= entryCreationKeyState.groupTransportGen then return end
        if entryCreationKeyState.CleanUnitAPIBoolean(IsInGroup) ~= true then return end
        if not entryCreationKeyState.IsLibKeystoneTransportEnabled() then return end
        if not entryCreationKeyState.IsLibKeystoneShimResponderOwner() then return end
        local ok, retryReason = entryCreationKeyState.SendLibKeystoneShimInfo(channel)
        if not ok then
            entryCreationKeyState.ScheduleLibKeystoneResponseRetry(
                channel,
                retryReason,
                attempt + 1
            )
        end
    end)
    return true
end

entryCreationKeyState.CancelLibKeystoneResponseRetry = function()
    entryCreationKeyState.libKeystoneResponseRetryDeadline = nil
    entryCreationKeyState.libKeystoneResponseRetryGeneration = nil
    entryCreationKeyState.libKeystoneResponseRetryToken =
        (entryCreationKeyState.libKeystoneResponseRetryToken or 0) + 1
end

entryCreationKeyState.CancelLeaderKeystoneRefresh = function()
    entryCreationKeyState.leaderKeystoneRefreshDeadline = nil
    entryCreationKeyState.leaderKeystoneRefreshGeneration = nil
    entryCreationKeyState.leaderKeystoneRefreshToken =
        (entryCreationKeyState.leaderKeystoneRefreshToken or 0) + 1
end

entryCreationKeyState.ScheduleLeaderKeystoneRefresh = function()
    if not entryCreationKeyState.IsLibKeystoneTransportEnabled() then return false end
    if not (C_Timer and C_Timer.After) then return false end
    if entryCreationKeyState.CleanUnitAPIBoolean(IsInGroup) ~= true then return false end

    local refreshGroupGen = entryCreationKeyState.groupTransportGen
    if entryCreationKeyState.leaderKeystoneRefreshDeadline ~= nil
       and entryCreationKeyState.leaderKeystoneRefreshGeneration == refreshGroupGen then
        return true
    end

    local now = GetTime and GetTime() or 0
    entryCreationKeyState.leaderKeystoneRefreshToken =
        (entryCreationKeyState.leaderKeystoneRefreshToken or 0) + 1
    local refreshToken = entryCreationKeyState.leaderKeystoneRefreshToken
    entryCreationKeyState.leaderKeystoneRefreshDeadline = now
    entryCreationKeyState.leaderKeystoneRefreshGeneration = refreshGroupGen
    C_Timer.After(0, function()
        if refreshToken ~= entryCreationKeyState.leaderKeystoneRefreshToken then return end
        entryCreationKeyState.leaderKeystoneRefreshDeadline = nil
        entryCreationKeyState.leaderKeystoneRefreshGeneration = nil
        if refreshGroupGen ~= entryCreationKeyState.groupTransportGen then return end
        if entryCreationKeyState.CleanUnitAPIBoolean(IsInGroup) ~= true then return end
        if not entryCreationKeyState.IsLibKeystoneTransportEnabled() then return end
        entryCreationKeyState.RequestLeaderKeystone(false)
    end)
    return true
end

entryCreationKeyState.AdvanceGroupTransportGeneration = function()
    entryCreationKeyState.groupTransportGen =
        (entryCreationKeyState.groupTransportGen or 0) + 1
    entryCreationKeyState.CancelLibKeystoneResponseRetry()
    entryCreationKeyState.CancelLeaderKeystoneRefresh()
end

entryCreationKeyState.GetLibKeystoneShim = function()
    if entryCreationKeyState.libKeystoneShim then return entryCreationKeyState.libKeystoneShim end
    if not entryCreationKeyState.RegisterLibKeystonePrefix() then return nil end
    entryCreationKeyState.libKeystoneShim = {
        Register = function(owner, callback)
            if type(owner) ~= "table" or type(callback) ~= "function" then return end
            entryCreationKeyState.libKeystoneShimCallbacks[owner] = callback
        end,
    }
    return entryCreationKeyState.libKeystoneShim
end

entryCreationKeyState.LibKeystoneShimHandleAddonMessage = function(prefix, msg, channel, sender)
    if prefix ~= "LibKS" or channel ~= "PARTY" then return end
    if not entryCreationKeyState.IsLibKeystoneTransportEnabled() then return end
    if IsSecretValue(msg) or type(msg) ~= "string" then return end
    if msg == "R" then
        if not entryCreationKeyState.IsLibKeystoneShimResponderOwner() then return end
        local ok, reason = entryCreationKeyState.SendLibKeystoneShimInfo(channel)
        if not ok then
            entryCreationKeyState.ScheduleLibKeystoneResponseRetry(channel, reason)
        end
        return
    end
    local keyLevelStr, challengeMapIDStr, playerRatingStr =
        msg:match("^(%d+),(%d+),(%d+)$")
    if not keyLevelStr then return end
    local playerName = SafeStr(Ambiguate and Ambiguate(sender, "none") or sender, "")
    entryCreationKeyState.NotifyLibKeystoneShimCallbacks(
        math.floor(SafeNumber(keyLevelStr, 0)),
        math.floor(SafeNumber(challengeMapIDStr, 0)),
        math.floor(SafeNumber(playerRatingStr, 0)),
        playerName,
        channel
    )
end

entryCreationKeyState.CanonicalPlayerName = function(name)
    name = SafeStr(name, "")
    if name == "" then return "", "" end
    local full = name
    local short = name:gsub("%-.+$", "")
    return full, short
end

entryCreationKeyState.PlayerNamesMatch = function(leftName, rightName)
    local leftFull, leftShort = entryCreationKeyState.CanonicalPlayerName(leftName)
    local rightFull, rightShort = entryCreationKeyState.CanonicalPlayerName(rightName)
    if leftFull == "" or rightFull == "" then return false end
    local leftQualified = leftFull:find("-", 1, true) ~= nil
    local rightQualified = rightFull:find("-", 1, true) ~= nil
    if leftQualified and rightQualified then
        -- Only an exact realm-qualified identity matches without
        -- normalization. A same-name member from another realm must not
        -- replace or clear the leader's keystone.
        return leftFull == rightFull
    end
    if leftShort ~= rightShort then return false end
    -- Either side is a bare short name (only WoW's local-realm alias may omit
    -- the realm). A matching short alone proves nothing across realms, and
    -- two identical bare shorts carry no realm evidence at all, so normalize
    -- the qualified side via Ambiguate in both directions first, else false.
    if type(Ambiguate) ~= "function" then return false end
    if leftQualified then
        local okLeft, normalizedLeft = pcall(Ambiguate, leftFull, "none")
        if okLeft and SafeStr(normalizedLeft, "") == rightShort then return true end
    end
    if rightQualified then
        local okRight, normalizedRight = pcall(Ambiguate, rightFull, "none")
        if okRight and SafeStr(normalizedRight, "") == leftShort then return true end
    end
    return false
end

entryCreationKeyState.CurrentPartyLeaderName = function()
    local grouped = entryCreationKeyState.CleanUnitAPIBoolean(IsInGroup)
    if grouped == false then return "" end
    if grouped ~= true then
        if entryCreationKeyState.CleanUnitAPIBoolean(InCombatLockdown) == true then
            entryCreationKeyState.leaderKeystoneContextCombatDeferred = true
        end
        return nil
    end
    local sawUnknown = false

    local playerLeader = entryCreationKeyState.CleanUnitIsGroupLeader("player")
    if playerLeader == true then
        local playerName = _UnitFullNameForTransport("player")
        if playerName ~= "" then return playerName end
        sawUnknown = true
    elseif playerLeader == nil then
        sawUnknown = true
    end
    for i = 1, 4 do
        local unit = "party" .. i
        local exists = entryCreationKeyState.CleanUnitAPIBoolean(UnitExists, unit)
        if exists == true then
            local isLeader = entryCreationKeyState.CleanUnitIsGroupLeader(unit)
            if isLeader == true then
                local partyName = _UnitFullNameForTransport(unit)
                if partyName ~= "" then return partyName end
                sawUnknown = true
            elseif isLeader == nil then
                sawUnknown = true
            end
        elseif exists == nil then
            sawUnknown = true
        end
    end
    if sawUnknown then
        if entryCreationKeyState.CleanUnitAPIBoolean(InCombatLockdown) == true then
            entryCreationKeyState.leaderKeystoneContextCombatDeferred = true
        end
        return nil
    end
    return ""
end

entryCreationKeyState.CancelLeaderKeystoneRequestRetry = function()
    entryCreationKeyState.leaderKeystoneRequestRetryDeadline = nil
    entryCreationKeyState.leaderKeystoneRequestRetryGeneration = nil
    entryCreationKeyState.leaderKeystoneRequestRetryToken =
        (entryCreationKeyState.leaderKeystoneRequestRetryToken or 0) + 1
end

entryCreationKeyState.ClearLeaderKeystone = function()
    entryCreationKeyState.leaderKeystone = nil
    entryCreationKeyState.leaderKeystoneContextCombatDeferred = false
    entryCreationKeyState.CancelLeaderKeystoneRefresh()
    entryCreationKeyState.CancelLeaderKeystoneRequestRetry()
end

entryCreationKeyState.OnLeaderKeystoneData = function(keyLevel, challengeMapID, _rating, playerName, channel)
    if not entryCreationKeyState.IsLibKeystoneTransportEnabled() then return end
    if channel ~= "PARTY" then return end
    -- Secret-safety: this runs on the CHAT_MSG_ADDON stack (tainted) and the
    -- event dispatcher calls handlers without pcall, so a raw IsInGroup()
    -- read can raise on a secret boolean. Unknown group state refuses the data.
    if entryCreationKeyState.CleanUnitAPIBoolean(IsInGroup) ~= true then return end
    local leaderName = entryCreationKeyState.CurrentPartyLeaderName()
    if not leaderName or leaderName == "" then return end
    if not entryCreationKeyState.PlayerNamesMatch(playerName, leaderName) then return end
    local rawKeyLevel = SafeNumber(keyLevel, -1)
    local rawChallengeMapID = SafeNumber(challengeMapID, -1)
    if rawKeyLevel == 0 and rawChallengeMapID == 0 then
        entryCreationKeyState.ClearLeaderKeystone()
        MarkDirty("leaderkey")
        return
    end
    keyLevel = _NormalizeKeystoneLevel(rawKeyLevel)
    if rawKeyLevel ~= math.floor(rawKeyLevel)
       or keyLevel <= 0
       or rawChallengeMapID ~= math.floor(rawChallengeMapID)
       or rawChallengeMapID <= 0
       or rawChallengeMapID > 65535 then
        return
    end
    challengeMapID = rawChallengeMapID
    entryCreationKeyState.CancelLeaderKeystoneRefresh()
    entryCreationKeyState.CancelLeaderKeystoneRequestRetry()
    entryCreationKeyState.leaderKeystone = {
        level = keyLevel,
        challengeMapID = challengeMapID,
        playerName = leaderName,
        at = GetTime and GetTime() or 0,
    }
    entryCreationKeyState.leaderKeystoneContextCombatDeferred = false
    MarkDirty("leaderkey")
end

entryCreationKeyState.RegisterLeaderKeystoneCallback = function()
    local lib = entryCreationKeyState.GetLibKeystone()
    if not lib then return nil end
    -- WHY: an optional external provider can load after the built-in shim was
    -- selected. Re-register only when the currently resolved provider changes.
    if entryCreationKeyState.leaderKeystoneCallbackRegistered
       and entryCreationKeyState.leaderKeystoneLib == lib then
        return lib
    end
    local ok = pcall(function()
        lib.Register(
            entryCreationKeyState.leaderKeystoneCallbackOwner,
            entryCreationKeyState.OnLeaderKeystoneData
        )
    end)
    if not ok then return nil end
    if lib ~= entryCreationKeyState.libKeystoneShim then
        entryCreationKeyState.libKeystoneShimCallbacks[
            entryCreationKeyState.leaderKeystoneCallbackOwner
        ] = nil
        entryCreationKeyState.CancelLibKeystoneResponseRetry()
    end
    entryCreationKeyState.leaderKeystoneCallbackRegistered = true
    entryCreationKeyState.leaderKeystoneLib = lib
    return lib
end

entryCreationKeyState.ScheduleLeaderKeystoneRequestRetry = function(attempt, reason)
    if not entryCreationKeyState.IsLibKeystoneSendRetryable(reason) then
        return false
    end
    if not entryCreationKeyState.IsLibKeystoneTransportEnabled() then
        return false
    end
    attempt = math.floor(SafeNumber(attempt, 1))
    if attempt >= entryCreationKeyState.LEADER_KEY_REQUEST_MAX_RETRIES then
        entryCreationKeyState.leaderKeystoneLastRequestStatus =
            "request exhausted: " .. tostring(reason or "unknown")
        entryCreationKeyState.CancelLeaderKeystoneRequestRetry()
        return false
    end
    if not (C_Timer and C_Timer.After) then return false end
    if entryCreationKeyState.CleanUnitAPIBoolean(IsInGroup) ~= true then return false end

    local now = GetTime and GetTime() or 0
    local delay = entryCreationKeyState.LEADER_KEY_REQUEST_RETRY_DELAY_S
    local due = now + delay
    local retryGroupGen = entryCreationKeyState.groupTransportGen
    local existingDeadline = entryCreationKeyState.leaderKeystoneRequestRetryDeadline
    if existingDeadline
       and entryCreationKeyState.leaderKeystoneRequestRetryGeneration == retryGroupGen
       and existingDeadline <= due then
        return true
    end

    entryCreationKeyState.leaderKeystoneRequestRetryToken =
        (entryCreationKeyState.leaderKeystoneRequestRetryToken or 0) + 1
    local retryToken = entryCreationKeyState.leaderKeystoneRequestRetryToken
    entryCreationKeyState.leaderKeystoneRequestRetryDeadline = due
    entryCreationKeyState.leaderKeystoneRequestRetryGeneration = retryGroupGen
    entryCreationKeyState.leaderKeystoneLastRequestStatus =
        "request retry scheduled: " .. tostring(reason or "unknown")
    C_Timer.After(delay, function()
        if retryToken ~= entryCreationKeyState.leaderKeystoneRequestRetryToken then
            return
        end
        entryCreationKeyState.leaderKeystoneRequestRetryDeadline = nil
        entryCreationKeyState.leaderKeystoneRequestRetryGeneration = nil
        if retryGroupGen ~= entryCreationKeyState.groupTransportGen then return end
        if entryCreationKeyState.CleanUnitAPIBoolean(IsInGroup) ~= true then return end
        if not entryCreationKeyState.IsLibKeystoneTransportEnabled() then return end
        entryCreationKeyState.RequestLeaderKeystone(true, attempt + 1)
    end)
    return true
end

entryCreationKeyState.RequestLeaderKeystone = function(force, attempt)
    if not entryCreationKeyState.IsLibKeystoneTransportEnabled() then
        return
    end
    if not entryCreationKeyState.RegisterLeaderKeystoneCallback()
       or entryCreationKeyState.CleanUnitAPIBoolean(IsInGroup) ~= true then
        return
    end
    local now = GetTime and GetTime() or 0
    attempt = math.floor(SafeNumber(attempt, 1))
    if attempt < 1 then attempt = 1 end
    if not force
       and (now - SafeNumber(entryCreationKeyState.leaderKeystoneLastRequestAt, 0))
           < entryCreationKeyState.LEADER_KEY_REQUEST_THROTTLE_S then
        return
    end
    -- LibKeystone.Request reports the caller's own key before broadcasting.
    -- Preserve that local leader context while retaining checked wire delivery.
    if entryCreationKeyState.CleanUnitIsGroupLeader("player") == true then
        local keyLevel, challengeMapID, playerRating, ownInfoAvailable =
            entryCreationKeyState.ReadOwnLibKeystoneInfo()
        if ownInfoAvailable then
            entryCreationKeyState.OnLeaderKeystoneData(
                keyLevel,
                challengeMapID,
                playerRating,
                _UnitFullNameForTransport("player"),
                "PARTY"
            )
        end
    end
    -- WHY: external LibKeystone.Request() does not expose addon-message
    -- delivery status, so route the wire request through our checked sender.
    local ok, reason = entryCreationKeyState.SendLibKeystoneAddonMessage("R", "PARTY")
    if ok then
        entryCreationKeyState.leaderKeystoneLastRequestAt = now
        entryCreationKeyState.leaderKeystoneLastRequestStatus = "request sent"
        entryCreationKeyState.CancelLeaderKeystoneRequestRetry()
        return true
    end
    reason = reason or "request-failed"
    entryCreationKeyState.leaderKeystoneLastRequestStatus =
        "request failed: " .. tostring(reason or "unknown")
    entryCreationKeyState.ScheduleLeaderKeystoneRequestRetry(attempt, reason)
    return false
end

entryCreationKeyState.ResolveLeaderKeystoneContext = function()
    local leaderKeystone = entryCreationKeyState.leaderKeystone
    if type(leaderKeystone) ~= "table" then return nil end
    local leaderName = entryCreationKeyState.CurrentPartyLeaderName()
    if leaderName ~= nil
       and (leaderName == ""
            or not entryCreationKeyState.PlayerNamesMatch(leaderKeystone.playerName, leaderName)) then
        entryCreationKeyState.ClearLeaderKeystone()
        return nil
    end
    local now = GetTime and GetTime() or 0
    local expired = now > 0
        and (now - SafeNumber(leaderKeystone.at, 0)) > entryCreationKeyState.LEADER_KEY_TTL_S
    if leaderName == nil then
        if expired then return nil end
        return leaderKeystone
    end
    entryCreationKeyState.leaderKeystoneContextCombatDeferred = false
    if expired then
        entryCreationKeyState.ClearLeaderKeystone()
        entryCreationKeyState.ScheduleLeaderKeystoneRefresh()
        return nil
    end
    return leaderKeystone
end

local function _RaidSubgroupForRoster(index)
    if not GetRaidRosterInfo then return 1 end
    local ok, _name, _rank, subgroup = pcall(GetRaidRosterInfo, index)
    if not ok then return 1 end
    return _ClampUInt8(SafeNumber(subgroup, 1))
end

entryCreationKeyState.RaidDifficultyFlagsForRoster = function()
    -- Instance difficulty wins over the menu selection. Never turn a PvP raid,
    -- LFR, legacy raid, or an unreadable API result into a current raid target.
    local flags = 0x10
    if type(GetInstanceInfo) ~= "function" then return flags end
    local ok, _name, instanceType, difficulty = pcall(GetInstanceInfo)
    if not ok then return flags end
    instanceType = SafeEnumKey(instanceType, "")
    if instanceType == "none" then
        if type(GetRaidDifficultyID) ~= "function" then return flags end
        ok, difficulty = pcall(GetRaidDifficultyID)
        if not ok then return flags end
    elseif instanceType ~= "raid" then
        return flags
    end
    difficulty = SafeNumber(difficulty, 0)
    if difficulty == 14 then return flags + 0x04 end
    if difficulty == 15 then return flags + 0x08 end
    if difficulty == 16 then return flags + 0x0c end
    return flags
end

local function BuildRosterPayloadRows(listingActivityIDForRio, listingKeyLevelForRio, playerRealmOrNil)
    local rosterOut = {}
    local emittedCount = 0
    local rows = {}
    local rosterQuietHasUnknownSpec = false
    -- Secret-safety: an unreadable group size withholds the roster as
    -- incomplete instead of emitting a zero-member authoritative frame.
    local groupCount = entryCreationKeyState.CleanGroupMemberCount()
    local inRaid = entryCreationKeyState.CleanUnitAPIBoolean(IsInRaid)
    local expectedRosterCount = 0
    if groupCount == nil or inRaid == nil or (not inRaid and groupCount > 5) then
        return "", 0, "", false, false, true
    end
    if groupCount <= 0 then
        return "", emittedCount, "", false, inRaid, false
    end

    -- Single player-realm read per roster build. BuildPayload threads its
    -- hoisted realm through playerRealmOrNil; direct callers pass nil and pay
    -- one read here instead of one per bare-name row below.
    local rosterPlayerRealm = playerRealmOrNil
    if rosterPlayerRealm == nil and UnitFullName then
        local okPlayer, playerName, resolvedRealm = pcall(UnitFullName, "player")
        if okPlayer then
            local cleanedFull = SafeStr(playerName, "")
            if cleanedFull == "" and GetUnitName then
                local okUnit, unitName = pcall(GetUnitName, "player", true)
                if okUnit then cleanedFull = SafeStr(unitName, "") end
            end
            if not _IsPlaceholderCleanUnitName(cleanedFull) then
                local dash = cleanedFull:find("-", 1, true)
                if dash then
                    rosterPlayerRealm = cleanedFull:sub(dash + 1)
                else
                    rosterPlayerRealm = SafeStr(resolvedRealm, "")
                end
            else
                rosterPlayerRealm = ""
            end
        else
            rosterPlayerRealm = ""
        end
    end
    rosterPlayerRealm = SafeStr(rosterPlayerRealm, "")

    -- Stable placeholder rows (offline members, "Unknown" identities) carry
    -- no transportable identity on clean reads and never resolve on later
    -- ticks, so they leave the expected count instead of voiding the whole
    -- roster every tick. Secret/failed reads keep reason "unknown" and stay
    -- incomplete (withheld) so partial bytes never escape authority checks,
    -- and failing and secret reads share identical fail-closed bytes.
    -- UnitIsConnected is not referenced: it is outside the LuaLS globals
    -- allowlist, and only clean placeholder evidence subtracts here.
    local placeholderSkipped = 0
    if inRaid then
        local raidDifficultyFlags = entryCreationKeyState.RaidDifficultyFlagsForRoster()
        expectedRosterCount = groupCount
        for i = 1, groupCount do
            local row, rowReason = _BuildRosterRow(
                "raid" .. i,
                i,
                _RaidSubgroupForRoster(i),
                true,
                rosterPlayerRealm
            )
            if row then
                row.flags = row.flags + raidDifficultyFlags
                table.insert(rows, row)
            elseif rowReason == "placeholder" then
                placeholderSkipped = placeholderSkipped + 1
            end
        end
    else
        expectedRosterCount = groupCount
        local playerRow, playerReason = _BuildRosterRow("player", 1, 1, false, rosterPlayerRealm)
        if playerRow then
            table.insert(rows, playerRow)
        elseif playerReason == "placeholder" then
            placeholderSkipped = placeholderSkipped + 1
        end
        for i = 1, 4 do
            local unit = "party" .. i
            local row, rowReason = _BuildRosterRow(unit, i + 1, 1, false, rosterPlayerRealm)
            if row then
                table.insert(rows, row)
            elseif rowReason == "placeholder" then
                placeholderSkipped = placeholderSkipped + 1
            end
        end
    end
    expectedRosterCount = expectedRosterCount - placeholderSkipped
    if expectedRosterCount < 0 then expectedRosterCount = 0 end

    table.sort(rows, function(a, b)
        if a.subgroup ~= b.subgroup then return a.subgroup < b.subgroup end
        return a.unitIndex < b.unitIndex
    end)

    local seenRosterGUIDs, seenRosterNames = {}, {}
    for _, row in ipairs(rows) do
        if seenRosterNames[row.name] or seenRosterGUIDs[row.guid] then
            return "", 0, "", false, inRaid, true
        end
        seenRosterNames[row.name] = true
        seenRosterGUIDs[row.guid] = true
        local rioSummary = _GetRaiderIOMPlusSummaryForCleanName(
            _RaiderIOProfileLookupNameFromCleanName(row.name, rosterPlayerRealm),
            listingActivityIDForRio,
            listingKeyLevelForRio
        )
        local currentScoreBytes = _Uint16BE(rioSummary.currentScore)
        table.insert(rosterOut, string.char(_ClampUInt8(row.unitIndex)))
        table.insert(rosterOut, string.char(_ClampUInt8(row.flags)))
        table.insert(rosterOut, string.char(_ClampUInt8(row.subgroup)))
        table.insert(rosterOut, string.char(_ClampUInt8(row.classID)))
        table.insert(rosterOut, _Uint16BE(row.specID))
        table.insert(rosterOut, _Uint16BE(row.ilvl))
        table.insert(rosterOut, currentScoreBytes)
        entryCreationKeyState.AppendRaiderIOMPlusSummary(rosterOut, rioSummary)
        table.insert(rosterOut, string.char(_ClampUInt8(row.role)))
        _PackCleanLenStr(rosterOut, row.name)
        emittedCount = emittedCount + 1
        if row.specID <= 0 then rosterQuietHasUnknownSpec = true end
    end

    local rosterIncomplete = emittedCount ~= expectedRosterCount
    -- SYNC: the quiet signature intentionally covers the exact companion-visible
    -- roster block. Reuse the serialized bytes so the 0.5s transport poll does
    -- not rebuild or copy every field a second time.
    local rosterPayload = table.concat(rosterOut)
    return rosterPayload, emittedCount, rosterPayload,
           rosterQuietHasUnknownSpec, inRaid, rosterIncomplete
end

-- CRC32 IEEE-802.3, table-based. Built once at file load (~5KB memory).
local CRC32_TABLE = {}
do
    for i = 0, 255 do
        local c = i
        for _ = 1, 8 do
            if c % 2 == 1 then
                c = bit.bxor(bit.rshift(c, 1), 0xEDB88320)
            else
                c = bit.rshift(c, 1)
            end
        end
        CRC32_TABLE[i] = c
    end
end
local function _CRC32AndSnapshotHash(chunks)
    local crc = 0xFFFFFFFF
    local snapshotHash = 5381
    for chunkIndex = 1, #chunks do
        local chunk = chunks[chunkIndex]
        for i = 1, #chunk do
            local byte = string.byte(chunk, i)
            crc = bit.bxor(bit.rshift(crc, 8),
                            CRC32_TABLE[bit.band(bit.bxor(crc, byte), 0xFF)])
            snapshotHash = ((snapshotHash * 33) + byte) % 4294967296
        end
    end
    return bit.bxor(crc, 0xFFFFFFFF) % 4294967296, snapshotHash
end

-- Builds binary payload from current LFG state. entry may be nil (no listing).
-- applicantIDs is array from C_LFGList.GetApplicants(). Returns payload bytes
-- and their exact djb2 snapshot hash; one-result Lua callers receive the bytes.
local function BuildPayload(entry, applicantIDs, terminalClear, lfgUnavailable, rosterUnavailable)
    local out = {}
    entryCreationKeyState.lastPayloadBuildError = nil
    entryCreationKeyState.lastPayloadTotalBytes = 0
    entryCreationKeyState.lastPayloadQuietFullPartySignature = nil
    entryCreationKeyState.lastPayloadApplicantCount = 0
    entryCreationKeyState.lastPayloadRosterCount = 0
    entryCreationKeyState.lastPayloadRosterIncomplete = false
    if terminalClear then
        lfgUnavailable = false
    end
    local applicantsUnavailable = not terminalClear and applicantIDs == nil
    rosterUnavailable = (not terminalClear) and rosterUnavailable == true
    local headerFlags = 0
    if terminalClear then
        headerFlags = headerFlags + 0x01
    end
    if lfgUnavailable then
        headerFlags = headerFlags + 0x02
    end

    -- Header (length patched after we know body size)
    table.insert(out, "APS1")
    local wireVersionChunkIndex = #out + 1
    table.insert(out, "\0")                 -- v9 normally; v11 only for applicant partials
    local lengthChunkIndex = #out + 1
    table.insert(out, "\0\0")                -- length placeholder (uint16 BE)
    local headerFlagsChunkIndex = #out + 1
    table.insert(out, "\0")                  -- flags patched after completeness checks
    table.insert(out, "\0")                  -- reserved

    -- Listing block
    local cleanEntry = SafeTable(entry)
    local leaderKeystone = entryCreationKeyState.ResolveLeaderKeystoneContext()
    if terminalClear then
        cleanEntry = nil
        applicantIDs = nil
        leaderKeystone = nil
    end
    local listingActivityIDForRio = 0
    local listingKeyLevelForRio = 0
    local listingQuietSignature = nil
    if cleanEntry then
        -- Midnight 12.0 returns activityIDs (table) on the primary listing —
        -- legacy entry.activityID is nil. Fall back to legacy field for
        -- forward-compat with future API renames.
        local activityIDs = SafeTable(cleanEntry.activityIDs)
        local activityID = SafeNumber(activityIDs and activityIDs[1], 0)
        if activityID <= 0 then
            activityID = SafeNumber(cleanEntry.activityID, 0)
        end
        activityID = math.floor(activityID)
        if activityID < 0 then activityID = 0 end

        local questID = math.floor(SafeNumber(cleanEntry.questID, 0))
        if questID < 0 then questID = 0 end

        local activityInfo = _GetActivityInfoForListing(activityID, questID)

        local dungeonName = "?"
        local categoryID = 0
        local difficultyID = 0
        if activityInfo then
            dungeonName = _ActivityInfoListingName(activityInfo)
            categoryID = math.floor(SafeNumber(activityInfo.categoryID, 0))
            difficultyID = math.floor(SafeNumber(activityInfo.difficultyID, 0))
        end
        local isMythicPlus = entryCreationKeyState.ListingAllowsKeystoneTarget(activityInfo)
        -- Delves/follower dungeons/scenarios ride the generic non-Mythic+ path
        -- (keyLevel 0); NPC companions occupy no party slots, so the roster ships unchanged.

        -- Strip player-link |Kxxx|k from listing name after SafeStr has
        -- handled secret-tagged strings and regular WoW escape sequences.
        local listingName = SafeStr(cleanEntry.name, "?")
        local listingComment = SafeStr(cleanEntry.comment, "?")

        local keyLevel = 0
        if isMythicPlus then
            keyLevel = _GetListingKeystoneLevel(
                activityID,
                questID,
                listingName,
                listingComment,
                activityInfo
            )
            if keyLevel == 0 then
                local ownedActivityID, _ownedGroupID, ownedLevel, ownedInfo =
                    _GetOwnedKeystoneListingInfo()
                local shouldUseOwnedKeystone = ownedLevel > 0
                    and ownedActivityID > 0
                    and ownedInfo
                    and entryCreationKeyState.CanUseOwnedKeystoneForListingFallback()
                    and (ownedActivityID == activityID
                        or entryCreationKeyState.IsGenericKeystoneListing(activityInfo, dungeonName))
                if shouldUseOwnedKeystone then
                    keyLevel = ownedLevel
                    activityID = ownedActivityID
                    ---@cast ownedInfo table
                    dungeonName = _ActivityInfoListingName(ownedInfo)
                    categoryID = math.floor(SafeNumber(ownedInfo.categoryID, categoryID))
                    difficultyID = math.floor(SafeNumber(ownedInfo.difficultyID, difficultyID))
                elseif leaderKeystone and entryCreationKeyState.LeaderKeystoneMatchesListing(
                    leaderKeystone, activityInfo, dungeonName
                ) then
                    keyLevel = leaderKeystone.level
                end
            end
        end
        listingActivityIDForRio = activityID
        listingKeyLevelForRio = keyLevel
        local listingQuietOut = {}
        table.insert(listingQuietOut, _Uint32BE(activityID))
        table.insert(listingQuietOut, _Uint32BE(questID))
        table.insert(listingQuietOut, _Uint16BE(categoryID))
        table.insert(listingQuietOut, _Uint16BE(difficultyID))
        table.insert(listingQuietOut, string.char(math.min(keyLevel, 255)))
        _PackCleanLenStr(listingQuietOut, dungeonName)
        _PackCleanLenStr(listingQuietOut, listingName)
        _PackCleanLenStr(listingQuietOut, listingComment)
        listingQuietSignature = table.concat(listingQuietOut)

        table.insert(out, string.char(1))
        table.insert(out, _Uint32BE(activityID))
        table.insert(out, _Uint16BE(categoryID))
        table.insert(out, _Uint16BE(difficultyID))
        table.insert(out, string.char(math.min(keyLevel, 255)))
        _PackCleanLenStr(out, dungeonName)
        _PackCleanLenStr(out, listingName)
        _PackCleanLenStr(out, listingComment)
    else
        table.insert(out, string.char(0))
    end

    -- Single player-identity read per snapshot. The version block needs the
    -- full "Name-Realm" host name and bare same-realm applicants need the
    -- player realm for RaiderIO lookups; deriving both from one cleaned
    -- read keeps the 0.5s transport poll at a single UnitFullName("player").
    -- The derived realm is a plain split of the already SafeStr-cleaned
    -- name, so no additional API read can taint the transport.
    local playerFullName = _UnitFullNameForTransport("player")
    local playerRealm = ""
    do
        local dash = playerFullName:find("-", 1, true)
        if dash then playerRealm = playerFullName:sub(dash + 1) end
    end

    -- Version block — emitted in EVERY snapshot. Companion mid-session launch
    -- (user opens companion AFTER hosting LFG) misses session start; without
    -- VERSION in every shot, companion never learns realm/region and all
    -- same-realm applicants get empty realm → derive_server_slug("") → WCL
    -- "Server not found" silently for the rest of the session. Cost is
    -- ~30-60 bytes per shot (addon+game version strings + region byte + 12-char
    -- realm-qualified name) — negligible vs. QR Version 25-30 capacity.
    table.insert(out, string.char(1))
    _PackCleanLenStr(out, SafeStr(ADDON_VERSION, "?"))
    local gameVer = SafeStr((GetBuildInfo and select(1, GetBuildInfo())) or "?", "?")
    _PackCleanLenStr(out, gameVer)
    local regionID = math.floor(SafeNumber(GetCurrentRegion and GetCurrentRegion(), 0))
    if regionID < 0 then regionID = 0 elseif regionID > 255 then regionID = 0 end
    table.insert(out, string.char(regionID))
    -- Secret-safety: the raw UnitFullName("player") read that used to live
    -- here ran without pcall/nil-guard on every snapshot. The single
    -- pcall/SafeStr-cleaned helper above returns "" when the name is
    -- unavailable, so "?" still marks an unknown host exactly as before.
    -- The hoisted read is shared with the applicant realm below.
    local fullName = playerFullName
    if fullName == "" then fullName = "?" end
    _PackCleanLenStr(out, fullName)

    local leaderQuietOut = {}
    if leaderKeystone and leaderKeystone.level > 0 then
        table.insert(leaderQuietOut, string.char(_ClampUInt8(leaderKeystone.level)))
        table.insert(leaderQuietOut, _Uint16BE(leaderKeystone.challengeMapID))
        _PackCleanLenStr(leaderQuietOut, leaderKeystone.playerName)
        if not cleanEntry then
            listingKeyLevelForRio = leaderKeystone.level
        end
        table.insert(out, string.char(1))
        table.insert(out, string.char(_ClampUInt8(leaderKeystone.level)))
        table.insert(out, _Uint16BE(leaderKeystone.challengeMapID))
        _PackCleanLenStr(out, leaderKeystone.playerName)
    else
        table.insert(out, string.char(0))
    end
    local leaderQuietSignature = table.concat(leaderQuietOut)

    -- Applicants — filter out DEAD_STATUSES + sort by ID for hash stability
    local validAppIDs, validAppAPITokens, seenApplicantIDs = {}, {}, {}
    local validAppMemberCounts, validAppOrder = {}, {}
    local applicantsIncomplete = applicantsUnavailable
    local expectedApplicantMemberCount = 0
    local cleanApplicantIDs = SafeTable(applicantIDs) or {}
    for _, rawID in ipairs(cleanApplicantIDs) do
        local id, info, apiID = entryCreationKeyState.GetApplicantInfoForTransport(rawID)
        if id and info and not seenApplicantIDs[id] then
            seenApplicantIDs[id] = true
            local status = _GetApplicantApplicationStatus(info)
            if type(status) ~= "string" or status == "" then
                -- Unknown status cannot establish that an applicant is still
                -- active. Preserve the companion's prior applicant domain until
                -- a complete read can confirm invite/removal transitions.
                applicantsIncomplete = true
            elseif not APP_DEAD_STATUSES[status] then
                local rawMemberCount = math.floor(SafeNumber(info.numMembers, 0))
                if rawMemberCount < 1 or rawMemberCount > 5 then
                    applicantsIncomplete = true
                end
                local memberCount = rawMemberCount
                if memberCount > 5 then memberCount = 5 end
                if memberCount > 0 then
                    local appIndex = #validAppIDs + 1
                    validAppIDs[appIndex] = id
                    validAppAPITokens[appIndex] = apiID or id
                    validAppMemberCounts[appIndex] = memberCount
                    validAppOrder[appIndex] = appIndex
                    expectedApplicantMemberCount =
                        expectedApplicantMemberCount + memberCount
                end
            end
        else
            applicantsIncomplete = true
        end
    end
    table.sort(validAppOrder, function(a, b)
        return validAppIDs[a] < validAppIDs[b]
    end)

    -- Reuse member reads across nearby 0.5s polls, but refresh within two
    -- seconds: spec, equipment and temporarily restricted fields can change
    -- without any applicant ID/member-count change. Keyed by clean wire identity
    -- (applicant ID + member index) — never by secret/opaque API tokens, which
    -- must not drive table keys or comparisons. Listing/session boundaries and
    -- manual reset also drop the cache even if Blizzard reuses applicant IDs.
    local applicantRosterFingerprint = 0
    for _, appIndex in ipairs(validAppOrder) do
        applicantRosterFingerprint =
            ((applicantRosterFingerprint * 33) + validAppIDs[appIndex]) % 4294967296
        applicantRosterFingerprint =
            ((applicantRosterFingerprint * 33) + validAppMemberCounts[appIndex]) % 4294967296
    end
    local memberInfoCache = entryCreationKeyState.applicantMemberInfoCache
    local memberInfoCacheTime = GetTime()
    if not memberInfoCache
       or memberInfoCache.rosterFingerprint ~= applicantRosterFingerprint
       or memberInfoCacheTime - memberInfoCache.createdAt >= 2
       or memberInfoCacheTime < memberInfoCache.createdAt then
        memberInfoCache = {
            rosterFingerprint = applicantRosterFingerprint,
            createdAt = memberInfoCacheTime,
            rows = {},
        }
        entryCreationKeyState.applicantMemberInfoCache = memberInfoCache
    end
    local memberInfoRows = memberInfoCache.rows

    -- Wire format v2: emit one block per group member (was: only the leader).
    -- Single-pass shadow-table approach — count is derived from successfully-
    -- emitted blocks, not from numMembers sum, so:
    --   (a) no count/emit race possible (header count cannot disagree with
    --       what was actually appended);
    --   (b) detects GetApplicantMemberInfo returning nil for transient
    --       member-load lag (rare; members 2+ may lag by ≤1 frame on first
    --       list-update). One missing member makes the whole applicant domain
    --       non-authoritative until a later complete snapshot replaces it.
    -- Per-block byte layout (v5):
    --   uint32 applicant_id, u8 member_idx (1-based), u8 class_id,
    --   u16 spec_id, u16 ilvl, u16 score, u16 main_score,
    --   u8 rio_profile, u8 rio_best_key, u8 rio_best_dungeon_key,
    --   u8 rio_timed_at_or_above, u8 rio_timed_at_or_above_minus1,
    --   u8 rio_timed_at_or_above_minus2, u8 rio_completed_at_or_above_minus1,
    --   u8 rio_dungeon_count, u8 role, len-prefixed name.
    local memberOut = {}
    local emittedCount = 0
    for _, appIndex in ipairs(validAppOrder) do
        local appID = validAppIDs[appIndex]
        local apiToken = validAppAPITokens[appIndex]
        for m = 1, validAppMemberCounts[appIndex] do
            local memberOK, rawMemberName, memberClass, memberILvl,
                  memberRole, memberScore, memberSpecID
            local cachedMember = memberInfoRows[appID .. ":" .. m]
            if cachedMember then
                memberOK, rawMemberName, memberClass, memberILvl,
                memberRole, memberScore, memberSpecID =
                    cachedMember[1], cachedMember[2], cachedMember[3],
                    cachedMember[4], cachedMember[5], cachedMember[6],
                    cachedMember[7]
            else
                memberOK, rawMemberName, memberClass, memberILvl,
                memberRole, memberScore, memberSpecID =
                    entryCreationKeyState.GetApplicantMemberInfoForTransport(apiToken, m)
            end
            local memberName = SafeStr(rawMemberName, "")
            -- Never cache failures, secrets, or placeholder names. The cache
            -- miss would delay recovery until the next cache expiry: a
            -- one-frame backend lag or combat-secret name must recover on
            -- the next eligible scan. Uncached misses re-read on the next 0.5s poll
            -- (bounded: <=5 members per applicant). The single SafeStr above
            -- serves both the cache decision and the emit path, so the reuse
            -- budgets are unchanged.
            if cachedMember == nil
               and memberOK
               and not IsSecretValue(rawMemberName)
               and not _IsPlaceholderCleanUnitName(memberName) then
                memberInfoRows[appID .. ":" .. m] = {
                    memberOK, rawMemberName, memberClass, memberILvl,
                    memberRole, memberScore, memberSpecID,
                }
            end
            if memberOK and not _IsPlaceholderCleanUnitName(memberName) then
                local classToken = SafeEnumKey(memberClass, "")
                local roleToken = SafeEnumKey(memberRole, "DAMAGER")
                table.insert(memberOut, _Uint32BE(appID))
                table.insert(memberOut, string.char(m))
                table.insert(memberOut, string.char(CLASS_NAME_TO_ID[classToken] or 0))
                table.insert(memberOut, _Uint16BE(_ClampUInt16(memberSpecID)))
                table.insert(memberOut, _Uint16BE(_ClampUInt16(
                    SafeRoundedNumber(memberILvl, 0)
                )))
                table.insert(memberOut, _Uint16BE(_ClampUInt16(
                    SafeRoundedNumber(memberScore, 0)
                )))
                local rioSummary = _GetRaiderIOMPlusSummaryForCleanName(
                    _RaiderIOProfileLookupNameFromCleanName(memberName, playerRealm),
                    listingActivityIDForRio,
                    listingKeyLevelForRio
                )
                entryCreationKeyState.AppendRaiderIOMPlusSummary(memberOut, rioSummary)
                table.insert(memberOut, string.char(ROLE_NAME_TO_BYTE[roleToken] or 2))
                _PackCleanLenStr(memberOut, memberName)
                emittedCount = emittedCount + 1
            end
        end
    end

    -- The member block is already fully ordered. Append its serialized bytes as
    -- one chunk instead of copying every field chunk into the outer payload on
    -- each transport poll.
    local memberPayload = table.concat(memberOut)
    if emittedCount < expectedApplicantMemberCount then
        applicantsIncomplete = true
    end
    if applicantsIncomplete then
        memberPayload = ""
        emittedCount = 0
    end
    table.insert(out, _Uint16BE(emittedCount))
    table.insert(out, memberPayload)
    entryCreationKeyState.lastPayloadApplicantCount = emittedCount

    local rosterPayload, rosterCount = "", 0
    local rosterIncomplete = false
    local rosterQuietSignature, rosterQuietHasUnknownSpec, rosterQuietInRaid =
        nil, false, false
    if not terminalClear and not rosterUnavailable then
        rosterPayload, rosterCount, rosterQuietSignature,
        rosterQuietHasUnknownSpec, rosterQuietInRaid, rosterIncomplete =
            BuildRosterPayloadRows(
                listingActivityIDForRio,
                listingKeyLevelForRio,
                playerRealm
            )
    end
    -- Complete roster identities can travel even when LFG is unreadable.
    -- A zero specialization can be enriched later without inventing a member.
    rosterIncomplete = rosterIncomplete
        or (not rosterQuietInRaid and rosterQuietHasUnknownSpec
            and entry ~= nil)
    entryCreationKeyState.lastPayloadRosterIncomplete = rosterIncomplete
    if rosterIncomplete then
        rosterPayload = ""
        rosterCount = 0
        rosterQuietSignature = nil
        rosterQuietHasUnknownSpec = false
        rosterQuietInRaid = false
    end
    entryCreationKeyState.lastPayloadRosterCount = rosterCount
    rosterUnavailable = rosterUnavailable or rosterIncomplete
    if rosterUnavailable then
        headerFlags = headerFlags + 0x04
    end
    if applicantsIncomplete then
        headerFlags = headerFlags + 0x08
    end
    -- Preserve v9 bytes for ordinary and roster-only frames so an older paired
    -- companion keeps working during rollout. v11 is used only when the new
    -- applicant-authority bit is required; older readers then fail closed on
    -- precisely the generation they cannot apply safely.
    out[wireVersionChunkIndex] = string.char(applicantsIncomplete and 0x0B or 0x09)
    out[headerFlagsChunkIndex] = string.char(headerFlags)
    if cleanEntry and not applicantsIncomplete and not rosterUnavailable
       and #validAppOrder == 0
       and rosterCount == 5
       and rosterQuietSignature
       and not rosterQuietInRaid
       and not rosterQuietHasUnknownSpec then
        local quietOut = {}
        local listingSig = listingQuietSignature or ""
        table.insert(quietOut, _Uint16BE(#listingSig))
        table.insert(quietOut, listingSig)
        table.insert(quietOut, _Uint16BE(#leaderQuietSignature))
        table.insert(quietOut, leaderQuietSignature)
        table.insert(quietOut, _Uint16BE(#rosterQuietSignature))
        table.insert(quietOut, rosterQuietSignature)
        entryCreationKeyState.lastPayloadQuietFullPartySignature = table.concat(quietOut)
    end
    table.insert(out, _Uint16BE(rosterCount))
    table.insert(out, rosterPayload)

    -- Patch the dedicated length chunk before concat so finalization does not
    -- copy almost the entire body through substring slicing. CRC32 and the
    -- runtime dedup hash then share one body scan; only the four CRC trailer
    -- bytes need to be folded into the hash afterward.
    local bodyLength = 0
    for i = 1, #out do bodyLength = bodyLength + #out[i] end
    local totalLength = bodyLength + 4
    entryCreationKeyState.lastPayloadTotalBytes = totalLength
    if totalLength > 65535 then
        entryCreationKeyState.lastPayloadBuildError =
            "complete snapshot exceeds APS1 uint16 length limit (" ..
            tostring(totalLength) .. " bytes)"
        return nil, nil
    end
    out[lengthChunkIndex] = _Uint16BE(totalLength)
    local crc, snapshotHash = _CRC32AndSnapshotHash(out)
    local crcBytes = _Uint32BE(crc)
    for i = 1, #crcBytes do
        snapshotHash = ((snapshotHash * 33) + string.byte(crcBytes, i)) % 4294967296
    end
    out[#out + 1] = crcBytes
    return table.concat(out), snapshotHash
end

entryCreationKeyState.ClearQROverflowTransport = function(reason)
    local state = entryCreationKeyState.qrOverflowState
    if state and reason == "superseded" then
        entryCreationKeyState.qrOverflowSupersededCount =
            (entryCreationKeyState.qrOverflowSupersededCount or 0) + 1
    end
    if state
       and entryCreationKeyState.qrInteractionOverflowTaintedGeneration
           == state.generation then
        entryCreationKeyState.qrInteractionOverflowTaintedGeneration = nil
    end
    entryCreationKeyState.qrOverflowState = nil
end

entryCreationKeyState.EnsureQROverflowStreamID = function()
    if entryCreationKeyState.qrOverflowStreamID then
        return entryCreationKeyState.qrOverflowStreamID
    end
    -- A new addon load is a new producer stream. GetServerTime supplies a
    -- wall-clock epoch while GetTime's millisecond component distinguishes a
    -- rapid /reload inside the same second. The companion uses screenshot
    -- source ordering when streams change; this value is identity, not trust.
    local serverSeconds = math.floor(SafeNumber(
        GetServerTime and GetServerTime(), 0
    ))
    local clientMillis = math.floor(SafeNumber(
        GetTime and GetTime(), 0
    ) * 1000)
    local streamID = (serverSeconds * 1009 + clientMillis * 9176 + 1) % 4294967296
    if streamID == 0 then streamID = 1 end
    entryCreationKeyState.qrOverflowStreamID = streamID
    return streamID
end

entryCreationKeyState.ReadUint32BE = function(value, offset)
    offset = offset or 1
    return string.byte(value, offset) * 16777216
        + string.byte(value, offset + 1) * 65536
        + string.byte(value, offset + 2) * 256
        + string.byte(value, offset + 3)
end

entryCreationKeyState.StartQROverflowTransport = function(
    logicalPayload,
    logicalHash,
    dirtyGeneration,
    applicantCount,
    rosterIncomplete,
    quietSignature,
    lfgUnavailable
)
    if type(logicalPayload) ~= "string" or #logicalPayload < 13 then
        return nil, "complete APS1 payload is unavailable"
    end
    if #logicalPayload > 65535 then
        return nil, "complete APS1 payload exceeds 65535 bytes"
    end
    local chunkBytes = entryCreationKeyState.QR_OVERFLOW_FRAGMENT_BYTES
    local chunkCount = math.ceil(#logicalPayload / chunkBytes)
    if chunkCount < 2 then
        return nil, "overflow payload unexpectedly fits one fragment"
    end
    if chunkCount > entryCreationKeyState.QR_OVERFLOW_MAX_FRAGMENTS then
        return nil, "overflow requires " .. tostring(chunkCount) ..
            " fragments (max " ..
            tostring(entryCreationKeyState.QR_OVERFLOW_MAX_FRAGMENTS) .. ")"
    end
    local generation =
        ((entryCreationKeyState.qrOverflowGenerationCounter or 0) + 1)
        % 4294967296
    if generation == 0 then generation = 1 end
    entryCreationKeyState.qrOverflowGenerationCounter = generation
    local state = {
        streamID = entryCreationKeyState.EnsureQROverflowStreamID(),
        generation = generation,
        logicalPayload = logicalPayload,
        logicalHash = logicalHash,
        logicalCRC = entryCreationKeyState.ReadUint32BE(
            logicalPayload,
            #logicalPayload - 3
        ),
        logicalBytes = #logicalPayload,
        chunkCount = chunkCount,
        chunkIndex = 0,
        pass = 1,
        queuedNewer = false,
        dirtyGeneration = dirtyGeneration or 0,
        applicantCount = applicantCount or 0,
        rosterIncomplete = rosterIncomplete == true,
        quietSignature = quietSignature,
        lfgUnavailable = lfgUnavailable == true,
        failure = nil,
    }
    entryCreationKeyState.qrOverflowState = state
    entryCreationKeyState.qrOverflowLastFailure = nil
    return state, nil
end

entryCreationKeyState.BuildQROverflowFragment = function(state)
    if type(state) ~= "table" or type(state.logicalPayload) ~= "string" then
        return nil, "overflow state is unavailable"
    end
    local index = math.floor(SafeNumber(state.chunkIndex, 0))
    local count = math.floor(SafeNumber(state.chunkCount, 0))
    if index < 0 or index >= count then
        return nil, "overflow fragment index is out of range"
    end
    local chunkBytes = entryCreationKeyState.QR_OVERFLOW_FRAGMENT_BYTES
    local first = index * chunkBytes + 1
    local chunk = string.sub(state.logicalPayload, first, first + chunkBytes - 1)
    local out = {
        "APS1",
        string.char(entryCreationKeyState.QR_OVERFLOW_WIRE_VERSION),
        "\0\0",
        "\0",
        "\0",
        _Uint32BE(state.streamID),
        _Uint32BE(state.generation),
        _Uint16BE(index),
        _Uint16BE(count),
        _Uint16BE(state.logicalBytes),
        _Uint32BE(state.logicalCRC),
        chunk,
    }
    local totalLength = 31 + #chunk
    out[3] = _Uint16BE(totalLength)
    local crc = _CRC32AndSnapshotHash(out)
    out[#out + 1] = _Uint32BE(crc)
    return table.concat(out), nil
end

entryCreationKeyState.AdvanceQROverflowTransport = function(state)
    if state ~= entryCreationKeyState.qrOverflowState then
        return false, false
    end
    state.chunkIndex = state.chunkIndex + 1
    if state.chunkIndex < state.chunkCount then
        return false, false
    end
    state.chunkIndex = 0
    local completedPass = state.pass
    if state.queuedNewer then
        entryCreationKeyState.ClearQROverflowTransport("superseded")
        return true, false
    end
    state.pass = state.pass + 1
    if state.pass > entryCreationKeyState.QR_OVERFLOW_MIN_SENDS then
        entryCreationKeyState.ClearQROverflowTransport("complete")
        return true, true
    end
    return completedPass > 0, false
end

local _addonNS = select(2, ...)
if type(_addonNS.ApplicantScoutFixtureHarness) == "table" then
    _addonNS.ApplicantScoutFixtureHarness.SetupPVEFrameMovement =
        _SetupPVEFrameMovement
    _addonNS.ApplicantScoutFixtureHarness.SafeNumber = SafeNumber
    _addonNS.ApplicantScoutFixtureHarness.Uint32BE = _Uint32BE
    _addonNS.ApplicantScoutFixtureHarness.Uint16BE = _Uint16BE
    _addonNS.ApplicantScoutFixtureHarness.ClampUInt16 = _ClampUInt16
    _addonNS.ApplicantScoutFixtureHarness.ClampUInt8 = _ClampUInt8
    _addonNS.ApplicantScoutFixtureHarness.BuildPayload = BuildPayload
    _addonNS.ApplicantScoutFixtureHarness.AcquireScreenshotCVarLease =
        AcquireScreenshotCVarLease
    _addonNS.ApplicantScoutFixtureHarness.ReleaseScreenshotCVarLease =
        ReleaseScreenshotCVarLease
    _addonNS.ApplicantScoutFixtureHarness.SetApplicantTransportAdapters = function(
        infoAdapter,
        memberAdapter
    )
        entryCreationKeyState.GetApplicantInfoForTransport = infoAdapter
        entryCreationKeyState.GetApplicantMemberInfoForTransport = memberAdapter
        entryCreationKeyState.applicantMemberInfoCache = nil
    end
    -- Fixtures that mutate the member data source behind an unchanged
    -- applicant roster can reset the cache without advancing the fixture clock.
    _addonNS.ApplicantScoutFixtureHarness.ResetApplicantMemberInfoCache = function()
        entryCreationKeyState.applicantMemberInfoCache = nil
    end
    _addonNS.ApplicantScoutFixtureHarness.BuildRosterPayloadRows = BuildRosterPayloadRows
    _addonNS.ApplicantScoutFixtureHarness.GetRaiderIOMPlusSummaryForCleanName =
        _GetRaiderIOMPlusSummaryForCleanName
    _addonNS.ApplicantScoutFixtureHarness.GetListingKeystoneLevel =
        _GetListingKeystoneLevel
    _addonNS.ApplicantScoutFixtureHarness.StartQROverflowTransport =
        entryCreationKeyState.StartQROverflowTransport
    _addonNS.ApplicantScoutFixtureHarness.BuildQROverflowFragment =
        entryCreationKeyState.BuildQROverflowFragment
    _addonNS.ApplicantScoutFixtureHarness.AdvanceQROverflowTransport =
        entryCreationKeyState.AdvanceQROverflowTransport
    _addonNS.ApplicantScoutFixtureHarness.StartSession = StartSession
    _addonNS.ApplicantScoutFixtureHarness.EndSession = EndSession
    _addonNS.ApplicantScoutFixtureHarness.CheckSessionTransition =
        CheckSessionTransition
    _addonNS.ApplicantScoutFixtureHarness.EnsureRosterInspectBatchBeforeSnapshot =
        entryCreationKeyState.EnsureRosterInspectBatchBeforeSnapshot
    _addonNS.ApplicantScoutFixtureHarness.ScheduleRosterLoadRetry =
        entryCreationKeyState.ScheduleRosterLoadRetry
    _addonNS.ApplicantScoutFixtureHarness.ShouldAttemptRosterLoad =
        entryCreationKeyState.ShouldAttemptRosterLoad
    _addonNS.ApplicantScoutFixtureHarness.ClearRosterLoadRetryState =
        entryCreationKeyState.ClearRosterLoadRetryState
    _addonNS.ApplicantScoutFixtureHarness.RosterLoadRetryState = function()
        return {
            attempt = entryCreationKeyState.rosterLoadRetryAttempt or 0,
            deadline = entryCreationKeyState.rosterLoadRetryDeadline,
            ready = entryCreationKeyState.rosterLoadRetryReady == true,
            exhausted = entryCreationKeyState.rosterLoadRetryExhausted == true,
            combatDeferred =
                entryCreationKeyState.rosterInspectBatchCombatDeferred == true,
            blockReason = entryCreationKeyState.rosterInspectBatchLastBlockReason,
        }
    end
    _addonNS.ApplicantScoutFixtureHarness.RosterInspectFailureState = function(guid)
        guid = SafeStr(guid, "")
        return {
            failures = entryCreationKeyState.rosterInspectFailuresByGUID[guid] or 0,
            retryAfter = entryCreationKeyState.rosterInspectRetryAfterByGUID[guid],
            exhausted = entryCreationKeyState.rosterInspectExhaustedGUIDs[guid] == true,
        }
    end
    _addonNS.ApplicantScoutFixtureHarness.OnRosterInspectReady = _OnRosterInspectReady
    _addonNS.ApplicantScoutFixtureHarness.LastPayloadRosterCount = function()
        return entryCreationKeyState.lastPayloadRosterCount
    end
    _addonNS.ApplicantScoutFixtureHarness.OnLeaderKeystoneData =
        entryCreationKeyState.OnLeaderKeystoneData
    _addonNS.ApplicantScoutFixtureHarness.SendLibKeystoneAddonMessage =
        entryCreationKeyState.SendLibKeystoneAddonMessage
    _addonNS.ApplicantScoutFixtureHarness.RequestLeaderKeystone =
        entryCreationKeyState.RequestLeaderKeystone
    _addonNS.ApplicantScoutFixtureHarness.GetLibKeystoneShim =
        entryCreationKeyState.GetLibKeystoneShim
    _addonNS.ApplicantScoutFixtureHarness.LibKeystoneShimHandleAddonMessage =
        entryCreationKeyState.LibKeystoneShimHandleAddonMessage
    _addonNS.ApplicantScoutFixtureHarness.ResolveLeaderKeystoneContext =
        entryCreationKeyState.ResolveLeaderKeystoneContext
    _addonNS.ApplicantScoutFixtureHarness.LeaderKeystoneRecoveryState = function()
        return {
            combatDeferred =
                entryCreationKeyState.leaderKeystoneContextCombatDeferred == true,
        }
    end
    _addonNS.ApplicantScoutFixtureHarness.LastPayloadRosterIncomplete = function()
        return entryCreationKeyState.lastPayloadRosterIncomplete == true
    end
    _addonNS.ApplicantScoutFixtureHarness.PrimeAutoHiPartyMembers =
        entryCreationKeyState.PrimeAutoHiPartyMembers
    _addonNS.ApplicantScoutFixtureHarness.ResetAutoHiPartyMembers =
        entryCreationKeyState.ResetAutoHiPartyMembers
    _addonNS.ApplicantScoutFixtureHarness.ScheduleAutoHiForNewPartyMembers =
        entryCreationKeyState.ScheduleAutoHiForNewPartyMembers
    _addonNS.ApplicantScoutFixtureHarness.SyncAutoHiInitialGroupState =
        entryCreationKeyState.SyncAutoHiInitialGroupState
    _addonNS.ApplicantScoutFixtureHarness.NormalizeAutoHiMessage =
        entryCreationKeyState.NormalizeAutoHiMessage
    _addonNS.ApplicantScoutFixtureHarness.AutoHiChatChannel =
        entryCreationKeyState.AutoHiChatChannel
    _addonNS.ApplicantScoutFixtureHarness.AutoHiGroupMemberCount =
        entryCreationKeyState.AutoHiGroupMemberCount
    _addonNS.ApplicantScoutFixtureHarness.IsGroupedForAutoHi =
        entryCreationKeyState.IsGroupedForAutoHi
    _addonNS.ApplicantScoutFixtureHarness.IsPartyForAutoHiNewMembers =
        entryCreationKeyState.IsPartyForAutoHiNewMembers
    _addonNS.ApplicantScoutFixtureHarness.CollectAutoHiPartyMemberGUIDs =
        entryCreationKeyState.CollectAutoHiPartyMemberGUIDs
    _addonNS.ApplicantScoutFixtureHarness.ScheduleAutoHiIfGroupJoined =
        entryCreationKeyState.ScheduleAutoHiIfGroupJoined
    -- Deferred lookup: ToggleSettingsPanel is defined after this harness
    -- block, so a direct reference would capture nil.
    _addonNS.ApplicantScoutFixtureHarness.ToggleSettingsPanel = function(...)
        return entryCreationKeyState.ToggleSettingsPanel(...)
    end
    _addonNS.ApplicantScoutFixtureHarness.AutoHiMaxBytes = function()
        return entryCreationKeyState.AUTO_HI_MAX_BYTES
    end
    _addonNS.ApplicantScoutFixtureHarness.AutoHiRetryState = function(kind)
        local tokenField, deadlineField, generationField =
            entryCreationKeyState.AutoHiRetryFields(kind)
        return {
            token = tokenField and entryCreationKeyState[tokenField] or nil,
            deadline = deadlineField and entryCreationKeyState[deadlineField] or nil,
            generation = generationField and entryCreationKeyState[generationField] or nil,
            pendingNewPartyMembers =
                entryCreationKeyState.HasPendingAutoHiNewPartyMembers(),
        }
    end
end

-- Resolve QR encoder reference (set by libs/qrencode.lua via addon namespace).
-- Nil-safe so BuildQRMatrix can show its missing-library diagnostic instead of
-- crashing at file load if the embedded QR library failed to populate ns.QR.
local _qrencode = _addonNS.QR and _addonNS.QR.qrcode
entryCreationKeyState.qrencodeAsync =
    _addonNS.QR and _addonNS.QR.qrcodeAsync

-- Acquire (or reuse from pool) a black-rectangle texture and position+size it.
-- Returns the texture or nil if pool exhausted (caller logs warning).
-- Pool grows as needed; never shrinks. Excess textures from prior larger QRs
-- are hidden, not destroyed (cheap reuse on next render).
entryCreationKeyState.QR_TEXTURE_RENDER_BUDGET = 6000  -- total pooled textures; per-frame work is chunked below
entryCreationKeyState.QR_TEXTURE_PAINT_CHUNK = 450     -- max texture ops per frame while painting one QR
entryCreationKeyState.QR_RUN_SCAN_ROWS_PER_FRAME = 12 -- bound matrix analysis work per frame
entryCreationKeyState.QR_RUN_STRIDE = 4               -- flat x, y, width, height values per run
entryCreationKeyState.QR_FAILURE_NOTICE_COOLDOWN_S = 30 -- keep persistent failures out of chat spam
entryCreationKeyState.QR_PIXEL_UI_REFERENCE_HEIGHT = 768 -- WoW's physical-pixel conversion baseline
entryCreationKeyState.QR_LARGE_PAYLOAD_BYTES = 512 -- prefer hex/L before raw byte mode for applicant bursts
entryCreationKeyState.GetQRModuleUISize = function()
    local pixelUtil = SafeTable(_G.PixelUtil)
    local convert = pixelUtil and pixelUtil.ConvertPixelsToUIForRegion
    if type(convert) == "function" and qrFrame then
        local ok, converted = pcall(convert, QR_MODULE_PX, qrFrame)
        converted = ok and SafeNumber(converted, nil) or nil
        if converted and converted > 0 then return converted end
    end
    -- Mirror PixelUtil's conversion when the helper is absent or rejects the
    -- region. Raw UI units would reintroduce fractional physical module widths.
    local getPhysicalScreenSize = _G.GetPhysicalScreenSize
    local getEffectiveScale = qrFrame and qrFrame.GetEffectiveScale
    if type(getPhysicalScreenSize) == "function"
       and type(getEffectiveScale) == "function" then
        local screenOK, _, physicalHeight = pcall(getPhysicalScreenSize)
        local scaleOK, effectiveScale = pcall(getEffectiveScale, qrFrame)
        physicalHeight = screenOK and SafeNumber(physicalHeight, nil) or nil
        effectiveScale = scaleOK and SafeNumber(effectiveScale, nil) or nil
        if physicalHeight and physicalHeight > 0
           and effectiveScale and effectiveScale > 0 then
            local uiUnitFactor =
                entryCreationKeyState.QR_PIXEL_UI_REFERENCE_HEIGHT / physicalHeight
            return QR_MODULE_PX * uiUnitFactor / effectiveScale
        end
    end
    -- Last-resort compatibility for clients without either conversion API.
    return QR_MODULE_PX
end

local function _AcquireQRTexture(x, y, w, h)
    if qrTextureUsed >= entryCreationKeyState.QR_TEXTURE_RENDER_BUDGET then
        return nil
    end
    qrTextureUsed = qrTextureUsed + 1
    local t = qrTexturePool[qrTextureUsed]
    if not t then
        t = qrFrame:CreateTexture(nil, "BORDER")
        t:SetColorTexture(0, 0, 0, 1)
        qrTexturePool[qrTextureUsed] = t
    end
    t:ClearAllPoints()
    t:SetSize(w, h)
    t:SetPoint("TOPLEFT", qrFrame, "TOPLEFT", x, -y)
    t:Show()
    entryCreationKeyState.qrTextureVisibleHighWater = math.max(
        entryCreationKeyState.qrTextureVisibleHighWater or 0,
        qrTextureUsed
    )
    return t
end

local function _BuildQRBlackRunsAsync(
    matrix,
    quiet_offset,
    module_ui_size,
    limit,
    jobGen,
    onComplete
)
    local runs = {}
    local runCount = 0
    local nextRow = 1

    local function AddRun(x_start, y, run_len)
        runCount = runCount + 1
        if limit and runCount > limit then
            onComplete(nil, runCount)
            return false
        end
        local baseIndex = #runs
        runs[baseIndex + 1] = quiet_offset + (x_start - 1) * module_ui_size
        runs[baseIndex + 2] = quiet_offset + (y - 1) * module_ui_size
        runs[baseIndex + 3] = run_len * module_ui_size
        runs[baseIndex + 4] = module_ui_size
        return true
    end

    local function ContinueBuild()
        if entryCreationKeyState.qrPaintJobGen ~= jobGen then return end
        local chunkEnd = math.min(
            #matrix,
            nextRow + entryCreationKeyState.QR_RUN_SCAN_ROWS_PER_FRAME - 1
        )
        for y = nextRow, chunkEnd do
            local row = matrix[y]
            local x_start = nil
            for x = 1, #row do
                local is_black = (row[x] or 0) > 0
                if is_black then
                    if x_start == nil then x_start = x end
                elseif x_start ~= nil then
                    local run_len = x - x_start
                    if not AddRun(x_start, y, run_len) then return end
                    x_start = nil
                end
            end
            if x_start ~= nil then
                local run_len = #row - x_start + 1
                if not AddRun(x_start, y, run_len) then return end
            end
        end
        nextRow = chunkEnd + 1
        if nextRow <= #matrix then
            C_Timer.After(0, ContinueBuild)
        else
            onComplete(runs, runCount)
        end
    end

    -- Always yield after QR encoding. Large Version 40 matrices have already
    -- consumed most of the current script watchdog budget before this scan.
    C_Timer.After(0, ContinueBuild)
end

if type(_addonNS.ApplicantScoutFixtureHarness) == "table" then
    _addonNS.ApplicantScoutFixtureHarness.BuildQRBlackRunsAsync = _BuildQRBlackRunsAsync
    _addonNS.ApplicantScoutFixtureHarness.GetQRModuleUISize =
        entryCreationKeyState.GetQRModuleUISize
    _addonNS.ApplicantScoutFixtureHarness.SetQRPaintJobGeneration = function(value)
        entryCreationKeyState.qrPaintJobGen = value
    end
    _addonNS.ApplicantScoutFixtureHarness.SetQRFrameForTests = function(value)
        qrFrame = value
    end
end

-- Paint pre-built row runs into the frame. Matrix analysis and encode-mode
-- fallback complete asynchronously before this function starts.
local function PaintQR(matrix, runs, runCount, module_ui_size, jobGen, onComplete)
    local rows = #matrix
    local total_modules = rows + 2 * QR_QUIET_ZONE   -- assume square QR
    local frame_ui = total_modules * module_ui_size

    qrFrame:SetSize(frame_ui, frame_ui)
    qrCurrentSize = frame_ui
    -- An active drag owns the anchor until its stop handler saves it.
    if not qrFrame.apsMoving then _ApplyQRFramePosition() end

    qrTextureUsed = 0
    local runIndex = 1

    local function CompletePaint(success)
        if entryCreationKeyState.qrPaintJobGen ~= jobGen then return end
        entryCreationKeyState.qrPaintInProgress = false
        if not success and APSPrint then
            APSPrint("WARN: QR render exceeded pooled texture budget " ..
                     entryCreationKeyState.QR_TEXTURE_RENDER_BUDGET .. " — rendered QR is INCOMPLETE; companion will fail to decode")
        end
        if onComplete then onComplete(success) end
    end

    local function FinishPaint(success)
        if entryCreationKeyState.qrPaintJobGen ~= jobGen then return end
        -- Hide leftovers in the same bounded chunks as painting. Keep the
        -- visible high-water mark until cleanup completes: if a timer callback
        -- is aborted, the watchdog can retry and the next job still knows how
        -- far the stale black textures extend.
        local cleanupIndex = qrTextureUsed + 1
        local cleanupTarget = entryCreationKeyState.qrTextureVisibleHighWater or 0

        local function ContinueCleanup()
            if entryCreationKeyState.qrPaintJobGen ~= jobGen then return end
            local chunkEnd = math.min(
                cleanupTarget,
                cleanupIndex + entryCreationKeyState.QR_TEXTURE_PAINT_CHUNK - 1
            )
            for i = cleanupIndex, chunkEnd do
                local t = qrTexturePool[i]
                if t then t:Hide() end
            end
            cleanupIndex = chunkEnd + 1
            if cleanupIndex <= cleanupTarget then
                C_Timer.After(0, ContinueCleanup)
                return
            end
            entryCreationKeyState.qrTextureVisibleHighWater = qrTextureUsed
            CompletePaint(success)
        end

        if cleanupIndex <= cleanupTarget then
            C_Timer.After(0, ContinueCleanup)
        else
            entryCreationKeyState.qrTextureVisibleHighWater = qrTextureUsed
            CompletePaint(success)
        end
    end

    local function ContinuePaint()
        if entryCreationKeyState.qrPaintJobGen ~= jobGen then return end
        local chunkEnd = math.min(
            runCount,
            runIndex + entryCreationKeyState.QR_TEXTURE_PAINT_CHUNK - 1
        )
        while runIndex <= chunkEnd do
            local baseIndex = (runIndex - 1) * entryCreationKeyState.QR_RUN_STRIDE
            if not _AcquireQRTexture(
                runs[baseIndex + 1],
                runs[baseIndex + 2],
                runs[baseIndex + 3],
                runs[baseIndex + 4]
            ) then
                FinishPaint(false)
                return
            end
            runIndex = runIndex + 1
        end
        if runIndex > runCount then
            FinishPaint(true)
            return
        end
        C_Timer.After(0, ContinuePaint)
    end

    C_Timer.After(0, ContinuePaint)
    return true
end

-- Hex-encode bytes as uppercase ASCII. WHY: legacy companions only know the
-- original text-QR path (`bytes.fromhex(text)` on the Python side), and hex
-- also keeps small/medium payloads in QR alphanumeric mode which is denser than
-- raw byte mode. We therefore keep hex as the preferred transport for payloads
-- that already fit, and reserve raw bytes as the overflow escape hatch.
local function _HexEncode(data)
    local out = {}
    for i = 1, #data do
        out[i] = string.format("%02X", string.byte(data, i))
    end
    return table.concat(out)
end

local function _QREncodeModeLabel(kind, ec_level)
    local ec = (ec_level == 1 and "l")
            or (ec_level == 2 and "m")
            or ("ec" .. tostring(ec_level))
    return kind .. "-" .. ec
end

local function _SetLastQREncodeDiag(mode, payload_bytes, err)
    lastQREncodeMode = mode
    lastQREncodeBytes = payload_bytes or 0
    lastQREncodeError = err
    if not err then
        entryCreationKeyState.lastQREncodeFailurePrintAt = nil
    end
end

entryCreationKeyState.ShouldPrintQREncodeFailure = function()
    local now = GetTime()
    local lastPrintAt = entryCreationKeyState.lastQREncodeFailurePrintAt
    if lastPrintAt
       and now - lastPrintAt < entryCreationKeyState.QR_FAILURE_NOTICE_COOLDOWN_S then
        return false
    end
    entryCreationKeyState.lastQREncodeFailurePrintAt = now
    return true
end

-- Builds QR matrix from payload bytes via embedded lua-qrcode library. The
-- transport ladder keeps the historical hex/M path first for small payloads so
-- already-working snapshots keep backward compatibility with legacy companions.
-- Large payloads skip hex/M but try hex/L before raw/L. Live WoW screenshots
-- have shown raw byte-mode APS1 payloads decoding as corrupt once applicant
-- bursts grow, while hex remains stable for the same transport.
entryCreationKeyState.TryQrEncodeAsync = function(
    data,
    ec_level,
    jobGen,
    onComplete
)
    local asyncEncoder = entryCreationKeyState.qrencodeAsync
    if type(asyncEncoder) ~= "function" then
        -- A partially updated embedded library must fail closed instead of
        -- restoring a synchronous encoder that can stall the entire UI frame.
        onComplete(nil, "frame-sliced QR encoder unavailable")
        return
    end

    local function IsCancelled()
        return entryCreationKeyState.qrPaintJobGen ~= jobGen
    end
    local function Schedule(callback)
        C_Timer.After(0, callback)
    end
    local function Finish(ok, result)
        if IsCancelled() then return end
        if ok then
            onComplete(result, nil)
        else
            onComplete(nil, tostring(result))
        end
    end

    local callOK, callError = pcall(
        asyncEncoder,
        data,
        ec_level,
        nil,
        Schedule,
        IsCancelled,
        Finish
    )
    if not callOK and not IsCancelled() then
        onComplete(nil, tostring(callError))
    end
end

local function BuildQRMatrix(
    payload,
    suppressFailurePrint,
    reliableHexOnly,
    jobGen,
    onComplete
)
    if not _qrencode then
        _SetLastQREncodeDiag("missing-lib", #payload, "QR library not loaded")
        if APSPrint and entryCreationKeyState.ShouldPrintQREncodeFailure() then
            APSPrint("CRITICAL: QR library not loaded — check libs/qrencode.lua")
        end
        onComplete(nil, nil)
        return
    end

    -- Start the encode ladder outside the 0.25s scan ticker callback. A Version
    -- 40 encode can legitimately consume most of one watchdog slice by itself.
    C_Timer.After(0, function()
        if entryCreationKeyState.qrPaintJobGen ~= jobGen then return end
        local attempts = {}
        local hex = _HexEncode(payload)
        if #payload > entryCreationKeyState.QR_LARGE_PAYLOAD_BYTES then
            table.insert(attempts, { kind = "hex", data = hex, ec_level = 1, size = #hex, unit = "hex" })
            -- Raw byte-mode can fit a smaller matrix but has corrupted large
            -- APS1 payloads in live JPG captures. Runtime transport therefore
            -- uses hex-only for large full frames and fragments exact logical
            -- bytes if that reliable representation cannot fit. The optional
            -- raw attempt remains available to explicit fixture/support calls.
            if not reliableHexOnly then
                table.insert(attempts, { kind = "raw", data = payload, ec_level = 1, size = #payload, unit = "bytes" })
            end
        else
            table.insert(attempts, { kind = "hex", data = hex, ec_level = QR_EC_LEVEL, size = #hex, unit = "hex" })
            table.insert(attempts, { kind = "raw", data = payload, ec_level = QR_EC_LEVEL, size = #payload, unit = "bytes" })
            if QR_EC_LEVEL ~= 1 then
                table.insert(attempts, { kind = "raw", data = payload, ec_level = 1, size = #payload, unit = "bytes" })
                table.insert(attempts, { kind = "hex", data = hex, ec_level = 1, size = #hex, unit = "hex" })
            end
        end

        local first_label = nil
        local first_size = 0
        local first_unit = nil
        local failure_parts = {}
        local attemptIndex = 1

        local function FinishFailure()
            local err = table.concat(failure_parts, " | ")
            _SetLastQREncodeDiag("failed", #payload, err)
            if APSPrint
               and not suppressFailurePrint
               and entryCreationKeyState.ShouldPrintQREncodeFailure() then
                APSPrint("QR build failed (payload too large or too dense to render): "
                         .. tostring(err) .. " — payload=" .. #payload .. " bytes")
            end
            onComplete(nil, nil)
        end

        local function TryNextAttempt()
            if entryCreationKeyState.qrPaintJobGen ~= jobGen then return end
            local attempt = attempts[attemptIndex]
            attemptIndex = attemptIndex + 1
            if not attempt then
                FinishFailure()
                return
            end

            local label = _QREncodeModeLabel(attempt.kind, attempt.ec_level)
            if not first_label then
                first_label = label
                first_size = attempt.size
                first_unit = attempt.unit
            end
            entryCreationKeyState.TryQrEncodeAsync(
                attempt.data,
                attempt.ec_level,
                jobGen,
                function(matrix, err)
                    if entryCreationKeyState.qrPaintJobGen ~= jobGen then return end
                    if not matrix then
                        failure_parts[#failure_parts + 1] = label .. ": " .. tostring(err)
                        C_Timer.After(0, TryNextAttempt)
                        return
                    end

                    local module_ui_size = entryCreationKeyState.GetQRModuleUISize()
                    _BuildQRBlackRunsAsync(
                        matrix,
                        QR_QUIET_ZONE * module_ui_size,
                        module_ui_size,
                        entryCreationKeyState.QR_TEXTURE_RENDER_BUDGET,
                        jobGen,
                        function(runs, renderRuns)
                            if entryCreationKeyState.qrPaintJobGen ~= jobGen then return end
                            if not runs then
                                failure_parts[#failure_parts + 1] = label .. ": render needs " ..
                                    renderRuns .. " textures > pooled budget " ..
                                    entryCreationKeyState.QR_TEXTURE_RENDER_BUDGET
                                C_Timer.After(0, TryNextAttempt)
                                return
                            end

                            _SetLastQREncodeDiag(label, #payload, nil)
                            if APSPrint and ApplicantScoutDB and ApplicantScoutDB.debug and label ~= first_label then
                                APSPrint(string.format(
                                    "[APS-debug] QR fallback %s (%d %s) -> %s (%d bytes payload, %d textures)",
                                    first_label, first_size, first_unit, label, #payload, renderRuns))
                            end
                            onComplete(matrix, runs, renderRuns, module_ui_size)
                        end
                    )
                end
            )
        end

        TryNextAttempt()
    end)
end

if type(_addonNS.ApplicantScoutFixtureHarness) == "table" then
    _addonNS.ApplicantScoutFixtureHarness.BuildQRMatrixAsync = BuildQRMatrix
end

-- State for trigger throttling + dedup
-- (forward-declared at top — no `local` here. Without forward-decl, StartSession's
-- bare assignments would silently target globals instead of resetting these locals.)
lastSnapshotHash = nil
lastShotTime = 0
pendingShotDirty = false
lastQREncodeMode = "never"
lastQREncodeBytes = 0
lastQREncodeError = nil
qrForceVisibleForShot = false
qrForceVisibleShotGen = 0
entryCreationKeyState.SHOT_THROTTLE_S = 0.5
entryCreationKeyState.TRANSPORT_POLL_S = 0.5
local lastTransportPollTime = 0

local function _ReleaseForceVisibleShotLease(forceVisibleShotGen)
    if forceVisibleShotGen and qrForceVisibleShotGen == forceVisibleShotGen then
        qrForceVisibleForShot = false
        if qrFrame then qrFrame:SetFrameStrata("DIALOG") end
        _RefreshQRVisibility()
    end
end

local function _AcquireQRShotLease()
    -- WHY: every QR repaint needs a framebuffer settle delay, even when the
    -- frame was already visible; otherwise captures can decode APS1 magic with
    -- corrupt payload bytes from an old-new texture mix.
    qrForceVisibleShotGen = (qrForceVisibleShotGen or 0) + 1
    local forceVisibleShotGen = qrForceVisibleShotGen
    if not qrAlwaysVisible and not qrMoveMode then
        qrForceVisibleForShot = true
    end
    -- The capture lease is brief and non-interactive. TOOLTIP prevents chat
    -- replacements and other DIALOG-strata UI from covering QR pixels without
    -- leaving a permanently topmost frame after the capture finishes.
    if qrFrame then qrFrame:SetFrameStrata("TOOLTIP") end
    _RefreshQRVisibility()
    return forceVisibleShotGen, QR_RENDER_SETTLE_S
end

entryCreationKeyState.ClearQRTransportJob = function(jobGen)
    if jobGen and entryCreationKeyState.qrPaintJobGen ~= jobGen then
        return false
    end
    entryCreationKeyState.qrPaintInProgress = false
    entryCreationKeyState.qrCaptureInProgress = false
    entryCreationKeyState.qrPaintDirtyDuringPaint = false
    entryCreationKeyState.qrTransportJobStartedAt = nil
    entryCreationKeyState.qrTransportJobSnapshotHash = nil
    entryCreationKeyState.qrTransportJobDirtyGeneration = nil
    entryCreationKeyState.qrTransportJobCaptureRequestedAt = nil
    entryCreationKeyState.qrTransportJobTerminalClear = false
    entryCreationKeyState.qrTransportJobTerminalClearDispatchRefunded = false
    entryCreationKeyState.qrTransportJobTerminalClearPreCaptureFailureRecorded = false
    entryCreationKeyState.qrTransportJobInteractionActiveAtCapture = false
    entryCreationKeyState.qrTransportJobOverflowGeneration = nil
    entryCreationKeyState.qrTransportJobLFGReadsAllowed = true
    entryCreationKeyState.qrTransportJobForce = false
    if not jobGen or entryCreationKeyState.screenshotAwaitingJobGen == jobGen then
        entryCreationKeyState.screenshotAwaitingResult = false
        entryCreationKeyState.screenshotAwaitingJobGen = nil
        entryCreationKeyState.screenshotAwaitingSuperseded = false
        entryCreationKeyState.screenshotAwaitingStarted = false
        entryCreationKeyState.screenshotResultHandler = nil
        if not entryCreationKeyState.screenshotExternalInProgress then
            entryCreationKeyState.screenshotOverlapAmbiguous = false
        end
    end
    return true
end

entryCreationKeyState.IsExternalScreenshotBusy = function()
    if not entryCreationKeyState.screenshotExternalInProgress then
        return false
    end
    local startedAt = entryCreationKeyState.screenshotExternalStartedAt
    if type(startedAt) == "number"
       and GetTime() - startedAt
           >= entryCreationKeyState.EXTERNAL_SCREENSHOT_TIMEOUT_S then
        -- SCREENSHOT_* has no request identity. Retire the visual timeout clock,
        -- but keep physical ownership until its terminal event (or /reload).
        -- Otherwise a very late external result can acknowledge a newer APS job.
        entryCreationKeyState.screenshotExternalStartedAt = nil
        entryCreationKeyState.screenshotExternalOrphaned = true
        entryCreationKeyState.screenshotLastResult = "external screenshot timed out"
        return true
    end
    return true
end

entryCreationKeyState.OnScreenshotEvent = function(event)
    if event == "SCREENSHOT_STARTED" then
        if entryCreationKeyState.screenshotAwaitingResult then
            if not entryCreationKeyState.screenshotAwaitingStarted then
                entryCreationKeyState.screenshotAwaitingStarted = true
                entryCreationKeyState.screenshotLastResult = "started"
            else
                -- SCREENSHOT_* has no request identity. Once our own STARTED
                -- was observed, another STARTED makes both terminal results
                -- ambiguous. Drain every outstanding result without allowing
                -- any of them to acknowledge this APS payload, then retry it.
                local pendingCount
                if entryCreationKeyState.screenshotOverlapAmbiguous then
                    pendingCount =
                        (entryCreationKeyState.screenshotExternalPendingCount or 2) + 1
                else
                    pendingCount = 2 -- our waiter plus the new external request
                end
                entryCreationKeyState.screenshotExternalPendingCount = pendingCount
                entryCreationKeyState.screenshotExternalInProgress = true
                entryCreationKeyState.screenshotOverlapAmbiguous = true
                if not entryCreationKeyState.screenshotExternalStartedAt then
                    entryCreationKeyState.screenshotExternalStartedAt = GetTime()
                    entryCreationKeyState.screenshotExternalOrphaned = false
                end
                entryCreationKeyState.screenshotLastResult =
                    "overlapping screenshot started; results ambiguous"
            end
        else
            -- A user or another addon owns this screenshot. Serialize our next
            -- capture behind its identity-less terminal event so it cannot be
            -- mistaken for ApplicantScout delivery.
            local pendingCount =
                (entryCreationKeyState.screenshotExternalPendingCount or 0) + 1
            entryCreationKeyState.screenshotExternalPendingCount = pendingCount
            entryCreationKeyState.screenshotExternalInProgress = true
            if pendingCount == 1 then
                entryCreationKeyState.screenshotExternalStartedAt = GetTime()
                entryCreationKeyState.screenshotExternalOrphaned = false
            end
            entryCreationKeyState.screenshotLastResult = "external screenshot started"
        end
        return
    end
    if entryCreationKeyState.screenshotExternalInProgress then
        local pendingCount = math.max(
            0,
            (entryCreationKeyState.screenshotExternalPendingCount or 1) - 1
        )
        entryCreationKeyState.screenshotExternalPendingCount = pendingCount
        if pendingCount > 0 then
            entryCreationKeyState.screenshotLastResult =
                entryCreationKeyState.screenshotOverlapAmbiguous
                    and "ambiguous screenshot result drained; another remains"
                    or "external screenshot result drained; another remains"
            return
        end
        local overlapAmbiguous =
            entryCreationKeyState.screenshotOverlapAmbiguous == true
        entryCreationKeyState.screenshotExternalInProgress = false
        entryCreationKeyState.screenshotExternalStartedAt = nil
        entryCreationKeyState.screenshotExternalOrphaned = false
        entryCreationKeyState.screenshotOverlapAmbiguous = false
        if overlapAmbiguous then
            entryCreationKeyState.screenshotLastResult =
                "overlapping screenshot results drained; retrying"
            local overlapHandler = entryCreationKeyState.screenshotResultHandler
            if type(overlapHandler) == "function" then
                overlapHandler(false, "overlapping screenshot results")
            else
                C_Timer.After(0, function()
                    if not entryCreationKeyState.DispatchPendingForcedScreenshot()
                       and isSessionActive then
                        pendingShotDirty = true
                        MarkDirty("screenshotoverlapdrained")
                    end
                end)
            end
            return
        end
        entryCreationKeyState.screenshotLastResult =
            event == "SCREENSHOT_SUCCEEDED"
                and "external screenshot succeeded"
                or "external screenshot failed"
        C_Timer.After(0, function()
            if entryCreationKeyState.IsExternalScreenshotBusy() then return end
            if not entryCreationKeyState.DispatchPendingForcedScreenshot()
               and isSessionActive then
                pendingShotDirty = true
                MarkDirty("externalscreenshotfinished")
            end
        end)
        return
    end
    local handler = entryCreationKeyState.screenshotResultHandler
    if type(handler) ~= "function" then return end
    if event == "SCREENSHOT_SUCCEEDED" then
        handler(true, "succeeded event")
    elseif event == "SCREENSHOT_FAILED" then
        handler(false, "failed event")
    end
end

entryCreationKeyState.ScheduleTerminalClearRetry = function(clearSessionGen)
    if not clearSessionGen
       or entryCreationKeyState.terminalClearSessionGen ~= clearSessionGen
       or sessionGen ~= clearSessionGen
       or isSessionActive
       or entryCreationKeyState.terminalClearRetryScheduled
       or not entryCreationKeyState.TerminalClearRetryBudgetRemaining() then
        return false
    end
    entryCreationKeyState.terminalClearRetryScheduled = true
    C_Timer.After(entryCreationKeyState.END_SESSION_CLEAR_RETRY_DELAY_S, function()
        if entryCreationKeyState.terminalClearSessionGen ~= clearSessionGen then
            return
        end
        entryCreationKeyState.terminalClearRetryScheduled = false
        if sessionGen ~= clearSessionGen
           or isSessionActive
           or entryCreationKeyState.qrPaintInProgress
           or entryCreationKeyState.qrCaptureInProgress
           or not entryCreationKeyState.TerminalClearRetryBudgetRemaining() then
            return
        end
        MaybeTriggerScreenshot(true, nil, true)
    end)
    return true
end

entryCreationKeyState.RecoverStalledQRTransport = function(now)
    if not (entryCreationKeyState.qrPaintInProgress
            or entryCreationKeyState.qrCaptureInProgress) then
        return false
    end
    local startedAt = entryCreationKeyState.qrCaptureInProgress
        and entryCreationKeyState.qrTransportJobCaptureRequestedAt
        or entryCreationKeyState.qrTransportJobStartedAt
    if type(startedAt) ~= "number"
       or now - startedAt < entryCreationKeyState.QR_TRANSPORT_JOB_TIMEOUT_S then
        return false
    end

    local wasTerminalClear = entryCreationKeyState.qrTransportJobTerminalClear
    local phase = entryCreationKeyState.qrCaptureInProgress and "capture" or "build/paint"
    local screenshotResultHandler = entryCreationKeyState.screenshotResultHandler
    if entryCreationKeyState.qrCaptureInProgress
       and type(screenshotResultHandler) == "function" then
        entryCreationKeyState.qrTransportRecoveryCount =
            (entryCreationKeyState.qrTransportRecoveryCount or 0) + 1
        entryCreationKeyState.qrTransportLastRecoveryReason = "capture result timeout"
        -- SCREENSHOT_* has no request identity. Retire the logical job but
        -- keep its physical waiter armed: starting another Screenshot() here
        -- would let a very late result from this request complete the newer
        -- job. The next terminal event drains this orphan, then current work
        -- can resume safely. If Blizzard never emits it, /reload is the only
        -- truthful recovery; false delivery is worse than a visible stall.
        screenshotResultHandler(false, "result timeout", true)
        return true
    end
    local jobDirtyGeneration = entryCreationKeyState.qrTransportJobDirtyGeneration
    local dirtySinceJob = entryCreationKeyState.qrPaintDirtyDuringPaint
        or (jobDirtyGeneration ~= nil
            and (entryCreationKeyState.transportDirtyGeneration or 0) ~= jobDirtyGeneration)
    local retryBudgetRemaining = true
    if wasTerminalClear then
        entryCreationKeyState.RecordTerminalClearPreCaptureFailureForCurrentJob()
    elseif entryCreationKeyState.qrTransportJobSnapshotHash ~= nil then
        retryBudgetRemaining = entryCreationKeyState.RecordScreenshotFailure(
            entryCreationKeyState.qrTransportJobSnapshotHash
        )
    end
    entryCreationKeyState.qrPaintJobGen = (entryCreationKeyState.qrPaintJobGen or 0) + 1
    entryCreationKeyState.ClearQRTransportJob()
    _ReleaseForceVisibleShotLease(qrForceVisibleShotGen)
    pendingShotDirty = retryBudgetRemaining or dirtySinceJob
    entryCreationKeyState.qrTransportRecoveryCount =
        (entryCreationKeyState.qrTransportRecoveryCount or 0) + 1
    entryCreationKeyState.qrTransportLastRecoveryReason = phase .. " timeout"

    local lastPrintAt = entryCreationKeyState.qrTransportLastRecoveryPrintAt
    if APSPrint
       and (not lastPrintAt
            or now - lastPrintAt >= entryCreationKeyState.QR_RECOVERY_NOTICE_COOLDOWN_S) then
        entryCreationKeyState.qrTransportLastRecoveryPrintAt = now
        local action
        if wasTerminalClear then
            action = entryCreationKeyState.TerminalClearRetryBudgetRemaining()
                and "retrying terminal clear" or "terminal-clear retries exhausted"
        elseif retryBudgetRemaining then
            action = "retrying latest snapshot"
        elseif dirtySinceJob then
            action = "checking for newer snapshot data"
        else
            action = "snapshot paused until data changes or /apscout shotnow"
        end
        APSPrint("WARN: recovered stalled QR " .. phase .. " job; " .. action)
    end

    if wasTerminalClear and not isSessionActive then
        entryCreationKeyState.ScheduleTerminalClearRetry(
            entryCreationKeyState.terminalClearSessionGen
        )
    elseif pendingShotDirty then
        MarkDirty("qrwatchdog")
    end
    return true
end

-- Build payload, dedup vs last hash, throttle, paint QR, trigger Screenshot.
-- force=true bypasses dedup AND throttle (used by EndSession + /apscout shotnow).
-- entryHint: optional pre-fetched C_LFGList.GetActiveEntryInfo() result from
-- the scan-tick caller — avoids a second API call per scan. nil falls back
-- to fetching here (force-shot from EndSession / /apscout shotnow).
-- QR paints for a short visibility lease, then Screenshot runs after the render
-- settle window; manual debug/move modes can keep the frame visible outside it.
MaybeTriggerScreenshot = function(force, entryHint, terminalClear, lfgReadsAllowed, entryStateKnownHint)
    if lfgReadsAllowed == nil then lfgReadsAllowed = true end
    -- "Can't fire" early-returns clear pendingShotDirty so the scan-ticker drain
    -- (line further below) doesn't spin endlessly calling us back when conditions
    -- haven't changed. Throttle path (further down) is the ONLY legitimate reason
    -- to set pendingShotDirty=true.
    if not (ApplicantScoutDB and ApplicantScoutDB.enabled) and not force then
        pendingShotDirty = false
        return
    end
    if not qrFrameCreated then
        pendingShotDirty = false
        return
    end

    -- Early exit when not hosting LFG: no entry to encode, payload would be a
    -- no-op snapshot. EndSession() uses force=true to dispatch one final clear-
    -- snapshot for companion state cleanup. Outside that, idle BuildPayload
    -- spam wastes CPU on every GROUP_ROSTER_UPDATE.
    if not isSessionActive and not force then
        pendingShotDirty = false
        return
    end

    -- Gameplay suppression is a hard gate for every capture path, including
    -- terminal clears and /apscout shotnow. Queue forced work for the first
    -- safe ticker after gameplay ends; normal work remains dirty and is rebuilt.
    if entryCreationKeyState.RefreshQRGameplaySuppression() then
        queueForcedOrMarkDirty(force, terminalClear, lfgReadsAllowed)
        return
    end

    -- Render-pipeline grace right after StartSession: see suppressShotsUntil
    -- assignment in StartSession for the rationale (newly Show()'d frame
    -- needs ≥1 render pass before painted QR textures are committed to
    -- the framebuffer that Screenshot() captures). Set pendingShotDirty so
    -- the scan-tick drain retries on subsequent ticks once the window
    -- expires; force-shot path (EndSession final clear) bypasses.
    if not force and suppressShotsUntil and GetTime() < suppressShotsUntil then
        pendingShotDirty = true
        return
    end

    -- Give newly opened interaction panels a short visual grace before doing
    -- payload work. The grace expires even if the panel stays open so applicant
    -- updates cannot remain stale indefinitely; force shots still bypass it.
    if not force and entryCreationKeyState.ShouldDeferQRForInteraction() then
        pendingShotDirty = true
        return
    end

    -- A terminal clear owns the transport through both bounded dispatches.
    -- Manual support shots are redundant after the session ended and must not
    -- replace its build, physical result waiter, or scheduled retry.
    if force
       and not terminalClear
       and entryCreationKeyState.TerminalClearOwnsTransport() then
        return
    end

    -- SCREENSHOT_* events carry no request identity. Never invoke Screenshot()
    -- twice concurrently: a forced/manual or terminal request waits until the
    -- old event (or watchdog timeout) is consumed, then rebuilds current state.
    if entryCreationKeyState.screenshotAwaitingResult then
        queueForcedOrMarkDirty(force, terminalClear, lfgReadsAllowed, true)
        return
    end

    if entryCreationKeyState.IsExternalScreenshotBusy() then
        entryCreationKeyState.screenshotLastResult =
            "deferred: external screenshot"
        queueForcedOrMarkDirty(force, terminalClear, lfgReadsAllowed)
        return
    end

    if (entryCreationKeyState.qrPaintInProgress
        or entryCreationKeyState.qrCaptureInProgress) and not force then
        pendingShotDirty = true
        entryCreationKeyState.qrPaintDirtyDuringPaint = true
        return
    end
    if force then
        entryCreationKeyState.qrPaintDirtyDuringPaint = false
    end

    local now = GetTime()
    local minShotInterval = entryCreationKeyState.qrOverflowState
        and entryCreationKeyState.QR_OVERFLOW_SHOT_INTERVAL_S
        or entryCreationKeyState.SHOT_THROTTLE_S
    if not force and now - lastShotTime < minShotInterval then
        pendingShotDirty = true
        return
    end

    local entry = nil
    local listingStateKnown = entryStateKnownHint == true
    if isSessionActive or (force and not terminalClear) then
        -- Reuse caller's pre-fetched entry when available (scan-tick path);
        -- fall back to direct fetch for force-shot paths (EndSession, slash).
        entry = SafeTable(entryHint)
        if entryStateKnownHint == nil and entry ~= nil then
            listingStateKnown = true
        end
        if not listingStateKnown
           and entryStateKnownHint == nil
           and lfgReadsAllowed then
            local wasSessionActive = isSessionActive
            entry, listingStateKnown = CheckSessionTransition(lfgReadsAllowed)
            if wasSessionActive and not isSessionActive and not terminalClear then
                return
            end
        end
        if not isSessionActive and (not lfgReadsAllowed or not listingStateKnown) then
            APSPrint("forced snapshot skipped — Group Finder listing is unavailable")
            return false, "lfg-unavailable"
        end
        if lfgReadsAllowed and not listingStateKnown then
            local overflow = entryCreationKeyState.qrOverflowState
            if _HasGroupRosterForTransport() ~= true
               or (overflow and not overflow.lfgUnavailable) then
                -- A hosted multipart transfer must wait for listing-epoch
                -- reconciliation. No clean group means no fallback authority.
                queueForcedOrMarkDirty(force, terminalClear, lfgReadsAllowed)
                return
            end
        end
    end
    local lfgUnavailable = isSessionActive
       and not terminalClear
       and (not lfgReadsAllowed or not listingStateKnown)
    -- A partial listing can contain a table without an authoritative identity.
    -- Withhold that table and applicants while the roster remains independent.
    if lfgUnavailable then entry = nil end
    local applicantIDs = {}
    if entry and lfgReadsAllowed then
        local applicantsOK, rawApplicantIDs = pcall(C_LFGList.GetApplicants)
        local cleanApplicantIDs = applicantsOK and SafeTable(rawApplicantIDs) or nil
        if cleanApplicantIDs then
            applicantIDs = cleanApplicantIDs
        else
            applicantIDs = nil
        end
    end
    local rosterLoadDeferredByOverflow = not force
        and not terminalClear
        and entryCreationKeyState.qrOverflowState ~= nil
        and entryCreationKeyState.qrOverflowState.rosterIncomplete == true
    local rosterLoadDeferred = not force
        and not terminalClear
        and (rosterLoadDeferredByOverflow
             or not entryCreationKeyState.ShouldAttemptRosterLoad())
    local rosterInspectPending = false
    if not terminalClear and not rosterLoadDeferred and applicantIDs ~= nil then
        -- Always give unresolved party data timeout/failure-budget ownership.
        -- Applicants only control whether the screenshot waits for that batch;
        -- they must not bypass the inspect lifecycle itself.
        rosterInspectPending =
            entryCreationKeyState.EnsureRosterInspectBatchBeforeSnapshot()
    end
    -- A joining member needs the roster as soon as identities are available.
    -- Keep the inspect batch running so specialization and item level can follow.
    if not force
       and applicantIDs ~= nil
       and #applicantIDs == 0
       and entryCreationKeyState.lastEmittedApplicantCount == 0
       and (entry ~= nil or (lastSnapshotHash ~= nil
            and not entryCreationKeyState.lastEmittedRosterIncomplete))
       and entryCreationKeyState.ShouldDeferRosterChangeForPreflight()
       and rosterInspectPending
       and not entryCreationKeyState.rosterInspectBatchCombatDeferred then
        pendingShotDirty = true
        return
    end

    local payload, h = BuildPayload(
        entry,
        applicantIDs,
        terminalClear,
        lfgUnavailable,
        rosterLoadDeferred
    )
    local latestPayload, latestHash = payload, h
    local latestDirtyGeneration =
        entryCreationKeyState.transportDirtyGeneration or 0
    local logicalPayload = latestPayload
    local payloadDirtyGeneration = latestDirtyGeneration
    local payloadApplicantCount = entryCreationKeyState.lastPayloadApplicantCount
    local payloadLFGUnavailable = lfgUnavailable
    local payloadRosterIncomplete = rosterLoadDeferred
        or entryCreationKeyState.lastPayloadRosterIncomplete
    local quietSignature = entryCreationKeyState.lastPayloadQuietFullPartySignature
    local overflowState = entryCreationKeyState.qrOverflowState
    local overflowInUse = false

    if terminalClear and overflowState then
        entryCreationKeyState.ClearQROverflowTransport("terminal-clear")
        overflowState = nil
    elseif overflowState then
        -- Freeze one complete logical generation until at least one full pass
        -- has been captured. Rapid applicant churn is queued instead of
        -- repeatedly abandoning partial generations that the companion can
        -- never assemble.
        local newerQueued =
            latestPayload == nil or latestHash ~= overflowState.logicalHash
        if newerQueued and (overflowState.pass > 1
            or entryCreationKeyState.ScreenshotFailureBudgetExhausted(overflowState.logicalHash)) then
            -- A completed or exhausted pass must give way to newer data.
            entryCreationKeyState.ClearQROverflowTransport("superseded")
            overflowState = nil
        else
            overflowState.queuedNewer = newerQueued
        end
    end
    if overflowState then
        logicalPayload = overflowState.logicalPayload
        h = overflowState.logicalHash
        payloadDirtyGeneration = overflowState.dirtyGeneration
        payloadApplicantCount = overflowState.applicantCount
        payloadLFGUnavailable = overflowState.lfgUnavailable
        payloadRosterIncomplete = overflowState.rosterIncomplete
        quietSignature = overflowState.quietSignature
        payload = entryCreationKeyState.BuildQROverflowFragment(overflowState)
        if not payload then
            overflowState.failure = "could not build overflow fragment"
            entryCreationKeyState.qrOverflowLastFailure = overflowState.failure
            pendingShotDirty = false
            return
        end
        overflowInUse = true
    elseif latestPayload == nil then
        local reason = entryCreationKeyState.lastPayloadBuildError
            or "complete snapshot serialization failed"
        lastQREncodeMode = "logical-failed"
        lastQREncodeBytes = entryCreationKeyState.lastPayloadTotalBytes or 0
        lastQREncodeError = reason
        entryCreationKeyState.qrOverflowLastFailure = reason
        pendingShotDirty = false
        if APSPrint and entryCreationKeyState.ShouldPrintQREncodeFailure() then
            APSPrint("QR transport failed: " .. reason
                .. " — run /apscout shotnow; if it repeats, /apscout setup and leave screenshot CVars alone")
        end
        return
    end

    if force or entryCreationKeyState.screenshotFailureHash ~= h then
        -- New data and explicit requests get a fresh budget. Event churn that
        -- serializes to the same bytes must not restart a persistent failure.
        entryCreationKeyState.ClearScreenshotFailureState()
    elseif entryCreationKeyState.ScreenshotFailureBudgetExhausted(h) then
        pendingShotDirty = false
        return
    end
    -- WHY: companion cannot ACK successful decode. One malformed screenshot can
    -- otherwise suppress a changed listing or roster snapshot until another event.
    -- Bound this to one retry; stable snapshots never become periodic heartbeats.
    local resendSameNonterminalSnapshot =
        not force
        and not terminalClear
        and h == lastSnapshotHash
        and entryCreationKeyState.lastDeliverySnapshotHash == h
        and ((entryCreationKeyState.lastDeliverySnapshotSendCount or 0)
             < entryCreationKeyState.NONTERMINAL_SNAPSHOT_MIN_SENDS)
    if not force and h == lastSnapshotHash and not resendSameNonterminalSnapshot then
        if payloadRosterIncomplete then
            if rosterLoadDeferredByOverflow
               or entryCreationKeyState.ScheduleRosterLoadRetry() then
                pendingShotDirty = false
            else
                pendingShotDirty = true
            end
        else
            pendingShotDirty = false  -- nothing new to render for same hash
            entryCreationKeyState.ClearRosterLoadRetryState()
        end
        entryCreationKeyState.ClearRosterCompositionChanged()
        return
    end

    if not force and quietSignature then
        if entryCreationKeyState.lastQuietFullPartySignature == quietSignature
           and not resendSameNonterminalSnapshot then
            lastSnapshotHash = h
            pendingShotDirty = false
            entryCreationKeyState.ClearRosterLoadRetryState()
            entryCreationKeyState.ClearRosterCompositionChanged()
            return
        end
    else
        entryCreationKeyState.lastQuietFullPartySignature = nil
    end

    if terminalClear then
        if entryCreationKeyState.terminalClearSessionGen ~= sessionGen then
            entryCreationKeyState.terminalClearSessionGen = sessionGen
            entryCreationKeyState.terminalClearDispatchCount = 0
            entryCreationKeyState.terminalClearPreCaptureFailureCount = 0
            entryCreationKeyState.terminalClearRetryScheduled = false
        end
        if not entryCreationKeyState.TerminalClearRetryBudgetRemaining() then
            pendingShotDirty = false
            return
        end
    end

    -- Encode payload, analyze its row-RLE runs, then paint. The job generation
    -- cancels stale callbacks while each heavy stage yields to a fresh frame.
    -- Large raw byte-mode frames have produced corrupt JPG decodes in live
    -- clients. Require the reliable hex/L path for them; if it cannot fit or
    -- render, transmit the frozen complete payload as bounded v10 fragments.
    -- Capacity pressure must never pretend that an available roster vanished.
    local reliableHexOnly = overflowInUse
        or #payload > entryCreationKeyState.QR_LARGE_PAYLOAD_BYTES
    local jobGen = (entryCreationKeyState.qrPaintJobGen or 0) + 1
    entryCreationKeyState.qrPaintJobGen = jobGen
    entryCreationKeyState.qrPaintInProgress = true
    entryCreationKeyState.qrCaptureInProgress = false
    entryCreationKeyState.qrPaintDirtyDuringPaint = false
    entryCreationKeyState.qrTransportJobStartedAt = GetTime()
    entryCreationKeyState.qrTransportJobSnapshotHash = h
    entryCreationKeyState.qrTransportJobDirtyGeneration = payloadDirtyGeneration
    entryCreationKeyState.qrTransportJobTerminalClear = terminalClear and true or false
    entryCreationKeyState.qrTransportJobTerminalClearDispatchRefunded = false
    entryCreationKeyState.qrTransportJobTerminalClearPreCaptureFailureRecorded = false
    entryCreationKeyState.qrTransportJobInteractionActiveAtCapture = false
    entryCreationKeyState.qrTransportJobOverflowGeneration =
        overflowInUse and overflowState and overflowState.generation or nil
    entryCreationKeyState.qrTransportJobLFGReadsAllowed =
        lfgReadsAllowed ~= false
    entryCreationKeyState.qrTransportJobForce = force and true or false
    -- WHY: terminal clears are delayed until the QR paints. If a new session
    -- starts before that callback, the stale clear must not wipe the companion
    -- state for the fresh listing.
    local terminalClearSessionGen = terminalClear and sessionGen or nil

    local function OnQRPaintComplete(paintOK)
        if entryCreationKeyState.qrPaintJobGen ~= jobGen then return end
        entryCreationKeyState.qrPaintInProgress = false
        local dirtyDuringPaint = entryCreationKeyState.qrPaintDirtyDuringPaint and not force
        entryCreationKeyState.qrPaintDirtyDuringPaint = false
        local dirtySincePaintStarted =
            dirtyDuringPaint
            or (entryCreationKeyState.transportDirtyGeneration or 0) ~= payloadDirtyGeneration
        if not paintOK then
            -- Paint failure is not delivery. Keep dedup state unchanged; a
            -- stable deterministic failure remains visible in status and can
            -- be retried explicitly without spinning the ticker forever.
            if overflowInUse and overflowState then
                overflowState.failure = "fragment paint failed"
                entryCreationKeyState.qrOverflowLastFailure = overflowState.failure
            end
            local retryBudgetRemaining = false
            if terminalClearSessionGen then
                entryCreationKeyState.RecordTerminalClearPreCaptureFailureForCurrentJob()
            else
                retryBudgetRemaining = entryCreationKeyState.RecordScreenshotFailure(h)
            end
            pendingShotDirty = dirtySincePaintStarted or retryBudgetRemaining
            entryCreationKeyState.ClearQRTransportJob(jobGen)
            if terminalClearSessionGen then
                entryCreationKeyState.ScheduleTerminalClearRetry(
                    terminalClearSessionGen
                )
            end
            return
        end

        -- The next bounded non-terminal resend carries identical bytes. Keep
        -- the successfully painted frame so it can take a second physical
        -- screenshot without repeating the expensive QR encode and texture pass.
        entryCreationKeyState.qrRenderedPayload = terminalClear and nil or payload

        -- Combat or a run/encounter can begin while encoding and painting yield.
        -- The refresh cancels this generation and preserves only current work.
        if entryCreationKeyState.RefreshQRGameplaySuppression() then
            return
        end

        -- An interaction can open while QR encoding/painting yields across
        -- frames. Honour its bounded grace before acquiring a visibility lease.
        if not force then
            _TryHookInfoPanels()
            _RecomputeInteractionSuppression()
        end
        if not force and entryCreationKeyState.ShouldDeferQRForInteraction() then
            pendingShotDirty = true
            entryCreationKeyState.ClearQRTransportJob(jobGen)
            return
        end

        entryCreationKeyState.qrCaptureInProgress = true
        entryCreationKeyState.qrTransportJobCaptureRequestedAt = GetTime()
        local forceVisibleShotGen, forceVisibleShotDelay = _AcquireQRShotLease()
        local completedPaintGen = entryCreationKeyState.qrPaintJobGen

        -- PaintQR above just updated the textures. Always wait the settle window
        -- after a successful repaint so texture updates reach the GPU framebuffer
        -- before Screenshot(), even when the frame was already visible.
        C_Timer.After(forceVisibleShotDelay, function()
            if terminalClearSessionGen
               and (sessionGen ~= terminalClearSessionGen or isSessionActive) then
                _ReleaseForceVisibleShotLease(forceVisibleShotGen)
                entryCreationKeyState.ClearQRTransportJob(jobGen)
                return
            end
            if entryCreationKeyState.qrPaintJobGen ~= completedPaintGen then
                _ReleaseForceVisibleShotLease(forceVisibleShotGen)
                return
            end
            if entryCreationKeyState.RefreshQRGameplaySuppression() then
                return
            end
            -- Interaction grace may also begin during the framebuffer settle
            -- delay. Release the lease while that bounded grace is still active;
            -- force/terminal shots keep their explicit bypass semantics.
            if not force then
                _TryHookInfoPanels()
                _RecomputeInteractionSuppression()
            end
            if not force and entryCreationKeyState.ShouldDeferQRForInteraction() then
                pendingShotDirty = true
                entryCreationKeyState.ClearQRTransportJob(jobGen)
                _ReleaseForceVisibleShotLease(forceVisibleShotGen)
                return
            end
            local function DeferForExternalScreenshot()
                if not entryCreationKeyState.IsExternalScreenshotBusy() then return false end
                entryCreationKeyState.screenshotLastResult =
                    "deferred: external screenshot"
                entryCreationKeyState.ClearQRTransportJob(jobGen)
                _ReleaseForceVisibleShotLease(forceVisibleShotGen)
                queueForcedOrMarkDirty(force, terminalClear, lfgReadsAllowed)
                return true
            end
            -- A manual screenshot can begin while the painted QR settles.
            -- Leave its global screenshot settings untouched while it owns capture.
            if DeferForExternalScreenshot() then return end

            local screenshotCVarLeaseGeneration, screenshotCVarsOK = AcquireScreenshotCVarLease()
            -- Schedule release before Screenshot() so even an unexpected API
            -- error cannot leave the user's global screenshot settings leased.
            ReleaseScreenshotCVarLease(
                screenshotCVarLeaseGeneration,
                entryCreationKeyState.SCREENSHOT_CVAR_RESTORE_DELAY_S
            )
            local function ContinueAfterScreenshotAttempt()
                if terminalClearSessionGen then
                    entryCreationKeyState.TakePendingForcedScreenshot()
                    entryCreationKeyState.ScheduleTerminalClearRetry(
                        terminalClearSessionGen
                    )
                else
                    entryCreationKeyState.DispatchPendingForcedScreenshot()
                end
            end
            local screenshotResolved = false
            local function FinishScreenshotAttempt(
                screenshotSucceeded,
                failureReason,
                retainPhysicalWaiter
            )
            if screenshotResolved
               or entryCreationKeyState.qrPaintJobGen ~= jobGen then
                return false
            end
            if retainPhysicalWaiter then
                entryCreationKeyState.screenshotLastResult =
                    "timed out; waiting for late result"
                entryCreationKeyState.screenshotAwaitingSuperseded = true
                entryCreationKeyState.qrPaintInProgress = false
                entryCreationKeyState.qrCaptureInProgress = false
                entryCreationKeyState.qrPaintDirtyDuringPaint = false
                entryCreationKeyState.qrTransportJobStartedAt = nil
                entryCreationKeyState.qrTransportJobCaptureRequestedAt = nil
                if force and terminalClear then
                    entryCreationKeyState
                        .RefundTerminalClearDispatchForCurrentJob()
                end
                queueForcedOrMarkDirty(force, terminalClear, lfgReadsAllowed)
                _ReleaseForceVisibleShotLease(forceVisibleShotGen)
                return true
            end
            screenshotResolved = true
            if entryCreationKeyState.screenshotAwaitingSuperseded then
                entryCreationKeyState.screenshotLastResult = "superseded " ..
                    (failureReason or (screenshotSucceeded and "success" or "failure"))
                entryCreationKeyState.ClearQRTransportJob(jobGen)
                _ReleaseForceVisibleShotLease(forceVisibleShotGen)
                if not entryCreationKeyState.DispatchPendingForcedScreenshot()
                   and isSessionActive then
                    pendingShotDirty = true
                    MarkDirty("screenshotsuperseded")
                end
                return true
            end
            entryCreationKeyState.screenshotLastResult = failureReason
                or (screenshotSucceeded and "succeeded" or "failed")
            -- A physical result can arrive after another scan queued newer data.
            -- Only the payload generation current at completion can clear it.
            local dirtySincePayload =
                dirtySincePaintStarted
                or (entryCreationKeyState.transportDirtyGeneration or 0) ~= payloadDirtyGeneration
            if not screenshotSucceeded then
                -- Do not commit dedup/delivery state for a capture that never
                -- completed. The pending drain retries the same payload after
                -- the normal throttle instead of treating it as delivered.
                local retryBudgetRemaining = entryCreationKeyState.RecordScreenshotFailure(h)
                pendingShotDirty = false
                if not terminalClearSessionGen then
                    pendingShotDirty = dirtySincePayload or retryBudgetRemaining
                end
                entryCreationKeyState.ClearQRTransportJob(jobGen)
                _ReleaseForceVisibleShotLease(forceVisibleShotGen)
                ContinueAfterScreenshotAttempt()
                if force then
                    APSPrint("WARN: screenshot capture failed during forced capture")
                elseif not retryBudgetRemaining then
                    APSPrint("WARN: screenshot capture failed repeatedly; snapshot paused until data changes or /apscout shotnow")
                elseif ApplicantScoutDB and ApplicantScoutDB.debug then
                    print("|cff999999[APS-debug]|r screenshot capture failed; snapshot remains pending")
                end
                return true
            end
            entryCreationKeyState.ClearScreenshotFailureState()
            if entryCreationKeyState.qrTransportJobInteractionActiveAtCapture then
                entryCreationKeyState.qrInteractionCaptureUntrusted = true
                if entryCreationKeyState.qrTransportJobOverflowGeneration then
                    entryCreationKeyState.qrInteractionOverflowTaintedGeneration =
                        entryCreationKeyState.qrTransportJobOverflowGeneration
                end
            end
            local overflowDeliveryCompleted = false
            if overflowInUse and overflowState then
                overflowState.failure = nil
                entryCreationKeyState.qrOverflowLastFailure = nil
                overflowDeliveryCompleted = select(
                    2,
                    entryCreationKeyState.AdvanceQROverflowTransport(overflowState)
                )
            end

            if not overflowInUse or overflowDeliveryCompleted then
                if not force and quietSignature then
                    entryCreationKeyState.lastQuietFullPartySignature = quietSignature
                end
                if not payloadLFGUnavailable then
                    entryCreationKeyState.lastEmittedApplicantCount = payloadApplicantCount
                end
                entryCreationKeyState.lastEmittedRosterIncomplete = payloadRosterIncomplete
                if not dirtySincePayload then
                    entryCreationKeyState.ClearRosterCompositionChanged()
                end
                lastSnapshotHash = h
                if not terminalClear then
                    if overflowDeliveryCompleted then
                        entryCreationKeyState.lastDeliverySnapshotHash = h
                        entryCreationKeyState.lastDeliverySnapshotSendCount =
                            entryCreationKeyState.QR_OVERFLOW_MIN_SENDS
                    elseif entryCreationKeyState.lastDeliverySnapshotHash == h then
                        entryCreationKeyState.lastDeliverySnapshotSendCount =
                            (entryCreationKeyState.lastDeliverySnapshotSendCount or 0) + 1
                    else
                        entryCreationKeyState.lastDeliverySnapshotHash = h
                        entryCreationKeyState.lastDeliverySnapshotSendCount = 1
                    end
                else
                    entryCreationKeyState.lastDeliverySnapshotHash = nil
                    entryCreationKeyState.lastDeliverySnapshotSendCount = 0
                end
                pendingShotDirty = false
                if payloadRosterIncomplete then
                    local retryScheduled =
                        force
                        or rosterLoadDeferredByOverflow
                        or entryCreationKeyState.ScheduleRosterLoadRetry()
                    pendingShotDirty = dirtySincePayload or not retryScheduled
                elseif dirtySincePayload then
                    pendingShotDirty = true
                elseif not force
                   and not terminalClear
                   and ((entryCreationKeyState.lastDeliverySnapshotSendCount or 0)
                        < entryCreationKeyState.NONTERMINAL_SNAPSHOT_MIN_SENDS) then
                    pendingShotDirty = true
                else
                    entryCreationKeyState.ClearRosterLoadRetryState()
                end
            else
                -- Every fragment capture is only progress toward one complete
                -- logical delivery. Keep the same generation pending until a
                -- full pass (and, when unchanged, its bounded redundant pass)
                -- has been captured. If a newer snapshot was queued, the
                -- first completed pass retires this generation and rebuilds it.
                pendingShotDirty = true
            end
            if ApplicantScoutDB and ApplicantScoutDB.debug then
                local overflowProgress = overflowInUse and overflowState
                    and string.format(
                        " fragment=%d/%d pass=%d",
                        math.min(overflowState.chunkIndex + 1, overflowState.chunkCount),
                        overflowState.chunkCount,
                        overflowState.pass
                    ) or ""
                print(string.format("|cff999999[APS-debug]|r CAP qr_size=%.2fui hash=%x t=%.2f%s",
                      qrCurrentSize, h, GetTime(), overflowProgress))
            end
            entryCreationKeyState.ClearQRTransportJob(jobGen)
            ContinueAfterScreenshotAttempt()
            if forceVisibleShotGen then
                C_Timer.After(0.05, function()
                    _ReleaseForceVisibleShotLease(forceVisibleShotGen)
                end)
            end
            return true
            end

            if not screenshotCVarsOK then
                lastShotTime = GetTime()
                entryCreationKeyState.RecordTerminalClearPreCaptureFailureForCurrentJob()
                FinishScreenshotAttempt(false, "screenshot CVar setup failed")
                return
            end

            -- A synchronous CVar callback can also start a capture.
            if DeferForExternalScreenshot() then return end
            lastShotTime = GetTime()

            -- Screenshot() has no delivery return value. Arm the result
            -- handler before invoking it because current Retail may dispatch a
            -- synchronous SCREENSHOT_* event from inside this call.
            entryCreationKeyState.qrTransportJobInteractionActiveAtCapture =
                not force and _qrSuppressedByInteraction == true
            entryCreationKeyState.qrTransportJobOverflowGeneration =
                overflowInUse and overflowState and overflowState.generation or nil
            entryCreationKeyState.qrTransportJobCaptureRequestedAt = GetTime()
            if terminalClearSessionGen then
                -- Count only a physical Screenshot() attempt here. QR
                -- build/paint/watchdog failures use their own bounded budget.
                entryCreationKeyState.terminalClearDispatchCount =
                    (entryCreationKeyState.terminalClearDispatchCount or 0) + 1
            end
            entryCreationKeyState.screenshotAwaitingResult = true
            entryCreationKeyState.screenshotAwaitingJobGen = jobGen
            entryCreationKeyState.screenshotAwaitingStarted = false
            entryCreationKeyState.screenshotResultHandler = FinishScreenshotAttempt
            entryCreationKeyState.screenshotLastResult = "requested"
            local screenshotOK = pcall(Screenshot)
            if not screenshotOK then
                FinishScreenshotAttempt(false, "Screenshot() API error")
            end
        end)

        if ApplicantScoutDB and ApplicantScoutDB.debug then
            local applicantCount = applicantIDs and tostring(#applicantIDs)
                or "unavailable"
            print(string.format("|cff999999[APS-debug]|r SHOT bytes=%d apps=%s hash=%x",
                  #payload, applicantCount, h))
        end
    end

    local OnQRBuildComplete
    OnQRBuildComplete = function(matrix, runs, renderRunCount, module_ui_size)
        if entryCreationKeyState.qrPaintJobGen ~= jobGen then return end
        if not matrix and not overflowInUse and not terminalClear then
            local startedState, startError =
                entryCreationKeyState.StartQROverflowTransport(
                    logicalPayload,
                    h,
                    payloadDirtyGeneration,
                    payloadApplicantCount,
                    payloadRosterIncomplete,
                    quietSignature,
                    payloadLFGUnavailable
                )
            if startedState then
                overflowState = startedState
                overflowInUse = true
                entryCreationKeyState.qrTransportJobOverflowGeneration =
                    startedState.generation
                payload, startError =
                    entryCreationKeyState.BuildQROverflowFragment(startedState)
                if payload then
                    quietSignature = startedState.quietSignature
                    BuildQRMatrix(payload, false, true, jobGen, OnQRBuildComplete)
                    return
                end
            end
            entryCreationKeyState.qrOverflowLastFailure =
                startError or "overflow transport could not start"
        end
        if not matrix then
            -- Build failure is not delivery. Preserve a change that arrived
            -- while this async job was running, but do not spin indefinitely
            -- on a stable deterministic QR/library failure.
            local dirtySinceBuildStarted =
                (entryCreationKeyState.qrPaintDirtyDuringPaint and not force)
                or (entryCreationKeyState.transportDirtyGeneration or 0) ~= payloadDirtyGeneration
            local retryBudgetRemaining = false
            if terminalClearSessionGen then
                entryCreationKeyState.RecordTerminalClearPreCaptureFailureForCurrentJob()
            else
                retryBudgetRemaining = entryCreationKeyState.RecordScreenshotFailure(h)
            end
            entryCreationKeyState.ClearQRTransportJob(jobGen)
            pendingShotDirty = dirtySinceBuildStarted or retryBudgetRemaining
            if overflowInUse and overflowState then
                overflowState.failure = lastQREncodeError or "fragment QR build failed"
                entryCreationKeyState.qrOverflowLastFailure = overflowState.failure
            end
            if terminalClearSessionGen then
                entryCreationKeyState.ScheduleTerminalClearRetry(
                    terminalClearSessionGen
                )
            end
            return
        end
        -- PaintQR mutates the live texture pool over several callbacks. The
        -- previous rendered-payload lease is no longer trustworthy once a new
        -- paint begins, even if this generation is later cancelled.
        entryCreationKeyState.qrRenderedPayload = nil
        PaintQR(
            matrix,
            runs,
            renderRunCount,
            module_ui_size,
            jobGen,
            OnQRPaintComplete
        )
    end

    if resendSameNonterminalSnapshot
       and entryCreationKeyState.qrRenderedPayload == payload then
        C_Timer.After(0, function()
            if entryCreationKeyState.qrPaintJobGen ~= jobGen then return end
            OnQRPaintComplete(true)
        end)
    else
        BuildQRMatrix(
            payload,
            reliableHexOnly and not overflowInUse,
            reliableHexOnly,
            jobGen,
            OnQRBuildComplete
        )
    end
end

if type(_addonNS.ApplicantScoutFixtureHarness) == "table" then
    _addonNS.ApplicantScoutFixtureHarness.MaybeTriggerScreenshot =
        MaybeTriggerScreenshot
    _addonNS.ApplicantScoutFixtureHarness.RecoverStalledQRTransport =
        entryCreationKeyState.RecoverStalledQRTransport
    _addonNS.ApplicantScoutFixtureHarness.ResolveGameplayActivityState =
        entryCreationKeyState.ResolveGameplayActivityState
    _addonNS.ApplicantScoutFixtureHarness.AgeCurrentQRBuildForFixture =
        function(seconds)
            if type(entryCreationKeyState.qrTransportJobStartedAt) == "number" then
                entryCreationKeyState.qrTransportJobStartedAt =
                    entryCreationKeyState.qrTransportJobStartedAt - seconds
                return true
            end
            return false
        end
    _addonNS.ApplicantScoutFixtureHarness.AgeExternalScreenshotForFixture =
        function(seconds)
            if type(entryCreationKeyState.screenshotExternalStartedAt) == "number" then
                entryCreationKeyState.screenshotExternalStartedAt =
                    entryCreationKeyState.screenshotExternalStartedAt - seconds
                return true
            end
            return false
        end
    _addonNS.ApplicantScoutFixtureHarness.QRTransportState = function()
        return {
            scanDirty = scanDirty == true,
            dirtyGeneration = entryCreationKeyState.transportDirtyGeneration or 0,
            pendingShotDirty = pendingShotDirty == true,
            lastSnapshotHash = lastSnapshotHash,
            deliverySnapshotHash = entryCreationKeyState.lastDeliverySnapshotHash,
            deliverySnapshotSendCount =
                entryCreationKeyState.lastDeliverySnapshotSendCount or 0,
            paintInProgress = entryCreationKeyState.qrPaintInProgress == true,
            captureInProgress = entryCreationKeyState.qrCaptureInProgress == true,
            forceVisible = qrForceVisibleForShot == true,
            alwaysVisible = qrAlwaysVisible == true,
            qrFrameShown = qrFrame and qrFrame:IsShown() or false,
            screenshotFailureHash = entryCreationKeyState.screenshotFailureHash,
            screenshotFailureAttemptCount =
                entryCreationKeyState.screenshotFailureAttemptCount or 0,
            screenshotAwaitingResult =
                entryCreationKeyState.screenshotAwaitingResult == true,
            screenshotAwaitingSuperseded =
                entryCreationKeyState.screenshotAwaitingSuperseded == true,
            screenshotAwaitingStarted =
                entryCreationKeyState.screenshotAwaitingStarted == true,
            screenshotExternalInProgress =
                entryCreationKeyState.screenshotExternalInProgress == true,
            screenshotExternalPendingCount =
                entryCreationKeyState.screenshotExternalPendingCount or 0,
            screenshotExternalOrphaned =
                entryCreationKeyState.screenshotExternalOrphaned == true,
            screenshotOverlapAmbiguous =
                entryCreationKeyState.screenshotOverlapAmbiguous == true,
            screenshotPendingForce =
                entryCreationKeyState.screenshotPendingForce == true,
            screenshotPendingTerminalClear =
                entryCreationKeyState.screenshotPendingTerminalClear == true,
            screenshotLastResult = entryCreationKeyState.screenshotLastResult,
            transportJobStartedAt =
                entryCreationKeyState.qrTransportJobStartedAt,
            transportCaptureRequestedAt =
                entryCreationKeyState.qrTransportJobCaptureRequestedAt,
            qrFrameStrata = qrFrame and qrFrame.GetFrameStrata
                and qrFrame:GetFrameStrata() or nil,
            terminalClearDispatchCount =
                entryCreationKeyState.terminalClearDispatchCount or 0,
            terminalClearPreCaptureFailureCount =
                entryCreationKeyState.terminalClearPreCaptureFailureCount or 0,
            terminalClearRetryScheduled =
                entryCreationKeyState.terminalClearRetryScheduled == true,
            lastEmittedApplicantCount =
                entryCreationKeyState.lastEmittedApplicantCount or 0,
            overflowState = entryCreationKeyState.qrOverflowState,
            overflowLastFailure = entryCreationKeyState.qrOverflowLastFailure,
            overflowSupersededCount =
                entryCreationKeyState.qrOverflowSupersededCount or 0,
            sessionActive = isSessionActive == true,
            suppressedByInteraction = _qrSuppressedByInteraction == true,
            interactionDeferralActive =
                entryCreationKeyState.ShouldDeferQRForInteraction(),
            suppressedByGameplay =
                entryCreationKeyState.qrGameplaySuppressed == true,
            gameplayCombatActive =
                entryCreationKeyState.qrGameplayCombatActive == true,
            gameplayChallengeActive =
                entryCreationKeyState.qrGameplayChallengeActive == true,
            challengeDormant = entryCreationKeyState.challengeDormant == true,
            challengeDormantRosterDirty =
                entryCreationKeyState.challengeDormantRosterDirty == true,
            challengeDormantOptionalEventsRegistered =
                entryCreationKeyState.challengeDormantOptionalEventsRegistered == true,
            scanTickerActive = entryCreationKeyState.scanTicker ~= nil,
            scanTickerStartCount = entryCreationKeyState.scanTickerStartCount or 0,
            scanTickerStopCount = entryCreationKeyState.scanTickerStopCount or 0,
            gameplayEncounterActive =
                entryCreationKeyState.qrGameplayEncounterActive == true,
            gameplayLoadingActive =
                entryCreationKeyState.qrGameplayLoadingActive == true,
            gameplaySuppressionReason =
                entryCreationKeyState.qrGameplaySuppressionReason,
            activeListingGeneration =
                entryCreationKeyState.activeListingGeneration or 0,
            activeListingActivityID =
                entryCreationKeyState.activeListingCacheContext
                and entryCreationKeyState.activeListingCacheContext.activityID or 0,
        }
    end
    _addonNS.ApplicantScoutFixtureHarness.SettingsAttachState = function()
        return {
            attached = settingsFrameAttached == true,
            watcher = entryCreationKeyState.settingsFrameAttachWatcher,
        }
    end
end

-- ───────────────────────────────────────────────────────────
-- LFG entry creation: default Mythic+ playstyle
--
-- WARNING: this intentionally keeps addon-owned state out of Blizzard frame
-- fields. The only Blizzard field we mutate is the actual form value the user
-- asked us to prefill, and live `/reload` + test-listing taint verification is
-- still required before release.
-- WHY this writes only Blizzard's entry-creation form state: C_LFGList
-- CreateListing/UpdateListing and title helpers are restricted /
-- AllowedWhenUntainted in 12.x. We prefill `generalPlaystyle` before the user
-- clicks List Group, then let Blizzard's own hardware-event path submit it.
-- Do not replace Blizzard functions or call CreateListing/UpdateListing here.
--
-- WARNING: LFG hooksecurefunc callbacks run on Blizzard's GroupFinder stack,
-- where Blizzard may still compare secret listing/applicant fields. Those
-- callbacks must only set primitive pending flags; C_LFGList reads, frame
-- HookScript calls, and form mutations are drained from ApplicantScout's ticker.

entryCreationKeyState.QueueLFGEntryCreationDeferredWork = function(keyCapture, defaultPlaystyle)
    if entryCreationKeyState.challengeDormant then return end
    if keyCapture then
        entryCreationKeyState.lfgEntryCreationKeyCapturePending = true
    end
    if defaultPlaystyle then
        entryCreationKeyState.lfgDefaultPlaystylePending = true
    end
end

entryCreationKeyState.ProcessLFGEntryCreationDeferredWork = function()
    if not (entryCreationKeyState.lfgEntryCreationKeyCapturePending
            or entryCreationKeyState.lfgDefaultPlaystylePending) then return end

    local frame = _G.LFGListFrame
    local panel = frame and frame.EntryCreation
    if not panel then return end

    local keyCapturePending = entryCreationKeyState.lfgEntryCreationKeyCapturePending
    local defaultPlaystylePending = entryCreationKeyState.lfgDefaultPlaystylePending

    entryCreationKeyState.lfgEntryCreationKeyCapturePending = false
    entryCreationKeyState.lfgDefaultPlaystylePending = false
    if keyCapturePending then
        _HookEntryCreationKeyCapture(panel)
    end
    if defaultPlaystylePending then
        _MaybeAutoSelectDefaultPlaystyle(panel, "deferred")
    end
end

_MaybeAutoSelectDefaultPlaystyle = function(panel, reason)
    if not (ApplicantScoutDB and ApplicantScoutDB.enabled) then
        return false
    end

    local configuredPlaystyle, token = _GetConfiguredMPlusPlaystyleEnum()
    if configuredPlaystyle == nil then return false end

    if not panel then return false end

    if entryCreationKeyState.CleanUnitAPIBoolean(
        _G.LFGListEntryCreation_IsEditMode, panel
    ) ~= false then
        return false
    end

    local activityID = panel.selectedActivity
    if IsSecretValue(activityID) or activityID == nil then return false end
    local activityInfo = entryCreationKeyState.ReadActivityInfoTable(activityID)
    if not activityInfo then return false end
    if IsSecretValue(activityInfo.isMythicPlusActivity)
       or activityInfo.isMythicPlusActivity ~= true then
        return false
    end

    local currentPlaystyle = panel.generalPlaystyle
    if IsSecretValue(currentPlaystyle) then return false end
    if currentPlaystyle == configuredPlaystyle then return true end
    local generalPlaystyleEnum = _G.Enum and _G.Enum.LFGEntryGeneralPlaystyle
    local emptyPlaystyle = generalPlaystyleEnum and generalPlaystyleEnum.None or 0
    if currentPlaystyle ~= nil and currentPlaystyle ~= emptyPlaystyle then
        -- Blizzard or the user already selected a value. Never overwrite it.
        return false
    end

    local secureCall = _G.securecallfunction
    local selectPlaystyle = _G.LFGListEntryCreation_OnPlayStyleSelectedInternal
    if type(secureCall) ~= "function" or type(selectPlaystyle) ~= "function" then
        return false
    end
    -- WARNING: direct writes followed by UpdateValidState taint SetEntryTitle
    -- in current Retail. securecallfunction keeps Blizzard's protected update
    -- on its own stack while still using the native selection implementation.
    local ok, err = pcall(secureCall, selectPlaystyle, panel, configuredPlaystyle)
    if not ok then
        if ApplicantScoutDB.debug then
            print("|cff999999[APS-debug]|r LFG default playstyle failed: "
                  .. tostring(err))
        end
        return false
    end
    local appliedPlaystyle = panel.generalPlaystyle
    if IsSecretValue(appliedPlaystyle) or appliedPlaystyle ~= configuredPlaystyle then
        return false
    end

    if ApplicantScoutDB.debug then
        print("|cff999999[APS-debug]|r LFG default playstyle applied: "
              .. _GetAutoMPlusPlaystyleLabel(token)
              .. (reason and (" (" .. reason .. ")") or ""))
    end
    return true
end

if type(_addonNS) == "table"
   and type(_addonNS.ApplicantScoutFixtureHarness) == "table" then
    _addonNS.ApplicantScoutFixtureHarness.MaybeAutoSelectDefaultPlaystyle =
        _MaybeAutoSelectDefaultPlaystyle
    _addonNS.ApplicantScoutFixtureHarness.ProcessLFGEntryCreationDeferredWork =
        entryCreationKeyState.ProcessLFGEntryCreationDeferredWork
end

_SetupLFGEntryCreationHooks = function()
    if lfgEntryCreationHookState.hooksSetup then
        local frame = _G.LFGListFrame
        if frame and frame.EntryCreation then
            entryCreationKeyState.QueueLFGEntryCreationDeferredWork(true, true)
        end
        return true
    end
    if lfgEntryCreationHookState.hookError then
        return false
    end

    local hook = _G.hooksecurefunc
    local selectFn = _G.LFGListEntryCreation_Select
    local showFn = _G.LFGListEntryCreation_Show
    local setEditModeFn = _G.LFGListEntryCreation_SetEditMode
    if type(hook) ~= "function"
       or type(selectFn) ~= "function"
       or type(showFn) ~= "function"
       or type(setEditModeFn) ~= "function" then
        return false
    end

    local ok, err = pcall(function()
        hook("LFGListEntryCreation_Select", function()
            entryCreationKeyState.QueueLFGEntryCreationDeferredWork(true, true)
        end)
        hook("LFGListEntryCreation_Show", function()
            entryCreationKeyState.QueueLFGEntryCreationDeferredWork(true, true)
        end)
        hook("LFGListEntryCreation_SetEditMode", function()
            entryCreationKeyState.QueueLFGEntryCreationDeferredWork(true, true)
        end)
    end)

    if not ok then
        lfgEntryCreationHookState.hookError = tostring(err)
        if ApplicantScoutDB and ApplicantScoutDB.debug then
            print("|cff999999[APS-debug]|r LFG entry creation hook failed: "
                  .. lfgEntryCreationHookState.hookError)
        end
        return false
    end

    lfgEntryCreationHookState.hooksSetup = true
    local frame = _G.LFGListFrame
    if frame and frame.EntryCreation then
        entryCreationKeyState.QueueLFGEntryCreationDeferredWork(true, true)
    end
    return true
end

local EVENT_HANDLERS = {
    PLAYER_LOGIN                     = function()
        InitDB()
        entryCreationKeyState.RefreshQRGameplaySuppression()
        if entryCreationKeyState.challengeDormant then return end
        entryCreationKeyState.RefreshInteractionTypeMappings()
        entryCreationKeyState.SyncAutoHiInitialGroupState()
        MarkDirty("login")
        _SetupPVEFrameMovement()  -- no-ops if BlizzMove loaded OR PVEFrame missing
        _SetupLFGEntryCreationHooks() -- no-ops until Blizzard LFG globals exist
        _TryHookInfoPanels()      -- initial track; ADDON_LOADED/ticker catches LoD frames later
    end,
    PLAYER_ENTERING_WORLD            = function()
        entryCreationKeyState.ResetInteractionSlotsForWorldTransition()
        entryCreationKeyState.ClearRosterLoadRetryState()
        entryCreationKeyState.RefreshQRGameplaySuppression(true)
        if not entryCreationKeyState.challengeDormant then
            CreateQRFrame()
            entryCreationKeyState.SyncAutoHiInitialGroupState()
            entryCreationKeyState.RequestLeaderKeystone(true)
        end
        -- Recover a lease interrupted by /reload. The next actual capture
        -- reacquires JPG/quality immediately before Screenshot().
        RestoreScreenshotCVars()
        MarkDirty("pew")
    end,
    PLAYER_LEAVING_WORLD             = function()
        entryCreationKeyState.SetQRLoadingScreenActive(true)
    end,
    LOADING_SCREEN_ENABLED           = function()
        entryCreationKeyState.SetQRLoadingScreenActive(true)
    end,
    LOADING_SCREEN_DISABLED          = function()
        entryCreationKeyState.SetQRLoadingScreenActive(false)
    end,
    PLAYER_INTERACTION_MANAGER_FRAME_SHOW =
        entryCreationKeyState.OnPlayerInteractionManagerEvent,
    PLAYER_INTERACTION_MANAGER_FRAME_HIDE =
        entryCreationKeyState.OnPlayerInteractionManagerEvent,
    SCREENSHOT_STARTED                = entryCreationKeyState.OnScreenshotEvent,
    SCREENSHOT_SUCCEEDED              = entryCreationKeyState.OnScreenshotEvent,
    SCREENSHOT_FAILED                 = entryCreationKeyState.OnScreenshotEvent,
    -- WHY register ADDON_LOADED globally: many info-panel frames live in
    -- LoD addons (Blizzard_AchievementUI, Blizzard_EncounterJournal, etc.).
    -- They don't exist at PLAYER_LOGIN. Re-scan on every ADDON_LOADED catches
    -- each as its addon loads. Cost: ~10-15 fires per session × 12-frame
    -- iteration = microseconds.
    ADDON_LOADED                     = function(_, loadedAddonName)
        if loadedAddonName == addonName then
            -- SavedVariables are available when this addon's ADDON_LOADED fires.
            -- Normalize them before any setup or transport path can read the DB.
            InitDB()
            entryCreationKeyState.RefreshQRGameplaySuppression()
        end
        if entryCreationKeyState.challengeDormant then return end
        _SetupLFGEntryCreationHooks()
        _TryHookInfoPanels()
        entryCreationKeyState.RequestLeaderKeystone(false)
    end,
    -- QR position is persisted only by its drag-stop handler. The QR frame
    -- ignores parent scale for pixel-perfect modules, so deriving its offsets
    -- from GetLeft/GetTop during logout can convert the default TOPLEFT anchor
    -- into a lower-screen saved position after a reload.
    PLAYER_LOGOUT                    = function()
        entryCreationKeyState.screenshotCVarLeaseGeneration =
            (entryCreationKeyState.screenshotCVarLeaseGeneration or 0) + 1
        RestoreScreenshotCVars(true)
    end,
    PARTY_LEADER_CHANGED             = function()
        if entryCreationKeyState.challengeDormant then
            entryCreationKeyState.challengeDormantRosterDirty = true
            return
        end
        entryCreationKeyState.ClearLeaderKeystone()
        entryCreationKeyState.RequestLeaderKeystone(true)
        MarkDirty("ldrchg")
    end,
    GROUP_ROSTER_UPDATE              = function()
        if entryCreationKeyState.challengeDormant then
            entryCreationKeyState.challengeDormantRosterDirty = true
            return
        end
        entryCreationKeyState.ReconcileRosterInspectMembership()
        entryCreationKeyState.MarkRosterCompositionChanged()
        MarkDirty("roster")
        entryCreationKeyState.RequestLeaderKeystone(false)
        entryCreationKeyState.ScheduleAutoHiIfGroupJoined()
        entryCreationKeyState.ScheduleAutoHiForNewPartyMembers()
    end,
    PLAYER_DIFFICULTY_CHANGED        = function()
        MarkDirty("difficulty")
    end,
    UPDATE_INSTANCE_INFO             = function()
        MarkDirty("instance")
    end,
    GROUP_LEFT                       = function()
        if entryCreationKeyState.challengeDormant then
            entryCreationKeyState.challengeDormantRosterDirty = true
            return
        end
        entryCreationKeyState.AdvanceGroupTransportGeneration()
        entryCreationKeyState.ClearLeaderKeystone()
        entryCreationKeyState.MarkRosterCompositionChanged()
        MarkDirty("groupleft")
        entryCreationKeyState.ScheduleAutoHiIfGroupJoined()
    end,
    CHAT_MSG_ADDON                  = function(_, prefix, msg, channel, sender)
        if entryCreationKeyState.challengeDormant then return end
        entryCreationKeyState.LibKeystoneShimHandleAddonMessage(prefix, msg, channel, sender)
    end,
    PLAYER_SPECIALIZATION_CHANGED      = function(_, unit)
        if entryCreationKeyState.challengeDormant then
            entryCreationKeyState.challengeDormantRosterDirty = true
            return
        end
        _InvalidateRosterSpecCacheForUnit(unit)
        entryCreationKeyState.ClearRosterLoadRetryState()
        MarkDirty("spec")
    end,
    PLAYER_REGEN_DISABLED             = function()
        entryCreationKeyState.qrGameplayCombatEventActive = true
        entryCreationKeyState.qrGameplayCombatAPIConfirmedActive = false
        entryCreationKeyState.RefreshQRGameplaySuppression()
    end,
    PLAYER_REGEN_ENABLED              = function()
        entryCreationKeyState.qrGameplayCombatEventActive = false
        entryCreationKeyState.qrGameplayCombatAPIConfirmedActive = false
        entryCreationKeyState.RefreshQRGameplaySuppression()
        if entryCreationKeyState.challengeDormant then return end
        if entryCreationKeyState.leaderKeystoneContextCombatDeferred then
            entryCreationKeyState.leaderKeystoneContextCombatDeferred = false
            if entryCreationKeyState.CleanUnitAPIBoolean(IsInGroup) == true then
                entryCreationKeyState.RequestLeaderKeystone(true)
                MarkDirty("leaderkey")
            end
        end
        if entryCreationKeyState.rosterInspectBatchCombatDeferred then
            entryCreationKeyState.ClearRosterLoadRetryState()
            entryCreationKeyState.rosterInspectBatchCombatDeferred = false
            entryCreationKeyState.rosterInspectBatchLastBlockReason = nil
            if not entryCreationKeyState.FlushOrContinueRosterInspectBatch() then
                MarkDirty("inspect")
            end
        end
        if entryCreationKeyState.autoHiPartySamplePending then
            entryCreationKeyState.ScheduleAutoHiForNewPartyMembers()
        end
    end,
    CHALLENGE_MODE_START              = function()
        entryCreationKeyState.CancelChallengeDormancyResumeCheck()
        entryCreationKeyState.qrGameplayChallengeEventActive = true
        entryCreationKeyState.qrGameplayChallengeAPIConfirmedActive = false
        entryCreationKeyState.RefreshQRGameplaySuppression()
    end,
    CHALLENGE_MODE_COMPLETED          = function()
        entryCreationKeyState.qrGameplayChallengeEventActive = false
        entryCreationKeyState.qrGameplayChallengeAPIConfirmedActive = false
        entryCreationKeyState.RefreshQRGameplaySuppression()
        entryCreationKeyState.ScheduleChallengeDormancyResumeCheck()
    end,
    CHALLENGE_MODE_RESET              = function()
        entryCreationKeyState.qrGameplayChallengeEventActive = false
        entryCreationKeyState.qrGameplayChallengeAPIConfirmedActive = false
        entryCreationKeyState.RefreshQRGameplaySuppression()
        entryCreationKeyState.ScheduleChallengeDormancyResumeCheck()
    end,
    ENCOUNTER_START                   = function()
        entryCreationKeyState.qrGameplayEncounterEventActive = true
        entryCreationKeyState.qrGameplayEncounterAPIConfirmedActive = false
        entryCreationKeyState.RefreshQRGameplaySuppression()
    end,
    ENCOUNTER_END                     = function()
        entryCreationKeyState.qrGameplayEncounterEventActive = false
        entryCreationKeyState.qrGameplayEncounterAPIConfirmedActive = false
        entryCreationKeyState.RefreshQRGameplaySuppression()
    end,
    INSPECT_READY                    = function(_, guid)
        if entryCreationKeyState.challengeDormant then return end
        if _OnRosterInspectReady(guid) then
            entryCreationKeyState.ClearRosterLoadRetryState()
        end
    end,
}

if type(_addonNS.ApplicantScoutFixtureHarness) == "table" then
    _addonNS.ApplicantScoutFixtureHarness.FireEvent = function(event, ...)
        local handler = EVENT_HANDLERS[event]
        if handler then return handler(event, ...) end
    end
end

-- Bind every interaction event to _OnInteractionEvent.
-- The frame passes the event name as the first argument, so per-event proxy
-- closures add no state.
for evt in pairs(INTERACTION_EVENTS) do
    EVENT_HANDLERS[evt] = _OnInteractionEvent
end

local frame = CreateFrame("Frame")
entryCreationKeyState.eventFrame = frame
for event in pairs(EVENT_HANDLERS) do frame:RegisterEvent(event) end
frame:SetScript("OnEvent", function(_, event, ...)
    local h = EVENT_HANDLERS[event]
    if h then h(event, ...) end
end)

-- Scan ticker. Non-LFG events flip scanDirty (boolean — primitives can't
-- propagate taint from a tainted writer to a clean reader); LFG applicant/listing
-- changes are polled here instead of registered as addon event handlers because
-- Blizzard GroupFinder compares secret fields while dispatching those events.
-- CheckSessionTransition handles StartSession/EndSession lifecycle;
-- MaybeTriggerScreenshot does the rest (read C_LFGList, build payload, paint QR,
-- trigger Screenshot()).
-- Lockdown short-circuit: skip scheduler-driven C_LFGList reads during
-- ChatMessagingLockdown. Roster-only group transport still runs because it
-- uses Unit* reads plus Screenshot(), not chat sends or active-listing reads.
entryCreationKeyState.RunScanTick = function()
    local now = GetTime()
    entryCreationKeyState.RecoverStalledQRTransport(now)
    -- Window placement is independent of QR capture and its pause switches.
    entryCreationKeyState.MaybeRestorePVEFramePositionFromTicker()

    local addonEnabled = ApplicantScoutDB and ApplicantScoutDB.enabled
    local disabledTransportCleanupActive = not addonEnabled
        and (entryCreationKeyState.TerminalClearOwnsTransport()
             or entryCreationKeyState.screenshotAwaitingResult
             or entryCreationKeyState.qrPaintInProgress
             or entryCreationKeyState.qrCaptureInProgress)
    -- `/off` is a true idle state once a required terminal clear / physical
    -- screenshot result has settled. Do not keep polling QR UI or LFG state.
    if not addonEnabled and not disabledTransportCleanupActive then
        return
    end

    local gameplaySuppressed =
        entryCreationKeyState.RefreshQRGameplaySuppression()
    -- Gameplay suppression is a complete transport pause. Keep only stalled
    -- capture recovery alive; defer QR-panel housekeeping, LFG polling, forced
    -- captures, and dirty-state consumption until combat / the active run ends.
    if gameplaySuppressed then
        return
    end

    -- A disabled addon may still owe its bounded terminal-clear delivery. Its
    -- async timers keep running; the ticker only needs to dispatch queued work.
    if not addonEnabled then
        if entryCreationKeyState.screenshotPendingForce
           and not entryCreationKeyState.qrPaintInProgress
           and not entryCreationKeyState.qrCaptureInProgress
           and not entryCreationKeyState.screenshotAwaitingResult then
            entryCreationKeyState.DispatchPendingForcedScreenshot()
        end
        return
    end

    _TryHookInfoPanels()
    _RecomputeInteractionSuppression()
    entryCreationKeyState.ProcessLFGEntryCreationDeferredWork()
    local lfgReadsAllowed = not IsChatMessagingLockdown()
    if entryCreationKeyState.screenshotPendingForce
       and not entryCreationKeyState.qrPaintInProgress
       and not entryCreationKeyState.qrCaptureInProgress
       and not entryCreationKeyState.screenshotAwaitingResult then
        entryCreationKeyState.DispatchPendingForcedScreenshot()
    end
    if not scanDirty then
        -- A due poll already rebuilds pending work from fresh listing context.
        -- Draining first can serialize and checksum the same unchanged payload
        -- twice before either path starts a QR job.
        if (now - lastTransportPollTime)
               >= entryCreationKeyState.TRANSPORT_POLL_S then
            lastTransportPollTime = now
            local entry, listingStateKnown = CheckSessionTransition(lfgReadsAllowed)
            if isSessionActive then
                MaybeTriggerScreenshot(
                    false, entry, nil, lfgReadsAllowed, listingStateKnown
                )
            end
        -- Drain pending throttled shot: data was changed during throttle
        -- window (pendingShotDirty=true), but no new events fired since.
        -- Without this drain: shot never goes out for sustained state.
        elseif pendingShotDirty
           and (now - lastShotTime) >= entryCreationKeyState.SHOT_THROTTLE_S then
            local transportReady = lfgReadsAllowed or _HasGroupRosterForTransport() or isSessionActive
            if transportReady then
                MaybeTriggerScreenshot(false, nil, nil, lfgReadsAllowed)
            end
        end
        return
    end
    lastTransportPollTime = now
    scanDirty = false
    -- CheckSessionTransition starts/ends session as needed AND returns the
    -- live entry; pass it to MaybeTriggerScreenshot so we don't re-call
    -- C_LFGList.GetActiveEntryInfo a second time in the same tick.
    local entry, listingStateKnown = CheckSessionTransition(lfgReadsAllowed)
    local transportReady = lfgReadsAllowed or _HasGroupRosterForTransport() or isSessionActive
    if transportReady then
        MaybeTriggerScreenshot(
            false, entry, nil, lfgReadsAllowed, listingStateKnown
        )
    end
end

entryCreationKeyState.StopScanTicker = function()
    local ticker = entryCreationKeyState.scanTicker
    if not ticker then return false end
    entryCreationKeyState.scanTicker = nil
    entryCreationKeyState.scanTickerStopCount =
        (entryCreationKeyState.scanTickerStopCount or 0) + 1
    if type(ticker.Cancel) == "function" then
        pcall(ticker.Cancel, ticker)
    end
    return true
end

entryCreationKeyState.StartScanTicker = function()
    if entryCreationKeyState.scanTicker
       or entryCreationKeyState.challengeDormant
       or not (C_Timer and type(C_Timer.NewTicker) == "function") then
        return false
    end
    entryCreationKeyState.scanTicker = C_Timer.NewTicker(
        0.25,
        entryCreationKeyState.RunScanTick
    )
    entryCreationKeyState.scanTickerStartCount =
        (entryCreationKeyState.scanTickerStartCount or 0) + 1
    return true
end

entryCreationKeyState.StartScanTicker()


-- ───────────────────────────────────────────────────────────
-- Shared setting mutations used by slash commands and the setup window.
-- Tooltip hooks preserve native hover handlers on shared controls.
_SetWidgetTooltip = function(widget, title, body)
    widget:HookScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:SetText(title)
        if body then
            GameTooltip:AddLine(body, 1, 1, 1, true)  -- white, wrap=true
        end
        GameTooltip:Show()
    end)
    widget:HookScript("OnLeave", function() GameTooltip:Hide() end)
end

local function _RunDisabledCleanup()
    local wasSessionActive = isSessionActive
    local restoreSessionGen = nil
    if wasSessionActive then
        EndSession()  -- final clear-shot for companion; restore CVars after it paints.
        restoreSessionGen = sessionGen
    end

    ApplicantScoutDB.enabled = false
    entryCreationKeyState.pendingEntryCreationKeyLevelCache = nil
    entryCreationKeyState.activeListingMaybeChanged = false
    entryCreationKeyState.ClearAutoHiRuntimeState()
    entryCreationKeyState.AdvanceGroupTransportGeneration()
    entryCreationKeyState.ClearLeaderKeystone()
    scanDirty = false
    pendingShotDirty = false
    local terminalClearOwnsTransport =
        entryCreationKeyState.TerminalClearOwnsTransport()

    -- Kill-switch semantics cancel manual force work that has not reached the
    -- identity-free Screenshot() API yet. Terminal clear owns its own bounded
    -- dispatches, while an already-requested physical screenshot must keep its
    -- result handler armed so SCREENSHOT_* cannot resolve a later capture.
    if not terminalClearOwnsTransport then
        entryCreationKeyState.ClearPendingForcedScreenshot()
        if not entryCreationKeyState.screenshotAwaitingResult then
            entryCreationKeyState.qrPaintJobGen =
                (entryCreationKeyState.qrPaintJobGen or 0) + 1
            entryCreationKeyState.ClearQRTransportJob()
            qrForceVisibleShotGen = (qrForceVisibleShotGen or 0) + 1
            qrForceVisibleForShot = false
            if qrFrame then qrFrame:SetFrameStrata("DIALOG") end
        end
    end

    if not terminalClearOwnsTransport then
        entryCreationKeyState.qrRenderedPayload = nil
    end

    -- Reset before EndSession's deferred Hide closure fires so it respects
    -- "off" semantics even when user had debug visibility/move mode enabled.
    entryCreationKeyState.SetQRAlwaysVisible(false)
    qrMoveMode = false
    _RefreshQRMouse()

    -- Re-enter the visibility coordinator even on an idempotent disable. A
    -- terminal screenshot lease must keep the QR visible until capture ends.
    _RefreshQRVisibility()

    RestoreScreenshotCVarsWhenSafe(
        wasSessionActive
            and entryCreationKeyState.DISABLE_CVAR_RESTORE_AFTER_CLEAR_DELAY_S
            or 0,
        restoreSessionGen
    )
end

-- Single source of truth for the enabled toggle. All entry points (slash on/off,
-- slash toggle, GUI checkbox click) route here so teardown logic
-- (EndSession + guarded CVar restore + QR cleanup) lives in one place.
-- Idempotent: no-op transitions still re-sync UI and run safety cleanup because
-- stale CVar stashes can survive crashes/reloads.
_SetEnabled = function(flag)
    flag = not not flag  -- coerce 1/nil → strict bool so equality compare is sane
    if flag == ApplicantScoutDB.enabled then
        if enabledCheckbox then enabledCheckbox:SetChecked(flag) end
        if not flag then
            _RunDisabledCleanup()
        end
        APSPrint(flag and "already enabled" or "already disabled")
        if entryCreationKeyState.RefreshCompanionSetupForGameplay then
            entryCreationKeyState.RefreshCompanionSetupForGameplay()
        end
        return
    end
    if flag then
        ApplicantScoutDB.enabled = true
        entryCreationKeyState.SyncAutoHiInitialGroupState()
        scanDirty = true  -- next 0.25s tick recovers session if listing active
        APSPrint("enabled — will emit during LFG hosting")
    else
        _RunDisabledCleanup()
        APSPrint("disabled (kill switch — no scans, no emits)")
    end
    -- Sync GUI checkbox if attached. Slash refresh without waiting for OnShow.
    if enabledCheckbox then
        enabledCheckbox:SetChecked(flag)
    end
    if entryCreationKeyState.RefreshCompanionSetupForGameplay then
        entryCreationKeyState.RefreshCompanionSetupForGameplay()
    end
end

if type(_addonNS.ApplicantScoutFixtureHarness) == "table" then
    _addonNS.ApplicantScoutFixtureHarness.SetEnabled = _SetEnabled
end

-- Apply ApplicantScoutDB.debug + emit feedback for both slash and settings UI.
_SetDebug = function(flag)
    flag = not not flag
    ApplicantScoutDB.debug = flag
    APSPrint("debug " .. (flag and "ON — every scan/emit will print" or "OFF"))
end

_SyncAutoMPlusPlaystyleDropdown = function()
    local label = _GetAutoMPlusPlaystyleLabel(
        ApplicantScoutDB and ApplicantScoutDB.autoMPlusPlaystyle)
    if autoMPlusPlaystyleDropdown then
        if type(autoMPlusPlaystyleDropdown.SetDefaultText) == "function" then
            autoMPlusPlaystyleDropdown:SetDefaultText(label)
        end
        if type(autoMPlusPlaystyleDropdown.GenerateMenu) == "function" then
            pcall(autoMPlusPlaystyleDropdown.GenerateMenu, autoMPlusPlaystyleDropdown)
        end
    end
    if autoMPlusPlaystyleFallbackText then
        autoMPlusPlaystyleFallbackText:SetText(label .. " (/apscout playstyle)")
    end
end

_SetAutoMPlusPlaystyle = function(token, quiet)
    token = _NormalizeAutoMPlusPlaystyleToken(token)
    ApplicantScoutDB.autoMPlusPlaystyle = token
    _SyncAutoMPlusPlaystyleDropdown()
    if token ~= AUTO_MPLUS_PLAYSTYLE_DISABLED then
        _SetupLFGEntryCreationHooks()
        local frame = _G.LFGListFrame
        if frame and frame.EntryCreation then
            entryCreationKeyState.QueueLFGEntryCreationDeferredWork(false, true)
        end
    end
    if not quiet then
        APSPrint("M+ default playstyle: " .. _GetAutoMPlusPlaystyleStatusText())
    end
end

entryCreationKeyState.SyncAutoHiEditBox = function()
    local autoHiEditBox = settingsFrame and settingsFrame.autoHiEditBox
    if not autoHiEditBox then return end
    autoHiEditBox:SetText(ApplicantScoutDB and ApplicantScoutDB.autoHiMessage or "")
    autoHiEditBox:SetCursorPosition(0)
end

entryCreationKeyState.SetAutoHiMessage = function(text, quiet)
    ApplicantScoutDB.autoHiMessage =
        entryCreationKeyState.NormalizeAutoHiMessage(text)
    entryCreationKeyState.SyncAutoHiEditBox()
    if not quiet then
        if ApplicantScoutDB.autoHiMessage == "" then
            APSPrint("Auto Hi on invite: off")
        else
            APSPrint("Auto Hi on invite: " .. ApplicantScoutDB.autoHiMessage)
        end
    end
end

entryCreationKeyState.ToggleQRMoveMode = function()
    qrMoveMode = not qrMoveMode
    _RefreshQRMouse()
    _RefreshQRVisibility()
    APSPrint("QR move mode: " .. tostring(qrMoveMode) ..
             (qrMoveMode and " — Alt+drag the QR frame to reposition" or ""))
    return qrMoveMode
end

entryCreationKeyState.ResetQRPositionForSupport = function()
    _ResetQRFramePosition()
    local position = _CurrentQRPositionText()
    APSPrint("QR position reset: " .. position)
    return position
end

entryCreationKeyState.RequestForcedSnapshot = function()
    if not (ApplicantScoutDB and ApplicantScoutDB.enabled) then
        APSPrint("forced snapshot skipped — enable ApplicantScout first")
        return false, "disabled"
    end
    if not qrFrameCreated then
        APSPrint("forced snapshot skipped — QR frame unavailable; /reload and retry")
        return false, "qr-frame-unavailable"
    end
    local lfgReadsAllowed = not IsChatMessagingLockdown()
    if entryCreationKeyState.RefreshQRGameplaySuppression() then
        entryCreationKeyState.QueuePendingForcedScreenshot(false, lfgReadsAllowed)
        APSPrint("forced snapshot deferred — gameplay suppression: "
                 .. tostring(entryCreationKeyState.qrGameplaySuppressionReason))
        return true, "deferred"
    end
    local entry, listingStateKnown = CheckSessionTransition(lfgReadsAllowed)
    local requested, reason = MaybeTriggerScreenshot(
        true, entry, nil, lfgReadsAllowed, listingStateKnown
    )
    if requested == false then return false, reason end
    APSPrint("forced snapshot requested — check Screenshots/ folder")
    return true, "requested"
end

entryCreationKeyState.ToggleSettingsPanel = function()
    return entryCreationKeyState.ToggleAddonSettings()
end


-- ───────────────────────────────────────────────────────────
-- slash commands

-- Short user summary for `/apscout status` (stays <=15 lines). The full
-- QR-transport diagnostics live in PrintTroubleshootingStatus, reachable via
-- `/apscout status diag` under the same "status" slash root so help/README
-- copy stays synchronized through the single status line in PrintHelp.
entryCreationKeyState.PrintShortStatus = function()
    entryCreationKeyState.RefreshQRGameplaySuppression()
    print("|cff00ff7fApplicantScout|r status:")
    print("  enabled: " .. tostring(ApplicantScoutDB and ApplicantScoutDB.enabled))
    print("  session: " .. (isSessionActive
          and ("active (gen " .. tostring(sessionGen) .. ")") or "idle"))
    local suppressed = entryCreationKeyState.qrGameplaySuppressed == true
    print("  suppressed: " .. (suppressed
          and ("yes (" .. tostring(entryCreationKeyState.qrGameplaySuppressionReason) .. ")")
          or "no"))
    local qrVisible = qrFrame and qrFrame:IsShown() or false
    print("  QR: " .. (qrVisible and "visible" or "hidden")
          .. ", " .. string.format("%.0f", qrCurrentSize) .. "px"
          .. ", " .. _CurrentQRPositionText())
    print("  last shot: " .. (lastShotTime > 0
          and string.format("%.1fs ago", GetTime() - lastShotTime) or "never"))
    local debugOn = ApplicantScoutDB and ApplicantScoutDB.debug == true
    print("  debug: " .. (debugOn and "ON — turn it off with /apscout debug off" or "off"))
    print("  companion: unknown — one-way transport; if the overlay is empty, check the Screenshots folder in the app")
    print("  details: /apscout status diag")
end

entryCreationKeyState.PrintTroubleshootingStatus = function(output)
    local print = output or print
    print("|cff00ff7fApplicantScout|r status:")
    print("  enabled: " .. tostring(ApplicantScoutDB.enabled))
    print("  debug: " .. tostring(ApplicantScoutDB and ApplicantScoutDB.debug))
    print("  M+ default playstyle: " .. _GetAutoMPlusPlaystyleStatusText())
    print("  settings panel attached: " .. tostring(settingsFrameAttached))
    print("  session active: " .. tostring(isSessionActive))
    print("  session gen: " .. tostring(sessionGen))
    print("  scanDirty: " .. tostring(scanDirty))
    local groupMembers = entryCreationKeyState.CleanGroupMemberCount()
    print("  group members: " .. (groupMembers == nil and "unavailable" or tostring(groupMembers)))
    print("  transport poll age: "
          .. (lastTransportPollTime > 0
               and string.format("%.1fs", GetTime() - lastTransportPollTime)
               or "never"))
    print("  shot suppressed: " .. (suppressShotsUntil and suppressShotsUntil > 0
          and (GetTime() < suppressShotsUntil
               and string.format("yes (%.2fs left)", suppressShotsUntil - GetTime())
               or "no (window expired)")
          or "no"))
    local lfgReadsAllowed = not IsChatMessagingLockdown()
    print("  ChatMessagingLockdown: " .. tostring(not lfgReadsAllowed))
    print("  Auto Hi send: "
          .. tostring(entryCreationKeyState.autoHiLastSendStatus or "never"))
    print("  leader key request: "
          .. tostring(entryCreationKeyState.leaderKeystoneLastRequestStatus or "never"))
    print("  LibKS send: "
          .. tostring(entryCreationKeyState.libKeystoneLastSendStatus or "never"))
    -- QR transport diagnostics
    print("|cff00ff7f---|r QR transport:")
    print("  QR library loaded: " .. tostring(_qrencode ~= nil))
    print("  QR encode frame-sliced: " ..
          tostring(type(entryCreationKeyState.qrencodeAsync) == "function"))
    print("  QR frame created: " .. tostring(qrFrameCreated))
    if qrFrame then
        print("  QR frame visible: " .. tostring(qrFrame:IsShown()) ..
              " (always-visible mode: " .. tostring(qrAlwaysVisible) ..
              ", move mode: " .. tostring(qrMoveMode) .. ")")
        print(string.format(
            "  QR frame size: %.2f×%.2f UI units (modules are physical-pixel snapped)",
            qrCurrentSize,
            qrCurrentSize
        ))
        print("  QR frame position: " .. _CurrentQRPositionText())
        print("  QR mouse enabled: " .. tostring(qrMoveMode and true or false))
    end
    print("  QR force-visible shot lease: " .. tostring(qrForceVisibleForShot or false))
    print("  QR build/paint active: " .. tostring(entryCreationKeyState.qrPaintInProgress))
    print("  QR capture settle active: " .. tostring(entryCreationKeyState.qrCaptureInProgress))
    print("  screenshot result pending: "
          .. tostring(entryCreationKeyState.screenshotAwaitingResult))
    print("  last screenshot result: "
          .. tostring(entryCreationKeyState.screenshotLastResult or "never"))
    print("  screenshot failure attempts: "
          .. tostring(entryCreationKeyState.screenshotFailureAttemptCount or 0)
          .. "/" .. tostring(entryCreationKeyState.SCREENSHOT_FAILURE_MAX_ATTEMPTS))
    print("  QR job generation: " .. tostring(entryCreationKeyState.qrPaintJobGen or 0))
    print("  QR job age: " .. (entryCreationKeyState.qrTransportJobStartedAt
          and string.format("%.1fs", GetTime() - entryCreationKeyState.qrTransportJobStartedAt)
          or "idle"))
    print("  QR dirty during job: " .. tostring(entryCreationKeyState.qrPaintDirtyDuringPaint))
    print("  QR watchdog recoveries: "
          .. tostring(entryCreationKeyState.qrTransportRecoveryCount or 0)
          .. " (last: "
          .. tostring(entryCreationKeyState.qrTransportLastRecoveryReason or "never")
          .. ")")
    print("  texture pool: " .. #qrTexturePool
          .. " (used last paint: " .. qrTextureUsed
          .. ", visible high-water: "
          .. tostring(entryCreationKeyState.qrTextureVisibleHighWater or 0) .. ")")
    print("  last snapshot hash: " .. tostring(lastSnapshotHash))
    print("  last delivery snapshot hash: "
          .. tostring(entryCreationKeyState.lastDeliverySnapshotHash))
    print("  last delivery snapshot sends: "
          .. tostring(entryCreationKeyState.lastDeliverySnapshotSendCount or 0)
          .. "/" .. tostring(entryCreationKeyState.NONTERMINAL_SNAPSHOT_MIN_SENDS))
    local overflowState = entryCreationKeyState.qrOverflowState
    if overflowState then
        print(string.format(
            "  overflow transport: fragmented stream=%u generation=%u frame=%d/%d pass=%d/%d queued-newer=%s bytes=%d",
            overflowState.streamID,
            overflowState.generation,
            overflowState.chunkIndex + 1,
            overflowState.chunkCount,
            overflowState.pass,
            entryCreationKeyState.QR_OVERFLOW_MIN_SENDS,
            tostring(overflowState.queuedNewer == true),
            overflowState.logicalBytes
        ))
    else
        print("  overflow transport: idle")
    end
    print("  overflow superseded generations: "
          .. tostring(entryCreationKeyState.qrOverflowSupersededCount or 0))
    print("  overflow last failure: "
          .. tostring(entryCreationKeyState.qrOverflowLastFailure or "none"))
    print("  last logical payload: "
          .. tostring(entryCreationKeyState.lastPayloadTotalBytes or 0)
          .. " bytes (error: "
          .. tostring(entryCreationKeyState.lastPayloadBuildError or "none") .. ")")
    print("  last shot time: " .. (lastShotTime > 0
          and string.format("%.1fs ago", GetTime() - lastShotTime) or "never"))
    print("  pending throttled shot: " .. tostring(pendingShotDirty))
    entryCreationKeyState.PrintRosterInspectBatchDiagnostics(print)
    print("  last QR encode: " .. tostring(lastQREncodeMode)
          .. " (" .. tostring(lastQREncodeBytes) .. " bytes)")
    print("  last QR error: " .. tostring(lastQREncodeError or "none"))
    print("  screenshotQuality: " .. tostring(GetCVar("screenshotQuality")))
    print("  screenshotFormat: " .. tostring(GetCVar("screenshotFormat")))
    print("  prior screenshotQuality stash: " ..
          tostring(ApplicantScoutDB.priorScreenshotQuality))
    print("  prior screenshotFormat stash: " ..
          tostring(ApplicantScoutDB.priorScreenshotFormat))
    -- raw API diagnostics
    print("|cff00ff7f---|r raw API:")
    if lfgReadsAllowed then
    local entry, listingStateKnown =
        entryCreationKeyState.ReadActiveLFGEntry()
    print("  HasActiveEntryInfo: "
          .. (listingStateKnown and tostring(entry ~= nil) or "unavailable"))
    if entry then
        local activityIDs = SafeTable(entry.activityIDs)
        local cleanActivityID = math.floor(SafeNumber(activityIDs and activityIDs[1], 0))
        if cleanActivityID <= 0 then
            cleanActivityID = math.floor(SafeNumber(entry.activityID, 0))
        end
        local cleanQuestID = math.floor(SafeNumber(entry.questID, 0))
        local statusActivityInfo =
            _GetActivityInfoForListing(cleanActivityID, cleanQuestID)
        local statusDungeonName = _ActivityInfoListingName(statusActivityInfo)
        print("  entry.activityIDs[1]: " .. SafeDiag(activityIDs and activityIDs[1]))
        print("  entry.activityID: " .. SafeDiag(entry.activityID))
        print("  entry.questID: " .. SafeDiag(entry.questID))
        if cleanActivityID > 0 then
            if statusActivityInfo then
                print("  activity.name: " .. statusDungeonName)
                print("  activity.shortName: " .. SafeDiag(statusActivityInfo.shortName))
                print("  activity.fullName: " .. SafeDiag(statusActivityInfo.fullName))
                print("  activity.categoryID: " .. SafeDiag(statusActivityInfo.categoryID))
                print("  activity.difficultyID: " .. SafeDiag(statusActivityInfo.difficultyID))
            end
            if C_LFGList.GetKeystoneForActivity then
                local levelOK, rawLevel =
                    pcall(C_LFGList.GetKeystoneForActivity, cleanActivityID)
                print("  activity.keystoneLevel: "
                      .. (levelOK and SafeDiag(rawLevel) or "unavailable"))
            else
                print("  activity.keystoneLevel: n/a")
            end
        end
        print("  entry.name: " .. SafeDiag(entry.name))
        print("  entry.comment: " .. SafeDiag(entry.comment))
        print("  visibleFrame.keyLevel: "
              .. tostring(_GetVisibleApplicationViewerKeystoneLevel()))
        local visibleDiagnostics = _GetVisibleApplicationViewerKeystoneDiagnostics()
        for _, line in ipairs(visibleDiagnostics) do
            print(line)
        end
        local cachedKeyLevel =
            entryCreationKeyState.PeekCachedEntryCreationKeystoneLevel(
                cleanActivityID, cleanQuestID)
        print("  entryCreationCache.keyLevel: " .. tostring(cachedKeyLevel))
        local statusListingName = SafeStr(entry.name, "?")
        local statusListingComment = SafeStr(entry.comment, "?")
        local ownedActivityID, ownedGroupID, ownedLevel, ownedInfo =
            _GetOwnedKeystoneListingInfo()
        print("  ownedKeystone.activityID: " .. tostring(ownedActivityID))
        print("  ownedKeystone.groupID: " .. tostring(ownedGroupID))
        print("  ownedKeystone.level: " .. tostring(ownedLevel))
        print("  ownedKeystone.activityName: " .. _ActivityInfoListingName(ownedInfo))
        local statusDerivedKeyLevel, statusUseOwned = 0, false
        if entryCreationKeyState.ListingAllowsKeystoneTarget(statusActivityInfo) then
            statusDerivedKeyLevel = _GetListingKeystoneLevel(
                cleanActivityID,
                cleanQuestID,
                statusListingName,
                statusListingComment,
                statusActivityInfo)
            if statusDerivedKeyLevel == 0 then
                statusUseOwned = ownedLevel > 0
                    and ownedActivityID > 0
                    and ownedInfo ~= nil
                    and entryCreationKeyState.CanUseOwnedKeystoneForListingFallback()
                    and (ownedActivityID == cleanActivityID
                        or entryCreationKeyState.IsGenericKeystoneListing(
                            statusActivityInfo, statusDungeonName))
                local leaderKeystone = entryCreationKeyState.ResolveLeaderKeystoneContext()
                if statusUseOwned then
                    statusDerivedKeyLevel = ownedLevel
                elseif leaderKeystone and entryCreationKeyState.LeaderKeystoneMatchesListing(
                    leaderKeystone, statusActivityInfo, statusDungeonName
                ) then
                    statusDerivedKeyLevel = leaderKeystone.level
                end
            end
        end
        print("  ownedKeystone.usedForListing: " .. tostring(statusUseOwned))
        print("  derived keyLevel: "
              .. tostring(statusDerivedKeyLevel))
    else
        print("  entry: nil")
    end
    local applicantsOK, rawApplicants = pcall(C_LFGList.GetApplicants)
    local applicants = applicantsOK and SafeTable(rawApplicants) or nil
    if not applicants then
        print("  GetApplicants: unavailable")
        applicants = {}
    end
    print("  GetApplicants count: " .. #applicants)
    for i = 1, math.min(3, #applicants) do
        local rawID = applicants[i]
        local id, info = entryCreationKeyState.GetApplicantInfoForTransport(rawID)
        if info then
            print(string.format("    #%d id=%s status=%s numMembers=%s",
                  i, SafeDiag(id), SafeDiag(_GetApplicantApplicationStatus(info)),
                  SafeDiag(info.numMembers)))
        else
            print(string.format("    #%d id=%s status=n/a numMembers=n/a",
                  i, SafeDiag(rawID)))
        end
    end
    else
        print("  raw API skipped during ChatMessagingLockdown")
    end
    -- Phase 1 + 2 diagnostics
    print("|cff00ff7f---|r visibility:")
    entryCreationKeyState.RefreshQRGameplaySuppression()
    print("  QR suppressed by gameplay: "
          .. tostring(entryCreationKeyState.qrGameplaySuppressed)
          .. " (" .. tostring(entryCreationKeyState.qrGameplaySuppressionReason) .. ")")
    print("  gameplay combat/M+/encounter/loading: "
          .. tostring(entryCreationKeyState.qrGameplayCombatActive) .. "/"
          .. tostring(entryCreationKeyState.qrGameplayChallengeActive) .. "/"
          .. tostring(entryCreationKeyState.qrGameplayEncounterActive) .. "/"
          .. tostring(entryCreationKeyState.qrGameplayLoadingActive))
    print("  M+ dormant / scan ticker active: "
          .. tostring(entryCreationKeyState.challengeDormant == true) .. "/"
          .. tostring(entryCreationKeyState.scanTicker ~= nil)
          .. " (starts/stops "
          .. tostring(entryCreationKeyState.scanTickerStartCount or 0) .. "/"
          .. tostring(entryCreationKeyState.scanTickerStopCount or 0) .. ")")
    local interactionDeferralActive =
        entryCreationKeyState.ShouldDeferQRForInteraction()
    local interactionDeferralReason = "none"
    if _qrSuppressedByInteraction then
        interactionDeferralReason = interactionDeferralActive
            and "grace active" or "detected, grace expired"
    end
    print("  interaction detected: "
          .. tostring(_qrSuppressedByInteraction == true))
    print("  QR deferred by interaction: "
          .. tostring(interactionDeferralActive)
          .. " (" .. interactionDeferralReason .. ")")
    local activeKinds = {}
    for kind, active in pairs(_interactionSlots) do
        if active then activeKinds[#activeKinds + 1] = tostring(kind) end
    end
    print("  active interaction slots: " .. (#activeKinds > 0
          and table.concat(activeKinds, ", ") or "(none)"))
    local trackedCount = 0
    for _ in pairs(_trackedInfoPanels) do trackedCount = trackedCount + 1 end
    print("  info panels tracked: " .. trackedCount .. "/" .. #INFO_PANEL_FRAMES)
    print("|cff00ff7f---|r LFG window:")
    local hasBlizzMove = C_AddOns and C_AddOns.IsAddOnLoaded
                         and C_AddOns.IsAddOnLoaded("BlizzMove") or false
    print("  BlizzMove loaded: " .. tostring(hasBlizzMove))
    print("  movement setup: " .. tostring(PVEFrame
          and PVEFrame.apsMovementSetup or false))
    print("  move Group Finder: drag its title bar outside combat")
    entryCreationKeyState.PrintDiagnostics(print)
    if entryCreationKeyState.pveFramePosition then
        local point, _, x, y, ok =
            _NormalizePVEFramePosition(entryCreationKeyState.pveFramePosition)
        if ok then
            print(string.format("  session position: %s @ (%.0f, %.0f)",
                  point, x, y))
        else
            _ClearInvalidPVEFramePosition()
            print("  session position: (default; invalid position cleared)")
        end
    else
        print("  session position: (default)")
    end
end

-- ───────────────────────────────────────────────────────────
-- selftest export (`/apscout selftest` start/stop)

-- Human-verifiable in-game self-diagnostics. The QR/screenshot pipe is
-- one-way by design (the companion cannot ACK), so there is no handshake or
-- last-seen state to report: the export carries only counters, states, and
-- ages that already exist in the addon and that PrintTroubleshootingStatus
-- already reads. It never emits payload bytes, screenshots, keys, account or
-- roster identities, or boss-by-boss WCL detail, and it never uses chat as a
-- transport — only short chat prints, a copy window, and one persisted
-- SavedVariable below.
-- Chat stays a short summary (see ToggleSelfTest); the full `ASCOUT1:`
-- key=value block goes to the copy window and to persistence. Persistence is
-- the single last run in the separate `_G.ApplicantScoutSelfTest` variable
-- (`{version=1, finishedAt, report}`); ApplicantScoutDB is never touched.
entryCreationKeyState.SELFTEST_VERSION = 1
entryCreationKeyState.SELFTEST_MAX_REPORT_LINES = 96
entryCreationKeyState.SELFTEST_MAX_VALUE_CHARS = 96
entryCreationKeyState.SELFTEST_COPY_MAX_LETTERS = 16384
entryCreationKeyState.selfTestRun = nil
entryCreationKeyState.selfTestLastReport = nil
entryCreationKeyState.selfTestCopyPanel = nil
entryCreationKeyState.selfTestCopyBox = nil
entryCreationKeyState.selfTestCopyQueued = false
entryCreationKeyState.selfTestCopyPending = false

-- Copy window for the finished report. This file has no StaticPopup pattern
-- (only strata comments); StaticPopup edit boxes are single-line and cannot
-- present an ~80-line block, so this reuses the shipped companion-setup panel
-- idioms instead: DIALOG-strata frame, read-only edit box with
-- HighlightText/Ctrl+C, and a combat gate with deferred re-show (a slash
-- window is user-invoked, so only combat blocks it; the setup panel gates
-- loading as well because it auto-shows at login).
-- EditBox accepts renderable UTF-8, while diagnostic sources can contain raw
-- bytes. Keep nonprintable bytes visible as escapes rather than losing a report.
entryCreationKeyState.EscapeCopyText = function(text, asciiOnly)
    if not asciiOnly then
        local api = rawget(_G, "C_StringUtil")
        if type(api) == "table" and type(api.EscapeDecimalNonPrintables) == "function" then
            local ok, escaped = pcall(api.EscapeDecimalNonPrintables, text)
            if ok and not IsSecretValue(escaped) and type(escaped) == "string" then
                return (escaped:gsub("|", "\\124"))
            end
        end
    end
    -- Client API absence/rejection uses an ASCII representation; each escaped
    -- byte remains recoverable, including bytes from non-Latin text.
    return (text:gsub(".", function(char)
        local byte = string.byte(char)
        if byte == 124 or byte >= 127 or (byte < 32 and byte ~= 9 and byte ~= 10 and byte ~= 13) then
            return string.format("\\%03d", byte)
        end
        return char
    end))
end

entryCreationKeyState.BuildSelfTestCopyText = function()
    if entryCreationKeyState.selfTestCopyKind == "diagnostics" then
        return entryCreationKeyState.statusDiagnosticCopyText or ""
    end
    local report = entryCreationKeyState.selfTestLastReport
    if type(report) ~= "table" or #report == 0 then return "" end
    return "ASCOUT1: " .. table.concat(report, "\nASCOUT1: ")
end

entryCreationKeyState.CanShowSelfTestCopy = function()
    local S = entryCreationKeyState
    if S.BuildSelfTestCopyText() == "" then
        return false
    end
    return S.CleanUnitAPIBoolean(InCombatLockdown) == false
end

entryCreationKeyState.RegisterDialogLayer = function(panel, onBlur)
    local layers = rawget(_G, "AntraktWindowLayers")
    if type(layers) == "table" and type(layers.Register) == "function" then layers.Register(panel, onBlur) end
end

entryCreationKeyState.FocusDialogLayer = function(panel)
    local layers = rawget(_G, "AntraktWindowLayers")
    if type(layers) == "table" and type(layers.Focus) == "function" then layers.Focus(panel) end
end

entryCreationKeyState.CreateSelfTestCopyPanel = function()
    local S = entryCreationKeyState
    local panel = CreateFrame("Frame", "ApplicantScoutSelfTestCopy", UIParent, "BackdropTemplate")
    panel:SetSize(620, 460)
    panel:SetPoint("CENTER")
    panel:SetFrameStrata("DIALOG")
    panel:SetClampedToScreen(true)
    panel:EnableMouse(true)
    panel:SetBackdrop({
        bgFile = "Interface\\Tooltips\\UI-Tooltip-Background",
        edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
        tile = true, tileSize = 16, edgeSize = 16,
        insets = { left = 4, right = 4, top = 4, bottom = 4 },
    })
    panel:SetBackdropColor(0.06, 0.07, 0.09, 0.98)
    panel:SetBackdropBorderColor(0.35, 0.45, 0.5, 1)
    local title = panel:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    title:SetPoint("TOPLEFT", 24, -24)
    title:SetSize(572, 26)
    title:SetJustifyH("LEFT")
    title:SetJustifyV("TOP")
    title:SetText("ApplicantScout selftest — copy report")
    local hint = panel:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    hint:SetPoint("TOPLEFT", 24, -52)
    hint:SetSize(572, 20)
    hint:SetJustifyH("LEFT")
    hint:SetJustifyV("TOP")
    hint:SetText("Select all, then press Ctrl+C. Reopen with /apscout selftest show.")
    local scroll = CreateFrame("ScrollFrame", nil, panel, "UIPanelScrollFrameTemplate")
    scroll:SetSize(560, 300)
    scroll:SetPoint("TOPLEFT", 30, -80)
    local box = CreateFrame("EditBox", nil, scroll)
    box:SetPoint("TOPLEFT", scroll, "TOPLEFT", 0, 0)
    box:SetMultiLine(true)
    box:SetFontObject(rawget(_G, "GameFontHighlightSmall") or "GameFontHighlightSmall")
    if type(box.GetFont) == "function" and type(box.SetFont) == "function" then
        local ok, path, size = pcall(box.GetFont, box)
        if not ok or IsSecretValue(path) or IsSecretValue(size)
            or type(path) ~= "string" or path == "" or SafeNumber(size, 0) <= 0 then
            local font = rawget(_G, "STANDARD_TEXT_FONT")
            if IsSecretValue(font) or type(font) ~= "string" or font == "" then
                local localeAPI = rawget(_G, "GetLocale")
                local localeOK, locale = pcall(function()
                    return type(localeAPI) == "function" and localeAPI() or "enUS"
                end)
                locale = localeOK and SafeEnumKey(locale, "enUS") or "enUS"
                font = locale == "koKR" and "Fonts\\2002.TTF"
                    or ((locale == "zhCN" or locale == "zhTW") and "Fonts\\ARKai_T.ttf")
                    or "Fonts\\ARIALN.TTF"
            end
            pcall(box.SetFont, box, font, 12, "")
        end
    end
    if type(box.SetTextColor) == "function" then box:SetTextColor(1, 1, 1, 1) end
    box:SetAlpha(1)
    box:SetJustifyV("TOP")
    box:SetWidth(540)
    box:SetHeight(1600)
    box:SetAutoFocus(false)
    box:SetMaxLetters(S.SELFTEST_COPY_MAX_LETTERS)
    scroll:SetScrollChild(box)
    scroll:Show()
    box:Show()
    box:SetScript("OnEscapePressed", function(self)
        self:ClearFocus()
        S.HideSelfTestCopyWindow()
    end)
    box:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
    box:SetScript("OnEditFocusGained", function(self) self:HighlightText() end)
    -- Read-only in effect: restore the report after any keypress or paste.
    box:SetScript("OnTextChanged", function(self, userInput)
        if userInput then
            self:SetText(S.selfTestCopyRenderedText or S.BuildSelfTestCopyText())
            self:HighlightText()
        end
    end)
    local selectAll = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
    selectAll:SetSize(140, 28)
    selectAll:SetPoint("BOTTOMLEFT", 24, 24)
    selectAll:SetText("Select all")
    selectAll:SetScript("OnClick", function()
        box:SetFocus()
        box:HighlightText()
    end)
    local close = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
    close:SetSize(110, 28)
    close:SetPoint("BOTTOMRIGHT", -24, 24)
    close:SetText("Close")
    close:SetScript("OnClick", function() S.HideSelfTestCopyWindow() end)
    local cross = CreateFrame("Button", nil, panel, "UIPanelCloseButton")
    cross:SetPoint("TOPRIGHT", -2, -2)
    cross:SetScript("OnClick", function() S.HideSelfTestCopyWindow() end)
    local copyStatus = panel:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    copyStatus:SetPoint("BOTTOMLEFT", 24, 62)
    copyStatus:SetSize(572, 18)
    copyStatus:SetJustifyH("LEFT")
    S.selfTestCopyStatus = copyStatus
    panel:Hide()
    S.selfTestCopyPanel = panel
    S.selfTestCopyBox = box
    S.selfTestCopyScroll = scroll
    S.selfTestCopyTitle = title
    S.selfTestCopyHint = hint
    S.RegisterDialogLayer(panel)
end

entryCreationKeyState.RecoverCopyReadback = function()
    local S = entryCreationKeyState
    local box = S.selfTestCopyBox
    local expected = S.selfTestCopyRenderedText or ""
    local function matches(candidate)
        local ok, actual = pcall(box.GetText, box)
        return ok and not IsSecretValue(actual) and type(actual) == "string" and actual == candidate
    end
    if matches(expected) then return end
    if S.selfTestCopyRecovery == "none" then
        S.selfTestCopyRecovery = "ASCII"
        expected = S.EscapeCopyText(expected, true)
        S.selfTestCopyRenderedText = expected
        box:SetMaxLetters(math.max(S.SELFTEST_COPY_MAX_LETTERS, #expected))
        pcall(box.SetText, box, expected)
        if matches(expected) then return end
    end
    S.selfTestCopyRecovery = "failed"
    S.selfTestCopyRenderedText = "Report display failed. Native EditBox rejected the report text."
    pcall(box.SetText, box, S.selfTestCopyRenderedText)
    -- Remains informative even if EditBox rejects the plain error message.
    S.selfTestCopyStatus:SetText("Report display failed: native text rejected. Copy is unavailable.")
end

entryCreationKeyState.RefreshSelfTestCopyText = function()
    local S = entryCreationKeyState
    if S.selfTestCopyBox then
        local diagnostics = S.selfTestCopyKind == "diagnostics"
        S.selfTestCopyTitle:SetText(diagnostics
            and "ApplicantScout status — copy diagnostics"
            or "ApplicantScout selftest — copy report")
        S.selfTestCopyHint:SetText(diagnostics
            and "Select all, then Ctrl+C. Reopen: /apscout status diag."
            or "Select all, then press Ctrl+C. Reopen with /apscout selftest show.")
        local text = S.BuildSelfTestCopyText()
        S.selfTestCopyBox:SetMaxLetters(math.max(S.SELFTEST_COPY_MAX_LETTERS, #text))
        S.selfTestCopyExpectedBytes = #text
        S.selfTestCopyRenderedText = text
        S.selfTestCopyRecovery = "none"
        S.selfTestCopyStatus:SetText("")
        pcall(S.selfTestCopyBox.SetText, S.selfTestCopyBox, text)
        S.RecoverCopyReadback()
        text = S.selfTestCopyRenderedText
        -- Native multiline EditBox sizes itself from accepted content;
        -- this estimate also supports simpler frame implementations.
        local rows = 0
        for line in (text .. "\n"):gmatch("(.-)\n") do
            rows = rows + math.max(1, math.ceil(#line / 40))
        end
        S.selfTestCopyBox:SetHeight(math.max(300, rows * 20 + 24))
        S.selfTestCopyScroll:SetVerticalScroll(0)
        S.selfTestCopyBox:SetCursorPosition(0)
        S.selfTestCopyBox:HighlightText()
    end
end

entryCreationKeyState.HideSelfTestCopyWindow = function()
    local S = entryCreationKeyState
    S.selfTestCopyPending = false
    if S.selfTestCopyBox then S.selfTestCopyBox:ClearFocus() end
    if S.selfTestCopyPanel then S.selfTestCopyPanel:Hide() end
end

entryCreationKeyState.TryShowSelfTestCopyWindow = function()
    local S = entryCreationKeyState
    if not S.selfTestCopyPending then return false end
    if not S.CanShowSelfTestCopy() then return false end
    S.selfTestCopyPending = false
    if not S.selfTestCopyPanel then S.CreateSelfTestCopyPanel() end
    S.RefreshSelfTestCopyText()
    S.selfTestCopyPanel:Show()
    S.FocusDialogLayer(S.selfTestCopyPanel)
    local kind, rendered = S.selfTestCopyKind, S.selfTestCopyRenderedText
    local function reportPresentation()
        if S.selfTestCopyKind == kind and S.selfTestCopyRenderedText == rendered
            and S.selfTestCopyPanel:IsShown() then
            S.RecoverCopyReadback()
            if kind == "diagnostics" then S.PrintCopyWindowPresentation() end
        end
    end
    if C_Timer and type(C_Timer.After) == "function" then
        C_Timer.After(0, reportPresentation)
    else
        reportPresentation()
    end
    return true
end

entryCreationKeyState.PrintCopyWindowPresentation = function()
    local S = entryCreationKeyState
    local box = S.selfTestCopyBox
    local ok, actual = pcall(box.GetText, box)
    local bytes = ok and not IsSecretValue(actual) and type(actual) == "string" and #actual or -1
    local lines = "?"
    if type(box.GetNumLines) == "function" then
        local linesOK, count = pcall(box.GetNumLines, box)
        if linesOK and not IsSecretValue(count) then lines = tostring(SafeNumber(count, -1)) end
    end
    local status = "bytes=" .. tostring(S.selfTestCopyExpectedBytes or 0) .. "/" .. bytes
        .. " nativeLines=" .. lines .. " recovery=" .. tostring(S.selfTestCopyRecovery or "none")
    S.selfTestCopyStatus:SetText(S.selfTestCopyRecovery == "failed"
        and ("Report display failed. " .. status) or status)
    APSPrint("copy UI: " .. status)
end

entryCreationKeyState.QueueSelfTestCopyWindow = function()
    local S = entryCreationKeyState
    if S.selfTestCopyQueued then return end
    if not (C_Timer and C_Timer.After) then
        S.TryShowSelfTestCopyWindow()
        return
    end
    S.selfTestCopyQueued = true
    -- Recheck combat after this short presentation delay (setup pattern).
    C_Timer.After(0.2, function()
        S.selfTestCopyQueued = false
        S.TryShowSelfTestCopyWindow()
    end)
end

-- Requested by slash (`show` or run finish): opens now or defers to
-- combat end. Returns whether the window is visible afterwards.
entryCreationKeyState.ShowSelfTestCopyWindow = function(kind)
    local S = entryCreationKeyState
    S.selfTestCopyKind = kind or "selftest"
    S.selfTestCopyPending = true
    S.QueueSelfTestCopyWindow()
    return S.TryShowSelfTestCopyWindow()
end

entryCreationKeyState.ShowTroubleshootingCopyWindow = function()
    local S = entryCreationKeyState
    local lines = {}
    S.PrintTroubleshootingStatus(function(line)
        lines[#lines + 1] = tostring(line):gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", "")
    end)
    S.statusDiagnosticCopyText = S.EscapeCopyText(table.concat(lines, "\n"))
    local opened = S.ShowSelfTestCopyWindow("diagnostics")
    APSPrint(opened
        and "diagnostic copy window opened — Select all, then Ctrl+C"
        or "diagnostic copy window deferred until combat ends")
end

-- Called from the RefreshQRGameplaySuppression reconciliation site (next to
-- the setup hook): a deferred window opens once combat clears.
entryCreationKeyState.RefreshSelfTestWindowForGameplay = function()
    local S = entryCreationKeyState
    if S.selfTestCopyPending then S.QueueSelfTestCopyWindow() end
end

entryCreationKeyState.BuildSelfTestReport = function()
    local S = entryCreationKeyState
    local now = GetTime and GetTime() or 0
    local function num(v, d)
        return math.floor(SafeNumber(v, d or 0))
    end
    local function flag(v)
        return (v == true) and "true" or "false"
    end
    local function token(v, fallback)
        local s = SafeStr(v, "")
        if s == "" then return fallback or "none" end
        s = s:gsub("=", "-")
        if #s > S.SELFTEST_MAX_VALUE_CHARS then
            s = s:sub(1, S.SELFTEST_MAX_VALUE_CHARS)
        end
        return s
    end
    local function age(t)
        t = SafeNumber(t, 0)
        if t <= 0 then return "never" end
        return string.format("%.1fs", math.max(0, now - t))
    end
    local lines = {}
    local function add(k, v)
        lines[#lines + 1] = k .. "=" .. tostring(v)
    end
    -- Identity: addon/TOC/game versions only, never player/roster identity.
    add("v", S.SELFTEST_VERSION)
    add("addon", token(ADDON_VERSION, "?"))
    local gameVer, gameBuild, gameIface = "?", "?", "?"
    if GetBuildInfo then
        local ok, v1, v2, v4 = pcall(function()
            return select(1, GetBuildInfo()), select(2, GetBuildInfo()),
                select(4, GetBuildInfo())
        end)
        if ok then
            gameVer, gameBuild, gameIface = token(v1, "?"), token(v2, "?"), token(v4, "?")
        end
    end
    add("game", gameVer)
    add("build", gameBuild)
    add("iface", gameIface)
    local region = 0
    if GetCurrentRegion then
        local ok, r = pcall(GetCurrentRegion)
        if ok then region = num(r, 0) end
    end
    add("region", region)
    -- Session and debug-override axis.
    add("enabled", flag(ApplicantScoutDB and ApplicantScoutDB.enabled))
    add("debug", flag(ApplicantScoutDB and ApplicantScoutDB.debug))
    add("session", isSessionActive and "active" or "idle")
    add("session-gen", num(sessionGen, 0))
    -- QR pipeline: ticker liveness, snapshot age, existing send counters.
    -- (No resend/cache-hit counters exist; sends + overflow progress cover it.)
    add("scan-ticker", (S.scanTicker ~= nil) and "on" or "off")
    add("poll-age", age(lastTransportPollTime))
    add("shot-age", age(lastShotTime))
    add("snapshot", (lastSnapshotHash ~= nil) and "known" or "none")
    add("delivery-sends", num(S.lastDeliverySnapshotSendCount, 0)
          .. "/" .. num(S.NONTERMINAL_SNAPSHOT_MIN_SENDS, 0))
    add("job", (S.qrPaintInProgress or S.qrCaptureInProgress) and "active" or "idle")
    if S.qrTransportJobStartedAt then
        add("job-age", age(S.qrTransportJobStartedAt))
    else
        add("job-age", "idle")
    end
    add("shot-lease", flag(qrForceVisibleForShot))
    local ov = S.qrOverflowState
    if ov then
        add("overflow", string.format("frag-%d/%d-pass-%d/%d-stream-%d-gen-%d-queued-%s",
            num(ov.chunkIndex, -1) + 1, num(ov.chunkCount, 0),
            num(ov.pass, 0), num(S.QR_OVERFLOW_MIN_SENDS, 0),
            num(ov.streamID, 0), num(ov.generation, 0),
            (ov.queuedNewer == true) and "yes" or "no"))
    else
        add("overflow", "idle")
    end
    add("overflow-superseded", num(S.qrOverflowSupersededCount, 0))
    add("overflow-fail", token(S.qrOverflowLastFailure, "none"))
    add("recoveries", num(S.qrTransportRecoveryCount, 0))
    add("last-recovery", token(S.qrTransportLastRecoveryReason, "never"))
    -- Last payload shape as counts/bytes only, never content.
    add("payload-bytes", num(S.lastPayloadTotalBytes, 0))
    add("payload-error", token(S.lastPayloadBuildError, "none"))
    add("payload-applicants", num(S.lastPayloadApplicantCount, 0))
    add("payload-roster", num(S.lastPayloadRosterCount, 0))
    add("payload-roster-incomplete", flag(S.lastPayloadRosterIncomplete))
    add("payload-emitted", num(S.lastEmittedApplicantCount, 0))
    add("qr-encode", token(lastQREncodeMode, "never"))
    add("qr-bytes", num(lastQREncodeBytes, 0))
    add("qr-error", token(lastQREncodeError, "none"))
    -- Companion pairing: one-way transport, so last emission age plus the
    -- delivery/screenshot states above stand in for last-seen/handshake.
    add("transport", "one-way")
    add("shot-result", token(S.screenshotLastResult, "never"))
    add("shot-fail", num(S.screenshotFailureAttemptCount, 0)
          .. "/" .. num(S.SCREENSHOT_FAILURE_MAX_ATTEMPTS, 0))
    add("shot-pending", flag(S.screenshotAwaitingResult))
    add("shot-throttled", flag(pendingShotDirty))
    if GetCVar then
        local okQ, q = pcall(GetCVar, "screenshotQuality")
        add("cvar-quality", token(okQ and q or nil, "?"))
        local okF, f = pcall(GetCVar, "screenshotFormat")
        add("cvar-format", token(okF and f or nil, "?"))
    end
    add("tex-pool", num(#qrTexturePool, 0))
    add("tex-used", num(qrTextureUsed, 0))
    add("tex-high", num(S.qrTextureVisibleHighWater, 0))
    -- Visibility axes: session/gameplay, interaction suppression, overrides.
    S.RefreshQRGameplaySuppression()
    add("gameplay-suppressed", flag(S.qrGameplaySuppressed))
    add("suppress-reason", token(S.qrGameplaySuppressionReason, "none"))
    add("combat", flag(S.qrGameplayCombatActive))
    -- Dry-run of the hex→QR-encode stage on a fixed synthetic probe. The live
    -- snapshot bytes are never retained (only hashes/counters), and building a
    -- fresh snapshot would perform transport reads and diagnostic writes, so
    -- the probe stands in for the encode stage only: same hex helper, same
    -- sync encoder, same EC level as the transport ladder's first attempt for
    -- small payloads. Pure CPU on a temp table: no dirty flags, generations,
    -- queue, DB, frame, capture, or chat writes. OOC-only; combat skips.
    do
        local encodeOK, encodeBytes, encodeVersion, encodeMs = false, 0, 0, 0
        local encodeSkip = "none"
        local inCombat = S.qrGameplayCombatActive == true
        if inCombat then
            encodeSkip = "combat"
        elseif type(_qrencode) ~= "function" then
            encodeSkip = "nolib"
        else
            local probe = table.concat({
                "APS1",
                string.char(9, 0, 40, 0, 0),
                "selftest-qr-probe-0123456789abcdef",
            })
            local hex = _HexEncode(probe)
            encodeBytes = #hex
            if encodeBytes > 2048 then
                encodeBytes = 0
                encodeSkip = "over-budget"
            else
                local useProfile = type(_G.debugprofilestop) == "function"
                local function nowMs()
                    if useProfile then
                        local okC, v = pcall(_G.debugprofilestop)
                        if okC and type(v) == "number" then return v end
                    end
                    if GetTime then
                        local okT, v = pcall(GetTime)
                        if okT and type(v) == "number" then return v * 1000 end
                    end
                    return 0
                end
                local t0 = nowMs()
                local okE, okQ, matrix = pcall(_qrencode, hex, QR_EC_LEVEL)
                local t1 = nowMs()
                encodeMs = math.max(0, math.floor(t1 - t0))
                if okE and okQ and type(matrix) == "table" then
                    -- #matrix is the module dimension already
                    -- (version * 4 + 17), not the version number.
                    local dimension = #matrix
                    local square = dimension >= 21 and dimension <= 177
                        and (dimension - 17) % 4 == 0
                    if square then
                        for row = 1, dimension do
                            if type(matrix[row]) ~= "table"
                                or #matrix[row] ~= dimension then
                                square = false
                                break
                            end
                        end
                    end
                    if square
                        and dimension * dimension
                            <= S.QR_TEXTURE_RENDER_BUDGET then
                        encodeOK = true
                        encodeVersion = (dimension - 17) / 4
                    else
                        encodeSkip = "error"
                    end
                else
                    encodeSkip = "error"
                end
            end
        end
        add("encode-ok", flag(encodeOK))
        add("encode-bytes", num(encodeBytes, 0))
        add("encode-version", num(encodeVersion, 0))
        add("encode-ms", num(encodeMs, 0))
        add("encode-skip", encodeSkip)
    end
    add("mplus", flag(S.qrGameplayChallengeActive))
    add("encounter", flag(S.qrGameplayEncounterActive))
    add("loading", flag(S.qrGameplayLoadingActive))
    add("dormant", flag(S.challengeDormant))
    add("interaction-defer", flag(S.ShouldDeferQRForInteraction()))
    local slots = 0
    if type(_interactionSlots) == "table" then
        for _, active in pairs(_interactionSlots) do
            if active then slots = slots + 1 end
        end
    end
    add("interaction-slots", num(slots, 0))
    add("qr-visible", (qrFrame ~= nil and qrFrame:IsShown()) and "visible" or "hidden")
    add("qr-always", flag(qrAlwaysVisible))
    add("qr-move", flag(qrMoveMode))
    local lfgReadsAllowed = not IsChatMessagingLockdown()
    add("chat-lockdown", flag(not lfgReadsAllowed))
    -- Roster health: counts and ages only, no identities or GUIDs.
    local skipped, cooling, exhausted = S.CountRosterInspectBatch()
    add("inspect-pending", flag(rosterInspectPendingGUID ~= nil))
    if rosterInspectPendingGUID and SafeNumber(rosterInspectLastRequestTime, 0) > 0 then
        add("inspect-age", age(rosterInspectLastRequestTime))
    else
        add("inspect-age", "n/a")
    end
    add("inspect-skipped", num(skipped, 0))
    add("inspect-cooldown", num(cooling, 0))
    add("inspect-exhausted", num(exhausted, 0))
    add("inspect-retry", (S.rosterInspectBatchRetryDeadline ~= nil) and "yes" or "no")
    add("inspect-block", token(S.rosterInspectBatchLastBlockReason, "none"))
    add("inspect-combat-defer", flag(S.rosterInspectBatchCombatDeferred))
    add("load-retry", (S.rosterLoadRetryDeadline ~= nil) and "yes" or "no")
    add("load-attempt", num(S.rosterLoadRetryAttempt, 0))
    add("load-exhausted", flag(S.rosterLoadRetryExhausted))
    -- Fixed-token send/request statuses (sanitized; reasons stay internal).
    add("autohi", token(S.autoHiLastSendStatus, "never"))
    add("libks", token(S.libKeystoneLastSendStatus, "never"))
    add("leader-key", token(S.leaderKeystoneLastRequestStatus, "never"))
    add("hooks", flag(lfgEntryCreationHookState and lfgEntryCreationHookState.hooksSetup))
    add("hook-error", token(lfgEntryCreationHookState and lfgEntryCreationHookState.hookError, "none"))
    -- Error counters.
    add("term-clear-dispatch", num(S.terminalClearDispatchCount, 0))
    add("term-clear-precapture-fail", num(S.terminalClearPreCaptureFailureCount, 0))
    -- Deltas against the run baseline, when a run is active.
    local run = S.selfTestRun
    if type(run) == "table" then
        local function delta(key, cur)
            add("d-" .. key, math.max(0, num(cur, 0) - num(run[key], 0)))
        end
        delta("sends", S.lastDeliverySnapshotSendCount)
        delta("recoveries", S.qrTransportRecoveryCount)
        delta("shot-fail", S.screenshotFailureAttemptCount)
        delta("term-clear", S.terminalClearDispatchCount)
        delta("superseded", S.qrOverflowSupersededCount)
        add("run-dur", string.format("%.1fs", math.max(0, now - num(run.startedAt, now))))
    end
    while #lines > S.SELFTEST_MAX_REPORT_LINES do
        table.remove(lines)
    end
    return lines
end

entryCreationKeyState.ToggleSelfTest = function(arg)
    local S = entryCreationKeyState
    arg = string.lower(SafeStr(arg, ""))
    arg = arg:gsub("^%s+", ""):gsub("%s+$", "")
    if arg == "cancel" then
        if S.selfTestRun == nil then
            print("ApplicantScout selftest: no run active")
            return
        end
        S.selfTestRun = nil
        print("ApplicantScout selftest: cancelled")
        return
    end
    if arg == "start" or (arg == "" and S.selfTestRun == nil) then
        local now = GetTime and GetTime() or 0
        S.selfTestRun = {
            startedAt = now,
            lastDeliverySnapshotSendCount = S.lastDeliverySnapshotSendCount,
            qrTransportRecoveryCount = S.qrTransportRecoveryCount,
            screenshotFailureAttemptCount = S.screenshotFailureAttemptCount,
            terminalClearDispatchCount = S.terminalClearDispatchCount,
            qrOverflowSupersededCount = S.qrOverflowSupersededCount,
        }
        print("ApplicantScout selftest: started — reproduce, then /apscout selftest to finish")
        return
    end
    if arg == "stop" or arg == "done" or arg == "finish" or arg == "" then
        if S.selfTestRun == nil then
            print("ApplicantScout selftest: no run active — use /apscout selftest start")
            return
        end
        local report = S.BuildSelfTestReport()
        report[#report + 1] = "done=lines-" .. tostring(#report + 1)
        local finishedAt = 0
        if type(GetServerTime) == "function" then
            local ok, v = pcall(GetServerTime)
            if ok and type(v) == "number" then finishedAt = math.floor(v) end
        end
        _G.ApplicantScoutSelfTest = {
            version = S.SELFTEST_VERSION,
            finishedAt = finishedAt,
            report = report,
        }
        S.selfTestLastReport = report
        S.selfTestRun = nil
        -- Short chat summary; the full block lives in the copy window + SV.
        local function val(key)
            local pattern = "^" .. key:gsub("(%W)", "%%%1") .. "=(.+)$"
            for _, line in ipairs(report) do
                local v = line:match(pattern)
                if v then return v end
            end
            return "?"
        end
        local opened = S.ShowSelfTestCopyWindow()
        print("ApplicantScout selftest: finished — " .. tostring(#report)
              .. " lines in " .. val("run-dur"))
        print("  errors: shot " .. val("shot-fail")
              .. ", payload " .. val("payload-error")
              .. ", overflow " .. val("overflow-fail")
              .. ", inspect-block " .. val("inspect-block"))
        print("  transport: " .. val("transport")
              .. ", emission " .. val("shot-age") .. " ago"
              .. ", sends " .. val("delivery-sends")
              .. ", recoveries " .. val("recoveries"))
        print("  encode: " .. val("encode-ok")
              .. ", bytes " .. val("encode-bytes")
              .. ", v" .. val("encode-version")
              .. ", " .. val("encode-ms") .. "ms"
              .. ", skip " .. val("encode-skip"))
        print("  safety: chat-lockdown " .. val("chat-lockdown")
              .. ", identities exported: none")
        if opened then
            print("  copy window opened — select all, Ctrl+C (reopen: /apscout selftest show)")
        else
            print("  copy window deferred (in combat) — auto-opens after (reopen: /apscout selftest show)")
        end
        return
    end
    if arg == "show" then
        if type(S.selfTestLastReport) ~= "table" or #S.selfTestLastReport == 0 then
            print("ApplicantScout selftest: no finished run yet — use /apscout selftest start")
            return
        end
        if S.ShowSelfTestCopyWindow() then
            print("ApplicantScout selftest: copy window opened (reopen: /apscout selftest show)")
        else
            print("ApplicantScout selftest: copy window deferred (in combat) — auto-opens after")
        end
        return
    end
    print("ApplicantScout selftest: use /apscout selftest [start|stop|show|cancel]")
end

local function PrintHelp()
    print("|cff00ff7fApplicantScout v" .. ADDON_VERSION .. "|r (QR transport)")
    print("  /apscout on | off       enable/disable capture")
    print("  /apscout toggle         flip enabled state")
    print("  /apscout config         open/close settings panel")
    print("  /apscout setup          show companion download and setup")
    print("  /apscout status         show a short capture summary")
    print("  /apscout selftest       start/finish/show in-game diagnostics + copy window")
    print("  /apscout playstyle [off|learning|relaxed|competitive|carry] set M+ default playstyle")
    print("  /apscout reset          clear transport cache, queue fresh snapshot")
    print("  /apscout shotnow        request snapshot while enabled; defers in combat/M+/boss fights")
    print("  more: /apscout help all")
end

-- Full command list behind `/apscout help all`. Every /apscout line below
-- stays verbatim-synchronized with the showcase above, README "Handy Slash
-- Commands", and companion docs/REFERENCE.md "In-Game Commands" (the
-- release fence asserts all three).
local function PrintHelpAll()
    print("|cff00ff7fApplicantScout v" .. ADDON_VERSION .. "|r (QR transport)")
    print("  /apscout on | off       enable/disable capture")
    print("  /apscout toggle         flip enabled state")
    print("  /apscout config         open/close settings panel")
    print("  /apscout setup          show companion download and setup")
    print("  /apscout status         show a short capture summary")
    print("  /apscout status diag    open detailed diagnostics to scroll and copy")
    print("  /apscout selftest       start/finish/show in-game diagnostics + copy window")
    print("  /apscout playstyle [off|learning|relaxed|competitive|carry] set M+ default playstyle")
    print("  /apscout reset          clear transport cache, queue fresh snapshot")
    print("  /apscout shotnow        request snapshot while enabled; defers in combat/M+/boss fights")
    print("  /apscout qrvisible      toggle persistent QR always-visible mode; off clears it")
    print("  /apscout qrmove         toggle QR move mode (Alt+drag QR frame)")
    print("  /apscout qrreset        reset QR frame position to top-left")
    print("  Group Finder window: drag its title bar to reposition")
    print("  /apscout taintcheck     probe C_LFGList field secret-tagging")
    print("  /apscout debug [on|off] toggle debug logging")
    print("  /apscout competitive [on|off] legacy alias for Competitive / Off")
end

local function PrintPlaystyleHelp()
    APSPrint("M+ default playstyle: " .. _GetAutoMPlusPlaystyleStatusText())
    print("  /apscout playstyle off")
    print("  /apscout playstyle learning")
    print("  /apscout playstyle relaxed")
    print("  /apscout playstyle competitive")
    print("  /apscout playstyle carry")
end

SLASH_APSCOUT1 = "/apscout"
SlashCmdList.APSCOUT = function(msg)
    InitDB()
    msg = (msg or ""):lower():gsub("^%s+", ""):gsub("%s+$", "")
    local command, arg = msg:match("^(%S+)%s*(.-)$")
    if msg == "" or msg == "menu" then
        entryCreationKeyState.ShowAddonMenu()
    elseif msg == "on" then
        _SetEnabled(true)
    elseif msg == "off" then
        _SetEnabled(false)
    elseif msg == "toggle" then
        _SetEnabled(not ApplicantScoutDB.enabled)
    elseif command == "playstyle" then
        local token = _NormalizeAutoMPlusPlaystyleCommand(arg)
        if token then
            _SetAutoMPlusPlaystyle(token)
        else
            PrintPlaystyleHelp()
        end
    elseif msg == "competitive" or msg == "competitive on" then
        _SetAutoMPlusPlaystyle(AUTO_MPLUS_PLAYSTYLE_DEFAULT)
    elseif msg == "competitive off" or msg == "nocompetitive" then
        _SetAutoMPlusPlaystyle(AUTO_MPLUS_PLAYSTYLE_DISABLED)
    elseif msg == "config" or msg == "settings" then
        entryCreationKeyState.ToggleSettingsPanel()
    elseif msg == "setup" then
        entryCreationKeyState.ShowCompanionSetup()
    elseif msg == "status" then
        -- Short user summary (<=15 lines). The full QR-transport diagnostics
        -- stay one branch below under "status diag"; both share the "status"
        -- slash root so the help/README command contract stays synchronized.
        entryCreationKeyState.PrintShortStatus()
    elseif msg == "status diag" then
        entryCreationKeyState.ShowTroubleshootingCopyWindow()
    elseif msg == "taintcheck" then
        -- One-shot diagnostic. Slash-handler frame is hardware-event-rooted
        -- (clean). Reads C_LFGList directly + per-field issecretvalue dump.
        -- No emit, no queue interaction. Useful with active applicants (probe
        -- their fields) or empty listing (probe lockdown / version flags only).
        print("|cff00ff7fApplicantScout|r taintcheck:")
        local lfgReadsAllowed = not IsChatMessagingLockdown()
        print("  InChatMessagingLockdown: " .. tostring(not lfgReadsAllowed))
        if not lfgReadsAllowed then
            print("  LFG applicant reads skipped during ChatMessagingLockdown")
            return
        end
        local applicantsOK, rawApplicants = pcall(C_LFGList.GetApplicants)
        local applicants = applicantsOK and SafeTable(rawApplicants) or nil
        if not applicants then
            print("  applicants: unavailable")
            return
        end
        print("  applicants: " .. #applicants)
        for i = 1, math.min(3, #applicants) do
            local rawID = applicants[i]
            local id, info, apiID = entryCreationKeyState.GetApplicantInfoForTransport(rawID)
            local memberName, memberClass, memberILvl,
                  memberRole, memberScore, memberSpecID
            if id and id > 0 then
                local _memberOK
                _memberOK, memberName, memberClass, memberILvl,
                    memberRole, memberScore, memberSpecID =
                    entryCreationKeyState.GetApplicantMemberInfoForTransport(
                    apiID or id,
                    1
                )
            end
            print(string.format("  #%d id=%s (id_secret=%s) status=%s",
                  i, SafeDiag(id), tostring(IsSecretValue(rawID)),
                  info and SafeDiag(_GetApplicantApplicationStatus(info)) or "n/a"))
            print(string.format("    name=%s(s=%s) class=%s(s=%s) specID=%s(s=%s)",
                  SafeDiag(memberName),
                  tostring(IsSecretValue(memberName)),
                  SafeDiag(memberClass),
                  tostring(IsSecretValue(memberClass)),
                  SafeDiag(memberSpecID),
                  tostring(IsSecretValue(memberSpecID))))
            print(string.format("    ilvl=%s(s=%s) score=%s(s=%s) role=%s(s=%s)",
                  SafeDiag(memberILvl),
                  tostring(IsSecretValue(memberILvl)),
                  SafeDiag(memberScore),
                  tostring(IsSecretValue(memberScore)),
                  SafeDiag(memberRole),
                  tostring(IsSecretValue(memberRole))))
        end
    elseif msg == "reset" then
        -- Queue a fresh snapshot on the next eligible scan-tick. Clears dedup
        -- and in-flight inspect batch state, but preserves known spec cache so
        -- support recovery does not create unnecessary inspect churn.
        lastSnapshotHash = nil
        if isSessionActive then
            entryCreationKeyState.lastDeliverySnapshotHash = nil
            entryCreationKeyState.lastDeliverySnapshotSendCount = 0
            entryCreationKeyState.ClearQROverflowTransport("manual-reset")
            -- An old result must still drain, but cannot restore dedup state
            -- before the replacement snapshot is built.
            if entryCreationKeyState.screenshotAwaitingResult then
                entryCreationKeyState.screenshotAwaitingSuperseded = true
            elseif entryCreationKeyState.qrPaintInProgress
                or entryCreationKeyState.qrCaptureInProgress then
                entryCreationKeyState.qrPaintJobGen =
                    (entryCreationKeyState.qrPaintJobGen or 0) + 1
                entryCreationKeyState.ClearQRTransportJob()
                _ReleaseForceVisibleShotLease(qrForceVisibleShotGen)
            end
        end
        entryCreationKeyState.applicantMemberInfoCache = nil
        pendingShotDirty = false
        entryCreationKeyState.ClearScreenshotFailureState()
        entryCreationKeyState.lastQuietFullPartySignature = nil
        entryCreationKeyState.lastPayloadQuietFullPartySignature = nil
        entryCreationKeyState.MarkRosterCompositionChanged()
        entryCreationKeyState.ClearRosterInspectBatchState()
        entryCreationKeyState.ClearRosterInspectFailureState()
        entryCreationKeyState.ResetInteractionSlotsForWorldTransition()
        scanDirty = true
        APSPrint("resync queued — emits when transport is active and QR is available")
    elseif msg == "shotnow" then
        entryCreationKeyState.RequestForcedSnapshot()
    elseif msg == "qrvisible" then
        -- Toggle and persist the debug-visible override. It remains available
        -- after `/reload`; `/apscout off` clears it so disabling the addon
        -- cannot unexpectedly restore a visible QR on the next login.
        entryCreationKeyState.SetQRAlwaysVisible(not qrAlwaysVisible)
        _RefreshQRVisibility()
        APSPrint("QR frame always-visible: " .. tostring(qrAlwaysVisible))
    elseif msg == "qrmove" then
        entryCreationKeyState.ToggleQRMoveMode()
    elseif msg == "qrreset" then
        entryCreationKeyState.ResetQRPositionForSupport()
    elseif msg == "debug" or msg == "debug on" then
        _SetDebug(true)
    elseif msg == "debug off" or msg == "nodebug" then
        _SetDebug(false)
    elseif command == "selftest" then
        -- Start/stop wrapper around the shared selftest export helper above;
        -- the branch itself performs no transport, chat, or LFG work.
        entryCreationKeyState.ToggleSelfTest(arg)
    elseif command == "help" then
        -- Two-level help: bare `/apscout help` (or an unknown topic) shows
        -- the essential showcase; `/apscout help all` shows every command.
        -- Unknown slash roots still fall through to the else branch below.
        if arg == "all" then
            PrintHelpAll()
        else
            PrintHelp()
        end
    else
        PrintHelp()
    end
end


-- Native discovery hooks: addon compartment entry (click opens the same
-- settings panel, tooltip shows enabled/session/suppressed) plus a proxy entry
-- in the new Settings API opening that same panel. No minimap icon by design:
-- slash + settings panel stay the baseline; these hooks only surface them in
-- normal WoW UI chrome. Everything is guarded so missing APIs (older clients,
-- fixture harness) stay inert.
do
    local function openApplicantScoutConfig()
        entryCreationKeyState.ToggleSettingsPanel()
    end

    local function showCompartmentTooltip(button)
        local tooltip = _G.GameTooltip
        if not tooltip then return end
        tooltip:SetOwner(button, "ANCHOR_LEFT")
        tooltip:SetText("ApplicantScout")
        local dbEnabled = ApplicantScoutDB and ApplicantScoutDB.enabled
        tooltip:AddLine("Enabled: " .. tostring(dbEnabled == true))
        tooltip:AddLine("Session: " .. (isSessionActive and "active" or "idle"))
        entryCreationKeyState.RefreshQRGameplaySuppression()
        local suppressed = entryCreationKeyState.qrGameplaySuppressed == true
        tooltip:AddLine("Suppressed: " .. (suppressed
            and tostring(entryCreationKeyState.qrGameplaySuppressionReason) or "no"))
        tooltip:AddLine("Click: open settings")
        tooltip:Show()
    end

    local function hideCompartmentTooltip()
        local tooltip = _G.GameTooltip
        if tooltip then tooltip:Hide() end
    end

    local function registerCompartmentEntry()
        local compartment = _G.AddonCompartmentFrame
        if not compartment or type(compartment.RegisterAddon) ~= "function" then return end
        pcall(compartment.RegisterAddon, compartment, {
            text = "ApplicantScout",
            icon = "Interface\\AddOns\\ApplicantScout\\media\\logo.png",
            notCheckable = true,
            registerForAnyLoad = true,
            func = openApplicantScoutConfig,
            funcOnEnter = showCompartmentTooltip,
            funcOnLeave = hideCompartmentTooltip,
        })
    end

    local function registerSettingsProxy()
        local addonSettings = _G.Settings
        if type(addonSettings) ~= "table" then return end
        if type(addonSettings.RegisterCanvasLayoutCategory) ~= "function" then return end
        local proxy = CreateFrame("Frame", "ApplicantScoutSettingsProxy")
        local title = proxy:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
        title:SetPoint("TOPLEFT", 16, -16)
        title:SetText("ApplicantScout")
        local hint = proxy:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
        hint:SetPoint("TOPLEFT", title, "BOTTOMLEFT", 0, -8)
        hint:SetWidth(500)
        hint:SetJustifyH("LEFT")
        hint:SetText("ApplicantScout settings live next to the Group Finder window.")
        local openButton = CreateFrame("Button", nil, proxy, "UIPanelButtonTemplate")
        openButton:SetPoint("TOPLEFT", hint, "BOTTOMLEFT", 0, -12)
        openButton:SetSize(180, 26)
        openButton:SetText("Open settings")
        openButton:SetScript("OnClick", openApplicantScoutConfig)
        local ok, category =
            pcall(addonSettings.RegisterCanvasLayoutCategory, proxy, "ApplicantScout")
        if ok and category
           and type(addonSettings.RegisterAddOnCategory) == "function" then
            pcall(addonSettings.RegisterAddOnCategory, category)
        end
    end

    local watcher = CreateFrame("Frame")
    watcher:RegisterEvent("PLAYER_LOGIN")
    watcher:SetScript("OnEvent", function()
        InitDB()
        registerCompartmentEntry()
        registerSettingsProxy()
    end)
end

-- Setup is account-wide and independent of transport: QR has no return channel
-- that could establish whether the Windows app is installed or running.
do
    -- Isolate wizard locals from the main chunk's Lua 5.1 local-variable limit.
    (function()
        local downloadURL = "https://github.com/Antrakt92/ApplicantScout-Companion/releases/latest"
        local guideURL = "https://github.com/Antrakt92/ApplicantScout-Companion/blob/main/docs/GETTING_STARTED.md"
        local locales = _addonNS.CompanionSetupLocales
        local languageOrder = {"enUS", "deDE", "esES", "esMX", "frFR", "itIT", "ptBR", "ruRU", "koKR", "zhCN", "zhTW"}
        local languageAliases = {ruRU = "Russian", koKR = "Korean", zhCN = "Simplified", zhTW = "Traditional"}
        -- Output language can differ from the client install's available fonts.
        -- Own these FontObjects so other windows and Blizzard templates stay intact.
        local latinFonts = {"Fonts\\ARIALN.TTF", "Fonts\\FRIZQT__.TTF", "Fonts\\2002.TTF", "Fonts\\ARKai_T.ttf"}
        local fontPaths = {
            ruRU = {"Fonts\\ARIALN.TTF", "Fonts\\2002.TTF", "Fonts\\ARKai_T.ttf", "Fonts\\MORPHEUS_CYR.TTF"},
            koKR = {"Fonts\\2002.TTF", "Fonts\\K_Pagetext.ttf"},
            zhCN = {"Fonts\\ARKai_T.ttf", "Fonts\\ARKai_C.ttf", "Fonts\\ARHei.TTF"},
            zhTW = {"Fonts\\arheiuhk_bd.TTF", "Fonts\\ARKai_T.ttf", "Fonts\\ARKai_C.ttf", "Fonts\\ARHei.TTF"},
        }
        local fonts, fontEntries = {}, {}
        local function fontFor(code, size, tone)
            local key = code .. size .. (tone or "")
            if fonts[key] then return fonts[key] end
            local font = CreateFont("ApplicantScoutSetupFont_" .. key)
            for _, expectedPath in ipairs(fontPaths[code] or latinFonts) do
                local ok = pcall(font.SetFont, font, expectedPath, size, "")
                if ok then
                    local readOK, path, actualSize, flags = pcall(font.GetFont, font)
                    -- SetFont can return nil despite applying; read back the effective face.
                    if readOK and not IsSecretValue(path) and not IsSecretValue(actualSize)
                        and not IsSecretValue(flags) and type(path) == "string"
                        and path:gsub("/", "\\"):lower() == expectedPath:lower()
                        and type(actualSize) == "number" and math.abs(actualSize - size) <= 0.01
                        and (flags == nil or flags == "") then
                        if tone == "disabled" then font:SetTextColor(0.5, 0.5, 0.5)
                        elseif tone == "normal" then font:SetTextColor(0.88, 0.94, 1)
                        else font:SetTextColor(1, 1, 1) end
                        fonts[key] = font
                        return font
                    end
                end
            end
        end
        local function registerFont(region, size, template, isButton, justifyV)
            fontEntries[#fontEntries + 1] = {region = region, size = size, template = template, isButton = isButton, justifyV = justifyV}
        end
        local function attachFont(entry, font)
            if entry.isButton then
                local states = type(font) == "table" and font.normal and font or nil
                entry.region:SetNormalFontObject(states and states.normal or font)
                entry.region:SetHighlightFontObject(states and states.highlight or font)
                entry.region:SetDisabledFontObject(states and states.disabled or font)
            else
                entry.region:SetFontObject(font)
                if entry.justifyV then entry.region:SetJustifyV(entry.justifyV) end
            end
        end
        local function resolveFont(entry, code)
            if not entry.isButton then return fontFor(code, entry.size) end
            local normal = fontFor(code, entry.size, "normal")
            local highlight = fontFor(code, entry.size)
            local disabled = fontFor(code, entry.size, "disabled")
            if normal and highlight and disabled then
                return {normal = normal, highlight = highlight, disabled = disabled}
            end
        end
        local function applyFonts(code)
            local resolved = {}
            for index, entry in ipairs(fontEntries) do
                resolved[index] = resolveFont(entry, code)
                if not resolved[index] then return false end
            end
            for index, entry in ipairs(fontEntries) do attachFont(entry, resolved[index]) end
            return true
        end
        local links = {"https://github.com/Antrakt92/ApplicantScout-Companion", downloadURL,
            "https://www.warcraftlogs.com/api/clients/", guideURL, guideURL}
        local function localeCode()
            local saved = ApplicantScoutDB.setupLocale
            if type(saved) == "string" and locales[saved] then return saved end
            local ok, code = false, nil
            if type(_G.GetLocale) == "function" then ok, code = pcall(_G.GetLocale) end
            if ok and code == "enGB" then code = "enUS" end
            return ok and type(code) == "string" and locales[code] and code or "enUS"
        end
        local panel, urlBox, heading, body, progress, back, nextButton, scroll, content
        local title, copyHint, languageButton, languageMenu, downloadButton, guideButton, laterButton, detailsButton
        local menu, menuLabels, menuChecks, menuActions, greeting, styleButton
        local settingsTab, settingsDescription, settingsBackdrop, navigationHeading
        local ensureSettings, refreshSettings
        local settingsView = false
        local cards = {}
        local preview, reminder, quickDownloadButton
        local languageItems, stepButtons = {}, {}
        local requested, ready, queued, postponed = false, false, false, false
        local internalHide = false
        local fontRetryGeneration, fontRetryAttempts, fontPending = 0, 0, false
        local page, selectedURL, expanded = 1, downloadURL, false
        local viewHeight = 260

        local function savedPage()
            local value = ApplicantScoutDB.setupStep
            if not IsSecretValue(value) and type(value) == "number" and value >= 1
                and value <= #links and value == math.floor(value) then return value end
            return 1
        end

        local function paintButton(widget, primary, selected)
            widget.setupPrimary, widget.setupSelected = primary, selected
            if primary then widget:SetBackdropColor(0.04, 0.34, 0.31, 1)
            elseif selected then widget:SetBackdropColor(0.08, 0.20, 0.24, 1)
            else widget:SetBackdropColor(0.09, 0.12, 0.17, 1) end
            if primary or selected then widget:SetBackdropBorderColor(0.22, 0.70, 0.63, 1)
            else widget:SetBackdropBorderColor(0.23, 0.29, 0.36, 1) end
        end

        local function hide()
            if panel then
                urlBox:ClearFocus()
                languageMenu:Hide()
                internalHide = true
                panel:Hide()
                internalHide = false
            end
        end

        local function resize(target)
            target = target or panel
            if not target then return end
            local height, width = UIParent:GetHeight(), UIParent:GetWidth()
            if not IsSecretValue(height) and not IsSecretValue(width)
                and type(height) == "number" and height > 0 and height < math.huge
                and type(width) == "number" and width > 0 and width < math.huge then
                target:SetScale(math.min(1, height / 660, width / 880))
            end
        end

        local function later()
            postponed = true
            requested = false
            hide()
        end

        local function selectLink(url)
            selectedURL = url
            urlBox:SetText(url)
            urlBox:SetCursorPosition(0)
            urlBox:SetFocus()
            urlBox:HighlightText()
        end

        local refresh
        refresh = function(isRetry)
            local scrollOK, priorScroll = pcall(scroll.GetVerticalScroll, scroll)
            priorScroll = scrollOK and SafeNumber(priorScroll, 0) or 0
            if settingsView and not menu then ensureSettings() end
            if not isRetry then
                fontRetryGeneration = fontRetryGeneration + 1
                fontRetryAttempts = 0
            end
            local code = localeCode()
            local missingFont = not applyFonts(code)
            fontPending = missingFont
            if missingFont then
                code = "enUS"
                if not applyFonts(code) then
                    for _, entry in ipairs(fontEntries) do
                        attachFont(entry, entry.isButton and {
                            normal = entry.template, highlight = "GameFontHighlight", disabled = "GameFontDisable",
                        } or entry.template)
                    end
                end
            end
            local language = locales[code]
            local pages, ui = language.pages, language.ui
            local step = pages[page]
            if not settingsView then ApplicantScoutDB.setupStep = page end
            heading:SetText(settingsView and language.menu[1] or step.title)
            local showPreview = not settingsView and not expanded
            local sidePreview = page == 1
            body:SetWidth(showPreview and sidePreview and 304 or 548)
            preview:SetShown(showPreview)
            body:SetText((missingFont and "This WoW installation could not load the selected language's font. Showing English; your language choice is saved.\n\n" or "")
                .. (expanded and step.body or step.summary))
            local measured, textHeight = pcall(body.GetStringHeight, body)
            textHeight = measured and SafeNumber(textHeight, 0) or 0
            if textHeight <= 0 then textHeight = 588 end
            local illustratedHeight = textHeight
            if showPreview then
                preview:ClearAllPoints()
                if sidePreview then
                    preview:SetPoint("TOPRIGHT", 0, -24)
                    preview:SetSize(212, 170)
                    preview:SetTexture("Interface\\AddOns\\ApplicantScout\\media\\setup-preview.tga")
                    preview:SetTexCoord(0, 1, 0, 412 / 512)
                    illustratedHeight = math.max(textHeight, 194)
                else
                    local images = {
                        [2] = {"setup-download", 95, 600 / 1024, 110 / 128},
                        [3] = {"setup-wcl", 232, 1, 457 / 512},
                        [4] = {"setup-settings", 279, 663 / 1024, 356 / 512},
                        [5] = {"setup-preview", 418, 1, 412 / 512},
                    }
                    local illustration = images[page]
                    preview:SetPoint("TOPLEFT", 0, -textHeight - 16)
                    preview:SetSize(520, illustration[2])
                    preview:SetTexture("Interface\\AddOns\\ApplicantScout\\media\\" .. illustration[1] .. ".tga")
                    preview:SetTexCoord(0, illustration[3], 0, illustration[4])
                    illustratedHeight = textHeight + 16 + illustration[2]
                end
            end
            local needsScroll = illustratedHeight > viewHeight
            local contentHeight = needsScroll and illustratedHeight + 12 or viewHeight
            content:SetHeight(contentHeight)
            scroll:SetVerticalScroll(isRetry and math.max(0, math.min(priorScroll, contentHeight - viewHeight)) or 0)
            scroll.ScrollBar:SetShown(needsScroll)
            title:SetText(ui.title)
            progress:SetText(settingsView and (missingFont and "Font unavailable; showing English" or language.menu[1])
                or string.format(ui.step, page, #pages))
            languageButton:SetText(code == "enUS" and ui.language .. ": " .. language.name
                or language.name .. " / Language")
            copyHint:SetText(ui.copy)
            downloadButton:SetText(page == 1 and ui.source or page == 3 and ui.wcl
                or page >= 4 and ui.guide or ui.download)
            downloadButton:SetWidth(page == 1 and 180 or 270)
            downloadButton:GetFontString():SetWidth(downloadButton:GetWidth() - 16)
            guideButton:ClearAllPoints()
            guideButton:SetPoint("BOTTOMLEFT", page == 1 and 408 or 314, 114)
            guideButton:SetWidth(page == 1 and 180 or 282)
            guideButton:GetFontString():SetWidth(guideButton:GetWidth() - 16)
            quickDownloadButton:SetText(ui.companionDownload)
            quickDownloadButton:SetShown(not settingsView and page == 1)
            paintButton(downloadButton, page == 2 or page == 3)
            guideButton:SetShown(not settingsView and page < 4)
            guideButton:SetText(ui.guide)
            detailsButton:SetText(expanded and ui.less or ui.details)
            reminder:SetText(ApplicantScoutDB.setupAutoHidden and ui.enableAuto or ui.noAuto)
            paintButton(reminder, not ApplicantScoutDB.setupAutoHidden, ApplicantScoutDB.setupAutoHidden)
            laterButton:SetText(language.menu[13])
            back:SetText(ui.back)
            languageItems.auto:SetText(ui.automatic)
            for _, choiceCode in ipairs(languageOrder) do
                local font = resolveFont({size = 11, isButton = true}, choiceCode)
                if font then attachFont({region = languageItems[choiceCode], isButton = true}, font) end
            end
            -- A font retry changes rendering, not the user's current interaction.
            if not isRetry then
                languageMenu:Hide()
                selectedURL = links[page]
                urlBox:ClearFocus()
                urlBox:SetText(selectedURL)
                urlBox:SetCursorPosition(0)
            end
            back:SetEnabled(settingsView or page > 1)
            nextButton:SetText(page == #pages and language.menu[1] or ui.next)
            paintButton(nextButton, page ~= 2 and page ~= 3)
            for index, widget in ipairs(stepButtons) do
                widget:SetText(index .. ". " .. (index == 4 and "Companion: " or "") .. pages[index].chapter)
                paintButton(widget, false, not settingsView and index == page)
            end
            settingsTab:SetText(language.menu[1])
            navigationHeading:SetText(language.menu[2])
            paintButton(settingsTab, false, settingsView)
            for _, surface in ipairs(cards) do surface:SetShown(not settingsView) end
            for _, widget in ipairs({scroll, urlBox, copyHint, downloadButton, detailsButton,
                nextButton}) do widget:SetShown(not settingsView) end
            reminder:Show()
            if menu then menu:SetShown(settingsView) end
            settingsBackdrop:SetShown(settingsView)
            settingsDescription:SetShown(settingsView)
            if settingsView then refreshSettings(language) end
            -- Cold font readback can be inconclusive. Retry briefly, never forever.
            if missingFont and fontRetryAttempts < 3 then
                fontRetryAttempts = fontRetryAttempts + 1
                local generation = fontRetryGeneration
                C_Timer.After(0.2 * fontRetryAttempts, function()
                    if generation == fontRetryGeneration and panel:IsShown() then refresh(true) end
                end)
            end
        end

        local function navigate(target)
            if target == page and not settingsView then return end
            settingsView = false
            if greeting then greeting:ClearFocus() end
            page, expanded = target, false
            refresh()
        end

        local function createPanel()
            panel = CreateFrame("Frame", "ApplicantScoutCompanionSetup", UIParent, "BackdropTemplate")
            panel:SetSize(840, 620)
            panel:SetPoint("CENTER")
            panel:SetFrameStrata("DIALOG")
            panel:SetClampedToScreen(true)
            panel:EnableMouse(true)
            -- Keep the guide usable on smaller displays without changing UI scale.
            resize()
            if type(UISpecialFrames) == "table" then
                local registered = false
                for _, name in ipairs(UISpecialFrames) do
                    if name == "ApplicantScoutCompanionSetup" then registered = true; break end
                end
                if not registered then table.insert(UISpecialFrames, "ApplicantScoutCompanionSetup") end
            end
            panel:SetBackdrop({
                bgFile = "Interface\\Buttons\\WHITE8X8",
                edgeFile = "Interface\\Buttons\\WHITE8X8",
                tile = true, tileSize = 16, edgeSize = 1,
                insets = { left = 1, right = 1, top = 1, bottom = 1 },
            })
            panel:SetBackdropColor(0.035, 0.045, 0.065, 1)
            panel:SetBackdropBorderColor(0.23, 0.32, 0.39, 1)
            local accent = panel:CreateTexture(nil, "ARTWORK")
            accent:SetPoint("TOPLEFT", 1, -1)
            accent:SetSize(838, 3)
            accent:SetColorTexture(0.22, 0.70, 0.63, 1)
            local logo = panel:CreateTexture(nil, "ARTWORK")
            logo:SetPoint("TOPLEFT", 20, -20)
            logo:SetSize(32, 32)
            logo:SetTexture("Interface\\AddOns\\ApplicantScout\\media\\logo.png")
            local function label(y, template, height, x, width, size)
                local line = panel:CreateFontString(nil, "OVERLAY", template)
                line:SetPoint("TOPLEFT", x or 20, y)
                line:SetSize(width or 592, height)
                line:SetJustifyH("LEFT")
                line:SetJustifyV("TOP")
                registerFont(line, size or (template == "GameFontNormalLarge" and 16 or 12), template)
                return line
            end
            title = label(-20, "GameFontNormalLarge", 28, 64, 548, 18)
            progress = label(-50, "GameFontHighlightSmall", 20, 64, 300)
            heading = label(-86, "GameFontNormalLarge", 40, nil, nil, 18)
            local function card(y, height)
                -- Background textures share the text's frame; child frames would cover parent labels.
                local surface = panel:CreateTexture(nil, "BACKGROUND")
                surface:SetPoint("TOPLEFT", 20, y)
                surface:SetSize(592, height)
                surface:SetColorTexture(0.065, 0.085, 0.115, 1)
                cards[#cards + 1] = surface
                return surface
            end
            settingsBackdrop = card(-130, 362)
            table.remove(cards)
            settingsDescription = label(-502, "GameFontHighlightSmall", 56, 32, 564)
            card(-130, 284)
            scroll = CreateFrame("ScrollFrame", nil, panel, "UIPanelScrollFrameTemplate")
            scroll:SetPoint("TOPLEFT", 32, -142)
            scroll:SetSize(548, viewHeight)
            scroll:HookScript("OnScrollRangeChanged", function(self, _, verticalRange)
                self.ScrollBar:SetShown(SafeNumber(verticalRange, 0) > 0)
            end)
            content = CreateFrame("Frame", nil, scroll)
            content:SetSize(548, 600)
            scroll:SetScrollChild(content)
            body = content:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
            body:SetPoint("TOPLEFT")
            body:SetWidth(548)
            body:SetJustifyH("LEFT")
            body:SetJustifyV("TOP")
            registerFont(body, 14, "GameFontHighlight")
            preview = content:CreateTexture(nil, "ARTWORK")
            preview:SetPoint("TOPRIGHT", 0, -24)
            preview:SetSize(212, 170)
            preview:SetTexture("Interface\\AddOns\\ApplicantScout\\media\\setup-preview.tga")
            preview:SetTexCoord(0, 1, 0, 412 / 512)
            card(-466, 96)
            urlBox = CreateFrame("EditBox", nil, panel, "InputBoxTemplate")
            urlBox:SetSize(552, 24)
            urlBox:SetPoint("TOPLEFT", 38, -514)
            urlBox:SetFontObject("GameFontHighlightSmall")
            urlBox:SetAutoFocus(false)
            urlBox:SetMaxLetters(256)
            urlBox:SetScript("OnEscapePressed", later)
            urlBox:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
            urlBox:SetScript("OnEditFocusGained", function(self) self:HighlightText() end)
            -- Keep each selected official address intact after accidental typing/paste.
            urlBox:SetScript("OnTextChanged", function(self, userInput)
                if userInput then
                    self:SetText(selectedURL)
                    self:HighlightText()
                end
            end)
            copyHint = label(-542, "GameFontHighlightSmall", 22, 32, 564)
            local function button(text, x, y, width, action, name)
                local widget = CreateFrame("Button", name, panel, "BackdropTemplate")
                widget:SetSize(width, 32)
                widget:SetPoint("BOTTOMLEFT", x, y)
                widget:SetBackdrop({bgFile = "Interface\\Buttons\\WHITE8X8", edgeFile = "Interface\\Buttons\\WHITE8X8", edgeSize = 1})
                local textRegion = widget:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
                textRegion:SetPoint("CENTER")
                textRegion:SetSize(width - 16, 28)
                textRegion:SetJustifyH("CENTER")
                widget:SetFontString(textRegion)
                widget:SetText(text)
                registerFont(widget, 12, "GameFontNormal", true)
                widget:SetScript("OnClick", action)
                widget:SetScript("OnEnter", function(self)
                    if self:IsEnabled() then self:SetBackdropBorderColor(0.42, 0.90, 0.81, 1) end
                end)
                widget:SetScript("OnLeave", function(self) paintButton(self, self.setupPrimary, self.setupSelected) end)
                paintButton(widget)
                return widget
            end
            detailsButton = button("More detail", 20, 162, 184, function()
                expanded = not expanded
                refresh(true)
                scroll:SetVerticalScroll(0)
                languageMenu:Hide()
            end, "ApplicantScoutSetupDetails")
            reminder = button("", 628, 566, 172, function()
                ApplicantScoutDB.setupAutoHidden = not ApplicantScoutDB.setupAutoHidden
                ApplicantScoutDB.setupDismissed = ApplicantScoutDB.setupAutoHidden
                if ApplicantScoutDB.setupAutoHidden then later() else refresh(true) end
            end, "ApplicantScoutSetupNoAuto")
            reminder:SetHeight(36)
            downloadButton = button("Select download link", 32, 114, 270, function() selectLink(links[page]) end,
                "ApplicantScoutSetupLink")
            guideButton = button("Illustrated guide", 314, 114, 282, function() selectLink(guideURL) end)
            quickDownloadButton = button("Select download link", 220, 114, 180,
                function() selectLink(downloadURL) end, "ApplicantScoutSetupQuickDownload")
            paintButton(quickDownloadButton, true)
            laterButton = button("Close", 20, 18, 96, later)
            back = button("Back", 366, 18, 98, function()
                if settingsView then navigate(page) elseif page > 1 then navigate(page - 1) end
            end)
            nextButton = button("Next", 472, 18, 140, function()
                if page == #links then entryCreationKeyState.ShowAddonSettings() else navigate(page + 1) end
            end, "ApplicantScoutSetupNext")
            local navigationBackground = panel:CreateTexture(nil, "BACKGROUND")
            navigationBackground:SetPoint("TOPLEFT", 628, -88)
            navigationBackground:SetSize(192, 390)
            navigationBackground:SetColorTexture(0.045, 0.065, 0.09, 1)
            navigationHeading = label(-96, "GameFontHighlightSmall", 24, 644, 160)
            for index = 1, #links do
                local target = index
                stepButtons[index] = button("", 644, 446 - (index - 1) * 54, 160,
                    function() navigate(target) end, "ApplicantScoutSetupStep" .. index)
                stepButtons[index]:SetHeight(46)
                stepButtons[index]:GetFontString():SetHeight(38)
            end
            settingsTab = button("", 644, 160, 160,
                function() entryCreationKeyState.ShowAddonSettings() end, "ApplicantScoutSetupSettingsTab")
            settingsTab:SetHeight(46)
            settingsTab:GetFontString():SetHeight(38)
            languageButton = button("", 388, 534, 224, nil, "ApplicantScoutSetupLanguageButton")
            languageMenu = CreateFrame("Frame", nil, panel, "BackdropTemplate")
            languageMenu:SetSize(530, 156)
            languageMenu:SetPoint("TOPRIGHT", languageButton, "BOTTOMRIGHT", 0, -4)
            languageMenu:SetFrameLevel(panel:GetFrameLevel() + 10)
            languageMenu:EnableMouse(true)
            languageMenu:SetBackdrop({
                bgFile = "Interface\\Tooltips\\UI-Tooltip-Background",
                edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
                tile = true, tileSize = 16, edgeSize = 16,
                insets = {left = 4, right = 4, top = 4, bottom = 4},
            })
            languageMenu:SetBackdropColor(0.06, 0.07, 0.09, 1)
            local function languageItem(code, index, text)
                local item = CreateFrame("Button", "ApplicantScoutSetupLanguage_" .. code, languageMenu, "UIPanelButtonTemplate")
                item:SetSize(166, 28)
                item:SetPoint("TOPLEFT", 12 + ((index - 1) % 3) * 172, -12 - math.floor((index - 1) / 3) * 34)
                item:SetNormalFontObject("GameFontHighlightSmall")
                local font = resolveFont({size = 11, isButton = true}, code == "auto" and "enUS" or code)
                if font then attachFont({region = item, isButton = true}, font) end
                item:SetText(text)
                item:SetScript("OnClick", function()
                    ApplicantScoutDB.setupLocale = code ~= "auto" and code or nil
                    refresh()
                end)
                languageItems[code] = item
            end
            languageItem("auto", 1, "Auto (WoW)")
            registerFont(languageItems.auto, 11, "GameFontHighlightSmall", true)
            for index, code in ipairs(languageOrder) do
                languageItem(code, index + 1, locales[code].name
                    .. (languageAliases[code] and " / " .. languageAliases[code] or ""))
            end
            languageButton:SetScript("OnClick", function()
                if languageMenu:IsShown() then languageMenu:Hide() else languageMenu:Show() end
            end)
            local cross = CreateFrame("Button", nil, panel, "UIPanelCloseButton")
            cross:SetPoint("TOPRIGHT", -2, -2)
            cross:SetScript("OnClick", later)
            panel:SetScript("OnHide", function()
                urlBox:ClearFocus()
                if greeting then greeting:ClearFocus() end
                languageMenu:Hide()
                -- Escape hides special frames directly; gameplay hides must still resume.
                if not internalHide and not panel:IsShown() then requested, postponed = false, true end
            end)
            refresh()
            hide()
            entryCreationKeyState.RegisterDialogLayer(panel, function() languageMenu:Hide() end)
        end

        local function canShow()
            return ready and not entryCreationKeyState.qrGameplayLoadingActive
                and not entryCreationKeyState.qrGameplaySuppressed
                and entryCreationKeyState.CleanUnitAPIBoolean(InCombatLockdown) == false
                and (requested or (not postponed and not ApplicantScoutDB.setupAutoHidden and ApplicantScoutDB.enabled))
        end

        local function tryShow()
            queued = false
            if not canShow() then hide(); return end
            if not panel then createPanel()
            elseif fontPending then refresh(true) end
            panel:Show()
            entryCreationKeyState.FocusDialogLayer(panel)
        end

        local function queue()
            if queued then return end
            queued = true
            C_Timer.After(0.2, tryShow)
        end

        -- Reuse transport gameplay/loading recovery so both surfaces resume together.
        entryCreationKeyState.RefreshCompanionSetupForGameplay = function()
            if not canShow() then hide(); return end
            if not panel or not panel:IsShown() then queue() end
        end

        entryCreationKeyState.ShowCompanionSetup = function()
            settingsView = false
            if greeting then greeting:ClearFocus() end
            requested, postponed, page, expanded = true, false, 1, false
            if panel then refresh() end
            queue()
            if not canShow() then
                APSPrint(locales[localeCode()].ui.deferred)
            end
        end

        local styleTokens = {"disabled", "Learning", "FunRelaxed", "FunSerious", "Expert"}
        refreshSettings = function(language)
            local captions = language.menu
            for index, region in pairs(menuLabels) do region:SetText(captions[index]) end
            for index, control in pairs(menuChecks) do
                control.label:SetText(index == 20 and language.ui.noAuto or captions[index])
                local key = control.key
                control:SetChecked(ApplicantScoutDB[key])
            end
            for index, control in pairs(menuActions) do control:SetText(captions[index]) end
            local style = 1
            for index, token in ipairs(styleTokens) do
                if ApplicantScoutDB.autoMPlusPlaystyle == token then style = index end
            end
            styleButton:SetText(captions[4] .. ": " .. captions[14 + style])
            if not greeting:HasFocus() then greeting:SetText(ApplicantScoutDB.autoHiMessage) end
            settingsDescription:SetText(captions[14])
        end
        ensureSettings = function()
            if not menu then
                menu = CreateFrame("Frame", "ApplicantScoutSetupSettings", panel)
                menu:SetSize(620, 362)
                menu:SetPoint("TOPLEFT", 0, -130)
                menuLabels, menuChecks, menuActions = {}, {}, {}
                local function line(index, y, height, size)
                    local region = menu:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
                    region:SetPoint("TOPLEFT", 32, y)
                    region:SetSize(556, height)
                    region:SetJustifyH("LEFT")
                    region:SetJustifyV("TOP")
                    registerFont(region, size or 12, "GameFontHighlight")
                    menuLabels[index] = region
                end
                local function action(index, x, y, width, callback, name)
                    local control = CreateFrame("Button", name, menu, "BackdropTemplate")
                    control:SetPoint("TOPLEFT", x, y)
                    control:SetSize(width, 36)
                    control:SetBackdrop({bgFile = "Interface\\Buttons\\WHITE8X8", edgeFile = "Interface\\Buttons\\WHITE8X8", edgeSize = 1})
                    local text = control:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
                    text:SetPoint("CENTER")
                    text:SetSize(width - 16, 32)
                    control:SetFontString(text)
                    registerFont(control, 12, "GameFontNormal", true)
                    paintButton(control, index == 2)
                    control:SetScript("OnClick", callback)
                    if index then menuActions[index] = control end
                    return control
                end
                local function check(index, key, y, callback)
                    local control = CreateFrame("CheckButton", "ApplicantScoutMenuCheck" .. index, menu, "UICheckButtonTemplate")
                    control:SetPoint("TOPLEFT", 32, y)
                    control:SetSize(28, 28)
                    control:SetHitRectInsets(0, -532, 0, 0)
                    local text = control:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
                    text:SetPoint("LEFT", control, "RIGHT", 8, 0)
                    text:SetSize(532, 28)
                    text:SetJustifyH("LEFT")
                    text:SetJustifyV("MIDDLE")
                    registerFont(text, 12, "GameFontHighlight", false, "MIDDLE")
                    control.key, control.label = key, text
                    control:SetScript("OnClick", function(self)
                        callback(self:GetChecked() and true or false)
                        refresh()
                    end)
                    menuChecks[index] = control
                    if index == 3 then enabledCheckbox = control end
                end
                check(3, "enabled", 0, _SetEnabled)
                styleButton = action(nil, 32, -40, 556, function()
                    local current = ApplicantScoutDB.autoMPlusPlaystyle
                    for index, token in ipairs(styleTokens) do
                        if token == current then _SetAutoMPlusPlaystyle(styleTokens[index % #styleTokens + 1], true); break end
                    end
                    refresh()
                end)
                line(5, -88, 24)
                greeting = CreateFrame("EditBox", "ApplicantScoutMenuGreeting", menu, "InputBoxTemplate")
                greeting:SetPoint("TOPLEFT", 38, -118)
                greeting:SetSize(556, 28)
                menu.autoHiEditBox = greeting
                greeting:SetAutoFocus(false)
                greeting:SetMaxBytes(entryCreationKeyState.AUTO_HI_MAX_BYTES)
                registerFont(greeting, 12, "GameFontHighlight")
                greeting:SetScript("OnEnterPressed", function(self)
                    entryCreationKeyState.SetAutoHiMessage(self:GetText(), true)
                    self:ClearFocus()
                end)
                greeting:SetScript("OnEditFocusLost", function(self)
                    entryCreationKeyState.SetAutoHiMessage(self:GetText(), true)
                end)
                greeting:SetScript("OnEscapePressed", function(self)
                    self:SetText(ApplicantScoutDB.autoHiMessage)
                    self:ClearFocus()
                end)
                check(6, "autoHiGreetNewPartyMembers", -156, function(value)
                    ApplicantScoutDB.autoHiGreetNewPartyMembers = value
                    if not value then entryCreationKeyState.ClearAutoHiAttemptState("new-party") end
                end)
                check(7, "qrAlwaysVisible", -194, function(value)
                    entryCreationKeyState.SetQRAlwaysVisible(value)
                    _RefreshQRVisibility()
                end)
                check(8, "debug", -232, _SetDebug)
                action(9, 32, -282, 270, entryCreationKeyState.RequestForcedSnapshot)
                action(12, 314, -282, 282, function() SlashCmdList.APSCOUT("status") end)
                action(10, 32, -326, 270, entryCreationKeyState.ToggleQRMoveMode)
                action(11, 314, -326, 282, entryCreationKeyState.ResetQRPositionForSupport)
                settingsFrame, settingsFrameAttached = menu, true
            end
        end
        entryCreationKeyState.ShowAddonSettings = function()
            InitDB()
            requested, postponed, settingsView = true, false, true
            if panel then refresh() end
            queue()
            if not canShow() then APSPrint(locales[localeCode()].ui.deferred) end
            return canShow(), canShow() and "shown" or "deferred"
        end
        entryCreationKeyState.ToggleAddonSettings = function()
            if panel and panel:IsShown() and settingsView then
                later()
                return false, "hidden"
            end
            return entryCreationKeyState.ShowAddonSettings()
        end
        entryCreationKeyState.ShowAddonMenu = function()
            entryCreationKeyState.ShowCompanionSetup()
        end

        local watcher = CreateFrame("Frame")
        watcher:RegisterEvent("PLAYER_LOGIN")
        watcher:RegisterEvent("DISPLAY_SIZE_CHANGED")
        watcher:RegisterEvent("UI_SCALE_CHANGED")
        watcher:SetScript("OnEvent", function(_, event)
            if event == "PLAYER_LOGIN" then
                InitDB()
                page = savedPage()
                ready = true
                queue()
            else
                resize(panel)
            end
        end)
    end)()
end
