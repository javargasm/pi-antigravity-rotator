#!/usr/bin/env bash
# On-demand installer, updater & extractor for Antigravity `language_server` and
# `agy` CLI on Linux (tar.gz) and macOS (dmg).
#
# Modes:
#   (default)       Install only missing binaries (idempotent).
#   --check-only    Exit 0 if required binaries exist, 1 if missing.
#   --check-update  Compare installed versions against latest published releases
#                   without downloading. Exits 0 if up to date, 10 if updates
#                   are available, 1 on error.
#   --update        Update binaries only when a newer release is published.
#                   Downloads atomically, verifies checksum / executable stamp,
#                   and writes ~/.local/share/antigravity/version.json.
#   --force         Force reinstall even when installed version matches latest.
#   --ls-only       Target language_server only.
#   --agy-only      Target agy CLI only.
#   --quiet         Suppress progress logs.

set -euo pipefail

ANTIGRAVITY_DOWNLOAD_PAGE="https://antigravity.google/download"
AGY_CLI_MANIFEST_BASE="https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests"
AGY_CLI_INSTALL_URL="https://antigravity.google/cli/install.sh"
FALLBACK_HUB_BASE="https://storage.googleapis.com/antigravity-public/antigravity-hub/2.43.1-4643048328658944"
LS_INSTALL_ROOT="$HOME/.local/share/antigravity"
LS_VERSION_FILE="$LS_INSTALL_ROOT/version.json"

CHECK_ONLY=0
CHECK_UPDATE=0
UPDATE_MODE=0
INSTALL_LS=1
INSTALL_AGY=1
FORCE=0
QUIET=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --check-only) CHECK_ONLY=1 ;;
    --check-update) CHECK_UPDATE=1 ;;
    --update) UPDATE_MODE=1 ;;
    --ls-only) INSTALL_LS=1; INSTALL_AGY=0 ;;
    --agy-only) INSTALL_LS=0; INSTALL_AGY=1 ;;
    --force) FORCE=1 ;;
    --quiet) QUIET=1 ;;
    -h|--help)
      echo "Usage: $0 [--check-only | --check-update | --update] [--ls-only | --agy-only] [--force] [--quiet]"
      exit 0
      ;;
    *)
      echo "[agy-install] Unknown argument: $1" >&2
      exit 2
      ;;
  esac
  shift
done

log() {
  if [ "$QUIET" -eq 0 ]; then
    echo "[agy-install] $*"
  fi
}

err() {
  echo "[agy-install] ERROR: $*" >&2
}

find_ls_bin() {
  local override="${TUXEVIL_ROTATOR_AGY_LS_BIN:-${PI_ROTATOR_AGY_LS_BIN:-${ANTIGRAVITY_AGY_LS_BIN:-}}}"
  if [ -n "$override" ] && [ -x "$override" ]; then
    printf '%s\n' "$override"
    return 0
  fi

  local os
  os="$(uname -s)"
  local candidates=()
  if [ "$os" = "Darwin" ]; then
    candidates=(
      "/Applications/Antigravity.app/Contents/Resources/bin/language_server"
      "$HOME/Applications/Antigravity.app/Contents/Resources/bin/language_server"
      "$LS_INSTALL_ROOT/resources/bin/language_server"
      "$LS_INSTALL_ROOT/bin/language_server"
    )
  else
    candidates=(
      "/usr/share/antigravity/resources/bin/language_server"
      "/opt/Antigravity/resources/bin/language_server"
      "$LS_INSTALL_ROOT/resources/bin/language_server"
      "$LS_INSTALL_ROOT/bin/language_server"
    )
  fi

  local c
  for c in "${candidates[@]}"; do
    if [ -x "$c" ]; then
      printf '%s\n' "$c"
      return 0
    fi
  done
  return 1
}

find_agy_bin() {
  local override="${TUXEVIL_ROTATOR_AGY_CLI_BIN:-${PI_ROTATOR_AGY_CLI_BIN:-${ANTIGRAVITY_AGY_CLI_BIN:-}}}"
  if [ -n "$override" ] && [ -x "$override" ]; then
    printf '%s\n' "$override"
    return 0
  fi

  local c
  for c in "$HOME/.local/bin/agy" "/opt/homebrew/bin/agy" "/usr/local/bin/agy" "/usr/bin/agy"; do
    if [ -x "$c" ]; then
      printf '%s\n' "$c"
      return 0
    fi
  done

  local cmd
  for cmd in agy antigravity; do
    if command -v "$cmd" >/dev/null 2>&1; then
      command -v "$cmd"
      return 0
    fi
  done
  return 1
}

