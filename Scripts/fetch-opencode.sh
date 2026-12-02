#!/usr/bin/env bash
# Fetch the pinned opencode binary (and a ripgrep for bundling) into the git-ignored Vendor/ directory.
#
#   Scripts/fetch-opencode.sh           download the official release archive, verify SHA-256, extract
#   Scripts/fetch-opencode.sh --local   skip the download; copy the locally installed opencode if it matches the pin
#
# The version is pinned in Scripts/opencode-version (the single source of truth, docs/features/opencode-upgrades.md)
# and checksums live in Scripts/opencode-checksums. BELLOCODE_OPENCODE_VERSION fetches another recorded version
# without changing the pin (the regression gate, `make opencode-verify`).
# If the download fails, the script falls back to the local `opencode` when, and only when, its version equals the
# pin and its binary SHA-256 matches the recorded one. Verified archives are cached in
# ~/Library/Caches/BelloCode/downloads so parallel checkouts download once. Each run downloads into a file of its own
# there and renames it to the shared name only once verified, so concurrent cold checkouts never share a partial
# download. Temporary files carry the run's process ID in their name; a run removes those an earlier run left when it
# was killed (only names this script makes, only when that process is gone). Safe to run repeatedly.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${BELLOCODE_OPENCODE_VERSION:-$(tr -d '[:space:]' < "$ROOT/Scripts/opencode-version")}"
DEST="$ROOT/Vendor/opencode/$VERSION"
BIN="$DEST/opencode"
RG_DEST="$ROOT/Vendor/ripgrep/rg"
CACHE="${BELLOCODE_DOWNLOAD_CACHE:-$HOME/Library/Caches/BelloCode/downloads}"

mode="download"
case "${1:-}" in
  "") ;;
  --local) mode="local" ;;
  *) echo "usage: $0 [--local]" >&2; exit 2 ;;
esac

TMP="${TMPDIR:-/tmp}"
TMP="${TMP%/}"

say() { echo "fetch-opencode: $*"; }
warn() { echo "fetch-opencode: warning: $*" >&2; }
die() { echo "fetch-opencode: error: $*" >&2; exit 1; }
sha256() { shasum -a 256 "$1" | awk '{print $1}'; }

# Removes what an earlier run left behind when it was killed: the entries of directory $1 whose whole name matches the
# extended regular expression $2, whose first group is the process ID of the run that made it, when that process no
# longer exists. $3 is "file" or "dir": the kind removed (never a symbolic link). Nothing else is touched.
remove_stale() { # directory pattern kind
  local dir="$1" pattern="$2" kind="$3" path name pid
  [[ -d "$dir" ]] || return 0
  for path in "$dir"/* "$dir"/.*; do
    name="${path##*/}"
    [[ "$name" =~ $pattern ]] || continue
    pid="${BASH_REMATCH[1]}"
    [[ "$pid" != "$$" ]] || continue
    ps -p "$pid" > /dev/null 2>&1 && continue
    [[ -L "$path" ]] && continue
    if [[ "$kind" == "dir" && -d "$path" ]]; then
      rm -rf "$path"
    elif [[ "$kind" == "file" && -f "$path" ]]; then
      rm -f "$path"
    fi
  done
}
remove_stale "$CACHE" '^\.opencode-[0-9A-Za-z._-]+\.([0-9]+)\.[0-9A-Za-z]{6}$' file
remove_stale "$CACHE" '^\.ripgrep-[0-9A-Za-z._-]+\.([0-9]+)\.[0-9A-Za-z]{6}$' file
remove_stale "$TMP" '^bellocode-fetch\.([0-9]+)\.[0-9A-Za-z]{6}$' dir
remove_stale "$DEST" '^opencode\.partial\.([0-9]+)$' file

WORK="$(mktemp -d "$TMP/bellocode-fetch.$$.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

case "$(uname -m)" in
  arm64) PLATFORM="darwin-arm64" ;;
  x86_64) PLATFORM="darwin-x64-baseline" ;;
  *) die "unsupported architecture $(uname -m)" ;;
esac

