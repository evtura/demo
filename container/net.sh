#!/bin/bash
# Copyright © 2026 Evtura LLC.
# SPDX-License-Identifier: Apache-2.0

# Makes the tools container's localhost behave like the host's, for one kind
# cluster, so the Makefile and scripts work unchanged inside the container.
# The kind nodes run on the host's Docker, not in this container.
#
#   net.sh attach <cluster>   1. Joins the docker network "kind", so the
#                                nodes can be reached by name.
#                             2. Writes $KUBECONFIG with the internal API
#                                server address (<cluster>-control-plane:6443),
#                                and kubeconfig.host.yaml with the host-side
#                                one, for kubectl on the host.
#                             3. Forwards 127.0.0.1:<host port> to the node
#                                port behind it, for every port the cluster
#                                publishes (scripts/kind-ports.sh forwards), so
#                                https://localhost:10440 and the rest answer here
#                                as they do on the host.
#                             Says so and does nothing when the cluster
#                             doesn't exist yet. Safe to run again.
#   net.sh detach             Stops the forwards.
#
# Run by the Makefile (kind/create, kind/delete, container/attach), which
# exports the port settings and DEMO that kind-ports.sh reads. Only for the
# tools container: Linux, GNU tools.
set -u

HOST_KUBECONFIG="${HOST_KUBECONFIG:-kubeconfig.host.yaml}"
# What every forward's command line starts with, so detach can find them.
FORWARD_MATCH='^socat TCP-LISTEN:[0-9]+,bind=127\.0\.0\.1,reuseaddr,fork '

# This container's ID: from the mount Docker makes for /etc/hostname, which
# works whatever --hostname was set to. EVTURA_CONTAINER overrides it.
self_id() {
	local id
	if [ -n "${EVTURA_CONTAINER:-}" ]; then
		echo "$EVTURA_CONTAINER"
		return
	fi
	id="$(sed -n 's|.*/containers/\([0-9a-f]\{64\}\)/.*|\1|p' /proc/self/mountinfo 2> /dev/null | head -n 1)"
	echo "${id:-$(hostname)}"
}

stop_forwards() {
	pkill -f "$FORWARD_MATCH" 2> /dev/null
	# Let the ports go before new forwards take them.
	local i
	for i in 1 2 3 4 5 6 7 8 9 10; do
		pgrep -f "$FORWARD_MATCH" > /dev/null || return 0
		sleep 0.2
	done
	pkill -9 -f "$FORWARD_MATCH" 2> /dev/null
	return 0
}

resolves() {
	getent hosts "$1" > /dev/null 2>&1
}

attach() {
	local cluster="$1" node="$1-control-plane" self target i host_port node_port forwards bad=0
	if ! docker inspect "$node" > /dev/null 2>&1; then
		echo "No kind cluster '$cluster' yet: nothing to attach to (make kind/create does it)."
		stop_forwards
		return 0
	fi
	self="$(self_id)"
	if ! docker inspect "$self" > /dev/null 2>&1; then
		echo "Error: can't find this container in Docker (looked for '$self'). Set EVTURA_CONTAINER to its name, e.g. docker run -e EVTURA_CONTAINER=evtura-demo ..." >&2
		return 1
	fi
	if ! docker inspect -f '{{range $name, $_ := .NetworkSettings.Networks}}{{$name}}{{"\n"}}{{end}}' "$self" | grep -qx kind; then
		docker network connect kind "$self" || { echo "Error: couldn't connect this container to the docker network 'kind'." >&2; return 1; }
	fi

	# Docker moves a container to its embedded DNS when it joins a
	# user-defined network. Give it a moment; if names still don't resolve
	# (an engine that doesn't), forward to the node's IP instead.
	target="$node"
	for i in 1 2 3 4 5 6 7 8 9 10; do
		resolves "$node" && break
		sleep 0.5
	done
	if ! resolves "$node"; then
		target="$(docker inspect -f '{{with index .NetworkSettings.Networks "kind"}}{{.IPAddress}}{{end}}' "$node")"
		echo "Warning: $node doesn't resolve in this container, so kubectl can't reach the cluster by name. Forwarding to its IP ($target) instead." >&2
		bad=1
	fi

	mkdir -p "$(dirname "${KUBECONFIG:-$HOME/.kube/config}")" || return 1
	kind export kubeconfig --name "$cluster" --internal > /dev/null || { echo "Error: kind export kubeconfig --internal failed." >&2; return 1; }
	( umask 077 && kind get kubeconfig --name "$cluster" > "$HOST_KUBECONFIG" ) \
		|| echo "Warning: couldn't write $HOST_KUBECONFIG." >&2

	forwards="$(bash scripts/kind-ports.sh forwards)" || return 1
	stop_forwards
	while read -r host_port node_port; do
		[ -n "$host_port" ] || continue
		setsid socat "TCP-LISTEN:$host_port,bind=127.0.0.1,reuseaddr,fork" "TCP:$target:$node_port" \
			< /dev/null > /dev/null 2>&1 &
	done <<< "$forwards"

	sleep 0.5
	while read -r host_port node_port; do
		[ -n "$host_port" ] || continue
		if ( exec 3<> "/dev/tcp/127.0.0.1/$host_port" ) 2> /dev/null; then
			:
		else
			echo "Error: the forward for localhost:$host_port didn't start (is something in this container using the port?)." >&2
			bad=1
		fi
	done <<< "$forwards"

	echo "Attached to kind cluster '$cluster': kubectl uses $node:6443; localhost $(printf '%s\n' "$forwards" | awk 'NF {printf "%s%s", sep, $1; sep=", "}') forward to its node ports. Host kubeconfig: $HOST_KUBECONFIG."
	return "$bad"
}

case "${1:-}" in
	attach)
		[ "$#" -eq 2 ] || { echo "usage: $0 attach <cluster>" >&2; exit 2; }
		attach "$2"
		;;
	detach)
		stop_forwards
		;;
	*)
		echo "usage: $0 attach <cluster> | detach" >&2
		exit 2
		;;
esac
