# macOS 27 hiding: implementation and verification

Tested on macOS 27.0 (26A428), 2026-09-16, with a built-in display and two external displays.

## Required behavior

The box always remains available. A hide request conceals the marker and the applications to its left. Items to the right, including Focus, remain. Clicking the box again restores the marker and the hidden applications. The underlying applications keep running.

## Causes found

1. The old 10,000-point `NSStatusItem` spacer no longer displaced neighboring icons in the observed MenuBarAgent layout.
2. An earlier assessment-mode replacement applied a global restriction. Its fixed system-item allowlist still concealed Focus and did not implement a geometric section. That implementation was removed.
3. The first per-app implementation selected ChatGPT correctly (`com.openai.codex`), but its macOS `menuItemLocations` record contained only an old Launchpod executable. Setting that record's `isAllowed` flag did not affect ChatGPT's own item. Other selected apps disappeared; the all-targets-hidden check then failed and restored them after its retry period. A live snapshot sequence and transaction journal reproduced this behavior.
4. Removing a newly introduced owner location while restoring its allowed flag left MenuBarAgent unable to re-enable that location. Recovery now retains the corrected ownership association and restores the original visibility values.
5. The initial verifier required identical x coordinates. MenuBarAgent's transient `plus` indicator can shift adjacent icons without a visibility failure. Verification now checks protected identities, containment and ordering. The box and Focus remain required.
6. Ad-hoc signed rebuilds invalidate TCC grants. System Settings can display an enabled switch while `tccd` rejects the executable's current code hash. Both Device Control and Data Access and Full Disk Access must refer to the installed build.

7. Laptop-only layouts can report several overflow icons at the same coordinates. Requiring an expanded external display rejected an otherwise clear left-of-marker section. Planning now accepts overlap confined to the left section, while still rejecting marker/control overlap and applications on both sides.
8. There were no sleep/wake observers, and focus verification called `show()`, clearing the user's hidden intent. The first wake fix restored settings on sleep and reapplied after wake, causing a visible gap. The current implementation retains the applied transaction through sleep and verifies it in place on wake. Transient failures retry with a bound; explicit reveal cancels retries.
9. System items on the left previously rejected the entire hide request. Supported system controls now use individual preferences with the same recovery journal as applications.

The historical disappearance of both own controls under the removed assessment implementation was not independently isolated to one cause. The new backend never changes MenuBox's app-wide allowed flag; it hides only its own marker using `NSStatusItem.isVisible`.

## Implementation

