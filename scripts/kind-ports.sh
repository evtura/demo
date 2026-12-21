#!/bin/bash
# Copyright © 2026 Evtura LLC.
# SPDX-License-Identifier: Apache-2.0

# The ports a kind cluster publishes on this machine: the Evtura API and
# Postgres, and with DEMO=yes (OVERLAY_DIR=overlays/demo) also the demo's
# Grafana and Envoy listeners. They're five ports in a row from HOST_PORT_BASE
# (10440-10444): the API, Postgres, Grafana, Envoy HTTPS, Envoy HTTP. Each is
# also a setting of its own (API_HOST_PORT, POSTGRES_HOST_PORT,
# GRAFANA_HOST_PORT, DEMO_ENVOY_TLS_HOST_PORT, DEMO_ENVOY_HOST_PORT), to move
# just that port. All are read from the environment, which the Makefile
# exports, as it does DEMO. A cluster created when the demo also published
# Prometheus (node port 30909) still works: that port is no longer checked.
#
#   kind-ports.sh check                     The settings are valid port numbers
#                                           and differ from each other.
#   kind-ports.sh free                      Nothing on this machine is
#                                           listening on them yet.
#   kind-ports.sh render <config> <output>  Write the kind config with the
#                                           ports filled in.
#   kind-ports.sh verify <cluster name>     The running kind cluster publishes
#                                           the ports the settings name.
#   kind-ports.sh forwards                  "<host port> <node port>", one line
#                                           per port: what the tools container
#                                           forwards (container/net.sh).
#
# kind fixes a cluster's host ports when it creates it, so `render` and `free`
# run in `make kind/create`, and changing a port later means recreating the
# cluster. `verify` is what catches a setting changed after that: without it,
# every call would go to a port nothing answers on.
#
# HOST_LISTEN_ADDRESS is the address the ports are published on: 127.0.0.1
# unless set, so only this machine can reach them (see kind-config.yaml). Set
# it to another address of this machine, or 0.0.0.0 for all of them, only to
# reach the cluster from another machine; `make kind/create` then warns and
# asks first.
#
# PORT_CHECK_HOST is where `free` looks for a busy port: this machine
# (127.0.0.1) unless set. The tools container sets host.docker.internal,
# since its own 127.0.0.1 isn't the machine kind publishes on.
#
# Written for the bash 3.2 that macOS ships.
set -u

# Five ports in a row from HOST_PORT_BASE, unless one is set on its own; the
# same defaults as the Makefile's.
HOST_PORT_BASE="${HOST_PORT_BASE:-10440}"
case "$HOST_PORT_BASE" in
	''|*[!0-9]*) base="";;
	*) base="$HOST_PORT_BASE";;
esac
port_at() { [ -n "$base" ] && echo $((base + $1)); }
API_HOST_PORT="${API_HOST_PORT:-$(port_at 0)}"
POSTGRES_HOST_PORT="${POSTGRES_HOST_PORT:-$(port_at 1)}"
GRAFANA_HOST_PORT="${GRAFANA_HOST_PORT:-$(port_at 2)}"
DEMO_ENVOY_TLS_HOST_PORT="${DEMO_ENVOY_TLS_HOST_PORT:-$(port_at 3)}"
DEMO_ENVOY_HOST_PORT="${DEMO_ENVOY_HOST_PORT:-$(port_at 4)}"
HOST_LISTEN_ADDRESS="${HOST_LISTEN_ADDRESS:-127.0.0.1}"
DEMO="${DEMO:-}"
PORT_CHECK_HOST="${PORT_CHECK_HOST:-127.0.0.1}"

# setting name|value|node port it maps to (overlays/kind/kustomization.yaml,
# and the demo's Services in overlays/demo)
PORTS="API_HOST_PORT|$API_HOST_PORT|30843
POSTGRES_HOST_PORT|$POSTGRES_HOST_PORT|30432"
DEMO_PORTS="GRAFANA_HOST_PORT|$GRAFANA_HOST_PORT|30300
DEMO_ENVOY_HOST_PORT|$DEMO_ENVOY_HOST_PORT|30100
DEMO_ENVOY_TLS_HOST_PORT|$DEMO_ENVOY_TLS_HOST_PORT|30443"
if [ "$DEMO" = yes ]; then
	PORTS="$PORTS
$DEMO_PORTS"
fi

check() {
	local name value node seen=" "
	# An IPv4 or IPv6 address, nothing else: it's written into the kind config.
	case "$HOST_LISTEN_ADDRESS" in
		*[!0-9a-fA-F.:]*|'') echo "Error: HOST_LISTEN_ADDRESS is '$HOST_LISTEN_ADDRESS', which is not an IP address (127.0.0.1 unless you need another machine to reach the cluster)." >&2; return 1;;
	esac
	if [ -z "$base" ] || [ "$base" -lt 1 ] || [ "$base" -gt 65531 ]; then
		echo "Error: HOST_PORT_BASE is '$HOST_PORT_BASE', which is not a port number from 1 to 65531 (the first of five ports in a row; 10440 unless you set another)." >&2
		return 1
	fi
	while IFS='|' read -r name value node; do
		case "$value" in
			''|*[!0-9]*) echo "Error: $name is '$value', which is not a port number." >&2; return 1;;
		esac
		if [ "$value" -lt 1 ] || [ "$value" -gt 65535 ]; then
			echo "Error: $name is $value, which is outside 1-65535." >&2
			return 1
		fi
		case "$seen" in
			*" $value "*) echo "Error: $name is $value, the same port as another host port setting." >&2; return 1;;
		esac
		seen="$seen$value "
	done <<< "$PORTS"
	return 0
}

