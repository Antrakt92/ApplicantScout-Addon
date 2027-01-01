# Changelog

## 0.14.16 - 01-Jan-2027 — Fresh party details after rejoining

Paired release with ApplicantScout Companion `0.26.1`.

### Addon

- Check specializations again when you leave and quickly rejoin the same players.
- Cancel delayed greetings when you leave a group so they cannot reach your next party.

### Companion

- Keep Mythic+ Fit and dungeon details consistent across overlapping logs, single runs and changes in timed runs. Use logged experience to break close ties.
- Reject invalid key levels and clear unfinished edits when you leave the party.
- Keep cleared applicants from returning after a restart, refresh diagnostics on opening and protect unsaved settings during updates or exit.

## 0.14.15 - 27-Dec-2026 — More reliable party updates

Paired release with ApplicantScout Companion `0.26.0`.

### Addon

- Keep repeated group updates from delaying the first roster capture. Refresh inspections for returning players even when their names appeared late.
- Update the open settings window after slash commands without losing unfinished edits.
- Reset invalid saved QR positions so the code can appear in its default location.

### Companion

- Open Party from the launcher before the first QR arrives and check capture progress and individual player status.
- Remove departed players from filtered lists and clear stale pins. Keep cached results tied to the correct character.
- Improve Mythic+ dungeon matching and ratings, screenshot handling, WoW detection and settings recovery.

## 0.14.14 - 15-Dec-2026 — Party roster recovery

Paired release with ApplicantScout Companion `0.25.2`.

### Addon

- Retry party inspections when out-of-range players become inspectable without using up the request budget while they are out of range.
- Recover a temporarily unreadable roster after the short retries run out, even when nobody joins or leaves.

### Companion

- Let WoW sync restart when a previous watcher has already exited after a stop timeout.
- The screenshot and QR format remains compatible with previous supported versions.

## 0.14.13 - 10-Dec-2026 — More reliable QR captures and raid updates

Paired release with ApplicantScout Companion `0.25.1`.

### Addon

- Run a queued `/apscout shotnow` once captures can resume, including after reloading inside an active Mythic+ run. Check Group Finder access when the snapshot is taken.
- Keep the QR frame under the cursor while dragging it during a capture.
- Preserve the last confirmed roster while a member's identity is temporarily unavailable. Limit repeated raid inspections so one unresponsive member won't hold up the others.
- Skip follower NPCs in Auto Hi and resume queued greetings when a player's identity becomes available.

### Companion

- Resolve conflicting records for the same Mythic+ dungeon and key before calculating Fit.
- Wait for a fresh QR snapshot before fetching Warcraft Logs for rows restored from cache. Keep settings, screenshot-folder warnings, and update progress consistent during background work.
- The screenshot and QR format remains compatible with previous supported versions.

## 0.14.12 - 02-Dec-2026 — Retail 12.1.7 and faster Party access

Paired release with ApplicantScout Companion `0.25.0`.

### Addon

- Support Retail 12.1.7 and keep party names flowing while WoW is still resolving specializations or access to Group Finder.
- Preserve newer roster updates and manual resyncs when an earlier screenshot finishes late. Leave screenshot settings alone when a manual capture is already in progress.
- Keep the QR frame in position when UI scale changes and leave the Group Finder form untouched while ApplicantScout is disabled.

### Companion

- Open Party on joining a group while WoW is in focus. Show member names first and fill in rankings as they arrive. A manual collapse stays in effect for that group.
- Clear stale raid context after a roster transition and count each Mythic+ dungeon once when ranking data contains duplicates.
- Recover missed Windows screenshot notifications and keep cached results available during Warcraft Logs sign-in retries.
- The screenshot and QR format remains compatible with previous supported versions.

## 0.14.11 - 18-Nov-2026 — Faster party updates and more reliable captures

Paired release with ApplicantScout Companion `0.24.9`.

### Addon

- Show party members sooner after joining a group. Specializations and item levels fill in as WoW returns them.
- Keep the posted Mythic+ level when the leader holds a different key, and exclude ordinary dungeon listings from Mythic+ targeting.
- Apply the default Group Finder playstyle only when the new-listing form can verify the selection.
- Keep Auto Hi from greeting the wrong player or repeating a greeting while the party roster loads.
- Restore screenshot quality and format reliably after capture. Keep transient or conflicting roster data from replacing a valid group or applicant list.

### Companion

- Recover skipped or replaced screenshots and retain newer multipart captures when file timestamps move backwards.
- Keep live overlay updates and screenshot monitoring working through character changes, path edits and watcher recovery.
- Respect Warcraft Logs retry delays and keep authentication error details out of normal logs.
- Ship a QR-only ZBar decoder on Windows. The screenshot and QR data format remains compatible with previous supported versions.

## 0.14.10 - 05-Nov-2026 — Window controls and maintenance

Paired release with ApplicantScout Companion `0.24.8`.

- Keep window controls above their parent when opening or raising addon windows.
- Group ApplicantScout under Antrakt92 in the AddOns list.
- Make the setup guide easier to follow.
- Companion: update bundled certificate data and build dependencies.
- The screenshot and QR capture format is unchanged.

## 0.14.8 - 29-Oct-2026 — Companion screenshot cleanup

Paired release with ApplicantScout Companion `0.24.6`.

- Companion: clean up accumulated ApplicantScout screenshots in small background batches.
- Companion: retry temporarily blocked deletions while preserving screenshots without a readable ApplicantScout QR code.
- Companion: keep historical captures out of live updates, recover cleanup warnings, and keep shutdown responsive.
- The addon capture format and in-game behavior are unchanged.

## 0.14.7 - 29-Oct-2026 (not published) — Companion screenshot cleanup

Paired release with ApplicantScout Companion `0.24.5`.

- Companion: clean up accumulated ApplicantScout screenshots in small background batches.
- Companion: retry temporarily blocked deletions while preserving screenshots without a readable ApplicantScout QR code.
- Companion: keep historical captures out of live updates, recover cleanup warnings, and keep shutdown responsive.
- The addon capture format and in-game behavior are unchanged.

## 0.14.6 - 29-Oct-2026 — Faster capture and overlay updates

Paired release with ApplicantScout Companion `0.24.4`.

### Addon

- Avoid processing the same pending snapshot twice in one update.
- Apply the always-visible QR setting immediately.
- The addon capture format is unchanged.

### Companion

- Reduce CPU work when calculating Mythic+ Fit and decoding local RaiderIO profiles.
- Avoid unnecessary full-screen image conversion during QR recovery.
- Update build dependencies and automated security checks.

### License

- Simplify the wording of the reuse license.

## 0.14.5 - 22-Oct-2026 — Copyable diagnostics and reliability

Paired release with ApplicantScout Companion `0.24.3`.

### Addon

- Open `/apscout status diag` in a scrollable window with Select all and Ctrl+C instead of flooding chat.
- Keep full reports readable and copyable with long or unusual group and listing text; recover rejected text and show a clear error if the client cannot display it.
- Preserve self-test reports separately and defer opening the copy window until combat ends.
- Show unavailable group counts accurately instead of reporting zero.
- Retry capture setup when WoW does not accept the screenshot settings needed for readable QR codes, and restore the original settings afterward.
- Keep setup and settings windows layered correctly alongside other addons.
- The addon capture format is unchanged.

### Companion

- Update screenshot decoding, trusted certificates and Qt to address dependency security advisories, and remove unused bundled components.
- Keep the target key readable in compact overlay controls.
- Distinguish temporary Warcraft Logs outages from rejected credentials.
- Preserve player realm information across queued captures with temporarily missing identity data.
- Improve WoW sync helper startup, cancellation and shutdown handling.
- Recover damaged usage preferences without enabling reporting.
- Reject incomplete RaiderIO databases and invalid Warcraft Logs key levels.

### License

- Let authors choose their positive reward share when reusing original code. Earlier permissions and third-party terms remain valid.

## 0.14.4 - 18-Oct-2026 — Companion raid progress and installation fixes

Paired release with ApplicantScout Companion `0.24.2`.

- Companion: restore recorded Nymrissa Wavecaller kills and keep seasonal raid progress on the correct bosses.
- Companion: avoid false running-app errors during installation when Windows process checks are slow.
- The addon capture format is unchanged.

## 0.14.3 - 17-Oct-2026 — Companion raid progress fixes (not published)

Paired release with ApplicantScout Companion `0.24.1`.

- Companion: restore recorded Nymrissa Wavecaller kills after RaiderIO moves her raid out of its current raid list.
- Companion: keep seasonal boss progress matched to the correct raid and reject duplicate raid records.
- The addon capture format is unchanged.

## 0.14.2 - 16-Oct-2026 — Retail 12.1.5 and Kith'ix

Paired release with ApplicantScout Companion `0.24.0`.

- Update compatibility metadata for Retail 12.1.5.
- Companion: include Kith'ix in raid results, logged coverage and manual boss details.
- The addon capture format is unchanged.

## 0.14.1 - 13-Oct-2026 — Companion player estimates and dungeon results

Paired release with ApplicantScout Companion `0.23.0`.

- Companion: combine nearby applying-spec WCL damage and verified in-time
  experience in Mythic+ Fit, with clear sources and limited-log indicators.
- Companion: match M+ DPS summaries and colours to visible dungeon logs;
  improve target sorting, raid refreshes, missing-data handling and resizing.
- Refresh overlay explanations and previews. The addon capture format is unchanged.
- Update original-code reuse terms. Earlier license grants and third-party terms
  remain in force; see `LICENSE`.

## 0.14.0 - 04-Oct-2026 — Guided setup and unified settings

