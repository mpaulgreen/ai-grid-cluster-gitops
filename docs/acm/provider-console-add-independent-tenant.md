# Provider console: add an independent tenant (own IdP realm)

Operator guide for adding a **new organization/tenant** through the **AI Grid provider
console** and making it **independently loggable** — its own users can sign in and consume
models end to end (MaaS auth + metering), attributed to that tenant.

The console gets you an org, an identity-provider binding, and a subscription. But a tenant
can only actually **log in** if its OIDC identity provider points at an **upstream Keycloak
realm of its own**. Reusing an existing tenant's realm (the quick way to turn the console's
"IdP configured" column green) collides on the user's email and blocks the broker login.
This guide does both: the console steps **and** the dedicated upstream realm.

> This repo is public. Use **placeholders only** — no cluster endpoints, org UUIDs, tokens,
> or secrets in git. The broker client secret lives in a Kubernetes Secret, never committed.

## How a tenant is wired

- A **tenant** in the `saas` broker realm is an **organization** linked to an **identity
  provider** (an OIDC config: issuer + client_id/secret + endpoints). The console stores the
  IdP summary as the Keycloak group attribute `ai-grid/identity-provider` (that attribute is
  what turns the console's **"IdP configured"** column green).
- The `saas` IdP **brokers** to an **upstream realm** that actually holds the tenant's users
  and signs their tokens. The example realms `grid-tenant-1-idp` / `grid-tenant-2-idp` are
  exactly these upstream realms.
- A **subscription** grants one or more models to the tenant's user **groups** and enforces
  token limits. The console writes it to the catalog repo; Argo delivers a `MaaSSubscription`
  to the ingress.
- At login, the `saas` IdP's mappers inject the tenant's identity. The **"AI Grid org id"**
  mapper is `hardcoded-attribute-idp-mapper` (`maas_org_id = <org uuid>`), so `org_id` is
  stamped regardless of which upstream realm the user came from — that is what makes the
  subscription resolve.

## Why the dedicated realm is required (the collision)

| Symptom | Root cause | Fix |
|---|---|---|
| Broker login halts: `broker login stopped before the registered redirect URI` | The `saas` realm's first-broker-login flow has `idp-create-user-if-unique = REQUIRED`. If two saas brokers point at the **same** upstream realm with the **same** user, the user's email already has a `saas` account, so the second broker's headless login is stopped for account-linking. | Give the new tenant its **own** upstream realm with a **distinct** user email. |

## Prerequisites

- Hub cluster context (`<HUB_CTX>`) and the ingress context (`<INGRESS_CTX>`) in kubeconfig.
- The tenant's **org** already created in the console (note its **org UUID** `<ORG_UUID>` and
  its IdP alias `<TENANT>`, e.g. `grid-tenant-3`).
- Keycloak admin creds + a test-user password in the `keycloak-secrets` Secret (ns `maas-db`).
- Template realm: [`apps/keycloak/components/examples/grid-tenant-1-idp-realm.json`](../../apps/keycloak/components/examples/grid-tenant-1-idp-realm.json).

Shared shell setup (all steps below assume these):

```sh
HUB_CTX=<HUB_CTX>; NS=maas-db
KC=https://$(oc --context "$HUB_CTX" -n $NS get route keycloak -o jsonpath='{.spec.host}')
TENANT=<TENANT>                 # the saas IdP alias, e.g. grid-tenant-3
ADMIN_TOKEN() {                 # mint a fresh master-realm admin token on demand
  AU=$(oc --context "$HUB_CTX" -n $NS get secret keycloak-secrets -o jsonpath='{.data.KC_BOOTSTRAP_ADMIN_USERNAME}' | base64 -d)
  AP=$(oc --context "$HUB_CTX" -n $NS get secret keycloak-secrets -o jsonpath='{.data.KC_BOOTSTRAP_ADMIN_PASSWORD}' | base64 -d)
  curl -sk "$KC/realms/master/protocol/openid-connect/token" -d grant_type=password \
    -d client_id=admin-cli -d "username=$AU" -d "password=$AP" \
    | python3 -c 'import sys,json;print(json.load(sys.stdin)["access_token"])'
}
```

## Part A — create the tenant in the console

1. **Organizations → Create** — name it, set a domain, and configure the identity provider
   (issuer, client id `saas-broker`, client secret). This writes the org + its
   `ai-grid/identity-provider` attribute (column goes green). Note the **org UUID**.
