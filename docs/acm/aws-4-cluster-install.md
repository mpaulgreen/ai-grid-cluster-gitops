# AI Grid on AWS — 4-cluster install guide

A complete, ordered runbook for standing up a RedHat AI Grid across **four
self-managed OpenShift (IPI) clusters on AWS**: one dedicated ACM hub and three
spokes (one ingress, two inference). Grid **v0.3.0-rc.3**, Local membership, ACM
**2.17.3**, delivered entirely by this GitOps repo.

This repo is **pure GitOps configuration — it does not provision clusters.** You
provision each OpenShift cluster, then this guide sets it up. It is arranged in
**build order**: get the hub fully running first, then create and onboard each
spoke in turn (ingress, inference-1, inference-2). Models use the bundled CPU
sample (`facebook-opt-125m`), which exercises the whole grid path with no GPU
operator.

For the generic, topology-agnostic flow see [getting started](README.md),
[hub onboarding](hub-onboarding/README.md),
[cluster onboarding](cluster-onboarding/README.md) and
[AI project onboarding](ai-project-onboarding/README.md). This guide stitches
those into one procedure for this specific layout.

## 0. Topology

| Cluster | ACM cluster-name | Role labels | Runs |
|---|---|---|---|
| Hub | `hub` (`local-cluster`) | **none** (never labelled) | ACM, Argo CD, cert-manager, grid-bootstrap (gridId + grid CA), MaaS shared state (maas-db **primary**, Keycloak, Limitador Redis), provider console + catalog, ODF |
| Ingress | `ingress-1` | `ai-grid/enabled=true` `ai-grid/role=ingress` | RHOAI + MaaS + tenant portal, consumer gateway, tenant Policy, maas-db **read replica**. Users enter here. No models |
| Inference | `inference-1` | `ai-grid/enabled=true` `ai-grid/role=inference` | RHOAI without MaaS, grid operator + provider gateway, the models |
| Inference | `inference-2` | `ai-grid/enabled=true` `ai-grid/role=inference` | Same as `inference-1` |

Pick short, stable, DNS-1123 cluster names — **not** a kubeconfig context or an
infrastructure hostname. The hub is a dedicated manager: it is never labelled
`ai-grid/enabled` (that label alone would make it a grid site).

```mermaid
flowchart TB
    subgraph HUB["🧭 Hub cluster — dedicated ACM hub (never labelled)"]
      ACM["ACM 2.17.3 + Argo CD<br/>grid-bootstrap: gridId + grid CA"]
      MAAS["MaaS shared state<br/>maas-db PRIMARY · Keycloak · Limitador Redis"]
      CON["Provider console + catalog · ODF"]
    end

    subgraph ING["🚪 ingress-1 — ai-grid/role=ingress"]
      CG["RHOAI + MaaS + tenant portal<br/>consumer gateway · tenant Policy<br/>maas-db READ REPLICA"]
    end

    subgraph INF1["⚙️ inference-1 — ai-grid/role=inference"]
      PG1["RHOAI (no MaaS)<br/>grid operator + provider gateway<br/>models (facebook-opt-125m, CPU)"]
    end

    subgraph INF2["⚙️ inference-2 — ai-grid/role=inference"]
      PG2["RHOAI (no MaaS)<br/>grid operator + provider gateway<br/>models (facebook-opt-125m, CPU)"]
    end

    TENANT(["👤 Tenant user"]) -->|HTTPS| CG

    ACM -. "ACM policies + Argo (GitOps):<br/>identity, CA, GridNetwork, RHOAI by role" .-> ING
    ACM -.-> INF1
    ACM -.-> INF2

    CG ==>|"inference request<br/>mTLS via site router :443 (TLS passthrough)"| PG1
    CG ==>|mTLS :443| PG2

    CG <-->|Submariner + Globalnet| MAAS
    PG1 <-->|Submariner| MAAS
    PG2 <-->|Submariner| MAAS

    classDef hub fill:#fde,stroke:#c39;
    classDef site fill:#def,stroke:#39c;
    class HUB hub;
    class ING,INF1,INF2 site;
```

**Legend** — dotted = ACM/GitOps control plane (hub → sites); thick solid =
inference data path (ingress → inference over mTLS on 443); thin double =
Submariner overlay to the hub's MaaS shared state.

## 1. Prerequisites (shared across all four clusters)

### Credentials you bring

- A **fork** of this repository the hub's Argo CD can read.
- Pull credentials, given once to the bootstrap script as environment variables:
  - `RHOAI_QUAY_PULL_SECRET` — base64 of `user:password` for quay.io/rhoai.
  - `RHOAI_STAGE_PULL_SECRET` — base64 of `user:password` for
    registry.stage.redhat.io (pre-release model images pulled through the rhaii
    mirror).
