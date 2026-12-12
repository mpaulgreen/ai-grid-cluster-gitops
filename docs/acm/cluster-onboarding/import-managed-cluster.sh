#!/usr/bin/env bash

set -Eeuo pipefail

usage() {
  cat <<'EOF'
Import an existing cluster into ACM.

Usage:
  import-managed-cluster.sh --spoke-context <context> --cluster-name <name> [flags]

Required flags:
  --spoke-context <context>    Kubeconfig context for the target cluster.
  --cluster-name <name>        Stable DNS-1123 ACM cluster name.

Optional flags:
  --registration-sa-namespace <namespace> (upstream OCM only)
                                Namespace containing agent-registration-bootstrap.
  --hub-context <context>      Hub context; defaults to the current context.
  --use-bootstrap-token        Ask clusteradm for a bootstrap token (upstream OCM only).
  --force-internal-endpoint-lookup (upstream OCM only)
                                Pass this option to clusteradm join.
  --yes                        Run after displaying the summary.
  -h, --help                   Show this help.

Environment:
  HUB_CONTEXT                  Default for --hub-context.
  SPOKE_CONTEXT                Default for --spoke-context.
  CLUSTER_NAME                 Default for --cluster-name.
  REGISTRATION_SA_NAMESPACE    Default for --registration-sa-namespace.

The command prints a summary and exits without changing either cluster unless
--yes is supplied.

ACM/MCE hubs use the hub-generated import manifests. Upstream OCM hubs use
clusteradm. Failure to detect the hub type aborts without falling back.
EOF
}

usage_error() {
  printf 'error: %s\n' "$*" >&2
  usage >&2
  exit 2
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

hub_context="${HUB_CONTEXT:-}"
spoke_context="${SPOKE_CONTEXT:-}"
cluster_name="${CLUSTER_NAME:-}"
registration_sa_namespace="${REGISTRATION_SA_NAMESPACE:-}"
use_bootstrap_token=false
force_internal_endpoint_lookup=false
confirmed=false

while [ "$#" -gt 0 ]; do
  case "$1" in
    --hub-context)
      [ "$#" -ge 2 ] || usage_error "$1 requires a value"
      hub_context=$2
      shift 2
      ;;
    --spoke-context)
      [ "$#" -ge 2 ] || usage_error "$1 requires a value"
      spoke_context=$2
      shift 2
      ;;
    --cluster-name)
      [ "$#" -ge 2 ] || usage_error "$1 requires a value"
      cluster_name=$2
      shift 2
      ;;
    --registration-sa-namespace)
      [ "$#" -ge 2 ] || usage_error "$1 requires a value"
      registration_sa_namespace=$2
      shift 2
      ;;
    --use-bootstrap-token)
      use_bootstrap_token=true
      shift
      ;;
    --force-internal-endpoint-lookup)
      force_internal_endpoint_lookup=true
      shift
      ;;
    --yes)
      confirmed=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      usage_error "unknown argument: $1"
      ;;
  esac
done

[ -n "$spoke_context" ] || usage_error "--spoke-context is required"
[ -n "$cluster_name" ] || usage_error "--cluster-name is required"

if [ "$use_bootstrap_token" = true ] && [ -n "$registration_sa_namespace" ]; then
  usage_error "--use-bootstrap-token and --registration-sa-namespace are mutually exclusive"
fi

if [[ ! "$cluster_name" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]]; then
  die "cluster name must be a DNS-1123 label"
fi

[ "${#cluster_name}" -le 63 ] || die "cluster name must be at most 63 characters"

for required_command in kubectl jq; do
  command -v "$required_command" >/dev/null 2>&1 || die "required command not found: $required_command"
done

if [ -z "$hub_context" ]; then
  hub_context="$(kubectl config current-context)"
fi

context_exists() {
  kubectl config get-contexts -o name | grep -Fx -- "$1" >/dev/null
}

context_exists "$hub_context" || die "hub context not found: $hub_context"
context_exists "$spoke_context" || die "spoke context not found: $spoke_context"

[ "$hub_context" != "$spoke_context" ] || die "hub and spoke contexts must be different"

# A failed discovery request must not send an ACM hub down the clusteradm path.
# clusteradm installs an upstream operator in open-cluster-management; ACM then
# installs its operator in open-cluster-management-agent and replaces their shared RBAC.
mce_crd="$(kubectl --context "$hub_context" --request-timeout=15s get crd \
  multiclusterengines.multicluster.openshift.io --ignore-not-found -o name)" \
  || die "cannot detect ACM/MCE on the hub; check access before retrying"
