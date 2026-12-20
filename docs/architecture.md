# InputFlow architecture

InputFlow observes the focused app, panel or browser tab and selects an input
source from the applicable rules. Focus and input-source notifications can
arrive in either order. The coordinator reconciles both streams so that a
delayed completion in one app cannot create a rule for another app.

To follow one switch through the code, start with [focus detection](#context-observation-and-permissions),
then [rule selection](#rule-precedence-and-default-input-sources) and
[system selection and readback](#input-source-observation-and-reconciliation).
See the [source and test index](#where-to-change-and-verify-a-feature) for other
features. The [build guide](building.md) covers signing, storage and operational
limits. The [delivery guide](releases.md) covers installation and verification.

This guide uses **AX** for the macOS Accessibility APIs and **TIS** for Text
Input Sources.

## Startup and ownership

[main.swift](../Input%20Source%20Pro/System/main.swift) installs one
[AppDelegate](../Input%20Source%20Pro/System/AppDelegate.swift) and starts AppKit.
The delegate owns the models, switching coordinator and status-item controller
for the application lifetime.

1. Hosted XCTest is detected from both its environment and loaded runtime.
   Production startup and lifecycle callbacks are guarded before opening the
   user's store, creating observers, switching input sources or creating windows.
   The production menu is also omitted. Tests instantiate isolated collaborators
   explicitly. The test host leaves production services inactive.
2. Startup creates navigation, login status, the cursor-flag model, permissions
   and `PreferencesVM`. Preferences opens the InputFlow store. A load failure
   presents an error and stops startup before the switching and cursor
   monitoring services are created.
3. Successful startup creates the import coordinator, application observation,
   input-source observation, switching coordinator and cursor recovery model,
   then the menu-bar controller. These objects do not depend on Settings being
   visible. Termination explicitly stops cursor recovery.
4. [AppURLRouter](../Input%20Source%20Pro/System/AppURLRouter.swift) queues import requests until startup is ready. Bounded queues and a drain
   guard handle callbacks arriving during modal dialogs. Opening an import URL
   also activates the app, so a short activation grace suppresses an unrelated
   Settings window. A normal reopen or activation still opens Settings.

```mermaid
flowchart TD
    A[AppDelegate lifetime] --> U[StatusItemController and Settings]
    A --> P[PreferencesVM: preferences and rules]
    A --> V[ApplicationVM: focused context]
    A --> I[InputSourceVM: actual-source observations]
    A --> C[InputSourceCoordinator]
    U -->|validated edits| P
    P -->|rule and preference changes| V
    V -->|AppKind| C
    P -->|default lookup| C
    I -->|notification and heartbeat samples| C
    C --> R[SourceReconciliationCore: gate, relay, reducer]
    R -->|selection request through InputSourceVM| S[InputSourceSwitcher]
    S -->|TISSelectInputSource| O[macOS input source]
    O -->|readback| I
    A --> M[CursorServiceRecoveryModel]
    M --> W[Monitor, pure policy, native system adapter]
    W -->|observe and recover exact instance| X[CursorUIViewService]
    U --> F[CursorLagFixModel]
    F -->|explicit authorized change| G[System cursor feature flag]
```

[StatusItemController](../Input%20Source%20Pro/Controllers/StatusItemController.swift)
owns the `NSStatusItem` and lazily creates
[PreferencesWindowController](../Input%20Source%20Pro/Controllers/PreferencesWindowController.swift).
The window controller hosts SwiftUI and injects the existing models.
[PreferencesView](../Input%20Source%20Pro/UI/Screens/PreferencesView.swift) also
injects the shared Core Data view context. Closing Settings returns to accessory
activation policy while switching continues. After the close callbacks
finish, it releases the hosted view tree while retaining the lightweight window
shell and frame. Reopening recreates the selected page. Rule selections live in
`NavigationVM.ruleSelection` and are reconciled against the current store.
Scroll offsets are restored when the rebuilt AppKit view paths still match.
Modal/sheet interactions prevent unloading, and a presentation revision prevents
an old open or cleanup callback from reopening or unloading the wrong session.
Navigation selects General, App Rules, Browser Rules or Troubleshooting.

The global-default and browser address-bar settings pickers resolve their items
and selection from one fresh source-list snapshot per view evaluation. Their
AppKit menus are rebuilt only when item identities, order, titles, tooltips or
enabled states change. A selection change reuses the existing menu items. This does not cache system availability
across switching requests.

The menu is built from the currently observed context when opened. It offers a
website rule when a usable browser URL exists, otherwise an application rule.
One `RuleMenuSelection` resolves the rule and selected source for the entire
submenu. All source items subscribe to that shared value, so field changes
require no repeated matching per item. A committed rule change refreshes the shared selection.
Menu actions save through `PreferencesVM` before optionally selecting the chosen
input source. Menu key equivalents apply only to local menu commands.

## Context observation and permissions

[ApplicationVM](../Input%20Source%20Pro/Models/ApplicationVM.swift) combines workspace,
session, permission and rule events. Each active configuration seeds its own
observation. Sleep or a suspended user session cancels the pipeline. Wake,
reactivation and trust changes create a fresh configuration. Browser enablement
changes only affect the relevant current browser. Menu and switching consume the
same confirmed context. Rule edits invalidate deferred selections before requesting
a new sample. If a forced refresh publishes a nil context, the session retains
its last verified panel owner and window until the handoff can be confirmed. This
prevents a temporary AX timeout from implying departure from Spotlight.

[FocusResolver](../Input%20Source%20Pro/Models/FocusResolver.swift) reads the
system-focused application and checks the owner of the system-focused UI element
on panel handoffs and before an automatic write. The element can identify a
panel while the application has no value. When the workspace and focused
element agree on a different ordinary app, the previous app must wait for
confirmation. A remote helper alone cannot replace its host's identity.
Two AX answers can agree on an ordinary app that has already lost the
foreground. A workspace activation can also arrive before the frontmost app
changes. The resolver samples the foreground app before and after its AX
query and rechecks an outdated owner on a bounded schedule.

The panel process's existence and its own window list never prove keyboard focus.
After menu dismissal both AX attributes can remain empty. In that case, a
successful zero-window count on the previous panel and a verified focused
window belonging to the frontmost host allow the host to resume. A transport
failure cannot authorize that fallback. Idle heartbeat failures do not start
additional timed checks.
An observed departure or a new verified Spotlight window identifies a new
session. When all departure signals are missing and the same window is reused,
preserve the user's manual choice.

| Capability | Runtime requirement and behavior |
| --- | --- |
| Ordinary application rules | Workspace frontmost application. Works without Accessibility, including regular windows of apps with panel support. |
| Browser URL/address-bar rules | Accessibility permission plus the browser's individual enable switch. Other browsers use ordinary application rules. |
| Supported floating panels | Accessibility permission enables per-process observations automatically for the maintained list. |
| Cursor service recovery | Its own mode, session gate and native detector operate independently of Accessibility. |

[PermissionsVM](../Input%20Source%20Pro/Models/PermissionsVM.swift) checks trust
without prompting on a timer, on activation and after wake. When trust is
missing, Settings shows a user-directed setup action. A grant starts observation
automatically and revocation cancels it. The individual browser switches default to off. Default input-source IDs start empty.

[FloatingApplicationObserver](../Input%20Source%20Pro/Models/FloatingApplicationObserver.swift)
diffs the supported running instances. Registration, cancellation and pending
checks belong to each instance. Focus notifications coalesce over 40 ms and
prompt an immediate focus read. Unsettled handoffs get checks at about 80,
200 and 400 ms. The TIS notification and the existing one-second heartbeat
also sample focus when an active, trusted configuration has supported panels.
They do so even when the input source is unchanged. A transition missed by AX
corrects the context immediately. Replacing its observer requires an independent
confirmation at least a second later without an intervening AX event. Duplicate
TIS notifications during a single animation do not count as that confirmation.
The alias list lives in [NSApplication](../Input%20Source%20Pro/Utilities/AppKit/NSApplication.swift).
[AppRule](../Input%20Source%20Pro/Persistence/AppRule.swift) prefers an exact
Spotlight rule, then the other known alias.

### Ordinary window verification

In applications such as WeChat, both system-wide `AXFocusedApplication` and
`AXFocusedUIElement` can return `noValue` while the app reports a focused
window. A frontmost process alone cannot distinguish a window from a panel.

[FocusResolver](../Input%20Source%20Pro/Models/FocusResolver.swift) calls
[OrdinaryWindowFocus](../Input%20Source%20Pro/Models/OrdinaryWindowFocus.swift)
at activation and again before selecting an input source. This fallback
requires both empty replies and current Accessibility permission.

1. Check that the same regular app is visible, active and in front. Supported
   browsers and floating panels use their own paths.
2. [WindowApplicationFocus](https://github.com/Frankw618/WindowFocusKit/blob/1.1.0/Sources/WindowFocusKit/WindowFocus.swift)
   checks that the app also reports no focused element and rechecks the
   foreground and key window. InputFlow requires a standard, nonmodal,
   unminimized window that is also the main window.
3. Match the owner and unique bounds to the frontmost normal window in two
   on-screen window lists. Require the same window number. A conflicting panel,
   a floating window, a modal dialog or a popup in front blocks confirmation.
4. Read both system attributes again. A new owner, permission failure, recovered
   focus or expiration of the 60 ms budget invalidates this fallback.

The checks read window metadata only. [FocusRecoveryTests](../Tests/FocusRecoveryTests.swift)
cover conflicting replies, window replacement and cancellation before a write.

### Early panel exit

Some nonactivating panels finish fading before the two system AX focus
attributes change. [PanelExitObserver](../Input%20Source%20Pro/Models/PanelExitObserver.swift)
handles this transition for any already supported panel with the required
evidence. It cannot select a keyboard. It offers a host change to
[ApplicationVM](../Input%20Source%20Pro/Models/ApplicationVM.swift), which
uses its normal rule, browser, throttle and final authorization paths.

- Entry requires a transition from the previously active host to a different
  panel process while the host remains the workspace foreground app. The
  system application and focused text field must identify the panel. Both
  processes must confirm the expected windows. A unique visible WindowServer
  window must match the AX frame to within one point. A regular Bob or Eudic
  window is ineligible when it is itself the foreground app.
- [PanelWindowSnapshot](../Input%20Source%20Pro/Models/PanelWindowSnapshot.swift)
  reads only the owner, ID, bounds and opacity needed for this check. It
  tolerates the panel changing dimensions during an animation. The worker
  uses its own AX handles and returns immutable values. It rejects malformed
  metadata, duplicates and more than 64 on-screen windows for the panel PID.
  [LatestLookup](../Input%20Source%20Pro/Models/LatestLookup.swift) provides
  one active read and one replacement on a serial queue separate from the
  browser queue. No work is queued at idle.
- Entry gets at most five attempts. `AXWindowResized` has a separate
  subscription path so a resize cannot displace a focus notification or
  reset its timer. A burst gets at most four checks under a 480 ms deadline.
  The same WindowServer ID, originally at least 80% opaque, must still be
  identifiable. All reported windows of this process must now be at most
  2% opaque, the panel must have lost its own foreground state, and the
  frame must agree in two readings 40–180 ms apart. An unanswered or slow
  read breaks the sequence.
- Main-actor checks bind the AX identities. Acceptance and final selection
  revalidate those identities, the same geometry and the individual window's
  current opacity. Early authority lasts at most 80 ms from the start of
  the confirming read. An intervening resize, rule update, session or
  permission change, process replacement or manual input invalidates stale
  work. A pending new rule can still apply once ordinary focus is verified.
- Once the host is confirmed or 850 ms have elapsed, the observer drops
  AX window references and write authority. It keeps the process pair and
  original numeric window ID to filter late reports from the old panel.
  After 850 ms, only a verified fade of that same window can suppress a
  positive AX owner. Missing visibility data or a new translucent panel
  leaves ordinary focus handling in charge.
- An empty-window check can reuse evidence only from the current return.
  Every direct host confirmation retires that evidence. After AX returns,
  InputFlow checks the original one-second deadline again. Reopening the
  panel or a manual source change can cancel the pending selection.

See [PanelExitTests](../Tests/PanelExitTests.swift) for the production subscription,
verification and selection sequence with injected system inputs.

### Registration and browser observation

[AXObservationRetry](../Input%20Source%20Pro/Utilities/Accessibility/AXObservationRetry.swift)
keeps one scheduled attempt per failing connection. Delays are 0.1, 0.3, 0.8,
5, 15 and then 60 seconds. Permanent notification failures are excluded.
Successful registrations stay installed. The observer, application, window
discovery and window registrations have independent recovery paths.
[AXObservationSession](../Input%20Source%20Pro/Utilities/Accessibility/AXObservationSession.swift)
preserves a working window subscription during a temporary discovery failure.
[The AX adapter](../Input%20Source%20Pro/Utilities/Accessibility/NSRunningApplication+AXObservation.swift)
emits a distinct snapshot on initial success and recovery. A browser also
requests a snapshot after activation and before registration. These reads
bypass notification throttling.

[BrowserObservation](../Input%20Source%20Pro/Models/BrowserObservation.swift)
retains the application until cancellation and keeps AX registration on the
main run loop. Repeated workspace events refresh the existing subscription.
Only one page read runs on the serial worker and one replacement can wait.
Raw focus changes invalidate the preceding read before throttling. Repeated
title changes and creation or destruction of background windows share the
ongoing retry budget. Only evidence of focus movement advances the focus
revision. Cancellation drops the delivery
closure immediately, including its application and subscriber. The worker
constructs local AX handles and returns a URL and address-bar flag. Core Data
matching and selection run on the main actor. Every initial or delayed result
checks owner authority. Unknown page reads get a finite retry sequence without
re-registering AX. An address field with an available explicit default can
proceed before the page URL resolves. If the URL is still missing, the same
three short address checks can refresh the menu without a second selection.
Safari traversal skips the native `AXToolbar` subtree. Suggestions in that
subtree can otherwise consume the deadline before the active tab is visited.
A blocked title read yields to a newer sample. Two agreeing samples allow progress during a continuous title animation.
Transient rule lookup errors get two further AX and matcher checks. A verified
different URL reached by a title event starts its own lookup budget. A timer
alone cannot renew that budget. Resource-limit failures stop the lookup.
A stable sample may supply a default while another read is queued. Menu
writes and release of deferred page work wait for that newer read. A known
page field can transition to the address bar even while its URL is absent.
A failed field read alone is inconclusive. An independent manual change
during a read vetoes a delayed selection for the same field. Verification
clears that veto. A different window, rule edit or departure invalidates
outstanding work. No source is saved for a future visit.
See [browser observer lifetime tests](../CONTRIBUTING.md#browser-observation-lifetime).

[AppKind](../Input%20Source%20Pro/Utilities/AppKind.swift) represents either an
ordinary app or a browser context with URL, matched rule, address-bar focus and
lookup completeness. Unknown URL or lookup state remains a browser context. An
unresolved page must not fall through to unrelated app defaults.
The menu and newly attached subscribers receive the latest context before
deduplication. Continuous address editing produces one selection event. Only
an available explicit address-bar default can authorize a deferred request
across different URL metadata. A menu write checks the application instance
again and a website write also requires the same verified URL.

[BrowserURL](../Input%20Source%20Pro/Utilities/BrowserURL.swift) reads the top-level
web area through [WindowFocusKit](https://github.com/Frankw618/WindowFocusKit/blob/1.1.0/Sources/WindowFocusKit/BrowserApplication.swift),
whose traversal bounds nodes, depth, pending children and elapsed work.
Only `com.apple.Safari` and `com.google.Chrome` are eligible. Safari uses
the bounded web-area search. Chrome uses the focused window's `AXDocument`
because the first web area can belong to omnibox suggestions. Chrome can
request its web accessibility tree after opt-in. Its address detector checks
the omnibox class and an English or Simplified Chinese label. An
unreadable top-level URL is not replaced by an embedded frame's URL. Only explicit
internal new-tab URLs normalize to `.newtab`. Query strings and fragments remain
available to regex rules. Address-bar identification is browser-specific in
[Browser+AddressBar](../Input%20Source%20Pro/Utilities/Accessibility/Browser+AddressBar.swift).

## Input-source observation and reconciliation

[InputSourceVM](../Input%20Source%20Pro/Models/InputSourceVM.swift) reads the
current system source on a TIS change notification and a one-second heartbeat.
The reducer decides whether an observation qualifies for the bounded correction
described below. Selection requests leave the heartbeat running. Selection first
compares the requested source with a fresh actual source, avoiding redundant
system calls.

[InputSource](../Input%20Source%20Pro/Utilities/InputSource/InputSource.swift)
accepts a bare source ID or a complete source/mode pair. Both forms occur in
active rules. Live TIS records must provide an ID and source type. The US
layout has no mode, while an input-mode record such as Simplified Pinyin must
also provide a nonempty mode ID. An unreadable eligibility flag cannot
silently drop a selectable keyboard. A mode ID alone cannot select a
different provider. US and Simplified Pinyin have bundled icons. Other sources use their local TIS image.
[InputSourceSwitcher](../Input%20Source%20Pro/Utilities/InputSource/InputSourceSwitcher.swift)
resolves an enabled, selectable source with that identity and calls
`TISSelectInputSource`. A successful return means the system accepted the
request. An asynchronous input method may complete the switch later.

[InputSourceCoordinator](../Input%20Source%20Pro/Models/InputSourceCoordinator.swift)
connects context observations, rule lookup and input-source observations.
A [decision](../Input%20Source%20Pro/Models/PreferencesVM+KeyboardDecision.swift)
reads one lazy source-list snapshot per reducer action. The final write
resolves the live target again. Startup waits for a usable current ID and
uses the latest app and tab. Multi-selection shows the same resolved
keyboard for equivalent bare and complete IDs. Unavailable IDs stay distinct.

- [AutomaticContextGate](../Input%20Source%20Pro/Utilities/InputSource/AutomaticContextGate.swift)
  spaces automatic writes by at least 120 ms. Only a real TIS attempt consumes
  that interval. One pending action can wait for browser verification, including
  an unchanged page. A different context or manual choice supersedes it.
  A timer generation guards callbacks separately from the selection revision.
  An inconclusive AX or TIS read can retain the same request for four checks spaced
  80, 120, 200 and 320 ms apart, only within its original one-second budget.
  A page verification already in progress releases work on completion.
- [SourceReconciliationCore](../Input%20Source%20Pro/Utilities/InputSource/SourceReconciliationCore.swift)
  reads the outgoing source before evaluating a context. Up to ten unconfirmed
  targets retain their individual one-second attribution windows. Completion
  removes matching intents. A new external choice clears prior attribution.
  Context loss revokes action authority while retaining passive attribution up
  to expiry. A late completion cannot create an input-source rule.
- [SerializedActionRelay](../Input%20Source%20Pro/Utilities/InputSource/SerializedActionRelay.swift)
  delivers reentrant feedback only after publication of the prior decision.

A user selection can precede activation. InputFlow checks the owner before
treating a source change as manual during a browser read. Missing source IDs
or an incomplete source list can delay an eligible request within its
original deadline. An accepted request with an unchanged immediate readback
may still complete asynchronously and does not by itself justify another write.

A late completion can justify one corrective selection under the current rule
inside the original window. Pending newer work wins. A correction cannot
start a second correction. A separate single retry after 180 ms applies only to an
explicit busy or try-again rejection, with the original deadline and fresh
checks of the owner, applicability, target and actual source. A nonselectable
target, expired authorization, unknown error or accepted request does not
trigger this retry.

A queued correction carries an immutable identity ticket held by the reducer's
scan accumulator. Identical source samples preserve the ticket. Context or rule
events, other observed source changes, expiry and a dispatched attempt revoke it.
The complete action survives gate deferral, including the original deadline.
An immediate request and a resumed request both check the focus owner after
resolving the native target. The final source read and deadline check precede
recording an attempt and calling TIS. Timer delivery checks ownership before
attributing a changed source. A revoked owner cannot issue a write. A physical key event can still race
the native call, and the call itself can finish after its deadline.

TIS reports actual source state without a reliable physical-key origin. A manual
choice that exactly matches the old request's target inside its original window
is indistinguishable from that late completion. The chosen policy may therefore
override that manual choice once in favor of the current context's rule. Outside
the window, the old request cannot authorize a correction. Tests cover observable
ordering cases. Physical input needs separate verification.
The reducer's scan accumulator tracks active intents. A deduplicated snapshot
for the UI can omit an update to this state.

If the relay exceeds a queue or drain limit, it logs the fault and rejects
further actions until InputFlow restarts. Earlier effects remain in place. Deduplication compares both context and source only after observations
reach reconciliation. This pipeline runs on the main actor, including the TIS
call. The cursor monitor uses separate background queues.

## Rule precedence and default input sources

[KeyboardDecision](../Input%20Source%20Pro/Models/PreferencesVM+KeyboardDecision.swift)
uses the first available default in the following order.

1. Explicit browser address-bar default while the address bar has focus.
2. The selected website rule's available input source.
3. The application's available input source.
4. InputFlow's available global default input source.

If none applies, InputFlow leaves the current source unchanged. Blank
defaults permit inheritance. Outside the address bar, an unresolved page
blocks selection until verification. Build 28 removed the last-used input
source cache and its app and website overrides. The macOS document
preference operates independently of these defaults.

[BrowserRule](../Input%20Source%20Pro/Persistence/BrowserRule.swift) evaluates the
first enabled match in creation-time order, with stable tie-break fields shared
by runtime, UI and backups. An earlier matching suffix or regex takes priority
over a later exact domain match. A timeout or unavailable result stops the
lookup to preserve higher-priority rules. Regex compilation, caching and
matching have separate limits. `BrowserRuleLookupCache`
reuses a snapshot of committed rules in priority order, retaining values and
object IDs without keeping the managed objects alive. Matcher normalization is lazy within
the lookup budget. Pending Core Data edits return unavailable. Saves, rollback,
import and context invalidation clear the snapshot. Matching resolves a managed
object only after finding its ID. Domain normalization supports IDNA and canonical
IPv6 literals. IP-address suffix rules match only the same address.

## Persistence, edits and import boundaries

[PreferencesVM](../Input%20Source%20Pro/Models/PreferencesVM.swift) owns `Preferences`,
the `Main` persistent container and a runtime-rule-change publisher.
Global preferences use `UserDefaults`. App and browser rules use Core Data. A
`UserDefault` setter writes immediately while `PreferencesVM.update` changes its
draft, then the model publishes the new preferences value. A successful rule write
with actual persistent differences invalidates its matcher snapshot
before notifying runtime consumers to reevaluate the current context.
No-op edits still clear Core Data dirty state but do not publish a new rule revision.

Editors and menu actions use
[RuleStore](../Input%20Source%20Pro/Persistence/RuleStore.swift) through
`PreferencesVM.saveContext`. A mutation starts with a clean context and saves
as one unit or rolls back and reports the error. Browser creation, editing,
reenabling and menu updates share normalization/validation and duplicate handling.
Callers validate each operation. `performChanges` handles saving and rollback.
The menu updates an existing first match, or reuses/creates an exact-host rule
when there is no match. New automatic Domain samples store only the scheme,
host and explicit port. Editor examples remain user-controlled. Runtime matching
still receives the original URL. Existing samples are never rewritten at launch.

[InputFlowStorage](../Input%20Source%20Pro/Persistence/InputFlowStorage.swift)
opens InputFlow's own database at `~/Library/Application Support/InputFlow/Main.sqlite`.
Startup does not read or migrate the upstream app's database. Keep the bundle ID,
storage location, data model and internal Swift module stable. See
[Identity and storage](building.md#identity-and-storage).

[SettingsBackup](../Input%20Source%20Pro/Persistence/SettingsBackup.swift) handles
version-2 JSON and precise rule timestamps. [SettingsBackupIO](../Input%20Source%20Pro/Persistence/SettingsBackupIO.swift)
serializes bounded file reads, encoding, validation and writes away from the main
actor. [PreparedSettingsImport](../Input%20Source%20Pro/Persistence/SettingsBackupValidation.swift)
checks the projected post-import export with inherited preferences, materialized
booleans, current build metadata and precise dates. Only this checked snapshot
can reach [the commit boundary](../Input%20Source%20Pro/Persistence/SettingsBackupStore.swift).
Version 2 omits retired collections, the former recognition switch and duplicate
dates. It uses one list of enabled browser bundle identifiers and precise
Foundation reference intervals for rule dates. Unsupported versions fail before
confirmation. Omitted optional fields leave their current values unchanged.
The encoder tries compact JSON near the size limit and accounts for the
longer login Boolean even if the requested system change fails.

| Included in settings exports | Kept outside the backup |
| --- | --- |
| Application and browser rules, login request, global and address-bar defaults, browser enable switches | Menu visibility, diagnostics, cursor flag and restoration/reboot metadata, cursor recovery mode/history, OS permissions, previous-build marker |

[SettingsImportCoordinator](../Input%20Source%20Pro/Models/SettingsImportCoordinator.swift)
is the single user-facing import path for both Settings and
[AppURLAction](../Input%20Source%20Pro/System/AppURLAction.swift). It decodes and
validates, asks for replacement confirmation, then writes and reads back a valid
recovery backup before replacement. Rule and preference revisions are rechecked
after suspension points. [RecoveryBackupStore](../Input%20Source%20Pro/Persistence/RecoveryBackupStore.swift)
creates files exclusively, verifies their bytes and returns a receipt bound to
the file identity and content. Writing a marker changes the file timestamp.
After that write the worker checks the complete bytes again against the
captured file state. Right before replacement, a synchronous metadata
check verifies the path still names that regular file with the same owner,
link count, device, inode, size and change timestamp. This avoids reading the
whole file again on the main thread. Cancellation cleanup requires that same
receipt and a fresh byte verification.
A verified rollback marker distinguishes the single failed-save snapshot
from earlier committed recovery points, even after a relaunch. Only a committed
replacement may rotate earlier entries. Cleanup isolates eligible entries by
exclusive rename and verifies them again before unlinking a single file.
Rule replacement is one Core Data transaction. After saving, InputFlow applies
preferences and refreshes runtime rules. Login registration follows the database commit.
If registration fails, InputFlow reports a partial import and the recovery file
location. Committed rules remain in place because Core Data, `UserDefaults` and
Service Management do not share a transaction. Only the documented
`inputflow://import?path=...` endpoint is actionable. Duplicate paths and
embedded nulls are rejected. Extra flags cannot bypass confirmation. Backup retention and request/size limits are in
[Import and matching limits](building.md#import-and-matching-limits).

## Independent system and troubleshooting features

[LoginItemModel](../Input%20Source%20Pro/Models/LoginItemModel.swift) checks the
bundle identifier, the exact and resolved installation path and the test host
before obtaining `SMAppService.mainApp`. A status read from another copy can
redirect the login item. Startup, activation, wake, Settings, export and import
revision checks share this guard. An unavailable status blocks backup and
replacement. Only an explicit UI change or a confirmed import may request
registration or removal. There is no embedded login helper.

Menu-bar visibility is local presentation state. Hiding the item retains its
controller and all background services. Reopening InputFlow opens Settings, where
the user can restore visibility. The existing runtime and preference survive
reopening. Closing Settings, hiding the icon and disabling
login launch are independent actions.

Troubleshooting offers two independent cursor features.

| Feature | Owner and effect |
| --- | --- |
| System cursor flag workaround | [CursorLagFixService](../Input%20Source%20Pro/Models/CursorLagFixService.swift) makes an explicit administrator-authorized change to the machine-wide cursor feature flag, preserves restoration state and tracks the reboot requirement. It is not a process monitor. |
| Input Lag Recovery | [CursorServiceRecoveryModel](../Input%20Source%20Pro/Models/CursorServiceRecoveryModel.swift) stores its own local mode and forwards session events. [CursorServiceMonitor](../Input%20Source%20Pro/Utilities/CursorServiceMonitor.swift) owns serial control/native-work queues and coalesced UI delivery. [CursorServiceRecoveryPolicy](../Input%20Source%20Pro/Utilities/CursorServiceRecoveryPolicy.swift) is the pure confirmation/cooldown/recovery state machine. [CursorServiceSystem](../Input%20Source%20Pro/Utilities/CursorServiceSystem.swift) owns process identity, optional private responsiveness queries and the exact-PID signal boundary. |

Recovery does not call the input-source coordinator, change the selected source,
alter the cursor flag, or proactively launch the XPC service. It waits for macOS
to supply a healthy replacement when needed. Observation alone cannot authorize recovery. Monitoring continues during temporary
failures and rate limits. Another signal requires fresh confirmation. Typed issues
preserve the failing check stage and distinguish incomplete evidence from an
actual signal error. Unknown process identities never establish a unique target.

[CursorServiceImage](../Input%20Source%20Pro/Utilities/CursorServiceImage.swift)
handles a deleted unrelated executable conservatively. Stable BSD metadata,
a non-target command and the same nonzero image UUID on two reads must agree.
The image must differ from every architecture of the system executable. These
checks only exclude a non-target when the path lookup returns ENOENT.
[CursorServiceOperationGate](../Input%20Source%20Pro/Utilities/CursorServiceOperationGate.swift)
samples the monotonic clock under the final authorization lock. Mode changes
resynchronize the UI even when the diagnostic has not changed. Only live
dependencies configure the production recovery logger.

Normal completion, gate invalidation and deadlines settle each operation ticket
once using the complete signal outcome and actual execution time. Late callbacks
cannot authorize another signal, overwrite the settled error or charge a second
attempt. Signal history and unfinished recovery survive Off/On and session
transitions for the current app process. Verification deadlines restart after the
settling period. A signalled instance is not signalled again while it remains
present, and a failed replacement retry does not erase prior recovery evidence.

A blocked native operation keeps one worker occupied. The monitor cannot
spawn replacement workers. Settings distinguishes a long-blocked check from retryable errors
and shows the next eligible retry time without a countdown. Its local mode and
session-only diagnostics, like menu visibility and cursor-flag restoration
metadata, are excluded from settings exports. Parameters and verification limits
are centralized in [Cursor service recovery](building.md#cursor-service-recovery).

### Cursor recovery tests

Build 24 introduced 106 tests for the service recovery path. The suites
inject process observations, signal results and time. They do not stall or
terminate a running macOS service.

| Test suite | Cases | Example failure it covers |
| --- | ---: | --- |
| [Recovery policy](../Tests/CursorServiceRecoveryPolicyTests.swift) | 42 | Three rapid failures arrive before the four-second confirmation window. |
| [System adapter](../Tests/CursorServiceSystemTests.swift) | 28 | macOS reuses a PID or replaces a process during the final check. |
| [Monitor](../Tests/CursorServiceMonitorTests.swift) | 26 | A worker returns after cancellation or its deadline. |
| [Settings model](../Tests/CursorServiceRecoveryModelTests.swift) | 10 | An unsupported saved mode could accidentally enable recovery. |

The [README animation](images/input-lag-recovery.gif) shows the actual SwiftUI
panel driven by the recovery policy with a simulated hung process, exit and
responsive replacement. The [browser rules](images/browser-rules.png),
[rule editor](images/rule-editor.gif) and [general settings](images/general.png)
use an in-memory store, example domains and simulated permission and login state.

## Comparing with Beta 1175

InputFlow branches from [Input Source Pro Beta 1175](https://github.com/runjuu/InputSourcePro/tree/11e86641146b557c9725c88812fe6aa8bea2bb31).
The original commits are preserved. To inspect just the new recovery code and
tests, then the complete application diff, run the following from the root.

```sh
git log --oneline 11e8664..HEAD
git diff 11e8664 HEAD -- ':(glob)Input Source Pro/**/CursorService*.swift' 'Tests/CursorService*'
git diff 11e8664 HEAD -- "Input Source Pro" Tests
```

The first nine InputFlow commits retain their original file trees. Ten subsequent
commits reconstruct previously uncommitted work from source inventories for
builds 7–9 and 18–24. The build 18 commit includes the intervening work since
build 9. These commits record when the snapshots were assembled. Each pairs the
app, Xcode project, build scripts and tests from the same build.

Build 29 includes the changes since build 24. It moves shared window and
browser checks into [WindowFocusKit 1.1.0](https://github.com/Frankw618/WindowFocusKit/tree/1.1.0),
uses explicit defaults, and rechecks missing focus before applying an app
rule. InputFlow owns its switches, permissions and rule policy.

## Upstream compatibility versus active functionality

InputFlow retains application and website rules, default input sources,
login integration and settings backup. It has no runtime for upstream indicators,
caret helpers, global custom hotkeys, punctuation conversion, function-key mode
switching, advertising, launch analytics or the official updater. Selection uses
TIS directly without the separate CJKV, synthetic-shortcut and
temporary-focus-window workarounds.

The [Core Data model](../Input%20Source%20Pro/Persistence/Main.xcdatamodeld/Main.xcdatamodel/contents)
still contains `KeyboardConfig`, `HotKeyGroup` and retired fields such as
`hideIndicator`, `forceEnglishPunctuation` and `functionKeyModeRaw`. They preserve
store compatibility and do not authorize restoring those features. Rule imports
replace only active rule entities and leave retired entities untouched.
The pre-28 fields `doRestoreKeyboard`, `doNotRestoreKeyboard` and
`keyboardRestoreStrategyRaw` remain part of Core Data and version 2 rule
records for compatibility. Editing an input source leaves those values intact.
The optional `isRestorePreviouslyUsedInputSource` preference in older backups
is decoded but never applied or included in new exports.

`AppRule.removed` stays in the database model. Current rule deletion
deletes the object, and the active backup format omits that unused flag. Any existing `isDetectSpotlightLikeApp` preference is ignored and
left untouched for rollback.

## Where to change and verify a feature

| Change | Owning sources | Relevant isolated tests |
| --- | --- | --- |
| Startup, reopen or URL handling | [AppDelegate](../Input%20Source%20Pro/System/AppDelegate.swift), [AppURLAction](../Input%20Source%20Pro/System/AppURLAction.swift) | [TestHarnessTests](../Tests/TestHarnessTests.swift), [URLActivationSuppressionTests](../Tests/URLActivationSuppressionTests.swift), [AppURLActionTests](../Tests/AppURLActionTests.swift) |
| Settings lifetime, selections and picker menus | [PreferencesWindowController](../Input%20Source%20Pro/Controllers/PreferencesWindowController.swift), [NavigationVM](../Input%20Source%20Pro/Models/NavigationVM.swift), [PopUpButtonPicker](../Input%20Source%20Pro/UI/Components/PopUpButtonPicker.swift) | [PreferencesWindowLifecycleTests](../Tests/PreferencesWindowLifecycleTests.swift), [PopUpButtonPickerTests](../Tests/PopUpButtonPickerTests.swift) |
| Application/floating focus | [OrdinaryWindowFocus](../Input%20Source%20Pro/Models/OrdinaryWindowFocus.swift), [ApplicationVM](../Input%20Source%20Pro/Models/ApplicationVM.swift), [AX notification pipeline](../Input%20Source%20Pro/Models/FloatingApplicationObserver.swift), [AX registration](../Input%20Source%20Pro/Utilities/Accessibility/NSRunningApplication+AXObservation.swift) | [FocusRecoveryTests](../Tests/FocusRecoveryTests.swift), [ApplicationObservationTests](../Tests/ApplicationObservationTests.swift), [AXObservationTests](../Tests/AXObservationTests.swift), [SpotlightCompatibilityTests](../Tests/SpotlightCompatibilityTests.swift) |
| Early exit from floating panels | [PanelExitObserver](../Input%20Source%20Pro/Models/PanelExitObserver.swift), [PanelWindowSnapshot](../Input%20Source%20Pro/Models/PanelWindowSnapshot.swift), [FocusResolver](../Input%20Source%20Pro/Models/FocusResolver.swift) | [PanelExitTests](../Tests/PanelExitTests.swift), [FocusRecoveryTests](../Tests/FocusRecoveryTests.swift) |
| Browser support or address focus | [BrowserObservation](../Input%20Source%20Pro/Models/BrowserObservation.swift), [BrowserURL](../Input%20Source%20Pro/Utilities/BrowserURL.swift), [AppKind](../Input%20Source%20Pro/Utilities/AppKind.swift), [browser address detection](../Input%20Source%20Pro/Utilities/Accessibility/Browser+AddressBar.swift), [web-area traversal](https://github.com/Frankw618/WindowFocusKit/blob/1.1.0/Sources/WindowFocusKit/BrowserApplication.swift) | [BrowserURLTests](../Tests/BrowserURLTests.swift), [AppKindComparisonTests](../Tests/AppKindComparisonTests.swift), [WebAreaTraversalTests](../Tests/WebAreaTraversalTests.swift) |
| Switching timing or source identity | [Coordinator](../Input%20Source%20Pro/Models/InputSourceCoordinator.swift), [reconciliation core](../Input%20Source%20Pro/Utilities/InputSource/SourceReconciliationCore.swift), [InputSourceVM](../Input%20Source%20Pro/Models/InputSourceVM.swift), [InputSource](../Input%20Source%20Pro/Utilities/InputSource/InputSource.swift) | [SourceReconciliationTests](../Tests/SourceReconciliationTests.swift), [InputSourceDeduplicationTests](../Tests/InputSourceDeduplicationTests.swift) |
| Default precedence and writes | [BrowserRule](../Input%20Source%20Pro/Persistence/BrowserRule.swift), [RuleStore](../Input%20Source%20Pro/Persistence/RuleStore.swift), [KeyboardDecision](../Input%20Source%20Pro/Models/PreferencesVM+KeyboardDecision.swift) | [BrowserRuleSelectionTests](../Tests/BrowserRuleSelectionTests.swift), [BrowserRuleValidationTests](../Tests/BrowserRuleValidationTests.swift), [RuleStoreTests](../Tests/RuleStoreTests.swift), [KeyboardDecisionTests](../Tests/KeyboardDecisionTests.swift), [RuntimeRuleChangeNotifierTests](../Tests/RuntimeRuleChangeNotifierTests.swift) |
| Persistence or import/export | [RecoveryBackupStore](../Input%20Source%20Pro/Persistence/RecoveryBackupStore.swift), [InputFlowStorage](../Input%20Source%20Pro/Persistence/InputFlowStorage.swift), [SettingsBackup](../Input%20Source%20Pro/Persistence/SettingsBackup.swift), [SettingsImportCoordinator](../Input%20Source%20Pro/Models/SettingsImportCoordinator.swift) | [InputFlowStorageTests](../Tests/InputFlowStorageTests.swift), [SettingsBackupTests](../Tests/SettingsBackupTests.swift), [SettingsImportCoordinatorTests](../Tests/SettingsImportCoordinatorTests.swift) |
| Permission, login or local settings | [PermissionsVM](../Input%20Source%20Pro/Models/PermissionsVM.swift), [LoginItemModel](../Input%20Source%20Pro/Models/LoginItemModel.swift), [UserDefault](../Input%20Source%20Pro/Utilities/UserDefault.swift), [StatusItemController](../Input%20Source%20Pro/Controllers/StatusItemController.swift) | [PermissionsVMTests](../Tests/PermissionsVMTests.swift), [LoginItemModelTests](../Tests/LoginItemModelTests.swift), [UserDefaultTests](../Tests/UserDefaultTests.swift) plus UI observation for visibility and reopen behavior |
| Cursor flag | [CursorLagFixModel](../Input%20Source%20Pro/Models/CursorLagFixModel.swift) | [CursorLagFixTests](../Tests/CursorLagFixTests.swift) plus separate authorization and reboot checks |
| Cursor automatic recovery | [model](../Input%20Source%20Pro/Models/CursorServiceRecoveryModel.swift), [monitor](../Input%20Source%20Pro/Utilities/CursorServiceMonitor.swift), [policy](../Input%20Source%20Pro/Utilities/CursorServiceRecoveryPolicy.swift), [system adapter](../Input%20Source%20Pro/Utilities/CursorServiceSystem.swift) | [model](../Tests/CursorServiceRecoveryModelTests.swift), [monitor](../Tests/CursorServiceMonitorTests.swift), [policy](../Tests/CursorServiceRecoveryPolicyTests.swift), [system](../Tests/CursorServiceSystemTests.swift) tests |
| Diagnostics or retained resources | [InputSourceDiagnostics](../Input%20Source%20Pro/Utilities/Log/InputSourceDiagnostics.swift) and the owning cache/observer/queue | [DiagnosticLoggingTests in TestHarnessTests](../Tests/TestHarnessTests.swift) plus the owning subsystem's lifetime tests |

## Evidence and system limits

The injected tests verify policy and implementation boundaries without switching
the real input source, changing login registration, prompting for administrator
authorization or killing the real cursor service. They cannot establish behavior
for every browser/IME, user permission state, physical key sequence, login/reboot
or real cursor-service hang. Keep those observations and measured resource use
separate in the verification record for the build under review.

AX structure and private cursor APIs can change with macOS or browser updates.
AX traversal and regex deadlines can reject late results but cannot interrupt
synchronous framework calls. TIS selection remains
on the main thread. Cursor monitoring isolates its own native work but cannot
interrupt a permanently blocked native call, eliminate the final process-identity
check/signal race, or guarantee that terminating a system service has no visible
side effects. Diagnose those limits at their owning boundary instead of treating
unknown state as a successful match, a completed switch or a confirmed hang.
