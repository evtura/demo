#!/bin/bash
# Copyright © 2026 Evtura LLC.
# SPDX-License-Identifier: Apache-2.0

# Generates self-signed TLS material for the Evtura API and cluster listeners.
# Output lands in the directory given as the first argument - `make certs`
# passes build/certs/evtura (gitignored - regenerate, don't hand-edit). Safe to re-run: existing files are left alone unless you
# remove them first (or run `make regen-certs`).
set -e

OUTPUT_DIR="${1:?usage: $0 <output dir>}"
mkdir -p "$OUTPUT_DIR"

VALIDITY_DAYS=3650  # 10 years - dev/test only, not for production use
KEY_SIZE=2048

echo "Generating Evtura TLS material in $OUTPUT_DIR ..."

# ------------ Cluster TLS ------------
openssl genrsa -out "$OUTPUT_DIR/cluster-ca.key" $KEY_SIZE
openssl req -new -x509 -days $VALIDITY_DAYS -key "$OUTPUT_DIR/cluster-ca.key" \
    -subj "/CN=Cluster-CA" -out "$OUTPUT_DIR/cluster-ca.crt"

openssl genrsa -out "$OUTPUT_DIR/cluster-client.key" $KEY_SIZE
openssl req -new -key "$OUTPUT_DIR/cluster-client.key" \
    -subj "/CN=cluster-client" -out "$OUTPUT_DIR/cluster-client.csr"
openssl x509 -req -days $VALIDITY_DAYS -in "$OUTPUT_DIR/cluster-client.csr" \
    -CA "$OUTPUT_DIR/cluster-ca.crt" -CAkey "$OUTPUT_DIR/cluster-ca.key" -CAcreateserial \
    -out "$OUTPUT_DIR/cluster-client.crt"
rm "$OUTPUT_DIR/cluster-client.csr"

# ------------ API TLS ------------
openssl genrsa -out "$OUTPUT_DIR/api-ca.key" $KEY_SIZE
openssl req -new -x509 -days $VALIDITY_DAYS -key "$OUTPUT_DIR/api-ca.key" \
    -subj "/CN=API-CA" -out "$OUTPUT_DIR/api-ca.crt"

openssl genrsa -out "$OUTPUT_DIR/api-server.key" $KEY_SIZE
openssl req -new -key "$OUTPUT_DIR/api-server.key" \
    -subj "/CN=api-server" -out "$OUTPUT_DIR/api-server.csr"
openssl x509 -req -days $VALIDITY_DAYS -in "$OUTPUT_DIR/api-server.csr" \
    -CA "$OUTPUT_DIR/api-ca.crt" -CAkey "$OUTPUT_DIR/api-ca.key" -CAcreateserial \
    -extfile <(printf "subjectAltName=DNS:api-server,DNS:localhost,IP:127.0.0.1,IP:::1") \
    -out "$OUTPUT_DIR/api-server.crt"
rm "$OUTPUT_DIR/api-server.csr"

chmod 600 "$OUTPUT_DIR"/*.key
chmod 644 "$OUTPUT_DIR"/*.crt

echo "Done."