- `NativeMenuBarPreferences` uses the actual `group.com.apple.controlcenter` container and Foundation's private `NSUserDefaults._initWithSuiteName:container:` initializer. It first requires an ordinary file read with user-approved Full Disk Access, validates the existing plist schema, and edits only selected records. No Apple-only entitlement or TCC database edit is used.
- `NativeMenuBarSnapshot` reads MenuBarAgent hosting groups on every display, distinguishes the box from the marker, and validates each display’s boundary, including laptop-only overflow placeholders wholly left of the marker. Inactive replicas without identifiers use MenuBox's own control order from an identified replica, not a fixed distance from the screen edge. Contradictory identifiers, missing controls and overlapping controls remain errors.
- When MenuBarAgent publishes duplicate windows for one display, snapshot selection prefers usable item sizes and positions before AX identifier coverage. Whole observations remain intact; partial planning records malformed owners as exclusions instead of mutating their settings. An intentionally collapsed MenuBox marker remains valid during hidden-state capture.
- `MenuBarSectionPlanner` selects items wholly left of the marker. Displays may contain different apps and system controls. Applications or system controls appearing on opposite sides across displays are excluded. Invalid MenuBox controls or unresolved display boundaries still prevent mutation. Individual system identifiers are selected separately from application bundles.
- Apple bundle prefixes do not determine the hiding backend. Live snapshots discover independent app ownership in `trackedApplications`, including helper bundle/executable attribution. Such records use the common application path regardless of vendor; a known independent control uses its dedicated adapter only when no independent app record is available. Unknown standalone apps also enter common ownership validation, where missing, disabled, ambiguous or shared records are excluded before writes; remaining owners are revalidated until no collateral changes are possible. MenuBarAgent, SystemUIServer and Control Center remain shared hosts and cannot be hidden as whole applications. The same routing applies to items arriving while a section is hidden. Temporary menu placement accepts independently identified Apple status items and keeps the shared-host protection.
- The five-second inventory check also detects missing MenuBox display hosts. Two consecutive observations trigger re-registration of only MenuBox's own status items, preserving autosave names and the marker's collapsed state, with a 30-second repair cooldown. Ordinary hide/reveal continues to retain the marker. Box UI uses the invoking display's hosted box frame instead of a window frame that may belong to another display.
- `NativeSystemMenuBarPreferences` maps Now Playing, Text Input, Sound, Wi-Fi, Battery, Focus, Screen Mirroring, Display and Timer to individual visibility preferences. Control Center values use the current-host domain; Text Input uses its own domain. Original values, including absent defaults, are journaled and restored. Transient `plus` and `com.apple.menuextra.audiovideo` indicators stay visible and are excluded from section membership and verification; their appearance cannot block app hiding or trigger a restore. Other unsupported system identifiers are excluded before mutation; no global restriction or app-wide MenuBarAgent flag is used.
- Selected app records are checked for helper/executable attribution and collateral effects on visible right-side items. If a live selected record owner's own identity is missing, its bundle location is appended without removing existing locations. This correction is retained on reveal; the previous allowed flags are restored.
- `NativeMenuBarHiding` saves a recovery journal, writes application visibility changes and hides its own marker in the same main-actor pass. One verification loop then checks the selected apps and marker are absent while the box and right-side controls remain. This removes the separate verification wait that delayed the marker. Rapid toggles cancel stale operations. Write failures restore visibility; temporary AX unavailability while checking an applied transaction retains its hidden settings.
- Box UI retains the selected applications and marker boundary while the marker is hidden. It first tries readable native menus without revealing icons. If unavailable on macOS 27, it briefly shows only the selected app, generates its menu, reads attached or app-owned on-screen AX popup roots, keeps the original popup when it is already beside Box, and uses a proxy for menus anchored elsewhere. Native presentation holds the selected-app visibility lease until dismissal and lets the app execute commands directly. Forwarded events preserve the physical pointer; host/menu observation uses short initial intervals. Selection reacquires the current menu and executes its AX action before releasing the visibility lease. Other hidden apps and the marker remain hidden. See [native menu behavior and verification](box-native-menus.md).
- Sleep cancels observation without restoring preferences, the marker, or the original recovery journal. Wake immediately checks the retained transaction. Duplicate wake/focus/application/display/Space notifications coalesce without resetting ongoing work. Reappearing targets use the existing journal to reapply hidden values; unavailable AX trees retry without revealing. A changed display or membership must be observed twice. On unchanged displays, new items extend the existing transaction and recovery journal without restoring the marker or prior icons; uncertain additions are deferred. Display-topology changes still restore the marker and replan. See [Box inventory and incremental updates](box-inventory.md). Explicit reveal cancels all pending checks.
- Container preference writes explicitly publish `group.com.apple.controlcenter` through `_CFPreferencesPostValuesChangedInDomains` after successful synchronization and read-back. On macOS 27.0.1, opening a fresh System Settings Menu Bar pane can leave MenuBarAgent using its old allow-list despite the stored flags and Settings switches being updated. The external domain-change notification invalidates that stale view. Idempotent recovery/reapply also republishes the domain. This private API shares the backend's macOS 27 compatibility limit; unavailable symbols report a write failure. System Settings does not pause hiding.
- Reveal is a verified settings transition. The live backend confirms restored app and system settings before clearing recovery state. It does not wait indefinitely for an app to publish its icon. Actual settings failures retain recovery state, report their cause, and retry restoration on later requests or environment events.
- `NativeMenuBarRecovery` restores prior visibility on show, normal exit and next launch. A second copy of the installed executable proves its own preferences access, then waits for the main process's lifetime pipe to close. Parent crashes trigger journal recovery. Recovery writes and completion are separate: the helper verifies restored settings before deleting the journal, and retains it on settings failure for the next launch. New journals retain the selected live app identities as well as their preference owners.
- The last 80 state transitions are retained locally in `~/Library/Application Support/MenuBox/Diagnostics/native-hiding.log` to distinguish user show/hide commands from verification failures and environment changes.

## Verification

