#!/bin/bash
set -e

running_container="$(podman container ls --format "{{.Names}}")"
running_tmux="$(tmux ls -F '#S' 2>/dev/null)"
div="-----"

tooltip=""
if [ -n "$running_container" ]; then
    tooltip+="$(printf '%stumx%s\\n%s' "$div" "$div" "${running_container/$'\n'/\\\n}")"
fi

if [ -n "$running_tmux" ]; then
    [ -n "$running_container" ] && tooltip+="\n\n"
    tooltip+="$(printf '%stumx%s\\n%s' "$div" "$div" "${running_tmux/$'\n'/\\\n}")"
fi

if [ -n "$tooltip" ]; then
    printf '{"text":"%s", "tooltip": "%s"}' " " "$tooltip"
else
    exit 1
fi
