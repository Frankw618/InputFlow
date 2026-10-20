# Input Source Pro — Personal

A local, automatic-switching-only customization of [Input Source Pro](https://github.com/runjuu/InputSourcePro), based on Beta 1175 (`11e86641146b557c9725c88812fe6aa8bea2bb31`).

## Features

- Choose input sources per application or website.
- Keep the existing website matching, address-bar defaults and remembered-source policies.
- Use the menu-bar icon to set the current application's or website's input source immediately.
- Keep Accessibility-based browser detection, CJKV switching compatibility, login launch, and settings import/export.

The personal build contains no on-screen input-source indicator, caret helper, custom global hotkeys, punctuation conversion, function-key switching, Refine promotion, launch analytics or official updater.

## Local build

Requires Xcode 27 or later and an existing Apple Development signing identity. Dependencies stay pinned by `Package.resolved`.

```sh
./scripts/build-personal.sh Debug test
./scripts/build-personal.sh Release
```

The signed app is produced at `build/Build/Products/Release/Input Source Pro.app`.
`./scripts/build-and-run.sh --verify` quits the running instance, builds and launches the local candidate. It uses the normal configuration directory; tests skip application startup and use isolated fixtures.

## Configuration compatibility

The original bundle identifier and Core Data schema are retained. Existing application and website rules remain usable. Retired settings are ignored. Schema-1 backups import only the supported settings and rules; exports retain empty legacy collections for format compatibility. Retired settings are not round-tripped.

The official updater is removed. To replace an installed build, quit it first and retain the original app plus a complete snapshot of its preference file and Application Support directory, including any SQLite WAL files. A different signing identity may require granting Accessibility again.

## Attribution and license

Original software by Runju Huang and Input Source Pro contributors. This private customization retains the [GPL-3.0 license](LICENSE) and source attribution. It is not an official upstream release.
