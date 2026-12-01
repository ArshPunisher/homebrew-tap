#!/usr/bin/env bash
# Offline tests for scripts/bump-casks.sh. Needs bash, python3 (a tiny loopback HTTP
# server, 127.0.0.1 only), jq, curl. Nothing leaves this machine.
#
#   bash scripts/test-bump.sh
#   /bin/bash scripts/test-bump.sh     # also run it under macOS's bash 3.2
#
# The script under test is run with the same bash that runs this file.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
BUMP=${BUMP_UNDER_TEST:-$HERE/bump-casks.sh}
REAL_CASKS="$HERE/../Casks"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/bump-test.XXXXXX")
SRV="$WORK/srv"
ACCESS="$WORK/access.log"
mkdir -p "$SRV"
: >"$ACCESS"

SERVER_PID=""
cleanup() {
  if [ -n "$SERVER_PID" ]; then kill "$SERVER_PID" 2>/dev/null || true; fi
  rm -rf "$WORK"
}
trap cleanup EXIT

command -v python3 >/dev/null || { echo "python3 is needed for the fake server"; exit 2; }
command -v jq >/dev/null || { echo "jq is needed"; exit 2; }

# ---------------- fake GitHub on loopback ----------------
cat >"$WORK/server.py" <<'PY'
import http.server, os, sys
root, portfifo, logf = sys.argv[1:4]

class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a):
        pass
    def do_GET(self):
        path = self.path.split("?")[0]
        rel = os.path.normpath(path.lstrip("/"))
        full = os.path.join(root, rel)
        code, data = 200, b""
        if rel.startswith("..") or os.path.isabs(rel):
            code = 400
        else:
            flaky, status = full + ".flaky", full + ".status"
            if os.path.exists(flaky):
                n = int(open(flaky).read().strip() or 0)
                if n > 0:
                    open(flaky, "w").write(str(n - 1))
                    code = 503
            if code == 200 and os.path.exists(status):
                code = int(open(status).read().strip())
            if code == 200:
                if os.path.isfile(full):
                    data = open(full, "rb").read()
                else:
                    code = 404
        trunc = code == 200 and os.path.exists(full + ".truncate")
        with open(logf, "a") as f:
            f.write("%d %s\n" % (code, path))
        with open(logf + ".auth", "a") as f:
            f.write("%s %s\n" % (path, "yes" if self.headers.get("Authorization") else "no"))
        body = data if code == 200 else b"error\n"
        self.send_response(code)
        self.send_header("Content-Length", str(len(body) + (500 if trunc else 0)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)
        self.wfile.flush()
        self.close_connection = True

srv = http.server.HTTPServer(("127.0.0.1", 0), H)
with open(portfifo, "w") as f:
    f.write(str(srv.server_address[1]) + "\n")
srv.serve_forever()
PY
mkfifo "$WORK/port.fifo"
python3 -I "$WORK/server.py" "$SRV" "$WORK/port.fifo" "$ACCESS" &
SERVER_PID=$!
disown "$SERVER_PID" 2>/dev/null || true
read -r PORT <"$WORK/port.fifo"
BASEURL="http://127.0.0.1:$PORT"

# ---------------- fixtures ----------------
OLD_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
OWNER=ArshPunisher

dmg_name() { # app ver
  case "$1" in
    ferrocast) printf 'Ferrocast_%s_universal.dmg' "$2" ;;
    fuselane) printf 'Fuselane_%s_macos-universal.dmg' "$2" ;;
  esac
}
sums_name() { case "$1" in ferrocast) echo SHA256SUMS.txt ;; fuselane) echo SHA256SUMS ;; esac; }
sha_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'; else shasum -a 256 "$1" | awk '{print $1}'; fi; }

