# InputFlow

A private macOS utility that automatically switches input sources by application
or website. Built from [Input Source Pro](https://github.com/runjuu/InputSourcePro)
Beta 1175 (`11e86641146b557c9725c88812fe6aa8bea2bb31`).

## Features

- Application and website rules, including address-bar defaults and per-rule restore policies.
- A permanent menu-bar shortcut for the current application's or website's rule.
- Accessibility-based browser detection, CJKV switching compatibility, optional login launch and JSON backup.
- A native layered macOS icon with system-rendered glass and appearance variants.

InputFlow has no on-screen input-source indicator, caret helper, custom global
hotkeys, punctuation conversion, function-key switching, advertising, launch
analytics or official updater.

## Independent identity and rules migration

InputFlow uses bundle identifier `com.frank.InputFlow`, its own preferences,
and `~/Library/Application Support/InputFlow/Main.sqlite`. On first launch it
opens the existing Input Source Pro database read-only and copies only application
and website rule fields. Old preferences, appearance options, shortcuts and other
retired data are not migrated. Existing InputFlow rules are never overwritten.

Enable the browsers you want in Browser Rules and grant Accessibility to InputFlow.
Other settings start at their new defaults. See [local build and migration notes](docs/personal-build.md).

## Local build

Requires Xcode 27 or later and an existing Apple Development signing identity.
Package revisions stay pinned.

```sh
./scripts/build-personal.sh Debug test
./scripts/build-personal.sh Release
```

The signed app is produced at `build/Build/Products/Release/InputFlow.app`.
`./scripts/build-and-run.sh --verify` builds first, then quits and relaunches
InputFlow. Tests skip normal startup and use isolated fixtures.

## Attribution and license

Original software by Runju Huang and Input Source Pro contributors. InputFlow
retains the [GPL-3.0 license](LICENSE) and source attribution. It is a private
customization, not an official upstream release.
