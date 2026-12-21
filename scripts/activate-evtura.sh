#!/bin/bash
# Copyright © 2026 Evtura LLC.
# SPDX-License-Identifier: Apache-2.0

# Submits an activation code to a Deployment, or reports its activation state,
# and then keeps a long-lived admin API key in a local file.
# Run by `make activate` and `make deploy`, which set the modes:
#   activate  PUT the code, with DEPLOYMENT_NAME as the Deployment's name.
#             Anything but a 200 fails.
#   deploy    The same, but a Deployment that is already active stays healthy
#             whatever happens to the code, so a failure only warns.
#   hint      No code is set. Fails, saying to add ACTIVATION_CODE to the
#             settings file, if the Deployment is waiting for activation;
#             otherwise (active, or the state can't be read) never fails. An
#             active Deployment gets DEPLOYMENT_NAME as its name (a PATCH;
#             none when it's empty), and only a warning if that fails.
# In every mode, once the Deployment is known to be active, ensure_api_key
# makes sure API_KEY_FILE holds an admin API key with at least a month left,
# and that the curl config file next to it (keys/admin.curlrc, for curl -K;
# scripts/lib-curlrc.sh) holds the same key.
#
# Two key files, named by the environment (the Makefile exports both):
#   BOOTSTRAP_KEY_FILE  The key the pods got as ADMIN_BOOTSTRAP_API_KEY on the
#                       last `make deploy`. Tried first on every call.
#   API_KEY_FILE        The long-lived key this script creates. Tried when the
#                       bootstrap key is refused: a stopped Deployment whose
#                       admin user still has a valid key doesn't take a
#                       bootstrap key, and one older than 24 hours has expired.
#
# The code comes from the environment (ACTIVATION_CODE), not from arguments,
# and reaches curl on stdin: printf is a shell builtin, so it never appears in
# a process listing. Never print it, or either key. DEPLOYMENT_NAME comes from
# the environment too; empty, the Deployment has no name.
set -u
# shellcheck source=lib-curlrc.sh
. "$(dirname "$0")/lib-curlrc.sh"

MODE="${1:?usage: $0 activate|deploy|hint <api url> <api ca cert> <timeout seconds>}"
API_URL="${2:?usage: $0 activate|deploy|hint <api url> <api ca cert> <timeout seconds>}"
API_CA="${3:?usage: $0 activate|deploy|hint <api url> <api ca cert> <timeout seconds>}"
TIMEOUT="${4:?usage: $0 activate|deploy|hint <api url> <api ca cert> <timeout seconds>}"
BOOTSTRAP_KEY_FILE="${BOOTSTRAP_KEY_FILE:-keys/bootstrap.key}"
API_KEY_FILE="${API_KEY_FILE:-keys/admin.key}"

ACTIVATION_URL="$API_URL/api/v1/activation"
# The built-in admin user's API keys.
KEYS_URL="$API_URL/api/v1/users/admin/api-keys"
# Marks the keys this script creates, so they can be told apart in the admin
# user's key list (and grepped for). Don't change it: keys created under an
# older text would no longer be recognised, and a new one would be made.
#
# evtura builds up to and including 0.1.0-beta.0300d05 accept a description
# on create but don't store it, so the list has none. Until that's fixed the
# key is found by its uuid instead, which is kept next to it in
# API_KEY_FILE.uuid; the description is the fallback when that file is gone.
API_KEY_DESCRIPTION="evtura-demo-managed-api-key"
API_KEY_UUID_FILE="$API_KEY_FILE.uuid"
# A Go duration, one year.
API_KEY_LIFETIME="8760h"
# Replace the key when it has less than this left, 30 days.
API_KEY_RENEW_SECONDS=2592000
# A new key reaches each Evtura member only when that member applies the
# replicated user record (each member checks keys against its own in-memory
# copy). Until then that member
# answers 401 to it, and calls through the Service land on any member. So a
# new key counts as ready once this many calls in a row accept it, within
# KEY_SPREAD_SECONDS.
KEY_SPREAD_CALLS=9
KEY_SPREAD_SECONDS=60
# One PUT makes up to two portal calls, which evtura bounds at 2 minutes.
CALL_LIMIT=130
# Only used when a reply has no Retry-After, or there was no reply at all.
RETRY_REPLY_SECONDS=5
RETRY_CONNECT_SECONDS=2
# `make deploy` with no code doesn't otherwise wait for the API, so the hint
# gives it a bounded chance to answer.
HINT_WAIT_SECONDS=60

