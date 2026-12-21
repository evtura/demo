#!/bin/bash
# Copyright © 2026 Evtura LLC.
# SPDX-License-Identifier: Apache-2.0

# Turns a dotenv settings file (evtura.env) into a make fragment, written to
# stdout. The Makefile includes the result before its own defaults.
#
#   env-to-mk.sh <settings file> <example file> required|optional
#
# The example file (evtura.env.example) is the list of valid setting names:
# every `KEY=` or `# KEY=` line in it, plus the internal ones in UNLISTED
# below. Any other name gets a warning, so a typo isn't silently ignored.
#
# File format, one setting per line:
#   KEY=value                 unquoted; a ' #' (whitespace then #) starts a comment
#   KEY="value"               double quotes; \" \\ \$ and \` are escapes
#   KEY='value'               single quotes; taken literally
#   export KEY=value          the `export ` prefix is allowed and ignored
# Blank lines and lines starting with # are skipped. Values can't hold newlines
# or other control characters, because kustomize's env files can't.
#
# Each setting becomes
#   ifneq ($(_ENV_SRC_KEY)$(filter undefined,$(origin KEY)),)
#   KEY := <value, escaped for make>
#   _ENV_SRC_KEY := <settings file>
#   endif
# so a value from the command line or the environment still wins over the
# file, and the file wins over the Makefile's `?=` defaults. Written for GNU
# make 3.81 (macOS's /usr/bin/make), so no `define VAR :=` or $(file).
#
# Must run under bash 3.2 (macOS's /bin/bash): no associative arrays.
set -u

ENV_FILE="${1:?usage: $0 <settings file> <example file> required|optional}"
EXAMPLE_FILE="${2:?usage: $0 <settings file> <example file> required|optional}"
MODE="${3:?usage: $0 <settings file> <example file> required|optional}"

# Free-text settings: any printable characters. The Makefile only ever hands
# these to recipes through the environment, never pasted into shell code.
FREE_TEXT=" ACTIVATION_CODE DB_PASSWORD PORTAL_V PORTAL_M DEPLOYMENT_NAME DB_USER DB_NAME GRAFANA_ADMIN_PASSWORD CLAUDE_PLATFORM_WORKSPACE_API_KEY "
# Valid settings that the example deliberately doesn't list: internal ones,
# only for people Evtura staff have given values to.
UNLISTED=" PORTAL_V PORTAL_M "
# Every other setting ends up in shell commands, YAML or paths as it is, so
# it's held to characters that are safe there.
SIMPLE_CHARS='^[A-Za-z0-9._:/@%+=,~-]*$'
# Settings that can't live in the file.
FORBIDDEN=" ENV_FILE "

KEY_RE='^([A-Za-z_][A-Za-z0-9_]*)=(.*)$'
EXAMPLE_RE='^#?[[:space:]]?([A-Z][A-Z0-9_]*)='

errors=0
err() {
	echo "Error: $ENV_FILE:$1: $2" >&2
	errors=$((errors + 1))
}
warn() {
	echo "Warning: $ENV_FILE:$1: $2" >&2
}

# Escapes a value for the right-hand side of `VAR := ...` in GNU make: $ is
# doubled; a # (and any backslashes right before it) is backslash-escaped,
# since make would otherwise read it as a comment; and $(_ENV_EMPTY) at both
# ends keeps leading whitespace and stops a trailing backslash from joining
# the next line. Every other backslash is literal to make.
make_escape() {
	printf '%s' "$1" | sed -e 's/\$/$$/g' -e 's/\(\\*\)#/\1\1\\#/g'
}

if [ ! -f "$EXAMPLE_FILE" ]; then
	echo "Error: $EXAMPLE_FILE not found; it lists the valid setting names." >&2
	exit 1
fi
known="$UNLISTED"
while IFS= read -r line || [ -n "$line" ]; do
	if [[ "$line" =~ $EXAMPLE_RE ]]; then
		known="$known${BASH_REMATCH[1]} "
	fi
done < "$EXAMPLE_FILE"

echo "# Generated from $ENV_FILE by scripts/env-to-mk.sh - do not edit, edit $ENV_FILE instead."
echo "_ENV_EMPTY :="

if [ ! -f "$ENV_FILE" ]; then
	if [ "$MODE" = "required" ]; then
		echo "Error: settings file '$ENV_FILE' not found (ENV_FILE=$ENV_FILE)." >&2
		exit 1
	fi
	exit 0
fi