import_method=clusteradm
if [ -n "$mce_crd" ]; then
  import_method=acm
  if [ "$use_bootstrap_token" = true ] || [ -n "$registration_sa_namespace" ] \
    || [ "$force_internal_endpoint_lookup" = true ]; then
    usage_error "token and endpoint-lookup options are only for upstream OCM; ACM uses its generated import manifests"
  fi
else
  command -v clusteradm >/dev/null 2>&1 || die "required command not found for upstream OCM: clusteradm"
fi

get_token_args=(
  --context "$hub_context"
  get token
  --output json
)

if [ "$use_bootstrap_token" = true ]; then
  get_token_args+=(--use-bootstrap-token)
fi

if [ "$import_method" = clusteradm ] && [ "$use_bootstrap_token" != true ]; then
  if [ -z "$registration_sa_namespace" ]; then
    for candidate_namespace in open-cluster-management multicluster-engine; do
      if kubectl --context "$hub_context" get serviceaccount \
        -n "$candidate_namespace" agent-registration-bootstrap >/dev/null 2>&1; then
        registration_sa_namespace=$candidate_namespace
        break
      fi
    done
  fi
fi

managed_cluster="$(kubectl --context "$hub_context" --request-timeout=15s \
  get managedcluster "$cluster_name" --ignore-not-found -o json)" \
  || die "cannot read ManagedCluster $cluster_name; refusing to start a new import"
managed_cluster_exists=false
hub_accepted=false
joined=false

if [ -n "$managed_cluster" ]; then
  managed_cluster_exists=true
  hub_accepted="$(jq -r '.spec.hubAcceptsClient == true' <<<"$managed_cluster")"
  joined="$(jq -r 'any(.status.conditions[]?; .type == "ManagedClusterJoined" and .status == "True")' <<<"$managed_cluster")"
fi

hub_apiserver="$(kubectl config view --minify --context "$hub_context" \
  -o jsonpath='{.clusters[0].cluster.server}')"
[ -n "$hub_apiserver" ] || die "failed to determine the hub API server URL"

wait_for_managed_cluster() {
  local attempt
  for attempt in $(seq 1 60); do
    if kubectl --context "$hub_context" get managedcluster "$cluster_name" >/dev/null 2>&1; then
      return 0
    fi
    printf 'Waiting for ManagedCluster %s to be created (%s/60)...\n' "$cluster_name" "$attempt" >&2
    sleep 5
  done
  die "timed out waiting for ManagedCluster: $cluster_name"
}

wait_for_gitops_cluster_secret() {
  local attempt
  local secret_name="${cluster_name}-application-manager-cluster-secret"
  for attempt in $(seq 1 60); do
    if kubectl --context "$hub_context" -n openshift-gitops get secret "$secret_name" >/dev/null 2>&1; then
      return 0
    fi
    printf 'Waiting for Argo CD cluster secret %s (%s/60)...\n' "$secret_name" "$attempt" >&2
    sleep 5
  done
  die "timed out waiting for Argo CD cluster secret: $secret_name"
}

import_with_acm() {
  local attempt import_ready=false
  if [ "$managed_cluster_exists" = false ]; then
    # These identities and initial trust are runtime inputs. All subsequent
    # Applications and policies remain owned by Git/ACM.
    kubectl --context "$hub_context" apply -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: $cluster_name
  labels:
    cluster.open-cluster-management.io/managedCluster: $cluster_name
---
apiVersion: cluster.open-cluster-management.io/v1
kind: ManagedCluster
metadata:
  name: $cluster_name
spec:
  hubAcceptsClient: true
EOF
  elif [ "$hub_accepted" != true ]; then
    kubectl --context "$hub_context" patch managedcluster "$cluster_name" \
      --type=merge -p '{"spec":{"hubAcceptsClient":true}}'
  fi

  # Fetch both parts together and decode both before applying anything on the
  # spoke. Keep the credential-bearing bundle in memory, never in files/arguments.
  for attempt in $(seq 1 60); do
    import_bundle="$(kubectl --context "$hub_context" --request-timeout=15s \
      -n "$cluster_name" get secret "${cluster_name}-import" --ignore-not-found -o json)" \
      || die "cannot read the ACM import Secret; check hub permissions before retrying"
    if [ -n "$import_bundle" ] && printf '%s\n' "$import_bundle" | jq -e \
      'all(.data["crds.yaml"], .data["import.yaml"]; type == "string" and length > 0)' \
      >/dev/null; then
      import_ready=true
      break
    fi
    printf 'Waiting for ACM import manifests for %s (%s/60)...\n' "$cluster_name" "$attempt" >&2
    sleep 5
  done
  [ "$import_ready" = true ] || die "timed out waiting for ACM import manifests for $cluster_name"
  import_crds="$(printf '%s\n' "$import_bundle" | jq -er \
    '.data["crds.yaml"] | @base64d | select(length > 0)' 2>/dev/null)" \
    || die "invalid ACM import CRD data"
  import_manifest="$(printf '%s\n' "$import_bundle" | jq -er \
    '.data["import.yaml"] | @base64d | select(length > 0)' 2>/dev/null)" \
    || die "invalid ACM import manifest data"

  printf '%s\n' "$import_crds" | kubectl --context "$spoke_context" apply -f -
  printf '%s\n' "$import_crds" | kubectl --context "$spoke_context" wait \
    --for=condition=Established --timeout=2m -f -
  # kubectl errors can echo Secret payloads. Report this stage without printing
  # the credential-bearing manifest or its validation errors.
  printf '%s\n' "$import_manifest" | kubectl --context "$spoke_context" apply -f - 2>/dev/null \
    || die "failed to apply ACM import resources on $spoke_context; check access and hub import status, then retry"
  unset import_bundle import_crds import_manifest
}