Compatible with ApplicantScout Companion `0.22.2`; the Windows app is unchanged.
Companion compatibility baseline: ApplicantScout addon `0.13.5`.

### Added

- Set up Companion in a five-step in-game guide with installation, Warcraft Logs,
  screenshot folders, startup options and a first-results check.
- View download, Warcraft Logs, Companion settings and results screenshots
  directly in the guide. Select separate project, download and illustrated-guide links.
- Use the guide in every supported WoW language, with remembered language choices
  and compatible font fallbacks.
- Find ApplicantScout under Dungeons & Raids in the AddOn list in every language.

### Improved

- Installation and addon settings share one compact window with sidebar navigation.
  Open it with `/apscout`; open addon settings with `/apscout config`.
- Read shorter instructions, open More detail when needed, and resume unfinished steps.
- Choose Don't show on login beside the close button to disable future automatic
  opening. Reopen manually and use Show on login to restore it. Ordinary closing
  postpones the window until the next login or reload.
- Use a solid background, tighter spacing and aligned checkbox captions.

### Fixed

- Show setup until automatic opening is explicitly disabled, including after older
  guide-completion flags. Hide scrollbars when content fits.
- Preserve copying, reading position and language choices during font recovery.
- Close with Escape and keep the window within the screen after display changes.

## 0.13.5 - 02-Oct-2026 — Companion sorting and reliability

Paired release with ApplicantScout Companion `0.22.2`.

- Update overlay previews to show the keyboard-accessible grouped sort menu.
- Companion: improve readability, detail refreshes, screenshot processing, settings persistence and update handling.

## 0.13.2 - 27-Sep-2026 — Capture and applicant reliability

Paired release with ApplicantScout Companion `0.21.2`.

- Keep the active group session when WoW temporarily cannot provide a roster count.
- Recover screenshot settings after a failed capture setup and retry safely.
- Refresh applicant details and clear cached identities between group sessions.
- Include the complete changelog in manual download packages.
- Companion: shorter tooltips, safer updates, and fixes for settings, cached data
  and foreground-window tracking. M+ DPS applies to all roles, including healers.

## 0.13.0 - 26-Sep-2026 - Self-test export, help tiers and session status

Paired release with ApplicantScout Companion `0.21.0`.

- Show a short capture summary with `/apscout status`; keep detailed QR
  troubleshooting under `/apscout status diag`.
- Open ApplicantScout settings from WoW's AddOn Compartment or Settings, and
  confirm in chat when a scouting session starts.
- Reduce repeated Group Finder drag checks and roster lookups, and avoid
  repeated screenshot-setting warnings.
- Link CurseForge for addon updates in the in-game setup guide, and list Wago
  alongside CurseForge in the README.
- Run Delve, follower dungeon and scenario listings through the normal
  scouting path with key level 0; NPC companions never enter the roster.
- Check the addon health in-game with a self-test that can export an
  isolated report for troubleshooting.
- Find every command with two help tiers: short help plus the full list
  behind `help all`.
- Verify the QR capture path without sending anything using a dry-run probe
  with a chat summary.
- Fix roster, realm and offline edge cases without breaking protected
  gameplay rules.

## 0.12.0 - 24-Sep-2026 - Group Finder movement and past-season ratings

Paired release with ApplicantScout Companion `0.20.1` (companion-only patch, no addon change needed).

- Support Retail 12.1.0 and PTR 12.1.5 with the same package. In Companion
  Settings, choose the Screenshots folder of the client you want to use.
- Drag Group Finder from its background, title or buttons outside combat.
  Normal clicks, text fields, sliders and controls with their own drag actions
  keep working.
- Keep other open windows stationary while moving Group Finder, including
  windows managed by NoAutoClose or EllesmereUI. When BlizzMove is enabled,
  let it handle movement.
- Keep Group Finder's position during the current UI session and panel changes.
  Reloading returns it to the default position without restoring an old saved
  location.
- The paired companion shows approximate past-season character, main and Warband
  ratings from the installed RaiderIO database. The RIO column adds the highest
  available historical score as `S1 4024`, unless it is below the character's
  current rating. Missing data stays hidden; history does not change Fit or
  sorting.
- Keep the companion table compact and show the history sources in player
  details and tooltips. Preserve ratings during roster refreshes.
- Find WoW's Screenshots folder again after moving the game to another drive.
- Thanks to @yoyo-boop862 for the historical Raider.IO idea in Companion #22.

## 0.11.1 - 16-Sep-2026 - Raid Fit and overlay controls

Paired release with ApplicantScout Companion `0.19.1`.

- First public release of the raid Fit and overlay improvements listed below.
  Version 0.11.0 was not published.

## 0.11.0 - 16-Sep-2026 - Raid Fit and overlay controls

Paired release with ApplicantScout Companion `0.19.0`.

- Show raid Fit in Party without a Group Finder listing. Use the current raid's
  difficulty inside an instance and the selected raid difficulty outside it.
- Colour Fit estimates with the same thresholds as WCL results. Changing a
  target key updates Fit; historical WCL percentiles remain unchanged.
- Sort by any table column, including specialization, item level, Fit and
  parses. Keep grouped applications together and missing results at the bottom.
- Keep the selected Applicants or Party tab when group data refreshes.
- Detect when Windows blocks Companion's background WoW watcher and offer a
  repair button. The watcher opens Companion when WoW starts.
- Fit the Warcraft Logs setup example inside its window, keeping Copy buttons
  visible without horizontal scrolling.
- Remove the square corners around the companion's floating launcher.
- Keep release notes focused on changes without repeating download filenames.

## 0.10.6 - 16-Sep-2026 - Companion layout and source updates

Paired release with ApplicantScout Companion `0.18.3`.

- The paired companion preserves the overlay width when a queued screen-size
  update runs.
- The Windows companion package includes a verified QR decoder library build
  and complete source and license records for its native dependencies.
- Clarify addon setup and contributor instructions. The addon's screenshot
  transport and gameplay behavior are unchanged.

## 0.10.5 - 11-Sep-2026 - Connected optional usage statistics

Paired release with ApplicantScout Companion `0.18.2`.

- The paired companion connects optional usage statistics to its reporting
  service, recording daily setup and overlay-use milestones for participants.
- Existing sharing choices are preserved. Turn sharing off in Companion Settings
  at any time; names, screenshots and credentials are excluded from reports.
- Update privacy details for Cloudflare hosting, active retention and recovery
  history. The addon's screenshot transport and gameplay behavior are unchanged.

## 0.10.4 - 10-Sep-2026 - Simpler companion setup

Paired release with ApplicantScout Companion `0.18.1`.

- The paired companion has more compact Settings and clearer setup controls.
- Enable all scouting metrics and WoW start/stop synchronization when no choice
  is saved, while preserving existing preferences.
- Preserve the previous configuration if first-time setup cannot be saved.
- Optional usage sharing starts checked when no choice is saved; reporting
  remains inactive because this build has no configured collection service.
- Center dungeon parse values in the companion detail card.
- Keep the full changelog history in release notes and marketplace updates.

## 0.10.2 - 09-Sep-2026 - Compact scouting and reliable updates

Paired release with ApplicantScout Companion `0.17.1`.

- The paired companion uses compact numeric results, neutral Fit estimates,
  listing-specific parse sorting and an adaptive, scrollable detail card.
- Raid results match the applying specialization, and displayed percentiles
  stay consistent with their WCL colours.
- Refresh overlay screenshots and descriptions for the compact layout.

## 0.10.0 - 08-Sep-2026 - Clearer scouting and setup

Paired release with ApplicantScout Companion `0.16.0`.

### Improved

- The paired companion keeps raid and Mythic+ parses colored in every context
  and shows target Fit separately from raw WCL results.
- Clear difficulty names and visible metric legends explain best/median
  results, boss kills, item-level comparisons and limited dungeon samples.

- Explain the required Windows companion on first use, with a selectable
  download link. Reopen the guide with `/apscout setup`.
- Keep the guide out of combat, active keys, encounters and loading screens.
- Clarify setup and downloads in the paired addon and companion documentation.

### Fixed

- Restore screenshot settings reliably when the client delays or rejects a
  restoration attempt.

## 0.9.16 - 08-Sep-2026 - Reliable applicant snapshots

Paired release with ApplicantScout Companion `0.15.2`.

### Fixed

- Preserve applicant data while Group Finder temporarily withholds application
  status, then resume normal updates when it becomes readable.
- Prevent invalid item levels and specialization IDs from wrapping into large
  values in applicant snapshots.
- The paired companion safely handles malformed cached data and failed file
  writes, and shows the raid evidence actually used by its Fit calculation.

## 0.9.15 - 05-Sep-2026 - Clearer key scouting

### Improved

- Paired with ApplicantScout Companion `0.15.1`, with more accurate Mythic+
  evidence scoring and clearer applicant details while keeping familiar colors.
- Party item level now uses fresh readable equipment data, retaining the last
  known value when inspection data is temporarily unavailable.

### Fixed

- Resume scouting after a world transition when the active-key status is
  temporarily unavailable, without enabling background work during a key.
- Recognize standard LibStub libraries so an external LibKeystone provider is
  used correctly, including when it loads later.
- A same-name player from another realm can no longer replace or clear the
  group leader's key information.

### Notes

- The paired companion also improves first-run setup and preserves applicant
  state correctly through rapid listing or character changes.
- Narrow applicant cards keep detail actions readable, and app-control
  acknowledgments are handled reliably during Settings and update handoff.
- APS1 payload compatibility and combat/Mythic+ background-work suppression
  are unchanged.

## 0.9.13 - 02-Sep-2026 - Companion security update

### Improved