2. **Subscriptions → Create subscription** — pick the org, add a **Ready** model (e.g.
   `e2e-ccp-cpu`), and the user **group** your tenant's tokens will carry (e.g.
   `ai-grid-users`). Leave **Priority 0** unless the same org has another subscription for the
   same model. Save; it goes `Pending → Active` once Argo delivers it to the ingress:

   ```sh
   oc --context <INGRESS_CTX> -n models-as-a-service get maassubscription,maasauthpolicy | grep "$TENANT"
   ```

At this point the org/IdP/subscription exist, but a real **login** still needs its own realm.

## Part B — build the dedicated upstream realm `<TENANT>-idp`

### B1. Render the realm JSON

Copy the template and change only: realm name → `<TENANT>-idp`; the `saas-broker` client
`secret` → a **newly generated** secret; its `redirectUris` / `post.logout.redirect.uris` →
`$KC/realms/saas/broker/$TENANT/endpoint`(`/logout_response`); the user's **UUID** (fresh)
and **email** (`alice@<tenant>.test`, a distinct address); the password → your test-user
value. **Omit the `components` block** — its signing-keystore + user-profile entries carry
**fixed ids** that would collide with the template's realm, and the keystore points at a JKS
that only exists for tenant-1. Keycloak then generates default signing keys; the saas IdP
validates tokens via the realm's live JWKS.

```sh
SP=$(mktemp -d)
export KC TENANT
export T1PASS=$(oc --context "$HUB_CTX" -n $NS get secret keycloak-secrets -o jsonpath='{.data.GRID_TENANT_1_TEST_USER_PASSWORD}' | base64 -d)
export BROKER_SECRET=$(openssl rand -hex 24)
export USERID=$(python3 -c 'import uuid;print(uuid.uuid4())')
export OUT="$SP/$TENANT-idp-realm.json"
printf '%s' "$BROKER_SECRET" > "$SP/broker-secret.txt"   # needed by B3/B4

python3 - <<'PY'
import os, json
KC=os.environ["KC"]; T=os.environ["TENANT"]; S=os.environ["BROKER_SECRET"]
UID=os.environ["USERID"]; PW=os.environ["T1PASS"]
realm={
  "realm":f"{T}-idp","keycloakVersion":"26.8.0",
  "accessTokenLifespan":21600,"ssoSessionIdleTimeout":21600,
  "enabled":True,"loginWithEmailAllowed":True,
  "clients":[{
    "clientId":"saas-broker","name":f"SaaS broker for {T}","enabled":True,
    "protocol":"openid-connect","clientAuthenticatorType":"client-secret","secret":S,
    "publicClient":False,"standardFlowEnabled":True,"directAccessGrantsEnabled":False,
    "redirectUris":[f"{KC}/realms/saas/broker/{T}/endpoint"],
    "attributes":{"post.logout.redirect.uris":f"{KC}/realms/saas/broker/{T}/endpoint/logout_response"},
    "defaultClientScopes":["profile","email"],
    "protocolMappers":[
      {"name":"MaaS tenant groups","protocol":"openid-connect","protocolMapper":"oidc-group-membership-mapper",
       "config":{"claim.name":"groups","full.path":"false","id.token.claim":"true","userinfo.token.claim":"true","access.token.claim":"false"}},
      {"name":"MaaS roles","protocol":"openid-connect","protocolMapper":"oidc-usermodel-client-role-mapper",
       "config":{"usermodel.clientRoleMapping.clientId":"saas-broker","usermodel.clientRoleMapping.rolePrefix":"","claim.name":"roles","jsonType.label":"String","multivalued":"true","id.token.claim":"true","userinfo.token.claim":"true","access.token.claim":"false"}}]}],
  "roles":{"client":{"saas-broker":[
    {"name":"admins","description":"Administers the organization in AI Grid: sent in the roles claim."},
    {"name":"users","description":"Uses the organization's models in AI Grid: sent in the roles claim."}]}},
  "groups":[{"name":"ai-grid-admins"},{"name":"ai-grid-users"}],
  "users":[{
    "id":UID,"username":"alice","email":f"alice@{T}.test","emailVerified":True,"enabled":True,
    "firstName":"Alice","lastName":"Tenant","groups":["/ai-grid-admins","/ai-grid-users"],
    "clientRoles":{"saas-broker":["admins"],"realm-management":["view-users","query-users","query-groups","query-clients","manage-users"]},
    "credentials":[{"type":"password","value":PW,"temporary":False}]}]}
json.dump(realm,open(os.environ["OUT"],"w"),indent=2)
print("wrote",os.environ["OUT"])
PY
```

> The email is `alice@<tenant>.test` — any address not already used by another tenant's user.
> Reusing the tenant-1 **password value** lets the smoke test run with only `BROKER_HINT`
> overridden (no new `keycloak-secrets` key).

