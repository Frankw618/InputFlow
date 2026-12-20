# Build and run InputFlow

InputFlow targets Apple Silicon Macs running macOS 27 or later. Use Xcode 27
or later with an existing Apple Development signing identity. The app includes
English and Simplified Chinese.

The Xcode project, shared scheme and Swift module keep the name
`Input Source Pro` for Core Data compatibility. The product is `InputFlow.app`.
For the implementation, see the [architecture guide](architecture.md).
For an update to an existing installation, see the [verification checklist](releases.md).

- [Build and verification](#build-and-verification)
- [Identity and storage](#identity-and-storage)
- [Permissions and app presentation](#permissions-and-app-presentation)
- [Switching behavior](#switching-behavior)
- [Import and matching limits](#import-and-matching-limits)
- [System cursor feature-flag workaround](#system-cursor-feature-flag-workaround)
- [Cursor service recovery](#cursor-service-recovery)
- [Diagnostics and resource limits](#diagnostics-and-resource-limits)

## Build and verification

Run these commands from the repository root.

```sh
bash Tests/BuildPersonalTests.sh
./scripts/build-personal.sh Debug test
./scripts/build-personal.sh Release
```

1. The shell test checks certificate selection and temporary file cleanup with
   stand-ins for Keychain, code signing and Xcode.
2. Debug runs hosted XCTest. The test host skips production startup. Tests use
   temporary or in-memory stores and injected services.
3. Release builds a signed arm64 app at
   `build/Build/Products/Release/InputFlow.app`. These commands leave
   `/Applications` unchanged.

[Package.resolved](../Input%20Source%20Pro.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved)
pins AXSwift, CombineExt and [WindowFocusKit 1.1.0](https://github.com/Frankw618/WindowFocusKit/tree/1.1.0).
A first build may download these revisions. Xcode compiles the package into
InputFlow. Each app manages its own Accessibility access and runs independently.
The [build script](../scripts/build-personal.sh) skips package updates.
`INPUTFLOW_DERIVED_DATA_PATH` overrides the derived data location. Swift packages
remain under `build/packages/`.

### Selecting a signing identity

If you already have InputFlow in `/Applications`, the script tries to reuse
its signing certificate. On a first build it selects the first available
Apple Development identity. It stops if the selected identity is unavailable.
The script never creates a certificate or provisions an account.

To choose a different local identity, use the 40-character certificate hash
from the first command. Keep the output local because it can identify you.

```sh
security find-identity -v -p codesigning
INPUTFLOW_SIGNING_IDENTITY='<certificate-hash>' ./scripts/build-personal.sh Release
```

### Running a development build

> [!WARNING]
> `./scripts/build-and-run.sh --verify` builds Release, asks a running
> InputFlow to quit, then launches the build against your **normal settings
> and rules**. It can switch your actual input source. Use the Debug test
> command above for isolated checks.

The script checks whether an InputFlow process is running after one second.
It cannot confirm which features work. Use one running copy at a time.
For Launch at Login and settings import or export, use the installed app.

## Identity and storage

| Item | Location or identifier |
| --- | --- |
| Installation | `/Applications/InputFlow.app` |
| Bundle ID | `com.frank.InputFlow` |
| Preferences | `~/Library/Preferences/com.frank.InputFlow.plist` |
| Rule database | `~/Library/Application Support/InputFlow/Main.sqlite` |
| Recovery backups | `~/Library/Application Support/InputFlow/Backups/` |
| Diagnostic files | `~/Library/Logs/InputFlow/` |
| Import URL | `inputflow://import?path=/absolute/path/to/settings.json` |

InputFlow opens only its own store. A new installation does not automatically
migrate rules from Input Source Pro. If the store fails to load, startup stops
before switching begins. The URL scheme uses the same confirmation and backup
checks as a settings import.

The installed app checks the login item at startup and respects changes made
in System Settings. Even a status query by another copy can redirect the
login item. [LoginItemModel](../Input%20Source%20Pro/Models/LoginItemModel.swift)
checks the bundle ID and both the literal and resolved installation paths
before accessing Service Management. Test hosts and development copies skip
the service. An unavailable status blocks both settings import and export.

## Permissions and app presentation

- **App rules** work without Accessibility access.
- **Floating panels** such as Spotlight use Accessibility while permission is
  active. Revoking access stops observation. A different signing identity may
  require a fresh grant.
- **Website and address-bar rules** require Accessibility plus a separate
  opt-in under Browser Rules for each supported browser. Only stable Safari
  and Google Chrome support this. Other browsers follow app rules.
- **Hide Menu Bar Icon** under General → System leaves automatic switching
  active. Reopen InputFlow from Spotlight or Applications, then turn this
  setting off to restore the icon. Closing Settings releases the SwiftUI
  content while the background services continue.

## Switching behavior

InputFlow selects enabled input sources through `TISSelectInputSource`.
Once focus is verified, it checks these defaults in order.

1. The address-bar setting while the address bar has focus.
2. The first matching enabled website rule.
3. The application rule.
4. The global default.

A blank choice lets InputFlow check the next applicable default. If none is
available, the current input source stays active. When the page is unresolved,
InputFlow defers automatic page switching. A configured address-bar source can
still take effect.

Since build 28, InputFlow has no last-used input source cache. Existing app
and website defaults remain in place. To use macOS document switching for
an app, leave any applicable InputFlow defaults blank, including the global
default. For example, a global U.S. default can override the source macOS
selected for a document. InputFlow never changes the macOS preference.

Version 2 imports still accept the legacy Restore fields. They cannot enable
history or change the order above. See [compatibility](architecture.md#upstream-compatibility-versus-active-functionality).

### Focus and timing

If both system focus attributes return `noValue`, InputFlow can check the
foreground app’s main and focused windows against the visible window list.
A conflicting floating panel or an ambiguous match blocks this path. See
[ordinary window verification](architecture.md#ordinary-window-verification).

Automatic selections are spaced at least 120 ms apart. Pending work rechecks
focus and the current source. A change of owner, rule, verified window or
manual source cancels stale work. An uncertain reading permits up to four
additional checks within the original one-second deadline. A busy or
try-again result permits one guarded retry.

One edge case involves an accepted request that completes after focus moves.
InputFlow can correct it once within the original second. macOS can report
an identical manual choice in the same way, so the correction can override
that choice once. See [input-source reconciliation](architecture.md#input-source-observation-and-reconciliation).

When a panel fades before Accessibility reports its departure, InputFlow can
apply the host rule after verifying the host and observing the
same panel fade twice. If the window evidence is inconclusive, it waits for
normal focus confirmation. This check neither activates a window nor captures
a screenshot. See [early panel exit](architecture.md#early-panel-exit).

## Import and matching limits

Settings use version 2 JSON. Imports accept regular files up to 10 MiB and
reject symlinks and unsupported versions. The same size limit applies to
exports. InputFlow checks that the resulting settings can be exported and
read back. Before replacing rules it asks for confirmation and verifies a
recovery backup. If relevant settings change or the verified file changes
during preparation, replacement stops.

A successful replacement keeps the current recovery snapshot and up to nine
previous verified files. A failed database save can retain one extra snapshot.
Cleanup skips files whose ownership or contents cannot be verified, so the
directory can contain more than ten files. A login update can fail **after**
the database commit. In that case the imported rules remain and the app reports
the recovery location.

Keep backups private. Automatically generated Domain samples keep the scheme,
host and explicit port. Manually entered samples and older backups may contain
complete URLs, including query strings. Settings exports omit menu visibility,
the cursor-service mode and the system cursor restoration snapshot.

| Resource | Limit and behavior |
| --- | --- |
| Import URL queue | 16 pending URLs, 32 requests per drain and 16 KiB per request. Duplicate pending URLs are coalesced. |
| Regular expressions | 16 KiB per pattern, 64 KiB per matching input and 128 cached expressions. These limits cannot bound the system compiler's execution time. |
| Rule ordering | First enabled match in creation order. An unresolved higher-priority match stops the lookup. |
| IP address suffix rules | Only an exact address matches. IPv6 addresses are normalized. |

## System cursor feature-flag workaround

**Fix Typing/Cursor Lag** changes the machine-wide macOS
`redesigned_text_cursor.Enabled` flag. This optional action requires
administrator authorization and a restart. Its effect varies by system
version. Launching InputFlow or running tests does not change the flag.

Disabling the workaround restores the saved original value or removes the
override if there was no recorded value. Keep the local preferences until
you have restored the flag. If a command fails after a possible write, the
restart reminder survives relaunch until InputFlow confirms a reboot.

## Cursor service recovery

**Input Lag Recovery** in Troubleshooting is independent of the machine-wide
cursor flag. It has three modes.

| Mode | Effect |
| --- | --- |
| Off (default) | No monitoring or pending recovery. |
| Monitor Only | Reports the observed state without sending a signal. |
| Automatic Recovery | Can send `SIGKILL` to a verified, persistently unresponsive instance of the current user's `CursorUIViewService`. |

The detector uses optional private macOS interfaces, including
`CGSEventIsAppUnresponsive`, and the deprecated `GetProcessForPID`. Recheck
behavior after system updates. Missing symbols, failed checks, duplicate
candidates and unknown identities block termination. The worker rechecks the
executable path, owner, PID, start time, uniqueness and responsiveness before
signalling. CPU and memory usage alone cannot trigger a reset.

| Policy | Setting |
| --- | --- |
| Settling after enable or resume | 15 seconds |
| Normal and suspected-stall polling | 5 seconds normally, 2 seconds during a suspected stall |
| Confirmation | Three consecutive unresponsive observations of the same instance spanning at least 4 seconds |
| Operation deadline | 1 second. A blocked native call holds the sole worker until it returns. Settings reports a blockage after 30 seconds. |
| Retry after temporary failures | 5, 15, then 60 seconds. A new attempt requires fresh confirmation. |
| Successful signals | At least 60 seconds apart, at most three in a rolling 10-minute window |

InputFlow waits for macOS to supply a replacement when needed. Only a new,
responsive instance confirms recovery. If the original remains after 30
seconds, monitoring continues without another signal to that instance.
Switching modes or sleeping preserves the signal budget for the running
InputFlow process. This feature does not select an input source.

[fcuvs](https://github.com/ktiays/fcuvs/blob/main/src/main.cc) and
[canaryd](https://github.com/ThaddeusJiang/canaryd) informed the detector
design. InputFlow implements its own checks and bundles neither tool.
See the [implementation and safeguards](architecture.md#independent-system-and-troubleshooting-features).

## Diagnostics and resource limits

Input-source file diagnostics default to on in Debug and off in Release.
Hosted XCTest disables them. `ISP_INPUT_SOURCE_DIAGNOSTICS=1` enables them
at launch and `0` disables them. The environment setting takes precedence
over the local `InputSourceDiagnosticsEnabled` preference.

The writer queues up to 256 records of 2 KiB each. It rotates
`input-source.log` and `input-source-previous.log` at 5 MiB per file.
File logs include application and input-source identifiers. Review and redact
logs before sharing them.

Cursor recovery uses macOS unified logging under the `com.frank.InputFlow`
subsystem and `CursorRecovery` category. It records transitions, structured
errors and recovery attempts independently of the file logging preference.
Unchanged healthy polls emit no messages.

Ordinary switching and heartbeat checks do not save keyboard history. Rule edits
and confirmed imports save to Core Data. SQLite manages the write-ahead log.
