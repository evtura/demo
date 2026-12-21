#!/bin/bash
# Copyright © 2026 Evtura LLC.
# SPDX-License-Identifier: Apache-2.0

# Looks for the command-line tools this repo needs and reports all of them in
# one pass, so a missing one is found before anything is generated or applied.
#
#   check-tools.sh                      Print every tool, found or not. Fails if
#                                       a required one is missing.
#   check-tools.sh --quiet              The same check, but prints nothing when
#                                       every required tool is there. `make
#                                       deploy` and `make activate` run this.
#   check-tools.sh --require <tool>...  Only these tools, all treated as
#                                       required. Prints nothing when they're
#                                       all there. For a target that needs an
#                                       optional tool, e.g. kind/create.
#
# TOOLS below is the one list of tools: the per-target checks in the Makefile
# go through --require, so names and install links live here only.
#
# Only looks at tools, not at the cluster: whether kubectl can reach one is
# `make check-kubeconfig`. Written for the bash 3.2 that macOS ships.

# name|required or optional|needed for|install link
TOOLS='kubectl|required|everything that talks to the cluster|https://kubernetes.io/docs/tasks/tools/
openssl|required|generating certificates|https://www.openssl.org/source/
curl|required|activation and the admin API key|https://curl.se/download.html
kind|optional|make kind/create, kind/delete, loading a local image|https://kind.sigs.k8s.io/docs/user/quick-start/#installation
docker|optional|loading a local image|https://docs.docker.com/get-docker/
jq|optional|the demo (overlays/demo): its make demo/* scripts|https://jqlang.org/download/'

# The version of an installed tool, for the report. Empty when it can't be
# read, which is fine: being there is what's checked.
tool_version() {
	case "$1" in
		kubectl) kubectl version --client -o json 2> /dev/null | sed -n 's/.*"gitVersion": *"\([^"]*\)".*/\1/p' | head -n 1;;
		openssl) openssl version 2> /dev/null | awk '{print $1 " " $2}';;
		curl) curl --version 2> /dev/null | head -n 1 | awk '{print $2}';;
		jq) jq --version 2> /dev/null | sed 's/^jq-//';;
		kind) kind version 2> /dev/null | awk '{print $2}';;
		docker) docker --version 2> /dev/null | sed 's/^Docker version \([^,]*\).*/\1/';;
	esac
}

# One field of a tool's line in TOOLS: 2 level, 3 needed for, 4 install link.
tool_field() {
	printf '%s\n' "$TOOLS" | awk -F'|' -v name="$1" -v field="$2" '$1 == name {print $field}'
}

report() {
	local missing=0 name level needed link
	printf '%-9s %-52s %s\n' "Tool" "Needed for" "Status"
	while IFS='|' read -r name level needed link; do
		if command -v "$name" > /dev/null 2>&1; then
			printf '%-9s %-52s %-9s %s\n' "$name" "$needed" "ok" "$(tool_version "$name")"
		elif [ "$level" = "required" ]; then
			printf '%-9s %-52s %-9s %s\n' "$name" "$needed" "MISSING" "$link"
			missing=$((missing + 1))
		else
			printf '%-9s %-52s %s\n' "$name" "$needed" "not found (optional) $link"
		fi
	done <<< "$TOOLS"
	echo ""
	if [ "$missing" -eq 0 ]; then
		echo "Every required tool is installed."
		return 0
	fi
	if [ "$missing" -eq 1 ]; then
		echo "1 required tool is missing. Install it and run make check-tools again."
	else
		echo "$missing required tools are missing. Install them and run make check-tools again."
	fi
	return 1
}

required_present() {
	local name level rest
	while IFS='|' read -r name level rest; do
		if [ "$level" = "required" ] && ! command -v "$name" > /dev/null 2>&1; then
			return 1
		fi
	done <<< "$TOOLS"
	return 0
}

case "${1:-}" in
	"")
		report
		;;
	--quiet)
		required_present || { report >&2; exit 1; }
		;;
	--require)
		shift
		[ "$#" -gt 0 ] || { echo "usage: $0 --require <tool>..." >&2; exit 2; }
		missing=0
		for name in "$@"; do
			command -v "$name" > /dev/null 2>&1 && continue
			link="$(tool_field "$name" 4)"
			echo "Error: $name not found on PATH.${link:+ Install: $link}" >&2
			missing=1
		done
		[ "$missing" -eq 0 ] || { echo "make check-tools lists every tool this repo uses." >&2; exit 1; }
		;;
	*)
		echo "usage: $0 [--quiet | --require <tool>...]" >&2
		exit 2
		;;
esac
