#!/usr/bin/env bash
# No network transport, no user store, no Keychain and no inherited live tests.
set -euo pipefail
cd "$(dirname "$0")/.."
exec env -u BILINE_LIVE_VIDEO_PATH -u BILINE_LIVE_OUT_DIR \
  -u BILINE_RUN_LIVE_MODEL_DISCOVERY -u BILINE_BENCH_4K_CLIP -u BILINE_BENCH_OUT_DIR \
  -u BILINE_PREVIEW_APPEARANCE -u BILINE_PREVIEW_SHEET \
  swift test -Xswiftc -DBILINE_OFFLINE_TESTS "$@"
