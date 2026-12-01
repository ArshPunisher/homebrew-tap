#!/usr/bin/env bash
# Bump Casks/ferrocast.rb and Casks/fuselane.rb to the latest stable GitHub release.
#
# Usage: scripts/bump-casks.sh [ferrocast] [fuselane]      (default: both)
#
# For each app it reads releases/latest, refuses drafts, prereleases and odd tags,
# checks the DMG's SHA-256 against the release's checksum file AND the API asset
# digest, and then rewrites only the `version` and `sha256` lines of the cask.
# It never downgrades. One app failing does not stop the other; the script exits
# non-zero at the end if any app failed.
#
# Environment (all optional; the defaults are for real use):
#   GITHUB_TOKEN          sent to the API only (never to downloads), to lift the
#                         60 requests/hour anonymous limit. Not required.
#   BUMP_REPO_DIR         tap checkout holding Casks/ (default: parent of scripts/)
#   BUMP_API_BASE         default https://api.github.com   (tests point it at a local server)
#   BUMP_DOWNLOAD_BASE    default https://github.com       (checksum file and DMG come from
#                         <base>/<owner>/<repo>/releases/download/<tag>/<asset>)
#   BUMP_PROTO            curl protocols allowed, default =https (tests use =http)
#   BUMP_RETRIES          curl retries per request, default 3
#   BUMP_RETRY_DELAY      seconds between retries, default 5 (0 = curl's own back-off)
#   BUMP_MAX_TIME         seconds per API / checksum request, default 60
#   BUMP_DMG_MAX_TIME     seconds for the DMG download, default 900
#
# Needs: bash 3.2+, curl, jq, awk, sed, grep, diff, and sha256sum or shasum.
# Download URLs are built from the base + the validated tag + a constructed asset
# name. browser_download_url from the API is never used.

set -euo pipefail

OWNER="ArshPunisher"