WORK_DIR="$(mktemp -d)" || exit 1
trap 'rm -rf "$WORK_DIR"' EXIT
BODY="$WORK_DIR/body"
HEADERS="$WORK_DIR/headers"
: > "$BODY"
: > "$HEADERS"
STATUS=""
CURL_RC=0

# A key file's key, empty if there's no such file.
read_key() {
	[ -f "$1" ] && tr -d '[:space:]' < "$1"
}
BOOTSTRAP_KEY="$(read_key "$BOOTSTRAP_KEY_FILE")"
SAVED_API_KEY="$(read_key "$API_KEY_FILE")"
# The key the last call was made with.
AUTH_KEY=""

# Runs a call with the bootstrap key and, if that's refused with a 401, with
# the saved API key. AUTH_KEY is left at the key whose answer is in STATUS.
try_keys() {
	local key
	for key in "$BOOTSTRAP_KEY" "$SAVED_API_KEY"; do
		[ -n "$key" ] || continue
		AUTH_KEY="$key"
		"$@"
		if [ "$CURL_RC" -ne 0 ] || [ "$STATUS" != "401" ]; then
			return 0
		fi
	done
	return 0
}

# The reply's "state" field, without needing jq. A reply refused before it
# reached the activation code (401, 403) has none.
reply_state() {
	sed -n 's/.*"state"[[:space:]]*:[[:space:]]*"\([a-z_]*\)".*/\1/p' "$BODY"
}

reply_reason() {
	sed -n 's/.*"reason"[[:space:]]*:[[:space:]]*"\([A-Za-z_]*\)".*/\1/p' "$BODY"
}

# Retry-After in seconds, empty if absent or not a plain number of seconds.
retry_after() {
	tr -d '\r' < "$HEADERS" | sed -n 's/^[Rr][Ee][Tt][Rr][Yy]-[Aa][Ff][Tt][Ee][Rr]:[[:space:]]*\([0-9][0-9]*\)[[:space:]]*$/\1/p' | tail -n 1
}

# $1 as a JSON string's contents: backslashes and double quotes escaped. The
# code and the name can't hold control characters: the checks below refuse
# them before anything is sent.
json_escape() {
	local v="${1//\\/\\\\}"
	printf '%s' "${v//\"/\\\"}"
}

# The deploymentName member to send, with its leading comma; empty when
# DEPLOYMENT_NAME is, so the Deployment has no name.
name_member() {
	[ -n "${DEPLOYMENT_NAME:-}" ] && printf ',"deploymentName":"%s"' "$(json_escape "$DEPLOYMENT_NAME")"
	return 0
}

put_code() {
	: > "$BODY"
	: > "$HEADERS"
	STATUS="$(printf '{"activationCode":"%s"%s}' "$(json_escape "$ACTIVATION_CODE")" "$(name_member)" | \
		curl --cacert "$API_CA" -sS --connect-timeout 5 --max-time "$CALL_LIMIT" \
		-o "$BODY" -D "$HEADERS" -w '%{http_code}' -X PUT "$ACTIVATION_URL" \
		-H "Authorization: Bearer $AUTH_KEY" -H "Content-Type: application/json" -d @- 2> "$WORK_DIR/curl-error")"
	CURL_RC=$?
}