read -r ARCHIVE_SHA BINARY_SHA < <(
  awk -v v="$VERSION" -v p="$PLATFORM" '!/^#/ && $1 == v && $2 == p { print $3, $4 }' "$ROOT/Scripts/opencode-checksums"
) || true
[[ -n "${ARCHIVE_SHA:-}" ]] || die "no checksum for opencode $VERSION $PLATFORM in Scripts/opencode-checksums"
# An executable digest is required: without one a cached or local binary cannot be verified (D2).
[[ -n "${BINARY_SHA:-}" && "${BINARY_SHA:-}" != "-" ]] || die "no binary SHA-256 for opencode $VERSION $PLATFORM in Scripts/opencode-checksums"

binary_ok() {
  [[ -x "$1" ]] || return 1
  [[ "$(sha256 "$1")" == "$BINARY_SHA" ]]
}

install_binary() { # source
  mkdir -p "$DEST"
  cp -f "$1" "$BIN.partial.$$"
  chmod 755 "$BIN.partial.$$"
  mv -f "$BIN.partial.$$" "$BIN"
}

fetch_release() {
  local url="https://opencode.ai/files/bin/$VERSION/opencode-$PLATFORM.zip"
  local archive="$CACHE/opencode-$VERSION-$PLATFORM.zip"
  mkdir -p "$CACHE"
  if [[ -f "$archive" && "$(sha256 "$archive")" == "$ARCHIVE_SHA" ]]; then
    say "using cached archive $archive"
  else
    say "downloading $url"
    # A download file of this run's own in the cache folder (other checkouts may be fetching at the same time):
    # verified, then renamed into place in one step, so the shared name only ever holds a complete, verified archive.
    local partial got
    partial="$(mktemp "$CACHE/.opencode-$VERSION-$PLATFORM.$$.XXXXXX")" || return 1
    curl -fL --retry 3 --connect-timeout 20 --progress-bar -o "$partial" "$url" || { rm -f "$partial"; return 1; }
    got="$(sha256 "$partial")"
    if [[ "$got" != "$ARCHIVE_SHA" ]]; then
      rm -f "$partial"
      warn "archive SHA-256 mismatch: expected $ARCHIVE_SHA, got $got"
      return 1
    fi
    mv -f "$partial" "$archive"
  fi
  local extract="$WORK/extract"
  rm -rf "$extract" && mkdir -p "$extract"
  ditto -x -k "$archive" "$extract" || return 1
  [[ -f "$extract/opencode" ]] || { warn "archive has no top-level opencode binary"; return 1; }
  chmod 755 "$extract/opencode"
  binary_ok "$extract/opencode" || { warn "extracted binary SHA-256 does not match the recorded one"; return 1; }
  install_binary "$extract/opencode"
  say "installed opencode $VERSION from the release archive (archive SHA-256 verified)"
}

copy_local() {
  local local_bin reported
  local_bin="$(command -v opencode || true)"
  [[ -n "$local_bin" ]] || { warn "no local opencode on PATH"; return 1; }
  reported="$("$local_bin" --version 2>/dev/null | head -n 1 | sed -E 's/^opencode[[:space:]]+//; s/^v//')"
  if [[ "$reported" != "$VERSION" ]]; then
    warn "local opencode reports '$reported', pin is $VERSION; not using it"
    return 1
  fi
  local resolved
  resolved="$(realpath "$local_bin")"
  binary_ok "$resolved" || { warn "local opencode SHA-256 $(sha256 "$resolved") does not match the recorded one"; return 1; }
  install_binary "$resolved"
  say "installed opencode $VERSION copied from $resolved (SHA-256 $(sha256 "$BIN"))"
}

# opencode
if binary_ok "$BIN"; then
  say "opencode $VERSION already present at ${BIN#"$ROOT"/}"
else
  if [[ "$mode" == "download" ]]; then
    fetch_release || { warn "release download failed; trying the local opencode"; copy_local; } \
      || die "could not obtain opencode $VERSION"
  else
    copy_local || die "could not obtain opencode $VERSION from the local install"
  fi
fi

# ripgrep: opencode looks for rg on PATH and would otherwise download one at runtime. A pinned, checksummed release
# that links only system libraries (Scripts/ripgrep-checksums); a local rg is used only when the download fails, with
# a warning when it is not portable.
RG_VERSION="15.1.0"
case "$(uname -m)" in
  arm64) RG_TARGET="aarch64-apple-darwin" ;;
  *) RG_TARGET="x86_64-apple-darwin" ;;
