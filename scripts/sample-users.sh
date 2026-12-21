#!/bin/bash
# Copyright © 2026 Evtura LLC.
# SPDX-License-Identifier: Apache-2.0

# Creates the sample users named in SAMPLE_USERS, keeps one API key for each
# in the keys folder, and writes the profiles file the Evtura toolkit for Claude
# reads. Run by `make deploy` and `make activate`, after activate-evtura.sh
# has made sure the admin key file holds a working key.
#
#   sample-users.sh <api url> <api ca cert>
#
# From the environment (the Makefile exports all three):
#   SAMPLE_USERS  Comma-separated user names. Empty creates no users; the
#                 profiles file then has the Amber profile only.
#   KEYS_DIR      The keys folder. <user>.key, <user>.key.uuid and <user>.curlrc
#                 (for curl -K; scripts/lib-curlrc.sh) go here,
#                 next to the admin key, and so does the profiles file.
#   API_KEY_FILE  The admin key, which every call here is made with.
#
# A sample user is created with the mcp-server-user role and nothing else: the
# MCP server takes its key, and it can see no resources. Roles are only set
# when the user is created, so grants made later (by the demo, or by hand) are
# never reset. A user that isn't listed any more is left alone, with its key.
#
# A user with one of these names that this script didn't create is never
# adopted: it gets a warning and is skipped. "Created here" means its key's
# uuid is saved in the keys folder, or it carries the marker email below.
#
# The API isn't serving until the Deployment is activated. Then this does
# nothing, quietly: `make activate` runs it again.
#
# No jq, like the rest of the base flow, and written for the bash 3.2 that
# macOS ships. Never print a key.
set -u
# shellcheck source=lib-curlrc.sh
. "$(dirname "$0")/lib-curlrc.sh"

API_URL="${1:?usage: $0 <api url> <api ca cert>}"
API_CA="${2:?usage: $0 <api url> <api ca cert>}"
SAMPLE_USERS="${SAMPLE_USERS:-}"
KEYS_DIR="${KEYS_DIR:-keys}"
API_KEY_FILE="${API_KEY_FILE:-$KEYS_DIR/admin.key}"

PROFILES_FILE="$KEYS_DIR/claude.config.json"
# Marks the users this script creates. `.invalid` never resolves (RFC 2606).
MARKER_DOMAIN="sample-user.evtura.invalid"
# Marks the keys this script creates, like the admin key's description.
API_KEY_DESCRIPTION="evtura-demo-managed-api-key"
# A Go duration, one year.
API_KEY_LIFETIME="8760h"
# Replace a key when it has less than this left, 30 days.
API_KEY_RENEW_SECONDS=2592000
USER_NAME_RE='^[a-zA-Z0-9]+(-[a-zA-Z0-9]+)*$'

WORK_DIR="$(mktemp -d)" || exit 1
trap 'rm -rf "$WORK_DIR"' EXIT
BODY="$WORK_DIR/body"
: > "$BODY"
STATUS=""
CURL_RC=0

read_key() {
	[ -f "$1" ] && tr -d '[:space:]' < "$1"
}

# api <method> <path under /api/v1> <key> [<json body>]. Leaves the reply in
# BODY and its code in STATUS. The body is a fourth argument and not piped in,
# because a function at the end of a pipe runs in a subshell and its STATUS
# would be lost.
api() {
	local method="$1" path="$2" key="$3" body="${4:-}"
	: > "$BODY"
	case "$method" in
		GET|DELETE)
			STATUS="$(curl --cacert "$API_CA" -sS --connect-timeout 5 --max-time 30 -o "$BODY" -w '%{http_code}' \
				-X "$method" "$API_URL/api/v1$path" -H "Authorization: Bearer $key" 2> "$WORK_DIR/curl-error")"
			;;
		*)
			STATUS="$(curl --cacert "$API_CA" -sS --connect-timeout 5 --max-time 30 -o "$BODY" -w '%{http_code}' \
				-X "$method" "$API_URL/api/v1$path" -H "Authorization: Bearer $key" \
				-H "Content-Type: application/json" -d @- 2> "$WORK_DIR/curl-error" <<< "$body")"
			;;
	esac
	CURL_RC=$?
}