# PATCHes the Deployment's name alone: DEPLOYMENT_NAME, or null for none.
patch_name() {
	local name="null"
	[ -n "${DEPLOYMENT_NAME:-}" ] && name="\"$(json_escape "$DEPLOYMENT_NAME")\""
	: > "$BODY"
	: > "$HEADERS"
	STATUS="$(printf '{"deploymentName":%s}' "$name" | \
		curl --cacert "$API_CA" -sS --connect-timeout 5 --max-time "$CALL_LIMIT" \
		-o "$BODY" -D "$HEADERS" -w '%{http_code}' -X PATCH "$ACTIVATION_URL" \
		-H "Authorization: Bearer $AUTH_KEY" -H "Content-Type: application/merge-patch+json" -d @- 2> "$WORK_DIR/curl-error")"
	CURL_RC=$?
}

# Gives an active Deployment DEPLOYMENT_NAME as its name. Unset or empty, it
# sends null, clearing a name set earlier (through the API too): the settings
# file is what decides the name, and with none the portal shows the activation
# code's name. Evtura answers 200 without contacting the portal when the name
# is already the one it has. A failure only warns: the Deployment keeps
# serving under its old name.
sync_name() {
	try_keys patch_name
	if [ "$CURL_RC" -eq 0 ] && [ "$STATUS" = "200" ]; then
		[ "$(reply_message)" = "The name is already this Deployment's name." ] || echo "$(reply_message)"
		return 0
	fi
	if [ "$CURL_RC" -ne 0 ]; then
		echo "Warning: could not set the Deployment's name: $(cat "$WORK_DIR/curl-error")" >&2
	else
		echo "Warning: could not set the Deployment's name (HTTP $STATUS): $(reply_message)" >&2
	fi
	return 0
}

get_state() {
	: > "$BODY"
	: > "$HEADERS"
	STATUS="$(curl --cacert "$API_CA" -sS --connect-timeout 5 --max-time 15 -o "$BODY" -D "$HEADERS" -w '%{http_code}' \
		"$ACTIVATION_URL" -H "Authorization: Bearer $AUTH_KEY" 2> "$WORK_DIR/curl-error")"
	CURL_RC=$?
}

# GET the admin user's API keys with AUTH_KEY.
list_keys() {
	: > "$BODY"
	: > "$HEADERS"
	STATUS="$(curl --cacert "$API_CA" -sS --connect-timeout 5 --max-time 15 -o "$BODY" -D "$HEADERS" -w '%{http_code}' \
		"$KEYS_URL" -H "Authorization: Bearer $AUTH_KEY" 2> "$WORK_DIR/curl-error")"
	CURL_RC=$?
}

# POST a new admin API key with AUTH_KEY. The reply holds it, once.
create_key() {
	: > "$BODY"
	: > "$HEADERS"
	STATUS="$(printf '{"description":"%s","expiresIn":"%s"}' "$API_KEY_DESCRIPTION" "$API_KEY_LIFETIME" | \
		curl --cacert "$API_CA" -sS --connect-timeout 5 --max-time 30 -o "$BODY" -D "$HEADERS" -w '%{http_code}' -X POST "$KEYS_URL" \
		-H "Authorization: Bearer $AUTH_KEY" -H "Content-Type: application/json" -d @- 2> "$WORK_DIR/curl-error")"
	CURL_RC=$?
}

# Whether the Deployment is serving, for when a reply didn't say and the key
# may be stale: while it waits for activation every path but the activation
# route answers 503, whoever asks. No key is sent.
is_serving() {
	local status
	status="$(curl --cacert "$API_CA" -sS --connect-timeout 5 --max-time 15 -o /dev/null -w '%{http_code}' "$API_URL/api/v1/workspaces" 2> /dev/null)" || return 1
	[ "$status" != "503" ] && [ "$status" != "000" ]
}

# curl exit codes that mean nothing is listening yet. A refused connection is
# 7. Through kind's published port it's usually 35 instead: Docker's port proxy
# accepts the connection, then closes it when it has nowhere to forward it, so
# curl fails in the TLS handshake. 52 and 56 are the same thing a little later,
# when a pod goes away during a rollout. A bad certificate is 60, and stops.
not_listening() {
	case "$CURL_RC" in
		7|35|52|56) return 0;;
	esac
	return 1
}

print_reply() {
	if [ -s "$BODY" ]; then
		cat "$BODY"
		[ -n "$(tail -c 1 "$BODY")" ] && echo
	fi
	return 0
}

