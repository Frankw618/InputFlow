# Verifying an InputFlow build

Use this checklist to evaluate a local build before installing it. The
[build commands](building.md#build-and-verification) leave the installed app
in place. The repository contains no automated publishing or notarization
workflow.

## Build 29 verification

On December 20, 2026, the signing-script checks and all 625 hosted tests passed on
Apple Silicon with macOS 27.3 and Xcode 27.3. The arm64 Release app passed strict
signature verification. Its GPL license and the WindowFocusKit 1.1.0 MIT notice
matched their source files. The documentation screens use example domains and
an in-memory store. These checks did not install the app or operate a live chat
window.

## Check the candidate

1. Record the commit, any local changes, the macOS and Xcode versions, and the
   test result. Build Release from the same source, project and locked packages.
2. Inspect the actual bundle. From the repository root, the default output can
   be checked with the following read-only commands.

   ```sh
   app=build/Build/Products/Release/InputFlow.app
   plutil -p "$app/Contents/Info.plist"
   lipo -archs "$app/Contents/MacOS/InputFlow"
   cmp LICENSE "$app/Contents/Resources/LICENSE"
   cmp build/packages/checkouts/WindowFocusKit/LICENSE "$app/Contents/Resources/WindowFocusKit/LICENSE"
   codesign --verify --deep --strict --verbose=2 "$app"
   codesign -d --verbose=4 --entitlements - "$app"
   ls -d "$app"/Contents/Resources/*.lproj
   ```

3. Confirm the bundle ID `com.frank.InputFlow`, expected version and build
   number, minimum macOS 27.0, a single arm64 slice, and English and Simplified
   Chinese resources. Verify the expected signer and Hardened Runtime. A
   Release build must not grant `com.apple.security.get-task-allow`.
4. If testing an archive, record its SHA-256 digest. Extract it separately,
   repeat the checks on the extracted bundle, and compare its contents,
   permissions and symlinks with the original.

Keep signing output, logs, backups and any validation records outside version
control. They can contain real names, certificate identifiers, application
history and website rules. A local signature check does not establish
notarization or acceptance on another Mac.

## Updating an existing installation

**Development and installed copies share the same data.** Before running a
candidate against existing rules, make a verified backup of the previous app,
[preferences and rule database](building.md#identity-and-storage). Keep them
together in a protected location. A settings export omits some local preferences.

- Quit InputFlow normally and let pending writes finish. Use a consistent
  SQLite backup, including any committed changes in the write-ahead log.
  Copying only `Main.sqlite` while it is active can lose recent changes.
- For changes to the store or backup format, rehearse restoration against a
  separate copy. Keep the previous app and its matching data available
  until the new version has been verified.
- If installing, place the verified bundle at `/Applications/InputFlow.app`.
  Keep one running copy. Check rules, preferences, Accessibility permission
  and login state against the original. Remove only temporary app copies
  created for this check, keeping the verified rollback archive.

## Login item verification

Only the installed copy may query or change `SMAppService.mainApp`. A status
query by a different copy can redirect the login item. When testing a
development build, compare the current user's `2.com.frank.InputFlow` entry
in `sfltool dumpbtm` before launch, while it runs and after cleanup. Check the
UUID, target URL and disposition. An absent or disabled entry should stay that
way. A temporary redirect is a failure even if the next launch repairs it.
Keep the system report private.

## Manual checks

Test only the features relevant to the change. Use disposable pages and
rules, preserve browser opt-ins and restore the original input source,
focus and diagnostic settings afterward. Read the actual system input source
after each transition and again after the one-second heartbeat. A successful
selection request can precede the actual switch.

### Spotlight smoke test

Start from an app with a different source. Open Spotlight and dismiss it
without typing. Check the source on entry and on return. Repeat with quick
reentry, then manually switch sources within a single Spotlight session.
A stale callback should not override the new choice. When measuring the
[early return](architecture.md#early-panel-exit), time the source change
independently of the Accessibility focus notification, which may arrive later.

### Browser switching smoke test

Use an opted-in browser with different page and address-bar defaults. Move
from a page field to the address bar and back using both keyboard and pointer.
Try **⌘L** followed by **⌘T** immediately, then repeat after waiting. The new
tab's menu should no longer show the previous site. On the original page
the menu should still identify the site while the address field is focused.
Close only the test tabs. Check Safari and Google Chrome independently.

### Default rules and recovery

- Check that a blank website rule permits the app default, then the global
  default. With no applicable rule, verify that InputFlow makes no selection.
  Distinguish any change made by macOS document switching from an InputFlow
  request. Importing a legacy backup must leave last-used switching disabled.
- With authorized test windows, verify a fixed rule on entry and after rapid
  switches. Include an ordinary app that reports empty AX focus when available.
  A dialog, a changed owner or a timeout must block the fallback.

- Leave automatic cursor recovery off for routine build checks. Tests with
  injected observations cover the policy. A healthy service or a simulated
  signal cannot demonstrate recovery from an actual stall.
- Record which cases were automated, observed on hardware or left untested.
  Keep sleep, login, reboot, real keyboard events and administrator-authorized
  system changes separate from normal switching tests.

For implementation details, see [architecture](architecture.md). For test
isolation and contribution guidelines, see [CONTRIBUTING.md](../CONTRIBUTING.md).