- 2026-10-10 / System Settings regression: reproduced the failure with 10 selected apps, then posted only the domain-change notification: all 10 hosts returned while System Settings stayed open and MenuBarAgent retained PID 48057. The final signed `dist/MenuBox.app` repeated fresh Settings launch → Menu Bar pane → Box reveal, then a second reveal/automatic-hide cycle with Settings open. Hosted bundle counts were 6 → 16 → 6 on each cycle; the original 10-app section was retained. No system-process restart or Settings lifetime guard is used by the fix. XCTest: 209 tests, 207 passed and two opt-in live tests skipped. Regression tests cover missing/delayed restoration, retained Box membership, interrupted recovery and per-display acknowledgement. Rendered Box popup interaction could not be reliably observed with the UI automation tool; live host restoration and Box membership tests are the verification boundaries. Evidence: `artifacts/direct-settings-fix/`.

- 2026-10-02 / independent Apple app routing: on macOS 27.0.1 (26A434), 1.4.1 rejected `com.apple.Passwords.MenuBarExtra:0` as an unsupported system control. A Developer ID signed local `1.4.2-dev` build routes it through the existing `com.apple.Passwords` application record, without a Passwords-specific adapter. The user moved it left of the marker and confirmed hiding worked. Hosted AX snapshots then confirmed its absence while Wi-Fi, Battery, Sound, Now Playing, Control Center and Clock remained; clicking Box restored the Passwords icon left of the marker. The recovery journal retained the original `com.apple.Passwords` allowed flag. Tests: 171 total, 169 passed, two opt-in tests skipped. Evidence: `artifacts/passwords-repro/`. This was a laptop-display check; physical multi-display and sleep/wake checks were not repeated.
- 2026-10-02 / 1.4.1: local macOS 27 crash reports from September 28 and 30 end in `Dictionary.init(uniqueKeysWithValues:)` during process indexing. Their metadata says 1.3.0; the affected code also exists in 1.4.0. Duplicate/invalid PID regression tests now cover shared application-index behavior, including conflicting ownership. Reporter crash logs were unavailable, so this does not establish that every reported exit has the same cause. XCTest ran 164 tests: 162 passed and two opt-in live tests skipped. Additional regressions cover disconnected-display/popup filtering, delayed visibility-record registration, interrupted replica observations, sleep/verification repair guards, and readable errors with Box alerts disabled. Logs: `artifacts/1.4.1/tests.log`. Physical sleep/wake, hot-plug and affected-user reproduction were not exercised for this patch.
- 2026-09-30 display regression: the running 1.3.0 app had only one MenuBox host on the LG display, while the laptop and Samsung display had both. Restart restored the host but exposed a second failure: the LG display had five fewer right-side controls, so trailing-offset matching and equal-inventory checks rejected every hide attempt. Captured snapshots now pass planning for ten selected applications across three displays. A Developer ID signed build was installed and its live hidden snapshot passed `verifyHidden`, retaining the box and protected controls on every display. XCTest ran 156 tests: 154 passed, two opt-in live tests skipped. Evidence is in `artifacts/display-recovery/`. The UI automation service could not directly click the hosted status buttons; right-click presentation and physical hot-plug/sleep recovery still need an interactive check.
- Release compilation and strict bundle signature validation passed.
- Earlier XCTest checkpoint: **79 passed, one opt-in native-menu test skipped** (including menu forwarding, detached-popup geometry and transient activity-indicator regressions). Added regression tests cover laptop-only overflow, sleep during a transition, wake retries, explicit cancellation, focus recovery, individual system controls and their journal recovery. Earlier baseline: 28 passed, one skipped. Tests cover section boundaries, mixed-side/helper attribution, stale launcher ownership, preservation of unrelated settings, recovery, missing protected controls, hidden marker behavior and system relayout.
- Marker timing update: rebuilt, installed and reran the same tests successfully. In 34 live samples over 16 seconds, box-click reveal and the subsequent auto-hide restored then hid all 14 currently selected apps. The marker disappeared before the last applications finished disappearing, with no separate marker verification delay; the final sample retained the box and Focus on all displays. Evidence: `artifacts/macos27/research/marker-sync/`. These AX samples do not establish frame-level synchronization across processes.
- Installed combined verification: 13 applications plus the left-side Text Input icon and marker disappeared; the box and right-side Now Playing, Wi-Fi and Battery remained. Reveal restored all selected items. Killing the main process restored all 13 applications and Text Input within 0.81 seconds through the recovery helper. Evidence: `artifacts/macos27/research/system-control-visibility/combined-result.json`.
- System-control verification on the laptop: direct CFPreferences writes hid and restored Now Playing and Text Input while app icons stayed hidden. System Settings comparisons also confirmed the visibility keys for Sound, Wi-Fi, Battery, Focus, Screen Mirroring, Display and Timer. Evidence: `artifacts/macos27/research/system-control-visibility/`.
- The previous wake implementation reproduced a visible gap: wake at 15:50:36, hidden confirmation at 15:50:42, another environment-triggered restore at 15:50:46, and hidden confirmation at 15:50:50. Evidence: `artifacts/macos27/research/wake-failure/wake-delay-observed.log`. The current build adds tests that require no restoration through sleep, duplicate wake events, temporary missing AX data, and wake flag reapplication. Actual sleep/wake and Box UI command execution are awaiting the user-assisted check; these are not yet claimed as verified.
- Retained-state build: 301 hosted AX samples over 179.71 seconds kept all 14 selected applications and the marker absent, the box present, and the same recovery journal throughout. Eight of the 14 hidden apps exposed attached menus in a read-only check. Evidence: `artifacts/macos27/research/retain-wake-menu/`. This observation window did not contain a sleep/wake cycle or menu command execution.
- The initial Ollama programmatic hide/restore passed twice and reclaimed 32 points on both external displays.
- The final installed build selected and hid ChatGPT along with the other left-side applications. The marker disappeared; the box and right-side Focus remained.
- A box left-click restored ChatGPT and both MenuBox controls on all three displays, and removed the transaction journal. A second left-click hid the section again.
- A forced-parent-termination test restored the transaction's selected applications and removed its journal through the helper.
- With Finder/desktop frontmost, 56 samples over 60.64 seconds showed all 12 selected apps and the marker absent, with the box and Focus present on every display. There were no failures.
- The final build was forcibly terminated while hiding 12 apps, including ChatGPT. The helper restored every selected app on all displays and removed its journal within 1.32 seconds.
- Full-screen Spaces and monitor hot-plug have not been tested in this run.