- A GitHub **catalog token** for the provider console — created later, in
  [§3.5](#35-create-the-provider-console-secrets).

### Repos you fork

The GitOps config references **three** GitHub repos, and
`scripts/set-tenant-repo.sh` rewrites only the first:

- **`ai-grid-cluster-gitops`** (this repo) — **required**. `set-tenant-repo.sh`
  ([§3.2](#32-configure-the-fork-and-bootstrap-the-hub)) repoints every Argo
  source in it to your fork. This alone is enough to bootstrap the hub, run all
  three sites, and deploy the **CPU sample model**
  ([§5.5](#55-deploy-the-cpu-sample-model)). The sample model is delivered from
  this repo, so the end-to-end proof needs nothing else forked.
- **`ai-grid-shared-catalog`** — **only if you will use the provider console or
  catalog-driven model deploys**. The console backend *commits* models and
  subscriptions here, and Argo reads it. `set-tenant-repo.sh` does **not** touch
  it (different repo name), and you cannot grant yourself write access to
  `ai-grid-cloud`'s copy, so you must fork it and repoint its references by hand —
  see [§3.5](#35-create-the-provider-console-secrets). Skip it entirely if you
  deploy models only with the direct `LLMInferenceService` path.
- **`ai-grid-provider-console`** — **do not fork**. It is the console's
  read-only chart/image source; leave it pointing at upstream.

### What each of the four AWS clusters must provide

This is the "will it actually work" checklist. The AI Grid relies on every item.

- **A default StorageClass** (AWS EBS `gp3-csi` is fine). RHOAI monitoring claims
  **20Gi** (metrics) and **10Gi** (traces) on every site; the ingress site's
  maas-db read replica claims **20Gi**. The sample models pull weights at start
  and claim nothing. **No extra data disks** — the ODF in this repo is MCG-only
  (NooBaa object storage, `reconcileStrategy: standalone`), not a Ceph cluster.
- **Two worker nodes usable as Submariner gateways**, plus the AWS
  **Submariner cloud prerequisites**. Every managed cluster (hub included) gets
  the Submariner add-on with two gateways and Globalnet (global CIDR range
  `242.0.0.0/8`, so cluster CIDRs may overlap safely). The add-on has **no cloud
  credentials**, so it cannot open ports or label nodes for you. Ensure the AWS
  security-group rules between gateway nodes allow NAT-T **UDP 4500**,
  encapsulation **UDP 4800**, and gateway metrics **TCP 8080**, per Submariner's
  AWS "prepare cloud" documentation. You label the gateway nodes by hand per
  cluster (§3.4 for the hub; each spoke's own gateway step).
- **No MetalLB / load-balancer pool.** `SubmarinerConfig` sets
  `loadBalancerEnable: true` and AWS provides load balancers, so do **not** set
  `ai-grid/metallb-pool` on any cluster — that label is only for bare-metal sites.
- **A default router the other clusters can reach on 443 with TLS passthrough.**
  The AWS default IngressController (public NLB/classic LB) satisfies this.
  Peers dial the provider gateway through it.
- **DNS that answers AAAA correctly.** The router's wildcard names must return
  **NODATA** (NOERROR with an empty answer) for AAAA when there is no IPv6
  address — **never NXDOMAIN while an A record exists**. The grid operator is a
  static musl binary whose resolver fails the entire lookup if either parallel
  query returns NXDOMAIN, which leaves every GridSite `Connecting`. AWS Route53
  returns NODATA for a missing AAAA on an IPv4-only record (correct). Verify:

  ```bash
  dig AAAA router-default.apps.<cluster>.<domain>   # expect NOERROR, empty answer
  ```

- **Capacity for the CPU sample models** on each inference cluster: three
  replicas of 1 CPU and 10Gi memory.
- **No registry setup.** Policies deliver the pull secrets and the image mirror
  to every cluster. Applying the mirror reboots each node once.

### Self-managed IPI notes

- ACM creates the `redhat-ai-grid` and `redhat-ods-operator` namespaces
  automatically. **Do not** precreate them, and **skip** the
  `ai-grid/platform-namespaces` and `ai-grid/platform-cert-manager` labels — both
  are only for managed OpenShift (ROSA/OSD) or clusters that already run the
  platform cert-manager Operator.
- On a self-managed cluster the `rhoai` chart installs its own cert-manager and
  creates `openshift-operators-redhat` itself — **unless** the cluster already
  runs cert-manager (e.g. you installed it for Let's Encrypt certs), in which case
  label it `ai-grid/platform-cert-manager=true` before the role (see §4.4) so the
  chart does not install a conflicting second copy.
- Each cluster uses a **dedicated** topology (separate control-plane and worker
  machine pools). IPI taints the masters `node-role.kubernetes.io/master:NoSchedule`,
  so workloads schedule on the workers automatically. **Do not untaint the
  masters** — especially on the hub, where ACM observability must not compete
  with etcd/apiserver. Need more room? Scale the worker MachineSet.

## 2. Build order

Build and onboard the clusters one at a time, in this order. Each step is
self-contained; a spoke is imported and labelled independently of the others.

1. **Hub** — provision, bootstrap, verify, create console secrets ([§3](#3-hub)).
2. **Spoke 1 → ingress** — provision, import, label, verify ([§4](#4-spoke-1--ingress)).
3. **Spoke 2 → inference-1** — provision, import, label, deploy model, verify
   ([§5](#5-spoke-2--inference-1)).
4. **Spoke 3 → inference-2** — repeat §5 ([§6](#6-spoke-3--inference-2)).

Two ordering facts worth knowing:

- **Ingress before inference is fine.** The ingress consumer gateway simply has
  no inference backends to route to until an inference site joins — nothing
  blocks it.
- **The provider console is hub-side**, so its Secrets are created in the hub
  phase (§3.5). Its **Clusters page fills in as each spoke is imported**, so that
  particular verification completes later — expected, not a problem.
- **The first full end-to-end check** (tenant → ingress → inference, the MaaS
  smoke test) needs ingress **and** at least one inference, so it lands after
  inference-1 (§5.6).

## 3. Hub

> For a concise, as-run checklist with the expected end state, see
> [hub-runbook.md](hub-runbook.md).

### 3.1 Provision the hub cluster

Install with `openshift-install create cluster` (IPI) on AWS in its own base
domain / Route53 zone. The hub carries the heaviest load (ACM MultiClusterHub +
ACM Observability + Argo CD + maas-db primary + Keycloak + Redis + console +
NooBaa + Loki), so size its worker pool up. Recommended `install-config.yaml`:

```yaml
compute:
- architecture: amd64
  hyperthreading: Enabled
  name: worker
  platform:
    aws:
      type: m5.4xlarge        # 16 vCPU / 64 GiB
      zones: [ca-central-1a, ca-central-1b, ca-central-1d]
  replicas: 5
controlPlane:
  architecture: amd64
  hyperthreading: Enabled
  name: master
  platform:
    aws:
      type: m5.2xlarge        # 8 vCPU / 32 GiB
      zones: [ca-central-1b, ca-central-1a, ca-central-1d]
      rootVolume:
        size: 120
        type: gp3
  replicas: 3
```

- `m6i.4xlarge` is a newer, better price/performance drop-in if you are not
  pinned to m5.
- Set **`gp3-csi` as the default StorageClass**. No extra data disks (ODF is
  MCG-only).
- Keep the dedicated topology; do not untaint masters (see §1 IPI notes).

Confirm the cluster meets the [§1 checklist](#what-each-of-the-four-aws-clusters-must-provide)
before continuing.

### 3.2 Configure the fork and bootstrap the hub

1. Clone your fork and **audit the hub administrator list**. Every username in
   [cluster-config/cluster-admins.yaml](../../cluster-config/cluster-admins.yaml)
   receives OpenShift cluster-admin and Argo CD administrator access on the hub.
   The supplied file is populated and overrides the empty list in
   `cluster-config/values.yaml`. Keep only your intended administrators, or set
   `cluster_admins: []`.

   ```bash
   git clone https://github.com/<you>/ai-grid-cluster-gitops.git
   cd ai-grid-cluster-gitops
   ```

2. Point every Argo source at your fork, commit the reviewed admin list with it,
   and push:

   ```bash
   scripts/set-tenant-repo.sh https://github.com/<you>/ai-grid-cluster-gitops.git main
   git commit -am "Configure fork sources and hub administrators"
   git push
   scripts/set-tenant-repo.sh --check
   ```

   Use your **actual fork URL** (e.g.
   `https://github.com/mpaulgreen/ai-grid-cluster-gitops.git`) and **your
   deployment branch** — the branch you push to the fork and that Argo tracks.
   Replace `main` with whatever branch you will deploy; if your work is on, say,
   `setup`, pass `setup` and push that branch to the fork.

   Argo reads the sources **from the fork on that branch**, so the rewritten
   sources must be committed and pushed to the fork **before** you run
   `bootstrap.sh`. `set-tenant-repo.sh --check` must report every file pointing at
   your fork (not `ai-grid-cloud`) before you continue.

3. Log in to the **hub** as cluster-admin (self-managed IPI: do **not** precreate
   namespaces):

   ```bash
   oc login --server=https://api.<hub-domain>:6443 -u <cluster-admin>
   ```

4. Export the pull secrets and bootstrap with the dedicated-hub profile:

   ```bash
   export RHOAI_QUAY_PULL_SECRET=<base64 of user:password for quay.io/rhoai>
   export RHOAI_STAGE_PULL_SECRET=<base64 of user:password for registry.stage.redhat.io>
   BOOTSTRAP_PROFILE=dedicated-hub ./bootstrap.sh
   ```

   If you are already logged in to `quay.io` with `podman` (or `docker`), derive
   `RHOAI_QUAY_PULL_SECRET` straight from your stored login — the `auth` field is
   exactly `base64(user:password)`:

   ```bash
   export RHOAI_QUAY_PULL_SECRET=$(jq -r '.auths["quay.io"].auth' ~/.config/containers/auth.json)
   ```

   On a **dedicated hub** `RHOAI_STAGE_PULL_SECRET` is optional — the hub runs no
   `rhaii*` model-runtime images, so bootstrap needs only `RHOAI_QUAY_PULL_SECRET`
   (for the grid-enrollment image). Add the stage secret before onboarding the
   inference sites (§5), by re-running
   [apps/rhoai-prerequisites/create-hub-secret.sh](../../apps/rhoai-prerequisites/create-hub-secret.sh)
   with both secrets set; the `rhoai-prerequisites` Policy then distributes it.

   `bootstrap.sh` installs the openshift-gitops-operator Subscription, waits for
   the Argo CRDs and the `openshift-gitops` Argo CD instance, sets the Argo
   application-controller's resources from
   [apps/gitops-config/manifests/argocd.yaml](../../apps/gitops-config/manifests/argocd.yaml),
   applies the dedicated-hub root ApplicationSet
   ([bootstrap/dedicated-hub/applicationset.yaml](../../bootstrap/dedicated-hub/applicationset.yaml)),
   enables the GitOps console plugin, and seeds the hub-side Quay credential.

   The dedicated-hub profile sets two grid-bootstrap values for a **new grid on
   its own hub**: CA `mode: Generate` and `createClusterSetBinding: true`.
   **Keep `Generate` for the life of the hub** — its CA is a cert-manager
   Certificate. The profile also auto-deploys `cluster-config`, which grants the
   reviewed admin list.

5. Run the hub readiness check (registration prerequisites only — it does not
   verify MultiClusterHub completion or Argo cluster registration):

   ```bash
   docs/acm/cluster-onboarding/check-hub-ready.sh --hub-context <hub-context>
   ```

### 3.3 Verify ACM, Argo and grid-bootstrap

ACM installation continues asynchronously after bootstrap. Check:

- An Argo CD **Application for each app** the dedicated-hub root generates, each
  **Synced and Healthy** (the `console` app only after
  [§3.5](#35-create-the-provider-console-secrets)):

  `acm`, `acm-models`, `ai-grid-policies`, `ai-grid-spokes`, `ai-grid-usage-logs`,
  `argo-registration`, `cert-manager`, `cluster-config`, `console`,
  `external-secrets`, `gitops-config`, `grid-bootstrap`, `keycloak`,
  `limitador-redis`, `maas-db`, `metallb`, `rhoai`, `rhoai-prerequisites`, plus
  the list-generated `ai-grid-o11y`, the matrix-generated `odf`, and the
  `dedicated-hub-root` Application itself.

  ```bash
  oc -n openshift-gitops get applications.argoproj.io
  ```

  > Use the fully-qualified `applications.argoproj.io`. Once ACM is installed it
  > registers an `applications.app.k8s.io` CRD that shadows the short name, so a
  > bare `oc get applications` returns "No resources found" — or, run against a
  > cluster with no Argo CD (a spoke), "the server doesn't have a resource type".
  > Argo CD runs only on the hub, so always query these from the hub context.

- `MultiClusterHub` **Running**; `local-cluster` joined and available. **Do not**
  label `local-cluster` with `ai-grid/enabled`.
- The `grid-bootstrap-state` ConfigMap holds the `gridId`, and the grid CA is
  generated.
- **ODF timing:** `odf` appears only after `local-cluster` registration carries
  the `openshiftVersion-major-minor` label, so its operator channel matches the
  hub's OpenShift version. Until then ODF is absent and ACM observability may
  wait for its object storage. Confirm `acm` and `argo-registration` exist
  first, then check registration and the version label if `odf` does not appear.
  (An ApplicationSet success condition alone does not confirm the Applications
  were generated.)

The hub runs the MaaS shared state itself (maas-db primary, Keycloak, Limitador
Redis). Do **not** also label a site `ai-grid/external-services=true`; that is
the alternative layout for holding the state on a site instead, and the two must
not both be used.

#### Known-benign states on a converged dedicated hub

Once the fan-out settles, a few apps stay off `Synced/Healthy`. These are
expected on a dedicated hub with no spokes yet — `Healthy` is the signal that
matters, and the two `Degraded` entries are each "waiting on a step you have not
done yet", not a fault:

| App | State | Why — and is it a problem? |
|---|---|---|
| `acm-submariner-local-cluster` | Synced / Degraded | **Expected** — Submariner has no peer to connect to yet (`SubmarinerConnectionDegraded: There are no connections on gateways`). Clears when your first spoke joins. |
| `console` | OutOfSync / Degraded | **Expected** — the pod won't start until the optional [§3.5](#35-create-the-provider-console-secrets) secrets (catalog fork + PAT). |
| `keycloak` | OutOfSync / Healthy | **Cosmetic** — Argo sees minor field drift (a controller/webhook mutates a field back). Running fine. |
| `limitador-redis` | OutOfSync / Healthy | **Cosmetic** — same kind of harmless drift. Running fine. |

The grid-bootstrap CA Job's hook can also leave `grid-bootstrap` briefly
`OutOfSync` while its hooks clean up; it reports `Healthy` and converges to
`Synced` on its own once the membership resources (the `global`
`ManagedClusterSetBinding` in `redhat-ai-grid`, the membership Policies) are
applied.

### 3.4 Label the hub's Submariner gateways

The hub is a Submariner member too — sites reach the maas-db primary and the
enrollment service over it. Label two hub workers:

```bash
oc label node <hub-worker-1> <hub-worker-2> submariner.io/gateway=true
```

### 3.5 Create the provider console secrets

The provider console is the admin UI for the grid (list ManagedClusters, **Add to
AI Grid**, manage organizations, deploy models). Argo CD installs its namespace,
Route and Deployment, but the **pod does not start until three Secrets exist**,
and **no one can sign in until its OAuthClient exists** — and none of those live
in Git. You create them once, with [apps/console/create-secrets.sh](../../apps/console/create-secrets.sh).
(The console's **Clusters page** stays empty until you import spokes in §4–§6 —
that is expected.)

> **Optional.** Skip this entire step if you deploy models only with the direct
> `LLMInferenceService` path ([§5.5](#55-deploy-the-cpu-sample-model)) — it needs
> no catalog and no console. The `console` app will stay
> `Degraded`, which is harmless (see
> [known-benign states](#known-benign-states-on-a-converged-dedicated-hub)).

Run these on the hub (logged in as a cluster-admin), from a checkout of this repo,
with `gh` authenticated as your GitHub user. Steps 1–3 are the **fork
precondition**: the console backend commits to `ai-grid-shared-catalog`, which
`set-tenant-repo.sh` did **not** repoint (it is a different repo you have no write
access to), so you fork it and point the manifests at your fork.

**1. Fork the catalog repo.** It keeps the default branch `main`:

```bash
gh repo fork ai-grid-cloud/ai-grid-shared-catalog --clone=false
gh repo view <you>/ai-grid-shared-catalog --json nameWithOwner,isFork -q '.nameWithOwner + " isFork=" + (.isFork|tostring)'
```

**2. Repoint the catalog references** to your fork. This rewrites only the
`ai-grid-shared-catalog` URLs — in `backend.git.url`
([apps/console/application.yaml](../../apps/console/application.yaml)) and every
`repoURL` in
[apps/acm-models/hub/catalog-03-appprojects.yaml](../../apps/acm-models/hub/catalog-03-appprojects.yaml)
and
[catalog-04-applicationsets.yaml](../../apps/acm-models/hub/catalog-04-applicationsets.yaml)
— and **leaves `ai-grid-provider-console.git`** (the chart source) at upstream:

```bash
for f in apps/console/application.yaml \
         apps/acm-models/hub/catalog-03-appprojects.yaml \
         apps/acm-models/hub/catalog-04-applicationsets.yaml; do
  sed -i '' 's|ai-grid-cloud/ai-grid-shared-catalog|<you>/ai-grid-shared-catalog|g' "$f"
done
# verify: no upstream catalog refs remain, provider-console untouched
grep -rn 'ai-grid-cloud/ai-grid-shared-catalog' apps/ || echo "none ✓"
grep -n 'ai-grid-provider-console' apps/console/application.yaml
```

(On GNU `sed` drop the `''` after `-i`.)

**3. Commit and push to your fork** on your deployment branch, so Argo reconciles
the new catalog URL:

```bash
git commit -am "chore(console): point catalog refs at fork"
git push origin <your-branch>
```

**4. Create a fine-grained GitHub token** scoped to your catalog fork, at
<https://github.com/settings/personal-access-tokens/new>:

- **Resource owner:** your account/org.
- **Expiration:** set one (e.g. 90 days) — GitHub recommends it; this token can
  change models/subscriptions on every cluster.
- **Repository access → Only select repositories →** your `ai-grid-shared-catalog`
  fork (nothing else).
- **Permissions → Repository → Contents: Read and write.** Leave everything else
  "No access". `Metadata: Read-only` is **auto-added and required** — that is
  normal, not an extra grant.

Click **Generate token** and copy it.

**5. Save the token to a file** outside the git checkout, readable only by you
(never commit it; anyone holding it can change models on every cluster):

```bash
umask 077; cat > ~/ai-grid-catalog-token   # paste the token, Enter, then Ctrl-D
chmod 600 ~/ai-grid-catalog-token
```

**6. Wait until Argo CD has created the console Route:**

```bash
oc -n ai-grid-provider-console get route ai-grid-provider-console
```

**7. Run the secret-creation script.** It reads the token from the file (prints no
secret value), creates the OAuthClient + proxy Secret, the backend's Keycloak user
in realm `saas`, and `ai-grid-backend-git`, then restarts the console. It is safe
to rerun. `HUB_CONTEXT` picks a non-current kubeconfig context.

```bash
AI_GRID_GIT_TOKEN_FILE=~/ai-grid-catalog-token apps/console/create-secrets.sh
```

On self-managed OpenShift whose ingress is **not** publicly trusted, the backend
can't verify Keycloak's Route through the system store, so also set:

```bash
AI_GRID_GIT_TOKEN_FILE=~/ai-grid-catalog-token \
CURL_CA_BUNDLE=/path/to/ingress-ca.crt \
KEYCLOAK_BACKEND_URL=http://keycloak.maas-db.svc:8080 \
apps/console/create-secrets.sh
```

If the hub ingress uses a **publicly trusted** certificate (e.g. the Let's Encrypt
setup in [the certificate guide](../../gori_deliverables/oauth_poc/CERTIFICATE.md)
if you applied one), omit `CURL_CA_BUNDLE` and `KEYCLOAK_BACKEND_URL` — the first
form is enough.

**8. Verify and sign in.** The pod should roll out to `3/3` and the `console` app
go `Healthy` (it stays `OutOfSync` because the Secrets are created out-of-band —
cosmetic):

```bash
oc -n ai-grid-provider-console rollout status deployment/ai-grid-provider-console
oc -n ai-grid-provider-console get pods
oc -n openshift-gitops get applications.argoproj.io console
```

Open the Route's URL and sign in with an OpenShift login that may patch
ManagedClusters (e.g. a cluster-admin). The Clusters and Organizations pages fill
in as spokes join and organizations are created.

The local token file is only needed to **rerun** this script (e.g. token
rotation); the cluster keeps its own copy in `ai-grid-backend-git`, so you may
delete it afterward.

## 4. Spoke 1 — ingress

### 4.1 Provision the spoke

Install the cluster with `openshift-install` (IPI) on AWS. The ingress site runs
RHOAI + MaaS + the tenant portal + consumer gateway + the maas-db read replica,
but **no models**, so a standard worker pool is enough:

- Workers: **3 × `m5.2xlarge`** (8 vCPU / 32 GiB). Masters: 3 × `m5.2xlarge`.
- `gp3-csi` default StorageClass; dedicated topology (do not untaint masters).

Confirm it meets the [§1 checklist](#what-each-of-the-four-aws-clusters-must-provide).

### 4.2 Import the spoke into ACM

Provide one kubeconfig that holds **both** the hub and the spoke contexts, then:

```bash
export HUB_CONTEXT='<hub-context>'
export SPOKE_CONTEXT='<ingress-1-context>'
export CLUSTER_NAME='ingress-1'

docs/acm/cluster-onboarding/import-managed-cluster.sh \
  --hub-context "$HUB_CONTEXT" \
  --spoke-context "$SPOKE_CONTEXT" \
  --cluster-name "$CLUSTER_NAME"
# review the summary, then rerun the command with --yes
```

The script creates the accepted `ManagedCluster`, waits for the hub's generated
import Secret, applies the generated CRDs and `import.yaml` to the spoke, waits
for `ManagedClusterJoined`, enables the `application-manager` add-on, and waits
for Argo CD's cluster Secret. It is safe to rerun after a partial import and
does **not** fall back to `clusteradm` on an ACM/MCE hub. Treat the generated
import bundle as a credential — do not run the script under shell tracing.

The spoke joins the `global` ClusterSet;
[apps/acm-models/hub/gitops-cluster.yaml](../../apps/acm-models/hub/gitops-cluster.yaml)
registers it with Argo CD, and the hub's `search-collector` Policy
([apps/acm/manifests/search](../../apps/acm/manifests/search)) adds the Search
collector within a minute. Importing also kicks off the **per-cluster fan-out
immediately** (before any role label): `rhoai-prerequisites` delivers the pull
Secret and the image mirror — which **reboots the spoke's nodes once** — plus
Submariner and the Search collector. Verify on the hub:

```bash
kubectl --context "$HUB_CONTEXT" get managedclusters
kubectl --context "$HUB_CONTEXT" -n "$CLUSTER_NAME" get managedclusteraddon search-collector
```

> The cluster should show **`JOINED=True AVAILABLE=True`**. Its ManagedCluster
> carries `clusterset=default` — **that is expected and fine**: ACM's `global`
> ClusterSet is a special all-clusters set (empty LabelSelector), so the cluster
> is in `global` (which the AI Grid selects) regardless of the `default`
> membership label. Confirm it's picked up:
> `oc --context "$HUB_CONTEXT" -n openshift-gitops get placementdecision argo-registration-decision-1 -o jsonpath='{.status.decisions[*].clusterName}'` lists it.

> **Troubleshooting — "cluster namespace … is terminating" on accept.** If the
> import fails with `admission webhook … "<name>" is forbidden: cluster namespace
> "<name>" is terminating`, ACM's `managedcluster-import-controller` is
> garbage-collecting the just-created cluster namespace during the brief orphan
> window before the ManagedCluster exists. It hits **any** name (not just one), and
> MCE is still healthy — it's a race, not a broken hub. Break the deadlock by
> creating the `ManagedCluster` **first** (with no namespace present the accept
> webhook allows it, and ACM then creates and owns the namespace, so there's no
> orphan to GC), then rerun the import to install the klusterlet:
>
> ```bash
> oc --context "$HUB_CONTEXT" get ns "$CLUSTER_NAME"        # wait until NotFound (leftover cleared)
> oc --context "$HUB_CONTEXT" apply -f - <<EOF
> apiVersion: cluster.open-cluster-management.io/v1
> kind: ManagedCluster
> metadata: { name: $CLUSTER_NAME }
> spec: { hubAcceptsClient: true }
> EOF
> oc --context "$HUB_CONTEXT" get ns "$CLUSTER_NAME"        # should be Active and STAY (no deletionTimestamp)
> docs/acm/cluster-onboarding/import-managed-cluster.sh \
>   --hub-context "$HUB_CONTEXT" --spoke-context "$SPOKE_CONTEXT" --cluster-name "$CLUSTER_NAME" --yes
> ```
>
> The ACM cluster name (`CLUSTER_NAME`) is arbitrary — it need not match the
> cluster's DNS domain, so if one name is wedged you can import under a fresh one.

### 4.3 Label the spoke's Submariner gateways

On **self-managed IPI the Submariner add-on auto-labels** the gateway nodes (it
has the cluster's cloud credentials), just like the hub — so this is usually
already done. Verify:

```bash
oc --context "$SPOKE_CONTEXT" get nodes -l submariner.io/gateway=true
```

Only if that returns nothing (bare metal, or no cloud creds) label two workers by
hand:

```bash
oc --context "$SPOKE_CONTEXT" label node <worker-1> <worker-2> submariner.io/gateway=true
```

### 4.4 Set the role to ingress

No cluster-specific file goes into Git — the label drives the whole fan-out.

> **First, if you installed cert-manager on this spoke yourself** (e.g. for Let's
> Encrypt certs before onboarding), label it `ai-grid/platform-cert-manager=true`
> **before** the role. Otherwise the `rhoai` chart installs its own cert-manager
> (`dependencies.certManager.enabled: auto`) in the same `cert-manager-operator`
> namespace — a second copy that collides with yours (OLM `TooManyOperatorGroups`).
> The label makes the chart render **no** cert-manager and use the one already
> there:
>
> ```bash
> oc label managedcluster ingress-1 ai-grid/platform-cert-manager=true
> ```
>
> Skip this on a spoke where you did **not** pre-install cert-manager — the chart
> installs it (see the §1 self-managed IPI note).

Then set the role:

```bash
oc label managedcluster ingress-1 ai-grid/enabled=true ai-grid/role=ingress
```

Within about a minute the ingress Placements generate this cluster's
Applications: `rhoai` (ingress role), the `maas-db` **read replica**, and the
tenant Policy. Application names carry the cluster name.

When a site becomes ingress, the `rhoai-ingress-clusters` Policy automatically
delivers the MaaS home's (the hub's) ingress CA to Authorino and the tenant
console's auth proxy — nothing to run by hand. See "Trusting the MaaS home's
ingress CA" in [cluster onboarding](cluster-onboarding/README.md).

Two optional labels, both usually unnecessary on AWS:

- **`ai-grid/machine-network`** — only if a site's provider gateway sees peers as
  **node machine addresses** (a host-network router). The AWS default router is
  on the cluster network, so normally skip this. If GridSites stay `Connecting`
  after everything else is healthy, inspect what the gateway receives
  (`ovs-appctl dpctl/dump-conntrack` in the gateway node's `ovnkube-node` pod)
  and, if needed, set the label with the IPv4 CIDR using `_` for `/`, e.g.
  `oc label managedcluster ingress-1 ai-grid/machine-network=192.0.2.0_24`,
  before (re)setting the role.
- **`ai-grid/metallb-pool`** — skip (AWS has load balancers; see §1).

### 4.5 Verify the ingress site

**A) Argo CD apps (on the hub).** The role fan-out generates these seven
Applications (names carry the cluster name); at steady state all are
**Synced/Healthy**:

```bash
oc --context "$HUB_CONTEXT" -n openshift-gitops get applications.argoproj.io | grep ingress-1
```

| App | End state |
|---|---|
| `rhoai-<cluster>` | Synced/Healthy — RHOAI, ingress role |
| `maas-db-<cluster>` | Synced/Healthy — the read replica |
| `acm-submariner-<cluster>` | Synced/Healthy |
| `cluster-config-<cluster>` | Synced/Healthy |
| `acm-models-maas-<cluster>` | Synced/Healthy — MaaS objects |
| `acm-models-catalog-ingress-<cluster>` | Synced/Healthy — from the catalog fork |
| `acm-models-catalog-subscriptions-<cluster>` | Synced/Healthy — from the catalog fork |

> **While converging** (normal, ~15–20 min): `maas-db` shows `Progressing` while
> the replica runs `pg_basebackup`; `acm-models-*` show `Missing` until the
> RHOAI/MaaS CRDs exist. Query from the **hub** with the fully-qualified
> `applications.argoproj.io` (a bare `applications` hits the ACM CRD, and a spoke
> has no Argo CD at all).

**B) maas-db read replica.** It bootstraps from the hub **primary** via
`pg_basebackup` **over Submariner**, so the tunnel must be up (D) and the pod
must run the **same Postgres major version as the primary**:

```bash
oc --context "$SPOKE_CONTEXT" get cluster.postgresql.cnpg.io maas-read -n maas-db   # "Cluster in healthy state"
oc --context "$SPOKE_CONTEXT" get pod maas-read-1 -n maas-db                        # 1/1 Running
```

> **Known issue — Postgres version skew.** If `maas-read-1` CrashLoops with
> `FATAL: database files are incompatible with server`, the CNPG image drifted
> across a major version (e.g. primary `18.x`, replica `19.x`) because the chart
> left `imageName` unset and CNPG's default rolled forward between the primary's
> and replica's creation. The repo now **pins** `imageName` in
> [apps/maas-db/primary/10-primary.yaml](../../apps/maas-db/primary/10-primary.yaml)
> and [apps/maas-db/read-clusters/10-read-replica.yaml](../../apps/maas-db/read-clusters/10-read-replica.yaml).
> Fix: pin both to the primary's version (`oc get pods -n maas-db` on the hub shows
> it), push, then `oc --context "$SPOKE_CONTEXT" delete cluster.postgresql.cnpg.io
> maas-read -n maas-db` so Argo recreates it on the matching version.

**C) GridNetwork** (on the spoke) — `Active` with the grid ID:

```bash
oc --context "$SPOKE_CONTEXT" get gridnetwork -A
```

> `SITES=0` is **expected on an ingress-only site** — it counts inference peers,
> which appear once an inference site with models joins (§5).

**D) Submariner tunnel** — after the spoke joins, the hub↔spoke tunnel
establishes and the **hub's** Submariner flips from `Degraded` (no peer) to
Healthy:

```bash
oc --context "$HUB_CONTEXT" -n "$CLUSTER_NAME" get managedclusteraddon submariner \
  -o jsonpath='{range .status.conditions[?(@.type=="SubmarinerConnectionDegraded")]}{.status} {.reason}{"\n"}{end}'   # False ConnectionsEstablished
```

**E) Tenant Policy** — `rhoai-ingress-clusters` and `ai-grid-ready` **Compliant**:

```bash
oc --context "$HUB_CONTEXT" get policy -n "$CLUSTER_NAME" | grep -E 'ingress-clusters|ai-grid-ready'
```

## 5. Spoke 2 — inference-1

### 5.1 Provision the spoke

Install the cluster with `openshift-install` (IPI) on AWS. The inference site
runs RHOAI (no MaaS) + the grid operator + provider gateway + the CPU model
(three replicas of 1 CPU / 10Gi):

- Workers: **3 × `m5.2xlarge`** for the CPU sample — add workers (or a GPU pool)
  per real model. Masters: 3 × `m5.2xlarge`.
- `gp3-csi` default StorageClass; dedicated topology (do not untaint masters).

Confirm it meets the [§1 checklist](#what-each-of-the-four-aws-clusters-must-provide).

### 5.2 Import the spoke into ACM

Same procedure as [§4.2](#42-import-the-spoke-into-acm), with this cluster's name
and context (the script details and the bundle-is-a-credential caution apply
unchanged):

```bash
export HUB_CONTEXT='<hub-context>'
export SPOKE_CONTEXT='<inference-1-context>'
export CLUSTER_NAME='inference-1'

docs/acm/cluster-onboarding/import-managed-cluster.sh \
  --hub-context "$HUB_CONTEXT" \
  --spoke-context "$SPOKE_CONTEXT" \
  --cluster-name "$CLUSTER_NAME"
# review the summary, then rerun the command with --yes

kubectl --context "$HUB_CONTEXT" -n "$CLUSTER_NAME" get managedclusteraddon search-collector
```

If the import is denied with *cluster namespace … is terminating*, see the
troubleshooting note in [§4.2](#42-import-the-spoke-into-acm) — create the
`ManagedCluster` first, then rerun the import. (The ACM name is arbitrary; this is
why `inference-1` may not match a cluster whose DNS domain is, say, `if1-spoke`.)

### 5.3 Verify the spoke's Submariner gateways

Submariner **auto-labels** gateways on self-managed IPI (it has the cluster's cloud
creds), so there is normally nothing to set — just confirm:

```bash
oc --context "$SPOKE_CONTEXT" get nodes -l submariner.io/gateway=true   # expect ≥1
```

Only hand-label where Submariner can't (bare metal / no cloud creds):
`oc --context "$SPOKE_CONTEXT" label node <worker> submariner.io/gateway=true`.

### 5.4 Set the role to inference

> **First, if you installed cert-manager on this spoke yourself** (e.g. for Let's
> Encrypt certs before onboarding), label it `ai-grid/platform-cert-manager=true`
> **before** the role — otherwise the `rhoai` chart installs its own cert-manager
> in the same namespace and collides with yours (OLM `TooManyOperatorGroups`).
>
> ```bash
> oc label managedcluster inference-1 ai-grid/platform-cert-manager=true
> ```

Then set the role:

```bash
oc label managedcluster inference-1 ai-grid/enabled=true ai-grid/role=inference
```

Within about a minute the inference Placements generate this cluster's
Applications: `rhoai` (inference role, no MaaS), `grid-provider-gateway`, and the
sample model. The optional `ai-grid/machine-network` note in
[§4.4](#44-set-the-role-to-ingress) applies here too if GridSites stay
`Connecting`.

### 5.5 The sample model (stage-free, served by the public simulator)

**No manual step — this fork serves the sample model by default.** When
[§5.4](#54-set-the-role-to-inference) sets `role=inference`, the acm-models
ApplicationSet delivers
[apps/acm-models/facebook-opt-125m/10-facebook-opt-125m-cpu.yaml](../../apps/acm-models/facebook-opt-125m/10-facebook-opt-125m-cpu.yaml)
to the site. The CPU preset's default main runtime is the `rhaii` vLLM image, which
is blocked without `RHOAI_STAGE_PULL_SECRET` (the model app would sit `Degraded`
in `ImagePullBackOff`). To prove the grid **without a stage credential**, this fork
pins the main container to the **public** `ghcr.io/llm-d/llm-d-inference-sim`
instead — so the model comes up on the quay pull secret alone.

The swap is **surgical**: keep `baseRefs` (it supplies the inference scheduler/EPP
and all grid wiring), override **only** the main container's runtime:

```yaml
  template:
    containers:
      - name: main
        image: ghcr.io/llm-d/llm-d-inference-sim:v0.7.1   # public — replaces the rhaii vLLM
        command: ["/app/llm-d-inference-sim"]             # the preset sets a vLLM launcher; replace it
        args:
          - --port=8000                                   # InferencePool targetPort; /health probes hit :8000
          - --model=facebook-opt-125m                     # served id == the ExternalModel targetModel
          - --mode=random
          - --ssl-certfile=/var/run/kserve/tls/tls.crt    # the preset mounts the serving cert here
          - --ssl-keyfile=/var/run/kserve/tls/tls.key
```

> **Why keep `baseRefs` (validated on inference-1).** The grid *does* use the
> inference scheduler/EPP, but its image is `rhoai/odh-llm-d-router-endpoint-picker`
> (**not** `rhaii`), so it pulls fine — as does the storage-initializer
> (`rhoai/odh-kserve-storage-initializer`). The **only** stage blocker is the main
> vLLM runtime. Dropping `baseRefs` would delete the scheduler and break the dial.
> Trade-off: the sim returns **random** output (`--mode random`) — it exercises the
> full grid path (routing, mTLS, `x-grid-backend`, MaaS auth/metering, the smoke
> test) but is not real inference. For real inference, revert the main container to
> the preset default (git history) and supply `RHOAI_STAGE_PULL_SECRET`.

The sim serves the single id `facebook-opt-125m` (the `ExternalModel` `targetModel`,
i.e. the name MaaS/tenants send). If a cross-site dial is ever found to send the
`publishers/…` id (the sim is strict — unknown id ⇒ 404), register both names via a
`--config` YAML list — see the header of
[docs/acm/examples/facebook-opt-125m-sim.yaml](examples/facebook-opt-125m-sim.yaml).

**Confirm the swap took** — the main workload runs the public sim and no `rhaii`
image is present:

```bash
oc --context "$SPOKE_CONTEXT" -n ai-grid-internal-models get pods \
  -o jsonpath='{range .items[*]}{range .spec.containers[*]}{.image}{"\n"}{end}{end}' | sort -u
# expect ghcr.io/llm-d/llm-d-inference-sim (main) + rhoai/odh-llm-d-router-endpoint-picker
# (scheduler); NO registry.redhat.io/rhaii/* anywhere
```

> **Other ways to publish a model.** Models also reach a site through the provider
> console (which writes to the catalog repository — that path needs the catalog fork
> from [§3.5](#35-create-the-provider-console-secrets)), or by committing your own
> `LLMInferenceService` into a namespace labelled `grid.opendatahub.io/allowed=true`
> (`ai-grid-internal-models` is pre-created and pre-labelled). For your own project
> namespace use the CPU preset `v3-6-0-kserve-config-llm-template-cpu` exactly as in
> [AI project onboarding](ai-project-onboarding/README.md); the grid operator derives
> the gateway dial from the published InferenceProvider — nothing else per model.

### 5.6 Verify inference-1 and the first end-to-end

**Hub:** its `inference-1` Applications Synced and Healthy, and the `inference-1`
Policies Compliant (`oc --context "$HUB_CONTEXT" get policy -A`). The dedicated hub
has **no** `GridNetwork` CRD — that lives on the site (next).

**Inference site:** the model's provider is Available with metrics, the site's
`GridNetwork` is Active, and the serving-gateway dial lists the model:

```bash
# InferenceProvider: Available / MetricsAvailable / EndpointLive / MetricsReachable = True
oc --context "$SPOKE_CONTEXT" get inferenceproviders -A
# GridNetwork Active with the grid ID (on the SITE, not the hub)
oc --context "$SPOKE_CONTEXT" get gridnetwork grid
# dial.json lists the model (site inference-1, mTLS)
oc --context "$SPOKE_CONTEXT" -n redhat-ai-grid get configmap grid-serving-grid-grid-gateway \
  -o jsonpath='{.data.dial\.json}'
```

**Model namespace** (`ai-grid-internal-models`): `oc --context "$SPOKE_CONTEXT" -n
ai-grid-internal-models get networkpolicy` includes `grid-gateway-backend`,
`llminference-engine-serving`, `llminference-scheduler-serving` and
`rhoai-collector-metrics`; the model's HTTPRoute reports `Accepted` on
`openshift-ai-inference`.

#### End-to-end MaaS OIDC smoke test

Now that ingress + one inference site exist, a tenant can drive a real chat
completion through the ingress consumer gateway. The bundled
[MaaS OIDC smoke test](../maas-oidc-smoke/README.md) does the whole flow:
OIDC login → `/v1/me` → subscription → ephemeral API key → chat completion →
rate-limit probe. **Run it only as an authorized operator** (it performs a real
browserless login); contributors run only its input/syntax checks.

Prereqs: local `curl`, `jq`, `sed`, `awk`; the Keycloak test users provisioned; a
healthy MaaS subscription; the model `Ready` in MaaS
(`oc --context "$SPOKE_CONTEXT" get externalmodel -A`). The script reads Keycloak
from the **current** context (namespace `maas-db`, which is on the hub) and the MaaS
Gateway from `GATEWAY_KUBE_CONTEXT` (the ingress site) — so make the hub current:

```bash
kubectl config use-context "$HUB_CONTEXT"

EXPECT_MODEL=facebook-opt-125m \
  GATEWAY_KUBE_CONTEXT='<ingress-context>' \
  docs/maas-oidc-smoke/scripts/maas-oidc-smoke.sh alice
```

- `alice` → `grid-tenant-1` (owner subscription → creates a key and does inference);
  `bob` → `grid-tenant-2`; `carol` is inventory-only (no inference). The script's
  defaults already target the reference IdPs — no broker/password overrides needed.
- It **pauses for approval** before the inference and rate-limit requests (answer
  `y`); set `ASSUME_YES=1` to run unattended.
- **Expected pass:** `/v1/models` lists `facebook-opt-125m`; a subscription and an
  ephemeral API key; **chat completion `HTTP 200`** on `facebook-opt-125m` with the
  `x-grid-backend` header (the response text is random — that's the sim); the
  rate-limit probe returns **`HTTP 429` (enforced)**; `result: passed`.
- Clean up the runtime files afterward: `rm -f /tmp/maas-alice-access-token
  /tmp/maas-alice-api-key` (the API key auto-expires in one hour regardless).

> **Verified end state (inference-1, sim model).** The model app
> `acm-models-facebook-opt-125m-<site>` is **Synced/Healthy**; the 3 workload pods
> run on `ghcr.io/llm-d/llm-d-inference-sim` and the scheduler on
> `rhoai/odh-llm-d-router-endpoint-picker` — **no `rhaii` image anywhere**. The
> `InferenceProvider` reports `Available / MetricsAvailable / EndpointLive /
> MetricsReachable = True`; the serving-gateway `dial.json` lists the model (site
> `inference-1`, mTLS, base_path `/publishers/ai-grid-internal-models/models/facebook-opt-125m`);
> the model namespace has the `grid-gateway-backend`, `llminference-engine-serving`,
> `llminference-scheduler-serving` and `rhoai-collector-metrics` NetworkPolicies and
> its HTTPRoute is `Accepted` on `openshift-ai-inference`; all `inference-1` Policies
> are **Compliant**; the site `GridNetwork` is **Active** with the grid ID; and the
> **ingress** site's `dial.json` already lists `inference-1` as a serving peer
> (`router-default.apps.<site>…:443`) — cross-site routing is wired. The sim serves
> the single id `facebook-opt-125m` (the `ExternalModel` `targetModel`; a direct
> request returns 200). The OIDC chat-completion smoke test (200 + `x-grid-backend`)
> is the authorized operator's final step.

## 6. Spoke 3 — inference-2

A second inference site. Its role, model and verification are **identical to
[§5](#5-spoke-2--inference-1)** — repeat §5.2–§5.6 with:

```bash
export SPOKE_CONTEXT='<inference-2-context>'
export CLUSTER_NAME='inference-2'
```

Nothing differs in the fan-out between inference sites. After it joins, the ingress
consumer gateway routes across **both** inference providers — the serving-gateway
`dial.json` and the `x-grid-backend` response header name whichever one served a
given request.

This fork's inference-2 was placed in a **second AWS region** (the home region's
Elastic-IP quota was exhausted). A cross-region inference spoke needs **no change to
the role/model fan-out** — only the pre-provision and cert details below differ.

### 6.1 Why a second region, and what it changes

- **Elastic-IP quota is per region.** Each IPI cluster's NAT gateways consume **one
  Elastic IP per AZ** (3 for a 3-AZ install). When a region's EIP quota is full the
  install dies at the network stage — `NatGatewaysReconciliationFailed` /
  `AddressLimitExceeded` — and freed IPs don't help if they're all in use by other
  clusters in a shared account. Because the quota is **per region**, a fresh region
  has its own pool; that is the simplest escape. (To stay in a capped region instead,
  a **single-AZ** `install-config.yaml` — one zone in both `controlPlane` and
  `compute` — drops a spoke to **1** NAT gateway / **1** EIP, trading intra-cluster
  AZ redundancy.)
- **Pod/Service CIDRs: nothing to set.** Submariner here runs **Globalnet**
  ([apps/acm/manifests/submariner](../../apps/acm/manifests/submariner), range
  `242.0.0.0/8`), which hands each joined cluster a global CIDR — so a cross-region
  spoke keeps the **default** OpenShift CIDRs and still joins with no overlap. Leave
  `networking:` at the installer defaults.
- **DNS is global.** Route53 is a global service and the parent hosted zone is
  unchanged, so `baseDomain` stays the same and `api.<cluster>.<domain>` resolves
  regardless of the cluster's region.

### 6.2 Pre-onboard certs — identical steps, one region field

Install Let's Encrypt on the spoke's **ingress + API server before onboarding** (as
on inference-1), then label `ai-grid/platform-cert-manager=true` **before** the role
so `rhoai` adopts it ([§5.4](#54-set-the-role-to-inference)). The **only**
cross-region change is the cert-manager Route53 DNS-01 solver's `region:` field — set
it to the spoke's region. The Route53 **hosted-zone ID is unchanged** (the zone is
global), and cert-manager must still be pointed at **public** recursive nameservers
(`--dns01-recursive-nameservers=8.8.8.8:53,1.1.1.1:53` +
`--dns01-recursive-nameservers-only=true`) so DNS-01 validates against the public
parent zone, not the installer's private per-region zone.

### 6.3 Onboard and verify — identical to §5.2–§5.6

Region changes none of these: §5.2 import (use the **ManagedCluster-first** workaround
from [§4.2](#42-import-the-spoke-into-acm) — the import-controller GC race is
region-independent), §5.3 gateways (Submariner **auto-labels on IPI in any region**;
the add-on brings up the **cross-region cable** to the broker, so confirm the hub's
`managedclusteraddon submariner` for this cluster is `Available`), §5.4 labels
(`platform-cert-manager=true` **then** `enabled=true role=inference`), §5.5 the
stage-free sim model (delivered automatically), §5.6 verify.

> **Verified end state (inference-2, second region).** ManagedCluster `inference-2`
> is `JOINED=True AVAILABLE=True`; its Argo apps are Synced/Healthy and its Policies
> Compliant; Submariner auto-labeled the gateways and the **cross-region cable** is
> `Available`. The site `InferenceProvider` reports `Available / Ready /
> MetricsAvailable / EndpointLive / MetricsReachable = True`; the site `GridNetwork`
> is `phase: Active` with the grid ID and every peer condition True (its identity is a
> cert-manager Certificate `grid-site-inference-2`); the model runs on
> `ghcr.io/llm-d/llm-d-inference-sim` + `rhoai/odh-llm-d-router-endpoint-picker`
> (**no `rhaii`**). The **ingress** `dial.json` now lists **both** `inference-1` and
> `inference-2` as serving peers (`router-default.apps.<site>…:443`, mTLS) — the
> consumer gateway routes across both. The MaaS OIDC smoke test passes end to end:
> chat completion `HTTP 200` on `facebook-opt-125m` and the rate-limit probe `HTTP
> 429` enforced.

### 6.4 Confirm both inference sites serve (active/active)

With two inference sites joined, confirm the consumer gateway actually serves from
**both** — not just that both are healthy and listed in the dial. A plain request
loop alone is inconclusive (if routing were active/passive it would all land on one
site even though both are fine), so pair a header tally with a **pod-level** counter.

**Prereq:** a tenant API key (authorized operator — the [§5.6](#end-to-end-maas-oidc-smoke-test)
smoke test mints one at `/tmp/maas-<user>-api-key`). Use `max_tokens: 1` so each probe
costs ~2 tokens and the subscription rate limit is a non-issue. Set `GW` to the MaaS
gateway URL and `KEY` to the key.

Every completion response names the site that served it — `x-grid-site` /
`x-grid-provider-site` — plus `x-grid-backend` (the dial id) and `via: 1.1 praxis, 1.1
praxis` (the consumer → provider gateway hops).

**Test 1 — distribution tally.** Fire a batch and tally `x-grid-site`; expect **both**
sites and all `HTTP 200` (≈50/50 = active/active):

```bash
for i in $(seq 1 40); do
  curl -sS -o /dev/null -D - -H "Authorization: Bearer $KEY" -H 'Content-Type: application/json' \
    "$GW/v1/chat/completions" \
    -d '{"model":"facebook-opt-125m","max_tokens":1,"messages":[{"role":"user","content":"hi"}]}'
done 2>/dev/null | awk 'tolower($1)=="x-grid-site:"{print $2}' | sort | uniq -c
# e.g.  19 inference-1 / 21 inference-2
```

**Test 2 — pod-level ground truth.** The header could in principle be a gateway label,
so corroborate at the serving pods: the sim exposes `vllm:e2e_request_latency_seconds_count`.
Snapshot each site's summed counter **before** and **after** a batch; the per-site
**delta must equal that site's header tally**:

```bash
site_count() {   # sum the request counter across a site's model pods
  for p in $(oc --context "$1" -n ai-grid-internal-models get pods -o name | grep kserve | grep -v scheduler); do
    oc --context "$1" -n ai-grid-internal-models exec "${p#pod/}" -c main -- \
      sh -c 'curl -sk https://localhost:8000/metrics | awk "/^vllm:e2e_request_latency_seconds_count/{s+=\$NF} END{print s+0}"'
  done | awk '{s+=$1} END{print s+0}'
}
# record site_count <inference-1-context> and site_count <inference-2-context> before,
# run Test 1's loop, record both again; each delta should match that site's tally.
# observed: inference-1 delta 7 == header 7 ; inference-2 delta 13 == header 13.
```

An exact match proves both sites' **models** physically served the requests — the grid
routes active/active across the two regions.

> **Optional failover drill (not run here).** To show one site carrying 100% while the
> other is down: the model `Deployment` is reconciled by its `LLMInferenceService`, so
> `oc scale deploy/...` is **auto-reverted by KServe in seconds** — scale the LLMISVC
> `replicas` instead, and first disable that model app's Argo `selfHeal`
> (`spec.syncPolicy.automated`) so it isn't synced back; restore by re-enabling sync.

## 7. Day-2 notes

- **Back up the grid ID and CA together.** The grid ID lives in the hub's
  `grid-bootstrap-state` ConfigMap; under Local membership it only gates
  readiness. The CA is a cert-manager Certificate (mode `Generate`).
- **Changing a role** is a live label change and converges in about a minute.
- **Removing a site** (drop `ai-grid/enabled`) withdraws grid membership. RHOAI,
  the gateways and the catalog's models **stay, unmanaged**
  (`preserveResourcesOnDeletion`). The site's maas-db **replica** and the
  catalog's MaaS objects/subscriptions there are **deleted** — they hold or grant
  tenants' access. Rotate the shared MaaS credentials after removing a site, and
  clean up the delivered Secrets (`maas-db-config`, `maas-db-app`,
  `maas-db-replication`).
- The maas-db **primary** on the hub carries `Delete=false`, so a role or label
  change on the hub never deletes tenants' keys.

## 8. Local validation of this repo (no cluster contact)

Before relying on the guide, confirm the repo renders and the referenced scripts
parse:

```bash
scripts/set-tenant-repo.sh --check
scripts/check-gitops-health-checks.sh
bash -n bootstrap.sh docs/acm/cluster-onboarding/import-managed-cluster.sh scripts/set-tenant-repo.sh
helm lint cluster-config/chart -f cluster-config/values.yaml -f cluster-config/cluster-admins.yaml
python3 tests/import-managed-cluster-test.py
```
