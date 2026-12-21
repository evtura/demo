#!/bin/sh
# Copyright © 2026 Evtura LLC.
# SPDX-License-Identifier: Apache-2.0

# Runs beside Grafana, in the grafana-seed container. Once Grafana answers, it
# loads each dashboard in /seed (the repo's dashboards/*.json) into the
# "Evtura demo" folder, but only when Grafana has no dashboard with that uid
# yet. After that they're ordinary dashboards, stored in Grafana's database on
# the grafana-data volume: edits made in the UI stay, and a new version of a
# file in the repo doesn't replace them. `make demo/grafana/import` loads the
# repo's versions over them on purpose; `make demo/grafana/export` saves them
# back into the repo.
#
# (Grafana's own file provisioning would put the file's version back on every
# restart, even with allowUiUpdates, which is why this exists.)
#
# Deleting a dashboard in the UI and restarting Grafana brings back the repo's
# version. Then it waits, so the container stays running and its log keeps
# what it did.
set -u

G=http://localhost:3000
FOLDER_UID=evtura-demo
FOLDER_TITLE="Evtura demo"
AUTH="admin:${GF_SECURITY_ADMIN_PASSWORD:?}"

api() {
	curl -sS -u "$AUTH" -H 'Content-Type: application/json' "$@"
}

status() {
	curl -s -o /dev/null -w '%{http_code}' -u "$AUTH" "$1"
}

seed() {
	code="$(status "$G/api/folders/$FOLDER_UID")"
	case "$code" in
		200) ;;
		404) api -X POST "$G/api/folders" -d "{\"uid\":\"$FOLDER_UID\",\"title\":\"$FOLDER_TITLE\"}" -o /dev/null || return 1;;
		401) echo "Grafana refused the admin password. GRAFANA_ADMIN_PASSWORD only applies when Grafana creates its database; see https://evtura.ai/docs/getting-started/demo" >&2; return 1;;
		*) echo "Unexpected HTTP $code looking up folder $FOLDER_UID." >&2; return 1;;
	esac
	for f in /seed/*.json; do
		# The dashboard's own uid is the top-level one ("  \"uid\"" at two
		# spaces); panels' datasource uids are indented further.
		uid="$(sed -n 's/^  "uid": "\([^"]*\)",*$/\1/p' "$f" | head -n 1)"
		if [ -z "$uid" ]; then
			echo "Skipping $f: no top-level uid." >&2
			continue
		fi
		code="$(status "$G/api/dashboards/uid/$uid")"
		case "$code" in
			200) echo "Kept $uid: it's already in Grafana.";;
			404)
				{ printf '{"folderUid":"%s","overwrite":false,"message":"Loaded from the repo","dashboard":' "$FOLDER_UID"; cat "$f"; printf '}'; } |
					api -X POST "$G/api/dashboards/db" -d @- -o /dev/null && echo "Loaded $uid from the repo." || return 1
				;;
			*) echo "Unexpected HTTP $code looking up dashboard $uid." >&2; return 1;;
		esac
	done
}

until curl -fs -o /dev/null "$G/api/health"; do sleep 2; done
until seed; do
	echo "Retrying in 10s." >&2
	sleep 10
done
echo "Dashboards are in place."
while :; do sleep 3600; done