Ignored local evidence:

- `artifacts/macos27/research/repro-return`: original rollback reproduction and affected preference records.
- `artifacts/macos27/research/final-shown.json`: successful ChatGPT/marker restoration.
- `artifacts/macos27/research/final-stability`: repeated hidden-state snapshots and result summary.
- `artifacts/macos27/research/forced-exit`: first helper crash-recovery verification.
- `artifacts/macos27/research/final-crash-recovery`: final recovery of all 12 selected apps, including ChatGPT.

During testing, the user's five-second auto-hide was temporarily disabled to distinguish explicit reveal from automatic re-hide. It was restored to enabled with its original five-second delay before relaunching the final installed build. `/Applications/MenuBox.app` and `dist/MenuBox.app` contain that tested build.

## Limits

The settings interface and storage format are private and can change in macOS updates. The new backend is enabled only on macOS 27; macOS 13–26 retain the spacer implementation. Later unrecognized versions report that hiding is unavailable.

This backend controls an application's menu items across all displays. It cannot independently hide one of the same app's items when its items span both sides of the marker. It supports only the system controls listed above; mandatory or unknown system controls are not assigned guessed preferences.

The store has no atomic compare-and-set API. Changed bytes are checked before writes and unrelated edits are merged during recovery, but an external write of the same value to a selected application cannot be distinguished from the existing value. Avoid concurrently editing selected apps' menu bar visibility during a hide/reveal transaction.

AX frame/identity checks are not a universal pixel-visibility oracle. The live tests verify hosted membership, control interaction and layout; they do not establish compatibility with every fullscreen, overflow or display configuration.

## Public API distinction

Apple's macOS 27 [`AEAssessmentConfiguration.allowedMenuBarItems`](https://developer.apple.com/documentation/automaticassessmentconfiguration/aeassessmentconfiguration/allowedmenubaritems) controls the menu bar during an assessment; it is not the per-app backend used here. [`NSStatusItem.isVisible`](https://developer.apple.com/documentation/appkit/nsstatusitem/isvisible) controls an app's own item and is used only for MenuBox's marker.