download_file() {
  local url="$1"
  local out="$2"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --retry 2 --connect-timeout 15 "$url" -o "$out"
  elif command -v wget >/dev/null 2>&1; then
    wget -qO "$out" "$url"
  else
    err "Neither curl nor wget is installed."
    return 1
  fi
}

fetch_text() {
  local url="$1"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --retry 2 --connect-timeout 15 "$url"
  elif command -v wget >/dev/null 2>&1; then
    wget -qO- "$url"
  else
    return 1
  fi
}

parse_json_key() {
  local payload="$1"
  local key="$2"
  if command -v jq >/dev/null 2>&1; then
    printf '%s\n' "$payload" | jq -r --arg k "$key" '.[$k] // empty'
    return 0
  fi
  printf '%s\n' "$payload" | sed -n 's/.*"'"$key"'"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1
}

detect_platform_keys() {
  local os arch
  os="$(uname -s)"
  arch="$(uname -m)"

  case "$os" in
    Linux)
      CLI_OS="linux"
      HUB_EXT="tar.gz"
      case "$arch" in
        x86_64|amd64) CLI_ARCH="amd64"; HUB_OS_TAG="linux-x64" ;;
        aarch64|arm64) CLI_ARCH="arm64"; HUB_OS_TAG="linux-arm" ;;
        *) err "Unsupported Linux architecture: $arch"; return 1 ;;
      esac
      ;;
    Darwin)
      CLI_OS="darwin"
      HUB_EXT="dmg"
      case "$arch" in
        arm64|aarch64) CLI_ARCH="arm64"; HUB_OS_TAG="darwin-arm" ;;
        x86_64|amd64) CLI_ARCH="amd64"; HUB_OS_TAG="darwin-x64" ;;
        *) err "Unsupported macOS architecture: $arch"; return 1 ;;
      esac
      ;;
    *)
      err "Unsupported OS for bash installer: $os"
      return 1
      ;;
  esac
}

resolve_hub_url() {
  local os_tag="$1"
  local ext="$2"
  local pattern="https://[^\"' <>]+antigravity-hub/[^\"' <>]+/${os_tag}/Antigravity\.${ext}"
  local discovered=""
  discovered="$(fetch_text "$ANTIGRAVITY_DOWNLOAD_PAGE" 2>/dev/null | grep -Eo "$pattern" | head -n 1 || true)"
  if [ -n "$discovered" ]; then
    printf '%s\n' "$discovered"
    return 0
  fi
  printf '%s/%s/Antigravity.%s\n' "$FALLBACK_HUB_BASE" "$os_tag" "$ext"
}

extract_hub_build_from_url() {
  local url="$1"
  printf '%s\n' "$url" | sed -nE 's#.*/antigravity-hub/([^/]+)/.*#\1#p' | head -n 1
}

extract_hub_version_from_build() {
  local build="$1"
  printf '%s\n' "$build" | sed -nE 's/^([0-9]+\.[0-9]+\.[0-9]+).*/\1/p' | head -n 1
}

extract_stamp_cl() {
  local bin="$1"
  "$bin" --stamp 2>/dev/null | sed -nE 's/^Built at CL:[[:space:]]*([0-9]+).*/\1/p' | head -n 1 || true
}

read_installed_ls_meta() {
  local key="$1"
  if [ ! -f "$LS_VERSION_FILE" ]; then
    return 0
  fi
  parse_json_key "$(cat "$LS_VERSION_FILE")" "$key" 2>/dev/null || true
}

read_installed_agy_version() {
  local bin="$1"
  if [ -z "$bin" ] || [ ! -x "$bin" ]; then
    return 0
  fi
  "$bin" --version 2>/dev/null | head -n 1 | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1 || true
}

write_ls_version_file() {
  local version="$1"
  local hub_build="$2"
  local build_cl="$3"
  local url="$4"
  local updated_at
  updated_at="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  mkdir -p "$LS_INSTALL_ROOT"
  local tmp_file="${LS_VERSION_FILE}.$$.tmp"
  cat > "$tmp_file" <<EOF
{
  "version": "${version}",
  "hubBuild": "${hub_build}",
  "buildCl": "${build_cl}",
  "url": "${url}",
  "updatedAt": "${updated_at}"
}
EOF
  chmod 644 "$tmp_file" || true
  mv -f "$tmp_file" "$LS_VERSION_FILE"
}

