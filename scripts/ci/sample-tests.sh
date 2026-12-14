#!/bin/bash
# Temporary: streams the simulator log and samples each test process every 45 s into $1, to find what blocks a hung test.
set -uo pipefail

out=$1
mkdir -p "$out"
streaming=no
tick=0
while true; do
    # xcodebuild shuts the simulator down after the tests, so the log is streamed from boot on.
    if [ "$streaming" = no ] && xcrun simctl list devices booted | grep -q Booted; then
        xcrun simctl spawn booted log stream --style compact --level debug --predicate \
            'process == "xctest" OR process == "SpringBoard" OR process == "backboardd" OR subsystem CONTAINS "FrontBoard" OR subsystem CONTAINS "BoardServices" OR subsystem CONTAINS "UIKitServices"' \
            > "$out/simulator.log" 2>&1 &
        streaming=yes
    fi
    if [ $((tick % 9)) -eq 0 ]; then
        for pid in $(pgrep -f "Developer/Library/Xcode/Agents/xctest"); do
            file="$out/sample-$pid-$(date -u +%H%M%S).txt"
            sudo -n sample "$pid" 5 -file "$file" >/dev/null 2>&1 || sample "$pid" 5 -file "$file" >/dev/null 2>&1
        done
    fi
    tick=$((tick + 1))
    sleep 5
done
