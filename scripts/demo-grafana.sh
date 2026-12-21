#!/bin/bash
# Copyright © 2026 Evtura LLC.
# SPDX-License-Identifier: Apache-2.0

# Moves the demo's dashboards between the repo and a running Grafana.
#
#   demo-grafana.sh export <grafana url> <dashboards dir>
#       Saves each dashboard Grafana has for a file in <dashboards dir> back
#       into that file, without the fields Grafana changes on every save (id,
#       version, iteration), so a UI edit becomes a reviewable git diff.
#       Needs jq.
#   demo-grafana.sh import <grafana url> <dashboards dir>
#       Loads every file in <dashboards dir> into Grafana's "Evtura demo"
#       folder, replacing what's there: UI edits to those dashboards are lost.
#
# Dashboards are matched by their uid, a top-level key in each file. The files
# are kept with sorted keys, two-space indented: the form export writes.
# The admin password comes from GRAFANA_ADMIN_PASSWORD in the environment,
# never the command line. Written for the bash 3.2 that macOS ships.
set -u

MODE="${1:-}"
G="${2:-}"
DIR="${3:-}"
FOLDER_UID=evtura-demo

usage() {
	echo "usage: $0 export|import <grafana url> <dashboards dir>" >&2
	exit 2
}
[ -n "$MODE" ] && [ -n "$G" ] && [ -d "$DIR" ] || usage
: "${GRAFANA_ADMIN_PASSWORD:?GRAFANA_ADMIN_PASSWORD must be set}"

WORK_DIR="$(mktemp -d)" || exit 1
trap 'rm -rf "$WORK_DIR"' EXIT
# The password goes to curl in a config file, not on its command line.
printf 'user = "admin:%s"\n' "$(printf '%s' "$GRAFANA_ADMIN_PASSWORD" | sed 's/\\/\\\\/g; s/"/\\"/g')" > "$WORK_DIR/curl.conf"

api() {
	curl -sS -K "$WORK_DIR/curl.conf" -H 'Content-Type: application/json' "$@"
}

file_uid() {
	sed -n 's/^  "uid": "\([^"]*\)",*$/\1/p' "$1" | head -n 1
}

if ! curl -fsS -o /dev/null --max-time 5 "$G/api/health"; then
	echo "Error: Grafana isn't answering at $G. Is the demo running (make demo/status)?" >&2
	exit 1
fi

failed=0
case "$MODE" in
	export)
		command -v jq > /dev/null 2>&1 || { echo "Error: make demo/grafana/export needs jq." >&2; exit 1; }
		for f in "$DIR"/*.json; do
			uid="$(file_uid "$f")"
			code="$(api -o "$WORK_DIR/got.json" -w '%{http_code}' "$G/api/dashboards/uid/$uid")"
			case "$code" in
				200) ;;
				401) echo "Error: Grafana refused the admin password (GRAFANA_ADMIN_PASSWORD)." >&2; exit 1;;
				404) echo "Skipped $f: Grafana has no dashboard $uid."; continue;;
				*) echo "Error: HTTP $code reading dashboard $uid." >&2; failed=1; continue;;
			esac
			# Sorted keys, the form the repo's files are kept in, so the diff
			# shows only what changed. Grafana returns its own key order.
			jq -S --indent 2 '.dashboard | del(.id, .version, .iteration)' "$WORK_DIR/got.json" > "$WORK_DIR/out.json" \
				&& mv "$WORK_DIR/out.json" "$f" || { failed=1; continue; }
			echo "Saved $uid to $f."
		done
		[ "$failed" = 0 ] && echo "Review the change with git diff $DIR, then commit it."
		;;
	import)
		code="$(api -o /dev/null -w '%{http_code}' "$G/api/folders/$FOLDER_UID")"
		case "$code" in
			200) ;;
			404) api -o /dev/null -X POST "$G/api/folders" -d "{\"uid\":\"$FOLDER_UID\",\"title\":\"Evtura demo\"}" || exit 1;;
			401) echo "Error: Grafana refused the admin password (GRAFANA_ADMIN_PASSWORD)." >&2; exit 1;;
			*) echo "Error: HTTP $code looking up folder $FOLDER_UID." >&2; exit 1;;
		esac
		for f in "$DIR"/*.json; do
			uid="$(file_uid "$f")"
			{ printf '{"folderUid":"%s","overwrite":true,"message":"Imported from the repo","dashboard":' "$FOLDER_UID"; cat "$f"; printf '}'; } > "$WORK_DIR/post.json"
			code="$(api -o "$WORK_DIR/reply.json" -w '%{http_code}' -X POST "$G/api/dashboards/db" -d @"$WORK_DIR/post.json")"
			if [ "$code" = 200 ]; then
				echo "Imported $uid from $f."
			else
				echo "Error: HTTP $code importing $uid: $(cat "$WORK_DIR/reply.json")" >&2
				failed=1
			fi
		done
		;;
	*) usage;;
esac
exit "$failed"
