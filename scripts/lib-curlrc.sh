# Copyright © 2026 Evtura LLC.
# SPDX-License-Identifier: Apache-2.0

# A curl config file next to each API key in the keys folder, for curl -K:
#
#   keys/<user>.key     the key
#   keys/<user>.curlrc  header = "Authorization: Bearer <that key>"
#                       cacert = "../demo/build/certs/evtura/api-ca.crt"
#
# so a command can act as a user without the key ever being on its command
# line or in a transcript:
#
#   curl -sS -K keys/sam.curlrc https://localhost:10440/api/v1/workspaces      (from demo/)
#   curl -sS -K ../demo/keys/sam.curlrc https://localhost:10440/api/v1/...     (from claude/)
#
# curl resolves a relative path in a config file against the directory curl
# runs in, not the file's. So the CA path is "../<this checkout's folder>/..."
# (../demo/... for the folder demo): from the checkout itself it comes back to
# it, from a folder beside it (the Evtura toolkit for Claude, which lives next to demo) it
# goes there, and in the tools container (the checkout at /demo) it's /demo/....
# One file works in all three, whoever wrote it, and wherever the two folders
# are, as long as they stay side by side. It doesn't work from a subfolder of
# the checkout, or from elsewhere.
#
# scripts/activate-evtura.sh (admin) and scripts/sample-users.sh (sample users)
# source this and write the two files together, so they never hold different
# keys. Never print a .curlrc: it holds the key. No .curlrc for bootstrap.key.
# Written for the bash 3.2 that macOS ships.

# The checkout's own folder, from where this file is: scripts/.. .
CURLRC_CHECKOUT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# curlrc_for <key file>: the config file next to it (keys/sam.key ->
# keys/sam.curlrc).
curlrc_for() { printf '%s\n' "${1%.key}.curlrc"; }

# curlrc_quote <text>: as a curl config quoted string's contents: \ and " escaped.
curlrc_quote() {
	local s="${1//\\/\\\\}"
	printf '%s' "${s//\"/\\\"}"
}

# curlrc_ca <CA file>: the CA as the .curlrc names it: ../<checkout folder>/
# <its path inside the checkout>. Fails if it isn't inside the checkout.
curlrc_ca() {
	local dir inside
	dir="$(cd "$(dirname "$1")" 2> /dev/null && pwd)" || return 1
	case "$dir/" in
		"$CURLRC_CHECKOUT/"*) inside="${dir#"$CURLRC_CHECKOUT"}";;
		*) return 1;;
	esac
	printf '../%s%s/%s\n' "$(basename "$CURLRC_CHECKOUT")" "$inside" "$(basename "$1")"
}

# curlrc_text <key> <CA file>: what the file holds.
curlrc_text() {
	local key="$1" ca
	ca="$(curlrc_ca "$2")" || return 1
	printf 'header = "Authorization: Bearer %s"\n' "$(curlrc_quote "$key")"
	printf 'cacert = "%s"\n' "$(curlrc_quote "$ca")"
}

# curlrc_stage <key file> <key> <CA file>: writes <curlrc>.tmp, for the caller
# to move into place right after the key file (curlrc_commit). Run it under
# the same umask 077 as the key.
curlrc_stage() {
	curlrc_text "$2" "$3" > "$(curlrc_for "$1").tmp"
}

curlrc_commit() {
	local f
	f="$(curlrc_for "$1")"
	mv "$f.tmp" "$f"
}

# curlrc_ensure <key file> <key> <CA file>: for a key that's kept: rewrites
# the .curlrc if it's missing or differs (another key, or one written before
# the CA path was relative). Says so, naming the file only. 1 if it can't be
# written.
curlrc_ensure() {
	local file want
	file="$(curlrc_for "$1")"
	want="$(curlrc_text "$2" "$3")" || return 1
	if [ -f "$file" ] && [ "$(cat "$file")" = "$want" ]; then
		return 0
	fi
	( umask 077 && printf '%s\n' "$want" > "$file.tmp" ) && mv "$file.tmp" "$file" || return 1
	echo "Wrote $file (curl -K $file)."
}