key_hint() {
	echo "The member that answered accepts neither the key in $BOOTSTRAP_KEY_FILE nor the one in $API_KEY_FILE. A bootstrap key lasts 24 hours, and only works once the pods have restarted with it: run make deploy for a new one. See https://evtura.ai/docs/getting-started/demo" >&2
}

reply_message() {
	sed -n 's/.*"message"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$BODY"
}

# The settings file the Makefile read, for messages. The Makefile exports it.
SETTINGS_FILE="${ENV_FILE:-evtura.env}"

# What to do after an activation code was refused, or was missing.
next_step_after_code() {
	echo "" >&2
	echo "Get a new activation code from the Evtura portal (codes expire within 24 hours), set it in $SETTINGS_FILE:" >&2
	echo "" >&2
	echo "    ACTIVATION_CODE=<code>" >&2
	echo "" >&2
	echo "then run make deploy again. It picks up where it stopped; make activate does only the activation." >&2
}

hint_activate() {
	echo "Next: set ACTIVATION_CODE=<code> in $SETTINGS_FILE and run make activate (see https://evtura.ai/docs/getting-started/demo)."
}

# The Deployment is waiting for a code and none is set: say exactly what to
# do, and fail, because a Deployment that serves nothing isn't deployed yet.
need_code() {
	echo "" >&2
	echo "This Deployment is $1 and no ACTIVATION_CODE is set, so it serves nothing yet." >&2
	next_step_after_code
	exit 1
}

# UTC time this many seconds from now, as the API writes it. BSD date (macOS)
# takes -r <seconds>, GNU date takes -d @<seconds>.
utc_after() {
	local at=$(( $(date +%s) + $1 ))
	date -u -r "$at" +%Y-%m-%dT%H:%M:%SZ 2> /dev/null || date -u -d "@$at" +%Y-%m-%dT%H:%M:%SZ
}

# The expiresAt of the key in API_KEY_FILE according to the list reply, empty
# if it isn't listed: the key with the saved uuid or, with no uuid saved, the
# latest of the keys with this script's description. Each key is a flat JSON
# object, so the list splits into one line per key at the closing braces.
managed_key_expiry() {
	local mark
	mark="$(read_key "$API_KEY_UUID_FILE")"
	mark="${mark:-$API_KEY_DESCRIPTION}"
	tr '}' '\n' < "$BODY" | grep -F "\"$mark\"" | \
		sed -n 's/.*"expiresAt"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | sort | tail -n 1
}

# Deletes the admin user's expired API keys, going by the list reply in BODY.
# Every deploy adds a bootstrap key that expires within a day, expired keys
# stay listed, and a user can have 10 keys at most, so without this no key
# could be created after a few deploys. An expired key opens nothing, so
# nothing is lost, and a failed delete only means it's tried again next time.
prune_expired_keys() {
	local now uuid expires
	now="$(utc_after 0)"
	tr '}' '\n' < "$BODY" > "$WORK_DIR/keys"
	while IFS= read -r line; do
		uuid="$(printf '%s' "$line" | sed -n 's/.*"uuid"[[:space:]]*:[[:space:]]*"\([0-9A-Fa-f-]*\)".*/\1/p')"
		expires="$(printf '%s' "$line" | sed -n 's/.*"expiresAt"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')"
		[ -n "$uuid" ] && [ -n "$expires" ] || continue
		[[ "${expires:0:19}" < "${now:0:19}" ]] || continue
		curl --cacert "$API_CA" -sS --connect-timeout 5 --max-time 30 -o /dev/null -X DELETE "$KEYS_URL/$uuid" \
			-H "Authorization: Bearer $AUTH_KEY" 2> /dev/null
	done < "$WORK_DIR/keys"
}

