#!/usr/bin/env bash
# Agent picker for herdr, opened as a popup by prefix+a (see config.toml).
#
# herdr has a navigate mode for workspaces (prefix+w, then arrows) but nothing
# equivalent for agents: next_agent / previous_agent move one step per key
# press and need the prefix every time. This gives the same feel for agents:
# open it, move with the arrows, Enter jumps to the agent, Esc cancels.
# Typing filters the list.
set -euo pipefail

herdr="${HERDR_BIN_PATH:-herdr}"

# One line per agent, the ones needing attention first: pane id, focus marker, status, agent, workspace, title.
# The pane id is the target for "agent focus" and is hidden from the list.
rows() {
    local workspaces
    workspaces=$("$herdr" workspace list)
    "$herdr" agent list | jq -r --argjson ws "$workspaces" '
        ($ws.result.workspaces | map({(.workspace_id): .label}) | add // {}) as $names
        # Attention first: agents waiting on you, then finished ones, then the
        # rest. sort_by is stable, so the order herdr gives is kept within a group.
        | {blocked: 0, done: 1, idle: 2, working: 3} as $rank
        | .result.agents
        | sort_by($rank[.agent_status] // 4)
        | .[]
        | [ .pane_id,
            (if .focused then "▶" else "·" end),
            .agent_status,
            .agent,
            ($names[.workspace_id] // .workspace_id),
            (.terminal_title_stripped // "" | if . == "" then "-" else . end)
          ]
        | @tsv'
}

list=$(rows)
if [ -z "$list" ]; then
    echo "No agents running."
    sleep 1
    exit 0
fi

# Start on the first row when an agent is waiting or has finished, since that
# is the one to look at; otherwise on the agent that has the focus now.
if awk -F'\t' 'NR == 1 { exit !($3 == "blocked" || $3 == "done") }' <<<"$list"; then
    start=1
else
    start=$(awk -F'\t' '$2 == "▶" { print NR; exit }' <<<"$list")
fi

# Fill the popup: every row of the list is visible when it fits, and the
# preview takes what is left. With a long list the preview keeps 40% and the
# list scrolls. 4 = prompt, header and the two separator lines.
total=$(tput lines 2>/dev/null || echo 24)
count=$(wc -l <<<"$list")
preview=$((total - count - 4))
floor=$((total * 40 / 100))
[ "$preview" -lt "$floor" ] && preview=$floor

choice=$(
    column -t -s $'\t' <<<"$list" | fzf \
        --with-nth=2.. \
        --height=100% \
        --border=none \
        --no-sort \
        --layout=reverse \
        --cycle \
        --info=hidden \
        --prompt='agent> ' \
        --header='up/down move   enter focus   esc cancel' \
        --bind "load:pos(${start:-1})" \
        --preview "'$herdr' agent read {1} --lines 200 --format ansi 2>/dev/null | tail -n \$FZF_PREVIEW_LINES" \
        --preview-window="down,${preview},border-top"
) || exit 0

"$herdr" agent focus "${choice%%[[:space:]]*}" >/dev/null
