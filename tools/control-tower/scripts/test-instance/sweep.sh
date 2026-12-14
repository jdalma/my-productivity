#!/bin/bash
# Takes down what a test-instance.sh that was killed left (its clean-up is a trap, which SIGKILL never runs): under
# <tmp folder>, each ct-test.* folder whose script (`owner`) and app (`app.pid`) are both gone: its tmux server, by
# its own socket, then the folder. A folder whose script or app still runs is another instance's and is left; so
# is one with no `owner`, or with a pid it cannot read.
# Usage: sweep.sh <tmp folder> <tmux>
set -u
tmp="${1%/}"
tmux_bin="$2"
for d in "$tmp"/ct-test.*/; do
    d="${d%/}"
    [ -d "$d" ] && [ -f "$d/owner" ] || continue
    for f in owner app.pid; do
        [ -f "$d/$f" ] || continue
        pid=$(cat "$d/$f")
        case "$pid" in ''|*[!0-9]*) continue 2 ;; esac
        # ps, not kill -0: a process of another user is running too
        if ps -p "$pid" >/dev/null 2>&1; then continue 2; fi
    done
    if [ -S "$d/tmux.sock" ]; then "$tmux_bin" -S "$d/tmux.sock" kill-server 2>/dev/null || true; fi
    case "$d" in
        */ct-test.*) rm -rf "$d" && echo "test-instance.sh: removed what a killed run left: $d" ;;
    esac
done