# Runs a key call until it answers 200, waiting while nothing listens and on
# the answers that pass: 503 until every member has started after an
# activation, and 401 until a pod has restarted with a new bootstrap key.
# $1 is the deadline. Returns 1 on any other answer, or when time is up.
call_until_ok() {
	local deadline="$1" wait
	shift
	while :; do
		try_keys "$@"
		if [ "$CURL_RC" -eq 0 ]; then
			case "$STATUS" in
				200) return 0;;
				401|429|503)
					wait="$(retry_after)"
					wait="${wait:-$RETRY_REPLY_SECONDS}"
					;;
				*) return 1;;
			esac
		elif not_listening; then
			wait="$RETRY_CONNECT_SECONDS"
		else
			return 1
		fi
		[ $(( $(date +%s) + wait )) -gt "$deadline" ] && return 1
		sleep "$wait"
	done
}

key_call_failed() {
	echo "Error: could not $1." >&2
	if [ "$CURL_RC" -ne 0 ]; then
		cat "$WORK_DIR/curl-error" >&2
	else
		echo "The API answered HTTP $STATUS: $(reply_message)" >&2
		[ "$STATUS" = "401" ] && key_hint
	fi
	exit 1
}

# Waits until every member seems to accept the key just created (see
# KEY_SPREAD_CALLS), so that what runs next (sample-users.sh, the demo's
# steps, you) isn't refused it. Only warns if it doesn't settle: the key is
# still the right one, and members do catch up.
wait_key_accepted() {
	local deadline in_a_row=0 said=""
	deadline=$(( $(date +%s) + KEY_SPREAD_SECONDS ))
	AUTH_KEY="$1"
	while [ "$in_a_row" -lt "$KEY_SPREAD_CALLS" ]; do
		list_keys
		if [ "$CURL_RC" -eq 0 ] && [ "$STATUS" = "200" ]; then
			in_a_row=$((in_a_row + 1))
			continue
		fi
		in_a_row=0
		if [ "$(date +%s)" -ge "$deadline" ]; then
			echo "Warning: after ${KEY_SPREAD_SECONDS}s, some of Evtura's members still refuse the new admin key (last answer HTTP $STATUS). They catch up on their own; if a later step is refused, run it again." >&2
			return 0
		fi
		if [ -z "$said" ]; then
			echo "Waiting for every Evtura member to accept the new admin key..."
			said=1
		fi
		sleep 1
	done
}

say_api_key() {
	echo "Admin API key: $API_KEY_FILE, $1. Use it through its curl config file:"
	echo "  curl -K $(curlrc_for "$API_KEY_FILE") $API_URL/api/v1/workspaces"
}

# Makes sure API_KEY_FILE holds an admin API key with more than
# API_KEY_RENEW_SECONDS left, creating one (and only then touching the file)
# when the file is missing, its key is refused, or the key this script made is
# gone from the admin user's list or close to expiring. Needs an active
# Deployment: before that only the activation route answers.
ensure_api_key() {
	local deadline expires renew_at new_key new_uuid
	if [ -z "$BOOTSTRAP_KEY" ] && [ -z "$SAVED_API_KEY" ]; then
		echo "Error: neither $BOOTSTRAP_KEY_FILE nor $API_KEY_FILE holds a key. Run make deploy, which writes a new bootstrap key." >&2
		exit 1
	fi
	deadline=$(( $(date +%s) + TIMEOUT ))
	call_until_ok "$deadline" list_keys || key_call_failed "read the admin user's API keys"
	expires="$(managed_key_expiry)"
	prune_expired_keys
	renew_at="$(utc_after "$API_KEY_RENEW_SECONDS")"
	if [ -n "$SAVED_API_KEY" ] && [ -n "$expires" ] && [[ "${expires:0:19}" > "${renew_at:0:19}" ]]; then
		# The list only has descriptions and dates, so check that the key in
		# the file is still one the API takes, unless it just answered to it.
		if [ "$AUTH_KEY" != "$SAVED_API_KEY" ]; then
			AUTH_KEY="$SAVED_API_KEY"
			list_keys
		fi
		if [ "$CURL_RC" -eq 0 ] && [ "$STATUS" = "200" ]; then
			# A kept key still gets its .curlrc, if it's missing or out of
			# date: a checkout made before the files existed, or moved since.
			curlrc_ensure "$API_KEY_FILE" "$SAVED_API_KEY" "$API_CA" \
				|| echo "Warning: could not write $(curlrc_for "$API_KEY_FILE")." >&2
			say_api_key "valid until $expires"
			return 0
		fi
		echo "The key in $API_KEY_FILE isn't accepted any more, replacing it."
	fi
	call_until_ok "$deadline" create_key || key_call_failed "create an admin API key"
	new_key="$(sed -n 's/.*"apiKey"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$BODY")"
	expires="$(sed -n 's/.*"expiresAt"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$BODY")"
	if [ -z "$new_key" ]; then
		echo "Error: the API created an admin API key but its reply held none." >&2
		exit 1
	fi
	new_uuid="$(sed -n 's/.*"uuid"[[:space:]]*:[[:space:]]*"\([0-9A-Fa-f-]*\)".*/\1/p' "$BODY")"
	# The key and its .curlrc are written together: both staged, then moved
	# into place one right after the other.
	( umask 077 && mkdir -p "$(dirname "$API_KEY_FILE")" && printf '%s\n' "$new_key" > "$API_KEY_FILE.tmp" \
		&& curlrc_stage "$API_KEY_FILE" "$new_key" "$API_CA" && printf '%s\n' "$new_uuid" > "$API_KEY_UUID_FILE" ) \
		&& mv "$API_KEY_FILE.tmp" "$API_KEY_FILE" && curlrc_commit "$API_KEY_FILE" || {
		echo "Error: could not write $API_KEY_FILE and $(curlrc_for "$API_KEY_FILE")." >&2
		exit 1
	}
	wait_key_accepted "$new_key"
	say_api_key "new, valid until ${expires:-a year from now}"
}