# A top-level string field of the JSON object in BODY.
reply_field() {
	sed -n 's/.*"'"$1"'"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$BODY" | head -n 1
}

fail() {
	echo "Error: could not $1." >&2
	if [ "$CURL_RC" -ne 0 ]; then
		cat "$WORK_DIR/curl-error" >&2
	else
		echo "The API answered HTTP $STATUS: $(reply_field message)" >&2
	fi
	exit 1
}

# UTC time this many seconds from now, as the API writes it. BSD date (macOS)
# takes -r <seconds>, GNU date takes -d @<seconds>.
utc_after() {
	local at=$(( $(date +%s) + $1 ))
	date -u -r "$at" +%Y-%m-%dT%H:%M:%SZ 2> /dev/null || date -u -d "@$at" +%Y-%m-%dT%H:%M:%SZ
}

# The names shown for the default sample users: one word each (Izzy, Walter,
# Sam, Suzy). The API, the keys and the grants still know each user by its user
# name (izzy, walter, sam, suzy). Any other user is shown by its user name.
display_name() {
	case "$1" in
		izzy) echo "Izzy";;
		walter) echo "Walter";;
		sam) echo "Sam";;
		suzy) echo "Suzy";;
		*) echo "$1";;
	esac
}

# The last name the API requires (1 to 128 characters): the workspace each
# default sample user works in. Any other user has its user name.
last_name() {
	case "$1" in
		izzy) echo "Infra";;
		walter) echo "Web";;
		sam) echo "Sales";;
		suzy) echo "Support";;
		*) echo "$1";;
	esac
}

# Whether the last call went through.
ok() {
	[ "$CURL_RC" -eq 0 ] && { [ "$STATUS" = "200" ] || [ "$STATUS" = "201" ]; }
}

# The one role a sample user starts with: the MCP server takes its key, and it
# has no access to any resource.
grant_mcp_role() {
	api PUT "/users/$1/admin" "$ADMIN_KEY" '{"roles":[{"role":"mcp-server-user","workspaces":{"type":"allWorkspaces"}}]}'
	ok || fail "give the user $1 the mcp-server-user role"
}

# Creates the user if it doesn't exist. Returns 1, after a warning, for a user
# of that name this script didn't create.
ensure_user() {
	local name="$1" shown first last
	api GET "/users/$name" "$ADMIN_KEY"
	[ "$CURL_RC" -eq 0 ] || fail "look up the user $name"
	case "$STATUS" in
		200)
			if [ -s "$KEYS_DIR/$name.key.uuid" ] || [ "$(reply_field email)" = "$name@$MARKER_DOMAIN" ]; then
				# One of ours. If it has no role at all, an earlier run stopped
				# between creating it and granting the role: finish that. Any
				# role at all means it's set up, and is left as it is.
				api GET "/users/$name/admin" "$ADMIN_KEY"
				ok || fail "read the roles of $name"
				grep -q '"role"' "$BODY" || grant_mcp_role "$name"
				return 0
			fi
			echo "Warning: a user named $name already exists and wasn't created by this repo, so it's left alone and gets no key or profile here. Take $name out of SAMPLE_USERS to silence this." >&2
			return 1
			;;
		404) ;;
		*) fail "look up the user $name";;
	esac

	shown="$(display_name "$name")"
	first="$shown"
	last="$(last_name "$name")"
	api POST "/users" "$ADMIN_KEY" \
		"$(printf '{"userName":"%s","firstName":"%s","lastName":"%s","email":"%s@%s"}' "$name" "$first" "$last" "$name" "$MARKER_DOMAIN")"
	ok || fail "create the user $name"
	grant_mcp_role "$name"
	CREATED="$CREATED $name"
}

# Whether the API still takes this user's own key. A sample user may read
# nothing, so anything but a 401 means the key was recognised. Retried for a
# while: an Evtura member learns of a key only when it applies the replicated
# user record, so one that has just restarted, or a key just made, can be
# refused for a moment.
key_accepted() {
	local name="$1" key="$2" try
	for try in 1 2 3 4 5; do
		api GET "/users/$name/api-keys" "$key"
		[ "$CURL_RC" -eq 0 ] && [ "$STATUS" != "401" ] && return 0
		[ "$try" -lt 5 ] && sleep 2
	done
	return 1
}

