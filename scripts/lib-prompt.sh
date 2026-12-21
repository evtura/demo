# Copyright © 2026 Evtura LLC.
# SPDX-License-Identifier: Apache-2.0

# How the demo asks before doing something that costs money or can't be undone
# by itself (scripts/demo.sh, scripts/demo-ai.sh source this; the Makefile runs
# it as bash scripts/lib-prompt.sh ask "<question>"). Every question
# looks the same, and is set apart from the progress lines around it:
#
#   ------------------------------------------------------------------------
#   Step 3 of 5: a global workflow for Envoy server ports
#
#     What    From now on, every Envoy server created or changed, in any
#             workspace, is held until Claude Haiku 5.5 checks its port ...
#
#     Cost    Billed to your Claude account: one Claude Haiku 5.5 request
#             for every Envoy server change, until you remove the workflow.
#   ------------------------------------------------------------------------
#   Proceed? [y/N]
#
# It also has how they say what they're waiting for (wait_start, waiting), so
# a long wait never looks stuck.
#
# Written for the bash 3.2 that macOS ships.

PROMPT_WIDTH=76

# wait_start, then waiting "<what>" "<limit>" on every pass of a wait loop,
# the limit as text ("90s", "10 tries"): says what it's waiting for once the
# wait has taken 5 seconds, and again every 15, with the time so far and when
# it gives up. Quick waits stay
# silent.
wait_start() {
	WAIT_START="$(date +%s)"
	WAIT_NEXT=$((WAIT_START + 5))
}
waiting() {
	local now
	now="$(date +%s)"
	[ "$now" -ge "${WAIT_NEXT:-0}" ] || return 0
	WAIT_NEXT=$((now + 15))
	printf '        waiting for %s (%ss so far; gives up after %s)\n' "$1" "$((now - ${WAIT_START:-now}))" "$2"
}

# prompt_block <title> [<label> <text>]...: the block above. Each part is
# wrapped to the width, and its continuation lines line up under its first.
# A part with no text is left out; a text may hold several paragraphs (\n).
prompt_block() {
	local title="$1" label text rule
	shift
	rule="$(printf '%*s' "$PROMPT_WIDTH" '' | tr ' ' '-')"
	echo ""
	echo "$rule"
	echo "$title"
	while [ $# -ge 2 ]; do
		label="$1"; text="$2"; shift 2
		[ -n "$text" ] || continue
		echo ""
		printf '%s\n' "$text" | fold -s -w $((PROMPT_WIDTH - 12)) | sed 's/[[:space:]]*$//' \
			| awk -v l="$label" '{ printf "  %-8s%s\n", (NR == 1 ? l : ""), $0 }'
	done
	echo "$rule"
}

# prompt_yes [<question>]: 0 on yes, 1 on no. Asked on a line of its own.
# Every question in this repo is a [y/N], worded so that yes is the natural
# next step, and none has a default: only y/yes or n/no (any case) answer it,
# and Enter or anything else asks again. CONFIRM=yes answers yes. Without a
# terminal (and without CONFIRM=yes), or when the input ends (Ctrl-D), the
# answer is no.
prompt_yes() {
	local question="${1:-Proceed? [y/N] }" reply
	if [ "${CONFIRM:-}" = yes ]; then
		echo "CONFIRM=yes: going ahead."
		return 0
	fi
	if [ ! -t 0 ]; then
		echo "No terminal to ask on, so that's a no. (CONFIRM=yes answers yes.)"
		return 1
	fi
	while :; do
		read -r -p "$question" reply || { echo ""; return 1; }
		case "$reply" in
			[yY]|[yY][eE][sS]) return 0;;
			[nN]|[nN][oO]) return 1;;
		esac
		echo "Please answer y or n."
	done
}

# Run as a script, for the Makefile: bash scripts/lib-prompt.sh ask "<question>"
# exits 0 on yes and 1 on no, as prompt_yes does.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
	case "${1:-}" in
		ask) prompt_yes "${2:-}"; exit $?;;
		*) echo "usage: $0 ask \"<question> [y/N] \"" >&2; exit 2;;
	esac
fi