### B2. Import the realm

```sh
TOKEN=$(ADMIN_TOKEN)
curl -sk -o /dev/null -w 'import HTTP %{http_code}\n' -X POST "$KC/admin/realms" \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' --data-binary @"$OUT"
# expect 201
```

### B3. Update the console's client-secret Secret

The console created `<TENANT>-idp` in ns `ai-grid-idp-secrets` (key `client-secret`). Point it
at the new broker secret so the console stays consistent:

```sh
S=$(cat "$SP/broker-secret.txt")
oc --context "$HUB_CTX" -n ai-grid-idp-secrets patch secret "$TENANT-idp" --type merge \
  -p "{\"data\":{\"client-secret\":\"$(printf '%s' "$S" | base64)\"}}"
```

### B4. Repoint the tenant's saas IdP at `<TENANT>-idp`

Rewrite the IdP's issuer + endpoints from whatever realm it was created against to
`<TENANT>-idp`, and set the client secret:

```sh
TOKEN=$(ADMIN_TOKEN); S=$(cat "$SP/broker-secret.txt")
BASE="$KC/admin/realms/saas/identity-provider/instances/$TENANT"
python3 - "$BASE" "$TOKEN" "$S" "$TENANT" <<'PY'
import sys,json,ssl,urllib.request
base,token,secret,tenant=sys.argv[1:5]
ctx=ssl.create_default_context(); ctx.check_hostname=False; ctx.verify_mode=ssl.CERT_NONE
def req(m,u,d=None):
    r=urllib.request.Request(u,data=(json.dumps(d).encode() if d is not None else None),method=m)
    r.add_header("Authorization",f"Bearer {token}")
    if d is not None: r.add_header("Content-Type","application/json")
    return urllib.request.urlopen(r,context=ctx)
idp=json.load(req("GET",base)); c=idp["config"]
import re
for k in ("authorizationUrl","issuer","jwksUrl","logoutUrl","tokenUrl","userInfoUrl"):
    if k in c: c[k]=re.sub(r"/realms/[^/]+-idp", f"/realms/{tenant}-idp", c[k])
c["clientSecret"]=secret
print("PUT HTTP", req("PUT",base,idp).status)   # expect 204
PY
```

### B5. Cleanup (only if you used the shared-realm shortcut first)

If, to green the column earlier, you added `…/broker/<TENANT>/endpoint` to **another** realm's
`saas-broker` client, remove it there now — the new realm's own client carries it:

```sh
TOKEN=$(ADMIN_TOKEN)
# in the realm you borrowed (e.g. grid-tenant-1-idp), drop the <TENANT> redirect URI
# from its saas-broker client's redirectUris, then PUT the client back.
```

## Verify

```sh
# realm serves discovery + a signing key
curl -sk "$KC/realms/$TENANT-idp/.well-known/openid-configuration" | python3 -c 'import sys,json;print(json.load(sys.stdin)["issuer"])'
curl -sk "$KC/realms/$TENANT-idp/protocol/openid-connect/certs" | python3 -c 'import sys,json;print("keys:",len(json.load(sys.stdin)["keys"]))'

# saas IdP now points at <TENANT>-idp
TOKEN=$(ADMIN_TOKEN)
curl -sk "$KC/admin/realms/saas/identity-provider/instances/$TENANT" -H "Authorization: Bearer $TOKEN" \
  | python3 -c 'import sys,json;print("issuer:",json.load(sys.stdin)["config"]["issuer"])'
```

End-to-end smoke test (hub context current; the tenant user's password equals the tenant-1
test value, so only `BROKER_HINT` is overridden):

```sh
BROKER_HINT=$TENANT EXPECT_MODEL=e2e-ccp-cpu GATEWAY_KUBE_CONTEXT=<INGRESS_CTX> \
  docs/maas-oidc-smoke/scripts/maas-oidc-smoke.sh alice
```

Expected: broker login completes → token `org_id=<ORG_UUID>` → `/v1/subscriptions` shows only
the tenant's subscription → chat `HTTP 200` on the model + rate-limit `429`, attributed to the
tenant.

## Notes

- A realm built this way is a **demo/test** tenant: **default-generated signing keys** (not
  the cert-manager JKS the GitOps example realms mount) and **not GitOps-reconciled**. For a
  permanent tenant, add the realm to `apps/keycloak` with a stable signing key (see
  [`apps/keycloak/README.md`](../../apps/keycloak/README.md)) so realm-sync owns it.
- Everything here is additive and isolated; the org, the realm, the subscription, and the
  Secret are deletable later. The hardcoded `maas_org_id` mapper is why the subscription
  resolves even though the upstream realm changed.
