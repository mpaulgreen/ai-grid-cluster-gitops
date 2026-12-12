# AI Grid dedicated-hub — runbook

Concise, as-run checklist for standing up a **dedicated** AI Grid hub. For the
full explanations of each step, see
[§3 of the install guide](aws-4-cluster-install.md#3-hub).

## Prerequisites

- **Hub cluster provisioned** — self-managed OpenShift (IPI) on AWS. Suggested:
  **5×`m5.4xlarge`** workers, **3×`m5.2xlarge`** masters, `gp3` default
  StorageClass, dedicated topology (**don't untaint the masters**).
- **Fork ready** — `scripts/set-tenant-repo.sh <fork-url> <branch>` run,
  `cluster-config/cluster-admins.yaml` audited (or `cluster_admins: []`), both
  **committed and pushed** to the fork. Confirm with `set-tenant-repo.sh --check`.
- **`RHOAI_QUAY_PULL_SECRET`** exported (base64 `user:password` for quay.io/rhoai).
  **`RHOAI_STAGE_PULL_SECRET` is not needed for the hub** — add it before the
  inference sites.
- Optional: a publicly-trusted ingress cert (e.g. Let's Encrypt) lets the console
  step skip its CA/Keycloak overrides.

## Steps

1. **Bootstrap** (logged in to the hub as cluster-admin):

   ```bash
   BOOTSTRAP_PROFILE=dedicated-hub ./bootstrap.sh
   ```

   Installs OpenShift GitOps (Argo CD), applies the dedicated-hub root
   ApplicationSet, enables the console plugin, seeds the Quay secret. ~5–10 min;
   Argo then fans out the platform for ~15–20 min.

2. **Watch convergence:**

   ```bash
   oc -n openshift-gitops get applications.argoproj.io
   ```

   > ⚠️ Use the **fully-qualified** `applications.argoproj.io`. Once ACM installs,
   > it registers `applications.app.k8s.io`, which shadows the short name — a bare
   > `oc get applications` then returns "No resources found".

3. **Submariner gateways** — on self-managed IPI the add-on **auto-labels** them
   (it has the cluster's cloud credentials); otherwise label two workers:

   ```bash
   oc label node <worker-1> <worker-2> submariner.io/gateway=true
   ```

4. **(Optional) Provider console** — the admin UI. Follow
   [§3.5](aws-4-cluster-install.md#35-create-the-provider-console-secrets). Skip it
   if you deploy models via the direct `LLMInferenceService` path.

## End state — what "done" looks like

- **Grid ID** minted in `redhat-ai-grid/grid-bootstrap-state`, the
  `grid-bootstrap-membership-hub` policy **Compliant**.
- MaaS shared state (maas-db **primary**, Keycloak, Limitador Redis) and
  observability (ODF, o11y) **Healthy**.
- A dedicated hub has **no `GridNetwork` CRD** — correct; GridNetworks live on the
  sites, not the hub.
- All ~22 Argo apps `Synced/Healthy` **except** the ones below.

### Non-green apps that are benign (and why)

| App | Typical state | Why it's fine |
|---|---|---|
| `acm-submariner-local-cluster` | Synced / **Degraded** | `SubmarinerConnectionDegraded: no connections on gateways` — **no peer yet**. Clears when the first spoke joins. |
| `console` | OutOfSync / **Degraded** (§3.5 skipped) · OutOfSync / **Healthy** (after §3.5) | Degraded = optional console not set up. After §3.5 it stays `OutOfSync` only because its Secrets are created out-of-band — **cosmetic**, the pod runs. |
| `keycloak`, `limitador-redis` | briefly OutOfSync / **Healthy** | Harmless field drift (a controller/webhook rewrites a field) while settling; converge to `Synced/Healthy`. |
| `grid-bootstrap` | briefly OutOfSync / **Healthy** | Its CA-Job sync hooks clean up after minting the grid ID; converges to `Synced` once the membership resources (`global` `ManagedClusterSetBinding`, membership Policies) apply. |

`Healthy` is the signal that matters; `OutOfSync` alone is not a fault here.

## Transient states during convergence (self-heal — don't intervene)

- **Early `Missing`/`Progressing`** (`grid-bootstrap`, `acm-models`,
  `ai-grid-spokes`, `rhoai`, `odf`): waiting on **`MultiClusterHub` to reach
  `Running`**; they generate and converge afterward. `odf` appears only once
  `local-cluster` registration carries the `openshiftVersion-major-minor` label.
- **`grid-bootstrap` CA Job `ImagePullBackOff`**: the quay.io/rhoai image mirror
  needs a **one-time node reboot** to activate. The pull succeeds — and the grid ID
  mints — once the `worker` MachineConfigPool finishes updating
  (`oc get mcp worker`).
- **`rhoai` Degraded: "No valid ManagedClusterSetBindings found"**: waiting for
  grid-bootstrap to apply the `global` binding in `redhat-ai-grid`; resolves when
  grid-bootstrap finishes.

## Verify

```bash
oc get configmap -n redhat-ai-grid grid-bootstrap-state -o jsonpath='{.data.gridId}{"\n"}'
oc get policy -n local-cluster | grep membership
oc -n openshift-gitops get applications.argoproj.io
```

Grid ID present, membership policy `Compliant`, and every app `Synced/Healthy`
except the benign set above → the hub is ready. Next: onboard the first spoke as
the ingress site ([§4](aws-4-cluster-install.md#4-spoke-1--ingress)).
