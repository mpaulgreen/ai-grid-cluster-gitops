# CLAUDE.md

Context for Claude Code when **operating/deploying this fork** of the AI Grid
GitOps tenant. For repo and contributor conventions (project layout, GitOps
principles, build/validate commands, commit style, security) see
[AGENTS.md](AGENTS.md) — this file is the operator companion, not a replacement.

> Environment-specific state (cluster contexts, domains, grid IDs, progress) is
> **not** in git — this fork is public and AGENTS.md forbids committing runtime
> data. It lives in `CLAUDE.local.md` (git-ignored). Read that for "where are we".

## What this is

A fork used to deploy a RedHat AI Grid across self-managed OpenShift (IPI)
clusters on AWS: one **dedicated ACM hub** plus **ingress** and **inference**
spokes. Argo CD on the hub reconciles this fork; two labels on a `ManagedCluster`
(`ai-grid/enabled=true` + `ai-grid/role`) drive each site's fan-out.

## Deploying this fork

- **Full guide:** [docs/acm/aws-4-cluster-install.md](docs/acm/aws-4-cluster-install.md)
  (hub → ingress → inference, with end-state verification per phase).
- **Concise command runbook:** [docs/acm/hub-runbook.md](docs/acm/hub-runbook.md).
- **It's a fork:** Argo sources must point at it. Repoint with
  `scripts/set-tenant-repo.sh <fork-url> <branch>`, then commit + push; verify with
  `scripts/set-tenant-repo.sh --check`. Audit
  `cluster-config/cluster-admins.yaml` (every entry gets cluster-admin) before
  bootstrap.
- **Bootstrap** a dedicated hub with `BOOTSTRAP_PROFILE=dedicated-hub ./bootstrap.sh`
  (needs `RHOAI_QUAY_PULL_SECRET`).

### Provider console / multi-tenancy

- **Add an independent console tenant:**
  [docs/acm/provider-console-add-independent-tenant.md](docs/acm/provider-console-add-independent-tenant.md)
  (own upstream realm → saas broker IdP → subscription, then smoke test).
- **Serve console-deployed models:**
  [docs/acm/provider-console-model-serving.md](docs/acm/provider-console-model-serving.md)
  (run models created from the console on the public vLLM CPU image).
- **Deploy a model + wire MaaS without GitOps** (standalone ACM Policies applied
  straight on the hub): [docs/poc/models/model-deploy-policy.yaml](docs/poc/models/model-deploy-policy.yaml)
  (serving: `LLMInferenceService` + `NetworkPolicy` → inference; catalog:
  `ExternalModel` + `MaaSModelRef` → ingress) and
  [docs/poc/subs/sub-deploy-policy.yaml](docs/poc/subs/sub-deploy-policy.yaml)
  (`MaaSSubscription` + `MaaSAuthPolicy` → ingress). Proven end-to-end (chat 200 +
  rate-limit 429). See gotcha #11.

## Hard-won gotchas (don't rediscover these)

1. **`oc get applications` is shadowed.** Once ACM installs, its
   `applications.app.k8s.io` CRD shadows the short name — always query Argo apps as
   `oc -n openshift-gitops get applications.argoproj.io`, and from the **hub**
   context (Argo CD runs only on the hub; a bare name on a spoke errors).
2. **maas-db Postgres image is pinned, keep it so.** CNPG's default image floats;
   an unpinned primary vs a later-created replica drift across a PG **major**
   version and the replica crashes with
   `FATAL: database files are incompatible with server`.
   `apps/maas-db/primary/10-primary.yaml` and
   `apps/maas-db/read-clusters/10-read-replica.yaml` pin `imageName` — don't drop it.
