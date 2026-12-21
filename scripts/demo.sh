#!/bin/bash
# Copyright © 2026 Evtura LLC.
# SPDX-License-Identifier: Apache-2.0

# The demo's side of Evtura, through Evtura's REST API only. What the demo
# creates is data, not code: overlays/demo/evtura/*.json, read in file order.
# Each file is a list of steps:
#
#   {"ref": "cfg:sales", "path": "/envoy/configs", "body": {...}, "admin": {...}}
#
#   body   exactly what is sent to the API to create the resource.
#   admin  optional: the resource's admin settings (sharing and so on).
#   ref    a name for the resource, so later steps can refer to it.
#   {{<ref>}} anywhere in a string is replaced by that resource's UUID, which
#   Evtura assigns at create; {{file:<path>}} by the contents of a file (the
#   demo's certificates). "comment" keys are documentation and ignored.
#
# A step can give a sample user roles instead of creating a resource:
#
#   {"ref": "grant:izzy", "grant": {"user": "izzy", "roles": [{"role": ..., "workspaces": ...}]}}
#
#   The roles are added to those the user has (a merge-patch would replace the
#   whole list), and reset takes them away again. A user that doesn't exist
#   (not in SAMPLE_USERS) is skipped, with a note.
#
# Two more things a step can have (the AI steps, overlays/demo/evtura-ai/):
#
#   confirm      {"title", "what", "cost", "undo"}: shown as one block before
#                the step creates its resource (scripts/lib-prompt.sh), then
#                "Proceed? [y/N]". No skips the step and every later step
#                that refers to it. CONFIRM=yes answers yes; without a
#                terminal, and without CONFIRM=yes, the step is skipped.
#   {{env:NAME}} the value of an environment setting, for the names in
#                ENV_ALLOW only. A secret is never shown.
#
# Commands (the make demo/* targets run them):
#   configure [--update]   creates what's missing, in order, then waits until
#                          Evtura reports everything live. --update also sends
#                          every existing resource's body again.
#   reset                  deletes what configure created, newest first.
#   status                 each resource, and whether Evtura reports it live.
#   stores                 each workspace's metric store: its series, and the
#                          workspaces in its data (through Grafana).
#   fault <config> <abort %> <delay %> <delay ms>
#                          sets a fault on every route of one Envoy config,
#                          through the fault filter www-edge makes configurable.
#                          0 0 clears it.
#   exists                 0 if every step's resource exists, 1 if not.
#   verify                 end-to-end checks, from the proxies to Grafana,
#                          including TLS on www-edge and who may use the nodes'
#                          admin API.
#   annotate <text>        marks the moment on the demo dashboards.
#
# Settings come from the environment (the Makefile passes them): EVTURA_API_URL,
# EVTURA_CA, API_KEY_FILE, DEMO_EVTURA_DIR, DEMO_STATE_DIR, GRAFANA_URL,
# GRAFANA_ADMIN_PASSWORD, DEMO_ENVOY_HOST_PORT,
# DEMO_ENVOY_TLS_HOST_PORT, DEMO_CA, KEYS_DIR, DEMO_PUBLISH_TIMEOUT. Needs curl
# and jq. Written for the bash 3.2 that macOS
# ships.
set -u
# shellcheck source=lib-prompt.sh
. "$(dirname "$0")/lib-prompt.sh"

API="${EVTURA_API_URL:-https://localhost:10440}/api/v1"
CA="${EVTURA_CA:-build/certs/evtura/api-ca.crt}"
KEY_FILE="${API_KEY_FILE:-keys/admin.key}"
DIR="${DEMO_EVTURA_DIR:-overlays/demo/evtura}"
STATE_DIR="${DEMO_STATE_DIR:-build/demo}"
REFS="$STATE_DIR/evtura-refs.json"
# Grafana is the only way to the metric stores, one per workspace: each is a
# datasource, prom-<workspace>, read through Grafana's datasource proxy.
GRAFANA="${GRAFANA_URL:-http://localhost:10442}"
ENVOY="http://localhost:${DEMO_ENVOY_HOST_PORT:-10444}"
ENVOY_TLS_PORT="${DEMO_ENVOY_TLS_HOST_PORT:-10443}"
# The demo CA, which signed www-edge's certificates (scripts/generate-demo-certs.sh).
DEMO_CA="${DEMO_CA:-build/certs/demo/demo-ca.crt}"
KEYS="${KEYS_DIR:-keys}"
# The settings a step may use as {{env:NAME}}. The first is a secret: it goes
# into request bodies in $WORK only, and is never printed.
ENV_ALLOW="CLAUDE_PLATFORM_WORKSPACE_API_KEY ENVOY_PORT_START ENVOY_PORT_END OTEL_PORT_START OTEL_PORT_END"
PUBLISH_TIMEOUT="${DEMO_PUBLISH_TIMEOUT:-90}"

WORK="$(mktemp -d)" || exit 1
trap 'rm -rf "$WORK"' EXIT

die() { echo "Error: $*" >&2; exit 1; }

# --- Evtura's API -------------------------------------------------------------

# The key goes to curl in a config file, never on a command line.
api_conf() {
	[ -f "$WORK/api.conf" ] && return
	[ -s "$KEY_FILE" ] || die "no admin API key in $KEY_FILE. make deploy (or make activate) writes it once Evtura is active."
	printf 'header = "Authorization: Bearer %s"\n' "$(tr -d '\n' < "$KEY_FILE")" > "$WORK/api.conf"
}

# api <method> <path> [<body file>]: the reply goes to $WORK/reply, its status
# to $CODE. Retries while Evtura isn't answering or asks to slow down, and for
# a while on a 401: an Evtura member learns of a key only when it applies the
# replicated user record, so a key made seconds ago (make deploy, make
# activate) can be refused by some members for a moment.
api() {
	api_conf
	local method="$1" path="$2" body="${3:-}" try=0 type=application/json
	# Evtura's PATCH is an RFC 7396 merge-patch, and takes only that type (415
	# otherwise).
	[ "$method" = PATCH ] && type=application/merge-patch+json
	local args=(-sS -K "$WORK/api.conf" --cacert "$CA" -H "Content-Type: $type"
		-X "$method" -o "$WORK/reply" -w '%{http_code}' --max-time 30)
	[ -n "$body" ] && args+=(--data-binary "@$body")
	while :; do
		CODE="$(curl "${args[@]}" "$API$path" 2> "$WORK/curl.err")" || CODE=000
		case "$CODE" in
			000|429|503) ;;
			401) [ "$try" -lt 5 ] || return 0;;
			*) return 0;;
		esac
		try=$((try + 1))
		[ "$try" -le 6 ] || break
		sleep "$try"
	done
	[ "$CODE" = 000 ] && die "Evtura's API isn't answering at $API ($(cat "$WORK/curl.err")). Is it deployed (make status)?"
	return 0
}

