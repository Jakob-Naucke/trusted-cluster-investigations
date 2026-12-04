#!/usr/bin/env bash
# Azure-side prep for the shared-VNet setup for CAPI and AKS (see ../enable-capz-fedora-aks-kubeadm.md).
# Idempotent: safe to re-run. Uses names from ../.env.
#
#   ./setup-shared-network.sh network    # step 1: VNet, subnets, NSGs   (before az aks create)
#   ./setup-shared-network.sh post-aks   # step 4: managed identity + federated creds + wire CAPZ controllers (after az aks create + clusterctl init)
#   ./setup-shared-network.sh ssh-ip     # refresh the SSH rule to your current public IP (optional)
set -euo pipefail

cd "$(dirname "$0")"

: "${AKS_RG:?}" "${AKS_NAME:?}" "${AKS_VNET:?}" "${AKS_LOCATION:?}" "${MI_NAME:?}" "${AZURE_SUBSCRIPTION_ID:?}"

# To allow ssh into worker node.
SSH_SOURCE="${SSH_SOURCE:-$(curl -s https://ifconfig.me)/32}"   # override (allow any traffic): SSH_SOURCE='*'

exists() { "$@" >/dev/null 2>&1; }

network() {
  # If resource already exists, skip recreating it.
  exists az group show -n "$AKS_RG" || az group create -n "$AKS_RG" -l "$AKS_LOCATION" -o none

  echo "Azure group created"

  # Create shared VNet (refer arch diagram).
  exists az network vnet show -g "$AKS_RG" -n "$AKS_VNET" ||
    az network vnet create -g "$AKS_RG" -n "$AKS_VNET" -l "$AKS_LOCATION" \
      --address-prefixes 10.10.0.0/16 -o none

  echo "Azure shared Vnet created"

  # Create required subnets for control plane, worker node subnet and operator/capi controller AKS cluster. 
  local s
  for s in aks-subnet:10.10.0.0/20 control-plane-subnet:10.10.16.0/24 node-subnet:10.10.17.0/24; do
    exists az network vnet subnet show -g "$AKS_RG" --vnet-name "$AKS_VNET" -n "${s%%:*}" ||
      az network vnet subnet create -g "$AKS_RG" --vnet-name "$AKS_VNET" \
        -n "${s%%:*}" --address-prefixes "${s#*:}" -o none
  done

  echo "AKS-capi-operator-cluster subnet created"

  # CAPZ skips NSGs on a BYO VNet. Inbound traffic needs to be enabled. Intranet traffic is stil allowed.
  exists az network nsg show -g "$AKS_RG" -n control-plane-nsg ||
    az network nsg create -g "$AKS_RG" -n control-plane-nsg -l "$AKS_LOCATION" -o none

  # Create nsg rule to allow traffic to control node workload kube-api-server.
  az network nsg rule create -g "$AKS_RG" --nsg-name control-plane-nsg -n allow-apiserver \
    --priority 100 --direction Inbound --access Allow --protocol Tcp \
    --source-address-prefixes '*' --destination-port-ranges 6443 -o none
  az network vnet subnet update -g "$AKS_RG" --vnet-name "$AKS_VNET" -n control-plane-subnet \
    --network-security-group control-plane-nsg -o none

  echo "Inbound NSG to :6443 control plane kube-api-server created"

  # NOTE: node-nsg + SSH rule are NOT created here. SSH to workers is optional, so it is set up
  # on demand via `ssh-ip` (ssh_rule below). An NSG can be created and attached to the subnet
  # at any time, so this can be done later without recreating the network.

  az network vnet subnet list -g "$AKS_RG" --vnet-name "$AKS_VNET" \
    --query "[].{subnet:name, cidr:addressPrefix, nsg:networkSecurityGroup.id}" -o table
  
  echo "Network configuration successful"
}

# Optional (run via `ssh-ip`): create node-nsg if absent, allow SSH from $SSH_SOURCE, and
# attach it to node-subnet. Idempotent -- re-run to refresh the source to your current IP.
ssh_rule() {
  exists az network nsg show -g "$AKS_RG" -n node-nsg ||
    az network nsg create -g "$AKS_RG" -n node-nsg -l "$AKS_LOCATION" -o none
  az network nsg rule create -g "$AKS_RG" --nsg-name node-nsg -n allow-ssh \
    --priority 100 --direction Inbound --access Allow --protocol Tcp \
    --source-address-prefixes "$SSH_SOURCE" --destination-port-ranges 22 -o none
  az network vnet subnet update -g "$AKS_RG" --vnet-name "$AKS_VNET" -n node-subnet \
    --network-security-group node-nsg -o none
  echo "node-nsg allow-ssh source: $SSH_SOURCE"

  echo "SSH inbound rule creation successful"

}

