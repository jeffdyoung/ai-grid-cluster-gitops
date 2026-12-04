#!/usr/bin/env bash
# The usage-log token rotation lives in three places that have to agree:
# 31-job-provision-usage-logs-writer-token.yaml and 32-...-reader-token.yaml mint
# on the install path, and 33-cronjob-rotate-usage-logs-tokens.yaml re-mints on a
# clock. They deliberately carry different renew thresholds -- one week on the
# hooks, 21 days on the clock -- so "they agree" is a set of invariants, not
# string equality, and that is what this asserts.
#
# It also runs the real rotate.sh out of the CronJob's ConfigMap against a stub
# oc, so the three branches that matter are exercised without a cluster: skip a
# healthy credential, re-mint one inside the threshold, and refuse to install a
# token whose issued lifetime is already inside the threshold.
set -Eeuo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd); ROOT="$HERE/.."
M="$ROOT/apps/ai-grid-usage-logs/manifests"
CJ="$M/33-cronjob-rotate-usage-logs-tokens.yaml"
HOOK_W="$M/31-job-provision-usage-logs-writer-token.yaml"
HOOK_R="$M/32-job-provision-usage-logs-reader-token.yaml"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT; mkdir -p "$T/bin"
fails=0; total=0
check() { local name=$1; shift; total=$((total+1))
  if "$@"; then printf '   ok   %s\n' "$name"; else printf '   FAIL %s\n' "$name"; fails=$((fails+1)); fi; }
eq() { [ "$1" = "$2" ] || { printf '        %s != %s\n' "$1" "$2" >&2; return 1; }; }
lt() { [ "$1" -lt "$2" ] || { printf '        %s is not < %s\n' "$1" "$2" >&2; return 1; }; }
ge() { [ "$1" -ge "$2" ] || { printf '        %s is not >= %s\n' "$1" "$2" >&2; return 1; }; }

# ---- the constants, read straight out of the manifests ----------------------
# 33- holds them as overridable defaults, the hooks as plain assignments.
dur_cj=$(sed -n 's/.*TOKEN_DURATION:-\([0-9]*h\)}.*/\1/p' "$CJ" | head -1)
dur_w=$(sed -n 's/^ *TOKEN_DURATION=\([0-9]*h\) *$/\1/p' "$HOOK_W" | head -1)
dur_r=$(sed -n 's/^ *TOKEN_DURATION=\([0-9]*h\) *$/\1/p' "$HOOK_R" | head -1)
renew_cj=$(sed -n 's/.*RENEW_BEFORE:-\([0-9]*\)}.*/\1/p' "$CJ" | head -1)
# The hooks inline their threshold as "now + N seconds".
renew_w=$(sed -n 's/.*date +%s) + \([0-9]*\) )).*/\1/p' "$HOOK_W" | head -1)
renew_r=$(sed -n 's/.*date +%s) + \([0-9]*\) )).*/\1/p' "$HOOK_R" | head -1)
schedule=$(sed -n 's/^ *schedule: "\(.*\)"$/\1/p' "$CJ" | head -1)
for v in dur_cj dur_w dur_r renew_cj renew_w renew_r schedule; do
  [ -n "${!v}" ] || { echo "could not read $v from the manifests -- the test's own parsing has drifted" >&2; exit 1; }
done
dur_s=$(( ${dur_cj%h} * 3600 ))

echo "constants: duration=$dur_cj (${dur_s}s)  renew: clock=${renew_cj}s hooks=${renew_w}s/${renew_r}s  schedule='$schedule'"
check "the clock and both hooks mint the same lifetime" eq "$dur_cj:$dur_w" "$dur_cj:$dur_r"
check "both hooks use the same renew threshold" eq "$renew_w" "$renew_r"
# A threshold at or above the lifetime makes every run re-mint -- or, once the
# cap guard is reached, makes every run fail. Either way rotation is broken.
check "the clock's threshold is inside the lifetime" lt "$renew_cj" "$dur_s"
check "the hooks' threshold is inside the lifetime" lt "$renew_w" "$dur_s"
# The clock is what rotation actually depends on, so it must notice first.
check "the clock renews before the hooks would" ge "$renew_cj" "$renew_w"
# A daily schedule and a 21-day threshold give a failing run three weeks of
# retries. Fewer than two full intervals of margin and one failure loses the
# credential.
check "the threshold leaves room for repeated daily retries" ge "$renew_cj" 172800
check "the schedule is daily" eq "$(awk '{print NF}' <<<"$schedule")/$(awk '{print $3,$4,$5}' <<<"$schedule")" "5/* * *"

