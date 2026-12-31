#!/usr/bin/env bash
# End-to-end round-trip check for scripts/update-tool.swift:
# keygen -> signed manifest -> verify OK -> tamper rejected.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap '/usr/bin/trash "$TMP_DIR"' EXIT

# A disposable test pair stays in memory. Never put a private key in the
# test directory or inherit a signing identity from the release environment.
KEYS_JSON="$(swift "$ROOT_DIR/scripts/update-tool.swift" keygen --json)"
PRIV_KEY="$(printf '%s' "$KEYS_JSON" | python3 -B -c 'import json, sys; print(json.load(sys.stdin)["privateKey"])')"
PUB_KEY="$(printf '%s' "$KEYS_JSON" | python3 -B -c 'import json, sys; print(json.load(sys.stdin)["publicKey"])')"
unset KEYS_JSON

SAMPLE_ZIP="$TMP_DIR/Biline-0.1.0.zip"
printf 'biline-synthetic-release-archive-v0.1.0\n' > "$SAMPLE_ZIP"

MANIFEST="$TMP_DIR/latest.json"
BILINE_UPDATE_PRIVATE_KEY="$PRIV_KEY" swift "$ROOT_DIR/scripts/update-tool.swift" manifest \
    --version 0.1.0 \
    --zip "$SAMPLE_ZIP" \
    --notes-zh "首版发布" \
    --notes-en "Initial release" \
    --base-url "https://biline.duyifo.com" \
    --repo "YIFO98/Biline" \
    --output "$MANIFEST" \
    --require-signature
unset PRIV_KEY

swift "$ROOT_DIR/scripts/update-tool.swift" verify \
    --zip "$SAMPLE_ZIP" \
    --manifest "$MANIFEST" \
    --version 0.1.0 \
    --public-key "$PUB_KEY"

# Tamper zip must fail verification
TAMPER_ZIP="$TMP_DIR/Biline-0.1.0-tampered.zip"
printf 'biline-synthetic-release-archive-TAMPERED\n' > "$TAMPER_ZIP"
if swift "$ROOT_DIR/scripts/update-tool.swift" verify \
    --zip "$TAMPER_ZIP" \
    --manifest "$MANIFEST" \
    --version 0.1.0 \
    --public-key "$PUB_KEY" >/dev/null 2>&1; then
    echo "ERROR: tampered archive unexpectedly passed verification!" >&2
    exit 1
fi

echo "UPDATE-TOOL-CHECK OK"