API_BASE=${BUMP_API_BASE:-https://api.github.com}
DL_BASE=${BUMP_DOWNLOAD_BASE:-https://github.com}
PROTO=${BUMP_PROTO:-=https}
RETRIES=${BUMP_RETRIES:-3}
RETRY_DELAY=${BUMP_RETRY_DELAY:-5}
MAX_TIME=${BUMP_MAX_TIME:-60}
DMG_MAX_TIME=${BUMP_DMG_MAX_TIME:-900}
TEXT_MAX_BYTES=5000000
DMG_MAX_BYTES=1073741824

APP=bump
TMP=""
CASK_TMP=""

# ---------- messages (untrusted text is passed through clean() first) ----------

# Replace anything outside a small safe set and cap the length, so release data can
# never inject newlines or workflow commands (::error::) into the log.
clean() {
  printf '%s' "$1" | LC_ALL=C tr -c 'A-Za-z0-9._/:@ +=-' '?' | cut -c1-80
}

log() { printf '%s: %s\n' "$APP" "$*"; }

warn() {
  printf '%s: WARNING: %s\n' "$APP" "$*" >&2
  if [ -n "${GITHUB_ACTIONS:-}" ]; then printf '::warning title=bump %s::%s\n' "$APP" "$*"; fi
}

die() {
  printf '%s: ERROR: %s\n' "$APP" "$*" >&2
  if [ -n "${GITHUB_ACTIONS:-}" ]; then printf '::error title=bump %s::%s\n' "$APP" "$*"; fi
  exit 1
}

# ---------- helpers ----------

RE_TAG='^v[0-9]+\.[0-9]+\.[0-9]+$'
RE_VER='^[0-9]+\.[0-9]+\.[0-9]+$'
RE_HEX='^[0-9a-fA-F]{64}$'
RE_NUM='^[0-9]+$'

# fetch URL OUT MAX_TIME MAX_BYTES API(1/0) FOLLOW_REDIRECTS(1/0)
fetch() {
  local url=$1 out=$2 max_time=$3 max_bytes=$4 api=$5 follow=$6
  local -a args
  args=(--silent --show-error --fail
    --connect-timeout 15 --max-time "$max_time"
    --retry "$RETRIES" --retry-delay "$RETRY_DELAY" --retry-all-errors
    --proto "$PROTO" --proto-redir "$PROTO" --max-redirs 5
    --max-filesize "$max_bytes" --user-agent "homebrew-tap-bump"
    --output "$out")
  if [ "$follow" = 1 ]; then args+=(--location); fi
  if [ "$api" = 1 ]; then
    args+=(--header "Accept: application/vnd.github+json" --header "X-GitHub-Api-Version: 2022-11-28")
    if [ -n "${GITHUB_TOKEN:-}" ] && [[ $GITHUB_TOKEN =~ ^[A-Za-z0-9_.-]+$ ]]; then
      # Via a config on stdin so the token never shows up in the process list.
      printf 'header = "Authorization: Bearer %s"\n' "$GITHUB_TOKEN" | curl -K - "${args[@]}" "$url"
      return
    fi
  fi
  curl "${args[@]}" "$url"
}

sha256_of() {
  local out
  if command -v sha256sum >/dev/null 2>&1 && [ -z "${BUMP_FORCE_SHASUM:-}" ]; then
    out=$(sha256sum -- "$1")
  else
    out=$(shasum -a 256 -- "$1")
  fi
  printf '%s' "${out%% *}" | tr 'A-F' 'a-f'
}

# Reads version and sha256 from a cask; sets CASK_VER and CASK_SHA. Strict: exactly one
# top-level version line and one sha256 line, nothing else of those names.
read_cask() {
  local f=$1 n
  [ -f "$f" ] && [ ! -L "$f" ] || die "cask file missing or a symlink: $(clean "$f")"
  n=$(grep -cE '^[[:space:]]*version[[:space:]]' "$f" || true)
  [ "$n" = 1 ] || die "expected exactly one version line in $(clean "$f"), found $n"
  n=$(grep -cE '^[[:space:]]*sha256[[:space:]]' "$f" || true)
  [ "$n" = 1 ] || die "expected exactly one sha256 line in $(clean "$f"), found $n"
  n=$(grep -cE '^  version "[0-9]+\.[0-9]+\.[0-9]+"$' "$f" || true)
  [ "$n" = 1 ] || die "the version line in $(clean "$f") is not in the form: version \"X.Y.Z\""
  n=$(grep -cE '^  sha256 "[0-9a-f]{64}"$' "$f" || true)
  [ "$n" = 1 ] || die "the sha256 line in $(clean "$f") is not in the form: sha256 \"<64 lowercase hex>\""
  CASK_VER=$(sed -n 's/^  version "\(.*\)"$/\1/p' "$f")
  CASK_SHA=$(sed -n 's/^  sha256 "\(.*\)"$/\1/p' "$f")
  [[ $CASK_VER =~ $RE_VER ]] || die "cask version is not X.Y.Z"
  [[ $CASK_SHA =~ $RE_HEX ]] || die "cask sha256 is not 64 hex characters"
}

# Prints -1, 0 or 1 for A <=> B (both X.Y.Z, compared numerically, base 10).
compare_versions() {
  local a1 a2 a3 b1 b2 b3
  IFS=. read -r a1 a2 a3 <<EOF
$1
EOF
  IFS=. read -r b1 b2 b3 <<EOF
$2
EOF
  a1=$((10#$a1)); a2=$((10#$a2)); a3=$((10#$a3))
  b1=$((10#$b1)); b2=$((10#$b2)); b3=$((10#$b3))
  if [ "$a1" -ne "$b1" ]; then [ "$a1" -gt "$b1" ] && echo 1 || echo -1; return; fi
  if [ "$a2" -ne "$b2" ]; then [ "$a2" -gt "$b2" ] && echo 1 || echo -1; return; fi
  if [ "$a3" -ne "$b3" ]; then [ "$a3" -gt "$b3" ] && echo 1 || echo -1; return; fi
  echo 0
}

# ---------- one app ----------

bump_one() {
  APP=$1
  local repo cask_rel dmg_tpl sums_name
  case "$APP" in
    ferrocast) repo=ferrocast; cask_rel=Casks/ferrocast.rb; dmg_tpl='Ferrocast_%s_universal.dmg'; sums_name=SHA256SUMS.txt ;;
    fuselane)  repo=fuselane;  cask_rel=Casks/fuselane.rb;  dmg_tpl='Fuselane_%s_macos-universal.dmg'; sums_name=SHA256SUMS ;;
    *) printf 'unknown app\n' >&2; exit 2 ;;
  esac

  local repo_dir cask
  repo_dir=${BUMP_REPO_DIR:-$(cd "$(dirname "$SELF")/.." && pwd)}
  cask="$repo_dir/$cask_rel"

  TMP=$(mktemp -d "${TMPDIR:-/tmp}/bump.XXXXXX")
  CASK_TMP="$cask.bump-tmp.$$"
  local cask_tmp=$CASK_TMP
  trap 'rm -rf "$TMP"; rm -f "$CASK_TMP"' EXIT

  local CASK_VER CASK_SHA old_ver
  read_cask "$cask"
  old_ver=$CASK_VER

  # 1. Latest release, stable only.
  local rel="$TMP/release.json"
  fetch "$API_BASE/repos/$OWNER/$repo/releases/latest" "$rel" "$MAX_TIME" "$TEXT_MAX_BYTES" 1 0 \
    || die "could not read the latest release of $OWNER/$repo from the GitHub API"
  jq -e 'type == "object"' "$rel" >/dev/null 2>&1 || die "the release response is not a JSON object"

  local draft prerelease tag
  draft=$(jq -r '.draft | tostring' "$rel") || die "cannot read draft flag"
  prerelease=$(jq -r '.prerelease | tostring' "$rel") || die "cannot read prerelease flag"
  tag=$(jq -r '.tag_name | if type == "string" then . else "" end' "$rel") || die "cannot read tag_name"
  [ "$draft" = false ] || die "latest release is a draft (or draft flag missing); refusing"
  [ "$prerelease" = false ] || die "latest release is a prerelease (or flag missing); refusing"
  [[ $tag =~ $RE_TAG ]] || die "tag '$(clean "$tag")' is not vMAJOR.MINOR.PATCH; refusing"
  local ver=${tag#v}
  # Extra strictness beyond the tag regex: no leading zeros, at most 9 digits per part.
  case "$ver" in
    0[0-9]*|*.0[0-9]*) die "version '$ver' has a leading zero; refusing" ;;
  esac
  local p1 p2 p3
  IFS=. read -r p1 p2 p3 <<EOF
$ver
EOF
  if [ "${#p1}" -gt 9 ] || [ "${#p2}" -gt 9 ] || [ "${#p3}" -gt 9 ]; then die "version '$ver' has a number that is too large; refusing"; fi

  # 2. Compare with the cask.
  local cmp
  cmp=$(compare_versions "$ver" "$CASK_VER")
  if [ "$cmp" = -1 ]; then
    warn "latest release $ver is OLDER than the cask ($CASK_VER); not downgrading, nothing changed"
    return 0
  fi

  # 3. Assets named in the release (exactly one of each).
  local dmg_name
  # shellcheck disable=SC2059
  dmg_name=$(printf "$dmg_tpl" "$ver")
  local n digest api_size
  for want in "$dmg_name" "$sums_name"; do
    n=$(jq -r --arg n "$want" '[.assets[]? | select(.name == $n)] | length' "$rel") || die "cannot read assets"
    [ "$n" = 1 ] || die "release $tag has $n assets named $want (expected exactly 1)"
  done
  digest=$(jq -r --arg n "$dmg_name" '[.assets[]? | select(.name == $n)][0].digest // "" | tostring' "$rel") || die "cannot read asset digest"
  api_size=$(jq -r --arg n "$dmg_name" '[.assets[]? | select(.name == $n)][0].size // "" | tostring' "$rel") || die "cannot read asset size"
  local api_sha=""
  if [ -n "$digest" ]; then
    case "$digest" in
      sha256:*) api_sha=$(printf '%s' "${digest#sha256:}" | tr 'A-F' 'a-f') ;;
      *) die "API digest for $dmg_name is not a sha256: value ($(clean "$digest"))" ;;
    esac
    [[ $api_sha =~ $RE_HEX ]] || die "API digest for $dmg_name is not 64 hex characters"
  fi

  # 4. Checksum file from the release.
  local base_url="$DL_BASE/$OWNER/$repo/releases/download/$tag"
  local sums="$TMP/sums.txt"
  fetch "$base_url/$sums_name" "$sums" "$MAX_TIME" "$TEXT_MAX_BYTES" 0 1 \
    || die "could not download $sums_name for $tag"
  local listed
  listed=$(tr -d '\r' <"$sums" | NAME="$dmg_name" awk '
    $2 == ENVIRON["NAME"] || $2 == "*" ENVIRON["NAME"] { c++; v = $1 }
    END { if (c == 1) print v; else print "COUNT" c + 0 }') || die "could not read $sums_name"
  [[ $listed =~ $RE_HEX ]] || die "$sums_name must list $dmg_name exactly once with a 64-hex checksum (got: $(clean "$listed"))"
  listed=$(printf '%s' "$listed" | tr 'A-F' 'a-f')
  if [ -n "$api_sha" ] && [ "$api_sha" != "$listed" ]; then
    die "checksum file ($listed) and API digest ($api_sha) disagree for $dmg_name"
  fi

  # 5. Same version: confirm, change nothing.
  if [ "$cmp" = 0 ]; then
    if [ "$listed" = "$CASK_SHA" ]; then
      log "already current at $CASK_VER"
      return 0
    fi
    die "version $ver is unchanged but its checksum differs (cask $CASK_SHA, release $listed); the release asset may have been replaced. Nothing changed. Check by hand."
  fi

  # 6. Newer: download, verify, write.
  log "newer release $ver (cask has $CASK_VER); downloading $dmg_name"
  local dmg="$TMP/$dmg_name"
  fetch "$base_url/$dmg_name" "$dmg" "$DMG_MAX_TIME" "$DMG_MAX_BYTES" 0 1 \
    || die "could not download $dmg_name for $tag"
  local size actual
  size=$(( $(wc -c <"$dmg") ))
  [ "$size" -gt 0 ] || die "downloaded $dmg_name is empty"
  if [[ $api_size =~ $RE_NUM ]] && [ "$size" -ne "$api_size" ]; then
    die "downloaded $dmg_name is $size bytes but the release says $api_size (truncated?)"
  fi
  actual=$(sha256_of "$dmg")
  [[ $actual =~ $RE_HEX ]] || die "could not compute a SHA-256"
  [ "$actual" = "$listed" ] || die "downloaded $dmg_name has SHA-256 $actual but the checksum file says $listed"
  if [ -n "$api_sha" ] && [ "$actual" != "$api_sha" ]; then
    die "downloaded $dmg_name has SHA-256 $actual but the API digest says $api_sha"
  fi

  # Rewrite only the two lines, in a temp file next to the cask, then rename over it.
  local counts="$TMP/counts"
  cp -p "$cask" "$cask_tmp" || die "cannot create a temp file next to the cask"
  NEWV="$ver" NEWS="$actual" CNT="$counts" awk '
    /^  version "/ { print "  version \"" ENVIRON["NEWV"] "\""; v++; next }
    /^  sha256 "/  { print "  sha256 \"" ENVIRON["NEWS"] "\""; s++; next }
    { print }
    END { print v + 0, s + 0 > ENVIRON["CNT"] }' "$cask" >"$cask_tmp" || die "could not rewrite the cask"
  [ "$(cat "$counts")" = "1 1" ] || die "expected to replace exactly one version and one sha256 line, got: $(clean "$(cat "$counts")")"
  # Read the result back with the same strict parser.
  local new_ver new_sha
  read_cask "$cask_tmp"
  new_ver=$CASK_VER; new_sha=$CASK_SHA
  [ "$new_ver" = "$ver" ] && [ "$new_sha" = "$actual" ] || die "the rewritten cask does not hold the new values"
  local changed
  changed=$(diff "$cask" "$cask_tmp" | grep -c '^<' || true)
  [ "$changed" -le 2 ] || die "the rewrite changed $changed lines (expected at most 2); not applying"
  mv -f "$cask_tmp" "$cask" || die "could not replace the cask"
  log "bumped $old_ver -> $ver (sha256 $actual)"
}

