# Contributing to InputFlow

InputFlow is a macOS menu-bar app derived from Input Source Pro. Preserve
[GPL-3.0](LICENSE) attribution, the installed app's identity and existing
rules. Keep a change focused on one behavior and include a regression test
when the behavior can be exercised in isolation.

## Read in this order

1. [Repository guidelines](AGENTS.md) cover scope, conventions and authorization.
2. [Architecture](docs/architecture.md) maps the event flow, source files and tests.
3. [Building and running](docs/building.md) covers requirements, signing, storage
   and operating limits.
4. [Delivery checks](docs/releases.md) cover local installation, rollback and
   archive verification.

Update the relevant guide when the behavior changes. Keep logs, databases,
settings exports, personal signing information and local verification records
out of the repository.

## Target and maintenance policy

Build for Apple Silicon on macOS 27 or later. Maintain English and Simplified
Chinese resources. Only stable Safari and Google Chrome support website and
address-bar rules. Preserve each browser's independent opt-in. Other browsers
use application rules.

Check existing source IDs, stored rules and callers before simplifying a fallback.
Both a bare source ID and a source/mode pair can identify a valid rule. Preserve
both Spotlight aliases. Recheck platform assumptions after major OS upgrades.
Handle unavailable interfaces conservatively and keep the signing, Core Data
and cursor-service identity checks intact.

## Change and verification workflow

Inspect the working tree and affected code first. Follow the existing Swift
naming conventions and four-space indentation. Protect switching behavior and
user data before optimizing latency or resource use. Measure any performance
claims on the build under review.

