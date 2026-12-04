#!/usr/bin/env bash
# Exercises the rotation script from 33-cronjob-rotate-usage-logs-tokens.yaml against a stub `oc`,
# with no cluster. Two things are being protected.
#
# The logic: a healthy credential must not be rotated (otherwise every run redelivers to every
# site), an aging one must be, and a token the API server capped below the renew threshold must be
# refused rather than installed -- an uncaught cap makes every run re-mint forever.
#
# The constants: this script is a second copy of the mint-or-skip logic the 31-/32- Sync hooks run
# on the install path. Those two are left alone deliberately, so the identities and Secret names
# here must not drift away from them.
set -Eeuo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
MANIFEST="$HERE/../manifests/33-cronjob-rotate-usage-logs-tokens.yaml"
WRITER_HOOK="$HERE/../manifests/31-job-provision-usage-logs-writer-token.yaml"
READER_HOOK="$HERE/../manifests/32-job-provision-usage-logs-reader-token.yaml"
fails=0; total=0
ok()  { total=$((total+1)); printf '   ok   %s\n' "$1"; }
bad() { total=$((total+1)); fails=$((fails+1)); printf '   FAIL %s: %s\n' "$1" "${2:-}"; }

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT

# Extract the script the ConfigMap ships, so the test runs the real thing rather than a copy.
python3 -I - "$MANIFEST" > "$T/rotate.sh" <<'PY'
import sys
lines = open(sys.argv[1]).read().splitlines()
out, grabbing = [], False
for ln in lines:
    if ln.strip() == "rotate.sh: |":
        grabbing = True
        continue
    if grabbing:
        if ln.strip() and not ln.startswith("    "):
            break
        out.append(ln[4:] if ln.startswith("    ") else ln)
sys.stdout.write("\n".join(out).rstrip() + "\n")
PY
[ -s "$T/rotate.sh" ] && ok "extracted rotate.sh from the ConfigMap" \
  || { bad "extract" "found no rotate.sh body in $MANIFEST"; printf '%d/%d ok\n' $((total-fails)) "$total"; exit 1; }
chmod +x "$T/rotate.sh"
bash -n "$T/rotate.sh" && ok "rotate.sh parses" || bad "syntax" "rotate.sh does not parse"

# A JWT whose payload carries exp = now + $1 seconds. Only the payload is read.
mkjwt() {
  local exp=$(( $(date +%s) + $1 )) body
  body=$(printf '{"exp":%d}' "$exp" | base64 -w0 | tr '/+' '_-' | tr -d '=')
  printf 'h.%s.s' "$body"
}

# Stub oc. STATE_TOKEN/STATE_ENDPOINT are the stored Secret; ISSUE_TTL is what the API server
# would actually issue. Every mutating call is appended to $T/calls.
make_oc() {
  cat > "$T/bin/oc" <<'EOS'
#!/usr/bin/env bash
set -Eeuo pipefail
case "$1 $2" in
  "get secret")
    case "${*}" in
      *'.data.endpoint'*) [ -n "${STATE_ENDPOINT:-}" ] && printf '%s' "$STATE_ENDPOINT" | base64 -w0; exit 0 ;;
      *'.data.token'*)    [ -n "${STATE_TOKEN:-}" ]    && printf '%s' "$STATE_TOKEN"    | base64 -w0; exit 0 ;;
    esac
    exit 0 ;;
  "get route")
    # NONE means the Loki operator has not published a host yet. An empty
    # value cannot carry that, because the harness always exports the var.
    [ "${ROUTE_HOST:-}" = NONE ] && exit 0
    printf '%s' "${ROUTE_HOST:-}"; exit 0 ;;
  "create token")
    echo "create-token $3" >> "$CALLS"
    printf '%s' "$ISSUE_TOKEN"; exit 0 ;;
  "create secret")
    # The producer side of `... | oc apply -f -`. It must NOT read stdin: this
    # stub inherits the terminal, and a read here hangs the whole test.
    echo "write-secret $4" >> "$CALLS"
    printf 'apiVersion: v1\nkind: Secret\n'; exit 0 ;;
  "apply -f")
    cat > /dev/null; exit 0 ;;
esac
exit 0
EOS
  chmod +x "$T/bin/oc"
}
mkdir -p "$T/bin"; make_oc
export CALLS="$T/calls"

run() {
  : > "$CALLS"
  env PATH="$T/bin:$PATH" CALLS="$CALLS" \
    STATE_TOKEN="${STATE_TOKEN:-}" STATE_ENDPOINT="${STATE_ENDPOINT:-}" \
    ISSUE_TOKEN="${ISSUE_TOKEN:-}" \
    ROUTE_HOST="${ROUTE_HOST:-usage-logs-redhat-ods-monitoring.apps.example.com}" \
    MODE="$1" bash "$T/rotate.sh" 2>&1 </dev/null
}

DAY=86400
HEALTHY=$(( 28 * DAY ))   # inside a fresh 30-day token, outside the 21-day threshold
AGING=$(( 10 * DAY ))     # inside the 21-day renew threshold
GOOD_ENDPOINT='https://usage-logs-redhat-ods-monitoring.apps.example.com/api/logs/v1/infrastructure'

# --- writer: healthy token is left alone -------------------------------------
STATE_TOKEN=$(mkjwt $HEALTHY) STATE_ENDPOINT= ISSUE_TOKEN=$(mkjwt $(( 30 * DAY ))) \
  out=$(run writer) || true