3. **Pre-installed cert-manager → label the spoke.** If you install cert-manager on
   a spoke yourself (e.g. for Let's Encrypt before onboarding), set
   `ai-grid/platform-cert-manager=true` **before** the role label, or the rhoai
   chart installs a conflicting second copy (OLM `TooManyOperatorGroups`). Install
   cert-manager via `apps/cert-manager/manifests` (matching operator names) so it's
   adopted cleanly.
4. **Submariner auto-labels gateways on self-managed IPI** (it has the cluster's
   cloud creds) — verify with `oc get nodes -l submariner.io/gateway=true`; only
   hand-label where it can't (bare metal / no creds).
5. **`RHOAI_STAGE_PULL_SECRET` is only for the model serving runtime.** The hub and
   ingress need only `RHOAI_QUAY_PULL_SECRET`; `rhaii`/`registry.stage.redhat.io` is
   just the model's vLLM image. A **stage-free** path serves the model with the
   public llm-d simulator: [docs/acm/examples/facebook-opt-125m-sim.yaml](docs/acm/examples/facebook-opt-125m-sim.yaml)
   (random output — proves the grid path, not real inference).
6. **Context-check scripts are many-contexts-safe now.** `check-hub-ready.sh` and
   `import-managed-cluster.sh` used `grep -Fxq` under `set -o pipefail`, which
   SIGPIPE'd `kubectl` with a long kubeconfig and gave a false "context not found";
   fixed to `grep -Fx … >/dev/null`.
7. **Spoke import can deadlock on namespace GC.** `import-managed-cluster.sh` may
   fail with `cluster namespace "<name>" is terminating` — ACM's
   `managedcluster-import-controller` GCs the just-created cluster namespace during
   the orphan window before the ManagedCluster exists (any name; MCE stays healthy).
   Fix: create the `ManagedCluster` first (`hubAcceptsClient: true`, no namespace),
   confirm the namespace stays Active, then rerun the import. See §4.2
   troubleshooting. The ACM cluster name is arbitrary, so a wedged name can be
   swapped for a fresh one.
8. **Topology facts:** ODF here is **MCG-only** (no Ceph, no extra data disks); a
   **dedicated hub has no GridNetwork CRD** (GridNetworks live on sites);
   `SITES=0` on an ingress-only `GridNetwork` is expected until an inference peer
   with models joins; MetalLB is skipped on AWS (cloud LBs).
9. **Each console tenant needs its OWN upstream realm.** Reusing one `*-idp` realm
   across tenants collides on the user **email**: the saas broker's first-broker-login
   `idp-create-user-if-unique = REQUIRED` halts a headless login (*"stopped before the
   registered redirect URI"*) once that upstream email already has a saas shadow
   account from another tenant. Mirror
   `apps/keycloak/components/examples/grid-tenant-1-idp-realm.json` per tenant with a
   distinct user email, and **omit the `components` block** (its JKS keystore only
   exists for tenant-1) so Keycloak generates default signing keys. Full flow:
   [docs/acm/provider-console-add-independent-tenant.md](docs/acm/provider-console-add-independent-tenant.md).
10. **`MaaSSubscription.spec.organization.id` is immutable.** The webhook rejects an
    in-place patch, so an Argo sync that changes it stays OutOfSync. To move a
    subscription to a different org, **delete + recreate**; set the annotation
    `maas.opendatahub.io/retain-api-keys-on-delete: "true"` first to preserve its API
    keys across the recreate.
11. **A model (and its MaaS wiring) can be delivered by an ACM Policy applied
    directly on the hub — no Argo/Git.** Wrap the catalog CRs in a `Policy` →
    `ConfigurationPolicy`, split by `ai-grid/role`: serving (`LLMInferenceService` +
    `NetworkPolicy`) → `inference,combined`; catalog (`ExternalModel` + `MaaSModelRef`)
    and the subscription (`MaaSSubscription` + `MaaSAuthPolicy`) → `ingress,combined`.
    ACM's propagator fans them to the spokes exactly as for the GitOps-delivered
    policies — **GitOps delivers to the hub; ACM delivers hub→spokes** either way.
    Working examples in `docs/poc/`. **Testing gotcha:** `maas-oidc-smoke.sh` mints an
    *un-targeted* API key, so when a user has several subscriptions the gateway binds it
    to a default one and `EXPECT_MODEL` can fail on the wrong model — prove a specific
    model with a **subscription-scoped** key (from the MaaS portal) and a direct
    `curl $GW/v1/chat/completions`.

## Validate before pushing (no cluster contact)

```sh
scripts/set-tenant-repo.sh --check
bash -n bootstrap.sh docs/acm/cluster-onboarding/import-managed-cluster.sh \
  docs/acm/cluster-onboarding/check-hub-ready.sh scripts/set-tenant-repo.sh
helm lint cluster-config/chart -f cluster-config/values.yaml -f cluster-config/cluster-admins.yaml
```

## Commits

Conventional Commit subjects (see AGENTS.md). **Never commit** runtime data,
secrets, kubeconfigs, or cluster endpoints — this fork is public.
