#!/bin/bash
# Silent auto-read test: scripts/autoread-test.sh "Claude|wait:3|open:Some session|wait:5"
# Runs a second, muted copy of Earshot that only logs what auto-read would
# read while it opens sidebar sessions by name. Prints the log lines.
cd "$(dirname "$0")/.."
L=~/Library/Logs/Earshot/earshot.log
MAIN=$(pgrep -x Earshot | head -1)
B=$(wc -l < "$L")
open -n build/test/Earshot.app --args "--autoread-test=$1"
for i in $(seq 1 240); do tail -n +$((B+1)) "$L" | grep -q "auto-read-test: finished" && break; sleep 0.5; done
sleep 0.6
for p in $(pgrep -x Earshot); do [ "$p" != "$MAIN" ] && kill "$p"; done
tail -n +$((B+1)) "$L" | grep "auto-read\|read: " | cut -c1-${CUT:-230}