# Returns 1 when the state couldn't be read, so there's no telling whether
# the Deployment is active.
run_hint() {
	local deadline state
	deadline=$(( $(date +%s) + HINT_WAIT_SECONDS ))
	if [ -z "$BOOTSTRAP_KEY" ] && [ -z "$SAVED_API_KEY" ]; then
		echo "Note: neither $BOOTSTRAP_KEY_FILE nor $API_KEY_FILE holds a key, so the activation state can't be checked."
		hint_activate
		return 1
	fi
	while :; do
		try_keys get_state
		if [ "$CURL_RC" -eq 0 ] && [ "$STATUS" = "200" ]; then
			state="$(reply_state)"
			case "$state" in
				active) sync_name;;
				not_activated) need_code "not activated";;
				*) need_code "$state (a new code is needed)";;
			esac
			return 0
		fi
		if [ "$CURL_RC" -eq 0 ] && [ "$STATUS" != "503" ]; then
			# No key works here yet. That's expected on a Deployment that's
			# serving, until a pod has restarted with the new bootstrap key,
			# and only matters if there's something to activate.
			if ! is_serving; then
				echo "Note: the API answered HTTP $STATUS, so the activation state can't be read." >&2
				need_code "waiting for activation"
			fi
			return 0
		fi
		if ! not_listening && [ "$CURL_RC" -ne 0 ]; then
			echo "Note: could not check the activation state: $(cat "$WORK_DIR/curl-error")"
			hint_activate
			return 1
		fi
		if [ "$(date +%s)" -ge "$deadline" ]; then
			echo "The API isn't answering yet at $API_URL, so the activation state is unknown. A new Deployment waits for activation."
			hint_activate
			return 1
		fi
		sleep "$RETRY_CONNECT_SECONDS"
	done
}

# A failed PUT: exits non-zero, except for `make deploy` on a Deployment
# that's already active. A failed call changes nothing, and the deploy itself
# did what it was asked, so it goes on to the API key.
finish_failed() {
	local why="$1" state
	state="$(reply_state)"
	if [ "$MODE" = "deploy" ] && { [ "$state" = "active" ] || { [ -z "$state" ] && [ "$CURL_RC" -eq 0 ] && is_serving; }; }; then
		echo "Warning: the activation code was not applied ($why). This Deployment is already serving and nothing changed." >&2
		if [ "$STATUS" = "401" ]; then
			key_hint
		else
			echo "To change the code, get a new one from the portal: make activate ACTIVATION_CODE=<code>" >&2
		fi
		ensure_api_key
		exit 0
	fi
	echo "Error: activation failed ($why)." >&2
	if [ "$STATUS" = "401" ]; then
		key_hint
	else
		next_step_after_code
	fi
	exit 1
}

