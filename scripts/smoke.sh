#!/bin/bash
# Start the built app on a sample project in smoke-test mode: it opens the
# project, exercises the editor, preview, panels and tinymist, saves
# screenshots of its windows and a JSON report to smoke/, and quits.
# If the app crashes, its crash report and a backtrace from lldb are printed.
set -uo pipefail
cd "$(dirname "$0")/.."
OUT="$PWD/smoke"
rm -rf "$OUT"
mkdir -p "$OUT"

new_project() {
    local p
    p="$(mktemp -d)/sample"
    cp -R Tests/Fixtures/sample "$p"
    (cd "$p" && git init -q && git add -A && git -c user.name=Plars -c user.email=plars@example.invalid commit -qm "Initial commit" && echo "// a change" >> main.typ)
    echo "$p"
}

export PLARS_CONFIG_DIR="$OUT/config"
export PLARS_SMOKE_OUT="$OUT"
APP=dist/Plars.app/Contents/MacOS/Plars
REPORTS="$HOME/Library/Logs/DiagnosticReports"
mkdir -p "$REPORTS"
touch "$OUT/.start"

"$APP" --version || { echo "Plars --version failed"; exit 1; }

PROJECT="$(new_project)"
"$APP" --smoke-test "$PROJECT" > "$OUT/stdout.log" 2>&1 &
PID=$!
for _ in $(seq 1 600); do
    kill -0 $PID 2>/dev/null || break
    sleep 1
done
if kill -0 $PID 2>/dev/null; then
    echo "Plars did not finish in time"
    kill $PID
    cat "$OUT/stdout.log"
    exit 1
fi
wait $PID
STATUS=$?
cat "$OUT/stdout.log"
[ -f "$OUT/report.json" ] && cat "$OUT/report.json"

if [ $STATUS -gt 128 ]; then
    echo "Plars stopped with signal $((STATUS - 128))"
    # ReportCrash writes the report a few seconds later
    for _ in $(seq 1 30); do
        found=$(find "$REPORTS" -name 'Plars*' -newer "$OUT/.start" 2>/dev/null | head -1)
        [ -n "$found" ] && break
        sleep 1
    done
    for f in $(find "$REPORTS" -name 'Plars*' -newer "$OUT/.start" 2>/dev/null); do
        cp "$f" "$OUT/"
        python3 scripts/crash_report.py "$f"
    done
    echo "== the same run under lldb"
    PLARS_SMOKE_OUT="$OUT/lldb" PLARS_CONFIG_DIR="$OUT/lldb-config" \
        perl -e 'alarm 300; exec @ARGV' lldb --batch -o run -k "thread backtrace all" -k "quit 1" -- "$APP" --smoke-test "$(new_project)" 2>&1 | tail -250
fi
ls -la "$OUT"
exit $STATUS