## Read-only reproduction

```sh
swift tools/menu-bar-snapshot.swift > /tmp/menubox-snapshot.json
```

The invoking tool needs Accessibility permission. The script reads menu bar hosting frames and identifiers and stops at other apps' AXApplication proxies. It does not traverse document or window content. Its `insideBar` field means rectangle containment only; duplicate bar windows and overflow placeholders are retained as raw observations.

## MenuBarAgent restart recovery (2026-10-03)

Local 1.4.2 diagnostics captured two MenuBox hosts on each of three connected displays, but no `MenuBox.main` AX identifier. One display still exposed `MenuBox.marker`. The old resolver required both identifiers on one display and failed with `incomplete`; count-only replica recovery never ran. SystemUIServer and MenuBarAgent had started again while MenuBox remained running. This supports a host-restart trigger, but the exact moment of identifier loss was not captured.

The resolver now accepts either known control in an expanded pair of exactly two own hosts and derives the other identity. All identified displays must agree on ordering, and the usual count, containment, overlap, duplicate identity and boundary checks still apply. While hidden, a positively identified collapsed marker can establish the other full-size host as the Box; a lone unidentified host cannot. No fixed left/right order or other application's identity is assumed.

Persistent missing Box identities now enter replica recovery even when host counts are correct. After two matching observations, the controller refreshes its existing buttons' AX identifiers in place. Only if the failure persists through the 30-second repair cooldown does it re-register its own status items. Missing hosts retain the existing debounced re-registration path. Healthy samples, interrupted observations, marker-state changes and changed issue types restart observation; the cooldown survives resets. Existing sleep, verification, menu-interaction and Command-drag guards remain in effect.

Regression tests cover partial identities, hidden marker evidence, fully missing identities, contradictory replicas, duplicate identities, overlaps, in-place refresh, escalation and cooldown. Replaying both local snapshots resolves controls on all three displays. A snapshot with inconsistent Passwords placement remains rejected by the boundary planner; the subsequent consistent snapshot produces a hiding plan. This replay does not establish that live AppKit identifier refresh alone succeeds after every host restart.

## Duplicate menu bar geometry and localized errors (2026-10-20)

Two read-only snapshots from the local 1.5.5 failure contained duplicate 1728 × 33 menu bars. Both candidates had five AX identifiers, but the first reported zero-width hosts for RocketFuel, TextInputMenuAgent and campo. Selecting the first candidate caused `ambiguousGeometry` even though the marker was clear; the alternate observation passed planning. The revised selector prioritizes usable geometry over identifier count, still validates every selected display, and preserves the collapsed-marker exception while hidden. Invalid dimensions or out-of-bar positions now report `invalidItemGeometry` separately from overlaps.

Native hiding, restoration, placement and preference errors, the error panel title/button, and menu-opening failure messages use the app's existing English/Korean language selection. System language resolution and the existing restart requirement remain unchanged. Regression coverage includes duplicate order, richer identifiers on an invalid candidate, malformed-only captures, collapsed markers, English/Korean descriptions and format arguments. Local evidence is retained in `artifacts/2026-10-20-geometry-diagnosis/`.

Validation: XCTest ran 220 tests with zero failures and two opt-in tests skipped; the error-panel test also passed with the Korean app-language argument. A Developer ID signed arm64 build was placed at `dist/MenuBox.app` and relaunched. The live log confirmed ten application owners hidden, and the subsequent AX snapshot contained none of those owners on any of the three connected displays while retaining MenuBox's full-width Box host. Physical sleep/wake and display reconnection were not repeated.


## Partial hiding and settings-based recovery (2026-10-24)

An individual icon no longer vetoes an otherwise valid section. Partial planning
excludes owners with unreadable geometry, overlaps or cross-boundary membership.
Preference preflight excludes missing, ambiguous, already-disabled and collateral
owners, plus unsupported system controls. Exclusions apply across displays. A
fixed-point check protects shared settings when excluding one sibling makes
another sibling unsafe. Displays and MenuBox's own controls must still be valid.

