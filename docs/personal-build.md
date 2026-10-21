# InputFlow local build and migration

InputFlow is an independent private customization of upstream Input Source
Pro Beta 1175 (`11e86641146b557c9725c88812fe6aa8bea2bb31`). The internal Xcode
project, scheme and Swift module retain their upstream names to keep the existing
Core Data model readable; the installed application is InputFlow.

## Identity and storage

- App: `/Applications/InputFlow.app`
- Bundle identifier: `com.frank.InputFlow`
- Preferences: `~/Library/Preferences/com.frank.InputFlow.plist`
- Database: `~/Library/Application Support/InputFlow/Main.sqlite`
- URL scheme: `inputflow://import?path=/absolute/path/to/settings.json`
- Diagnostic logs: `~/Library/Logs/InputFlow/`

The first launch opens the old `Input Source Pro/Main.sqlite` store read-only.
Only app and browser rules are copied, including selected input sources, matching
patterns, enabled/disabled state, rule ordering and per-rule restore policy.
No global preferences or retired-feature data are copied. New defaults apply to
global restore policy, Enhanced Mode and browser enable switches. Login launch
reflects the existing system registration and is never changed at startup.

A successful save records a one-time marker. An existing InputFlow rule set is
preserved even if the legacy store remains available. A migration failure leaves
the legacy data intact and stops normal startup with an error. The old application
and data must be removed only after verifying the new rule content and keeping a
rules-only export.

## Build and verification

```sh
./scripts/build-personal.sh Debug test
./scripts/build-personal.sh Release
```

The script uses an existing Apple Development identity, selected by its unambiguous
certificate hash. By default it reuses the installed InputFlow certificate;
`INPUTFLOW_SIGNING_IDENTITY` can explicitly choose another existing certificate.
It never provisions an account or creates a certificate. macOS 13 or later is
required. Login launch uses `SMAppService.mainApp` directly; its system status is
the source of truth and no helper application is embedded.

`./scripts/build-and-run.sh --verify` builds successfully before quitting the
running InputFlow instance. It launches against normal InputFlow storage. XCTest
suppresses normal application startup; migration tests use in-memory and temporary
SQLite stores. Tests do not open the user’s live configuration.

The native `InputFlow.icon` is compiled by Xcode's Icon Composer pipeline. Keep its
SVG layers and icon.json in source; system-generated icon renditions are build
artifacts. The original indicator resources and updater frameworks are absent.

The menu bar keeps the original Input Source Pro icon and standard item width.
General → System → Hide Menu Bar Icon hides only the icon; automatic switching
continues. Reopen InputFlow from Spotlight or Applications to return to Settings
and show it again. Visibility is a local preference and is not included in
settings backups.

## Troubleshooting

The optional typing/cursor-lag workaround controls macOS's machine-wide
`redesigned_text_cursor.Enabled` feature flag. Enabling it requires administrator
authorization and a restart; its effect depends on the macOS version. InputFlow
does not change the flag on launch or during tests. Disabling the workaround
restores the value recorded before enabling it, or removes the override when no
earlier value is known. The restoration snapshot stays in local InputFlow
preferences and is excluded from settings exports.

If a command fails after the cursor flag may have changed, the error remains
visible and the restart reminder is retained through status refresh and app
relaunch. A confirmed system reboot clears that reminder. Cancellation and
rejected writes do not create a new reminder.

Input-source switching uses the normal system selection API. The separate CJKV
workarounds, synthetic shortcut events, and temporary focus window are removed.
Existing backups may contain their old preference keys; importing them does not
reactivate those features.

## Private delivery

No push, public fork, release or notarization workflow is used. Preserve source
commits and the verified signed application. Application archives should be
extracted and signature-checked before uncompressed duplicate app bundles are
removed. Keeping only the installed app uncompressed avoids ambiguous app lookup.

A fresh InputFlow identity needs its own Accessibility authorization. Enable the
required browser in Browser Rules after granting it. Login/reboot, physical
keyboard behavior and system appearance checks should be recorded separately from
automated tests.