esac
read -r RG_SHA RG_BINARY_SHA < <(
  awk -v v="$RG_VERSION" -v t="$RG_TARGET" '!/^#/ && $1 == v && $2 == t { print $3, $4 }' "$ROOT/Scripts/ripgrep-checksums"
) || true
[[ -n "${RG_SHA:-}" && -n "${RG_BINARY_SHA:-}" ]] || die "no checksums for ripgrep $RG_VERSION $RG_TARGET in Scripts/ripgrep-checksums"
RG_LICENCES="$(dirname "$RG_DEST")/licences"
RG_STAMP="$(dirname "$RG_DEST")/.version"
fetch_ripgrep() {
  local name="ripgrep-$RG_VERSION-$RG_TARGET"
  local archive="$CACHE/$name.tar.gz"
  mkdir -p "$CACHE"
  if [[ ! -f "$archive" || "$(sha256 "$archive")" != "$RG_SHA" ]]; then
    # Same as the opencode archive: a private download file, verified before it takes the shared name.
    local partial got
    partial="$(mktemp "$CACHE/.$name.$$.XXXXXX")" || return 1
    curl -fsSL --retry 2 -o "$partial" "https://github.com/BurntSushi/ripgrep/releases/download/$RG_VERSION/$name.tar.gz" \
      || { rm -f "$partial"; return 1; }
    got="$(sha256 "$partial")"
    if [[ "$got" != "$RG_SHA" ]]; then
      warn "ripgrep archive SHA-256 mismatch: expected $RG_SHA, got $got"
      rm -f "$partial"
      return 1
    fi
    mv -f "$partial" "$archive"
  fi
  local work="$WORK/ripgrep"
  rm -rf "$work" && mkdir -p "$work"
  tar -xzf "$archive" -C "$work" "$name/rg" "$name/COPYING" "$name/LICENSE-MIT" "$name/UNLICENSE" || { rm -rf "$work"; return 1; }
  [[ "$(sha256 "$work/$name/rg")" == "$RG_BINARY_SHA" ]] || { warn "rg in the archive does not match the pinned binary SHA-256"; rm -rf "$work"; return 1; }
  mkdir -p "$(dirname "$RG_DEST")" "$RG_LICENCES"
  cp -f "$work/$name/rg" "$RG_DEST"
  chmod 755 "$RG_DEST"
  cp -f "$work/$name/COPYING" "$work/$name/LICENSE-MIT" "$work/$name/UNLICENSE" "$RG_LICENCES/"
  rm -rf "$work"
  echo "$RG_VERSION $RG_TARGET $RG_SHA $RG_BINARY_SHA" > "$RG_STAMP"
  say "installed ripgrep $RG_VERSION ($RG_TARGET, archive SHA-256 verified)"
}
if [[ -x "$RG_DEST" && -f "$RG_STAMP" && "$(cat "$RG_STAMP")" == "$RG_VERSION $RG_TARGET $RG_SHA $RG_BINARY_SHA" \
      && "$(sha256 "$RG_DEST")" == "$RG_BINARY_SHA" && -f "$RG_LICENCES/COPYING" ]]; then
  say "ripgrep $RG_VERSION already present at ${RG_DEST#"$ROOT"/}"
elif ! fetch_ripgrep; then
  rg_source="$(command -v rg || true)"
  if [[ -z "$rg_source" ]]; then
    warn "ripgrep download failed and no local rg found; the bundle will ship without ripgrep"
  else
    mkdir -p "$(dirname "$RG_DEST")"
    cp -f "$(realpath "$rg_source")" "$RG_DEST"
    chmod 755 "$RG_DEST"
    rm -f "$RG_STAMP"
    warn "ripgrep download failed; copied the local rg from $rg_source (development only: Scripts/make-app.sh refuses to bundle an rg whose SHA-256 is not pinned)"
  fi
fi
if [[ -x "$RG_DEST" ]]; then
  # A Homebrew rg links Homebrew's libpcre2, so the bundled copy only runs where that library exists.
  nonsystem="$(otool -L "$RG_DEST" | tail -n +2 | awk '{print $1}' | grep -vE '^(/usr/lib/|/System/)' || true)"
  if [[ -n "$nonsystem" ]]; then
    warn "bundled rg links non-system libraries and is not portable to other Macs: $(echo "$nonsystem" | tr '\n' ' ')"
  fi
fi

say "done"
