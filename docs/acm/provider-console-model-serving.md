# Provider console: make deployed models actually serve (and clean orgs/subs)

Operator guide for fixing three things seen in the **AI Grid provider console** on a fork
of this environment:

1. **Models show "Unavailable / Endpoint not serving."**
2. **Subscriptions show "Organization not found"** and models are assigned to **clusters
   that don't exist here** (e.g. `wf-addrew-2`, `wv-addrew-3`).
3. **Organizations show "No identity provider configured in AI grid."**

All three are **configuration / inherited-content** issues, not code bugs. This guide has a
**config-only path** (Part 1, no fork) and a **build-your-own-images path** (Part 2, when a
values override isn't enough). Nothing here is applied automatically — work through it step
by step.

> This repo is public. Keep **placeholders only** — no cluster endpoints, tokens, or
> secrets in git. The IdP client secret is a Kubernetes Secret, never committed.

## How the console is wired

- The **console** (`ai-grid-cloud/ai-grid-provider-console`: React/PatternFly frontend + a
  Go **BFF**) and the **backend** (`ai-grid-cloud/ai-grid-provider-backend`: Go gRPC) run as
  **one pod on the hub** (plus a kube-auth-proxy sidecar), deployed by
  [apps/console/application.yaml](../../apps/console/application.yaml) from the console
  **Helm chart** (`charts/ai-grid-provider-console`, pinned to a reviewed commit).
- When an admin publishes a model or a subscription, the backend **writes YAML as a git
  commit** to the catalog repo (this fork uses `mpaulgreen/ai-grid-shared-catalog`), and
  `apps/acm-models` delivers it to the sites. So the console is a *content plane*; the
  catalog repo is its store.

## Why each problem happens (the levers)

| Symptom | Root cause | File / knob |
|---|---|---|
| Models "Unavailable / not serving" | Deploy-model **CPU hardware** uses the **RHAII** image `registry.redhat.io/rhaii/vllm-cpu-rhel9@sha256:…`, which won't pull without the stage secret | chart `console.models.hardware` (cpu `image`); `bff/internal/config/hardware.go` (`cpuImage`); served to the UI via `GET /api/v1/config` (`MODEL_HARDWARE`) |
| Phantom clusters / "Organization not found" | **Inherited stale content** — the catalog fork was copied from the upstream `ai-grid-1` env with demo models/subs targeting clusters/orgs that don't exist here | `catalog/models/*`, `catalog/subscriptions/*`, `catalog/clusters/{wf-addrew-2,wv-addrew-3,…}` in the catalog fork |
| Org "No identity provider configured" | The org has no OIDC IdP registered | `internal/servers/identity_provider.go` — an org IdP is an OIDC config (issuer/client_id/client_secret/urls), stored as Keycloak group attribute `ai-grid/identity-provider`; set via the console |

The per-deploy image comes from the request (`internal/servers/models_server.go`,
`spec.main.image`); the wizard's Hardware choice fills it in — so overriding the hardware
image is enough to change what deployed models run.

---

## Part 1 — Config-only fix (no fork; do this first)

### 1a. Choose a non-RHAII CPU serving image (decide first)
- **Public vLLM CPU image** — real inference; must serve OpenAI on `:8000` and honor the
  KServe `model.uri` like the RHAII build. (Public CPU vLLM images are uncommon — verify it
  pulls and serves before wiring it.)
- **Your own image** — build/push a vLLM CPU image to a registry you control.
- **Keep RHAII + `RHOAI_STAGE_PULL_SECRET`** — real inference, zero image change (the path
  this environment set out to avoid; listed for completeness).

> The llm-d **sim** image does **not** fit this path: it needs a different `command`/`args`
> (`--model/--port/--ssl-*`) that the Hardware config can't set (it sets only image + env +
> resources + `VLLM_ADDITIONAL_ARGS`). The sim is fine for a repo-committed
> `LLMInferenceService` (as `facebook-opt-125m` uses), but not for a console deploy.

### 1b. Override the CPU hardware image (one gitops edit, no fork)
In [apps/console/application.yaml](../../apps/console/application.yaml), under
`spec.sources[0].helm.valuesObject.console`, add the full `models.hardware` list and change
only the `cpu` entry's `image`/`imageName`:

```yaml
console:
  perses: { ... }              # keep existing block
  models:
    hardware:
      - id: nvidia-gpu
        label: NVIDIA GPU
        description: For clusters with NVIDIA GPUs.
        accelerator: nvidia.com/gpu
        defaults: { accelerators: 1, cpu: "2", memory: 16Gi }
      - id: cpu
        label: CPU only
        description: For x86_64 clusters without GPUs.
        image: <CHOSEN_PUBLIC_IMAGE>          # replaces the RHAII image
        imageName: <label, e.g. "vLLM CPU (public)">
        env: { OMP_NUM_THREADS: "4", VLLM_CPU_KVCACHE_SPACE: "4" }
        defaults: { cpu: "4", memory: 8Gi }
```

