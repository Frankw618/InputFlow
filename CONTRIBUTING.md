# InputFlow maintenance

This checkout is maintained for private local use. Development conventions are in
[AGENTS.md](AGENTS.md); local build and delivery procedures are in
[docs/personal-build.md](docs/personal-build.md) and [docs/releases.md](docs/releases.md).
The original authors and [GPL-3.0 license](LICENSE) remain credited.

## Diagnosing automatic switching

Debug builds record input-source events in `input-source.log` and
`input-source-previous.log` under `~/Library/Logs/InputFlow/`. Use one running copy,
reproduce the issue, then record its approximate time and focused application.

Logs contain input-source identifiers and switch outcomes. They do not record
editor text, keystrokes, browser URLs or window titles. Timestamps use system
uptime; session headers map it to wall-clock time. Files rotate at 5 MiB and retain
one previous segment. Release builds leave logging off.

For an explicitly requested diagnostic run, `ISP_INPUT_SOURCE_DIAGNOSTICS=1` or `0`
in the launch environment overrides the `InputSourceDiagnosticsEnabled` preference.
The legacy environment-variable name is retained for compatibility. Diagnostics
remain disabled during hosted XCTest runs.

System cursor recovery is an independent setting. Its unit tests use temporary
files and never ask for administrator authorization. A saved feature-flag value is
not proof that the operating system applied it or that a particular freeze is fixed.
