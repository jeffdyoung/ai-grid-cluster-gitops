# ACM managed-cluster onboarding

This directory documents the recommended way to import an existing OpenShift
cluster into ACM without putting cluster-specific data in this repository.

## Recommendation

Use a one-time, parameterized import for the initial cluster
registration. After ACM accepts the cluster, the existing GitOps resources
discover it dynamically:

1. `../../../apps/acm-models/hub/gitops-cluster.yaml` selects every cluster in
   the reserved `global` cluster set and registers it with Argo CD.
2. The repository's ApplicationSets generate applications for each registered
   cluster. RHOAI, the provider gateway and the MaaS database replica wait for
   the `ai-grid/enabled=true` label:

   ```bash
   oc label managedcluster <name> ai-grid/enabled=true
   ```

   Give it a role too: `ingress` (MaaS, no models), `inference` (models, no
   MaaS) or `combined`. Without a role nothing is installed. See
   `apps/ai-grid-spokes/README.md`.

   ```bash
   oc label managedcluster <name> ai-grid/role=inference
   ```

   Peers reach the provider gateway through the site's router, which the
   gateway's NetworkPolicy admits whether the router runs on the cluster network
   or on the host network (OVN-Kubernetes expands the ingress policy group to
   the nodes' management addresses). Only a site whose gateway sees peers as node
   machine addresses declares that network (IPv4 CIDR, `_` for `/`, prefix 1
   to 32), before the role label on a new site and before upgrading an existing
   one. To see what the gateway receives, dump the OVN conntrack entries for
   its pod address on the node that runs it (`ovs-appctl dpctl/dump-conntrack`
   in that node's ovnkube-node pod).

   ```bash
   oc label managedcluster <name> ai-grid/machine-network=192.0.2.0_24

   A site without a load-balancer provider also declares an L2 range for
   MetalLB (see `apps/metallb/README.md`); sites that have one skip this:

   ```bash
   oc label managedcluster <name> ai-grid/metallb-pool=192.0.2.10-192.0.2.50
   ```

   Then add AI projects and models: see [AI project onboarding](../ai-project-onboarding/README.md).

No `ManagedCluster`, join token, kubeconfig, API URL, or cluster name needs to
be committed to this repository. No values file per site either, beyond the
optional overrides a few apps accept (`apps/rhoai`, `apps/metallb`). The grid
operator derives the gateways' routing from the models each site publishes, so
one values file serves every site. A file named values-<cluster>.yaml is read
as an override when present.

## What the site must provide

- If the platform ships and owns `openshift-operators-redhat`, the Loki operator's
  namespace (managed OpenShift such as OSD or ROSA), label the ManagedCluster
  `ai-grid/platform-namespaces=true` before the role is set, and label existing
  managed-OpenShift clusters before upgrading to this revision; the rhoai chart
  then leaves that namespace alone. A self-managed cluster, hub or spoke, keeps
  the default and the chart creates it. `redhat-ods-operator` is owned by the
  prerequisites policy on every site and is not affected by this label.

- If the cluster already runs the cert-manager Operator for Red Hat OpenShift
  (a CSV `cert-manager-operator.v*` in any namespace:
  `oc get csv -A | grep cert-manager-operator`), label the ManagedCluster
  `ai-grid/platform-cert-manager=true` before the role is set.
  Without the label the rhoai chart installs its own copy of that operator
  (`dependencies.certManager.enabled: auto`): the namespace
  `cert-manager-operator`, OperatorGroup `openshift-cert-manager-operator` and
  Subscription `openshift-cert-manager-operator`. If the platform's
  OperatorGroup there has another name, the namespace then holds two, and OLM
  fails the operator's CSV with `TooManyOperatorGroups`. If the platform's
  operator runs in another namespace, OLM refuses the chart's second copy
  instead. With the label the chart renders none of the three and the site
  keeps the platform's operator, which must then provide what KServe and AI
  Gateway need from cert-manager.
  `apps/rhoai/tests/platform-cert-manager-test.sh` checks that the label
  removes only those three objects.

  ```bash
  oc label managedcluster <name> ai-grid/platform-cert-manager=true
  ```

  To turn it off later, set the label to `false` rather than removing it: ACM
  copies ManagedCluster labels onto Argo CD's cluster Secret but never removes
  one, so a removed label keeps applying. Set it to `false` only after the
  platform's operator is gone: with `false` the chart renders its namespace,
  OperatorGroup and Subscription again, and on a cluster that still runs the
  platform's operator the same conflict returns.

  A site that already joined without the label is managed by the rhoai
  Application, which has taken over the platform's namespace and Subscription
  because they carry the chart's names. Labelling it makes Argo CD prune all
  three, and pruning the namespace removes the platform's operator. Protect the
  two first, on the site, then label it on the hub.

  > **Not yet run on a cluster.** This switch follows Argo CD's documented
  > prune behaviour, but nobody has run it on a site yet. Dry-run it on a
  > throwaway site first: a mistake prunes the platform's cert-manager
  > Operator.

  ```bash
  oc annotate namespace cert-manager-operator \
    argocd.argoproj.io/sync-options=Prune=false
  oc -n cert-manager-operator annotate subscription.operators.coreos.com \
    openshift-cert-manager-operator argocd.argoproj.io/sync-options=Prune=false
  # on the hub:
  oc label managedcluster <name> ai-grid/platform-cert-manager=true
  ```

  Argo CD then prunes only the chart's OperatorGroup, and the CSV recovers
  (`oc -n cert-manager-operator get operatorgroup,csv`). It skips the two
  annotated objects ("ignored (no prune)") and keeps the Application
  OutOfSync until they no longer carry its tracking: remove the
  `argocd.argoproj.io/tracking-id` annotation, or the
  `app.kubernetes.io/instance` label under label tracking, from each object you
  annotated.

  While the rhoai Application managed the platform's Subscription, Argo CD
  kept it at the chart's spec: channel `stable-v1`, `installPlanApproval:
  Automatic`, source `redhat-operators`. The switch leaves those values in
  place. If the platform used others, set them back afterwards
  (`oc -n cert-manager-operator get subscription.operators.coreos.com
  openshift-cert-manager-operator -o yaml`).

  A platform OperatorGroup that already has the chart's name causes no OLM
  conflict, but the rhoai Application takes it over too, with the namespace
  and Subscription. A later render that stops producing them, such as a chart
  update that no longer installs cert-manager, then prunes the platform's
  operator. Label such a site as well, with the steps above plus one more
  annotation before you label it, or Argo CD prunes the only OperatorGroup:

  ```bash
  oc -n cert-manager-operator annotate operatorgroup \
    openshift-cert-manager-operator argocd.argoproj.io/sync-options=Prune=false
  ```

- On managed OpenShift (OSD, ROSA), hub or spoke: the namespaces
  `redhat-ai-grid` and `redhat-ods-operator`, created by a cluster
  administrator before you set the role. The platform's admission webhook
  `namespace-validation.managed.openshift.io` refuses `redhat-*` namespaces
  from the ACM policy, so until they exist the `rhoai-prerequisites` policy
  reports `rhoai-namespaces` NonCompliant. As that administrator:

  ```bash
  oc create namespace redhat-ai-grid
  oc create namespace redhat-ods-operator
  ```

  The policy then reports Compliant and manages them from there.

- A default StorageClass. RHOAI monitoring claims 20Gi for metrics and 10Gi for
  traces on every site. An ingress or combined site claims 20Gi for its MaaS
  database replica. The sample models pull weights at start and claim nothing.
- Submariner gateway nodes. Every managed cluster gets the add-on with two
  gateways and Globalnet. Provide at least two pure worker Nodes on each cluster,
  the hub included. This is a capacity requirement, not a label to apply: the
  add-on labels the Nodes `submariner.io/gateway=true` itself, as many as
  `gatewayConfig.gateways` asks for. Confirm it rather than assuming it, because
  nothing else reports a shortfall:

  ```bash
  oc -n <cluster> get submarinerconfig submariner \
    -o jsonpath='{range .status.conditions[?(@.type=="SubmarinerGatewaysLabeled")]}{.status} {.message}{end}'
  ```

  Label two workers by hand only if that reads False once the add-on is
  installed. Over Submariner the site reaches the hub's enrollment service and
  the MaaS database primary.
- A default router the other sites can reach. Peers dial the provider gateway
  through it on 443 with TLS passthrough.
- DNS that returns valid AAAA records for the router's wildcard names, or
  NOERROR with an empty answer (NODATA) when the name has no IPv6 address, never
  NXDOMAIN for AAAA while A exists. The grid operator is a static musl binary;
  musl's resolver fails the whole lookup when either parallel query returns
  NXDOMAIN, while glibc clients (curl in the same pod) still connect, so an
  A-only DNS configuration that incorrectly answers AAAA with NXDOMAIN (A-only
  itself is fine: answer NODATA) leaves every GridSite Connecting. Check with
  `dig AAAA router-default.apps.<cluster>.<domain>`.
- Capacity for the sample models: three replicas of 1 CPU and 10Gi memory. A
  GPU model needs GPU nodes and the NVIDIA operator, which this repository does
  not install.
- No registry setup. Policies deliver the pull Secrets and the image mirror.

## Trusting the MaaS home's ingress CA

Two clients on a MaaS site perform OpenID discovery against the MaaS home's
Keycloak Route: Authorino, and the Tenant Admin Console's authentication proxy.
Neither trusts a privately signed ingress certificate through the system store,
so `rhoai-ingress-clusters` delivers the home's default ingress CA to every
ingress or combined site. Nothing is run by hand, and `proxy/cluster` is not
changed.

The Policy reads the CA on the hub:

- When the hub is the MaaS home, from its own
  `openshift-config-managed/default-ingress-cert`, once its Keycloak Route
  exists.
- When MaaS's shared state is on a cluster labelled
  `ai-grid/external-services=true`, from the same ConfigMap on that cluster,
  through the `external-services-ingress-ca` ManagedClusterView that
  `apps/external-services` creates in the cluster's hub namespace. ACM
  refreshes it every five minutes, so a renewed CA follows on its own.

It writes the CA to two places:

- `kuadrant-system/home-keycloak-ca`, under the key `home-keycloak-ca.crt`. The
  role values project that ConfigMap directly into Authorino, and the Policy
  adds it to the Authorino CR's volume contract so the operator and Argo CD
  agree. The key is separate from `odh-trusted-ca-bundle`'s `ca-bundle.crt`
  because both ConfigMaps project into the same directory: a shared key would
  replace the system bundle, and a Keycloak Route with a publicly signed
  certificate would then fail OIDC discovery.
- `default-dsci.spec.trustedCABundle.customCABundle`, appended so existing
  custom roots stay. RHOAI publishes the bundle as `odh-ca-bundle.crt` in every
  `odh-trusted-ca-bundle`, and the portal controller rolls the TAC proxy when
  it changes. RHOAI's trusted CA management must be `Managed`. On ingress and
  combined sites the `rhoai` ApplicationSet leaves this field to the Policy, so
  Helm changes to it do not apply there. A CA rotation appends the new bundle;
  retire old roots explicitly after the transition.

Until a CA is available (the hub's Keycloak Route or the view's result is not
there yet), the Policy creates an empty `home-keycloak-ca` placeholder, which
keeps Authorino's volume contract valid, and leaves the DSCI alone. Its lookups
are watched, so it delivers the CA as soon as one appears. A publicly signed
Keycloak certificate needs nothing; the extra root is harmless.

A site that needs more CA ConfigMaps for Authorino lists the complete set in
`apps/rhoai/values-<cluster>.yaml` under
`dependencies.rhcl.config.authorinoTrustedCA.configMaps`. The chart patches only
its named Authorino volume and leaves other Deployment volumes intact.

Sites that earlier ran the removed `trust-external-services-ca.sh` keep the
`openshift-config/custom-ca` bundle it named in `proxy/cluster`; leave it in
place. The script merged the site's existing roots into that bundle, so it may
also hold CAs that registries, the cluster proxy or workloads rely on. To drop
only the home's CA, an administrator removes that certificate from
`custom-ca`'s `ca-bundle.crt` and keeps every other certificate. Do not clear
`proxy/cluster.spec.trustedCA` or delete the ConfigMap unless it holds nothing
else.

## Prerequisites

- Access to an ACM hub cluster and the target managed cluster in one
  kubeconfig.
- `kubectl` and `jq` installed locally. Upstream OCM hubs also require
  `clusteradm`; ACM/MCE imports do not use it.
- Permission to inspect the hub's MCE CRD, create the runtime cluster identity,
  and read its generated import Secret, plus permission to install the generated
  resources on the target cluster.
- A short, stable cluster name that follows DNS-1123 label rules. Avoid using
  a kubeconfig context or infrastructure hostname as the ACM cluster name.
- Enough capacity on the target cluster for the applications that the
  ApplicationSets deploy there.

## Check hub readiness

ACM installation continues after bootstrap. Check registration prerequisites manually;
`READY` does not verify MultiClusterHub completion or Argo cluster registration:

```sh
docs/acm/cluster-onboarding/check-hub-ready.sh --hub-context "$HUB_CONTEXT"
```

## Import a cluster

Set the runtime inputs in your shell. For example:

```sh
export HUB_CONTEXT='<existing-hub-kubeconfig-context>'
export SPOKE_CONTEXT='<target-cluster-kubeconfig-context>'
export CLUSTER_NAME='<stable-acm-cluster-name>'
```

Preview and run the import:

```sh
docs/acm/cluster-onboarding/import-managed-cluster.sh \
  --hub-context "$HUB_CONTEXT" \
  --spoke-context "$SPOKE_CONTEXT" \
  --cluster-name "$CLUSTER_NAME"
```

After reviewing the summary, rerun the command with `--yes`. The script:

1. Validates that both kubeconfig contexts exist and the cluster name is
   DNS-1123 compliant.
2. Detects ACM/MCE through the hub's
   `multiclusterengines.multicluster.openshift.io` CRD. Discovery or
   `ManagedCluster` access errors stop the import; they never trigger a fallback.
3. Reuses an existing `ManagedCluster`. A joined cluster is not bootstrapped
   again; an unfinished ACM import can be retried.
4. On ACM/MCE, creates the accepted `ManagedCluster` when absent, then waits
   for the import controller's `${CLUSTER_NAME}-import` Secret. It does not
   create the cluster Namespace: ACM's import controller creates and labels
   `${CLUSTER_NAME}` itself, and deletes a cluster-labelled namespace that has
   no `ManagedCluster` yet.
   It applies the generated `crds.yaml`, waits for the CRDs to be established,
   and applies `import.yaml` to the selected spoke. Existing unjoined imports
   are accepted if necessary and resume by reapplying that same generated bundle.
5. On upstream OCM, uses the existing `clusteradm` join/token/accept flow.
6. Waits for the `ManagedClusterJoined` condition.
7. Enables the `application-manager` add-on required by this repository's
   legacy `GitOpsCluster` integration.
8. Waits for the add-on to become Available and for Argo CD's cluster secret
   to be created.

The ACM path follows the [MCE manual import procedure](https://stolostron.github.io/mce-docs/import_cli.html#importing-with-manual-command).
The hub chooses the operator image and namespace in its generated bundle. Do
not use upstream `clusteradm join` to bootstrap an ACM-managed cluster: it can
leave an upstream operator in `open-cluster-management` after ACM installs its
own operator in `open-cluster-management-agent`. Their shared ClusterRoleBinding
then points to ACM's ServiceAccount, and the leftover bootstrap pod loses its
permissions and crash-loops.

The script never falls back to `clusteradm` if an ACM import Secret is missing,
incomplete or unreadable. It waits up to 60 polls (five seconds apart, with
15-second request timeouts) for both bundle entries, then fails for a safe retry.
It does not remove leftovers from older imports or alter the active Klusterlet
and its shared RBAC during cleanup. An already joined cluster with a leftover
bootstrap Deployment needs a separate, scoped cleanup after verifying which
operator is active.

The script creates no `KlusterletAddonConfig`, so ACM installs no Search
collector by itself. The hub's `search-collector` policy
(`apps/acm/manifests/search`) adds it to every managed cluster but the hub
within a minute of the import, so ACM Search indexes the new cluster. A cluster
imported with a `KlusterletAddonConfig` keeps whatever that config says.

The script is safe to rerun after a partial import. If the cluster is already
accepted and joined, it performs no registration changes and verifies the
joined condition and the existing GitOps registration.

Only the upstream OCM path requests a short-lived join token. It discovers
`agent-registration-bootstrap` or accepts `--registration-sa-namespace` for a
custom namespace; `--use-bootstrap-token` selects clusteradm's bootstrap-token
flow. ACM gets its bootstrap credentials from the generated import bundle.

For an upstream OCM hub behind a load balancer or NAT where the public
`cluster-info` endpoint is not usable, add `--force-internal-endpoint-lookup`.
These token and endpoint-lookup options are rejected on ACM/MCE hubs; remove
any inherited `REGISTRATION_SA_NAMESPACE` setting when using the ACM path.

Run the local import regression checks without connecting to a cluster:

```sh
python3 tests/import-managed-cluster-test.py
```

## Verify GitOps discovery

After the script succeeds, check the hub:

```sh
kubectl --context "$HUB_CONTEXT" get managedclusters
kubectl --context "$HUB_CONTEXT" -n openshift-gitops get placementdecisions
kubectl --context "$HUB_CONTEXT" -n openshift-gitops get applications
kubectl --context "$HUB_CONTEXT" -n "$CLUSTER_NAME" get managedclusteraddon search-collector
```

The new cluster appears in the acm-models-gitops-cluster placement decision.
Its `search-collector` add-on reports Available.
The role placements then generate its applications: rhoai for every role,
grid-provider-gateway and the sample model for inference and combined, maas-db
for ingress and combined. Application names carry the cluster name.

On the site, once the applications are Synced and Healthy:

```sh
oc get inferenceproviders
oc -n redhat-ai-grid get configmap grid-serving-grid-grid-gateway -o jsonpath='{.data.dial\.json}'
```

Each model's InferenceProvider is Available. The dial file lists each local
model with the serving gateway address on 443, a base path and a credential.

## Security and repeatability

- Do not commit kubeconfig contexts, cluster names, API URLs, or join tokens.
- Treat the generated import bundle and join tokens as credentials. The ACM
  bundle includes bootstrap credentials and can include image-pull credentials;
  the script decodes it in memory and passes it to `kubectl` on stdin, without
  writing it to disk or passing it as a command-line argument. Do not run the
  script with shell tracing or capture its credential-bearing input streams.
- On upstream OCM, `clusteradm join` accepts the token as a command-line
  argument, so it can be visible in the local process list while that command
  runs.
- Prefer a separate kubeconfig for onboarding if that reduces credential
  exposure.

## Why the initial import is outside Git

Before a cluster is registered, the hub has no ACM agent or credentials for
that cluster. The initial trust exchange therefore requires unique runtime
material. Git can own the generic onboarding process and all post-registration
desired state, but it should not own the initial cluster-specific trust
secret.

For fleet-scale onboarding, alternatives include a parameterized pipeline that
calls this script, ACM Discovery with cloud credentials, or full
Hive/SiteConfig provisioning when ACM creates the cluster. Those alternatives
still require a careful decision about where credentials and cluster inventory
live; none of them is needed for a one-time import of an existing cluster.