verify_sha256() {
  local file_path="$1"
  local expected="${2:-}"
  if [ -z "$expected" ]; then
    return 0
  fi
  local actual=""
  if command -v sha256sum >/dev/null 2>&1; then
    actual="$(sha256sum "$file_path" | awk '{print tolower($1)}')"
  elif command -v shasum >/dev/null 2>&1; then
    actual="$(shasum -a 256 "$file_path" | awk '{print tolower($1)}')"
  else
    err "SHA-256 verification requested but neither sha256sum nor shasum is installed."
    return 1
  fi
  local expected_lower
  expected_lower="$(printf '%s' "$expected" | tr '[:upper:]' '[:lower:]')"
  if [ "$actual" != "$expected_lower" ]; then
    err "SHA-256 mismatch for $file_path (expected $expected_lower, got $actual)."
    return 1
  fi
}

verify_sha512() {
  local file_path="$1"
  local expected="$2"
  local actual=""
  if command -v sha512sum >/dev/null 2>&1; then
    actual="$(sha512sum "$file_path" | awk '{print tolower($1)}')"
  elif command -v shasum >/dev/null 2>&1; then
    actual="$(shasum -a 512 "$file_path" | awk '{print tolower($1)}')"
  else
    err "SHA-512 verification required for agy CLI, but neither sha512sum nor shasum is installed."
    return 1
  fi
  local expected_lower
  expected_lower="$(printf '%s' "$expected" | tr '[:upper:]' '[:lower:]')"
  if [ "$actual" != "$expected_lower" ]; then
    err "SHA-512 mismatch for $file_path (expected $expected_lower, got $actual)."
    return 1
  fi
}

_CLI_WORK_DIR=""
_LS_WORK_DIR=""
_LS_DMG_MOUNT=""

cleanup_temp_artifacts() {
  if [ -n "${_LS_DMG_MOUNT:-}" ] && [ -d "${_LS_DMG_MOUNT}" ]; then
    hdiutil detach "${_LS_DMG_MOUNT}" -quiet >/dev/null 2>&1 || hdiutil detach -force "${_LS_DMG_MOUNT}" -quiet >/dev/null 2>&1 || true
  fi
  _LS_DMG_MOUNT=""
  if [ -n "${_LS_WORK_DIR:-}" ]; then
    rm -rf "${_LS_WORK_DIR}"
    _LS_WORK_DIR=""
  fi
  if [ -n "${_CLI_WORK_DIR:-}" ]; then
    rm -rf "${_CLI_WORK_DIR}"
    _CLI_WORK_DIR=""
  fi
}
trap cleanup_temp_artifacts EXIT

install_agy_cli() {
  detect_platform_keys
  local target_dir="$HOME/.local/bin"
  local target_bin="$target_dir/agy"
  mkdir -p "$target_dir"

  local manifest_url="${AGY_CLI_MANIFEST_BASE}/${CLI_OS}_${CLI_ARCH}.json"
  local manifest_json=""
  manifest_json="$(fetch_text "$manifest_url" 2>/dev/null || true)"

  if [ -n "$manifest_json" ]; then
    local remote_version remote_url remote_sha512
    remote_version="$(parse_json_key "$manifest_json" "version")"
    remote_url="$(parse_json_key "$manifest_json" "url")"
    remote_sha512="$(parse_json_key "$manifest_json" "sha512")"
    if [ -z "$remote_url" ] || [ -z "$remote_sha512" ]; then
      err "Invalid agy CLI manifest from $manifest_url"
      return 1
    fi

    log "Downloading agy CLI ${remote_version:-unknown} (${CLI_OS}_${CLI_ARCH}) from $remote_url..."
    _CLI_WORK_DIR="$(mktemp -d)"
    local payload="${_CLI_WORK_DIR}/agy.tar.gz"
    local extracted="${_CLI_WORK_DIR}/antigravity"
    download_file "$remote_url" "$payload"
    verify_sha512 "$payload" "$remote_sha512"

    case "$remote_url" in
      *.tar.gz*)
        tar -xzf "$payload" -C "$_CLI_WORK_DIR" antigravity
        ;;
      *)
        cp "$payload" "$extracted"
        ;;
    esac

    chmod 755 "$extracted"
    if [ "$CLI_OS" = "darwin" ]; then
      xattr -d com.apple.quarantine "$extracted" 2>/dev/null || true
    fi
    if ! "$extracted" --version >/dev/null 2>&1; then
      err "Downloaded agy CLI binary failed --version smoke check."
      return 1
    fi

    cp "$extracted" "${target_bin}.tmp"
    chmod 755 "${target_bin}.tmp"
    mv -f "${target_bin}.tmp" "$target_bin"
    cleanup_temp_artifacts
    log "Installed agy CLI ${remote_version:-unknown} at $target_bin"
    return 0
  fi

  # Fallback to official bootstrapper only when no binary is installed yet
  # (official install.sh exits 0 without upgrading if target_bin exists).
  if [ -f "$target_bin" ]; then
    err "Failed to query agy CLI manifest at $manifest_url and cannot fall back to install.sh for in-place upgrade."
    return 1
  fi
  log "Manifest unavailable; falling back to official installer $AGY_CLI_INSTALL_URL..."
  _CLI_WORK_DIR="$(mktemp -d)"
  local installer_script="${_CLI_WORK_DIR}/install-agy-cli.sh"
  download_file "$AGY_CLI_INSTALL_URL" "$installer_script"
  if [ ! -s "$installer_script" ]; then
    err "Downloaded agy CLI installer script is empty."
    return 1
  fi
  local expected_sha="${TUXEVIL_ROTATOR_AGY_CLI_SHA256:-${PI_ROTATOR_AGY_CLI_SHA256:-${AGY_CLI_SHA256:-}}}"
  verify_sha256 "$installer_script" "$expected_sha"
  bash "$installer_script" -d "$target_dir"
  cleanup_temp_artifacts
  if [ -x "$target_bin" ]; then
    chmod 755 "$target_bin" || true
  fi
}

