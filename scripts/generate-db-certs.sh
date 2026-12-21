#!/bin/bash
# Copyright © 2026 Evtura LLC.
# SPDX-License-Identifier: Apache-2.0

# Generates self-signed TLS material for the local Postgres instance in base
# (db-deployment.yaml). Output lands in the directory given as the first
# argument - `make certs` passes build/certs/db (gitignored - regenerate,
# don't hand-edit). Safe to re-run: existing files
# are left alone unless you remove them first (or run `make regen-certs`).
set -e

OUTPUT_DIR="${1:?usage: $0 <output dir>}"
mkdir -p "$OUTPUT_DIR"

VALIDITY_DAYS=3650  # 10 years - dev/test only, not for production use
KEY_SIZE=2048

echo "Generating Postgres TLS material in $OUTPUT_DIR ..."

# ------------ Postgres Database TLS ------------
openssl genrsa -out "$OUTPUT_DIR/db-ca.key" $KEY_SIZE
openssl req -new -x509 -days $VALIDITY_DAYS -key "$OUTPUT_DIR/db-ca.key" \
    -subj "/CN=Postgres-CA" -out "$OUTPUT_DIR/db-ca.crt"

openssl genrsa -out "$OUTPUT_DIR/db-server.key" $KEY_SIZE
openssl req -new -key "$OUTPUT_DIR/db-server.key" \
    -subj "/CN=postgres" -out "$OUTPUT_DIR/db-server.csr"
openssl x509 -req -days $VALIDITY_DAYS -in "$OUTPUT_DIR/db-server.csr" \
    -CA "$OUTPUT_DIR/db-ca.crt" -CAkey "$OUTPUT_DIR/db-ca.key" -CAcreateserial \
    -extfile <(printf "subjectAltName=DNS:postgres,DNS:localhost,IP:127.0.0.1,IP:::1") \
    -out "$OUTPUT_DIR/db-server.crt"
rm "$OUTPUT_DIR/db-server.csr"

openssl genrsa -out "$OUTPUT_DIR/db-client.key" $KEY_SIZE
openssl req -new -key "$OUTPUT_DIR/db-client.key" \
    -subj "/CN=postgres-client" -out "$OUTPUT_DIR/db-client.csr"
openssl x509 -req -days $VALIDITY_DAYS -in "$OUTPUT_DIR/db-client.csr" \
    -CA "$OUTPUT_DIR/db-ca.crt" -CAkey "$OUTPUT_DIR/db-ca.key" -CAcreateserial \
    -out "$OUTPUT_DIR/db-client.crt"
rm "$OUTPUT_DIR/db-client.csr"

chmod 600 "$OUTPUT_DIR"/*.key
chmod 644 "$OUTPUT_DIR"/*.crt

echo "Done."
