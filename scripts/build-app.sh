#!/usr/bin/env bash
# Builds and signs Biline.app (Apple Silicon arm64) from the Swift package.
#
# Usage:
#   bash scripts/build-app.sh                  # Build Biline.app & auto-sign with local cert (recommended)
#   bash scripts/build-app.sh --offline-preview  # Isolated local verification, no live services or user database
#   bash scripts/build-app.sh --install        # Also install to /Applications/Biline.app and open it
#   bash scripts/build-app.sh --zip            # Also archive dist/Biline.zip
#   bash scripts/build-app.sh --adhoc          # Force ad-hoc signing (for CI / public open-source releases)
#   bash scripts/build-app.sh --auto-cert      # If no cert exists on this Mac, create a local self-signed cert
#   bash scripts/build-app.sh --identity "..." # Sign with a specific Keychain identity name or SHA-1
#
# Signing priority (zero personal info hardcoded):
#   1. --adhoc or BILINE_SIGN_IDENTITY="-" / CODESIGN_ID="-" -> ad-hoc (-)
#   2. --identity / BILINE_SIGN_IDENTITY / CODESIGN_ID
#   3. First valid "Developer ID Application" identity in Keychain (best for distribution)
#   4. First valid "Apple Development" identity in Keychain (best for local builds, zero Keychain re-prompts)
#   5. First valid local code-signing identity (e.g. "Biline Local Signer")
#   6. Ad-hoc (-) fallback with one-line setup guidance

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Biline"
FINAL_BUNDLE="${ROOT_DIR}/${APP_NAME}.app"

OFFLINE_PREVIEW=0
FORCE_ADHOC=0
AUTO_CERT=0
DO_INSTALL=0
DO_ZIP=0
CLI_IDENTITY=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --offline-preview)
            OFFLINE_PREVIEW=1
            shift
            ;;
        --adhoc)
            FORCE_ADHOC=1
            shift
            ;;
        --auto-cert)
            AUTO_CERT=1
            shift
            ;;
        --install)
            DO_INSTALL=1
            shift
            ;;
        --zip)
            DO_ZIP=1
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
            sed -n '2,20p' "$0"
            exit 0
            ;;
        *)
            echo "ERROR: Unknown option: $1" >&2
            exit 2
            ;;
    esac
done

if [[ "$(uname)" != "Darwin" ]]; then
    echo "ERROR: Biline.app can only be built on macOS." >&2
    exit 1
fi

if [[ "$OFFLINE_PREVIEW" == "1" ]]; then
    if [[ "$DO_INSTALL" == "1" || "$DO_ZIP" == "1" || "$AUTO_CERT" == "1" ]]; then
        echo "ERROR: The temporary offline preview cannot install, distribute, or create a certificate." >&2
        exit 2
    fi
    FINAL_BUNDLE="$ROOT_DIR/.build/offline-preview/Biline.app"
fi

discover_signing_identity() {
    local identities
    identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"
    local match=""

    match="$(printf '%s\n' "${identities}" | awk -F'"' '/Developer ID Application:/ { print $2; exit }')"
    if [[ -n "${match}" ]]; then
        printf '%s' "${match}"
        return 0
    fi

    match="$(printf '%s\n' "${identities}" | awk -F'"' '/Apple Development:/ { print $2; exit }')"
    if [[ -n "${match}" ]]; then
        printf '%s' "${match}"
        return 0
    fi

    match="$(printf '%s\n' "${identities}" | awk -F'"' '/Biline Local Signer/ { print $2; exit }')"
    if [[ -n "${match}" ]]; then
        printf '%s' "${match}"
        return 0
    fi

    match="$(printf '%s\n' "${identities}" | awk -F'"' '/^ *[0-9]+\) / && NF >= 2 { print $2; exit }')"
    if [[ -n "${match}" ]]; then
        printf '%s' "${match}"
        return 0
    fi

    return 1
}