After bounded reapplication, targets still present in a readable snapshot are
removed from the active plan. Their original flags are restored while successful
targets stay hidden. The full journal remains in place until that selective
restore succeeds, then it is narrowed atomically. Exclusions survive environment
checks and section extensions for that transaction; a new explicit hide evaluates
them again. If every target is excluded, the marker remains visible and the UI
does not claim a hidden state. Unknown AX state alone still does not trigger a
rollback.

Recovery completion now verifies persisted app and system settings instead of
waiting for every app to create a new icon host. Removed app records are skipped,
not recreated. Actual preference-write failures retain the journal and report
the underlying cause; later retries repeat restoration. Damaged recovery records
are preserved and explicitly reported, never silently deleted or interpreted as
missing permissions. This removes the indefinite host-publication wait across
reboots without discarding unverified original settings.

Notices distinguish layout reading, section planning, settings reading/applying,
partial exclusion and restoration failures. English and Korean notices name each
excluded owner and its reason; long lists scroll. The app's name is used when
available, otherwise the owner identifier is shown.

Validation: 235 XCTest tests, 233 passed and two opt-in live tests skipped. New
coverage includes individual and total nonresponse, shared-setting isolation,
invalid geometry, unsupported controls, obsolete recovery entries, narrowed
journals, failed restore writes, localized reasons and long notice panels. Adobe
Creative Cloud on the reporter's machine, a physical reboot and a real display
reconnection have not been reproduced by these tests.

A Developer ID signed arm64 build was installed at `dist/MenuBox.app` and relaunched. The live verifier confirmed ten application owners hidden after launch; the recovery helper was running. The previous signed app and build/test/live logs are retained under `artifacts/2026-10-24-partial-hiding/`. This local build has not been published as a new release.

Partial notices now group owners with the same reason and show localized names for known system controls, including AirDrop and Bluetooth. The unsupported-control notice uses a short reason followed by the remaining-hidden status. Unknown identifiers stay literal rather than being assigned guessed names. The focused localization and error-panel suite passed all eight tests.


## Repeated notice suppression (2026-10-24)

The notice panel includes **Don’t show again** / **다시 보지 않음** alongside OK.
Only that button persists suppression; OK and outside-click dismissal do not.
The last suppressed identity is stored separately from AppSettings in UserDefaults
and survives app restart. A different notice clears that choice, so changed
membership, causes or a transition from partial success to no hidden icons are
shown again. Returning to the old set after a different notice is also a change.
Resetting app settings clears suppression.

Partial-notice identities use sorted owner types, identifiers, reason keys and
outcome, hashed with a version prefix. They do not depend on localization, app
display names, item order or geometry. Other errors use the title and message as
their identity. Suppression affects only presentation, never hiding, recovery,
permissions, tooltips or diagnostics.

Validation: 238 XCTest tests, 236 passed and two opt-in live tests skipped. Added
coverage checks persistence through store recreation, reordered membership,
added/removed owners, changed reasons/outcome, settings reset and the actual
panel buttons, including OK versus persistent suppression.

## macOS 27.3 compatibility (2026-12-21)

- A MenuBarAgent live activity can expose three anonymous children in one frame. Capture checks the parent subrole before assigning child ordinals. A missing subrole can fall back to the system live activity identifier prefix. Ordinary anonymous hosts still participate in planning.
- While hidden, a drop in display count gets a four-second confirmation interval. The existing transaction stays in place if the monitor returns. A stable removal still goes through the usual restore and replan path. Explicit reveal cancels the wait.
- A semantically unchanged application record retains its original serialized bytes. Reapplication still publishes the domain change. Before releasing recovery records, MenuBox cross-checks the restored flags in the on-disk trackedApplications data. An unreadable file, malformed data or an existing record with the wrong value keeps recovery pending. Removed records remain exempt.
- The operating system can log rejected preference writes during apparently successful transitions. Those entries also occurred before the upgrade. No new write route or permissions were added. The read-only live check covered menu bar capture on both displays. Preference mismatch and display reconnection tests use fixtures.
- The original 80-line activity trace remains in place. The separate local file `~/Library/Application Support/MenuBox/Diagnostics/hiding-issues.log` retains up to 200 entries, with UTC timestamps. Entries starting with `shown` describe panels that passed the suppression checks. A background retry alone does not imply a panel appeared. The issue log omits affected app identifiers and raw message text. The bundled Korean and English privacy disclosures describe the two logs in version 1.1.
