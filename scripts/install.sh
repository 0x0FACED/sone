#!/usr/bin/env bash
set -euo pipefail

REPO="${SONE_REPO:-0x0FACED/sone}"
VERSION="${SONE_VERSION:-}"
INSTALL_DIR="${SONE_INSTALL_DIR:-}"
SKIP_CHECKSUM=0

usage() {
  cat <<'EOF'
Install or update Sone from GitHub Releases (Linux x64 and macOS universal).

Usage:
  install.sh [--version <tag>] [--dir <path>] [--skip-checksum] [--help]

Options:
  --version <tag>   Release tag to install (e.g. v1.1.2). Defaults to latest.
  --dir <path>      Target directory (Linux bundle dir, or macOS Applications dir).
  --skip-checksum   Skip SHA256SUMS verification (only for older releases without it).
  -h, --help        Show this help message.

Environment variables:
  SONE_VERSION      Same as --version.
  SONE_INSTALL_DIR  Same as --dir.
  SONE_REPO         GitHub repository (default: 0x0FACED/sone).
EOF
}

die() {
  echo "Error: $*" >&2
  exit 1
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)
      [[ $# -ge 2 ]] || die "--version requires a value"
      VERSION="$2"
      shift 2
      ;;
    --dir)
      [[ $# -ge 2 ]] || die "--dir requires a value"
      INSTALL_DIR="$2"
      shift 2
      ;;
    --skip-checksum)
      SKIP_CHECKSUM=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "Unknown argument: $1 (use --help for usage)"
      ;;
  esac
done

need_cmd curl
need_cmd mktemp

OS="$(uname -s)"
ARCH="$(uname -m)"

case "$OS" in
  Linux)
    case "$ARCH" in
      x86_64|amd64) ;;
      *) die "Unsupported Linux architecture: $ARCH (only x86_64 is published)" ;;
    esac
    ASSET_SUFFIX="-linux-x64.tar.gz"
    need_cmd tar
    ;;
  Darwin)
    case "$ARCH" in
      arm64|x86_64) ;;
      *) die "Unsupported macOS architecture: $ARCH" ;;
    esac
    ASSET_SUFFIX="-macos-universal.zip"
    need_cmd ditto
    ;;
  *)
    die "Unsupported OS: $OS (this script supports Linux and macOS)"
    ;;
esac

if [[ -z "$VERSION" ]]; then
  EFFECTIVE_URL="$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/${REPO}/releases/latest")" \
    || die "Failed to resolve latest release for ${REPO}"
  VERSION="${EFFECTIVE_URL##*/}"
  if [[ "$EFFECTIVE_URL" != *"/releases/tag/"* ]] || [[ -z "$VERSION" ]]; then
    die "No published release found for ${REPO}"
  fi
fi

if [[ "$VERSION" != v* ]]; then
  VERSION="v${VERSION}"
fi

if command -v pgrep >/dev/null 2>&1 && pgrep -x sone >/dev/null 2>&1; then
  die "Sone is currently running. Please close it and re-run this script."
fi

ASSET="sone-${VERSION}${ASSET_SUFFIX}"
BASE_URL="https://github.com/${REPO}/releases/download/${VERSION}"

TMP_DIR="$(mktemp -d)"
cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

ARCHIVE_PATH="${TMP_DIR}/${ASSET}"

echo "Downloading Sone ${VERSION} (${ASSET})..."
curl -fsSL --retry 3 -o "$ARCHIVE_PATH" "${BASE_URL}/${ASSET}" \
  || die "Failed to download ${BASE_URL}/${ASSET}"

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    die "Neither sha256sum nor shasum is available to verify checksums"
  fi
}

if [[ "$SKIP_CHECKSUM" -eq 0 ]]; then
  SUMS_PATH="${TMP_DIR}/SHA256SUMS"
  if ! curl -fsSL --retry 3 -o "$SUMS_PATH" "${BASE_URL}/SHA256SUMS"; then
    die "Failed to download SHA256SUMS for ${VERSION}. For releases prior to checksum support, re-run with --skip-checksum."
  fi
  EXPECTED_SHA="$(awk -v file="$ASSET" '$2 == file {print $1; exit}' "$SUMS_PATH")"
  [[ -n "$EXPECTED_SHA" ]] || die "Checksum entry for ${ASSET} not found in SHA256SUMS"
  ACTUAL_SHA="$(sha256_file "$ARCHIVE_PATH")"
  if [[ "$EXPECTED_SHA" != "$ACTUAL_SHA" ]]; then
    die "Checksum mismatch for ${ASSET}: expected ${EXPECTED_SHA}, got ${ACTUAL_SHA}"
  fi
  echo "Verified SHA-256 checksum."