- Paired with ApplicantScout Companion `0.14.7`, which updates its bundled
  image-processing library with security fixes and refreshes the Qt runtime.

### Notes

- The addon gameplay logic, Mythic+ background-work suppression, and APS1
  payload compatibility are unchanged.

## 0.9.12 - 02-Sep-2026 - Quieter Mythic+ runs

### Improved

- Active Mythic+ runs now stop the background scanner and optional roster,
  inspect, keystone, and greeting work. Tracking resumes from fresh party state
  when the run ends.
- QR encoding is spread across frames, and error-correction calculations do
  less redundant work while preserving the encoded result.

### Fixed

- Loading transitions retain gameplay suppression when the game temporarily
  cannot report combat, encounter, or challenge state.
- A delayed challenge-state update after completion or reset receives bounded
  recovery checks, without restarting background polling inside the key.
- Disabling tracking or enabling it during a key no longer starts Auto Hi
  roster sampling or its retry timers.

### Notes

- Paired with ApplicantScout Companion `0.14.6`.
- APS1 payload compatibility is unchanged. These changes reduce addon work;
  they do not establish the cause of every in-game freeze.

## 0.9.11 - 30-Aug-2026 - Reliable companion recovery

This paired patch makes companion-side screenshot discovery recover cleanly
from transient startup and background-worker failures.

### Notes

- Companion-side watcher and startup recovery work now keeps an existing QR
  screenshot retryable after a transient backlog-scan failure, without requiring
  a companion restart.
- Failed companion background-worker launches restore the affected Settings
  actions immediately, and lifecycle watching retries on its next bounded tick.
- Screenshot-folder startup work is bounded, and retired watcher work cannot
  replace a newer applicant snapshot.
- This addon release is paired with ApplicantScout Companion `0.14.5`.
- The addon QR runtime and APS1 wire format are unchanged.

## 0.9.10 - 28-Aug-2026 - Reliable QR recovery

This paired addon and companion patch keeps applicant snapshots moving through
ordinary Blizzard UI overlap and prevents unusable loading-screen captures.

### Fixed

- Keeping a vendor, map, character, or other tracked interaction panel open no
  longer blocks applicant screenshots indefinitely. Such panels now get only a
  short visual grace; combat, active Mythic+ runs, and raid boss encounters
  remain hard QR transport stops.
- Loading screens now hard-pause QR work and invalidate any in-flight capture,
  preventing a loading-screen JPG from being mistaken for a delivered snapshot.
- Closing a long-lived interaction panel schedules one bounded resend of the
  latest snapshot in case same-strata Blizzard UI obscured the earlier QR.
- Temporary unreadable or secret Group Finder state preserves the active
  listing until Blizzard returns an authoritative result, preventing false
  delists and missing applicants that previously recovered only after `/reload`.
- Combat, Mythic+ run, and raid-encounter start events suppress QR work
  immediately even when Blizzard's current-state API briefly lags behind the
  event; transport resumes only after an authoritative matching end.
- Partial listing identities and failed protected activity lookups remain
  unknown instead of creating a false listing generation or aborting the poll.
- Late screenshot completion events can no longer acknowledge a newer QR job;
  timed-out physical captures fail closed until their terminal event arrives.
- QR watchdog timing now starts from the real screenshot request, so a slow QR
  build cannot make a fresh capture look stalled.
- QR build, paint, and pre-capture watchdog failures use a separate bounded
  terminal-clear retry budget and no longer consume physical screenshot attempts.
- Listing recreation, interaction-panel overflow, gameplay suppression, and
  terminal-clear retries retain the correct capture permission and generation.

### Notes

- This addon release is paired with ApplicantScout Companion `0.14.4`, which
  retries transient screenshot decoder failures for the exact file generation.
- APS1 payload compatibility is unchanged.

## 0.9.7 - 27-Aug-2026 - Gameplay-safe QR transport

This paired addon and companion patch keeps applicant snapshots current while
removing avoidable QR work during active gameplay.

### Fixed

- Recreating or relisting a group inside the same party now retires the old
  listing snapshot and publishes the new state without requiring `/reload`.
- QR transport pauses completely during combat, active Mythic+ runs, and raid
  boss encounters, then rebuilds the latest snapshot when gameplay ends.
- Current combat, challenge, and encounter APIs recover suppression state when
  an end event is missed or the addon reloads during an active run.
- Disabling ApplicantScout now stops idle QR interaction and LFG polling after
  any required final clear has settled.

### Improved

- The bounded redundant snapshot reuses an identical rendered QR instead of
  encoding and repainting the same payload twice.

### Notes

- This addon release is paired with ApplicantScout Companion `0.14.1`.
- APS1 payload compatibility is unchanged.

## 0.9.6 - 21-Aug-2026 - Stable applicant review

This paired addon and companion release improves rapid applicant review and
keeps the QR frame's saved position stable across reloads.

### Fixed

- Logout no longer rewrites the QR frame position from mixed-scale screen
  coordinates; positions are persisted only after an explicit Alt-drag stop.
- The paired companion keeps its applicant panel stable while moving between
  compact contiguous rows, without retaining excess blank height afterward.

### Improved

- Refreshed the public overlay examples with the denser WoW-native window skin,
  clearer interaction states, and contrast-aware class labels.

### Notes

- This addon release is paired with ApplicantScout Companion `0.14.0`.
- APS1 payload compatibility is unchanged.

## 0.9.5 - 21-Aug-2026 - Midnight Season 2 data

This paired release updates ApplicantScout's desktop evidence and public
examples for the current Midnight Season 2 dungeon and raid pool.

### Updated

- Refreshed the public Mythic+ and raid overlay examples for the new season.
- Updated the paired companion's Warcraft Logs, RaiderIO, localized listing,
  and party-keystone mappings for all current dungeons and raids.

### Notes

- This addon release is paired with ApplicantScout Companion `0.13.5`.
- The addon Lua runtime and APS1 payload compatibility are unchanged.

## 0.9.4 - 12-Aug-2026 - Retail 12.1 compatibility

This paired metadata release supports Retail Midnight 12.1.0 only.

### Notes

- This addon release is paired with ApplicantScout Companion `0.13.4`.
- APS1 payload compatibility is unchanged.

## 0.9.3 - 03-Aug-2026 - Companion 0.13.3 lifecycle reliability

This paired addon + companion patch keeps roster, keystone, QR capture, and
Auto Hi state bound to the current session when client APIs or asynchronous
callbacks temporarily arrive late or unreadable.

### Fixed

- Secret or stale roster identities are rejected before inspect results can be
  applied, preventing an old `INSPECT_READY` callback from updating the wrong
  Party member.
- The local group leader's readable keystone is reported directly, and a late
  external LibKeystone provider can take ownership from the built-in shim
  without duplicate callbacks or queued replies.
- Screenshot completion is serialized across capture sessions so an older
  callback cannot release or overwrite the active QR generation.
- Disabling capture cancels idle manual QR work while preserving screenshots
  already requested from the client, and terminal-clear captures keep their
  visibility lease until completion.
- Completed Auto Hi retries now clear their full state, and QR position is
  saved defensively at logout without losing the default-position sentinel.

### Improved

- QR, Auto Hi, roster, and provider cleanup now use one owner-aware reset path,
  with expanded regressions for overlapping capture and session races.

### Notes

- This addon release is paired with ApplicantScout Companion `0.13.3`.
- APS1 payload compatibility is unchanged.

## 0.9.1 - 28-Jul-2026 - Companion 0.13.1 transport recovery

This paired addon + companion patch keeps screenshot transport moving after
transient asynchronous failures instead of requiring `/reload` to restart the
capture pipeline.

### Fixed

- Stalled QR encode, paint, and screenshot jobs now release their exact
  generation safely and rearm pending transport work without allowing an older
  callback to overwrite the active capture.
- Screenshot visibility leases and transport recovery remain owned by the
  active session, preventing delayed callbacks from leaving capture hidden or
  permanently busy.
- Group Finder entry hooks queue key capture and default-playstyle work through
  one deferred path, keeping protected Blizzard callbacks lightweight while
  avoiding duplicate hook state.

### Improved

- Transport fixtures now provide their hashing oracle outside production Lua,
  and shared release metadata helpers keep GitHub, CurseForge, and Wago Retail
  patch validation aligned.

### Notes

- This addon release is paired with ApplicantScout Companion `0.13.1`.
- APS1 payload compatibility is unchanged.

## 0.9.0 - 25-Jul-2026 - Companion 0.13.0 state-bound reliability

This paired addon + companion release keeps temporary unknown WoW state from
being mistaken for authoritative changes, rejects ambiguous listing text, and
strengthens capture cleanup and marketplace verification.

### Fixed

- Group Finder titles containing numbers are no longer treated as keystone
  levels unless the short key field begins with an explicit plus marker.
- Temporary unknown or secret party-leader identity keeps the last clean owned
  key context within its normal lifetime and retries after combat, instead of
  clearing valid context or accepting data for the wrong leader.
- Party inspect batches blocked by an unreadable unit identity are rearmed when
  clean evidence becomes available, preventing a member from remaining parked
  indefinitely after a transient combat restriction.
- Saved boolean settings are normalized when the addon's SavedVariables become
  available, before setup and transport paths can consume malformed values.
- Screenshot format and quality CVars are restored during logout, including
  interrupted or superseded capture callbacks.

### Improved

- QR capture regressions now cover stale restart callbacks so an older capture
  generation cannot release or overwrite the active generation's state.
- Release automation verifies that the exact tagged archive becomes the first
  processed stable Wago release with the tagged Retail patch metadata and
  matching packaged file contents.

### Notes

- This addon release is paired with ApplicantScout Companion `0.13.0`.
- APS1 payload compatibility is unchanged.

