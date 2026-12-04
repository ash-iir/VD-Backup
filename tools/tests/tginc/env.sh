# Test environment for tginc.sh outside Android. Source from a POSIX shell (dash/bash/mksh).
# Needs GNU tar, zstd, jq, coreutils. Sets up worker.sh's Telegram helpers + tginc.sh against
# the mock store. Usage: T=<scratch dir> . tools/tests/tginc/env.sh
REPO="$(cd "$(dirname "${TGI_ENV_SELF:-tools/tests/tginc/env.sh}")/../../.." && pwd)"
MODDIR="$REPO/module"
: "${T:?set T to a scratch dir}"
mkdir -p "$T/state/staging" "$T/secrets/telegram/creds" "$T/secrets/telegram/dests" "$T/store"
: > "$T/secrets/telegram/creds/telegram.session"
STATE="$T/state"; SECRETS="$T/secrets"; OPID="${OPID:-t$$}"
TAR=tar; ZSTD=zstd; JQ=jq; GZIP=gzip
export MOCK_STORE="$T/store"
[ -f "$T/config.json" ] || echo '{}' > "$T/config.json"
cfg() { "$JQ" -r "$1 // empty" "$T/config.json" 2>/dev/null; }
audit() { echo "audit: $*" >> "$T/audit.log"; }
prog() { :; }
bin_or() { [ "$1" = mtproto-store ] && echo "$REPO/tools/tests/tginc/mock-mtproto-store"; }
# comp/decomp exactly as worker.sh defines them
eval "$(sed -n '/^comp() { case/,/^decomp_in() {/p' "$MODDIR/scripts/worker.sh" | sed '$d')"
decomp_in() { case "$1" in *.tar.gz*) "$GZIP" -dc ;; *.tar.lz4*) "$ZSTD" -dq --format=lz4 -c ;; *.tar.zst*) "$ZSTD" -dqc ;; *) cat ;; esac; }
valid_pkg() { case "$1" in ''|null|.*|*[!A-Za-z0-9._]*) return 1 ;; esac; }
# worker.sh's Telegram block (tg_cmd .. tg_upload) and the tginc.sh source line
eval "$(sed -n '/^TGBIN="\$(bin_or mtproto-store)"/,/^# resolve the destination/p' "$MODDIR/scripts/worker.sh")"