post_aks() {
  local issuer sa cid

  # post-aks wires the CAPZ controllers, so AKS creds + CAPI must already exist before you proceed with this method.
  # (run step 2 `az aks get-credentials` and step 3 `clusterctl init` first), as per the runbook.
  kubectl get namespace capz-system >/dev/null 2>&1 || {
    echo "ERROR: capz-system not found -- run step 2 (az aks get-credentials) and step 3 (clusterctl init) first." >&2
    exit 1
  }

  # Create the user-assigned managed identity that CAPZ authenticates as (secretless, no Service Principal secret). (https://capz.sigs.k8s.io/getting-started-with-aks#creating-an-aks-management-cluster-with-workload-identity)
  # https://azure.github.io/azure-workload-identity/docs/topics/federated-identity-credential.html#federated-identity-credential-for-a-user-assigned-managed-identity
  exists az identity show -g "$AKS_RG" -n "$MI_NAME" || az identity create -g "$AKS_RG" -n "$MI_NAME" -o none

  echo "Created az identity"

  # Grant that identity Contributor on the subscription so CAPZ can create the workload cluster's Azure resources.
  cid="$(az identity show -g "$AKS_RG" -n "$MI_NAME" --query clientId -o tsv)"
  az role assignment create --assignee "$cid" --role Contributor \
    --scope "/subscriptions/$AZURE_SUBSCRIPTION_ID" -o none

  echo "Assigned scope and role to identity"

  # Create the AzureClusterIdentity CAPZ authenticates with, using the CURRENT clientID.
  kubectl apply -f - <<EOF
apiVersion: infrastructure.cluster.x-k8s.io/v1beta1
kind: AzureClusterIdentity
metadata:
  name: cluster-identity
  namespace: default
  labels:
    clusterctl.cluster.x-k8s.io/move-hierarchy: "true"
spec:
  type: WorkloadIdentity
  clientID: $cid
  tenantID: $(az account show --query tenantId -o tsv)
  allowedNamespaces: {}
EOF
  echo "Applied AzureClusterIdentity (clientID=$cid)"

  # Point CAPZ controllers to the identity and configure the federated creds.
  issuer="$(az aks show -g "$AKS_RG" -n "$AKS_NAME" --query oidcIssuerProfile.issuerUrl -o tsv)"
  for sa in capz-manager azureserviceoperator-default; do
    if exists az identity federated-credential show -g "$AKS_RG" --identity-name "$MI_NAME" -n "fic-$sa"; then
      az identity federated-credential update -g "$AKS_RG" --identity-name "$MI_NAME" -n "fic-$sa" \
        --issuer "$issuer" --subject "system:serviceaccount:capz-system:$sa" \
        --audiences api://AzureADTokenExchange -o none
    else
      az identity federated-credential create -g "$AKS_RG" --identity-name "$MI_NAME" -n "fic-$sa" \
        --issuer "$issuer" --subject "system:serviceaccount:capz-system:$sa" \
        --audiences api://AzureADTokenExchange -o none
    fi
  done

  echo "Created federated credential to exchange tokens"

  # Point the CAPZ controller ServiceAccounts at the managed identity's client ID.
  for sa in capz-manager azureserviceoperator-default; do
    kubectl -n capz-system annotate sa "$sa" azure.workload.identity/client-id="$cid" --overwrite
  done

  # Label the controller pods so the workload-identity webhook injects the projected token.
  for d in capz-controller-manager azureserviceoperator-controller-manager; do
    kubectl -n capz-system patch deploy "$d" --type=merge \
      -p '{"spec":{"template":{"metadata":{"labels":{"azure.workload.identity/use":"true"}}}}}'
  done

  echo "Annotated SA and Pod with client id and workload identity respectively"

  # Restart the controllers so they pick up the projected token, then wait until they are ready.
  kubectl -n capz-system rollout restart deploy && kubectl -n capz-system rollout status deploy

  # Show the federated credentials that were created/updated.
  az identity federated-credential list -g "$AKS_RG" --identity-name "$MI_NAME" \
    --query "[].{name:name, issuer:issuer}" -o table

   echo "Successfully created identity and assigned creds"   
}

case "${1:-}" in
  network)  network ;;
  post-aks) post_aks ;;
  ssh-ip)   ssh_rule ;;
  *) sed -n '2,7p' "$0"; exit 1 ;;
esac