# The same for the admin key, which activate-evtura.sh may have made seconds
# ago: up to 30s of 401s before concluding the API won't take it.
admin_key_accepted() {
	local try
	for try in $(seq 1 15); do
		api GET "/users?limit=1" "$ADMIN_KEY"
		[ "$CURL_RC" -eq 0 ] && [ "$STATUS" = "200" ] && return 0
		[ "$CURL_RC" -eq 0 ] && [ "$STATUS" != "401" ] && return 1
		[ "$try" -lt 15 ] && sleep 2
	done
	return 1
}

# Makes sure <user>.key holds a key of that user with more than
# API_KEY_RENEW_SECONDS left, creating one only when the file is missing, the
# key is gone from the user's list, close to expiring, or refused. Also
# deletes the user's expired keys: a user can have 10 at most.
ensure_user_key() {
	local name="$1" key_file="$KEYS_DIR/$1.key" saved uuid expires renew_at now line k_uuid k_expires new_key new_uuid
	saved="$(read_key "$key_file")"
	uuid="$(read_key "$key_file.uuid")"

	api GET "/users/$name/api-keys" "$ADMIN_KEY"
	{ [ "$CURL_RC" -eq 0 ] && [ "$STATUS" = "200" ]; } || fail "read the API keys of $name"
	expires=""
	now="$(utc_after 0)"
	tr '}' '\n' < "$BODY" > "$WORK_DIR/keys"
	while IFS= read -r line; do
		k_uuid="$(printf '%s' "$line" | sed -n 's/.*"uuid"[[:space:]]*:[[:space:]]*"\([0-9A-Fa-f-]*\)".*/\1/p')"
		k_expires="$(printf '%s' "$line" | sed -n 's/.*"expiresAt"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')"
		[ -n "$k_uuid" ] && [ -n "$k_expires" ] || continue
		if [[ "${k_expires:0:19}" < "${now:0:19}" ]]; then
			api DELETE "/users/$name/api-keys/$k_uuid" "$ADMIN_KEY"
			continue
		fi
		[ -n "$uuid" ] && [ "$k_uuid" = "$uuid" ] && expires="$k_expires"
	done < "$WORK_DIR/keys"

	renew_at="$(utc_after "$API_KEY_RENEW_SECONDS")"
	if [ -n "$saved" ] && [ -n "$expires" ] && [[ "${expires:0:19}" > "${renew_at:0:19}" ]]; then
		if key_accepted "$name" "$saved"; then
			# A kept key still gets its .curlrc, if it's missing or out of date.
			curlrc_ensure "$key_file" "$saved" "$API_CA" \
				|| echo "Warning: could not write $(curlrc_for "$key_file")." >&2
			KEY_NOTE="valid until $expires"
			return 0
		fi
		echo "The key in $key_file isn't accepted any more, replacing it."
	fi

	api POST "/users/$name/api-keys" "$ADMIN_KEY" \
		"$(printf '{"description":"%s","expiresIn":"%s"}' "$API_KEY_DESCRIPTION" "$API_KEY_LIFETIME")"
	ok || fail "create an API key for $name"
	new_key="$(reply_field apiKey)"
	new_uuid="$(sed -n 's/.*"uuid"[[:space:]]*:[[:space:]]*"\([0-9A-Fa-f-]*\)".*/\1/p' "$BODY" | head -n 1)"
	expires="$(reply_field expiresAt)"
	if [ -z "$new_key" ]; then
		echo "Error: the API created an API key for $name but its reply held none." >&2
		exit 1
	fi
	# The key and its .curlrc are written together: both staged, then moved
	# into place one right after the other.
	( umask 077 && printf '%s\n' "$new_key" > "$key_file.tmp" && curlrc_stage "$key_file" "$new_key" "$API_CA" \
		&& printf '%s\n' "$new_uuid" > "$key_file.uuid" ) \
		&& mv "$key_file.tmp" "$key_file" && curlrc_commit "$key_file" || {
		echo "Error: could not write $key_file and $(curlrc_for "$key_file")." >&2
		exit 1
	}
	KEY_NOTE="new, valid until ${expires:-a year from now}"
}

