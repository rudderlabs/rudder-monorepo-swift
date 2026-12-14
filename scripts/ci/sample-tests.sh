#!/bin/bash
# Temporary: samples each running simulator test process every 45 s into $1, to find what blocks a hung test.
set -uo pipefail

out=$1
mkdir -p "$out"
while true; do
    for pid in $(pgrep -f "Developer/Library/Xcode/Agents/xctest"); do
        file="$out/sample-$pid-$(date -u +%H%M%S).txt"
        sudo -n sample "$pid" 5 -file "$file" >/dev/null 2>&1 || sample "$pid" 5 -file "$file" >/dev/null 2>&1
    done
    sleep 45
done