# Whether something on this machine (PORT_CHECK_HOST) accepts connections on
# the port. Uses bash's own /dev/tcp, so it needs no nc or lsof. timeout, where
# there is one, keeps a host that drops the connection from hanging it.
listening() {
	if command -v timeout > /dev/null 2>&1; then
		timeout 3 bash -c 'exec 3<> "/dev/tcp/$0/$1"' "$PORT_CHECK_HOST" "$1" 2> /dev/null
	else
		( exec 3<> "/dev/tcp/$PORT_CHECK_HOST/$1" ) 2> /dev/null
	fi
}

free() {
	local name value node busy=0
	if [ "$PORT_CHECK_HOST" != 127.0.0.1 ] && ! getent hosts "$PORT_CHECK_HOST" > /dev/null 2>&1; then
		echo "Note: $PORT_CHECK_HOST doesn't resolve here, so busy ports aren't checked before the cluster is created; kind reports one itself. On Linux, start the tools container with --add-host host.docker.internal:host-gateway." >&2
		return 0
	fi
	while IFS='|' read -r name value node; do
		if listening "$value"; then
			echo "Error: port $value on this machine is already in use. Set $name to a free port in your settings file (evtura.env) and run make kind/create again." >&2
			busy=1
		fi
	done <<< "$PORTS"
	return "$busy"
}

# Without the demo, the lines from `# demo:begin` to `# demo:end` are left
# out, so the cluster doesn't publish (or need free) the demo's ports.
render() {
	local config="$1" output="$2" drop_demo='/# demo:begin/,/# demo:end/d'
	[ -f "$config" ] || { echo "Error: kind config $config not found." >&2; return 1; }
	mkdir -p "$(dirname "$output")" || return 1
	[ "$DEMO" = yes ] && drop_demo=''
	sed -e "$drop_demo" \
		-e "s/\${API_HOST_PORT}/$API_HOST_PORT/g" -e "s/\${POSTGRES_HOST_PORT}/$POSTGRES_HOST_PORT/g" \
		-e "s/\${GRAFANA_HOST_PORT}/$GRAFANA_HOST_PORT/g" \
		-e "s/\${DEMO_ENVOY_HOST_PORT}/$DEMO_ENVOY_HOST_PORT/g" -e "s/\${DEMO_ENVOY_TLS_HOST_PORT}/$DEMO_ENVOY_TLS_HOST_PORT/g" \
		-e "s/\${HOST_LISTEN_ADDRESS}/$HOST_LISTEN_ADDRESS/g" \
		"$config" > "$output"
}

# Says nothing when it can't tell: no docker, no such node, or a cluster made
# from a config that doesn't publish that port at all. The exception is a
# demo port on a cluster created without the demo: that's a known cause, so it
# says so.
verify() {
	local cluster="$1" node_name="$1-control-plane" name value node actual bad=0
	command -v docker > /dev/null 2>&1 || return 0
	docker inspect "$node_name" > /dev/null 2>&1 || return 0
	while IFS='|' read -r name value node; do
		actual="$(docker port "$node_name" "$node/tcp" 2> /dev/null | sed -n 's/.*:\([0-9][0-9]*\)$/\1/p' | head -n 1)"
		if [ -z "$actual" ]; then
			case "$DEMO_PORTS" in
				*"$name|"*)
					echo "Error: OVERLAY_DIR is overlays/demo (the default), but the kind cluster '$cluster' was created without the demo's ports ($name and the others aren't published). A kind cluster's ports are fixed when it's created: run make kind/delete, then make kind/create, to have the demo. For Evtura without the demo, set OVERLAY_DIR=overlays/kind in your settings file instead." >&2
					return 1
					;;
			esac
			continue
		fi
		if [ "$actual" != "$value" ]; then
			echo "Error: $name is $value, but the kind cluster '$cluster' was created with port $actual. A kind cluster's ports are fixed when it's created: set $name=$actual, or recreate the cluster (make kind/delete, then make kind/create)." >&2
			bad=1
		fi
	done <<< "$PORTS"
	return "$bad"
}

# The tools container's forwards: each host port, and the node port behind it.
forwards() {
	local name value node
	while IFS='|' read -r name value node; do
		echo "$value $node"
	done <<< "$PORTS"
}

case "${1:-}" in
	check) check;;
	forwards) check && forwards;;
	free) check && free;;
	render)
		[ "$#" -eq 3 ] || { echo "usage: $0 render <kind config> <output>" >&2; exit 2; }
		check && render "$2" "$3"
		;;
	verify)
		[ "$#" -eq 2 ] || { echo "usage: $0 verify <cluster name>" >&2; exit 2; }
		check && verify "$2"
		;;
	*) echo "usage: $0 check | free | render <kind config> <output> | verify <cluster name> | forwards" >&2; exit 2;;
esac