install_language_server() {
  detect_platform_keys
  local os target_dir target_bin
  os="$(uname -s)"
  target_dir="$LS_INSTALL_ROOT/resources/bin"
  target_bin="$target_dir/language_server"
  mkdir -p "$target_dir"

  local url hub_build version archive_path
  url="$(resolve_hub_url "$HUB_OS_TAG" "$HUB_EXT")"
  hub_build="$(extract_hub_build_from_url "$url")"
  version="$(extract_hub_version_from_build "$hub_build")"
  _LS_WORK_DIR="$(mktemp -d)"
  _LS_DMG_MOUNT=""
  archive_path="${_LS_WORK_DIR}/Antigravity.$HUB_EXT"

  log "Downloading Antigravity ($HUB_OS_TAG, ${hub_build:-unknown}) from $url..."
  download_file "$url" "$archive_path"
  local expected_sha="${TUXEVIL_ROTATOR_AGY_LS_SHA256:-${PI_ROTATOR_AGY_LS_SHA256:-${AGY_LS_SHA256:-}}}"
  verify_sha256 "$archive_path" "$expected_sha"

  if [ "$os" = "Linux" ]; then
    local member
    member="$(tar -tzf "$archive_path" | grep -E 'resources/bin/language_server$' | head -n 1 || true)"
    if [ -z "$member" ]; then
      err "Could not locate resources/bin/language_server inside $archive_path"
      return 1
    fi
    log "Extracting $member..."
    local extract_dir="${_LS_WORK_DIR}/extract"
    mkdir -p "$extract_dir"
    tar -xzf "$archive_path" -C "$extract_dir" "$member"
    cp "$extract_dir/$member" "$target_bin.tmp"
    chmod 755 "$target_bin.tmp"
  else
    _LS_DMG_MOUNT="${_LS_WORK_DIR}/mnt"
    mkdir -p "${_LS_DMG_MOUNT}"
    log "Mounting $archive_path..."
    hdiutil attach "$archive_path" -nobrowse -readonly -mountpoint "${_LS_DMG_MOUNT}" >/dev/null
    local src_bin
    src_bin="$(find "${_LS_DMG_MOUNT}" -maxdepth 6 -type f -path '*/Contents/Resources/bin/language_server' | head -n 1 || true)"
    if [ -z "$src_bin" ] || [ ! -f "$src_bin" ]; then
      err "Could not locate Contents/Resources/bin/language_server inside mounted DMG"
      return 1
    fi
    cp "$src_bin" "$target_bin.tmp"
    chmod 755 "$target_bin.tmp"
    hdiutil detach "${_LS_DMG_MOUNT}" -quiet >/dev/null 2>&1 || hdiutil detach -force "${_LS_DMG_MOUNT}" -quiet >/dev/null 2>&1 || true
    _LS_DMG_MOUNT=""
  fi

  local build_cl=""
  build_cl="$(extract_stamp_cl "$target_bin.tmp")"
  if [ -z "$build_cl" ]; then
    rm -f "$target_bin.tmp"
    err "Downloaded language_server binary failed --stamp smoke check."
    return 1
  fi

  mv -f "$target_bin.tmp" "$target_bin"
  if [ -n "$version" ]; then
    write_ls_version_file "$version" "$hub_build" "$build_cl" "$url"
  fi
  cleanup_temp_artifacts
  log "Installed language_server ${version:-unknown} (CL ${build_cl}) at $target_bin"
}

