#!/bin/bash
# Copyright © 2026 Evtura LLC.
# SPDX-License-Identifier: Apache-2.0

# Checks, from inside the cluster, that each workspace's metric store can only
# be written by that workspace. For each
# store, prometheus-<ws> in the observability namespace:
#
#   - its own writer's certificate gets through the sidecar's TLS (the control:
#     whatever Prometheus then says about the empty body, it's not refused);
#   - the next workspace's writer certificate is refused during the handshake;
#   - a write on the plain read port (9090) is refused with 403.
#
# One short-lived curl pod does all of it; the writer certificates and the
# demo CA reach it on stdin and are gone with the pod.
#
#   demo-store-writes.sh <demo cert dir> <observability namespace>
#
# Prints ok/FAIL lines like demo.sh verify; exits 1 if any check fails.
# Written for the bash 3.2 that macOS ships.
set -u

CERTS="${1:?usage: $0 <demo cert dir> <observability namespace>}"
NS="${2:?usage: $0 <demo cert dir> <observability namespace>}"
STORES="infra web sales support"
IMAGE=curlimages/curl:8.23.0

ok() { printf '  ok    %s\n' "$*"; }
fail() { printf '  FAIL  %s\n' "$*"; failed=1; }
failed=0

WORK="$(mktemp -d)" || exit 1
trap 'rm -rf "$WORK"' EXIT
cp "$CERTS/demo-ca.crt" "$WORK/ca.crt" || exit 1
for ws in $STORES; do
	cp "$CERTS/writer-$ws.crt" "$CERTS/writer-$ws.key" "$WORK/" || exit 1
done

# Runs in the pod. Prints "<store> <own> <other> <plain>" per store, each an
# HTTP status, 000 when the connection or handshake failed.
# shellcheck disable=SC2016
pod_script='
mkdir -p /tmp/c && tar -xf - -C /tmp/c || exit 1
write() {
	curl -s -o /dev/null -w "%{http_code}" --max-time 5 --cacert /tmp/c/ca.crt \
		--cert "/tmp/c/writer-$1.crt" --key "/tmp/c/writer-$1.key" \
		-X POST -H "Content-Type: application/x-protobuf" --data-binary "" \
		"https://prometheus-$2.'"$NS"'.svc:9443/api/v1/write"
}
set -- '"$STORES"'
first=$1
while [ $# -gt 0 ]; do
	ws=$1; shift; other=${1:-$first}
	plain="$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 -X POST --data-binary "" "http://prometheus-$ws:9090/api/v1/write")"
	echo "$ws $(write "$ws" "$ws") $other $(write "$other" "$ws") $plain"
done
'

if ! tar -C "$WORK" -cf - . | kubectl -n "$NS" run "store-writes-$$" --rm -i --quiet --restart=Never \
	--image="$IMAGE" --command -- sh -c "$pod_script" > "$WORK/out" 2> "$WORK/err"; then
	fail "Couldn't run the store write checks in $NS: $(tr '\n' ' ' < "$WORK/err")"
	exit 1
fi

for ws in $STORES; do
	line="$(grep "^$ws " "$WORK/out")"
	if [ -z "$line" ]; then fail "prometheus-$ws: no result from the check pod"; continue; fi
	set -- $line
	own="$2" other="$3" other_code="$4" plain="$5"
	if [ "$own" = 000 ] || [ "$own" = 403 ]; then
		fail "prometheus-$ws refuses its own writer's certificate (HTTP $own)"
	elif [ "$other_code" != 000 ]; then
		fail "prometheus-$ws let $other's writer certificate through (HTTP $other_code)"
	elif [ "$plain" != 403 ]; then
		fail "prometheus-$ws accepts writes on its read port 9090 (HTTP $plain, expected 403)"
	else
		ok "prometheus-$ws takes writes only with $ws's certificate: $other's is refused, and its read port refuses writes (403)"
	fi
done
exit "$failed"