# ---------- main ----------

SELF=${BASH_SOURCE[0]}

if [ "${1:-}" = "--one" ]; then
  bump_one "${2:?app name}"
  exit 0
fi

for v in BUMP_RETRIES BUMP_RETRY_DELAY BUMP_MAX_TIME BUMP_DMG_MAX_TIME; do
  [[ ${!v:-0} =~ $RE_NUM ]] || { printf 'bump: %s must be a whole number\n' "$v" >&2; exit 2; }
done

if [ "$#" -eq 0 ]; then set -- ferrocast fuselane; fi
for a in "$@"; do
  case "$a" in
    ferrocast|fuselane) ;;
    *) printf 'bump: unknown app "%s" (use ferrocast and/or fuselane)\n' "$(clean "$a")" >&2; exit 2 ;;
  esac
done

SELF_ABS="$(cd "$(dirname "$SELF")" && pwd)/$(basename "$SELF")"
failed=0
for a in "$@"; do
  # Each app runs in its own process so `set -e` stays fully active inside it and one
  # failure cannot stop the next app.
  "$BASH" "$SELF_ABS" --one "$a" || failed=$((failed + 1))
done

if [ "$failed" -gt 0 ]; then
  printf 'bump: %s app(s) failed; see the messages above\n' "$failed" >&2
  exit 1
fi
printf 'bump: done\n'