seen=" "
lineno=0
while IFS= read -r line || [ -n "$line" ]; do
	lineno=$((lineno + 1))
	line="${line%$'\r'}"
	# Leading whitespace.
	line="${line#"${line%%[![:space:]]*}"}"
	case "$line" in
		''|'#'*) continue;;
	esac
	case "$line" in
		'export '*) line="${line#export }"; line="${line#"${line%%[![:space:]]*}"}";;
	esac
	if ! [[ "$line" =~ $KEY_RE ]]; then
		err "$lineno" "expected KEY=value (no spaces around '=')"
		continue
	fi
	key="${BASH_REMATCH[1]}"
	raw="${BASH_REMATCH[2]}"
	# Whitespace after the '='; quote a value to keep leading whitespace.
	raw="${raw#"${raw%%[![:space:]]*}"}"

	case "$raw" in
		'"'*)
			# Walk the double-quoted value, handling escapes, up to the closing quote.
			value=""
			rest="${raw#\"}"
			closed=0
			while [ -n "$rest" ]; do
				c="${rest:0:1}"
				rest="${rest:1}"
				if [ "$c" = '\' ] && [ -n "$rest" ]; then
					n="${rest:0:1}"
					case "$n" in
						'"'|'\'|'$'|'`') value="$value$n"; rest="${rest:1}";;
						*) value="$value$c";;
					esac
				elif [ "$c" = '"' ]; then
					closed=1
					break
				else
					value="$value$c"
				fi
			done
			if [ "$closed" -ne 1 ]; then
				err "$lineno" "$key: missing closing double quote"
				continue
			fi
			;;
		"'"*)
			rest="${raw#\'}"
			case "$rest" in
				*"'"*) ;;
				*) err "$lineno" "$key: missing closing single quote"; continue;;
			esac
			value="${rest%%\'*}"
			rest="${rest#*\'}"
			;;
		*)
			# The first ' #' (whitespace then #) starts a comment; a # with no
			# whitespace before it is part of the value.
			value=""
			tmp="$raw"
			rest=""
			while [[ "$tmp" =~ ^([^[:space:]]*)([[:space:]]+)(.*)$ ]]; do
				value="$value${BASH_REMATCH[1]}"
				ws="${BASH_REMATCH[2]}"
				tmp="${BASH_REMATCH[3]}"
				if [ "${tmp:0:1}" = '#' ]; then
					tmp=""
					break
				fi
				value="$value$ws"
			done
			value="$value$tmp"
			value="${value%"${value##*[![:space:]]}"}"
			;;
	esac
	# After a closing quote, only whitespace and a comment may follow.
	if [ -n "$rest" ]; then
		trailing="${rest#"${rest%%[![:space:]]*}"}"
		case "$trailing" in
			''|'#'*) ;;
			*) err "$lineno" "$key: unexpected text after the closing quote"; continue;;
		esac
	fi

	case "$value" in
		*[[:cntrl:]]*) err "$lineno" "$key: control characters (tabs, newlines, ...) aren't allowed in a value"; continue;;
	esac
	case "$FORBIDDEN" in
		*" $key "*) err "$lineno" "$key can't be set inside the settings file; pass it on the command line or in the environment"; continue;;
	esac
	if [ "$key" = "ADMIN_KEY" ]; then
		warn "$lineno" "ADMIN_KEY is no longer a setting and is ignored: make deploy writes a new bootstrap key to keys/bootstrap.key each time, and keeps a long-lived key in keys/admin.key. Remove this line."
		continue
	fi
	case "$known" in
		*" $key "*) ;;
		*) warn "$lineno" "unknown setting $key, ignored (valid names are listed in $EXAMPLE_FILE)"; continue;;
	esac
	case "$FREE_TEXT" in
		*" $key "*) ;;
		*)
			if ! [[ "$value" =~ $SIMPLE_CHARS ]]; then
				err "$lineno" "$key: only letters, digits and . _ : / @ % + = , ~ - are allowed in this setting"
				continue
			fi
			;;
	esac
	case "$seen" in
		*" $key "*) warn "$lineno" "$key is set more than once; the last one wins";;
	esac
	seen="$seen$key "

	# Undefined so far, or set by an earlier line of this same file (so the
	# last one wins), but never over the command line or the environment.
	echo "ifneq (\$(_ENV_SRC_$key)\$(filter undefined,\$(origin $key)),)"
	echo "$key := \$(_ENV_EMPTY)$(make_escape "$value")\$(_ENV_EMPTY)"
	echo "_ENV_SRC_$key := $(make_escape "$ENV_FILE")"
	echo "endif"
done < "$ENV_FILE"

if [ "$errors" -gt 0 ]; then
	exit 1
fi
exit 0