## 0.8.1 - 23-Jul-2026 - Companion 0.12.1 partial-state reliability

This paired addon + companion release distinguishes incomplete applicant reads
from authoritative removals, keeps Party inspection and key-provider work
bounded, and hardens the exact-tag publication contract.

### Fixed

- Incomplete applicant or group-roster reads now preserve the companion's last
  complete state instead of publishing missing members as removals.
- Permanently unavailable party inspect data now uses bounded backoff and parks
  until new roster or inspect evidence arrives, avoiding continuous roster and
  RaiderIO rebuilds while applicant polling continues.
- Late or unowned inspect callbacks are ignored after disable, roster changes,
  or ownership release instead of reviving stale Party work.
- LibKeystone responses are accepted only from the provider selected for the
  current request, preventing a shim callback from replacing authoritative key
  context.
- Auto Hi selects instance chat for instance groups and home-party chat
  otherwise, and enforces one UTF-8 byte limit in both settings and transport.
- Playstyle tooltips preserve Blizzard's existing hover handlers instead of
  replacing native dropdown behavior.

### Improved

- Roster-load retries are separately bounded and rearmed only by new roster or
  inspect evidence, while applicant polling and owned inspect budgets continue.
- Companion `0.12.1` cancels active screenshot-path helpers before Qt child
  teardown, preventing late validation callbacks during Settings destruction.
- Release and recovery workflows serialize through the same non-cancelling
  queue, publish only the exact versioned changelog section, and derive required
  CurseForge game versions from the tagged TOC metadata.
- Lua 5.1 top-level local pressure is reduced by scoping settings and single-use
  constants to their owning functions.

### Notes

- Ordinary snapshots remain APS1 v9. Applicant-partial authority uses logical
  v11, while v10 remains the bounded overflow fragment envelope.
- This addon release is paired with ApplicantScout Companion `0.12.1`.

## 0.7.1 - 20-Jul-2026 - Companion 0.11.1 QR capture recovery

This paired addon + companion patch restores automatic applicant and Party
updates when fractional UI scaling or a missed interaction-close event would
otherwise leave the companion on stale data until `/reload`.

### Fixed

- QR modules are aligned to physical screen pixels and use the standard
  four-module quiet zone, keeping dense JPG captures decodable across common
  resolutions and UI scales.
- World transitions clear stale merchant, bank, trade, auction, taxi, and quest
  suppression state so a missing close event cannot block every later capture.
- Companion `0.11.1` recovers older fractionally scaled top-left QR captures
  while preserving screenshots that do not validate as ApplicantScout data.

### Improved

- Companion QR recovery checks the bounded top-left transport candidate before
  a full-screen scan and avoids repeatedly rescanning unchanged manual images.

### Notes

- This addon release is paired with ApplicantScout Companion `0.11.1`.
- APS1 payload compatibility is unchanged; normal and terminal snapshots remain
  v9, with v10 used only for bounded overflow fragments.

## 0.7.0 - 20-Jul-2026 - Companion 0.11.0 overflow transport

This paired addon + companion release keeps normal and terminal snapshots on
APS1 v9 while adding bounded APS1 v10 fragments for unusually large applicant
or raid snapshots.

### Added

- Applicant backlogs that exceed both the QR capacity and texture-render budget
  now use a bounded, repeated fragment sequence for one complete snapshot; the
  companion applies it only after every fragment has arrived and validated.

### Fixed

- Complete snapshot serialization now fails closed at the APS1 length boundary
  instead of wrapping the wire length, and overflow screenshots are paced so
  consecutive parts cannot reuse one second-scale screenshot generation.
- QR captures are deferred while Group Finder interactions can obscure the
  frame, preserving the newest pending snapshot for the next safe capture.
- Auto Hi now waits for a complete Party baseline and rejects stale identity
  samples, so newly joined players are not greeted from incomplete roster data.
- ApplicantScout settings now wait for Blizzard's Group Finder visibility gate
  and open with its frame as the parent, avoiding detached or duplicate-looking
  settings state during delayed UI loading.

### Improved

- GitHub releases now publish an immutable `release.json` that binds the exact
  packaged addon ZIP by name, size, and SHA-256.
- Marketplace publication validates the exact paired companion tag, commit,
  immutable manifest, and assets before CurseForge or Wago upload can proceed.

### Notes

- This addon release is paired with ApplicantScout Companion `0.11.0`.
- Keep both pieces updated together; older companions cannot reassemble APS1
  v10 overflow fragments.

## 0.6.1 - 18-Jul-2026 - Companion 0.10.1 transport and usability update

This paired addon + companion release keeps APS1 v9 unchanged while making QR
capture recover automatically and keeping the everyday Group Finder settings
focused on applicant scouting, playstyle, and Auto Hi.

### Fixed

- Companion `0.10.1` routes packaged, developer, and WoW-watcher launches through
  one atomic single-instance endpoint so they cannot open duplicate overlays.
- A scan tick can no longer replace a completed QR while its screenshot is
  waiting for the framebuffer settle window, fixing the reload-only recovery
  seen even with five applicants and a two-player group.
- QR texture cleanup now yields across frames and retains enough state to hide
  stale modules after an interrupted callback.
- A bounded watchdog cancels and retries QR build, paint, or capture work that
  remains stuck instead of leaving transport frozen until `/reload`.
- Repeated settings requests before Blizzard's Group Finder frame is available
  now reuse one load watcher instead of accumulating dormant frames.
- Applicant and Party reads now reject malformed, non-finite, or unavailable
  unit data without poisoning the current snapshot.
- Roster inspect retries and leader-key refreshes are bounded and discard stale
  group context after roster changes.
- Changed Party snapshots with no applicants receive one bounded redundant
  capture, so one malformed screenshot cannot lose the update while stable state
  remains free of periodic heartbeats.
- A failed `Screenshot()` call keeps the same snapshot retryable instead of
  recording a false delivery, and terminal-clear retries are serialized and
  bounded.
- `/apscout qrvisible` now survives `/reload`; disabling the addon clears the
  override so a stopped transport cannot restore an always-visible QR.

### Improved

- `/apscout status` now reports the active QR phase, job age, watchdog recovery
  count, dirty-during-job state, and visible texture high-water mark.
- Screenshot format and quality are now leased only around each QR capture and
  restored afterwards instead of remaining changed whenever the addon is on.
- Stable roster serialization now resolves each unit identity once and reuses
  the payload's player realm for bare applicant names instead of repeating Unit
  API reads on every row.
- Applicant and roster payloads now sanitize and serialize stable data once, and
  QR construction uses compact buffers to reduce Lua allocation and repeated
  work without changing APS1 payload bytes.
- Companion `0.10.1` shows `addon update` when the decoded WoW addon version is
  older than the paired release.
- Companion `0.10.1` adds keyboard navigation, clearer grouped-applicant and M+
  evidence, and more explicit screenshot/WCL health states.
- Companion `0.10.1` uses the full current Chimaerus, the Undreamt God and
  Belo'ren, Child of Al'ar encounter names in Warcraft Logs evidence.

### Changed

- Removed the troubleshooting button strip from everyday settings; diagnostic
  slash commands remain available when support information is needed.

### Notes

- This addon release is paired with ApplicantScout Companion `0.10.1`.
- No QR wire-format change; wire payloads remain compact APS1 v9.

## 0.5.2 - 15-Jul-2026 - Companion 0.9.2 large-raid transport recovery

This paired addon + companion patch keeps APS1 v9 unchanged while making dense
raid-and-applicant screenshots reliable and making partial Party state explicit.

### Fixed

- Large QR encoding, row analysis, and texture painting now yield across frames,
  preventing WoW's script watchdog from aborting dense applicant snapshots.
- Full snapshots with a 19-player raid and an active applicant now fit the
  script-safe texture budget instead of leaving the companion on an older Party
  roster or applicant list.
- Dense full snapshots prefer the reliable roster-omitted hex fallback before
  raw byte mode, avoiding the corrupt raw APS1 decodes observed in live JPG
  screenshots.
- Repeated QR-build failures no longer flood chat every scan tick.

### Changed

- Companion `0.9.2` marks a roster-omitted snapshot as `Party (count?)` and
  `shot partial`, so the last known Party count is not presented as fresh data.
- Companion `0.9.2` keeps Sporefall progress on Rotmire instead of shifting it
  onto Imperator Averzian when local RaiderIO stores multiple current raids.

### Notes

- This addon release is paired with ApplicantScout Companion `0.9.2`.
- No QR wire-format change; wire payloads remain compact APS1 v9.

## 0.5.1 - 08-Jul-2026 - Companion 0.9.1 token control and quieter QR transport

This paired addon + companion patch keeps APS1 v9 wire payloads unchanged while
reducing unnecessary QR flashes and making companion Warcraft Logs token use
more user-controlled.

### Changed

- Removed stable 15-second QR heartbeat resends. The addon still polls state
  and emits QR snapshots for real listing, applicant, roster, inspect, manual
  sync, retry, and terminal-clear changes, but no longer shows QR just because
  a stable session timer elapsed.
- Companion `0.9.1` now loads raid boss-by-boss Warcraft Logs details only from
  the row action instead of automatically spending tokens during hover, tab
  changes, stale responses, or retry timers.
- Companion `0.9.1` no longer blocks all WCL fetches from the local near-quota
  soft guard. Real Warcraft Logs rate-limit responses still pause fetches
  normally.

### Fixed

- Companion `0.9.1` counts manual raid boss-detail fetches in the footer while
  quota data is pending.
- Companion `0.9.1` clarifies role-filter copy around the default unfiltered
  state.

### Notes