echo "==> Building ${APP_NAME} (release, Apple Silicon arm64)..."
cd "${ROOT_DIR}"
build_flags=(-c release --arch arm64)
if [[ "$OFFLINE_PREVIEW" == "1" ]]; then
    build_flags+=(--scratch-path "$ROOT_DIR/.build/offline-preview/objects" -Xswiftc -DBILINE_OFFLINE_TESTS)
fi
swift build "${build_flags[@]}"
BIN_PATH="$(swift build "${build_flags[@]}" --show-bin-path)/$APP_NAME"
if [[ ! -x "${BIN_PATH}" ]]; then
    echo "ERROR: Compiled binary not found at ${BIN_PATH}" >&2
    exit 1
fi

# Leave the last working build in place if assembly or signing fails.
STAGING="$(mktemp -d "${ROOT_DIR}/.build/biline-stage.XXXXXXXX")"
APP_BUNDLE="${STAGING}/${APP_NAME}.app"
echo "==> Assembling ${APP_BUNDLE}..."

mkdir -p "${APP_BUNDLE}/Contents/MacOS" "${APP_BUNDLE}/Contents/Resources"
cp "${BIN_PATH}" "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"
chmod +x "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"
# Strip local DWARF/STABS debug symbol table entries (N_SO / N_OSO local build paths)
# from the staged bundle executable before signing; the unstripped binary remains in .build/.
strip -S "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"
cp "${ROOT_DIR}/Resources/Info.plist" "${APP_BUNDLE}/Contents/Info.plist"
plist="$APP_BUNDLE/Contents/Info.plist"
if [[ "$OFFLINE_PREVIEW" == "1" ]]; then
    plutil -replace CFBundleIdentifier -string com.dyifoo.biline.offline "$plist"
    plutil -replace CFBundleDisplayName -string "Biline 字轨 · 离线验收" "$plist"
    plutil -remove CFBundleDocumentTypes "$plist"
    plutil -replace BilineUpdateBaseURL -string "" "$plist"
    plutil -replace BilineUpdatePublicKey -string "" "$plist"
    plutil -insert BilineOfflinePreview -bool true "$plist"
else
    if [[ -n "${BILINE_UPDATE_BASE_URL:-}" ]]; then
        plutil -replace BilineUpdateBaseURL -string "${BILINE_UPDATE_BASE_URL}" "$plist"
    fi
    if [[ -n "${BILINE_UPDATE_PUBLIC_KEY:-}" ]]; then
        plutil -replace BilineUpdatePublicKey -string "${BILINE_UPDATE_PUBLIC_KEY}" "$plist"
    fi
fi
printf 'APPL????' > "${APP_BUNDLE}/Contents/PkgInfo"

if [[ -f "${ROOT_DIR}/Resources/AppIcon.icns" ]]; then
    cp "${ROOT_DIR}/Resources/AppIcon.icns" "${APP_BUNDLE}/Contents/Resources/AppIcon.icns"
fi

plutil -lint "${APP_BUNDLE}/Contents/Info.plist" >/dev/null

# Resolve signing identity
RESOLVED_ID=""
SIGN_MODE="auto"
if [[ "${FORCE_ADHOC}" == "1" ]]; then
    RESOLVED_ID="-"
    SIGN_MODE="adhoc (explicit)"
elif [[ -n "${CLI_IDENTITY}" ]]; then
    RESOLVED_ID="${CLI_IDENTITY}"
    SIGN_MODE="explicit (--identity)"
elif [[ -n "${BILINE_SIGN_IDENTITY:-}" ]]; then
    RESOLVED_ID="${BILINE_SIGN_IDENTITY}"
    SIGN_MODE="env (BILINE_SIGN_IDENTITY)"
elif [[ -n "${CODESIGN_ID:-}" ]]; then
    RESOLVED_ID="${CODESIGN_ID}"
    SIGN_MODE="env (CODESIGN_ID)"
else
    if RESOLVED_ID="$(discover_signing_identity)"; then
        SIGN_MODE="auto-detected"
    elif [[ "${AUTO_CERT}" == "1" && -x "${ROOT_DIR}/scripts/sign-app.sh" ]]; then
        echo "==> No signing certificate found; creating local self-signed certificate..."
        bash "${ROOT_DIR}/scripts/sign-app.sh" --create-cert-only
        RESOLVED_ID="$(discover_signing_identity || printf '-')"
        SIGN_MODE="auto-created local cert"
    else
        RESOLVED_ID="-"
        SIGN_MODE="adhoc fallback (no local cert found)"
    fi
