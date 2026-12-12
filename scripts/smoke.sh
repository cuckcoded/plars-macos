#!/bin/bash
# Start the built app on a sample project in smoke-test mode: it opens the
# project, exercises the editor, preview, panels and tinymist, saves
# screenshots of its windows and a JSON report to smoke/, and quits.
set -uo pipefail
cd "$(dirname "$0")/.."
OUT="$PWD/smoke"
rm -rf "$OUT"
mkdir -p "$OUT"
PROJECT="$(mktemp -d)/sample"
cp -R Tests/Fixtures/sample "$PROJECT"
(cd "$PROJECT" && git init -q && git add -A && git -c user.name=Plars -c user.email=plars@example.invalid commit -qm "Initial commit" && echo "// a change" >> main.typ)

export PLARS_CONFIG_DIR="$OUT/config"
export PLARS_SMOKE_OUT="$OUT"
APP=dist/Plars.app/Contents/MacOS/Plars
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
ls -la "$OUT"
exit $STATUS