# Each profile's "color": the toolkit shows it with the active profile's name,
# so it's clear which user a request runs as. Amber is red, to stand out; a
# sample user gets the palette entry for its place in SAMPLE_USERS, so it
# keeps its colour from run to run even when another user is skipped.
ADMIN_COLOR="#d9534f"
USER_COLORS="#3b82f6 #16a34a #9333ea #f59e0b #0891b2 #db2777"

user_color() {
	local name i=0
	for name in $(printf '%s' "$SAMPLE_USERS" | tr ',' ' '); do
		[ "$name" = "$1" ] && break
		i=$(( i + 1 ))
	done
	set -- $USER_COLORS
	shift $(( i % $# ))
	printf '%s' "$1"
}

# The toolkit's profiles file: Amber, then one profile per sample user that has
# a key file. There's deliberately no "defaultProfile": no profile, Amber
# least of all, is chosen for you, so nothing acts as anyone until you pick a
# profile in the toolkit. Paths are relative to the file, which is how the
# toolkit reads them, so the checkout can be moved. No secrets in it, only the
# names of the key files next to it.
write_profiles() {
	local ca name sep=""
	case "$API_CA" in
		/*) ca="$API_CA";;
		*) ca="../$API_CA";;
	esac
	{
		printf '{\n  "profiles": [\n'
		printf '    { "name": "Amber", "url": "%s/api/v1/mcp", "apiKeyFile": "%s", "caCertPath": "%s", "color": "%s" }' \
			"$API_URL" "$(basename "$API_KEY_FILE")" "$ca" "$ADMIN_COLOR"
		for name in $READY; do
			printf ',\n    { "name": "%s", "url": "%s/api/v1/mcp", "apiKeyFile": "%s.key", "caCertPath": "%s", "color": "%s" }' \
				"$(display_name "$name")" "$API_URL" "$name" "$ca" "$(user_color "$name")"
		done
		printf '\n  ]\n}\n'
	} > "$PROFILES_FILE.tmp" && mv "$PROFILES_FILE.tmp" "$PROFILES_FILE" || {
		echo "Error: could not write $PROFILES_FILE." >&2
		exit 1
	}
	PROFILE_NAMES="Amber"
	for name in $READY; do
		PROFILE_NAMES="$PROFILE_NAMES, $(display_name "$name")"
	done
}

ADMIN_KEY="$(read_key "$API_KEY_FILE")"
# No admin key yet: the Deployment hasn't been activated, and there's nothing
# to write a profile for.
[ -n "$ADMIN_KEY" ] || exit 0

USERS="$(printf '%s' "$SAMPLE_USERS" | tr ',' ' ')"
for name in $USERS; do
	if ! [[ "$name" =~ $USER_NAME_RE ]] || [ "${#name}" -gt 48 ]; then
		echo "Error: SAMPLE_USERS has '$name', which isn't a valid user name (letters, digits and single hyphens, 48 characters at most)." >&2
		exit 1
	fi
	if [ "$name" = "admin" ]; then
		echo "Error: SAMPLE_USERS can't include admin, the built-in user." >&2
		exit 1
	fi
done

CREATED=""
READY=""
if [ -n "$USERS" ]; then
	# Is the API serving, and does it take the admin key? If not, activation
	# is still to come, or the key step before this one already said why.
	if ! admin_key_accepted; then
		echo "Note: the sample users ($SAMPLE_USERS) aren't set up yet: the API isn't serving with the admin key. make activate sets them up once the Deployment is active."
		USERS=""
		# Keep the profiles of users set up on an earlier run.
		for name in $(printf '%s' "$SAMPLE_USERS" | tr ',' ' '); do
			[ -s "$KEYS_DIR/$name.key" ] && READY="$READY $name"
		done
	fi
fi

for name in $USERS; do
	ensure_user "$name" || continue
	KEY_NOTE=""
	ensure_user_key "$name"
	READY="$READY $name"
	shown="$(display_name "$name")"
	case " $CREATED " in
		*" $name "*) echo "Sample user $name ($shown): created, with the mcp-server-user role only. API key: $KEYS_DIR/$name.key, $KEY_NOTE.";;
		*) echo "Sample user $name ($shown): API key $KEYS_DIR/$name.key, $KEY_NOTE.";;
	esac
done

write_profiles
echo "Evtura toolkit profiles: $PROFILES_FILE ($PROFILE_NAMES)."
