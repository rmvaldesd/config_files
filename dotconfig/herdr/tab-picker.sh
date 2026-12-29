#!/usr/bin/env bash
# Tab picker for herdr, opened as a popup by prefix+t (see config.toml).
#
# Same idea as agent-picker.sh, for the tabs of the workspace you are in:
# arrows move, Enter switches to the tab, Esc cancels, typing filters.
# With a single tab there is nothing to pick, so it says so and closes.
set -euo pipefail

herdr="${HERDR_BIN_PATH:-herdr}"

# herdr passes the pane the key was pressed in; its id starts with the
# workspace id ("w2:p1"). Fall back to the focused workspace.
workspace="${HERDR_ACTIVE_PANE_ID%%:*}"
if [ -z "$workspace" ]; then
    workspace=$("$herdr" workspace list |
        jq -r '.result.workspaces[] | select(.focused) | .workspace_id')
fi

# One line per tab, in tab order: tab id, first pane id (for the preview),
# focus marker, label, status, titles of its panes. The two ids are
# hidden from the list.
rows() {
    local panes
    panes=$("$herdr" pane list --workspace "$workspace")
    "$herdr" tab list --workspace "$workspace" | jq -r --argjson panes "$panes" '
        ($panes.result.panes | group_by(.tab_id)
            | map({(.[0].tab_id): .}) | add // {}) as $by_tab
        | .result.tabs[]
        | ($by_tab[.tab_id] // []) as $mine
        | [ .tab_id,
            ($mine[0].pane_id // "-"),
            (if .focused then "▶" else "·" end),
            (.label // "" | if . == "" then "-" else . end),
            .agent_status,
            ([$mine[] | .terminal_title_stripped // "" | select(. != "")]
                | join(" | ") | if . == "" then "-" else . end)
          ]
        | @tsv'
}

list=$(rows)
if [ "$(wc -l <<<"$list")" -lt 2 ]; then
    echo "This workspace has a single tab."
    sleep 1
    exit 0
fi

start=$(awk -F'\t' '$3 == "▶" { print NR; exit }' <<<"$list")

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
        --with-nth=3.. \
        --height=100% \
        --border=none \
        --no-sort \
        --layout=reverse \
        --cycle \
        --info=hidden \
        --prompt='tab> ' \
        --header='up/down move   enter switch   esc cancel' \
        --bind "load:pos(${start:-1})" \
        --preview "'$herdr' pane read {2} --lines 200 --format ansi 2>/dev/null | tail -n \$FZF_PREVIEW_LINES" \
        --preview-window="down,${preview},border-top"
) || exit 0

"$herdr" tab focus "${choice%%[[:space:]]*}" >/dev/null
