#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
mode="${1:-run}"
case "$mode" in
    run|--verify|--logs|--telemetry|--debug) ;;
    *) echo "Usage: $0 [--verify|--logs|--telemetry|--debug]" >&2; exit 2 ;;
esac

# Keep the installed instance working if compilation or signing fails.
"$root/scripts/build-personal.sh" Release
app="${INPUTFLOW_DERIVED_DATA_PATH:-$root/build}/Build/Products/Release/InputFlow.app"

# Quit normally so the persistent store finishes its writes before relaunch.
if pgrep -x "InputFlow" >/dev/null; then
    osascript -e 'tell application id "com.frank.InputFlow" to quit'
    for attempt in {1..50}; do
        pgrep -x "InputFlow" >/dev/null || break
        sleep 0.1
    done
    if pgrep -x "InputFlow" >/dev/null; then
        echo "InputFlow did not quit; leaving it running." >&2
        exit 1
    fi
fi

if [[ "$mode" == --debug ]]; then
    exec lldb -- "$app/Contents/MacOS/InputFlow"
fi
open -n "$app"
case "$mode" in
    --verify) sleep 1; pgrep -x "InputFlow" ;;
    --logs|--telemetry)
        exec log stream --info --style compact --predicate 'process == "InputFlow"'
        ;;
esac
