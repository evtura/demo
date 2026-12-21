#!/bin/bash
# Copyright © 2026 Evtura LLC.
# SPDX-License-Identifier: Apache-2.0

# The demo's own kubeconfig, so the demo never reads or writes the user's
# ~/.kube/config and every make target acts on the demo's kind cluster,
# whatever kubectl's current context is.
#
#   $BUILD_DIR/kubeconfig           The API server at its host address
#                                   (https://127.0.0.1:<port>): for make on the
#                                   host, and for kubectl by hand
#                                   (export KUBECONFIG=$PWD/build/kubeconfig).
#   $BUILD_DIR/kubeconfig.internal  The same cluster at its address on the kind
#                                   network (<name>-control-plane:6443), for the
#                                   tools container, which reaches it there.
#                                   Only written in the tools container.
#
# The Makefile exports KUBECONFIG as the one that applies here, when the demo
# is in use (DEMO=yes).
#
#   demo-kubeconfig.sh write <cluster>   Writes the file(s) from kind.
#   demo-kubeconfig.sh check <cluster>   0 when the cluster exists and the file
#                                        points at it. A demo made before the
#                                        demo had its own kubeconfig has no file
#                                        yet: it's written then, so the demo
#                                        keeps working with nothing recreated.
#   demo-kubeconfig.sh remove            Deletes the file(s).
#
# Settings from the environment: BUILD_DIR (default build),
# EVTURA_TOOLS_CONTAINER. Written for the bash 3.2 that macOS ships.
set -u

BUILD_DIR="${BUILD_DIR:-build}"
HOST_FILE="$BUILD_DIR/kubeconfig"
INTERNAL_FILE="$BUILD_DIR/kubeconfig.internal"
# The file this environment uses: the container reaches the cluster on the
# kind network, the host on 127.0.0.1.
if [ -n "${EVTURA_TOOLS_CONTAINER:-}" ]; then OWN_FILE="$INTERNAL_FILE"; INTERNAL=--internal; else OWN_FILE="$HOST_FILE"; INTERNAL=; fi

# A kubeconfig's API server address (the first cluster's, as kind writes one).
server() { awk '$1 == "server:" {print $2; exit}'; }

cluster_exists() { kind get clusters 2> /dev/null | grep -qx "$1"; }

# get <cluster> <file> [--internal]: kind's kubeconfig for the cluster, written
# whole or not at all, readable only by this user.
get() {
	( umask 077 && kind get kubeconfig --name "$1" ${3:-} > "$2.tmp" && mv "$2.tmp" "$2" ) \
		|| { rm -f "$2.tmp"; echo "Error: couldn't write $2 for kind cluster '$1'." >&2; return 1; }
}

write() {
	mkdir -p "$BUILD_DIR" || return 1
	get "$1" "$HOST_FILE" || return 1
	if [ -n "$INTERNAL" ]; then get "$1" "$INTERNAL_FILE" --internal || return 1; fi
}

check() {
	local cluster="$1" want have
	command -v kind > /dev/null 2>&1 || { echo "Error: the demo runs on kind, and kind isn't installed (make check-tools)." >&2; return 1; }
	if ! cluster_exists "$cluster"; then
		echo "Error: the demo's kind cluster '$cluster' doesn't exist (or Docker isn't running). make kind/create creates it." >&2
		return 1
	fi
	if [ ! -s "$OWN_FILE" ]; then
		# A demo created before it had its own kubeconfig: write it now.
		# ~/.kube/config isn't touched; its old kind-$cluster entry can go
		# whenever the user likes (kubectl config delete-context kind-$cluster).
		write "$cluster" || return 1
		echo "Wrote $OWN_FILE for kind cluster '$cluster': the demo now uses its own kubeconfig, not ~/.kube/config." >&2
		return 0
	fi
	want="$(kind get kubeconfig --name "$cluster" $INTERNAL 2> /dev/null | server)"
	have="$(server < "$OWN_FILE")"
	if [ -z "$want" ] || [ "$want" != "$have" ]; then
		echo "Error: $OWN_FILE points at ${have:-no API server}, but kind cluster '$cluster' is at ${want:-no address from kind}: the cluster was deleted or recreated outside make. make kind/kubeconfig writes the file again." >&2
		return 1
	fi
}

case "${1:-}" in
	write) [ $# = 2 ] || { echo "usage: $0 write <cluster>" >&2; exit 2; }; write "$2";;
	check) [ $# = 2 ] || { echo "usage: $0 check <cluster>" >&2; exit 2; }; check "$2";;
	remove) rm -f "$HOST_FILE" "$INTERNAL_FILE";;
	*) sed -n '5,30p' "$0" | sed 's/^# \{0,1\}//'; exit 2;;
esac