The app and test targets use complete Swift concurrency checks. Use the
[build guide](docs/building.md#build-and-verification) to prepare a local
signing identity and the pinned Swift packages. From the repository root, run
the signing-script checks, hosted tests and Release build in order.

```sh
bash Tests/BuildPersonalTests.sh
./scripts/build-personal.sh Debug test
./scripts/build-personal.sh Release
```

The shared Xcode scheme is `Input Source Pro`. Keep both targets free of warnings.
Use the suites below while developing, then run the full checks before delivery.
For a visual change, also inspect the UI in an authorized environment.

| Area | Test entry points |
| --- | --- |
| Input-source selection and reconciliation | [SourceReconciliationTests](Tests/SourceReconciliationTests.swift), [InputSourceDeduplicationTests](Tests/InputSourceDeduplicationTests.swift), [InputSourceIconTests](Tests/InputSourceIconTests.swift) |
| Focus and floating windows | [FocusRecoveryTests](Tests/FocusRecoveryTests.swift), [PanelExitTests](Tests/PanelExitTests.swift), [ApplicationObservationTests](Tests/ApplicationObservationTests.swift), [SpotlightCompatibilityTests](Tests/SpotlightCompatibilityTests.swift) |
| Accessibility and browser observation | [AXObservationTests](Tests/AXObservationTests.swift), [WebAreaTraversalTests](Tests/WebAreaTraversalTests.swift), [AppKindComparisonTests](Tests/AppKindComparisonTests.swift), [BrowserURLTests](Tests/BrowserURLTests.swift) |
| Browser rules | [BrowserRuleSelectionTests](Tests/BrowserRuleSelectionTests.swift), [BrowserRuleValidationTests](Tests/BrowserRuleValidationTests.swift) |
| Default precedence and legacy backup fields | [KeyboardDecisionTests](Tests/KeyboardDecisionTests.swift), [SettingsBackupTests](Tests/SettingsBackupTests.swift) |
| Persistence | [RuleStoreTests](Tests/RuleStoreTests.swift), [InputFlowStorageTests](Tests/InputFlowStorageTests.swift) |
| Backup and replacement | [SettingsBackupTests](Tests/SettingsBackupTests.swift), [SettingsImportCoordinatorTests](Tests/SettingsImportCoordinatorTests.swift) |
| URL actions and app callbacks | [AppURLActionTests](Tests/AppURLActionTests.swift), [URLActivationSuppressionTests](Tests/URLActivationSuppressionTests.swift) |
| Settings windows and menus | [PreferencesWindowLifecycleTests](Tests/PreferencesWindowLifecycleTests.swift), [PopUpButtonPickerTests](Tests/PopUpButtonPickerTests.swift) |
| Preferences and rule notifications | [UserDefaultTests](Tests/UserDefaultTests.swift), [RuntimeRuleChangeNotifierTests](Tests/RuntimeRuleChangeNotifierTests.swift) |
| Permissions and login | [PermissionsVMTests](Tests/PermissionsVMTests.swift), [LoginItemModelTests](Tests/LoginItemModelTests.swift) |
| System cursor feature flag | [CursorLagFixTests](Tests/CursorLagFixTests.swift) |
| Cursor service recovery | [CursorServiceRecoveryPolicyTests](Tests/CursorServiceRecoveryPolicyTests.swift), [CursorServiceSystemTests](Tests/CursorServiceSystemTests.swift), [CursorServiceMonitorTests](Tests/CursorServiceMonitorTests.swift), [CursorServiceRecoveryModelTests](Tests/CursorServiceRecoveryModelTests.swift) |
| Test-host isolation and diagnostics | [TestHarnessTests](Tests/TestHarnessTests.swift) |

The app consumes [WindowFocusKit](https://github.com/Frankw618/WindowFocusKit) through Xcode. When updating it,
review the package requirement and `Package.resolved` together. Compare
[the bundled notice](ThirdParty/WindowFocusKit/LICENSE) with that revision.
Verify a fresh clone without a sibling package directory.

### Floating applications and browser reads

Exercise the complete path from observation through focus resolution to
selection. Use injected Accessibility (AX) and Text Input Sources (TIS) events
to cover the following cases.

- Verify [ordinary window recovery](docs/architecture.md#ordinary-window-verification)
  on activation and immediately before a write. Cover a missing AX element,
  an obscured or replaced window, two windows with identical frames and a
  late change of foreground app. Preserve positive and conflicting answers.
- Simulate registration failure and recovery without a new AX event. Exercise
  unchanged source IDs, heartbeat-only transitions, temporary AX errors, a
  reordered workspace list and a missed departure followed by a new window.
  Repeated checks in one session must preserve a manual choice. Keep ordinary
  frontmost windows usable without AX, even in applications that own panels.
- For [early panel exit](docs/architecture.md#early-panel-exit), vary window
  identity, geometry, opacity and resize events. Include a second visible window,
  an actual focus change during animation and rapid reentry in both AX/TIS
  event orders. Check that a confirmed host retires the previous panel even if
  a browser read sees it first. A new translucent window or missing visibility
  data must leave the regular AX path available after the ambiguity interval.
- Interleave a rule edit with an outstanding read and a deferred selection.
  Check both focus validations around native target resolution. Simulate a
  timer firing before a workspace notification and a partial TIS list with
  missing eligibility or input-mode data. Verify cancellation when a worker
  is blocked and after a timer callback has been retained.
- Exercise a page read recovering without another AX event, continuous title
  updates and two agreeing reads while a newer tab is queued. Check menu URL
  freshness separately from selection counts. Include manual changes across
  page and address-bar boundaries, a failed rule lookup and a missing final
  TIS sample during cancellation.

### Settings imports

Use in-memory or temporary stores and synthetic URLs. Cover compact inputs that
grow beyond 10 MiB on re-export, both possible login values, and compact and
pretty-printed JSON at the size limit. Reject unsupported versions before
confirmation. Opening a store or starting the test host must leave samples intact.

Verify cancellation before and after backup verification, concurrent edits,
links, replaced files, a full backup directory and repeated save failures.
Preserve older backup formats and earlier recovery points. Only a committed
replacement may rotate the current set of backups. Verify how the UI reports
a login change that fails after the database commit.

### Browser observation lifetime

A Safari address-bar regression showed why it matters who retains the application.
When observer startup was deferred, the caller could release a temporary
`NSRunningApplication` before a weak lookup ran. That lost both the initial
context and later focus changes. A separate cancellation path also left the
upstream observer running.

Exercise the production publisher with injected system effects. Create the
publisher before subscribing, release the caller's application, then verify
startup and retries. Cancel before startup and after registration. Verify that
replacement and cancellation release both the observer and the retained
application. Keep observers on their owning run loop and page reads on the
bounded worker. Report authorized Safari observations separately from these tests.

### Switching policy and process lifetime

- Check address-bar, website, app and global defaults, including blank values,
  a temporarily incomplete source list and a website whose rule lookup is
  unfinished. Confirm that a manual choice during the lookup cancels stale work.
- Verify the one-second correction deadline and the single-attempt limit.
  A late automatic selection can match a manual choice of the same target.
  Cover newer requests, a change of owner and expiration during resolution.
- A busy response can permit one retry. An accepted request with a delayed
  readback must not start another selection. A terminated owner, cancellation
  or an edited rule invalidates the old request.
- Import older version 2 backups with per-rule Restore fields. Verify that
  valid rules round-trip, defaults still apply and the retired preference
  stays out of new exports. Invalidate browser lookups before publishing edits.

## Keep system effects outside tests

XCTest uses the application as its host. Preserve the startup and callback
guards in [AppDelegate](Input%20Source%20Pro/System/AppDelegate.swift) and the
menu guard in [main.swift](Input%20Source%20Pro/System/main.swift). Keep live
service creation, store access and observer registration behind those guards.

Inject input-source selection, AX observation, login registration, privileged
commands, process discovery and termination, clocks and scheduling. Use
isolated `UserDefaults` suites and temporary or in-memory stores. Tests must
never switch the real input source, register login items, request administrator
authorization, terminate real system processes or alter the system cursor flag.
Release observers, subscriptions and retained work during teardown and remove
temporary storage.

- `CursorLagFixModel` controls the system cursor feature flag. Exercise writes,
  restoration and partial failures through temporary plists and injected runners.
- `CursorServiceRecoveryModel` controls process monitoring. Inject observations,
  process identities, signal outcomes and time. Keep the production monitor
  inactive during hosted tests.

Record a stored flag separately from the behavior after reboot. Distinguish
a signal result from a verified service recovery and symbol availability from
observed behavior.

## Diagnose with the appropriate log

[InputSourceDiagnostics](Input%20Source%20Pro/Utilities/Log/InputSourceDiagnostics.swift)
decides whether to write files on first access. The first applicable rule wins.

1. Hosted XCTest always disables production file diagnostics.
2. If the launch environment includes `ISP_INPUT_SOURCE_DIAGNOSTICS`, only
   `1` enables them. The legacy variable name is intentional.
3. A Boolean `InputSourceDiagnosticsEnabled` preference overrides the build default.
4. Debug defaults to enabled and Release defaults to disabled.

Use one running copy and record the time and focused app when reproducing an
issue. The active and previous files are `input-source.log` and
`input-source-previous.log` in `~/Library/Logs/InputFlow/`. Session headers map
uptime to wall-clock time. The logs include application and input-source
identifiers, focus events and switch outcomes. Keep editor text, keystrokes,
browser URLs, window titles and raw AX values out of these logs. Redact
personal identifiers before sharing a short excerpt. The writer refuses links
and rotates only regular files. See [diagnostic limits](docs/building.md#diagnostics-and-resource-limits).

Cursor recovery uses unified logging under subsystem `com.frank.InputFlow`
and category `CursorRecovery`. Its logger records signals, structured failures,
retries, rate limits, blocked checks and confirmed replacements independently
of file diagnostics and the system cursor flag. Healthy polling produces no
repeated updates. Injected recovery services omit the production logger.

## Design for a long-running menu-bar application

Identify the owner, growth limits and cleanup path of each cache, queue,
observer, timer and retained selection. Bound both item counts and payload sizes.
Log rotation alone leaves pending writes unbounded. Keep durable rules separate
from transient source observations and pending selection attempts.

Keep blocking work off the UI thread where the framework allows it. TIS
selection stays on the main thread. The recovery monitor runs independently.
Avoid overlapping polls and unbounded retries. Exercise overflow, cancellation,
late callbacks, release and reuse after cleanup. A deadline can reject a late
result even if the native call continues to run.

## Local execution and delivery boundaries

A build alone leaves the installed app untouched. `./scripts/build-and-run.sh --verify`
quits the running copy after a successful build and launches a development copy
against normal InputFlow storage. Obtain authorization before launching it,
downloading dependencies, changing a system setting, experimenting with real
process termination or replacing an installed app.

When reporting a change, identify the source revision, list the checks run and
state which live behaviors remain unverified. For a local installation, also
record the actual bundle, signature and preservation of existing rules and
preferences. Follow the [delivery guide](docs/releases.md) for rollback and
archive checks. Keep local evidence in the ignored `dist/validation/` directory.
Public releases and remote operations require separate approval under the
[repository guidelines](AGENTS.md#publication).