cleanup() {
  unset hub_info hub_token import_bundle import_crds import_manifest
}
trap cleanup EXIT

cat <<EOF
ACM managed-cluster import

Hub context:      $hub_context
Hub API server:   $hub_apiserver
Spoke context:    $spoke_context
Cluster name:     $cluster_name
Import method:    $import_method
Bootstrap token:  $use_bootstrap_token
Action:           $([ "$managed_cluster_exists" = true ] && printf 'resume registration' || printf 'new import')

This may install the klusterlet on the spoke, accept the cluster on the hub,
and trigger the repository's full application fan-out. Existing registration
state is reused; joined clusters are not reinstalled. An unfinished ACM import
reapplies the hub-generated manifests and waits for registration to complete.
EOF

if [ "$confirmed" != true ]; then
  printf '\nNo changes were made. Rerun with --yes to import the cluster.\n'
  exit 0
fi

if [ "$import_method" = acm ]; then
  if [ "$joined" != true ]; then
    import_with_acm
  fi
elif [ "$managed_cluster_exists" = false ]; then
  if [ -n "$registration_sa_namespace" ]; then
    hub_token="$(kubectl --context "$hub_context" create token \
      --namespace "$registration_sa_namespace" agent-registration-bootstrap \
      --duration=1h)"
    [ -n "$hub_token" ] || die "failed to create a registration service-account token"
  else
    hub_info="$(clusteradm "${get_token_args[@]}")"
    hub_token="$(jq -er '."hub-token" | select(type == "string" and length > 0)' <<<"$hub_info")"
  fi

  join_args=(
    --context "$spoke_context"
    join
    --hub-token "$hub_token"
    --hub-apiserver "$hub_apiserver"
    --cluster-name "$cluster_name"
  )

  if [ "$force_internal_endpoint_lookup" = true ]; then
    join_args+=(--force-internal-endpoint-lookup)
  fi

  clusteradm "${join_args[@]}"
  wait_for_managed_cluster

  hub_accepted="$(kubectl --context "$hub_context" get managedcluster "$cluster_name" \
    -o jsonpath='{.spec.hubAcceptsClient}' 2>/dev/null || true)"
  [ "$hub_accepted" = "true" ] || hub_accepted=false
fi

if [ "$import_method" = clusteradm ] && [ "$joined" != true ]; then
  accept_args=(
    --context "$hub_context"
    --timeout 600
    accept
    --clusters "$cluster_name"
    --wait
  )

  if [ "$registration_sa_namespace" = "multicluster-engine" ]; then
    accept_args+=(--skip-approve-check)
  fi

  clusteradm "${accept_args[@]}"
fi

kubectl --context "$hub_context" wait --for=condition=ManagedClusterJoined "managedcluster/$cluster_name" --timeout=10m

kubectl --context "$hub_context" -n "$cluster_name" apply -f - <<EOF
apiVersion: addon.open-cluster-management.io/v1beta1
kind: ManagedClusterAddOn
metadata:
  name: application-manager
  namespace: $cluster_name
spec: {}
EOF

kubectl --context "$hub_context" -n "$cluster_name" wait \
  --for=condition=Available managedclusteraddon.addon.open-cluster-management.io/application-manager \
  --timeout=10m
wait_for_gitops_cluster_secret

printf '\nImport complete. Verify the generated Argo CD applications in the openshift-gitops namespace.\n'
