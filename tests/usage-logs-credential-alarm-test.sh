#!/usr/bin/env bash
# The credential-expiry alarm spans four files that have to agree on names nobody validates at
# runtime, and every disagreement fails the same silent way -- a rule that matches no series is
# indistinguishable from a healthy fleet, which is the exact failure class the alarm exists to
# remove. This asserts the seams:
#
#   rhoai-prerequisites/hub/16-usage-logs-credential-policy.yaml  the exporter, Service, ScrapeConfig
#   charts/ai-grid-o11y/templates/thanos-ruler-usage-logs-rules.yaml  the rules that select on them
#   apps/ai-grid-usage-logs/values.yaml                           the Secret the site is given
#
# It also runs the exporter itself against a real-shaped JWT and the corruptions it has to survive.
set -Eeuo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd); ROOT="$HERE/.."
POLICY="$ROOT/apps/rhoai-prerequisites/hub/16-usage-logs-credential-policy.yaml"
RULES="$ROOT/charts/ai-grid-o11y/templates/thanos-ruler-usage-logs-rules.yaml"
VALUES="$ROOT/apps/ai-grid-usage-logs/values.yaml"
for f in "$POLICY" "$RULES" "$VALUES"; do [ -r "$f" ] || { echo "missing $f" >&2; exit 1; }; done
command -v python3 >/dev/null || { echo "python3 required" >&2; exit 1; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fails=0; total=0
check() { local name=$1; shift; total=$((total+1))
  if "$@"; then printf '   ok   %s\n' "$name"; else printf '   FAIL %s\n' "$name"; fails=$((fails+1)); fi; }

# Everything the checks below compare is pulled out once, by a parser rather than by grep, so a
# field moving in the YAML is a loud failure here instead of a quiet pass.
python3 - "$POLICY" "$RULES" "$VALUES" "$T" <<'PY'
import re, sys, yaml
policy, rules, values, out = sys.argv[1:5]
docs = list(yaml.safe_load_all(open(policy)))
pol = next(d for d in docs if d["kind"] == "Policy")
ots = pol["spec"]["policy-templates"][0]["objectDefinition"]["spec"]["object-templates"]
by = {}
for o in ots:
    by.setdefault(o["objectDefinition"]["kind"], []).append((o["complianceType"], o["objectDefinition"]))
w = {}
w["kinds"] = " ".join(k for k in by)
w["compliance"] = " ".join("%s=%s" % (k, v[0][0]) for k, v in by.items())

src = by["ConfigMap"][0][1]["data"]["exporter.py"]
open(out + "/exporter.py", "w").write(src)
w["metrics"] = " ".join(sorted(set(re.findall(r"ai_grid_usage_logs_credential_[a-z_]+", src))))
w["exporter_port"] = re.search(r'PORT", "(\d+)"', src).group(1)
w["token_path"] = re.search(r'TOKEN_PATH", "([^"]+)"', src).group(1)
w["credential_default"] = re.search(r'CREDENTIAL_NAME", "([^"]+)"', src).group(1)

dep = by["Deployment"][0][1]
c = dep["spec"]["template"]["spec"]["containers"][0]
w["container_port"] = str(c["ports"][0]["containerPort"])
w["port_name"] = c["ports"][0]["name"]
w["image"] = c["image"]
w["probe_ports"] = " ".join(str(c[p]["httpGet"]["port"]) for p in ("livenessProbe", "readinessProbe"))
w["read_only_root"] = str(c["securityContext"]["readOnlyRootFilesystem"])
w["automount"] = str(dep["spec"]["template"]["spec"]["automountServiceAccountToken"])
vols = {v["name"]: v for v in dep["spec"]["template"]["spec"]["volumes"]}
w["secret_name"] = vols["credential"]["secret"]["secretName"]
w["mount_path"] = next(m["mountPath"] for m in c["volumeMounts"] if m["name"] == "credential")
w["dep_namespace"] = dep["metadata"]["namespace"]
w["sa_name"] = dep["spec"]["template"]["spec"]["serviceAccountName"]

svc = by["Service"][0][1]
w["svc_port"] = str(svc["spec"]["ports"][0]["port"])
w["svc_target"] = str(svc["spec"]["ports"][0]["targetPort"])
w["svc_port_name"] = svc["spec"]["ports"][0]["name"]
w["svc_selector"] = yaml.safe_dump(svc["spec"]["selector"], default_flow_style=True).strip()
w["dep_selector"] = yaml.safe_dump(dep["spec"]["selector"]["matchLabels"], default_flow_style=True).strip()
w["svc_name"] = svc["metadata"]["name"]

sc = by["ScrapeConfig"][0][1]
w["sc_label"] = sc["metadata"]["labels"].get("app.kubernetes.io/component", "")
w["sc_scheme"] = sc["spec"]["scheme"]
w["sc_sd_selector"] = sc["spec"]["kubernetesSDConfigs"][0]["selectors"][0]["label"]
w["sc_keep"] = next(r["regex"] for r in sc["spec"]["metricRelabelings"] if r.get("action") == "keep")
w["sc_path"] = next(r["replacement"] for r in sc["spec"]["relabelings"] if r.get("targetLabel") == "ai_grid_collection_path")
w["sc_keep_target"] = next(r["regex"] for r in sc["spec"]["relabelings"]
                           if r.get("action") == "keep" and "__meta_kubernetes_service_name" in (r.get("sourceLabels") or []))

cm = yaml.safe_load(open(rules))
groups = yaml.safe_load(cm["data"]["custom_rules.yaml"])["groups"]
grp = next(g for g in groups if g["name"] == "ai-grid-usage-logs-credential")
exprs = " ".join(r["expr"] for r in grp["rules"])
w["alerts"] = " ".join(r["alert"] for r in grp["rules"])
w["rule_metrics"] = " ".join(sorted(set(re.findall(r"ai_grid_usage_logs_credential_[a-z_]+", exprs))))
w["rule_paths"] = " ".join(sorted(set(re.findall(r'ai_grid_collection_path="([^"]+)"', exprs))))
w["rule_severities"] = " ".join(sorted(set(r["labels"]["severity"] for r in grp["rules"])))
w["has_absent"] = str(any("absent(" in r["expr"] for r in grp["rules"]))
w["soon_threshold"] = (re.search(r"time\(\) < (\d+)", exprs) or re.search(r"(0)", exprs)).group(1)

v = yaml.safe_load(open(values))
sp = v["aiGridO11yHub"]["spokePolicy"]["spoke"] if "aiGridO11yHub" in v else v["spokePolicy"]["spoke"]
w["values_secret"] = sp["credentialSecretName"]
w["values_namespace"] = sp["monitoringNamespace"]

with open(out + "/facts.sh", "w") as f:
    for k, val in w.items():
        f.write("%s='%s'\n" % (k.upper(), val))
PY
. "$T/facts.sh"
echo "metrics:   $METRICS"
echo "selectors: path=$SC_PATH rules=$RULE_PATHS  secret=$SECRET_NAME values=$VALUES_SECRET"

eq() { [ "$1" = "$2" ] || { printf '        %s != %s\n' "$1" "$2" >&2; return 1; }; }

# --- the seams that fail silently ---
check "the rules select exactly the metrics the exporter emits" eq "$RULE_METRICS" "$METRICS"
check "the rules select the ScrapeConfig's collection path" eq "$RULE_PATHS" "$SC_PATH"
check "the ScrapeConfig keeps every metric the exporter emits" bash -c '
  for m in '"$METRICS"'; do printf "%s" "$m" | grep -qE "^('"$SC_KEEP"')$" || { echo "        $m is dropped by the keep regex" >&2; exit 1; }; done'
check "the exporter mounts the Secret the site is actually given" eq "$SECRET_NAME" "$VALUES_SECRET"
check "the exporter runs in the namespace that Secret is delivered to" eq "$DEP_NAMESPACE" "$VALUES_NAMESPACE"
check "the token path is under the credential mount" bash -c '[[ "'"$TOKEN_PATH"'" == "'"$MOUNT_PATH"'"/* ]]'
check "the ScrapeConfig discovers this Service" eq "$SC_SD_SELECTOR" "kubernetes.io/service-name=$SVC_NAME"
check "its keep rule names this Service and port" eq "$SC_KEEP_TARGET" "$SVC_NAME;$SVC_PORT_NAME"
check "the Service targets the container's named port" eq "$SVC_TARGET" "$PORT_NAME"
check "the Service port name is what the ScrapeConfig keeps" eq "$SVC_PORT_NAME" "$PORT_NAME"
check "the Service selector matches the Deployment's" eq "$SVC_SELECTOR" "$DEP_SELECTOR"
check "the container port is the port the exporter binds" eq "$CONTAINER_PORT" "$EXPORTER_PORT"
check "both probes use the named port" eq "$PROBE_PORTS" "$PORT_NAME $PORT_NAME"
# MCOA rewrites HTTP to HTTPS on distribution, which is why this is a Policy and not an addon
# config; HTTPS here would mean the exporter needs TLS it does not have.
check "the scrape stays plain HTTP" eq "$SC_SCHEME" "HTTP"
check "the ScrapeConfig carries the label the PrometheusAgent selects on" eq "$SC_LABEL" "user-workload-metrics-collector"

# --- the alarm's own shape ---
check "there is a watchdog, so silence means something" eq "$HAS_ABSENT" "True"
check "an expiry alert is critical and a warning precedes it" bash -c '[ "'"$RULE_SEVERITIES"'" = "critical warning" ]'
# Rotation re-mints at 21 days remaining. A warning threshold at or above that would fire on every
# healthy fleet; one far below it leaves no time to act.
check "the early warning sits inside the 21-day rotation threshold" bash -c '[ '"$SOON_THRESHOLD"' -lt 1814400 ] && [ '"$SOON_THRESHOLD"' -ge 172800 ]'
check "the exporter holds no API token" eq "$AUTOMOUNT" "False"
check "its root filesystem is read-only" eq "$READ_ONLY_ROOT" "True"
check "a pinned digest has not crept into the image" bash -c '[[ "'"$IMAGE"'" != *@sha256:* ]]'
check "the Deployment's object-template merges rather than replaces" bash -c '
  echo "'"$COMPLIANCE"'" | tr " " "\n" | grep -q "^Deployment=musthave$"'
check "the ScrapeConfig's object-template is authoritative" bash -c '
  echo "'"$COMPLIANCE"'" | tr " " "\n" | grep -q "^ScrapeConfig=mustonlyhave$"'

# --- the exporter, run for real ---
mk() { # exp iat -> a JWT with that payload, base64url, unpadded
  python3 -I -c '
import base64, json, sys
p = json.dumps({"exp": int(sys.argv[1]), "iat": int(sys.argv[2]),
                "sub": "system:serviceaccount:redhat-ods-monitoring:usage-logs-writer"}).encode()
print("h." + base64.urlsafe_b64encode(p).decode().rstrip("=") + ".s")' "$1" "$2"; }
now=$(date +%s)
mk $(( now + 2592000 )) "$now" > "$T/good.token"
base64 -w0 "$T/good.token" > "$T/double.token"     # the documented double-encoding corruption
printf 'not-a-jwt' > "$T/corrupt.token"
: > "$T/empty.token"
value() { # file metric -> the sample's value, or empty
  TOKEN_PATH="$T/$1" python3 -I -c '
import importlib.util, sys
s = importlib.util.spec_from_file_location("e", sys.argv[1])
m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
for line in m.render().splitlines():
    if line.startswith(sys.argv[2] + "{"): print(line.rsplit(" ", 1)[1]); break
' "$T/exporter.py" "$2"; }
check "a real token reports readable=1" eq "$(value good.token ai_grid_usage_logs_credential_readable)" 1
check "a real token reports its exp" eq "$(value good.token ai_grid_usage_logs_credential_expiry_timestamp_seconds)" "$(( now + 2592000 ))"
check "a real token reports its iat" eq "$(value good.token ai_grid_usage_logs_credential_issued_timestamp_seconds)" "$now"
for bad in double corrupt empty missing; do
  check "a $bad token reports readable=0" eq "$(value $bad.token ai_grid_usage_logs_credential_readable)" 0
  check "a $bad token publishes no expiry to alert on" eq "$(value $bad.token ai_grid_usage_logs_credential_expiry_timestamp_seconds)" ""
done
# The token value must never leave the pod.
check "no rendering contains the token itself" bash -c '
  TOKEN_PATH="'"$T"'/good.token" python3 -I -c "
import importlib.util, sys
s = importlib.util.spec_from_file_location(\"e\", sys.argv[1])
m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
body = m.render()
tok = open(sys.argv[2]).read().strip()
sys.exit(1 if (tok in body or tok.split(\".\")[1] in body) else 0)
" "'"$T"'/exporter.py" "'"$T"'/good.token"'

echo
if [ "$fails" -gt 0 ]; then echo "$fails of $total checks failed"; exit 1; fi
echo "all $total checks passed"