reply_message() { jq -r '.message // .' "$WORK/reply" 2> /dev/null || cat "$WORK/reply"; }

# find_uuid <path> <name> [<workspace uuid>]: the UUID of the resource with
# that name, or nothing. Lists come in pages of at most 20.
find_uuid() {
	local path="$1" name="$2" ws="${3:-}" offset=0 q n total uuid
	while :; do
		q="?limit=20&offset=$offset"
		[ -n "$ws" ] && q="$q&workspace=$ws"
		api GET "$path$q"
		[ "$CODE" = 200 ] || die "listing $path: HTTP $CODE $(reply_message)"
		uuid="$(jq -r --arg n "$name" '(.items // [])[] | select(.name == $n) | .uuid' "$WORK/reply" | head -n 1)"
		if [ -n "$uuid" ]; then echo "$uuid"; return; fi
		n="$(jq '(.items // []) | length' "$WORK/reply")"
		total="$(jq '.total // 0' "$WORK/reply")"
		offset=$((offset + n))
		{ [ "$n" = 0 ] || [ "$offset" -ge "$total" ]; } && return
	done
}

# --- The steps ------------------------------------------------------------------

[ -d "$DIR" ] || die "no $DIR"
jq -s 'add' "$DIR"/*.json > "$WORK/steps.json" || die "a file in $DIR isn't valid JSON"
STEPS="$(jq length "$WORK/steps.json")"

step() { jq -c --argjson i "$1" '.[$i]' "$WORK/steps.json"; }
field() { jq -r --argjson i "$1" ".[\$i]$2 // empty" "$WORK/steps.json"; }
is_grant() { [ -n "$(field "$1" .grant.user)" ]; }

# What a step is called on screen: "sales envoy config sales".
label() {
	local i="$1" ws kind
	if is_grant "$i"; then
		echo "access for $(field "$i" .grant.user): $(jq -r --argjson i "$i" '[.[$i].grant.roles[] | .role] | join(", ")' "$WORK/steps.json")"
		return
	fi
	ws="$(field "$i" '.body.workspace' | sed -n 's/^{{ws:\(.*\)}}$/\1/p')"
	case "$(field "$i" .path)" in
		/workspaces) kind=workspace;;
		/envoy/nodes) kind="envoy node";;
		/envoy/servers) kind="envoy server";;
		/envoy/configs) kind="$(field "$i" .body.kind) envoy config";;
		/secrets/certs) kind=cert;;
		/otel/configs) kind="otel $(field "$i" .body.component.componentType)";;
		/ai/claude/providers) kind="AI provider";;
		/validation/workflow/definitions) kind="global workflow";;
		/workspaces/validation/workflow/definitions) kind="workflow";;
		*) kind="$(field "$i" .path)";;
	esac
	echo "${ws:+$ws }$kind $(field "$i" .body.name)"
}

[ -f "$REFS" ] || { mkdir -p "$STATE_DIR"; echo '{}' > "$REFS"; }
set_ref() { jq --arg k "$1" --arg v "$2" '.[$k] = $v' "$REFS" > "$WORK/refs" && mv "$WORK/refs" "$REFS"; }
get_ref() { jq -r --arg k "$1" '.[$k] // empty' "$REFS"; }

# resolve <step index> <field> <out file>: the step's body or admin settings
# with every {{...}} filled in.
resolve() {
	local i="$1" what="$2" out="$3" files='{}' f n
	for f in $(jq -r --argjson i "$i" ".[\$i]$what | [.. | strings | scan(\"\\\\{\\\\{file:([^}]+)\\\\}\\\\}\") | .[0]] | unique | .[]" "$WORK/steps.json"); do
		[ -f "$f" ] || die "$(label "$i"): $f doesn't exist"
		files="$(jq -c --arg k "file:$f" --rawfile v "$f" '. + {($k): $v}' <<< "$files")"
	done
	for n in $(jq -r --argjson i "$i" ".[\$i]$what | [.. | strings | scan(\"\\\\{\\\\{env:([^}]+)\\\\}\\\\}\") | .[0]] | unique | .[]" "$WORK/steps.json"); do
		case " $ENV_ALLOW " in *" $n "*) ;; *) die "$(label "$i"): {{env:$n}} isn't one of the settings a step may use ($ENV_ALLOW)";; esac
		[ -n "${!n:-}" ] || die "$(label "$i"): it needs the setting $n, which is empty. Set it in your settings file (evtura.env)."
		files="$(jq -c --arg k "env:$n" --arg v "${!n}" '. + {($k): $v}' <<< "$files")"
	done
	jq --argjson i "$i" --slurpfile refs "$REFS" --argjson files "$files" "
		def fill: gsub(\"\\\\{\\\\{(?<k>[^}]+)\\\\}\\\\}\"; (\$files[.k] // \$refs[0][.k] // \"MISSING:\" + .k));
		.[\$i]$what | walk(if type == \"string\" then fill else . end)" "$WORK/steps.json" > "$out"
	if grep -q 'MISSING:' "$out"; then
		die "$(label "$i"): refers to $(grep -o 'MISSING:[^"]*' "$out" | head -n 1 | sed 's/MISSING://'), which isn't created yet. Check the order of the steps in $DIR."
	fi
}

# The workspace UUID a step's resource lives in, looked up by name.
step_workspace() {
	local i="$1" name
	name="$(field "$i" '.body.workspace' | sed -n 's/^{{ws:\(.*\)}}$/\1/p')"
	[ -n "$name" ] || return 0
	find_uuid /workspaces "$name"
}

# --- Live: what Evtura reports for each kind of resource ------------------------

# A jq filter over a resource as GET returns it: "live", or why not.
live_filter() {
	case "$1" in
		/workspaces) echo 'if .clusterSyncStatus.syncedToAllMembers then "live" else "not on every member yet" end';;
		/envoy/nodes) echo 'if .connectionStatus.status == "connected" and .snapshotApplyStatus.status == "succeeded" then "live"
			else "proxy \(.connectionStatus.status // "not connected"), snapshot \(.snapshotApplyStatus.status // "none")" end';;
		/envoy/servers) echo 'if .runtimeStatus.activeOnAllMembers then "live"
			else ([.runtimeStatus.details[]? | select(.status != "up") | "\(.memberId): \(.errorMessage // .status)"] | join("; ") | if . == "" then "not up yet" else . end) end';;
		/secrets/certs|/ai/claude/providers) echo 'if .syncStatus.appliedTo == .syncStatus.outOf and .syncStatus.errors == 0 then "live" else "applied to \(.syncStatus.appliedTo) of \(.syncStatus.outOf) members" end';;
		/validation/workflow/definitions|/workspaces/validation/workflow/definitions) echo 'if .clusterSyncStatus.syncedToAllMembers then "live" else "not on every member yet" end';;
		/envoy/configs) echo 'if .publishStatus.activeOnAllNodes then "live"
			else ([.publishStatus.details[]? | select(.active | not) | "node \(.node): \(.message)"] | join("; ") | if . == "" then "not active on every node yet" else . end) end';;
		/otel/configs) echo 'if .publishStatus.activeOnAllMembers then "live"
			else ([.publishStatus.details[]? | select(.active | not) | "\(.memberId): \(.errorMessage)"] | unique | join("; ") | if . == "" then "not active yet" else . end) end';;
		*) echo '"live"';;
	esac
}

# live_state <path> <uuid>: "live", or what Evtura says instead.
live_state() {
	api GET "$1/$2"
	case "$CODE" in
		200) jq -r "$(live_filter "$1")" "$WORK/reply";;
		404) echo "missing";;
		*) echo "HTTP $CODE";;
	esac
}

# Waits until every step's resource is live, up to PUBLISH_TIMEOUT seconds.
wait_live() {
	local deadline=$(( $(date +%s) + PUBLISH_TIMEOUT )) i state pending
	echo "Waiting for Evtura to report everything live (up to ${PUBLISH_TIMEOUT}s)..."
	: > "$WORK/live"
	while :; do
		pending=0
		for ((i = 0; i < STEPS; i++)); do
			grep -qx "$i" "$WORK/live" && continue
			if is_grant "$i" || is_skipped "$i"; then echo "$i" >> "$WORK/live"; continue; fi
			state="$(live_state "$(field "$i" .path)" "$(get_ref "$(field "$i" .ref)")")"
			if [ "$state" = live ]; then
				echo "$i" >> "$WORK/live"
				printf '  live  %s\n' "$(label "$i")"
			else
				pending=1
				echo "$state" > "$WORK/why.$i"
			fi
		done
		[ "$pending" = 0 ] && return 0
		if [ "$(date +%s)" -ge "$deadline" ]; then
			echo "Not live after ${PUBLISH_TIMEOUT}s:" >&2
			for ((i = 0; i < STEPS; i++)); do
				grep -qx "$i" "$WORK/live" || printf '  %s: %s\n' "$(label "$i")" "$(cat "$WORK/why.$i")" >&2
			done
			echo "Run make demo/configure again to carry on waiting, or make demo/status to look again." >&2
			return 1
		fi
		sleep 3
	done
}

# --- configure ----------------------------------------------------------------

# Waits until a resource Evtura accepted can be read back: creates and updates
# are queued, and later steps may refer to it. With the change's queue entry,
# a refusal stops it with Evtura's reason (a resource it validated, or a
# validation workflow that rejected the change), and a change held by a
# workflow is waited for longer: a run takes seconds to minutes. Otherwise it
# waits up to DEMO_PUBLISH_TIMEOUT: the first changes after a fresh activation
# can take a while.
wait_readable() {
	local path="$1" uuid="$2" after="${3:-0}" what="$4" queue="${5:-}" t=0 limit="$PUBLISH_TIMEOUT" v status="" said=""
	wait_start
	while :; do
		api GET "$path/$uuid"
		if [ "$CODE" = 200 ]; then
			v="$(jq '.versionId // 0' "$WORK/reply")"
			[ "$v" -gt "$after" ] && return 0
		fi
		if [ -n "$queue" ]; then
			api GET "$path/$uuid/queue/$queue"
			if [ "$CODE" = 200 ]; then
				status="$(jq -r '.status // empty' "$WORK/reply")"
				case "$status" in
					failed|error|aborted) die "$what: Evtura refused it: $(jq -r '.statusMessage // .status' "$WORK/reply")";;
					waiting)
						limit=300
						[ -n "$said" ] || { echo "        held by a validation workflow: $(jq -r '.statusMessage // "running"' "$WORK/reply")"; said=1; };;
				esac
			fi
		fi
		t=$((t + 1))
		[ "$t" -le "$limit" ] || die "$what: Evtura accepted it, but hasn't applied it after ${limit}s (HTTP $CODE${status:+, queue: $status}). Look at Evtura's logs (make logs), then run make demo/configure again to carry on; DEMO_PUBLISH_TIMEOUT sets how long to wait."
		waiting "Evtura to apply $what${status:+, queue status $status}" "${limit}s"
		sleep 1
	done
}

# --- confirm --------------------------------------------------------------------

# Steps the user said no to, by index, and their refs.
: > "$WORK/skipped"
is_skipped() { grep -qx "$1" "$WORK/skipped"; }
skip() { echo "$1" >> "$WORK/skipped"; }

# The refs a step's body and admin settings name ({{ws:web}} and so on).
step_refs() {
	jq -r --argjson i "$1" '.[$i] | [(.body, .admin, .grant) | .. | strings | scan("\\{\\{([^}]+)\\}\\}") | .[0]]
		| map(select(startswith("file:") or startswith("env:") | not)) | unique | .[]' "$WORK/steps.json"
}

# 0 to go ahead with a step that's about to be created. A step with no
# confirm text always goes ahead; one that needs a step the user said no to
# never does. DEMO_CONFIRMED=yes: the user already agreed to every step's
# confirm text at once (make demo/ai shows them all in one question).
confirmed() {
	local i="$1" r j
	for r in $(step_refs "$i"); do
		for ((j = 0; j < i; j++)); do
			if [ "$(field "$j" .ref)" = "$r" ] && is_skipped "$j"; then
				printf '  skipped    %s (it needs %s, which was skipped)\n' "$(label "$i")" "$(label "$j")"
				return 1
			fi
		done
	done
	[ -n "$(field "$i" .confirm)" ] || return 0
	[ "${DEMO_CONFIRMED:-}" = yes ] && return 0
	resolve "$i" .confirm "$WORK/confirm"
	prompt_block "$(jq -r '.title' "$WORK/confirm")" \
		What "$(jq -r '.what // empty' "$WORK/confirm")" \
		Cost "$(jq -r '.cost // empty' "$WORK/confirm")" \
		Undo "$(jq -r '.undo // empty' "$WORK/confirm")"
	if prompt_yes; then
		echo ""
		return 0
	fi
	printf '  skipped    %s\n\n' "$(label "$i")"
	return 1
}

# Sets a step's admin settings if they differ, then waits until they read back.
apply_admin() {
	local i="$1" path="$2" uuid="$3" t=0
	[ -n "$(field "$i" .admin)" ] || return 0
	resolve "$i" .admin "$WORK/want-admin"
	# What Evtura returns may hold more than the step gives (defaults such as
	# envoyAdminApiProxy.tls.skipAllVerification): the settings are as wanted
	# when every given field has the given value. Lists compare as sets.
	local same='def covers($w; $h): if ($w | type) == "object" then ($h | type) == "object" and all($w | to_entries[]; . as $e | covers($e.value; $h[$e.key]))
		elif ($w | type) == "array" then ($h | type) == "array" and ($w | sort) == ($h | sort)
		else $w == $h end;
		covers($want[0]; $have)'
	api GET "$path/$uuid/admin"
	[ "$CODE" = 200 ] || die "$(label "$i"): reading its admin settings: HTTP $CODE $(reply_message)"
	if [ "$(jq --slurpfile want "$WORK/want-admin" ". as \$have | $same" "$WORK/reply")" = true ]; then
		return 0
	fi
	# Everything not given stays as it is. snapshot is reported, not set.
	jq --slurpfile want "$WORK/want-admin" 'del(.snapshot) + $want[0]' "$WORK/reply" > "$WORK/admin-body"
	api PUT "$path/$uuid/admin" "$WORK/admin-body"
	case "$CODE" in 2??) ;; *) die "$(label "$i"): setting its admin settings: HTTP $CODE $(reply_message)";; esac
	wait_start
	while :; do
		api GET "$path/$uuid/admin"
		[ "$CODE" = 200 ] && [ "$(jq --slurpfile want "$WORK/want-admin" ". as \$have | $same" "$WORK/reply")" = true ] && break
		t=$((t + 1))
		[ "$t" -le 30 ] || die "$(label "$i"): Evtura accepted its admin settings, but they don't read back after 30s."
		waiting "Evtura to apply $(label "$i")'s admin settings" 30s
		sleep 1
	done
	echo "        sharing and admin settings set"
}

# --- grants ---------------------------------------------------------------------

# A role's identity: its name and the workspaces it's for.
ROLE_KEY='def rkey: {role, workspaces: ((.workspaces // {}) | if has("selected") then .selected |= sort else . end)};'

# grant_roles <step> <out file>: the step's roles with {{...}} filled in.
# Fails (quietly, in a subshell) when a workspace they name is gone.
grant_roles() { ( resolve "$1" .grant.roles "$2" ) 2> /dev/null; }

# grant_user <step>: 0 if the step's user exists. Says why not otherwise.
grant_user() {
	api GET "/users/$(field "$1" .grant.user)"
	case "$CODE" in
		200) return 0;;
		404) return 1;;
		*) die "$(label "$1"): looking up the user: HTTP $CODE $(reply_message)";;
	esac
}

# grant_has <step>: 0 if the user has every role of the step ($WORK/want-roles).
grant_has() {
	api GET "/users/$(field "$1" .grant.user)/admin"
	[ "$CODE" = 200 ] || die "$(label "$1"): reading the user's roles: HTTP $CODE $(reply_message)"
	jq -e --slurpfile want "$WORK/want-roles" "$ROLE_KEY"' [(.roles // [])[] | rkey] as $have
		| all($want[0][] | rkey; . as $w | any($have[]; . == $w))' "$WORK/reply" > /dev/null
}

grant_apply() {
	local i="$1" user
	user="$(field "$i" .grant.user)"
	if ! grant_user "$i"; then
		printf '  skipped    %s (there is no user %s: it isn'"'"'t in SAMPLE_USERS)\n' "$(label "$i")" "$user"
		return 0
	fi
	resolve "$i" .grant.roles "$WORK/want-roles"
	if grant_has "$i"; then
		printf '  exists     %s\n' "$(label "$i")"
		return 0
	fi
	jq --slurpfile want "$WORK/want-roles" "$ROLE_KEY"' {roles: ((.roles // []) + $want[0] | unique_by(rkey))}' \
		"$WORK/reply" > "$WORK/roles-body"
	api PATCH "/users/$user/admin" "$WORK/roles-body"
	case "$CODE" in 2??) ;; *) die "$(label "$i"): HTTP $CODE $(reply_message)";; esac
	grant_has "$i" || die "$(label "$i"): Evtura accepted the roles, but they don't read back."
	printf '  granted    %s\n' "$(label "$i")"
}

grant_revoke() {
	local i="$1" user
	user="$(field "$i" .grant.user)"
	grant_user "$i" || return 0
	# A role for a workspace that's gone went with the workspace.
	grant_roles "$i" "$WORK/want-roles" || return 0
	grant_has "$i" 2> /dev/null || return 0
	jq --slurpfile want "$WORK/want-roles" "$ROLE_KEY"' [$want[0][] | rkey] as $drop
		| {roles: [(.roles // [])[] | select(rkey as $k | any($drop[]; . == $k) | not)]}' "$WORK/reply" > "$WORK/roles-body"
	api PATCH "/users/$user/admin" "$WORK/roles-body"
	case "$CODE" in
		2??) printf '  revoked  %s\n' "$(label "$i")";;
		*) echo "  FAILED   $(label "$i"): HTTP $CODE $(reply_message)" >&2; return 1;;
	esac
}

grant_state() {
	local i="$1"
	grant_user "$i" || { echo "no user $(field "$i" .grant.user)"; return; }
	grant_roles "$i" "$WORK/want-roles" || { echo "its workspace is missing"; return; }
	if grant_has "$i"; then echo granted; else echo "not granted"; fi
}

configure() {
	local update="${1:-}" i path name ws uuid before queue
	for ((i = 0; i < STEPS; i++)); do
		if is_grant "$i"; then
			grant_apply "$i"
			continue
		fi
		path="$(field "$i" .path)"
		name="$(field "$i" .body.name)"
		ws="$(step_workspace "$i")"
		if [ -n "$(field "$i" .body.workspace)" ] && [ -z "$ws" ]; then
			die "$(label "$i"): its workspace doesn't exist"
		fi
		uuid="$(find_uuid "$path" "$name" "$ws")"
		if [ -z "$uuid" ]; then
			if ! confirmed "$i"; then
				skip "$i"
				continue
			fi
			resolve "$i" .body "$WORK/body"
			api POST "$path" "$WORK/body"
			case "$CODE" in 2??) ;; *) die "$(label "$i"): HTTP $CODE $(reply_message)";; esac
			uuid="$(jq -r '.uuid // empty' "$WORK/reply")"
			queue="$(jq -r '.queueUuid // empty' "$WORK/reply")"
			[ -n "$uuid" ] || die "$(label "$i"): Evtura's reply has no uuid: $(cat "$WORK/reply")"
			wait_readable "$path" "$uuid" 0 "$(label "$i")" "$queue"
			printf '  created    %s\n' "$(label "$i")"
		elif [ "$update" = --update ]; then
			resolve "$i" .body "$WORK/body"
			api GET "$path/$uuid"
			before="$(jq '.versionId // 0' "$WORK/reply")"
			api PUT "$path/$uuid" "$WORK/body"
			case "$CODE" in 2??) ;; *) die "$(label "$i"): HTTP $CODE $(reply_message)";; esac
			queue="$(jq -r '.queueUuid // empty' "$WORK/reply")"
			wait_readable "$path" "$uuid" "$before" "$(label "$i")" "$queue"
			printf '  updated    %s\n' "$(label "$i")"
		else
			printf '  exists     %s\n' "$(label "$i")"
		fi
		set_ref "$(field "$i" .ref)" "$uuid"
		apply_admin "$i" "$path" "$uuid"
	done
	wait_live || return 1
	echo "Every demo resource is in place and live in Evtura."
}

# --- reset --------------------------------------------------------------------

reset() {
	local i path name ws uuid t failed=0
	# Grants name workspaces by ref: look the workspaces up, in case the refs
	# file is from another setup.
	for ((i = 0; i < STEPS; i++)); do
		[ "$(field "$i" .path)" = /workspaces ] || continue
		uuid="$(find_uuid /workspaces "$(field "$i" .body.name)")"
		[ -n "$uuid" ] && set_ref "$(field "$i" .ref)" "$uuid"
	done
	for ((i = STEPS - 1; i >= 0; i--)); do
		if is_grant "$i"; then
			grant_revoke "$i" || failed=1
			continue
		fi
		path="$(field "$i" .path)"
		name="$(field "$i" .body.name)"
		ws="$(step_workspace "$i")"
		if [ -n "$(field "$i" .body.workspace)" ] && [ -z "$ws" ]; then
			continue  # its workspace is gone, and it with it
		fi
		uuid="$(find_uuid "$path" "$name" "$ws")"
		[ -n "$uuid" ] || continue
		api DELETE "$path/$uuid"
		case "$CODE" in
			2??) ;;
			404) continue;;
			*) echo "  FAILED   $(label "$i"): HTTP $CODE $(reply_message)" >&2; failed=1; continue;;
		esac
		# Deletes are queued too: the next one may depend on this one being gone.
		t=0
		wait_start
		while :; do
			api GET "$path/$uuid"
			[ "$CODE" = 404 ] && break
			waiting "Evtura to delete $(label "$i")" 60s
			t=$((t + 1))
			if [ "$t" -gt 60 ]; then
				echo "  FAILED   $(label "$i"): Evtura accepted the delete, but it's still there after 60s." >&2
				failed=1
				break
			fi
			sleep 1
		done
		[ "$CODE" = 404 ] && printf '  deleted  %s\n' "$(label "$i")"
	done
	# Forget these steps' refs only: the AI steps (overlays/demo/evtura-ai)
	# share the refs file with the demo's own, and resetting them mustn't
	# forget the demo's workspaces.
	jq --slurpfile steps "$WORK/steps.json" '. as $r | reduce ($steps[0][] | .ref // empty) as $k ($r; del(.[$k]))' \
		"$REFS" > "$WORK/refs" && mv "$WORK/refs" "$REFS"
	return "$failed"
}

# --- status -------------------------------------------------------------------

status() {
	local i path name ws uuid state fault
	for ((i = 0; i < STEPS; i++)); do
		if is_grant "$i"; then
			printf '  %-46s %-36s %s\n' "$(label "$i")" - "$(grant_state "$i")"
			continue
		fi
		path="$(field "$i" .path)"
		name="$(field "$i" .body.name)"
		ws="$(step_workspace "$i")"
		uuid=""
		if [ -z "$(field "$i" .body.workspace)" ] || [ -n "$ws" ]; then
			uuid="$(find_uuid "$path" "$name" "$ws")"
		fi
		if [ -z "$uuid" ]; then
			state=missing
		else
			state="$(live_state "$path" "$uuid")"
			if [ "$path" = /envoy/configs ] && [ "$state" != missing ]; then
				api GET "$path/$uuid"
				fault="$(jq -r '[.. | objects | (.typedPerFilterConfig // .typed_per_filter_config)? // empty | .["envoy.filters.http.fault"]? // empty
					| "abort \(.abort.percentage.numerator // 0)%, delay \(.delay.percentage.numerator // 0)%"] | unique | first // empty' "$WORK/reply")"
				[ -n "$fault" ] && state="$state; fault: $fault"
			fi
		fi
		printf '  %-46s %-36s %s\n' "$(label "$i")" "${uuid:--}" "$state"
	done
}

# --- fault --------------------------------------------------------------------

# fault <config> <abort %> <delay %> <delay ms>: the config's own body with
# the fault filter's per-route settings on each of its routes. Evtura accepts
# it because www-edge lists the fault filter in configurableHttpFilters, and
# it applies to that config's routes only.
fault() {
	local config="$1" abort="$2" delay="$3" delay_ms="$4" i found="" uuid before t
	for v in "$abort" "$delay"; do
		case "$v" in ''|*[!0-9]*) die "the percentages must be whole numbers from 0 to 100, not '$v'";; esac
		[ "$v" -le 100 ] || die "the percentages must be whole numbers from 0 to 100, not '$v'"
	done
	case "$delay_ms" in ''|*[!0-9]*) die "the delay must be a whole number of milliseconds, not '$delay_ms'";; esac
	for ((i = 0; i < STEPS; i++)); do
		if [ "$(field "$i" .path)" = /envoy/configs ] && [ "$(field "$i" .body.name)" = "$config" ]; then found="$i"; fi
	done
	[ -n "$found" ] || die "there's no Envoy config called '$config'. The demo's are: $(jq -r '[.[] | select(.path == "/envoy/configs") | .body.name] | join(", ")' "$WORK/steps.json")"
	resolve "$found" .body "$WORK/body"
	if [ "$abort" != 0 ] || [ "$delay" != 0 ]; then
		jq --argjson a "$abort" --argjson d "$delay" --arg ms "$delay_ms" '
			({"@type": "type.googleapis.com/envoy.extensions.filters.http.fault.v3.HTTPFault"}
			+ (if $a > 0 then {abort: {http_status: 503, percentage: {numerator: $a, denominator: "HUNDRED"}}} else {} end)
			+ (if $d > 0 then {delay: {fixed_delay: "\(($ms | tonumber) / 1000)s", percentage: {numerator: $d, denominator: "HUNDRED"}}} else {} end))
			as $f
			| (.resources[] | select(.type == "evtura.v1.RouteSet" or .type == "envoy.config.route.v3.VirtualHost")
				| .data.routes[] | select(.route)) |= . + {typed_per_filter_config: {"envoy.filters.http.fault": $f}}' \
			"$WORK/body" > "$WORK/fault-body" && mv "$WORK/fault-body" "$WORK/body"
	fi
	uuid="$(find_uuid /envoy/configs "$config" "$(step_workspace "$found")")"
	[ -n "$uuid" ] || die "$config doesn't exist in Evtura. make demo/configure creates it."
	api GET "/envoy/configs/$uuid"
	before="$(jq '.versionId // 0' "$WORK/reply")"
	api PUT "/envoy/configs/$uuid" "$WORK/body"
	case "$CODE" in 2??) ;; *) die "$config: HTTP $CODE $(reply_message)";; esac
	wait_readable /envoy/configs "$uuid" "$before" "$config"
	t=0
	wait_start
	while [ "$(live_state /envoy/configs "$uuid")" != live ]; do
		waiting "$config's change to be live on every node" "${PUBLISH_TIMEOUT}s"
		t=$((t + 1))
		[ "$t" -le "$PUBLISH_TIMEOUT" ] || die "$config: the change isn't live on every node after ${PUBLISH_TIMEOUT}s: $(live_state /envoy/configs "$uuid")"
		sleep 1
	done
	if [ "$abort" = 0 ] && [ "$delay" = 0 ]; then
		echo "$config: no fault. Live on every node."
	else
		echo "$config: abort $abort% (503), delay $delay% (${delay_ms}ms) on its routes. Live on every node."
	fi
}

# --- verify -------------------------------------------------------------------

# grafana_conf: curl settings with Grafana's admin login, in $WORK only.
grafana_conf() {
	printf 'user = "admin:%s"\n' "$(printf '%s' "${GRAFANA_ADMIN_PASSWORD:-admin}" | sed 's/\\/\\\\/g; s/"/\\"/g')" > "$WORK/grafana.conf"
}

# prom <store> <query> [<lookback>]: an instant query on one workspace's
# metric store, through Grafana. A lookback of 1m counts only series written
# in the last minute (Prometheus's default is 5m).
prom() {
	[ -f "$WORK/grafana.conf" ] || grafana_conf
	curl -fsS --max-time 10 -K "$WORK/grafana.conf" --get "$GRAFANA/api/datasources/proxy/uid/prom-$1/api/v1/query" \
		--data-urlencode "query=$2" ${3:+--data-urlencode "lookback_delta=$3"}
}
# value <store> <query>: the first result's value, or empty.
value() { prom "$1" "$2" 2> /dev/null | jq -r '.data.result[0].value[1] // empty'; }

# Each sample user's roles (50-access.json): their own workspace's resources
# (200), not another team's (403), their own workspace (200) but not another
# team's (403), and a workspace list holding just their own. Uses ok/fail
# from verify. A key made seconds ago may be refused (401) by a member that
# hasn't caught up, so a 401 is retried.
team_check() {
	local entry who ws other uuid other_uuid path want code t bad="" skipped="" checked=""
	for entry in izzy:infra:web walter:web:sales sam:sales:support suzy:support:infra; do
		who="${entry%%:*}"; ws="${entry#*:}"; other="${ws#*:}"; ws="${ws%%:*}"
		if [ ! -s "$KEYS/$who.key" ]; then skipped="$skipped $who"; continue; fi
		printf 'header = "Authorization: Bearer %s"\n' "$(tr -d '\n' < "$KEYS/$who.key")" > "$WORK/$who.conf"
		uuid="$(get_ref "ws:$ws")"
		other_uuid="$(get_ref "ws:$other")"
		[ -n "$uuid" ] && [ -n "$other_uuid" ] || { bad="$bad $who (workspaces unknown: run make demo/configure);"; continue; }
		for want in "200 /envoy/configs?workspace=$uuid" "403 /envoy/configs?workspace=$other_uuid" \
			"200 /workspaces/$uuid" "403 /workspaces/$other_uuid" "200 /workspaces"; do
			path="${want#* }"; want="${want%% *}"
			t=0
			wait_start
			while :; do
				code="$(curl -s -o "$WORK/team-reply" -w '%{http_code}' --max-time 10 -K "$WORK/$who.conf" --cacert "$CA" "$API$path")"
				[ "$code" = "$want" ] && break
				waiting "Evtura to accept $who's key (HTTP $code)" "10 tries"
				t=$((t + 1))
				{ [ "$code" = 401 ] && [ "$t" -le 10 ]; } || { bad="$bad $who GET $path: HTTP $code, expected $want;"; break; }
				sleep 2
			done
		done
		# The last reply is the workspace list: just their own workspace.
		if [ "$code" = 200 ] && ! jq -e --arg u "$uuid" '[.items[].uuid] == [$u] and .total == 1' "$WORK/team-reply" > /dev/null; then
			bad="$bad $who GET /workspaces: expected just $ws, got $(jq -c '[.items[]?.name]' "$WORK/team-reply");"
		fi
		checked="$checked $who"
	done
	if [ -n "$skipped" ]; then
		echo "  skip  Team access, as:$skipped (no key in $KEYS/: not in SAMPLE_USERS)"
	fi
	if [ -z "$bad" ] && [ -n "$checked" ]; then
		ok "Each sample user sees their own workspace only, and lists just that one:$checked"
	elif [ -n "$bad" ]; then
		fail "Team access:$bad"
	fi
}

# The nodes' admin API through Evtura's admin proxy, as Izzy (allowed:
# 50-access.json) and as Walter (not: web shares the nodes, but has no
# role on them). Uses ok/fail from verify.
admin_check() {
	local who want n uuid code t bad="" skipped=""
	for who in izzy walter; do
		if [ ! -s "$KEYS/$who.key" ]; then skipped="$skipped $who"; continue; fi
		printf 'header = "Authorization: Bearer %s"\n' "$(tr -d '\n' < "$KEYS/$who.key")" > "$WORK/$who.conf"
	done
	for n in envoy-infra-0 envoy-infra-1; do
		uuid="$(get_ref "node:$n")"
		[ -n "$uuid" ] || { bad="$bad $n (unknown: run make demo/configure);"; continue; }
		for who in izzy walter; do
			[ -f "$WORK/$who.conf" ] || continue
			if [ "$who" = izzy ]; then want=200; else want=403; fi
			t=0
			wait_start
			while :; do
				code="$(curl -s -o "$WORK/admin-reply" -w '%{http_code}' --max-time 10 -K "$WORK/$who.conf" --cacert "$CA" \
					"$API/envoy/nodes/$uuid/envoy-admin/ready")"
				[ "$code" = "$want" ] && break
				waiting "$n's admin API as $who to answer $want (HTTP $code)" "10 tries"
				t=$((t + 1))
				[ "$t" -le 10 ] || { bad="$bad $n as $who: HTTP $code, expected $want ($(head -c 200 "$WORK/admin-reply"));"; break; }
				sleep 2
			done
		done
	done
	if [ -n "$skipped" ]; then
		echo "  skip  The admin API through Evtura, as:$skipped (no key in $KEYS/: not in SAMPLE_USERS)"
	fi
	if [ -z "$bad" ]; then
		[ -f "$WORK/izzy.conf" ] && ok "The nodes' admin API answers Izzy through Evtura's admin proxy (mutual TLS to each node)"
		[ -f "$WORK/walter.conf" ] && ok "The nodes' admin API refuses Walter (403): only the infra team may use it"
	else
		fail "Admin API through Evtura:$bad"
	fi
}

verify() {
	local failed=0 i n t ws want got bad
	ok() { printf '  ok    %s\n' "$*"; }
	fail() { printf '  FAIL  %s\n' "$*"; failed=1; }
	echo "Verifying the demo end to end"

	bad=""
	for n in envoy-infra-0 envoy-infra-1; do
		uuid="$(get_ref "node:$n")"
		[ -n "$uuid" ] || { bad="$bad $n (unknown: run make demo/configure)"; continue; }
		state="$(live_state /envoy/nodes "$uuid")"
		[ "$state" = live ] || bad="$bad $n ($state)"
	done
	if [ -z "$bad" ]; then ok "Both proxies connected to infra-xds, with their snapshot applied"; else fail "Proxies:$bad"; fi

	bad=""
	for ((i = 0; i < STEPS; i++)); do
		[ "$(field "$i" .path)" = /envoy/nodes ] && continue
		is_grant "$i" && continue
		state="$(live_state "$(field "$i" .path)" "$(get_ref "$(field "$i" .ref)")")"
		[ "$state" = live ] || bad="$bad; $(label "$i"): $state"
	done
	if [ -z "$bad" ]; then ok "Every Evtura resource is live"; else fail "Not live${bad#;}"; fi

	# Plain HTTP (www-edge's port 80).
	bad=""
	for r in "www.example.com /get www-backends" "www.example.com /sales/get sales" "www.example.com /sales/health sales" \
		"www.example.com /support/get support"; do
		set -- $r
		t=0
		wait_start
		while :; do
			code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 -H "Host: $1" "$ENVOY$2")"
			[ "$code" = 200 ] && break
			waiting "http://$1$2 to answer (HTTP $code)" "10 tries"
			t=$((t + 1))
			[ "$t" -le 10 ] || { bad="$bad $1$2 ($3): HTTP $code;"; break; }
			sleep 2
		done
	done
	if [ -z "$bad" ]; then ok "Every www.example.com route answers over HTTP: /, /sales, /support"; else fail "Routes over HTTP:$bad"; fi

	# HTTPS (port 443). Each name is checked against the demo CA, so a wrong
	# certificate fails as surely as no answer: sales.example.com must get
	# Sales' own, www.example.com IT Web's.
	bad=""
	for r in "www.example.com /get www-backends" "www.example.com /sales/get sales" "www.example.com /support/get support" \
		"sales.example.com /get sales-site"; do
		set -- $r
		t=0
		wait_start
		while :; do
			code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 --cacert "$DEMO_CA" \
				--resolve "$1:$ENVOY_TLS_PORT:127.0.0.1" "https://$1:$ENVOY_TLS_PORT$2" 2> "$WORK/tls.err")"
			[ "$code" = 200 ] && break
			waiting "https://$1$2 to answer (HTTP $code)" "10 tries"
			t=$((t + 1))
			[ "$t" -le 10 ] || { bad="$bad $1$2 ($3): HTTP $code $(tr -d '\n' < "$WORK/tls.err");"; break; }
			sleep 2
		done
	done
	if [ -z "$bad" ]; then ok "Every route answers over HTTPS, each name with its own certificate: www.example.com (/, /sales, /support), sales.example.com"; else fail "Routes over HTTPS:$bad"; fi

	# Sales' site has its own certificate, so Evtura serves it over HTTPS only.
	code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 -H "Host: sales.example.com" "$ENVOY/get")"
	if [ "$code" = 421 ]; then ok "sales.example.com refuses plain HTTP (421): it's served only under Sales' certificate"; else fail "sales.example.com over plain HTTP: HTTP $code, expected 421"; fi

	# The nodes' admin API, through Evtura's admin proxy: the infra team only.
	admin_check

	# Each sample user's roles: their own team's workspace only.
	team_check

	# Each workspace's own metric store, read through Grafana.
	for ws in infra web sales support; do
		t=0
		wait_start
		while :; do
			n="$(value "$ws" 'count({__name__!=""})')"
			[ "${n:-0}" -gt 0 ] 2> /dev/null && break
			waiting "prometheus-$ws's first metrics" 90s
			t=$((t + 1))
			[ "$t" -le 18 ] || break
			sleep 5
		done
		if [ "${n:-0}" -gt 0 ] 2> /dev/null; then ok "prometheus-$ws has $ws's metrics ($n series)"; else fail "prometheus-$ws has no series after 90s"; fi
	done

	# Each team's store holds its own workspace's data and nothing else: one
	# evtura_workspace, its own, data points of its own configs only, and none
	# of the proxies' own data (that goes to infra). Only series written in the
	# last minute: a series from before a change isn't a leak.
	for ws in web sales support; do
		uuid="$(get_ref "ws:$ws")"
		want="$(jq -r --arg ws "$ws" '[.[] | select(.path == "/envoy/configs" and .body.workspace == "{{ws:\($ws)}}") | .ref] | .[]' "$WORK/steps.json" \
			| while read -r ref; do get_ref "$ref"; done | sort | tr '\n' ' ')"
		got="$(prom "$ws" 'count by (evtura_uuids) ({evtura_uuids!=""})' 1m \
			| jq -r '[.data.result[].metric.evtura_uuids | fromjson | .[]] | unique | .[]' | sort | tr '\n' ' ')"
		wss="$(prom "$ws" 'count by (evtura_workspace) ({evtura_workspace!=""})' 1m | jq -r '[.data.result[].metric.evtura_workspace] | unique | join(" ")')"
		node="$(value "$ws" 'count({evtura_scope!="", evtura_scope!="workspace"})')"
		extra=""
		for u in $got; do case " $want " in *" $u "*) ;; *) extra="$extra $u";; esac; done
		if [ -z "$got" ]; then
			fail "prometheus-$ws: no per-config series yet"
		elif [ "$wss" != "$uuid" ]; then
			fail "prometheus-$ws holds data of workspace(s) ${wss:-none}, expected only $ws's ($uuid)"
		elif [ -n "$extra" ]; then
			fail "prometheus-$ws has data points of configs that aren't $ws's:$extra"
		elif [ "${node:-0}" != 0 ]; then
			fail "prometheus-$ws has $node series of the proxies' own data, which only infra should get"
		else
			ok "prometheus-$ws holds only workspace $ws ($uuid): its own configs ($(echo "$got" | wc -w | tr -d ' ') of $(echo "$want" | wc -w | tr -d ' ') reporting), none of the proxies' own data"
		fi
	done

	# Infra gets a copy of every team's data, taken before the workspace
	# connector splits it. Checked by presence, not by comparing counts: both
	# infra's store and the team's own store have the team's request counter,
	# written in the last minute. Retried for up to 90s, as a fresh deploy's
	# first data points take a moment.
	missing=""
	for entry in web:web-frontend "sales:sales-api|sales-web" support:support-api; do
		ws="${entry%%:*}"; clusters="${entry#*:}"
		q="count(cluster_upstream_rq_total{envoy_cluster_name=~\"$clusters\"})"
		t=0
		wait_start
		while :; do
			a="$(prom infra "$q" 1m 2> /dev/null | jq -r '.data.result[0].value[1] // empty')"
			b="$(prom "$ws" "$q" 1m 2> /dev/null | jq -r '.data.result[0].value[1] // empty')"
			[ "${a:-0}" -gt 0 ] 2> /dev/null && [ "${b:-0}" -gt 0 ] 2> /dev/null && break
			waiting "$ws's requests in prometheus-infra and prometheus-$ws" 90s
			t=$((t + 1))
			[ "$t" -le 18 ] || break
			sleep 5
		done
		[ "${a:-0}" -gt 0 ] 2> /dev/null || missing="$missing $ws (prometheus-infra)"
		[ "${b:-0}" -gt 0 ] 2> /dev/null || missing="$missing $ws (prometheus-$ws)"
	done
	if [ -z "$missing" ]; then ok "prometheus-infra also receives each team's requests: web, sales, support"; else fail "No recent requests after 90s for:$missing"; fi

	bad=""
	for uid in evtura-infra evtura-web evtura-sales evtura-support evtura-separation; do
		code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$GRAFANA/api/dashboards/uid/$uid")"
		[ "$code" = 200 ] || bad="$bad $uid (HTTP $code)"
	done
	if [ -z "$bad" ]; then ok "Grafana has the Infra, Web, Sales, Support and Separation check dashboards"; else fail "Grafana dashboards:$bad"; fi
	return "$failed"
}

# --- stores -------------------------------------------------------------------

# One line per metric store: its series now, and the workspaces (by name, from
# make demo/configure's references) whose data it holds. A team store's from
# the connector's evtura_workspace; infra's, taken before the connector, from
# the attribution processor's evtura_workspaces (a JSON list each).
stores() {
	local ws n names u name
	for ws in infra web sales support; do
		n="$(value "$ws" 'count({__name__!=""})')"
		if [ -z "$n" ]; then
			if prom "$ws" 'vector(1)' > /dev/null 2>&1; then n=0; else
				printf '  %-24s %s\n' "prometheus-$ws" "not answering (through Grafana at $GRAFANA)"; continue
			fi
		fi
		names=""
		for u in $( (prom "$ws" 'count by (evtura_workspace) ({evtura_workspace!=""})'; prom "$ws" 'count by (evtura_workspaces) ({evtura_workspaces!=""})') 2> /dev/null \
			| jq -r '.data.result[].metric | .evtura_workspace // (.evtura_workspaces | fromjson | .[])' | sort -u); do
			name="$(jq -r --arg u "$u" 'to_entries[] | select(.value == $u and (.key | startswith("ws:"))) | .key[3:]' "$REFS" 2> /dev/null)"
			names="$names ${name:-$u}"
		done
		printf '  %-24s %-14s %s\n' "prometheus-$ws" "$n series" "workspaces in its data:${names:- none}"
	done
}

# --- annotate -----------------------------------------------------------------

# Never fails the caller: no Grafana just means no mark.
annotate() {
	grafana_conf
	jq -n --arg text "$1" '{time: (now * 1000 | floor), tags: ["evtura-demo"], text: $text}' > "$WORK/annotation.json"
	curl -sS -o /dev/null --max-time 5 -K "$WORK/grafana.conf" -H 'Content-Type: application/json' \
		-X POST "$GRAFANA/api/annotations" --data-binary "@$WORK/annotation.json" 2> /dev/null || true
}

# 0 if every step's resource exists (grants aside): the AI steps use it to
# tell whether they're set up.
exists() {
	local i path name ws
	for ((i = 0; i < STEPS; i++)); do
		is_grant "$i" && continue
		path="$(field "$i" .path)"
		name="$(field "$i" .body.name)"
		ws="$(step_workspace "$i")"
		if [ -n "$(field "$i" .body.workspace)" ] && [ -z "$ws" ]; then return 1; fi
		[ -n "$(find_uuid "$path" "$name" "$ws")" ] || return 1
	done
	return 0
}

cmd="${1:-}"
[ $# -gt 0 ] && shift
case "$cmd" in
	configure) configure "${1:-}";;
	reset) reset;;
	status) status;;
	exists) exists;;
	fault) [ $# = 4 ] || die "usage: $0 fault <config> <abort %> <delay %> <delay ms>"; fault "$@";;
	verify) verify;;
	stores) stores;;
	annotate) annotate "${1:-}";;
	*) sed -n '5,/^set -u/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 2;;
esac