run_activate() {
	local deadline wait now reason message last_reason=""
	if [ -z "${ACTIVATION_CODE:-}" ]; then
		echo "Error: no activation code. Set ACTIVATION_CODE=<code> in $SETTINGS_FILE, or run make activate ACTIVATION_CODE=<code>" >&2
		exit 1
	fi
	if [ -z "$BOOTSTRAP_KEY" ] && [ -z "$SAVED_API_KEY" ]; then
		finish_failed "neither $BOOTSTRAP_KEY_FILE nor $API_KEY_FILE holds a key, and only the admin user can activate; make deploy writes a new bootstrap key"
	fi
	deadline=$(( $(date +%s) + TIMEOUT ))
	while :; do
		try_keys put_code
		if [ "$CURL_RC" -eq 0 ]; then
			case "$STATUS" in
				200)
					print_reply
					return 0
					;;
				429|451|503)
					wait="$(retry_after)"
					wait="${wait:-$RETRY_REPLY_SECONDS}"
					;;
				401)
					# Right after a deploy, the pods that answer may not have
					# restarted with the new bootstrap key yet.
					if [ "$MODE" != "deploy" ]; then
						print_reply
						finish_failed "HTTP 401"
					fi
					wait="$RETRY_REPLY_SECONDS"
					;;
				*)
					print_reply
					reason="$(reply_reason)"
					finish_failed "HTTP $STATUS${reason:+, $reason}"
					;;
			esac
		elif not_listening; then
			wait="$RETRY_CONNECT_SECONDS"
		else
			cat "$WORK_DIR/curl-error" >&2
			finish_failed "curl exit code $CURL_RC"
		fi

		now="$(date +%s)"
		if [ $(( now + wait )) -gt "$deadline" ]; then
			[ "$CURL_RC" -eq 0 ] && print_reply
			if [ "$CURL_RC" -eq 0 ]; then
				finish_failed "gave up after ${TIMEOUT}s, last answer HTTP $STATUS; the next retry is ${wait}s away"
			fi
			finish_failed "gave up after ${TIMEOUT}s, the API at $API_URL isn't answering: $(cat "$WORK_DIR/curl-error")"
		fi
		if [ "$CURL_RC" -eq 0 ]; then
			reason="$(reply_reason)"
			# The API's own explanation, once per reason rather than on every retry.
			if [ "$STATUS:$reason" != "$last_reason" ]; then
				message="$(reply_message)"
				[ -n "$message" ] && echo "HTTP $STATUS${reason:+, $reason}: $message" >&2
				last_reason="$STATUS:$reason"
			fi
			echo "HTTP $STATUS${reason:+, $reason}, retrying in ${wait}s..." >&2
		else
			echo "Waiting for the API at $API_URL..." >&2
		fi
		sleep "$wait"
	done
}

# A control character can't go into the JSON this script writes, and Evtura
# refuses a name with one anyway.
for v in ACTIVATION_CODE DEPLOYMENT_NAME; do
	case "${!v:-}" in *[[:cntrl:]]*)
		echo "Error: $v contains a control character (newline, tab, ...), which it can't hold." >&2
		exit 1;;
	esac
done

command -v curl > /dev/null 2>&1 || {
	echo "Error: curl not found on PATH." >&2
	[ "$MODE" = "hint" ] && { hint_activate; exit 0; }
	exit 1
}
if [ ! -f "$API_CA" ]; then
	echo "Error: $API_CA not found. Generate it with 'make certs' and deploy with it." >&2
	[ "$MODE" = "hint" ] && { hint_activate; exit 0; }
	exit 1
fi

case "$MODE" in
	activate|deploy) run_activate && ensure_api_key;;
	hint) run_hint && ensure_api_key; exit 0;;
	*) echo "Error: unknown mode '$MODE'." >&2; exit 1;;
esac