- This addon release is paired with ApplicantScout Companion `0.9.1`.
- No QR wire-format change; wire payloads remain compact APS1 v9.

## 0.5.0 - 03-Jul-2026 - Companion 0.9.0 APS1 v9 release train

This paired addon + companion release advances QR transport to compact APS1 v9
for large applicant bursts and ships ApplicantScout Companion `0.9.0` with
Rotmire raid-detail support for Sporefall.

### Added

- Added an APS1 v9 roster-omitted fallback for very large applicant snapshots.
  When the full applicant + Party payload is too dense to render safely, the
  addon can still send the applicant update while telling the companion to keep
  its current Party roster instead of clearing it.
- Included leader-keystone context in the quiet full-Party dedupe signature so
  heartbeat resends refresh when the host key changes.

### Fixed

- Heartbeat full-Party snapshots no longer get suppressed by the previous quiet
  full-party dedupe marker after the normal snapshot hash is reset.
- Large applicant bursts are less likely to leave the companion overlay showing
  stale applicants when WoW hits the QR texture/render budget.

### Notes

- This addon release is paired with ApplicantScout Companion `0.9.0`.
- Wire payloads advance to compact APS1 v9. Keep the addon and companion paired
  for roster-omitted applicant snapshots.

## 0.4.11 - 30-Jun-2026 - Retail 12.1.0 compatibility metadata

This addon-only patch adds Retail 12.1.0 compatibility metadata while keeping
the in-game runtime and QR wire payload unchanged.

### Changed

- Retail metadata now targets both Midnight 12.0.7 and 12.1.0 clients through
  Interface `120007, 120100`.
- Public compatibility copy now lists both supported Retail Midnight Interface
  values.

### Notes

- This addon release is paired with ApplicantScout Companion `0.8.6`.
- No companion update is required if you are already on Companion `0.8.6`.
- No Lua runtime or wire-format change; wire payloads remain compact v8.

## 0.4.10 - 19-Jun-2026 - Companion 0.8.6 applicant-token hotfix

This addon-only patch restores applicant rows on Retail 12.0.7 when Blizzard
returns secret or opaque applicant tokens from Group Finder.

### Fixed

- Applicant rows no longer disappear from the companion overlay when
  `C_LFGList.GetApplicants()` returns non-numeric applicant tokens. The addon
  now reads the clean applicant ID from `GetApplicantInfo()` for its own QR
  identity while passing the original token back to Blizzard member-info APIs.
- `/apscout status` and `/apscout taintcheck` now use the same clean applicant
  ID path as the QR transport, so support output reflects applicants that the
  companion can receive.

### Improved

- Added transport contract coverage for secret applicant tokens so future
  addon changes cannot silently drop visible Group Finder applicants.
- Public compatibility copy now lists the current Retail Midnight Interface
  `120007` metadata without the retired `120005` client.

### Notes

- This addon release is paired with ApplicantScout Companion `0.8.6`.
- No companion update is required if you are already on Companion `0.8.6`.
- No wire-format change; wire payloads remain compact v8.

## 0.4.9 - 17-Jun-2026 - Companion 0.8.5 transport reliability patch

This addon-only patch keeps the compact v8 QR wire format unchanged while
making large applicant QR screenshots more reliable on Retail 12.0.7.

### Fixed

- Large applicant QR payloads now try the hex/lower-error-correction path before
  raw byte mode, reducing corrupt APS1 decodes and trailing-byte failures seen
  in live WoW screenshots while keeping raw mode as a fallback.
- QR captures now wait the render-settle window after every successful repaint,
  even when the QR frame was already visible, so screenshots are less likely to
  catch a mixed old/new texture frame.
- Applicant snapshots now get one short redundant resend before the normal
  heartbeat, making a single malformed screenshot less likely to leave the
  companion overlay stale during active applicant review.

### Improved

- `/apscout status` now includes applicant-snapshot resend diagnostics, making
  QR transport issues easier to confirm from in-game output.
- Retail metadata now targets the current 12.0.7 client.

### Notes

- This addon release is paired with ApplicantScout Companion `0.8.5`.
- No companion update is required; wire payloads remain compact v8.

## 0.4.8 - 12-Jun-2026 - Companion 0.8.5 hardening release train

This paired addon + companion patch keeps the compact v8 QR wire format
unchanged while hardening Midnight unit API boundaries, lockdown transport
recovery, public release checks, and the companion's live snapshot, WCL,
RaiderIO, and lifecycle caches.

### Improved

- Refreshed public overlay screenshots for the current raid, M+, and Party
  views.
- Companion `0.8.5` restores the latest decoded live snapshot after companion
  restart, making the overlay recover useful applicant or Party context while it
  waits for the next in-game QR snapshot.
- Companion `0.8.5` improves raid boss detail caching, WCL quota/status
  handling, malformed OAuth response handling, and unknown-spec WCL behavior.
- Companion `0.8.5` hardens local RaiderIO profile reads, WoW lifecycle watcher
  cleanup, dependency-license collection, optional installer signing, seasonal
  challenge-map validation, and paired release asset checks.

### Fixed

- Guarded roster, inspect, leader, Auto Hi, and owned-keystone decision paths
  against secret-tagged Midnight unit API values instead of branching on raw
  `Unit*`/`CanInspect` results.
- Kept active listing and heartbeat transport paths alive during temporary LFG
  read or chat-messaging lockdown when an ApplicantScout session is still
  active, reducing stale overlay windows after protected Blizzard state gates.
- Tightened paired release checks so stale or mismatched companion/addon assets
  cannot satisfy the release train by accident.

### Notes

- This addon release is paired with ApplicantScout Companion `0.8.5`.
- No wire-format change; wire payloads remain compact v8 for temporary
  LFG-lockdown handling.

## 0.4.7 - 02-Jun-2026 - Companion 0.8.4 performance release train

This paired addon + companion release keeps the compact v8 QR wire format
unchanged while making the in-game QR screenshot transport and Windows overlay
more responsive during applicant bursts, overlay interaction, Settings changes,
startup, screenshot-path changes, RaiderIO preload, and WCL cache writes.

### Changed

- QR rendering now paints large QR codes in script-safe chunks across frames
  instead of creating/showing every QR texture in one synchronous burst. This
  is the main in-game fix for visible microfreezes when a large applicant group
  or roster update needs a new screenshot.
- Medium and large payloads now try the smaller raw/lower-error-correction QR
  path earlier, reducing QR size and texture work before the addon falls back to
  denser encodes.
- Screenshot throttling and active-paint checks now happen before extra LFG
  reads and payload work when possible, so repeated applicant churn does less
  redundant work while a previous QR is still painting.

### Improved

- Reused addon-side RaiderIO M+ summaries for the same character/activity/key
  within a transport cycle, so large applicant groups spend less time repeating
  RaiderIO profile parsing.
- Sanitized RaiderIO lookup names before optional RaiderIO addon calls, keeping
  the hot path away from secret-tagged or placeholder applicant strings.
- Companion `0.8.4` reduces overlay open/collapse and Alt-Tab hitches by
  debouncing foreground polling, preserving interaction grace while the cursor
  is over the overlay, repainting only changed hover/pinned rows, and skipping
  unchanged table-row rewrites when row order is stable.
- Companion `0.8.4` reuses package-fit results during sorting/rendering instead
  of recomputing grouped-applicant package scores for the same snapshot.
- Companion `0.8.4` moves QR decoder import, startup shortcut changes,
  screenshot watcher cleanup, RaiderIO fingerprint/decode/realm hydration, and
  WCL character-cache JSON/disk work off the Qt UI path where those operations
  could pause overlay clicks, tab changes, or startup for seconds.
- Companion `0.8.4` debounces Screenshots path health checks in Settings and
  reuses the current warning state during autosave, avoiding slow path probes
  while the user is typing or saving.
- Companion `0.8.4` caches Windows private ACL setup for local config/cache
  writes, reducing repeated `icacls` overhead during settings and cache writes.

### Fixed

- Preserved dirty snapshots that arrive while a QR is painting or waiting for
  the screenshot settle delay, so fresh applicant/roster changes are not lost
  behind an older capture.
- Guarded screenshots by the completed QR paint generation, so stale delayed
  captures cannot fire after a newer QR paint job has replaced the visible QR.
- Cancelled stale QR paint jobs when sessions end and kept terminal-clear shots
  tied to the session that created them, so an old clear cannot race a newer
  listing.
- Kept roster preflight and incomplete-roster retry state alive when newer data
  arrives during QR paint/settle; the next snapshot is queued instead of
  treating the older capture as final.
- Committed quiet full-party suppression, emitted applicant counts, screenshot
  throttle time, and roster-composition clears only after a successful QR paint
  and scheduled capture, reducing stale-state edge cases after failed or
  cancelled paints.
- Companion `0.8.4` keeps stale screenshot watchers from decoding/deleting new
  marker screenshots after path changes by marking old watchers stopped before
  asynchronous cleanup finishes.
- Companion `0.8.4` reports lazy pyzbar/zbar load failures as decode health
  failures and preserves screenshots in that failure state instead of silently
  treating them as unrelated no-QR images.
- Companion `0.8.4` distinguishes rapid reused WoW screenshot filenames by
  precise stat metadata, preventing same-second screenshot bursts from being
  dropped by event dedupe.
- Companion `0.8.4` fixes WCL character-cache write races, stale snapshot
  overwrites, and same-target/cache-hit completion edge cases that could leave
  rows waiting or lose newer cache updates during slow disk writes.
- Companion `0.8.4` avoids duplicate current-session WoW lifecycle watcher
  launches and reports startup-shortcut update failures back in Settings without
  blocking the saved runtime setting.
