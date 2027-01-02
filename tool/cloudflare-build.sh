#!/usr/bin/env bash
# Cloudflare Workers build script for the OpsApp Flutter web frontend.
#
# Cloudflare's build image has no Flutter SDK, so we download a pinned
# release, then build the web bundle with the backend URL injected.
#
# The Cloudflare project is a Worker (Workers Builds), not a Pages site, so
# the published directory is declared in wrangler.jsonc (assets.directory)
# rather than a dashboard field. Project settings must match:
#   Build command  -> bash tool/cloudflare-build.sh
#   Deploy command -> npx wrangler versions upload
#
# The build variables are under Settings -> Build -> Variables and secrets, NOT
# the runtime "Variables and Secrets" section, which a build never sees.
#
# Optional env vars:
#   FLUTTER_VERSION -> defaults to the version below; override to upgrade.
#   ET_APP_ID + ET_WRITE_KEY -> switch usage analytics on (both, or neither;
#                    see below). ET_BASE_URL optional.

set -euo pipefail

FLUTTER_VERSION="${FLUTTER_VERSION:-3.41.7}"
FLUTTER_DIR="$HOME/flutter"
ARCHIVE="flutter_linux_${FLUTTER_VERSION}-stable.tar.xz"
ARCHIVE_URL="https://storage.googleapis.com/flutter_infra_release/releases/stable/linux/${ARCHIVE}"

# ---------------------------------------------------------------------------
# The server this build talks to. The same rule in every Vistar app:
#   the live branch         LIVE_SERVER
#   any other branch        UAT, so a preview never writes to production
#   API_BASE_URL is set     that address
#   no branch, no address   the build stops here (and the app refuses it too)
# ---------------------------------------------------------------------------
LIVE_BRANCH="main"
LIVE_SERVER="https://api.vistarlogitek.com"
API_PATH="/api/v1/ops-backend"
BRANCH="${CF_PAGES_BRANCH:-${WORKERS_CI_BRANCH:-}}"
if [ -z "${API_BASE_URL:-}" ]; then
  case "$BRANCH" in
    "$LIVE_BRANCH") API_BASE_URL="${LIVE_SERVER}${API_PATH}" ;;
    "") echo "!! API_BASE_URL is not set, and this is not a Cloudflare build." >&2; exit 1 ;;
    *) API_BASE_URL="https://uat-api.vistarlogitek.com${API_PATH}" ;;
  esac
fi
API_BASE_URL="${API_BASE_URL%/}"
if [[ ! "$API_BASE_URL" =~ ^https://[A-Za-z0-9.-]+${API_PATH}$ ]]; then
  echo "!! API_BASE_URL must be https://<host>${API_PATH}, not ${API_BASE_URL}" >&2
  exit 1
fi
echo ">> Server: ${API_BASE_URL} (branch ${BRANCH:-none})"

if ! command -v xz >/dev/null 2>&1; then
  echo "ERROR: 'xz' is not available in the build image, so the Flutter archive"
  echo "       cannot be extracted. Install xz-utils or pin a build image that"
  echo "       provides it."
  exit 1
fi

if [ ! -x "$FLUTTER_DIR/bin/flutter" ]; then
  echo "==> Downloading Flutter ${FLUTTER_VERSION}"
  curl -fsSL "$ARCHIVE_URL" -o "/tmp/${ARCHIVE}"
  echo "==> Extracting Flutter"
  mkdir -p "$HOME"
  tar -xf "/tmp/${ARCHIVE}" -C "$HOME"
  rm -f "/tmp/${ARCHIVE}"
fi

export PATH="$FLUTTER_DIR/bin:$PATH"

# The build runs as a non-root user against a fresh checkout; mark both trees
# safe so Flutter's internal git calls don't abort on dubious ownership.
git config --global --add safe.directory "$FLUTTER_DIR" || true
git config --global --add safe.directory "$PWD" || true

flutter --version
flutter config --enable-web
flutter pub get

DART_DEFINES=(--dart-define=API_BASE_URL="${API_BASE_URL}")

# Usage analytics (lib/core/telemetry/telemetry.dart). On only when BOTH build
# variables are set (Settings -> Build -> Variables and secrets): ET_APP_ID
# (ops_app) and ET_WRITE_KEY (as a secret). Either missing: no define is passed
# and the app sends nothing, exactly as before. ET_BASE_URL is optional (events
# go to the API host by default). Never echo the key.
if [ -n "${ET_APP_ID:-}" ] && [ -n "${ET_WRITE_KEY:-}" ]; then
  DART_DEFINES+=(--dart-define=ET_APP_ID="${ET_APP_ID}" --dart-define=ET_WRITE_KEY="${ET_WRITE_KEY}")
  if [ -n "${ET_BASE_URL:-}" ]; then
    DART_DEFINES+=(--dart-define=ET_BASE_URL="${ET_BASE_URL}")
  fi
  echo "==> Usage analytics on, as ${ET_APP_ID}"
else
  echo "==> Usage analytics off (ET_APP_ID / ET_WRITE_KEY not set)"
fi

echo "==> Building web bundle (API_BASE_URL=${API_BASE_URL})"
flutter build web --release "${DART_DEFINES[@]}"

echo "==> Done. Build output directory: build/web"