# mk_release SCN APP TAG   (behaviour switches come from R_* environment variables)
mk_release() {
  local scn=$1 app=$2 tag=$3
  local ver=${tag#v}
  local d="$SRV/$scn/$OWNER/$app/releases/download/$tag"
  local api="$SRV/$scn/repos/$OWNER/$app/releases/latest"
  local dmg sums
  dmg=$(dmg_name "$app" "$ver"); sums=$(sums_name "$app")
  mkdir -p "$(dirname "$api")"
  # Only build download files for tags that look sane (odd tags are refused before any download).
  local real_sha="" size=0
  if [[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    mkdir -p "$d"
    printf 'fake dmg for %s %s in %s\n' "$app" "$tag" "$scn" >"$d/$dmg"
    head -c 4000 /dev/zero | tr '\0' 'x' >>"$d/$dmg"
    real_sha=$(sha_of "$d/$dmg")
    size=$(( $(wc -c <"$d/$dmg") ))
    local listed=${R_SUMSHA:-$real_sha}
    {
      printf '%s  %s\n' "1111111111111111111111111111111111111111111111111111111111111111" "$dmg.sig"
      if [ -z "${R_NOSUMENTRY:-}" ]; then printf '%s  %s\n' "$listed" "$dmg"; fi
      if [ -n "${R_DUPENTRY:-}" ]; then printf '%s  %s\n' "$listed" "$dmg"; fi
      printf '%s  %s\n' "2222222222222222222222222222222222222222222222222222222222222222" "other-$dmg"
    } >"$d/$sums"
    if [ -n "${R_TRUNC:-}" ]; then : >"$d/$dmg.truncate"; fi
    if [ -n "${R_DMG500:-}" ]; then echo 500 >"$d/$dmg.status"; fi
    if [ -n "${R_SUMS404:-}" ]; then echo 404 >"$d/$sums.status"; fi
  fi
  local digest="sha256:$real_sha"
  if [ -n "${R_APIDIGEST:-}" ]; then digest=$R_APIDIGEST; fi
  local digest_json
  if [ "${R_APIDIGEST:-}" = none ]; then digest_json=null; else digest_json=$(jq -n --arg d "$digest" '$d'); fi
  local assets='[]'
  assets=$(jq -n --arg dmg "$dmg" --arg sums "$sums" --argjson dj "$digest_json" --argjson size "${R_APISIZE:-$size}" \
    --arg nodmg "${R_NODMG:-}" --arg nosums "${R_NOSUMS:-}" --arg dupdmg "${R_DUPDMGASSET:-}" '
    [ {name: ($dmg + ".sig"), size: 1, digest: null} ]
    + (if $nodmg == "" then [ {name: $dmg, size: $size, digest: $dj} ] else [] end)
    + (if $dupdmg != "" then [ {name: $dmg, size: $size, digest: $dj} ] else [] end)
    + (if $nosums == "" then [ {name: $sums, size: 10, digest: null} ] else [] end)')
  jq -n --arg tag "$tag" --argjson draft "${R_DRAFT:-false}" --argjson pre "${R_PRE:-false}" --argjson assets "$assets" \
    '{tag_name: $tag, draft: $draft, prerelease: $pre, assets: $assets}' >"$api"
  if [ -n "${R_API500:-}" ]; then echo 500 >"$api.status"; fi
  FIX_SHA=$real_sha
}

# mk_cask SCN APP VERSION [SHA]
mk_cask() {
  local scn=$1 app=$2 ver=$3 sha=${4:-$OLD_SHA}
  mkdir -p "$WORK/$scn/repo/Casks"
  sed -e 's/^  version ".*"$/  version "'"$ver"'"/' -e 's/^  sha256 ".*"$/  sha256 "'"$sha"'"/' \
    "$REAL_CASKS/$app.rb" >"$WORK/$scn/repo/Casks/$app.rb"
  chmod 640 "$WORK/$scn/repo/Casks/$app.rb"
}

# run_bump SCN [APPS...]  -> sets RC; output in $WORK/SCN/out
run_bump() {
  local scn=$1; shift
  rm -rf "$WORK/$scn/orig"; cp -Rp "$WORK/$scn/repo/Casks" "$WORK/$scn/orig"
  RC=0
  BUMP_REPO_DIR="$WORK/$scn/repo" BUMP_API_BASE="$BASEURL/$scn" BUMP_DOWNLOAD_BASE="$BASEURL/$scn" \
    GITHUB_ACTIONS="${T_GHA:-}" BUMP_PROTO='=http' BUMP_RETRIES="${T_RETRIES:-0}" BUMP_RETRY_DELAY=1 BUMP_MAX_TIME=20 BUMP_DMG_MAX_TIME=20 \
    "${BASH}" "$BUMP" "$@" >"$WORK/$scn/out" 2>&1 || RC=$?
}

# ---------------- tiny assertion kit ----------------
PASS=0; FAIL=0; CURRENT=""
ok() { PASS=$((PASS + 1)); }
bad() { FAIL=$((FAIL + 1)); printf '  FAIL [%s] %s\n' "$CURRENT" "$*"; if [ -n "${SCN:-}" ] && [ -f "$WORK/$SCN/out" ]; then sed 's/^/      | /' "$WORK/$SCN/out"; fi; }
t() { CURRENT=$1; SCN=$1; printf '%s\n' "- $1"; }

rc_zero() { if [ "$RC" -eq 0 ]; then ok; else bad "expected exit 0, got $RC"; fi; }
rc_nonzero() { if [ "$RC" -ne 0 ]; then ok; else bad "expected a non-zero exit"; fi; }
msg() { if grep -qF -- "$1" "$WORK/$SCN/out"; then ok; else bad "output lacks: $1"; fi; }
unchanged() { # APP
  if cmp -s "$WORK/$SCN/orig/$1.rb" "$WORK/$SCN/repo/Casks/$1.rb"; then ok; else bad "$1 cask changed but must not have"; fi
}
no_leftovers() {
  local n; n=$(find "$WORK/$SCN/repo/Casks" -mindepth 1 | wc -l | tr -d ' ')
  if [ "$n" = 2 ]; then ok; else bad "Casks/ has $n entries (leftover temp file?)"; fi
}
dmg_requests() { grep -c "/$SCN/.*\.dmg$" "$ACCESS" || true; }
no_dmg() { if [ "$(dmg_requests)" = 0 ]; then ok; else bad "a DMG was downloaded but must not have been"; fi; }
bumped() { # APP VER
  local f="$WORK/$SCN/repo/Casks/$1.rb" want
  want=$(sha_of "$SRV/$SCN/$OWNER/$1/releases/download/v$2/$(dmg_name "$1" "$2")")
  if grep -qx "  version \"$2\"" "$f" && grep -qx "  sha256 \"$want\"" "$f"; then ok; else bad "$1 not bumped to $2/$want"; fi
  # Everything else is untouched: exactly the two lines differ.
  local d; d=$(diff "$WORK/$SCN/orig/$1.rb" "$f" | grep -c '^[<>]' || true)
  if [ "$d" = 4 ]; then ok; else bad "$1: expected exactly 2 lines replaced, diff shows $d changed lines"; fi
  if find "$f" -perm 640 | grep -q .; then ok; else bad "$1: file mode was not preserved"; fi
}

both_unchanged() { unchanged ferrocast; unchanged fuselane; }

# ---------------- tests ----------------
t newer_bumps_both
mk_release "$SCN" ferrocast v3.8.5; mk_release "$SCN" fuselane v1.2.1
mk_cask "$SCN" ferrocast 3.8.4; mk_cask "$SCN" fuselane 1.2.0
run_bump "$SCN"
rc_zero; bumped ferrocast 3.8.5; bumped fuselane 1.2.1; no_leftovers; msg "bumped 3.8.4 -> 3.8.5"

t newer_bumps_with_shasum_fallback
mk_release "$SCN" ferrocast v3.9.0; mk_release "$SCN" fuselane v1.2.0
FS=$FIX_SHA
mk_cask "$SCN" ferrocast 3.8.4; mk_cask "$SCN" fuselane 1.2.0 "$FS"
BUMP_FORCE_SHASUM=1 run_bump "$SCN" ferrocast
rc_zero; bumped ferrocast 3.9.0

t one_app_only_leaves_other_alone
mk_release "$SCN" ferrocast v3.8.5; mk_release "$SCN" fuselane v1.2.1
mk_cask "$SCN" ferrocast 3.8.4; mk_cask "$SCN" fuselane 1.2.0
run_bump "$SCN" fuselane
rc_zero; bumped fuselane 1.2.1; unchanged ferrocast

t current_means_no_change_and_no_dmg_download
mk_release "$SCN" ferrocast v3.8.4; F=$FIX_SHA
mk_release "$SCN" fuselane v1.2.0; G=$FIX_SHA
mk_cask "$SCN" ferrocast 3.8.4 "$F"; mk_cask "$SCN" fuselane 1.2.0 "$G"
run_bump "$SCN"
rc_zero; both_unchanged; no_dmg; msg "already current"

t older_release_never_downgrades
mk_release "$SCN" ferrocast v3.8.5; mk_release "$SCN" fuselane v1.2.0
mk_cask "$SCN" ferrocast 3.9.0; mk_cask "$SCN" fuselane 1.2.0
run_bump "$SCN" ferrocast
rc_zero; both_unchanged; no_dmg; msg "not downgrading"

t numeric_compare_1_10_0_is_newer_than_1_9_0
mk_release "$SCN" fuselane v1.10.0; mk_release "$SCN" ferrocast v3.8.4
mk_cask "$SCN" fuselane 1.9.0; mk_cask "$SCN" ferrocast 3.8.4 "$FIX_SHA"
run_bump "$SCN" fuselane
rc_zero; bumped fuselane 1.10.0

t numeric_compare_1_9_0_is_older_than_1_10_0
mk_release "$SCN" fuselane v1.9.0
mk_cask "$SCN" fuselane 1.10.0; mk_cask "$SCN" ferrocast 3.8.4
run_bump "$SCN" fuselane
rc_zero; unchanged fuselane; no_dmg; msg "not downgrading"

t same_version_different_sha_fails
mk_release "$SCN" ferrocast v3.8.4; mk_release "$SCN" fuselane v1.2.0
mk_cask "$SCN" ferrocast 3.8.4; mk_cask "$SCN" fuselane 1.2.0
run_bump "$SCN"
rc_nonzero; both_unchanged; no_dmg; msg "checksum differs"

t draft_refused
R_DRAFT=true mk_release "$SCN" ferrocast v3.8.5
mk_cask "$SCN" ferrocast 3.8.4; mk_cask "$SCN" fuselane 1.2.0
run_bump "$SCN" ferrocast
rc_nonzero; unchanged ferrocast; no_dmg; msg "draft"

t prerelease_refused
R_PRE=true mk_release "$SCN" ferrocast v3.8.5
mk_cask "$SCN" ferrocast 3.8.4; mk_cask "$SCN" fuselane 1.2.0
run_bump "$SCN" ferrocast
rc_nonzero; unchanged ferrocast; no_dmg; msg "prerelease"

# shellcheck disable=SC2016  # the literal $( ) is the point: it must never be executed
for odd in 'v1.2' '1.2.3' 'v1.2.3-rc1' 'v1.2.3 ' 'V1.2.3' 'v01.2.3' 'v3.8.5.1' 'v99999999999.0.0' 'v3.8.5
extra' 'v3.8.5$(touch PWNED)' 'v3.8.5;touch PWNED' '::error::x' $'v1.2.3\n::error::injected' $'v1.2.3\r::warning::injected' 'v1.2.3%0A::error::injected'; do
  t "odd_tag_refused_$(printf '%s' "$odd" | tr -c 'A-Za-z0-9' '_' | cut -c1-30)_$RANDOM"
  mk_release "$SCN" ferrocast "$odd"
  mk_cask "$SCN" ferrocast 3.8.4; mk_cask "$SCN" fuselane 1.2.0
  run_bump "$SCN" ferrocast
  rc_nonzero; unchanged ferrocast; no_dmg
  if [ -e PWNED ] || [ -e "$WORK/PWNED" ] || [ -e "$WORK/$SCN/repo/PWNED" ]; then bad "tag text was executed"; rm -f PWNED; else ok; fi
  # GITHUB_ACTIONS is unset here, so the script prints no annotations of its own:
  # any output line that starts with "::" would be a workflow command from tag text.
  if grep -q '^::' "$WORK/$SCN/out"; then bad "untrusted tag text started a workflow command"; else ok; fi
done

# With GITHUB_ACTIONS=true the script emits its own annotations; nothing else may look
# like a workflow command, even when the tag tries to smuggle one in.
t workflow_annotations_only_the_scripts_own
mk_release "$SCN" ferrocast $'v1.2.3\n::error::injected'
mk_cask "$SCN" ferrocast 3.8.4; mk_cask "$SCN" fuselane 1.2.0
T_GHA=true run_bump "$SCN" ferrocast
rc_nonzero; unchanged ferrocast
if grep -q '^::error title=bump ferrocast::' "$WORK/$SCN/out"; then ok; else bad "expected the script's own annotation"; fi
if grep '^::' "$WORK/$SCN/out" | grep -qv '^::\(error\|warning\) title=bump ferrocast::'; then bad "an output line looks like a foreign workflow command"; else ok; fi
if grep -q 'injected' "$WORK/$SCN/out" && grep -q '^::error::injected' "$WORK/$SCN/out"; then bad "injected command on its own line"; else ok; fi

t checksum_file_mismatch
R_SUMSHA=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb R_APIDIGEST=none mk_release "$SCN" ferrocast v3.8.5
mk_cask "$SCN" ferrocast 3.8.4; mk_cask "$SCN" fuselane 1.2.0
run_bump "$SCN" ferrocast
rc_nonzero; both_unchanged; no_leftovers; msg "checksum file says"

t checksum_entry_missing
R_NOSUMENTRY=1 mk_release "$SCN" ferrocast v3.8.5
mk_cask "$SCN" ferrocast 3.8.4; mk_cask "$SCN" fuselane 1.2.0
run_bump "$SCN" ferrocast
rc_nonzero; both_unchanged; no_dmg; msg "exactly once"

t checksum_entry_duplicated
R_DUPENTRY=1 mk_release "$SCN" ferrocast v3.8.5
mk_cask "$SCN" ferrocast 3.8.4; mk_cask "$SCN" fuselane 1.2.0
run_bump "$SCN" ferrocast
rc_nonzero; both_unchanged; no_dmg; msg "exactly once"

t api_digest_mismatch_with_matching_sums
R_APIDIGEST=sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc mk_release "$SCN" ferrocast v3.8.5
mk_cask "$SCN" ferrocast 3.8.4; mk_cask "$SCN" fuselane 1.2.0
run_bump "$SCN" ferrocast
rc_nonzero; both_unchanged; no_leftovers; msg "disagree"

t api_digest_wrong_algorithm
R_APIDIGEST=sha512:abcd mk_release "$SCN" ferrocast v3.8.5
mk_cask "$SCN" ferrocast 3.8.4; mk_cask "$SCN" fuselane 1.2.0
run_bump "$SCN" ferrocast
rc_nonzero; both_unchanged

t api_digest_absent_still_bumps_on_checksum_file
R_APIDIGEST=none mk_release "$SCN" ferrocast v3.8.5
mk_cask "$SCN" ferrocast 3.8.4; mk_cask "$SCN" fuselane 1.2.0
run_bump "$SCN" ferrocast
rc_zero; bumped ferrocast 3.8.5

t api_size_differs_from_download
R_APISIZE=12345 mk_release "$SCN" ferrocast v3.8.5
mk_cask "$SCN" ferrocast 3.8.4; mk_cask "$SCN" fuselane 1.2.0
run_bump "$SCN" ferrocast
rc_nonzero; both_unchanged; no_leftovers; msg "bytes but the release says"

t dmg_asset_missing
R_NODMG=1 mk_release "$SCN" ferrocast v3.8.5
mk_cask "$SCN" ferrocast 3.8.4; mk_cask "$SCN" fuselane 1.2.0
run_bump "$SCN" ferrocast
rc_nonzero; both_unchanged; no_dmg; msg "assets named"

t dmg_asset_listed_twice
R_DUPDMGASSET=1 mk_release "$SCN" ferrocast v3.8.5
mk_cask "$SCN" ferrocast 3.8.4; mk_cask "$SCN" fuselane 1.2.0
run_bump "$SCN" ferrocast
rc_nonzero; both_unchanged; no_dmg

t checksum_asset_missing
R_NOSUMS=1 mk_release "$SCN" ferrocast v3.8.5
mk_cask "$SCN" ferrocast 3.8.4; mk_cask "$SCN" fuselane 1.2.0
run_bump "$SCN" ferrocast
rc_nonzero; both_unchanged; no_dmg

t checksum_file_http_404
R_SUMS404=1 mk_release "$SCN" ferrocast v3.8.5
mk_cask "$SCN" ferrocast 3.8.4; mk_cask "$SCN" fuselane 1.2.0
run_bump "$SCN" ferrocast
rc_nonzero; both_unchanged; no_dmg

t truncated_download
R_TRUNC=1 mk_release "$SCN" ferrocast v3.8.5
mk_cask "$SCN" ferrocast 3.8.4; mk_cask "$SCN" fuselane 1.2.0
run_bump "$SCN" ferrocast
rc_nonzero; both_unchanged; no_leftovers; msg "could not download"

t api_http_500
R_API500=1 mk_release "$SCN" ferrocast v3.8.5
mk_cask "$SCN" ferrocast 3.8.4; mk_cask "$SCN" fuselane 1.2.0
run_bump "$SCN" ferrocast
rc_nonzero; both_unchanged; no_dmg; msg "could not read the latest release"

t dmg_http_500
R_DMG500=1 mk_release "$SCN" ferrocast v3.8.5
mk_cask "$SCN" ferrocast 3.8.4; mk_cask "$SCN" fuselane 1.2.0
run_bump "$SCN" ferrocast
rc_nonzero; both_unchanged; no_leftovers

t api_returns_garbage
mk_release "$SCN" ferrocast v3.8.5
echo 'not json at all' >"$SRV/$SCN/repos/$OWNER/ferrocast/releases/latest"
mk_cask "$SCN" ferrocast 3.8.4; mk_cask "$SCN" fuselane 1.2.0
run_bump "$SCN" ferrocast
rc_nonzero; both_unchanged

t transient_503_is_retried
mk_release "$SCN" ferrocast v3.8.5
echo 1 >"$SRV/$SCN/repos/$OWNER/ferrocast/releases/latest.flaky"
mk_cask "$SCN" ferrocast 3.8.4; mk_cask "$SCN" fuselane 1.2.0
T_RETRIES=2 run_bump "$SCN" ferrocast
rc_zero; bumped ferrocast 3.8.5

t one_app_failing_still_bumps_the_other
R_DRAFT=true mk_release "$SCN" ferrocast v3.8.5
mk_release "$SCN" fuselane v1.2.1
mk_cask "$SCN" ferrocast 3.8.4; mk_cask "$SCN" fuselane 1.2.0
run_bump "$SCN"
rc_nonzero; unchanged ferrocast; bumped fuselane 1.2.1; msg "1 app(s) failed"

t other_order_failing_second_app
mk_release "$SCN" ferrocast v3.8.5
R_SUMSHA=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb R_APIDIGEST=none mk_release "$SCN" fuselane v1.2.1
mk_cask "$SCN" ferrocast 3.8.4; mk_cask "$SCN" fuselane 1.2.0
run_bump "$SCN"
rc_nonzero; bumped ferrocast 3.8.5; unchanged fuselane

t malformed_cask_two_version_lines
mk_release "$SCN" ferrocast v3.8.5
mk_cask "$SCN" ferrocast 3.8.4; mk_cask "$SCN" fuselane 1.2.0
printf '  version "9.9.9"\n' >>"$WORK/$SCN/repo/Casks/ferrocast.rb"
run_bump "$SCN" ferrocast
rc_nonzero; both_unchanged; no_dmg

t unknown_app_is_a_usage_error
mk_cask "$SCN" ferrocast 3.8.4; mk_cask "$SCN" fuselane 1.2.0
# shellcheck disable=SC2016
run_bump "$SCN" '$(id)'
if [ "$RC" -eq 2 ]; then ok; else bad "expected exit 2, got $RC"; fi; both_unchanged

t token_never_sent_to_downloads
mk_release "$SCN" ferrocast v3.8.5
mk_cask "$SCN" ferrocast 3.8.4; mk_cask "$SCN" fuselane 1.2.0
GITHUB_TOKEN=ghs_testtoken123 run_bump "$SCN" ferrocast
rc_zero; bumped ferrocast 3.8.5
if grep -q ghs_testtoken123 "$WORK/$SCN/out"; then bad "token printed in output"; else ok; fi
if grep -q "/releases/latest yes$" "$ACCESS.auth"; then ok; else bad "token was not sent to the API"; fi
if grep "/$SCN/" "$ACCESS.auth" | grep -v "/releases/latest " | grep -q ' yes$'; then bad "token was sent to a download"; else ok; fi

printf '\n%s passed, %s failed (bash %s)\n' "$PASS" "$FAIL" "$BASH_VERSION"
[ "$FAIL" -eq 0 ]