fi

if [[ "${RESOLVED_ID}" == "-" ]]; then
    echo "==> Signing ${APP_BUNDLE} [${SIGN_MODE}: ad-hoc]"
    codesign --force --deep --sign - "${APP_BUNDLE}"
    if [[ "${FORCE_ADHOC}" != "1" ]]; then
        echo "TIP: Ad-hoc builds prompt macOS Keychain again after rebuilds."
        echo "     Run 'bash scripts/sign-app.sh --create-cert' once (free, no Apple Developer account needed)"
        echo "     or sign in with an Apple ID in Xcode so future builds auto-sign cleanly."
    fi
elif [[ "${RESOLVED_ID}" == Developer\ ID\ Application:* ]]; then
    echo "==> Signing ${APP_BUNDLE} [${SIGN_MODE}: Developer ID Application]"
    codesign --force --deep --options runtime --timestamp --sign "${RESOLVED_ID}" "${APP_BUNDLE}"
else
    # Avoid printing personal email to stdout logs when using Apple Development certs
    KIND_LABEL="Local Certificate"
    if [[ "${RESOLVED_ID}" == Apple\ Development:* ]]; then
        KIND_LABEL="Apple Development"
    elif [[ "${RESOLVED_ID}" == "Biline Local Signer" ]]; then
        KIND_LABEL="Biline Local Signer"
    fi
    echo "==> Signing ${APP_BUNDLE} [${SIGN_MODE}: ${KIND_LABEL}, hardened runtime]"
    codesign --force --deep --options runtime --timestamp=none --sign "${RESOLVED_ID}" "${APP_BUNDLE}"
fi

codesign --verify --deep --strict --verbose=1 "${APP_BUNDLE}"
if [[ -L "$FINAL_BUNDLE" || ( -e "$FINAL_BUNDLE" && ! -d "$FINAL_BUNDLE" ) ]]; then
    echo "ERROR: Unexpected output path. Existing file left untouched." >&2
    exit 1
fi
if [[ -d "$FINAL_BUNDLE" ]]; then
    /usr/bin/trash "$FINAL_BUNDLE" || {
        echo "ERROR: Could not preserve the previous build. Staged bundle: $APP_BUNDLE" >&2
        exit 1
    }
fi
mv "$APP_BUNDLE" "$FINAL_BUNDLE"
APP_BUNDLE="$FINAL_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"
echo "==> Done: $APP_BUNDLE"

if [[ "${DO_ZIP}" == "1" ]]; then
    mkdir -p "${ROOT_DIR}/dist"
    ZIP_PATH="${ROOT_DIR}/dist/${APP_NAME}.zip"
    if [[ -e "$ZIP_PATH" ]]; then /usr/bin/trash "$ZIP_PATH"; fi
    ditto -c -k --keepParent "${APP_BUNDLE}" "${ZIP_PATH}"
    echo "==> Archived: ${ZIP_PATH}"
fi

if [[ "${DO_INSTALL}" == "1" ]]; then
    pkill -x "${APP_NAME}" 2>/dev/null && sleep 1 || true
    if [[ -d "/Applications/${APP_NAME}.app" ]]; then
        /usr/bin/trash "/Applications/$APP_NAME.app" || {
            echo "ERROR: Could not move the installed app to Trash. Installation stopped." >&2
            exit 1
        }
    fi
    ditto "${APP_BUNDLE}" "/Applications/${APP_NAME}.app"
    touch "/Applications/${APP_NAME}.app"
    LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
    [[ -x "${LSREGISTER}" ]] && "${LSREGISTER}" -f "/Applications/${APP_NAME}.app" || true
    echo "==> Installed: /Applications/${APP_NAME}.app"
    open "/Applications/${APP_NAME}.app"
fi
