# InputFlow repository guidelines

## Identity and scope

InputFlow is derived from [Input Source Pro](https://github.com/runjuu/InputSourcePro).
Preserve upstream attribution and the [GPL-3.0 license](LICENSE). The app ships
as InputFlow. The internal Xcode project, shared scheme and Swift module retain
the name `Input Source Pro` for Core Data compatibility. Preserve the bundle ID,
storage location and existing valid rules during updates.

Work locally by default. Obtain explicit authorization for remote operations,
including pushes, releases and uploads. Leave unrelated local changes intact.

## Supported environment

Target a single user's Apple Silicon Mac. Build the app and tests for arm64
with macOS 27 as the minimum. Keep English and Simplified Chinese resources.
Only stable Safari and Google Chrome participate in website and address-bar
observation, each with an independent opt-in. Treat other browsers as ordinary
applications. Check live Accessibility permission for supported panels.

Before removing a compatibility path, check the target system, existing data
and callers. Preserve source IDs, valid rules, both Spotlight host aliases,
permission checks, manual choices and safe recovery. Handle unknown identities
and unavailable system interfaces conservatively. Recheck host behavior after
an OS upgrade.

## Development

Prioritize safety and stability, then responsiveness and usability, then resource
efficiency. Apply an optimization across contexts only when the same evidence
supports it in each. Preserve the safe fallback wherever that evidence is absent.

- Use four-space indentation and existing Swift API conventions.
- Use `UpperCamelCase` for types and Swift files and `Type+Feature.swift` for extensions.
- Keep changes focused. Avoid unrelated reformatting and unused abstractions.
- Use conventional commit messages and descriptive branch names.
- Keep application code in `Input Source Pro/` and tests in `Tests/`.
- Read the [build guide](docs/building.md) for signing and storage requirements.
- Follow [the verification workflow](CONTRIBUTING.md#change-and-verification-workflow).
  Run `./scripts/build-personal.sh Debug test` and `./scripts/build-personal.sh Release`
  in an authorized build environment.

## Test and data boundaries

XCTest hosts tests in the app. Keep startup, menu and callback guards intact.
Use temporary or in-memory stores, injected system services and isolated
preferences. Tests must never switch the real input source, register login
items, request administrator authorization, terminate a real system service
or alter the system cursor flag. Retain automatic switching regression tests
when removing optional features.

Route rule edits through shared validation and persistence. Imports require
explicit confirmation and a verified recovery backup before replacement.
Preserve the version-2 backup contract and reject unsupported versions before
replacement. Retain Core Data compatibility fields independently of retired
runtime features.

## Local delivery

Obtain permission before launching a live copy, downloading dependencies,
replacing an installation or changing system state. For installation or
packaging, follow the [delivery guide](docs/releases.md). Record the source,
version, test results, signature and archive checks. Verify rules and preferences
before and after replacement. Keep automated checks separate from real permission,
login, keyboard and reboot observations. After validation, remove temporary
uncompressed copies created for the delivery to avoid ambiguous app resolution.

## Publication

Local preparation does not authorize publication. When a release is explicitly
requested, show the draft release notes in chat and obtain approval of the
wording before saving or publishing them. For a stable release, push `main`
and its version tag atomically.