- Release-prep contract tests now derive the current addon and paired companion
  versions from release metadata, so future version bumps verify the prepared
  release instead of a stale previous tag.

### Notes

- This addon release is paired with ApplicantScout Companion `0.8.4`.
- No wire-format change; wire payloads remain compact v8 for temporary
  LFG-lockdown handling.

## 0.4.5 - 30-May-2026 - Companion 0.8.2 self-update release train

This paired addon + companion release keeps the addon QR runtime and compact v8
wire format unchanged while shipping ApplicantScout Companion `0.8.2` to
restore checksum-gated one-click self updates for unsigned Windows installer
releases.

### Improved

- Companion `0.8.2` restores in-app update launch after `.sha256` verification
  for current unsigned builds, while keeping checksum copy clear that integrity
  is not publisher identity.
- Refreshed paired release metadata so addon users see the companion updater
  fix in the public release train without changing addon Lua behavior.

### Notes

- This addon release is paired with ApplicantScout Companion `0.8.2`.
- No user-facing addon runtime or wire-format changes; wire payloads remain
  compact v8 for temporary LFG-lockdown handling.

## 0.4.4 - 30-May-2026 - Companion 0.8.1 WCL retry release train

This paired addon + companion release keeps the addon QR runtime and compact v8
wire format unchanged while shipping ApplicantScout Companion `0.8.1` for
Warcraft Logs retry handling, release-check hardening, and refreshed public
visual media.

### Improved

- Refreshed README overlay screenshots with anonymized local media and balanced
  the public image layout for the current raid and Mythic+ overlay views.
- Added release-copy and default M+ playstyle regression coverage so current
  defaults, public install links, and release metadata stay guarded before
  packaging.
- Companion `0.8.1` adds scoped WCL retry handling for transient OAuth,
  malformed, and GraphQL failures, refreshes anonymized public overlay media,
  and tightens release-prep checks.

### Notes

- This addon release is paired with ApplicantScout Companion `0.8.1`.
- No user-facing addon runtime or wire-format changes; wire payloads remain
  compact v8 for temporary LFG-lockdown handling.

## 0.4.3 - 28-May-2026 - Companion 0.8.0 APS1 v8 release train

This paired addon + companion release advances QR transport to compact v8 for
temporary LFG-read lockdown snapshots and ships ApplicantScout Companion
`0.8.0` for matching decode support, screenshot cleanup, local reliability,
settings, updater, and Warcraft Logs resilience.

### Changed

- Advanced APS1 QR transport to v8 flags so temporary LFG-read lockdown
  snapshots preserve the active listing/applicants while explicit terminal
  clears still clear companion state.

### Fixed

- Fixed stale terminal-clear captures so older reset screenshots cannot clear a
  newer active listing in the companion.
- Fixed roster snapshots skipping placeholder unit identities and normalized
  saved boolean settings before they reach runtime toggles.
- Fixed addon check and release workflows to request the companion's explicit
  smoke visual-fixture mode, so intentional overlay UI baseline drift does not
  block addon-side transport and packaging checks.
- Fixed addon release preflight to require the paired companion GitHub Release
  and installer/portable assets before marketplace packaging starts.
- Fixed the Auto Hi new-party checkbox so the settings panel reflects the saved
  setting immediately when first attached.
- Fixed Auto Hi greetings retrying through temporary chat messaging lockdown
  instead of silently dropping scheduled group or new-party messages.
- Fixed leader-keystone LibKeystone request/response sends so transient chat
  lockdown or send failures get bounded clean-timer retries before calibration
  is treated as failed.
- Fixed `/apscout status` and `/apscout taintcheck` support commands so raw LFG
  reads are skipped during chat messaging lockdown while safe diagnostics still
  print.

### Improved

- Refreshed README and marketplace-facing visual/support copy, including
  updated overlay screenshots, current slash-command help, privacy guidance,
  and residual QR screenshot cleanup expectations.
- Companion `0.8.0` adds a marker-safe screenshot cleanup command, keeps
  temporary partial snapshots from wiping active rows, improves raid evidence
  coloring, hardens local RaiderIO/config/cache boundaries, stabilizes overlay
  restore and settings flows, and strengthens paired release gates.

### Notes

- This addon release is paired with ApplicantScout Companion `0.8.0`.
- Wire payloads advance to compact v8 for temporary LFG-lockdown handling. Keep
  the addon and companion on their matching current releases.

## 0.4.2 - 26-May-2026 - Companion 0.7.1 reliability release train

This paired addon + companion release keeps the QR transport on compact v7 while
shipping ApplicantScout Companion `0.7.1` for startup, updater, screenshot
watcher, WCL retry, and release-gate reliability polish.

### Fixed

- Fixed roster QR screenshot transport continuing during chat messaging
  lockdown, so Party/roster snapshots keep reaching the companion when Blizzard
  gates chat sends.
- Fixed addon release CI waiting for the paired companion tag before checking
  paired metadata, reducing release-train race failures.

### Improved

- Companion `0.7.1` reduces startup/applicant-burst stutter, coalesces duplicate
  Warcraft Logs work, recovers more cleanly from invalid local RaiderIO cache
  files, hardens private Windows config/cache file ACLs, and improves updater
  handoff recovery.
- Refreshed the addon title, summary, README, and marketplace-facing copy to
  position ApplicantScout as an LFG applicant overlay for Mythic+ and raid
  listings.

### Notes

- This addon release is paired with ApplicantScout Companion `0.7.1`.
- Wire payloads remain compact v7; keep the addon and companion on their
  matching current releases.

## 0.4.1 - 24-May-2026 - Companion 0.7.0 raid fit release train

This paired addon + companion release keeps the QR transport on compact v7 while
shipping ApplicantScout Companion `0.7.0`, which makes raid listings show their
primary fit signal in the matching Normal/Heroic/Mythic column and keeps M+
evidence as neutral support.

### Fixed

- Fixed grouped non-leader sessions that could use the player's own bag key as a
  fallback for an unknown active listing. Owned-keystone fallback now stays
  host/leader-only.
- Fixed current party/raid roster snapshots missing inspected item level for
  non-self units when Blizzard exposes it through inspect data.
- Fixed roster inspect readiness treating specialization alone as complete when
  item-level data was still pending.
- Fixed roster inspect preflight using a helper before it was in local scope,
  which could block some inspect-settling roster snapshots.

### Improved

- Optional key-provider addons are now listed in `OptionalDeps`, allowing DBM,
  BigWigs, LibKeystone, or RaiderIO to load before ApplicantScout when present.
- Roster inspect cache invalidation now clears cached item level together with
  specialization data, reducing stale party/raid member evidence.
- Companion `0.7.0` adds raid-target fit cells, boss-level raid details,
  local RaiderIO raid-progress enrichment, neutral raid-context M+ support
  cells, auto-sized raid fit columns, a first-row info-panel preview, stable
  empty-state panel height, last-known raid difficulty retention for Party view,
  and a sticky manual Party tab selection.

### Notes

- This addon release is paired with ApplicantScout Companion `0.7.0`.
- Wire payloads remain compact v7; keep the addon and companion on their
  matching current releases.

## 0.4.0 - 23-May-2026 - Companion 0.6.0 leader key release train

This paired addon + companion release adds leader-keystone calibration for
current groups, improves Party roster transport during active searches, and
ships ApplicantScout Companion `0.6.0` for the matching overlay behavior.

### Added

- Added a built-in LibKS-compatible party key shim. ApplicantScout can now read
  and answer party keystone requests without requiring BigWigs or another
  key-tracker addon, while still remaining compatible with addons that speak the
  same protocol.
- Added leader-keystone context to compact APS1 v7 QR payloads so the companion
  can automatically calibrate Mythic+ target key level from the current group
  leader.
- Added a transport heartbeat for active snapshots, helping the companion catch
  up if a QR screenshot was missed.
- Added an Auto Hi greeting that can fire once after you join another group.
- Added Auto Hi support for new party members, delayed to 10 seconds after they
  join so the greeting is less abrupt. Raid groups are excluded.
- Added in-game settings controls for Auto Hi and polished the default
  playstyle configuration surface.

### Fixed

- Fixed the companion being pushed to Party view when an active search/listing
  was still open but the applicant list temporarily dropped to zero.
- Fixed full Party snapshots missing the last accepted member by walking the
  live `player` and `party1..party4` units instead of deriving the roster only
  from the reported group count.
- Fixed Party roster changes that could be forgotten when a new member arrived
  before inspect/spec data was ready. The addon now waits briefly for usable
  roster details, then sends a fallback snapshot if needed.
- Fixed the Auto Hi join greeting not firing for solo listings.
- Fixed screenshot CVar restore ordering around terminal clear retries.

### Improved

- Reduced QR churn on roster changes by waiting for party inspect/spec data for
  a short preflight window before publishing, while still falling back instead
  of dropping the update.
- Hardened release CI and contract coverage around pinned workflow actions,
  release tooling, paired companion validation, and Lua transport fixtures.
- Companion `0.6.0` decodes APS1 v7, uses the leader key as the automatic
  Mythic+ target key when no manual override is set, keeps the Applicants tab
  focused while an active listing is open, supports Party context from a leader
  key even when the listing is not visible, and includes cache, updater,
  setup, seasonal, WCL evidence, and release-gate hardening.

### Notes

- This addon release is paired with ApplicantScout Companion `0.6.0`.
- Wire payloads advance to compact v7 for optional leader-keystone context.
  Keep the addon and companion on their matching current releases.

## 0.3.4 - 22-May-2026 - Companion 0.5.4 release train and party roster fixes

