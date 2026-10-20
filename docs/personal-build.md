# Personal automatic-switching build

This local customization starts at upstream Beta 1175, commit
`11e86641146b557c9725c88812fe6aa8bea2bb31`. The personal build number is 1176;
the numeric marketing version remains 2.12.0. Settings identify it as Personal.

## Behavior

Application rules, website rules, address-bar defaults, remembered input sources,
Accessibility browser detection, CJKV compatibility, login launch and settings
backup remain. The menu-bar icon is permanent and keeps the existing contextual
quick-rule menu. A recognized webpage gets a website menu; other contexts get
the current application menu.

The display indicator and caret helper are removed, together with custom global
hotkeys, punctuation conversion, function-key switching, promotion, feedback,
launch statistics and official updates. The system input-source shortcuts used
internally by the CJKV compatibility fix remain. No macOS cursor setting is changed.

The original bundle identifier, preference keys for retained features, and Core
Data model are unchanged. Retired database fields remain inert. Schema-1 JSON
imports ignore retired options, while exports include empty legacy collection
keys so upstream schema-1 readers can parse them. Only supported settings are
round-tripped.

## Build and verify

Use Xcode 27 or later and an existing Apple Development signing identity:

```sh
./scripts/build-personal.sh Debug test
./scripts/build-personal.sh Release
```

The script selects the first valid Apple Development identity, or accepts its
SHA-1 identifier through `ISP_SIGNING_IDENTITY`. It never creates a certificate
or changes account provisioning. Swift package revisions stay locked.

The app is in `build/Build/Products/Release/Input Source Pro.app`. The separate
`scripts/build-and-run.sh` entrypoint builds successfully before quitting the
running version, then launches the candidate against the normal configuration.
XCTest suppresses normal application startup; persistence tests use in-memory
stores and synthetic JSON rather than the user's settings.

## Installation and rollback

Before replacement, quit Input Source Pro normally and back up:

- `/Applications/Input Source Pro.app`
- `~/Library/Preferences/com.runjuu.Input-Source-Pro.plist`
- the entire `~/Library/Application Support/Input Source Pro/` directory,
  including any `Main.sqlite-wal` and `Main.sqlite-shm` files

Use the verified signed Release app. Keep the bundle identifier
`com.runjuu.Input-Source-Pro`, original app name and configuration location.
Accessibility may need to be granted again because the signing identity differs
from the upstream release. Enhanced Mode preferences are retained while awaiting
permission. Existing login-launch preferences are preserved.

For rollback, quit the personal app, restore the backed-up app, and restore its
matching configuration snapshot if necessary. Restoring configuration overwrites
rule edits made after that snapshot. Keep rollback material outside version control.
This project does not publish a release, push refs or use the upstream updater.
