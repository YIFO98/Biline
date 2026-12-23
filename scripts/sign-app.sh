#!/usr/bin/env bash
# Re-signs an existing Biline.app with a stable local macOS code-signing certificate
# so macOS Keychain remembers your permission across updates (no repeated password prompts).
#
# Usage:
#   bash scripts/sign-app.sh                                # Auto-find cert & sign ./Biline.app or /Applications/Biline.app
#   bash scripts/sign-app.sh /Applications/Biline.app       # Sign a specific Biline.app bundle
#   bash scripts/sign-app.sh --create-cert [path/to/app]    # Create a free local self-signed cert (no Xcode needed) & sign
#   bash scripts/sign-app.sh --create-cert-only             # Only ensure the free local cert exists in login Keychain

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CERT_NAME="Biline Local Signer"
CREATE_CERT=0
CREATE_CERT_ONLY=0
TARGET_APP=""
CLI_IDENTITY=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --create-cert)
            CREATE_CERT=1
            shift
            ;;
        --create-cert-only)
            CREATE_CERT=1
            CREATE_CERT_ONLY=1
            shift
            ;;
        --identity)
            if [[ $# -lt 2 ]]; then
                echo "ERROR: --identity requires a certificate name or SHA-1 hash." >&2
                exit 2
            fi
            CLI_IDENTITY="$2"
            shift 2
            ;;
        -h|--help)
            sed -n '2,12p' "$0"
            exit 0
            ;;
        *)
            TARGET_APP="$1"
            shift
            ;;
    esac
done

if [[ "$(uname)" != "Darwin" ]]; then
    echo "ERROR: This script only runs on macOS." >&2
    exit 1
fi

discover_identity() {
    local identities
    identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"
    local match=""

    for pattern in "Developer ID Application:" "Apple Development:" "${CERT_NAME}"; do
        match="$(printf '%s\n' "${identities}" | awk -F'"' -v p="${pattern}" '$0 ~ p { print $2; exit }')"
        if [[ -n "${match}" ]]; then
            printf '%s' "${match}"
            return 0
        fi
    done

    match="$(printf '%s\n' "${identities}" | awk -F'"' '/^ *[0-9]+\) / && NF >= 2 { print $2; exit }')"
    if [[ -n "${match}" ]]; then
        printf '%s' "${match}"
        return 0
    fi
    return 1
}

ensure_local_self_signed_cert() {
    if security find-identity -v -p codesigning 2>/dev/null | grep -Fq "\"${CERT_NAME}\""; then
        echo "==> Local code-signing certificate '${CERT_NAME}' already exists."
        return 0
    fi

    echo "==> Creating free 10-year local code-signing certificate '${CERT_NAME}'..."
    echo "    macOS will ask once for your login password to trust it for local code signing."

    local tmpdir
    tmpdir="$(mktemp -d)"
    trap 'rm -rf "${tmpdir}"' EXIT

    cat > "${tmpdir}/cert.conf" <<EOF
[req]
distinguished_name = req_dn
x509_extensions = codesign_ext
prompt = no

[req_dn]
CN = ${CERT_NAME}

[codesign_ext]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF

    local p12_pass
    p12_pass="$(openssl rand -hex 32)"
    openssl req -x509 -newkey rsa:2048 -passout fd:3 3<<<"$p12_pass" \
        -keyout "${tmpdir}/key.pem" \
        -out "${tmpdir}/cert.pem" \
        -days 3650 \
        -config "${tmpdir}/cert.conf" 2>/dev/null

    openssl pkcs12 -export -legacy \
        -inkey "${tmpdir}/key.pem" \
        -in "${tmpdir}/cert.pem" \
        -out "${tmpdir}/cert.p12" \
        -passin fd:3 -passout fd:4 3<<<"$p12_pass" 4<<<"$p12_pass" 2>/dev/null || \
    openssl pkcs12 -export \
        -inkey "${tmpdir}/key.pem" \
        -in "${tmpdir}/cert.pem" \
        -out "${tmpdir}/cert.p12" \
        -passin fd:3 -passout fd:4 3<<<"$p12_pass" 4<<<"$p12_pass" 2>/dev/null

    local login_kc="${HOME}/Library/Keychains/login.keychain-db"
    security import "${tmpdir}/cert.p12" -k "${login_kc}" -P "${p12_pass}" -T /usr/bin/codesign
    security add-trusted-cert -r trustRoot -p codeSign -k "${login_kc}" "${tmpdir}/cert.pem"

    rm -rf "${tmpdir}"
    trap - EXIT
    echo "==> Local certificate '${CERT_NAME}' is ready in your login Keychain."
}

if [[ "${CREATE_CERT}" == "1" ]]; then
    ensure_local_self_signed_cert
    if [[ "${CREATE_CERT_ONLY}" == "1" ]]; then
        exit 0
    fi
fi

if [[ -z "${TARGET_APP}" ]]; then
    if [[ -d "${ROOT_DIR}/Biline.app" ]]; then
        TARGET_APP="${ROOT_DIR}/Biline.app"
    elif [[ -d "/Applications/Biline.app" ]]; then
        TARGET_APP="/Applications/Biline.app"
    else
        echo "ERROR: Biline.app not found. Pass its path, e.g.: bash scripts/sign-app.sh /Applications/Biline.app" >&2
        exit 1
    fi
fi

if [[ ! -d "${TARGET_APP}/Contents/MacOS" ]]; then
    echo "ERROR: Invalid app bundle: ${TARGET_APP}" >&2
    exit 1
fi

IDENTITY="${CLI_IDENTITY:-${BILINE_SIGN_IDENTITY:-${CODESIGN_ID:-}}}"
if [[ -z "${IDENTITY}" ]]; then
    if ! IDENTITY="$(discover_identity)"; then
        echo "No valid code-signing certificate found on this Mac."
        echo "Run with --create-cert to create a free local certificate automatically:"
        echo "  bash scripts/sign-app.sh --create-cert \"${TARGET_APP}\""
        exit 1
    fi
fi

# Re-sign only Biline. Leave quarantine and Gatekeeper decisions to macOS.
bundle_id="$(plutil -extract CFBundleIdentifier raw -o - "$TARGET_APP/Contents/Info.plist")"
if [[ "$bundle_id" != "com.dyifoo.biline" || ! -x "$TARGET_APP/Contents/MacOS/Biline" || -L "$TARGET_APP" ]]; then
    echo "ERROR: Expected a Biline bundle, refusing to re-sign this path." >&2
    exit 1
fi

if [[ "${IDENTITY}" == Developer\ ID\ Application:* ]]; then
    echo "==> Signing ${TARGET_APP} with Developer ID Application..."
    codesign --force --deep --options runtime --timestamp --sign "${IDENTITY}" "${TARGET_APP}"
else
    echo "==> Signing ${TARGET_APP} with local certificate..."
    codesign --force --deep --options runtime --timestamp=none --sign "${IDENTITY}" "${TARGET_APP}"
fi

codesign --verify --deep --strict --verbose=1 "${TARGET_APP}"
echo "==> Done. macOS may ask you to confirm access to existing Keychain entries."