grep -q 'nothing to do' <<<"$out" && ok "writer: 28 days left is left alone" \
  || bad "writer healthy" "expected a skip, got: $out"
[ ! -s "$CALLS" ] && ok "writer: a skip mints nothing and writes nothing" \
  || bad "writer healthy" "a skip still called: $(tr '\n' ' ' < "$CALLS")"

# --- writer: aging token is rotated ------------------------------------------
STATE_TOKEN=$(mkjwt $AGING) STATE_ENDPOINT= ISSUE_TOKEN=$(mkjwt $(( 30 * DAY ))) \
  out=$(run writer) || true
grep -q 'Rotated' <<<"$out" && ok "writer: 10 days left is rotated" \
  || bad "writer aging" "expected a rotation, got: $out"
grep -q 'create-token usage-logs-writer' "$CALLS" && ok "writer: minted for usage-logs-writer" \
  || bad "writer aging" "did not mint for usage-logs-writer: $(tr '\n' ' ' < "$CALLS")"
grep -q 'write-secret usage-logs-hub-credential' "$CALLS" && ok "writer: wrote usage-logs-hub-credential" \
  || bad "writer aging" "wrote the wrong Secret: $(tr '\n' ' ' < "$CALLS")"

# --- writer: an absent Secret is created -------------------------------------
STATE_TOKEN= STATE_ENDPOINT= ISSUE_TOKEN=$(mkjwt $(( 30 * DAY ))) out=$(run writer) || true
grep -q 'Rotated' <<<"$out" && ok "writer: an absent credential is created" \
  || bad "writer absent" "expected creation, got: $out"

# --- the capped-token guard --------------------------------------------------
STATE_TOKEN= STATE_ENDPOINT= ISSUE_TOKEN=$(mkjwt $(( 1 * DAY ))) out=$(run writer) && rc=0 || rc=$?
[ "${rc:-0}" -ne 0 ] && ok "a capped token fails the run" \
  || bad "cap guard" "expected a non-zero exit, got 0"
grep -q 'service-account-max-token-expiration' <<<"$out" \
  && ok "the cap failure names the API server setting" \
  || bad "cap guard" "message does not point at the cap: $out"
grep -q 'write-secret' "$CALLS" \
  && bad "cap guard" "installed the capped token anyway" \
  || ok "a capped token is never written to the Secret"

# --- reader: endpoint drift forces a rotation even on a healthy token --------
STATE_TOKEN=$(mkjwt $HEALTHY) STATE_ENDPOINT='https://stale.example.com/api/logs/v1/infrastructure' \
  ISSUE_TOKEN=$(mkjwt $(( 30 * DAY ))) out=$(run reader) || true
grep -q 'Rotated' <<<"$out" && ok "reader: a changed Route host forces a rotation" \
  || bad "reader drift" "expected a rotation, got: $out"

# --- reader: healthy token plus matching endpoint is left alone --------------
STATE_TOKEN=$(mkjwt $HEALTHY) STATE_ENDPOINT="$GOOD_ENDPOINT" \
  ISSUE_TOKEN=$(mkjwt $(( 30 * DAY ))) out=$(run reader) || true
grep -q 'nothing to do' <<<"$out" && ok "reader: healthy token and matching endpoint is left alone" \
  || bad "reader healthy" "expected a skip, got: $out"

# --- reader: a missing Route must not blank the credential -------------------
STATE_TOKEN=$(mkjwt $AGING) STATE_ENDPOINT="$GOOD_ENDPOINT" ISSUE_TOKEN=$(mkjwt $(( 30 * DAY ))) \
  ROUTE_HOST=NONE out=$(run reader) && rc=0 || rc=$?
[ "${rc:-0}" -ne 0 ] && ok "reader: no Route host fails instead of writing a bad endpoint" \
  || bad "reader no route" "expected a non-zero exit, got 0"
grep -q 'write-secret' "$CALLS" \
  && bad "reader no route" "rewrote the credential without a Route" \
  || ok "reader: no Route host writes nothing"

# --- the constants must not drift from the install-path hooks ----------------
cm_has() { grep -q "$1" "$MANIFEST"; }
for pair in \
  "usage-logs-writer:$WRITER_HOOK" \
  "usage-logs-hub-credential:$READER_HOOK" \
  "usage-logs-reader:$READER_HOOK" \
  "usage-logs-hub-read-credential:$READER_HOOK"
do
  name="${pair%%:*}"
  cm_has "$name" && ok "constant $name is present in the rotation script" \
    || bad "drift" "$name is in the hooks but not in $MANIFEST"
done
hook_dur=$(sed -n 's/^ *TOKEN_DURATION=\([0-9a-z]*\)$/\1/p' "$WRITER_HOOK" | head -1)
grep -q "TOKEN_DURATION:-${hook_dur}}" "$MANIFEST" \
  && ok "the rotation default matches the hooks' TOKEN_DURATION ($hook_dur)" \
  || bad "drift" "hooks mint $hook_dur but the rotation default differs"

# The CronJob must not be picked up as an Argo hook: it is a scheduled object.
grep -q 'argocd.argoproj.io/hook:' "$MANIFEST" \
  && bad "cronjob" "33- carries a hook annotation; it must be a plain wave-6 resource" \
  || ok "the CronJob is a plain resource, not an Argo hook"

printf '%d/%d ok\n' $((total-fails)) "$total"; [ "$fails" -eq 0 ]