This paired addon release refreshes public addon copy for ApplicantScout
Companion `0.5.4` and hardens live Party roster snapshots while groups are
being assembled.

### Fixed

- Fixed Party snapshots getting stuck on a partial roster when a newly invited
  member was already in the WoW group but their unit row or specialization had
  not fully settled yet.
- Fixed combat-deferred party inspection blocking applicant-free Party snapshots
  from reaching the companion during active gameplay.
- Added `/apscout status` diagnostics for roster preflight block reasons and
  incomplete roster retry state.

### Changed

- No QR wire-format changes; payloads remain compact v6.
- This addon release is paired with ApplicantScout Companion `0.5.4`.
- Companion `0.5.4` improves launcher responsiveness, Mythic+ fit scoring,
  update/cache I/O, watcher detection, unknown-spec WCL fetch handling, stale
  WCL completion ordering, debug cache-TTL persistence, and empty applicant-list
  clears.

## 0.3.3 - 21-May-2026 - Companion 0.5.2 lifecycle hardening release train

This paired addon + companion release keeps the in-game transport aligned with
ApplicantScout Companion `0.5.2`, which hardens lifecycle watcher detection,
Warcraft Logs fetch scope, Mythic+ fit scoring, updater downloads, and
cache/config writes.

### Improved

- Reduced QR refresh churn while party and applicant roster snapshots are still
  settling, so the addon sends fewer redundant captures during busy group
  changes.
- Hardened roster-inspect batching around preflight, combat deferral, and quiet
  full-party snapshots.

### Fixed

- Fixed applicant snapshots losing priority behind roster preflight work during
  active applicant updates.
- Fixed empty applicant-list snapshots losing priority behind party inspect
  preflight after an applicant had already been shown, which could leave the
  companion overlay displaying a stale applicant while the in-game list was
  empty.
- Fixed transport batching paths that could otherwise delay fresh applicant
  snapshots while party inspection was still catching up.

### Notes

- No QR wire-format change since `0.3.0`; payloads remain compact v6.
- This addon release is paired with ApplicantScout Companion `0.5.2`.
- Companion `0.5.2` fixes lifecycle watcher false positives, avoids useless
  unknown-spec M+ WCL fetches, improves broad Mythic+ fit scoring around mixed
  RaiderIO/WCL evidence, and hardens updater/cache persistence edges.

## 0.3.2 - 20-May-2026 - Companion 0.5.1 overlay reliability release train

This paired addon + companion release keeps the in-game transport aligned with
ApplicantScout Companion `0.5.1`, which stabilizes the collapsed overlay
launcher, Applicants/Party tab focus, hover refreshes, and update lifecycle.
The addon also includes small transport and release-preflight hardening.

### Improved

- Added branch check coverage so addon transport contracts, release metadata,
  Lua syntax, and development packaging are checked before release branches are
  merged.
- Release workflow dependencies are pinned more tightly for safer package
  preflight and marketplace publishing.
- Public README copy now makes it clearer that feedback and suggestions are
  welcome while preserving the two-part addon + companion install guidance.

### Fixed

- Fixed the QR missing-library diagnostic so `/apscout status` can still report
  a useful setup error when the QR encoder is unavailable.
- Hardened terminal-clear transport edges so grouped `/apscout off` and
  no-listing cleanup paths do not accidentally send stale Party roster state.
- Fixed Party RaiderIO current-score preservation in the addon-to-companion
  payload path.

### Notes

- No QR wire-format change since `0.3.0`; payloads remain compact v6.
- This addon release is paired with ApplicantScout Companion `0.5.1`.
- Companion `0.5.1` fixes launcher visibility/drag/click behavior, keeps new
  listings focused on Applicants, and hardens watcher/updater/cache edges.

## 0.3.1 - 18-May-2026 - Companion 0.5.0 M+ ranking release train

This paired addon + companion release keeps the in-game transport aligned with
ApplicantScout Companion `0.5.0`, which improves Mythic+ applicant ranking,
group package scoring, and hover explanations. The addon also includes
post-`0.3.0` transport hardening for key-cache, Party spec-cache, and
terminal-clear edge cases.

### Improved

- Hosted-key cache diagnostics now preserve the relevant source/status detail,
  making `/apscout status` more useful when Blizzard listing data is generic,
  protected, or unavailable.
- Release packaging contracts were refreshed so the paired addon and companion
  checks cover the current v6 transport and package-shaping files.

### Fixed

- Fixed active Mythic+ key-cache lifecycle boundaries so ended, edited, or
  relisted groups do not reuse stale posted-key evidence.
- Fixed Party roster spec-cache invalidation so a grouped player's
  specialization change can refresh the companion Party row instead of reusing
  stale inspected spec context.
- Fixed grouped `/apscout off` terminal snapshots so the companion receives a
  true clear instead of a valid no-listing Party roster snapshot.

### Notes

- No QR wire-format change since `0.3.0`; payloads remain compact v6.
- This addon release is paired with ApplicantScout Companion `0.5.0`.
- Companion `0.5.0` improves M+ fit scoring, group ranking, loading/error
  ordering, RaiderIO fallback explanations, and top-panel geometry.

## 0.3.0 - 18-May-2026 - Companion 0.4.0 Party roster overlay

This paired addon + companion release adds live party/raid roster snapshots so
the companion can show the current group in a dedicated Party tab, even when no
new applicants are pending. It also keeps QR transport hidden between captures
and reduces repeated idle screenshots once a full group is already stable.

### Added

- Added v6 roster snapshots for the current party or raid, allowing the paired
  companion to show the full current group in its Party tab.
- Party-only snapshots now publish when the player is grouped without an active
  applicant listing, so the overlay can still inspect the assembled group.
- Roster snapshots now include enough current-player and inspected-party context
  for the companion to fetch Warcraft Logs / RaiderIO data for group members.

### Improved

- QR transport now shows only for the screenshot capture window and hides again
  immediately afterward, avoiding a permanent large QR frame while a party is
  assembled.
- The addon now polls meaningful party roster state changes and inspect-ready
  updates instead of depending only on join/leave events.
- Hosted key recovery now falls back through the owned keystone when Blizzard's
  active listing data is generic or protected.
- Roster snapshots dirty themselves after inspected party specs become ready,
  so the companion can update role/spec context without waiting for another
  applicant event.

### Fixed

- Fixed current-party snapshots not being emitted when the group existed but no
  applicant list was active.
- Fixed idle full-party sessions repeatedly showing QR and taking screenshots
  even though nobody joined, left, or changed inspect state.
- Fixed party roster snapshots missing spec context until inspect data became
  available.
- Fixed hosted-key detection falling back to an unknown or wrong level when the
  listing UI could not expose the key directly.

### Notes

- This addon release is paired with ApplicantScout Companion `0.4.0`.
- The paired companion uses the new Party tab and manual key control for current
  group review.

## 0.2.2 - 17-May-2026 - Companion 0.3.2 screenshot decode speedup

This paired addon release keeps the public addon release train aligned with
ApplicantScout Companion `0.3.2`.

### Changed

- No addon Lua runtime or wire-format changes.
- Companion `0.3.2` speeds up screenshot QR decoding by scanning the normal
  top-left transport region first and adds diagnostics for slow screenshot
  stable-wait versus QR decode stages.

## 0.2.1 - 17-May-2026 - Companion 0.3.1 WCL resilience hotfix

This paired addon release keeps the public addon release train aligned with
ApplicantScout Companion `0.3.1`.

### Changed

- No addon Lua runtime or wire-format changes.
- Companion `0.3.1` fixes slow Warcraft Logs timeout handling during busy
  applicant waves and keeps cached WCL lookups off the overlay UI launch path.

## 0.2.0 - 17-May-2026 - Companion 0.3.0 RaiderIO completion and dungeon keys

This paired addon + companion release adds compact RaiderIO completion signals
to the QR payload so the companion can judge real near-key experience alongside
Warcraft Logs parses. Per-dungeon RaiderIO rows are enriched by the companion
from the installed local RaiderIO database instead of being packed into every
QR screenshot. It also tightens live hosted-key detection and makes the
companion bring cached Warcraft Logs evidence into the overlay faster during
busy applicant bursts.

### Improved

- ApplicantScout payloads now include a compact RaiderIO completion summary for
  the hosted key: best completed key, best key for the listed dungeon, timed
  coverage around the target level, and completed coverage one level below.
- The paired companion now reads each applicant's highest timed RaiderIO key
  per dungeon from the installed RaiderIO addon database, allowing it to display
  RIO dungeon evidence beside Warcraft Logs key/percentile rows without
  overloading QR screenshots.
- The paired companion now ranks applicants with no current Warcraft Logs data
  from RaiderIO completion evidence instead of forcing them to the bottom.
- The paired companion now uses a combined Mythic+ scorecard: RaiderIO
  per-dungeon keys define completion readiness, Warcraft Logs defines
  performance quality, missing logs stay unknown instead of bad, and bad
  relevant logs are worse than no logs.
- The paired companion now shows Mythic+ fit as a numeric score plus key,
  coloured with the Warcraft Logs palette, instead of adding extra
  `TOP` / `FIT` / `OK` / `RISK` wording in M+ cells.
- The paired companion now uses localized LFG activity IDs and RaiderIO
  per-dungeon rows for same-dungeon fit, so localized clients can keep RIO and
  WCL evidence aligned.
- The paired companion now separates Warcraft Logs key level and percentile in
  hover details, so RaiderIO and WCL evidence is easier to scan during invites.
- The paired companion now applies cached Warcraft Logs results before queueing
  new API work, coalesces applicant/table refresh bursts, and shows active WCL
  fetches while quota data is still pending.
