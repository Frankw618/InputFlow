# InputFlow repository guidelines

## Identity and scope

This is a private customization of Input Source Pro. Keep changes local unless
Frank explicitly requests publication or a remote operation. Preserve GPL-3.0
attribution. The internal Xcode project/scheme and Swift module retain their
upstream names for Core Data compatibility; the installed product is InputFlow.
Preserve its bundle ID, storage location and existing valid rules during updates.

## Development

- Swift files use four-space indentation and existing Swift API conventions.
- Type/file names use `UpperCamelCase`; extensions use `Type+Feature.swift`.
- Keep changes focused; avoid formatting-only rewrites or new unused abstractions.
- Use conventional commit messages and descriptive branch names.
- Source lives in `Input Source Pro/`; tests live in `Tests/`.
- For build/signing/storage details, read [personal-build.md](docs/personal-build.md).
- Use `./scripts/build-personal.sh Debug test` and `./scripts/build-personal.sh Release`.
  The shared Xcode scheme remains `Input Source Pro`.

## Test and data boundaries

XCTest uses the application as its host, so startup and callback isolation must
remain intact. Tests use in-memory/temporary stores, injected system services and
isolated preferences. They must not switch the real input source, register login
items, request administrator authorization or alter the system cursor flag.
Keep regression assertions for automatic switching when removing optional features.

Rule edits use the shared validation and save boundary. Imports require explicit
confirmation and a verified recovery backup before replacement. Preserve the
version-1 backup contract and Core Data compatibility fields; those fields do not
authorize restoring retired runtime features.

## Local delivery

For installation or packaging, follow [releases.md](docs/releases.md). Record the
actual source, version, test result, signature and archive checks. Verify current
rules and preferences before and after replacement. Keep automated checks separate
from real permission, login, keyboard and reboot observations. Retain only the
installed app uncompressed after verification to avoid ambiguous app resolution.

Public distribution is outside the current scope. If explicitly requested later,
show draft release notes in chat and obtain wording approval before saving or
publishing them. Stable publication must push `main` and its version tag atomically.