# ---- the identities and secret names agree ----------------------------------
for pair in "usage-logs-writer:usage-logs-hub-credential:$HOOK_W" \
            "usage-logs-reader:usage-logs-hub-read-credential:$HOOK_R"; do
  IFS=: read -r sa secret hook <<<"$pair"
  check "$sa is named in the clock" grep -q "SA_NAME=$sa\$" "$CJ"
  check "$secret is named in the clock" grep -q "SECRET_NAME=$secret\$" "$CJ"
  check "$sa is named in its hook" grep -q "$sa" "$hook"
  check "$secret is named in its hook" grep -q "$secret" "$hook"
done
# The Role that both run as only permits these two ServiceAccounts, so a third
# SA_NAME would fail at runtime with a 403 and nothing else would notice.
rbac="$M/30-rbac-provision-usage-logs-tokens.yaml"
check "the clock mints no SA the provisioner Role does not allow" bash -c '
  for sa in $(sed -n "s/^ *SA_NAME=\(.*\)$/\1/p" "'"$CJ"'"); do
    grep -q "\"\?$sa\"\?" "'"$rbac"'" || { echo "        $sa is not in the provisioner Role" >&2; exit 1; }
  done'

# ---- the minter's grants stay scoped ----------------------------------------
# resourceNames restricts every verb that names an existing object, `create` excepted. Leaving
# update/patch unpinned let this identity overwrite any Secret in ai-grid-policies, including other
# policies' credentials -- measured ALLOWED by SubjectAccessReview before the rules were split.
check "update and patch on Secrets are pinned to the two credentials" python3 -I -c '
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d and d.get("kind") == "Role"]
role = next(d for d in docs if d["metadata"]["namespace"] == "ai-grid-policies")
wide = [r for r in role["rules"] if "secrets" in r["resources"]
        and not r.get("resourceNames") and set(r["verbs"]) - {"create"}]
for r in wide:
    sys.stderr.write("        unpinned on Secrets: %s\n" % sorted(set(r["verbs"]) - {"create"}))
sys.exit(1 if wide else 0)
' "$rbac"
# A credential this identity cannot delete is one a compromised Job cannot make disappear -- and
# deletion is the one change the Policy would report loudly, so it is also the one it never needs.
check "the minter holds no delete anywhere" bash -c '! grep -q "delete" "'"$rbac"'"'

# ---- the real rotate.sh, against a stub oc ----------------------------------
# Dedent the ConfigMap's rotate.sh block (4 spaces under "    rotate.sh: |").
awk '/^  rotate\.sh: \|$/{f=1;next} f{ if ($0 ~ /^    / || $0 ~ /^$/) {sub(/^    /,""); print} else exit }' \
  "$CJ" > "$T/rotate.sh"
# An empty extraction would make every behaviour check below pass vacuously.
[ -s "$T/rotate.sh" ] || { echo "rotate.sh came out empty -- the ConfigMap's indentation moved" >&2; exit 1; }
chmod 700 "$T/rotate.sh"
check "rotate.sh extracted and parses" bash -n "$T/rotate.sh"

# A JWT whose payload is just {"exp":N}. Only the payload is ever read.
jwt() { printf 'h.%s.s' "$(printf '{"exp":%d}' "$1" | base64 -w0 | tr '+/' '-_' | tr -d '=')"; }
cat > "$T/bin/oc" <<'END_STUB'
#!/usr/bin/env bash
# STUB_STORED_EXP: epoch expiry of the token already in the Secret, empty for none.
# STUB_ISSUE_SECONDS: lifetime `oc create token` pretends to issue.
# STUB_ENDPOINT: what the stored read credential records.
printf '%s\n' "$*" >> "$STUB_LOG"
b64url() { printf '{"exp":%d}' "$1" | base64 -w0 | tr '+/' '-_' | tr -d '='; }
case "$*" in
  *"get secret"*"jsonpath={.data.token}"*)
    [ -n "${STUB_STORED_EXP:-}" ] || exit 1
    printf 'h.%s.s' "$(b64url "$STUB_STORED_EXP")" | base64 -w0 ;;
  *"get secret"*"jsonpath={.data.endpoint}"*)
    printf '%s' "${STUB_ENDPOINT:-}" | base64 -w0 ;;
  # :- would substitute the default for an explicitly empty host, which is the
  # case the no-Route check needs.
  *"get route"*) printf '%s' "${STUB_ROUTE_HOST-usage-logs.apps.example.com}" ;;
  *"create token"*) printf 'h.%s.s\n' "$(b64url "$(( $(date +%s) + ${STUB_ISSUE_SECONDS:-2592000} ))")" ;;
  *"create secret"*) printf 'kind: Secret\n' ;;
  "apply -f -") cat >/dev/null ;;
