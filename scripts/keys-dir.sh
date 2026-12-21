#!/bin/bash
# Copyright © 2026 Evtura LLC.
# SPDX-License-Identifier: Apache-2.0

# Makes sure the keys folder exists and is private.
#
#   keys-dir.sh <keys dir>
set -e

KEYS_DIR="${1:?usage: $0 <keys dir>}"

if [ ! -d "$KEYS_DIR" ]; then
	( umask 077 && mkdir -p "$KEYS_DIR" )
fi
# Also for a folder that already existed with wider permissions.
chmod 700 "$KEYS_DIR"
