#!/bin/bash
# Copyright © 2026 Evtura LLC.
# SPDX-License-Identifier: Apache-2.0

# Generates the demo's TLS material: one CA, the demo CA, and every
# certificate it signs, so that each side of every connection to and from
# Evtura trusts the other.
#
# Output lands in the directory given as the first argument (make passes
# build/certs/demo, gitignored): <name>.crt and <name>.key for each. Safe to
# re-run: a file that exists is left alone, so a setup made before a
# certificate was added gets it, and keeps its CA. Delete a file (or the
# directory) to issue it again; deleting the CA means issuing everything
# again and reconfiguring the demo (make demo/reset demo/configure).
set -e

OUTPUT_DIR="${1:?usage: $0 <output dir>}"
mkdir -p "$OUTPUT_DIR"

VALIDITY_DAYS=3650  # 10 years - dev/test only
KEY_SIZE=2048

# Addresses that certificates name. The pinned ClusterIPs must match
# overlays/demo/envoy-fleet/envoy-nodes.yaml and overlays/demo/evtura/10-infra.json.
XDS_HOST=ext-evtura-envoy.evtura.svc.cluster.local
OTLP_HOST=ext-evtura-otel.evtura.svc.cluster.local
ADMIN_IP_0=10.96.0.240
ADMIN_IP_1=10.96.0.241
# Each workspace's metric store is prometheus-<store> in this namespace.
OBS_NAMESPACE=evtura-observability

say_once() {
	if [ -z "${said:-}" ]; then
		echo "Generating the demo's TLS material in $OUTPUT_DIR ..."
		said=1
	fi
}

if [ ! -f "$OUTPUT_DIR/demo-ca.crt" ]; then
	say_once
	openssl genrsa -out "$OUTPUT_DIR/demo-ca.key" $KEY_SIZE 2> /dev/null
	openssl req -new -x509 -days $VALIDITY_DAYS -key "$OUTPUT_DIR/demo-ca.key" \
		-subj "/CN=Evtura-Demo-CA" -out "$OUTPUT_DIR/demo-ca.crt"
fi

# issue <name> <common name> <subjectAltName> <serverAuth|clientAuth>
issue() {
	local name="$1" cn="$2" san="$3" eku="$4"
	[ -f "$OUTPUT_DIR/$name.crt" ] && return 0
	say_once
	openssl genrsa -out "$OUTPUT_DIR/$name.key" $KEY_SIZE 2> /dev/null
	openssl req -new -key "$OUTPUT_DIR/$name.key" -subj "/CN=$cn" -out "$OUTPUT_DIR/$name.csr"
	openssl x509 -req -days $VALIDITY_DAYS -in "$OUTPUT_DIR/$name.csr" \
		-CA "$OUTPUT_DIR/demo-ca.crt" -CAkey "$OUTPUT_DIR/demo-ca.key" -CAcreateserial \
		-extfile <(printf "subjectAltName=%s\nextendedKeyUsage=%s\n" "$san" "$eku") \
		-out "$OUTPUT_DIR/$name.crt" 2> /dev/null
	rm "$OUTPUT_DIR/$name.csr"
	echo "  $name.crt ($san)"
}

# Evtura's servers: the proxies check them against the demo CA.
issue xds-server "$XDS_HOST" "DNS:$XDS_HOST" serverAuth
issue otlp-server "$OTLP_HOST" "DNS:$OTLP_HOST" serverAuth

# The proxies: one client certificate for both pods, to ADS and the receiver
# (a file in the pods), and one server certificate for their admin listeners,
# naming both pinned addresses Evtura's admin proxy dials (an Evtura Cert,
# which Evtura sends them with infra's config node-admin).
issue fleet-client envoy-infra-fleet "DNS:envoy-infra-fleet" clientAuth
issue envoy-admin envoy-infra-admin \
	"IP:$ADMIN_IP_0,IP:$ADMIN_IP_1,DNS:envoy-infra-0-admin,DNS:envoy-infra-1-admin" serverAuth

# Evtura's admin proxy, the one client the admin listeners let in.
issue admin-proxy evtura-admin-proxy "DNS:evtura-admin-proxy" clientAuth

# www-edge's sites: IT Web's, and Sales' own. Neither names the other's
# domain: Evtura refuses a certificate that covers another config's domain.
issue www www.example.com "DNS:www.example.com" serverAuth
issue sales-site sales.example.com "DNS:sales.example.com" serverAuth

# Each workspace's metric store (its sidecar's write listener), and one
# writer per workspace, so each team holds only its own key. A store's
# sidecar lets in only its own workspace's writer.
for ws in infra web sales support; do
	host="prometheus-$ws.$OBS_NAMESPACE.svc"
	issue "prometheus-$ws" "$host" "DNS:$host,DNS:$host.cluster.local" serverAuth
	issue "writer-$ws" "metrics-writer-$ws" "DNS:metrics-writer-$ws" clientAuth
done

chmod 600 "$OUTPUT_DIR"/*.key
chmod 644 "$OUTPUT_DIR"/*.crt
