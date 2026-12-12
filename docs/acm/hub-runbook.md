# AI Grid dedicated-hub — runbook

Every command to stand up a **dedicated** AI Grid hub, in order. For the "why" of
any step see [§3 of the install guide](aws-4-cluster-install.md#3-hub).
Placeholders: `<fork>` your GitHub user/org, `<branch>` your deployment branch,
`<hub-domain>` the hub cluster domain.

## 1. Provision the hub cluster

Self-managed OpenShift (IPI) on AWS. `install-config.yaml` sizing:

```yaml
compute:
- name: worker
  platform: {aws: {type: m5.4xlarge, zones: [ca-central-1a, ca-central-1b, ca-central-1d]}}
  replicas: 5
controlPlane:
  name: master
  platform: {aws: {type: m5.2xlarge, rootVolume: {size: 120, type: gp3},
             zones: [ca-central-1a, ca-central-1b, ca-central-1d]}}
  replicas: 3
```

```bash
openshift-install create cluster --dir <install-dir>
# dedicated topology: do NOT untaint the masters. Set gp3 as the default StorageClass.
```

## 2. Configure the fork (from your fork checkout)

```bash
scripts/set-tenant-repo.sh https://github.com/<fork>/ai-grid-cluster-gitops.git <branch>
# edit cluster-config/cluster-admins.yaml  ->  cluster_admins: []   (or your admins)
git commit -am "Configure fork sources and hub administrators"
git push origin <branch>
scripts/set-tenant-repo.sh --check          # expect: NN files point at <fork>
```

## 3. Log in to the hub

```bash
oc login --server=https://api.<hub-domain>:6443 -u <cluster-admin>
```

## 4. Export the Quay pull secret

```bash
export RHOAI_QUAY_PULL_SECRET=$(jq -r '.auths["quay.io"].auth' ~/.config/containers/auth.json)
# alt (raw creds): export RHOAI_QUAY_PULL_SECRET=$(printf '%s' 'USER:PASS' | base64 | tr -d '\n')
# RHOAI_STAGE_PULL_SECRET is NOT needed for the hub (add it before inference sites).
```

## 5. Bootstrap

```bash
BOOTSTRAP_PROFILE=dedicated-hub ./bootstrap.sh    # ~5-10 min; Argo then fans out ~15-20 min
```

## 6. Hub readiness check

```bash
docs/acm/cluster-onboarding/check-hub-ready.sh --hub-context <hub-context>
```

## 7. Watch convergence

```bash
# use the FULLY-QUALIFIED name: ACM registers applications.app.k8s.io which shadows the short name
oc -n openshift-gitops get applications.argoproj.io
oc get multiclusterhub -n open-cluster-management multiclusterhub   # wait for STATUS=Running
```

## 8. Submariner gateways

```bash
oc get nodes -l submariner.io/gateway=true          # self-managed IPI: already auto-labeled
# otherwise label two workers:
oc label node <worker-1> <worker-2> submariner.io/gateway=true
```

## 9. Verify

```bash
oc get configmap -n redhat-ai-grid grid-bootstrap-state -o jsonpath='{.data.gridId}{"\n"}'
oc get policy -n local-cluster | grep membership          # expect Compliant
oc -n openshift-gitops get applications.argoproj.io        # all Synced/Healthy except the table below
```

## 10. (Optional) Provider console

```bash
# a. fork the catalog repo (keeps default branch main)
gh repo fork ai-grid-cloud/ai-grid-shared-catalog --clone=false

# b. repoint catalog refs to your fork (leaves ai-grid-provider-console.git alone)
for f in apps/console/application.yaml \
         apps/acm-models/hub/catalog-03-appprojects.yaml \
         apps/acm-models/hub/catalog-04-applicationsets.yaml; do
  sed -i '' 's|ai-grid-cloud/ai-grid-shared-catalog|<fork>/ai-grid-shared-catalog|g' "$f"
done   # GNU sed: drop the '' after -i
grep -rn 'ai-grid-cloud/ai-grid-shared-catalog' apps/ || echo "none ✓"

# c. commit + push
git commit -am "chore(console): point catalog refs at fork"
git push origin <branch>

# d. create a fine-grained PAT at https://github.com/settings/personal-access-tokens/new
#    Only select repositories: <fork>/ai-grid-shared-catalog ; Permissions -> Contents: Read and write

# e. save the token (paste it, Enter, Ctrl-D)
umask 077; cat > ~/ai-grid-catalog-token
chmod 600 ~/ai-grid-catalog-token

# f. wait for the Route, then create the console secrets
oc -n ai-grid-provider-console get route ai-grid-provider-console
AI_GRID_GIT_TOKEN_FILE=~/ai-grid-catalog-token apps/console/create-secrets.sh
# private (non-publicly-trusted) ingress CA instead: prefix with
#   CURL_CA_BUNDLE=/path/to/ingress-ca.crt KEYCLOAK_BACKEND_URL=http://keycloak.maas-db.svc:8080

# g. verify + open the Route URL, sign in with an OpenShift login
oc -n ai-grid-provider-console rollout status deployment/ai-grid-provider-console
oc -n ai-grid-provider-console get pods      # expect 3/3 Running
```

## End state — what "done" looks like

- Grid ID present in `redhat-ai-grid/grid-bootstrap-state`; `grid-bootstrap-membership-hub` policy **Compliant**.
- MaaS state (maas-db **primary**, Keycloak, Limitador Redis) and observability (ODF, o11y) **Healthy**.
- No `GridNetwork` CRD on a dedicated hub (correct — GridNetworks live on the sites).
- All ~22 Argo apps `Synced/Healthy` **except** the table below. `Healthy` is what matters; `OutOfSync` alone is not a fault.

### Non-green apps that are benign (and why)

| App | Typical state | Why it's fine |
|---|---|---|
| `acm-submariner-local-cluster` | Synced / **Degraded** | `SubmarinerConnectionDegraded: no connections on gateways` — no peer yet. Clears when the first spoke joins. |
| `console` | OutOfSync / **Degraded** (step 10 skipped) · OutOfSync / **Healthy** (after step 10) | Degraded = optional console not set up. After step 10 it stays `OutOfSync` only because its Secrets are created out-of-band — cosmetic, pod runs. |
| `keycloak`, `limitador-redis` | briefly OutOfSync / **Healthy** | Harmless field drift while settling; converge to `Synced/Healthy`. |
| `grid-bootstrap` | briefly OutOfSync / **Healthy** | CA-Job sync hooks clean up after minting the grid ID; converges to `Synced` once membership resources (`global` `ManagedClusterSetBinding`, membership Policies) apply. |

### Transient states during convergence (self-heal — don't intervene)

- Early `Missing`/`Progressing` (`grid-bootstrap`, `acm-models`, `ai-grid-spokes`, `rhoai`, `odf`): waiting on `MultiClusterHub` → `Running`; `odf` appears after `local-cluster` gets the `openshiftVersion-major-minor` label.
- `grid-bootstrap` CA Job `ImagePullBackOff`: the quay.io/rhoai image mirror needs a one-time node reboot; clears once the `worker` MachineConfigPool finishes updating (`oc get mcp worker`).
- `rhoai` Degraded `"No valid ManagedClusterSetBindings found"`: waiting for grid-bootstrap to apply the `global` binding in `redhat-ai-grid`.

Next: onboard the first spoke as the ingress site ([§4](aws-4-cluster-install.md#4-spoke-1--ingress)).
