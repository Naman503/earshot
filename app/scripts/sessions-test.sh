#!/bin/bash
# Silent test of the "session finished" watcher: a second, muted copy of
# Earshot watches a folder of pretend Claude transcripts while this script
# writes to them. Prints what the cue and the listening queue did.
cd "$(dirname "$0")/.."
L=~/Library/Logs/Earshot/earshot.log
R=$(mktemp -d)/projects; mkdir -p "$R/proj"
a() { printf '%s\n' "$2" >> "$R/proj/$1.jsonl"; }
done_line() { echo "{\"type\":\"assistant\",\"message\":{\"id\":\"$1\",\"stop_reason\":\"end_turn\",\"content\":[{\"type\":\"text\",\"text\":\"$2\"}]}}"; }
a old '{"type":"custom-title","customTitle":"✅ Old finished session"}'
a old "$(done_line o1 'This was finished before Earshot started.')"
a busy '{"type":"custom-title","customTitle":"🔄 Mac storage cleanup (round 2)"}'
a busy '{"type":"user","message":{"content":"clean it"}}'
MAIN=$(pgrep -x Earshot | head -1); B=$(wc -l < "$L")
open -n build/test/Earshot.app --args "--sessions-test=$R"
sleep 5
a busy '{"type":"assistant","message":{"id":"b1","stop_reason":"tool_use","content":[{"type":"tool_use","name":"Bash"}]}}'
a busy '{"type":"user","message":{"content":[{"type":"tool_result","content":"ok"}]}}'
sleep 3
a busy "$(done_line b2 '## Result\n\n**28 GB** free now. See [the list](http://x).')"
sleep 3
a fresh '{"type":"custom-title","customTitle":"Brand new session"}'
a fresh '{"type":"user","message":{"content":"hi"}}'
a fresh "$(done_line f1 'Hello. Ready when you are.')"
sleep 3
a busy '{"type":"user","message":{"content":"one more thing"}}'
sleep 3
a busy "$(done_line b3 'Second answer of the same session.')"
sleep 3
a old '{"type":"system","subtype":"stop_hook_summary"}'
sleep 3
for p in $(pgrep -x Earshot); do [ "$p" != "$MAIN" ] && kill "$p"; done
tail -n +$((B+1)) "$L" | grep "sessions: \|queue: \|notice: \|read: .*chunks" | cut -c1-170
rm -rf "$(dirname "$R")"