- The addon QR payload is back to the compact v5 shape: live LFG state plus the
  target-relative RaiderIO summary only. Static per-dungeon RIO strings stay out
  of QR transport.
- Forced QR snapshots now refresh the active LFG session immediately before
  building the payload, so `/apscout shotnow` and cleanup shots use the latest
  Blizzard listing state.
- Hidden QR force shots stay visible long enough for the screenshot capture path
  to finish before visibility cleanup runs.
- Support/debug commands and QR drag handling now guard more edge cases instead
  of surfacing Lua errors during troubleshooting.
- Addon release preflight now runs transport contract tests and stricter version
  checks before packaging.

### Fixed

- Fixed forced snapshots that could reuse stale session state after listing
  changes.
- Fixed cleanup/link paths around QR force shots that could miss the intended
  final clear/update capture.
- Fixed companion-side RaiderIO evidence display and scoring edge cases where
  RIO rows could be visible in the hover panel but ignored or underweighted by
  the fit formula.
- Fixed same-realm applicants whose LFG names omit `-Realm` sometimes showing a
  RaiderIO score but no RaiderIO dungeon rows in the companion.
- Fixed RaiderIO summary best-key signals using depleted runs; compact payload
  best keys now describe timed runs, matching the companion's local RaiderIO
  dungeon-row enrichment.
- Fixed listed Mythic+ key detection by remembering the clean key title/comment
  from the create/edit form before Blizzard hides the active listing text, so a
  lower posted key is not scored as the higher key in the host's bag.
- Fixed stale posted-key cache reuse when a later listing cannot expose a clean
  key title/comment during creation.
- Fixed paired companion edge cases where lower-key Warcraft Logs evidence or
  hyphenated realm names could hide stronger RaiderIO timed-key evidence.
- Fixed paired companion hover rows showing empty placeholder RIO/WCL badges
  when only one evidence source exists for a dungeon.
- Fixed prepared QR snapshots becoming excessively large when repeated
  per-dungeon RaiderIO names were embedded for every applicant.

### Notes

- The paired companion supports payloads through compact v5; RaiderIO dungeon
  rows are enriched locally by the companion instead of transported in QR.
- ApplicantScout remains the in-game data-source half of the setup; the desktop
  companion renders Warcraft Logs / RaiderIO context.
- Recommended companion version: `0.3.0` or newer.

## 0.1.6 - 16-May-2026 - Companion 0.2.4 live Mythic+ hardening

This paired addon + companion release improves live Mythic+ key detection,
Warcraft Logs retry behavior, and fallback applicant sorting during active
group listings.

### Improved

- The addon now uses the hosted owned-keystone activity and level when Blizzard
  exposes the active listing as generic `Mythic+`, so the companion can receive
  the real hosted key level instead of `+0`.
- `/apscout status` now prints the active listing quest ID, resolved activity
  name, owned-keystone activity/level, whether that fallback is being used, and
  the final derived key level.
- The companion now keeps sorting generic Mythic+ listings by visible M+ log
  evidence, with higher completed key levels ahead of low-key percentile spikes.
- Temporary Warcraft Logs server errors and read timeouts are now retryable, so
  applicants are less likely to stay stuck as `?` after transient WCL failures.

### Fixed

- Fixed hosted Mythic+ listings sometimes being treated as unknown `+0` keys
  when the Blizzard active-entry payload did not expose the concrete key level.
- Fixed WCL HTTP 5xx responses and network timeouts sometimes behaving like
  permanent applicant failures.

### Notes

- No wire-format changes since `0.1.4`; the companion still supports
  ApplicantScout payloads through v4.
- ApplicantScout remains the in-game data-source half of the setup; the desktop
  companion renders Warcraft Logs / RaiderIO context.
- Recommended companion version: `0.2.4` or newer.

## 0.1.5 - 15-May-2026 - Companion 0.2.3 lifecycle hardening

This paired addon + companion release tightens the QR screenshot pipeline,
update install flow, and live-panel suppression behavior.

### Improved

- The in-game addon now recomputes QR suppression immediately after hooking a
  newly loaded Blizzard info panel that is already visible. First-opening panels
  such as Encounter Journal, Achievements, Collections, or Settings should no
  longer leave the QR visible until a later event.
- The companion now surfaces marker-bearing screenshot decode failures directly
  in the overlay footer as `shot failed`, with the file path and parse/CRC
  reason in the tooltip.
- Companion Settings and tray update actions now share an update-in-progress
  state, so repeated clicks cannot start duplicate installer/download workers.

### Fixed

- Fixed corrupt ApplicantScout QR screenshots being deleted after a parse
  failure without any visible companion feedback.
- Fixed stale screenshot watcher signals after changing the Screenshots folder;
  old-path snapshots and clears are ignored after a replacement watcher becomes
  active.
- Fixed no-system-tray sessions so the companion does not disable
  last-window-close quitting when no tray control surface exists.
- Fixed pending overlay geometry saves being lost on tray/control quit paths
  immediately after moving or resizing the window.

### Notes

- No wire-format changes since `0.1.4`; the companion still supports
  ApplicantScout payloads through v4.
- ApplicantScout remains the in-game data-source half of the setup; the desktop
  companion renders Warcraft Logs / RaiderIO context.
- Recommended companion version: `0.2.3` or newer.

## 0.1.4 - 15-May-2026 - Companion 0.2.2 scoring and update flow

This paired addon + companion release focuses on making Mythic+ fit scoring
more trustworthy and making companion updates easier to notice and install.

### Changed

- Reworked the companion's Mythic+ fit formula so relevant Warcraft Logs bracket
  performance is the primary signal.
- Key level, same-dungeon evidence, profile consistency, and RaiderIO still
  matter, but they no longer turn weak logs into a good-looking score.
- Sparse coverage is now treated as weaker evidence instead of a free score
  bonus.
- Low-key farm parses no longer inflate scores for much higher hosted keys.
- Very high-key evidence still helps, but low parses at very high keys are
  bounded so they do not look better than they should.
- Fit labels now line up with the visible WCL-style color bands:
  - `0-49`: `RISK`
  - `50-69`: `OK`
  - `70-84`: `FIT`
  - `85+`: `TOP`

### Improved

- The companion update install action now uses a clearer title-bar download
  icon.
- When the companion starts with WoW and finds an installable update, Settings
  can open with a direct update prompt instead of staying quietly hidden.
- Self-updates now return the user to the visible companion Settings flow after
  installing.

### Fixed

- Fixed cases where applicants with all-grey or mostly-grey Mythic+ logs could
  show as blue or overly positive.
- Fixed high current or main RaiderIO from rescuing weak WCL evidence into an
  inflated Mythic+ fit.
- Fixed poor extra dungeon logs accidentally reducing sparse-evidence penalties.
- Fixed mixed-bracket cases where old low-key farm logs could distort the fit
  for the hosted key.
- Fixed a visual contradiction where a blue-range numeric score could still be
  labelled `RISK`.

### Previous paired update included

- Added the compact Ko-fi support heart in companion Settings.
- Added the in-app update install icon that appears only when a valid companion
  update is available.
- Added companion version text to Settings and first-run window titles.
- Refreshed the CurseForge overlay screenshot for the addon page.
- Defaulted first-run Warcraft Logs data scope to Mythic+ only.
- Simplified companion Settings: close hides to tray, full quit lives in the
  tray menu, and secondary actions moved into a cleaner footer/menu layout.
- Matched Mythic+ parse colors to Warcraft Logs buckets.
- Split group applicant rows into package fit and individual member fit so
  group score and player score are no longer visually mixed.
- Hardened the updater repository target, installer metadata checks, installer
  error visibility, and duplicate install boundaries.
- Fixed `Test WCL` status being overwritten by `Saved`.
- Hardened Warcraft Logs cache, quota handling, stale worker lifecycle, and
  group scoring edge cases.

### Notes

- No Lua runtime or wire-format changes since `0.1.3`.
- ApplicantScout remains the in-game data-source half of the setup; the desktop
  companion renders Warcraft Logs / RaiderIO context.
- Recommended companion version: `0.2.2` or newer.

## 0.1.3 - 15-May-2026 - Companion 0.2.0 release train

### Changed

- Refreshed the public addon release for the paired Applicant Scout Companion
  `0.2.0` release.
- Updated public install copy to point users at the latest companion release
  without pinning a companion version in the addon README.

### Notes

- No Lua runtime or wire-format changes since `0.1.2`.
- ApplicantScout remains the in-game data-source half of the setup; the desktop
  companion renders Warcraft Logs / RaiderIO context.

## 0.1.2 - 14-May-2026 - Wago publishing

### Added

- Added Wago Addons release metadata and automated Wago upload support.

## 0.1.1 - 13-May-2026 - CurseForge publishing polish

### Changed

- Added CurseForge project metadata so automated uploads target the public
  ApplicantScout project.
- Updated public copy to use stable companion release links and the current
  public addon/companion repository names.
- Refreshed the marketplace logo to match the in-game applicant parse overlay.

### Fixed

- Fixed the Windows release workflow Lua compiler lookup used by tag preflight.

## 0.1.0 - 12-May-2026 - First public release

### Added

- Added the in-game ApplicantScout addon for Mythic+ applicant capture.
- Added QR screenshot transport for Applicant Scout Companion.
- Added support for grouped applicants, playstyle selection, QR movement, manual
  sync commands, and diagnostic status output.
- Added optional RaiderIO main-score transport when RaiderIO exposes the data.

### Notes

- ApplicantScout requires Applicant Scout Companion for the external WCL/RaiderIO
  overlay.
- The addon uses normal WoW screenshots for transport. It does not read memory,
  inject code, automate gameplay, or use chat messages as a data channel.
