#!/bin/zsh
# Runs the shared JuniorOS agent conformance harness on this checkout's real CLI and MCP shim, against a fake
# control socket (checks/agent-conformance.fixture.json). No app is launched or shown: every call carries
# --data-directory, so the CLI never opens Video Prompter, and the staged bundle below has no app executable.
# Usage: zsh checks/agent-conformance.sh [report.json]   (default /private/tmp/videoprompter-conformance-report.json)
#        zsh checks/agent-conformance.sh --capture-baseline   (only on an untouched main checkout)
# AGENT_DEVELOPMENT_ROOT: folder holding Tools/agent_conformance.py (default: JuniorOS Development).
# VIDEOPROMPTER_CONFORMANCE_CLI: a prebuilt VideoPrompterCLI to test instead of building this checkout's.
# VIDEOPROMPTER_APP_SUITE_RESULT: ingest that app-suite result for this revision instead of running the suite.
# Run outside any other sandbox (the harness's sandbox-exec does not nest).
set -euo pipefail
src="${0:A:h:h}"
development="${AGENT_DEVELOPMENT_ROOT:-$HOME/JuniorOS/02 Projects/Development}"
scratch=$(mktemp -d /private/tmp/vp-conformance.XXXXXX)
trap 'rm -rf "$scratch"' EXIT
cli_bin="${VIDEOPROMPTER_CONFORMANCE_CLI:-}"
if [[ -z "$cli_bin" ]]; then
  source "$src/env.sh"
  build="${VIDEOPROMPTER_CONFORMANCE_BUILD:-/private/tmp/VideoPrompter-conformance-build}"
  "$SWIFT" build --package-path "$src" --product VideoPrompterCLI --scratch-path "$build" >&2
  cli_bin="$("$SWIFT" build --package-path "$src" --product VideoPrompterCLI --scratch-path "$build" --show-bin-path)/VideoPrompterCLI"
fi
# The shipped layout without the app itself: the helper reads its version from the bundle's Info.plist.
contents="$scratch/Video Prompter.app/Contents"
mkdir -p "$contents/Helpers" "$contents/Resources/mcp"
cp "$src/Resources/Info.plist" "$contents/Info.plist"
cp "$cli_bin" "$contents/Helpers/videoprompter"
cp "$src/mcp/videoprompter-mcp.mjs" "$contents/Resources/mcp/"
export VIDEOPROMPTER_CLI="$contents/Helpers/videoprompter"
node=$(command -v node)
argv() { python3 -I -c 'import json, sys; print(json.dumps(sys.argv[1:]))' "$@" }
# The harness gives the fake socket's path in VP_ENDPOINT; its folder is the data directory.
args=(--cli "$(argv /bin/zsh -fc 'exec "$0" --data-directory "${VP_ENDPOINT:h}" "$@"' "$VIDEOPROMPTER_CLI")"
  --mcp "$(argv /bin/zsh -fc 'exec "$0" "$1" --data-directory "${VP_ENDPOINT:h}"' "$node" "$contents/Resources/mcp/videoprompter-mcp.mjs")"
  --fixture "$src/checks/agent-conformance.fixture.json" --baseline "$src/checks/agent-conformance.baseline.json"
  --home "$scratch" --revision "$(git -C "$src" rev-parse HEAD)$(git -C "$src" diff --quiet HEAD -- || print -- -dirty)")
if [[ "${1:-}" == --capture-baseline ]]; then
  python3 -I "$development/Tools/agent_conformance.py" "${args[@]}" --capture-baseline
  exit
fi
# The app suite (T3): mcp/check-mcp.sh and the whole TestOffscreen-guarded XCTest suite, run by the harness.
suite=(--run-app-suite)
[[ -n "${VIDEOPROMPTER_APP_SUITE_RESULT:-}" ]] && suite=(--app-suite-result "$VIDEOPROMPTER_APP_SUITE_RESULT")
status=0
python3 -I "$development/Tools/agent_conformance.py" "${args[@]}" "${suite[@]}" --evidence-out "$scratch/evidence.json" \
  --report "${1:-/private/tmp/videoprompter-conformance-report.json}" || status=$?
selftest="$development/Tools/agent_conformance_selftest.py"
if [[ -f "$selftest" ]]; then
  python3 -I "$selftest" --evidence "$scratch/evidence.json" --fixture "$src/checks/agent-conformance.fixture.json" \
    --baseline "$src/checks/agent-conformance.baseline.json" || status=1
else
  print -u2 "NOT RUN: harness self-tests ($selftest is missing)"
fi
exit $status