esac
exit 0
END_STUB
chmod 700 "$T/bin/oc"
run() { # MODE log [ENV=VAL ...] -> exit code in $rc, output in $out
  local mode=$1 log=$2; shift 2; : > "$log"
  set +e
  out=$(env -i PATH="$T/bin:/usr/bin:/bin" STUB_LOG="$log" MODE="$mode" "$@" bash "$T/rotate.sh" 2>&1)
  rc=$?
  set -e
}
now=$(date +%s)
wrote() { grep -q '^apply -f -$' "$1"; }

# Healthy: more than the threshold left, so nothing is minted or applied.
run writer "$T/skip.log" STUB_STORED_EXP=$(( now + renew_cj + 86400 ))
check "a healthy credential is skipped" eq "$rc" 0
check "a healthy credential is not re-minted" bash -c '! grep -q "create token" "'"$T/skip.log"'"'
check "a healthy credential is not re-applied" bash -c '! grep -q "^apply -f -$" "'"$T/skip.log"'"'
check "the skip says why" bash -c 'grep -q "nothing to do" <<<"'"$out"'"'

# Inside the threshold: mint and apply.
run writer "$T/rotate.log" STUB_STORED_EXP=$(( now + renew_cj - 3600 )) STUB_ISSUE_SECONDS="$dur_s"
check "a credential inside the threshold is rotated" eq "$rc" 0
check "the rotation minted a token" grep -q "create token" "$T/rotate.log"
check "the rotation applied the Secret" wrote "$T/rotate.log"

# No Secret at all -- the documented way to force a re-mint.
run writer "$T/missing.log" STUB_ISSUE_SECONDS="$dur_s"
check "a missing Secret is re-minted" eq "$rc" 0
check "the re-mint applied the Secret" wrote "$T/missing.log"

# A capped lifetime: the issued token is already inside the threshold. Must
# refuse, because installing it makes every later run re-mint and redeliver.
run writer "$T/capped.log" STUB_STORED_EXP=$(( now + renew_cj - 3600 )) STUB_ISSUE_SECONDS=$(( renew_cj - 60 ))
check "a capped token is refused" bash -c '[ "'"$rc"'" -ne 0 ]'
check "the refusal writes nothing" bash -c '! grep -q "^apply -f -$" "'"$T/capped.log"'"'
check "the refusal names the cap" bash -c 'grep -q "service-account-max-token-expiration" <<<"'"$out"'"'

# The reader half additionally re-mints when the recorded endpoint has moved,
# because the spoke consumer appends Loki's API paths to it.
tenant_root="https://${STUB_ROUTE_HOST:-usage-logs.apps.example.com}/api/logs/v1/infrastructure"
run reader "$T/ep-same.log" STUB_STORED_EXP=$(( now + renew_cj + 86400 )) STUB_ENDPOINT="$tenant_root"
check "an unchanged endpoint is left alone" bash -c '! grep -q "^apply -f -$" "'"$T/ep-same.log"'"'
run reader "$T/ep-moved.log" STUB_STORED_EXP=$(( now + renew_cj + 86400 )) \
  STUB_ENDPOINT="https://moved.example.com/api/logs/v1/infrastructure" STUB_ISSUE_SECONDS="$dur_s"
check "a moved endpoint forces a re-mint" wrote "$T/ep-moved.log"
# A Route with no host must stop the run rather than write a broken endpoint.
run reader "$T/no-route.log" STUB_STORED_EXP=$(( now + renew_cj - 3600 )) STUB_ROUTE_HOST=""
check "no Route host refuses to rewrite the read credential" bash -c '[ "'"$rc"'" -ne 0 ]'
check "no Route host writes nothing" bash -c '! grep -q "^apply -f -$" "'"$T/no-route.log"'"'

echo
if [ "$fails" -gt 0 ]; then echo "$fails of $total checks failed"; exit 1; fi
echo "all $total checks passed"