LS_PATH="$(find_ls_bin || true)"
AGY_PATH="$(find_agy_bin || true)"

if [ "$CHECK_ONLY" -eq 1 ]; then
  echo "LS_BIN=${LS_PATH}"
  echo "AGY_BIN=${AGY_PATH}"
  if [ "$INSTALL_LS" -eq 1 ] && [ -z "$LS_PATH" ]; then exit 1; fi
  if [ "$INSTALL_AGY" -eq 1 ] && [ -z "$AGY_PATH" ]; then exit 1; fi
  exit 0
fi

UPDATED_LS=0
UPDATED_AGY=0
NEED_LS_UPDATE=0
NEED_AGY_UPDATE=0

if [ "$CHECK_UPDATE" -eq 1 ] || [ "$UPDATE_MODE" -eq 1 ]; then
  detect_platform_keys
  if [ "$INSTALL_AGY" -eq 1 ]; then
    local_agy_ver="$(read_installed_agy_version "$AGY_PATH")"
    manifest_json="$(fetch_text "${AGY_CLI_MANIFEST_BASE}/${CLI_OS}_${CLI_ARCH}.json" 2>/dev/null || true)"
    if [ -n "$manifest_json" ]; then
      remote_agy_ver="$(parse_json_key "$manifest_json" "version")"
      echo "AGY_CURRENT=${local_agy_ver:-missing}"
      echo "AGY_LATEST=${remote_agy_ver:-unknown}"
      if [ -z "$AGY_PATH" ] || [ -z "$local_agy_ver" ] || { [ -n "$remote_agy_ver" ] && [ "$local_agy_ver" != "$remote_agy_ver" ]; }; then
        NEED_AGY_UPDATE=1
      fi
    else
      echo "AGY_CURRENT=${local_agy_ver:-missing}"
      echo "AGY_LATEST=unavailable"
      if [ -z "$AGY_PATH" ]; then NEED_AGY_UPDATE=1; fi
    fi
  fi

  if [ "$INSTALL_LS" -eq 1 ]; then
    local_ls_build="$(read_installed_ls_meta "hubBuild")"
    local_ls_ver="$(read_installed_ls_meta "version")"
    local_ls_cl=""
    if [ -n "$LS_PATH" ]; then
      local_ls_cl="$(extract_stamp_cl "$LS_PATH")"
    fi
    remote_ls_url="$(resolve_hub_url "$HUB_OS_TAG" "$HUB_EXT")"
    remote_ls_build="$(extract_hub_build_from_url "$remote_ls_url")"
    remote_ls_ver="$(extract_hub_version_from_build "$remote_ls_build")"
    echo "LS_CURRENT=${local_ls_build:-${local_ls_ver:-missing}}"
    echo "LS_CURRENT_CL=${local_ls_cl:-unknown}"
    echo "LS_LATEST=${remote_ls_build:-unknown}"
    if [ -z "$LS_PATH" ] || [ -z "$local_ls_build" ] || { [ -n "$remote_ls_build" ] && [ "$local_ls_build" != "$remote_ls_build" ]; }; then
      NEED_LS_UPDATE=1
    fi
  fi

  if [ "$CHECK_UPDATE" -eq 1 ]; then
    if [ "$NEED_LS_UPDATE" -eq 1 ] || [ "$NEED_AGY_UPDATE" -eq 1 ]; then
      echo "UPDATE_AVAILABLE=1"
      exit 10
    fi
    echo "UPDATE_AVAILABLE=0"
    exit 0
  fi
fi

if [ "$INSTALL_AGY" -eq 1 ] && { [ "$FORCE" -eq 1 ] || [ -z "$AGY_PATH" ] || [ "$NEED_AGY_UPDATE" -eq 1 ]; }; then
  install_agy_cli
  AGY_PATH="$(find_agy_bin || true)"
  if [ -z "$AGY_PATH" ]; then
    err "agy CLI installation completed but executable could not be located."
    exit 1
  fi
  UPDATED_AGY=1
fi

if [ "$INSTALL_LS" -eq 1 ] && { [ "$FORCE" -eq 1 ] || [ -z "$LS_PATH" ] || [ "$NEED_LS_UPDATE" -eq 1 ]; }; then
  install_language_server
  LS_PATH="$(find_ls_bin || true)"
  if [ -z "$LS_PATH" ]; then
    err "language_server extraction completed but executable could not be located."
    exit 1
  fi
  UPDATED_LS=1
fi

echo "LS_BIN=${LS_PATH}"
echo "AGY_BIN=${AGY_PATH}"
echo "UPDATED_LS=${UPDATED_LS}"
echo "UPDATED_AGY=${UPDATED_AGY}"
