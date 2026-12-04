# ai-grid-usage-logs

The delivery half of AI Grid MaaS usage logs. Each site's RHOAI collector
forwards usage records off-cluster; this app tells it where to send them and
gives it the credential to do so.

It renders no store, and keeps no copy of the store's settings.
`apps/ai-grid-o11y` owns all of it:

| Owned by `apps/ai-grid-o11y` | Where |
|---|---|
| the LokiStack — name, size, storage class, schemas, 30-day retention, the promoted stream labels | `manifests/lokistack.yaml` |
| the bucket | `manifests/obc-usage-logs-bucket.yaml` |
| the S3 Secret it is translated into | `manifests/job-provision-loki-key.yaml` + `manifests/rbac-provision-loki-key.yaml` |
| the writer identity | `manifests/sa-usage-logs-writer.yaml`, `clusterrole-…`, `clusterrolebinding-…` |
| the reader identity — `get` on the same tenant, for spoke-side consumers that query the store | `manifests/sa-usage-logs-reader.yaml`, `clusterrole-…`, `clusterrolebinding-…` |
| the Perses datasource and dashboard | `manifests/datasource-usage-logs-all.yaml`, `manifests/usage-logs-admin-dashboard.yaml` |

`values.yaml` here deliberately does **not** restate any of those. The chart can
render a store, so the toggles it would need are turned off explicitly —
`lokiStack.enabled`, `ingest.writer.create`, `ingest.reader.create` — while
`objectStorage` is left out altogether, since the chart already defaults
`obc.create` to false. Every other store key is absent too: a second copy would
diverge from that app silently while having no effect on what this app renders.

What this app adds is what that one lacks:

| | |
|---|---|
| `manifests/00-loki-operator.yaml` | The Loki operator. `apps/ai-grid-o11y` renders a LokiStack but ships no Subscription, and on a dedicated hub nothing else installs one — it otherwise arrives with the RHOAI chart's `dependencies.loki`, which a hub running no RHOAI never pulls in. |
| the chart's spoke Policy | Ships the writer token, patches each site's `DSCInitialization` with the exporter configuration, and delivers the read credential — query endpoint, read-only token and the CA bundle that verifies the store Route's certificate — to `redhat-ai-gateway-infra` on every selected site. |
| `manifests/20-hub-template-rbac.yaml` | Lets ACM resolve the Policy's hub templates: the ingest Route in `redhat-ods-monitoring`, both credentials in `ai-grid-policies`, and the default ingress certificate ConfigMap in `openshift-config-managed` the read credential's CA template falls back to. |
| `manifests/30-rbac-provision-usage-logs-tokens.yaml` | The identity both token-provisioning Jobs run as: minting tokens for the two `apps/ai-grid-o11y` ServiceAccounts, reading the store Route, and writing the credentials in `ai-grid-policies`. |
| `manifests/31-job-provision-usage-logs-writer-token.yaml` | Mints the writer token. |
| `manifests/32-job-provision-usage-logs-reader-token.yaml` | Mints the reader token and records the query endpoint. |
| `manifests/33-cronjob-rotate-usage-logs-tokens.yaml` | The clock. A daily CronJob that rotates both credentials when they near expiry, because the Sync hooks above run only when Argo CD syncs. |

The ingest endpoint is an ACM hub template rather than a literal, because it is
the hub's own Route host and differs per fleet. `helm lookup` cannot supply it:
the Argo CD repo-server renders without cluster access.

## Token minting

The chart does not create the tokens, because a ServiceAccount token is not a
declarative object. Two Sync hooks in wave 4 mint them instead —
`manifests/31-job-provision-usage-logs-writer-token.yaml` and
`manifests/32-job-provision-usage-logs-reader-token.yaml` — running as the
ServiceAccount from `manifests/30-rbac-provision-usage-logs-tokens.yaml`.
Their RBAC is applied in wave 3, before the Jobs; the consuming Policy follows
in wave 5. PostSync would deadlock the first sync because the Policy needs
these Secrets to become Healthy.
Both Jobs use `hook-delete-policy: HookSucceeded,BeforeHookCreation`. Argo CD
names a hook once per sync operation and its retries reuse the name, so a
failed Job is deleted and run again on the next retry instead of failing every
retry. For example, the reader's Job fails on a fresh hub when the store Route
is not up within its wait: 10 minutes per pod, about 30 minutes per Job.
ACM reads the Secrets with `fromSecret` and ships `$ocm_encrypted` ciphertext,
so the tokens never appear in a managed cluster's manifest.

Both Jobs are idempotent: they decode the stored token's JWT expiry and do
nothing while more than a week remains and (for the reader) the recorded
endpoint still matches the store Route. Repeated syncs do not rotate a healthy
credential — while expiry, deletion of the Secret, or a Route host change
triggers a re-mint on the next sync. The Policy re-resolves the Secret and
each site picks up the new values, so rotation is the same operation as
creation. The lifetime is 720h (30 days); the cluster's
`--service-account-max-token-expiration` may cap what is actually issued.