Commit + push; Argo redeploys the console pod. Confirm via the wizard or `GET /api/v1/config`
that CPU now shows the new image.

### 1c. Clean the inherited stale catalog content (catalog fork)
In the catalog fork (`main`), delete the upstream leftovers and prune references:
- `catalog/models/{demo-1106-cpu, demo-run-cpu, e2e-ccp-cpu}/`
- `catalog/subscriptions/{demo-1106-sub.yaml, demo-run-sub.yaml}`
- `catalog/clusters/{ai-grid-2, wf-addrew-2, wv-addrew-3}/`
- references to the above in `catalog/ingress/kustomization.yaml`

Commit → Argo prunes the matching MaaS objects on the ingress. (Alternative to deleting
`e2e-ccp-cpu`: retarget it to `inference-1`/`inference-2` with a pullable image — same as a
fresh deploy.)

### 1d. Configure each org's IdP (console UI)
Organizations → **Grid Tenant 1** → configure identity provider: `issuer` = your Keycloak
`saas` realm URL; `client_id` = an OIDC client in that realm; `client_secret` = stored as a
Secret (name per the console; **never in git**); scopes `openid profile email`; auth/token/
userinfo URLs if prompted. Repeat for **Grid Tenant 2**. Clears the warning.

### 1e. Deploy a real model + verify
Deploy-model wizard → model (`hf://…` uri) → Hardware **CPU** (new image) → Clusters
**inference-1 / inference-2** → Save. Verify:
- a commit lands in the catalog fork and Argo delivers it;
- `LLMInferenceService` **Ready** and `InferenceProvider EndpointLive=True` on the sites;
- console **Availability = Available**; `/v1/models` lists it; a chat completion returns 200.

---

## Part 2 — Fork & build your own images (only when a values override isn't enough)

Use this to change the chart's baked defaults, the frontend/BFF, or backend logic, or to
self-host the images instead of `ghcr.io/ai-grid-cloud`.

### 2a. Fork both repos
- `ai-grid-cloud/ai-grid-provider-backend` → your org
- `ai-grid-cloud/ai-grid-provider-console` → your org
- **Keep them paired:** the console's `.backend-api-version` pins the backend commit (the
  frontend is generated from the backend proto). For a backend **API** change, regenerate
  the console (`make backend-pin` + codegen); for non-API changes, keep the commits aligned.

### 2b. Make the change
- **Console (common):** `charts/ai-grid-provider-console/values.yaml` → bake the CPU
  `console.models.hardware` image (so it isn't carried in the Application), or edit
  frontend/BFF code.
- **Backend (only if needed):** Go under `internal/servers/*`.

### 2c. Build & publish the images
- Enable **Actions** on each fork; run the **`publish-image`** workflow (it is
  `workflow_dispatch`). It publishes **digest-pinned** images to
  `ghcr.io/<your-org>/ai-grid-provider-console` and `…/ai-grid-provider-backend`.
- Make those GHCR packages **public**, or add an `imagePullSecret` for the
  `ai-grid-provider-console` namespace (chart `imagePullSecrets`).
- Record each new `tag` + `digest`.

### 2d. Point the gitops install at your fork / images
Edit [apps/console/application.yaml](../../apps/console/application.yaml):
- `sources[0].repoURL` → your **console fork** — only if you changed the **chart** (the
  chart applies cluster-scoped RBAC with cluster-admin, so **pin a reviewed commit**).
- `sources[0].targetRevision` → your console fork commit.
- `helm.valuesObject.images.console` → your console image `tag` + `digest`.
- `helm.valuesObject.images.backend` → your backend image `tag` + `digest` (aligned with
  `.backend-api-version`).
- `authProxy` stays `quay.io/opendatahub/odh-kube-auth-proxy`.

Commit + push → Argo syncs the new pod. If you changed only images (not the chart), keep the
upstream chart repo/commit and change just the `images.*` values.

### 2e. Your own vLLM CPU model image
Build vLLM CPU from a Dockerfile you control, push to a public registry (or add a pull
secret to `ai-grid-internal-models`), and set it as the `console.models.hardware` CPU
`image` (1b / 2b). It must serve OpenAI on `:8000` and honor `model.uri`.

---

## End state (verification)
- Console **Models**: your model `Available / Endpoint serving`; the stale demo models gone.
- **Subscriptions**: no "Organization not found".
- **Organizations**: Grid Tenant 1/2 show a configured IdP (no warning).
- Cluster side: `LLMInferenceService` Ready + `InferenceProvider EndpointLive=True` on
  inference-1/2; the ingress `dial.json` lists it; a tenant chat completion returns 200.
- No `rhaii` image anywhere (unless you chose the stage-secret option).

## Safety notes
- `apps/console` self-heals (prune + selfHeal); its chart applies cluster-scoped RBAC + a
  ValidatingAdmissionPolicy with cluster-admin → **pin a reviewed commit** for any fork
  chart change.
- Catalog deletions **prune live MaaS objects** on the ingress — expected.
- Nothing secret or endpoint-specific goes into the public gitops or catalog repos.