fi

swap_dir() {
  local new_dir="$1"
  local target_dir="$2"
  local backup_dir="${target_dir}.bak.$$"

  rm -rf "$backup_dir"
  if [[ -e "$target_dir" ]]; then
    mv "$target_dir" "$backup_dir"
  fi
  if ! mv "$new_dir" "$target_dir"; then
    if [[ -e "$backup_dir" ]]; then
      mv "$backup_dir" "$target_dir" || true
    fi
    die "Failed to move installed files into ${target_dir}"
  fi
  rm -rf "$backup_dir"
}

if [[ "$OS" == "Linux" ]]; then
  DATA_HOME="${XDG_DATA_HOME:-${HOME}/.local/share}"
  # Keep the binary bundle separate from Sone's data dir ($DATA_HOME/sone).
  APP_DIR="${INSTALL_DIR:-${DATA_HOME}/sone-app}"
  BIN_DIR="${HOME}/.local/bin"
  APPS_DIR="${DATA_HOME}/applications"
  ICONS_DIR="${DATA_HOME}/icons/hicolor"

  mkdir -p "$(dirname "$APP_DIR")" "$BIN_DIR" "$APPS_DIR" \
    "${ICONS_DIR}/128x128/apps" "${ICONS_DIR}/scalable/apps"

  STAGE_DIR="$(mktemp -d "${APP_DIR}.staging.XXXXXX")"
  trap 'rm -rf "$TMP_DIR" "$STAGE_DIR"' EXIT

  tar -xzf "$ARCHIVE_PATH" -C "$STAGE_DIR"
  [[ -x "${STAGE_DIR}/sone" ]] || die "Archive did not contain executable sone binary"

  swap_dir "$STAGE_DIR" "$APP_DIR"
  ln -sfn "${APP_DIR}/sone" "${BIN_DIR}/sone"

  RAW_BASE="https://raw.githubusercontent.com/${REPO}/${VERSION}"
  curl -fsSL -o "${ICONS_DIR}/128x128/apps/dev.sone.sone.png" \
    "${RAW_BASE}/linux/packaging/icons/hicolor/128x128/apps/dev.sone.sone.png" || true
  curl -fsSL -o "${ICONS_DIR}/scalable/apps/dev.sone.sone.svg" \
    "${RAW_BASE}/linux/packaging/icons/hicolor/scalable/apps/dev.sone.sone.svg" || true

  cat > "${APPS_DIR}/dev.sone.sone.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=Sone
Comment=Local-first music player with Telegram as a source
Exec=${BIN_DIR}/sone
Icon=dev.sone.sone
Terminal=false
Categories=AudioVideo;Audio;Player;
Keywords=music;player;telegram;
StartupNotify=true
StartupWMClass=dev.sone.sone
EOF

  if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database "$APPS_DIR" >/dev/null 2>&1 || true
  fi
  if command -v gtk-update-icon-cache >/dev/null 2>&1; then
    gtk-update-icon-cache -f -t "$ICONS_DIR" >/dev/null 2>&1 || true
  fi

  echo "Installed Sone ${VERSION} to ${APP_DIR}"
  echo "Launcher: ${BIN_DIR}/sone"
  case ":${PATH}:" in
    *":${BIN_DIR}:"*) ;;
    *) echo "Note: add ${BIN_DIR} to your PATH to launch 'sone' from any shell." ;;
  esac
else
  if [[ -n "$INSTALL_DIR" ]]; then
    APPS_TARGET="$INSTALL_DIR"
  elif [[ -w "/Applications" ]]; then
    APPS_TARGET="/Applications"
  else
    APPS_TARGET="${HOME}/Applications"
  fi
  mkdir -p "$APPS_TARGET"

  STAGE_DIR="$(mktemp -d "${APPS_TARGET}/.sone-staging.XXXXXX")"
  trap 'rm -rf "$TMP_DIR" "$STAGE_DIR"' EXIT

  ditto -x -k "$ARCHIVE_PATH" "$STAGE_DIR"
  [[ -d "${STAGE_DIR}/sone.app" ]] || die "Archive did not contain sone.app"

  TARGET_APP="${APPS_TARGET}/sone.app"
  swap_dir "${STAGE_DIR}/sone.app" "$TARGET_APP"
  rm -rf "$STAGE_DIR"

  echo "Installed Sone ${VERSION} to ${TARGET_APP}"
  echo "Note: macOS builds are not notarized; if blocked on first launch, allow Sone in System Settings -> Privacy & Security."
fi