The reader Job also records the query endpoint, derived from the store Route's
host because it differs per fleet and the Argo CD repo-server renders without
cluster access. It waits up to ten minutes for the Loki operator to publish
the Route's host rather than failing. The grant is `get` on the infrastructure
tenant only — no `create` — so a leaked reader token exposes usage records but
cannot corrupt them.

The read credential also carries a CA bundle, so the spoke's consumer can
verify the store Route's certificate — without it the query fails with
`x509: certificate signed by unknown authority` on fleets whose Route cert is
not publicly trusted. The CA is not minted by the Job: it is a hub template
re-resolved on every Policy render, taking the Route's `spec.tls.caCertificate`
when the Loki operator set one, otherwise the cluster's default ingress
certificate from the `default-ingress-cert` ConfigMap in
`openshift-config-managed`. That is why CA rotation needs no re-mint — the next
Policy render picks it up — and why the templating ServiceAccount holds a third
Role, in that namespace. Both sources empty fails template resolution and the
Policy reports NonCompliant rather than shipping a silently-absent key.

## Rotation on a clock

The Sync hooks only run when Argo CD syncs this Application, and auto-sync
syncs on drift rather than on a schedule — so a quiet repo means no rotation.
`manifests/33-cronjob-rotate-usage-logs-tokens.yaml` supplies the clock: a
daily CronJob that runs the same mint-or-skip logic for both credentials from
a shared script in a ConfigMap, as the same ServiceAccount, needing no further
RBAC. It re-mints once fewer than 21 days of the 30-day lifetime remain, so
rotation happens about every nine days and a failing run has three weeks of
daily retries behind it. A weekly schedule would tolerate only two consecutive
failures, because a 7-day run grid lands at 30, 23, 16, 9 and 2 days
remaining. A run with nothing to do exits in seconds.

It also refuses to install a token whose *issued* lifetime is already inside
the renew threshold, which is what a low
`--service-account-max-token-expiration` produces: left unchecked that makes
every run re-mint and redeliver to every site, and a cap below the schedule
interval would let the credential lapse between runs.

`tests/token-rotation-test.sh` runs `rotate.sh` out of the ConfigMap against a
stub `oc`, covering all four branches and the constants it shares with the two
hooks. No cluster needed.

**Verified on a live fleet, 2026-12-04.** Forcing the near-expiry branch needs
no deletion: run the CronJob's own `jobTemplate` as a one-off Job with
`RENEW_BEFORE` raised above the deployed token's remaining life.

```sh
# the real near-expiry branch, same script, SA, image and mounts as the clock
oc get cronjob rotate-usage-logs-tokens -n redhat-ods-monitoring -o json \
  | jq '{apiVersion:"batch/v1",kind:"Job",
         metadata:{name:"rotate-now",namespace:"redhat-ods-monitoring"},
         spec:(.spec.jobTemplate.spec
               + {template:(.spec.jobTemplate.spec.template
                   | .spec.containers[0].env=[{name:"RENEW_BEFORE",value:"<above the remaining life>"},
                                              {name:"TOKEN_DURATION",value:"<longer than that>"}])})}' \
  | oc create -f -
```

Both credentials re-minted, ACM redelivered to both sites within **27 s**, and
each site's collector adopted the new token **without a restart** — the
`bearertokenauth` extension watches the file and logs `refresh token` when the
kubelet swaps the projected volume. The Policy stayed `Compliant` throughout,
and an inference two minutes later produced a record in the hub store, readable
with the rotated reader token.

Two traps when checking propagation by hand. The projected `token` symlink
keeps its mount-time mtime forever, so compare the `..data` symlink's target
instead; and the two collector pods sit on different nodes, whose kubelets
swapped 33 seconds apart — one pod still holding the old token is normal skew,
not a stuck rotation.

**The clock is not itself the alarm, and the expiry failure mode is the quiet
one.** `fromSecret` never validates a JWT, so an expired token leaves ACM
resolving the stale value, every Policy Compliant, and each site's collector
getting 401s while the hub store silently stops growing. A CronJob that is
suspended, deleted or never scheduled emits no failures, and nothing in this
app would notice. `oc get jobs -n redhat-ods-monitoring` and the CronJob's
`status.lastSuccessfulTime` are the only local record that rotation ran — which
is why `successfulJobsHistoryLimit` is 3 rather than 0 — and they are a record,
not a signal: nothing reads them.

That alarm is not built on this CronJob's liveness, and could not be. Measured
2026-12-04: `kube_cronjob_*` carries **zero series fleet-wide** in ACM's Thanos,
and the hub contributes exactly one series of its own against twenty per site,
so any hub-side signal needs `observability-metrics-allowlist` extended first.
It measures the **delivered credential's own expiry**, from the site that holds
it, which covers the clock dying, ACM failing to redeliver, and the token simply
lapsing — all with one signal:

| | |
|---|---|
| `../rhoai-prerequisites/hub/16-usage-logs-credential-policy.yaml` | the exporter, Service and ScrapeConfig, delivered to every site |
| `../../charts/ai-grid-o11y/templates/thanos-ruler-usage-logs-rules.yaml` | the `ai-grid-usage-logs-credential` rule group |
| `../../tests/usage-logs-credential-alarm-test.sh` | the seams between the two, which fail silently otherwise |

The rules live in the `thanos-ruler-custom-rules` ConfigMap the existing
usage-log alerts use; a `PrometheusRule` is inert on this fleet.

## Verify

Metadata-only, so the credential is not displayed:

```sh
# the hub credential exists and is non-empty
kubectl get secret usage-logs-hub-credential -n ai-grid-policies \
  -o go-template='{{.metadata.name}} {{.type}} {{len .data.token}} bytes (encoded){{"\n"}}'

# how long the issued token is good for
kubectl get secret usage-logs-hub-credential -n ai-grid-policies \
  -o jsonpath='{.data.token}' | base64 -d | cut -d. -f2 | base64 -d 2>/dev/null | \
  python3 -c 'import json,sys,datetime; print(datetime.datetime.fromtimestamp(json.load(sys.stdin)["exp"], datetime.UTC))'

# the Policy is delivering it
kubectl get policy ai-grid-maas-remote-usage-logs -n ai-grid-policies \
  -o jsonpath='{.status.compliant}{"\n"}'

# rotation is actually running. Until a staleness alarm exists this is the only
# evidence: a lastSuccessfulTime older than a day or two means the clock stopped,
# and the Policy above stays Compliant either way.
kubectl get cronjob rotate-usage-logs-tokens -n redhat-ods-monitoring \
  -o jsonpath='suspend={.spec.suspend} lastSchedule={.status.lastScheduleTime} lastSuccess={.status.lastSuccessfulTime}{"\n"}'

# what the runs decided. A healthy credential logs "nothing to do"; a rotation
# logs "Rotated"; a capped token logs "refusing to install".
kubectl get jobs -n redhat-ods-monitoring | grep rotate-usage-logs-tokens
kubectl logs -n redhat-ods-monitoring job/<newest job from the line above>

# a site received it, and knows where to write
kubectl --context <site> get secret hub-usage-logs-auth -n redhat-ods-monitoring \
  -o jsonpath='{.metadata.name}{"\n"}'
kubectl --context <site> get dsci default-dsci \
  -o jsonpath='{.spec.monitoring.usageLogs.exporters.otlphttp/hub.endpoint}{"\n"}'

# a site's read consumer received the read credential
kubectl --context <site> get secret usage-logs-loki -n redhat-ai-gateway-infra \
  -o go-template='{{.metadata.name}} {{.type}}{{"\n"}}'

# and it can query the hub store with it
ENDPOINT=$(kubectl --context <site> get secret usage-logs-loki -n redhat-ai-gateway-infra \
  -o jsonpath='{.data.LOKI_READ_ENDPOINT}' | base64 -d)
TOKEN=$(kubectl --context <site> get secret usage-logs-loki -n redhat-ai-gateway-infra \
  -o jsonpath='{.data.LOKI_READ_TOKEN}' | base64 -d)

# and the delivered CA verifies the store Route's certificate: any HTTP status
# (even 401) means the TLS handshake succeeded; a certificate error means it did not
kubectl --context <site> get secret usage-logs-loki -n redhat-ai-gateway-infra \
  -o jsonpath='{.data.LOKI_READ_CA}' | base64 -d > /tmp/usage-logs-ca.crt
curl -sS -o /dev/null -w '%{http_code}\n' --cacert /tmp/usage-logs-ca.crt \
  "${ENDPOINT}/loki/api/v1/labels"

curl -sS -o /dev/null -w '%{http_code}\n' -H "Authorization: Bearer $TOKEN" \
  --cacert /tmp/usage-logs-ca.crt "${ENDPOINT}/loki/api/v1/labels"
```

`200` from the labels query means the read path works end to end; `403` means
the token is valid Kubernetes-wise but the reader identity's grant is missing.
A TLS failure without `--cacert` that succeeds with it means the spoke consumer
is not appending the delivered CA to its system trust pool.

A record pushed at a site collector's receiver should arrive in the hub store
with `cluster_name`, `model`, `service_name`, `tenant_name`,
`organization_id`, and `user_id` promoted as stream labels. `user_id` is the
URL-safe Base64 encoding of the JSON array `[identity_issuer, subject]`.

Historical streams keep the labels they had when they were written. Organization
admins retain the existing scoped historical view. The identity labels start
only after the updated MaaS collectors are deployed.
