# Azure Proof of Concept of Trusted Execution Clusters using Fedora worker nodes and CAPI, on a AKS Azure cluster.

## Uses custom fedora images with crio and kubelet binaries baked in to enable bootstrap. Uses kubeadm join to join the control plane.

### Simpler shared VNet solution (all-in-Azure, no peering) - chosen method

_Another method is to have seperate vnet for workload cluster and capi management cluster, but that requires additional BGP peering and firewall steps._

In this case, one VNet holds both clusters, so nothing needs peering:

- **Management cluster**: AKS `conf-operator-mgmt`. Runs CAPI/CAPZ and the TEC operator
(Trustee, register-server).
- **Workload cluster**: `conf-demo-control`, created by CAPZ. Ubuntu control plane plus confidential FCOS workers.

_(Ubuntu was chosen for the control plane as its images are widely available in the capi shared azure gallery. In the future, we may want to also use fcos base images for control plane)._

The FCOS workers fetch Ignition from register-server and attest to Trustee over private VNet IPs.

Status: verified working end-to-end (control plane + FCOS worker `Running`, attested,
`providerID` set by cloud-node-manager).

# Architecture Diagram

![Architecture](artifacts/architecture.png)

# Prerequisites:

1. Shared Vnet called `conf-mgmt-operator-vnet`
2. Assigned ip range of 10.10.0.0/16.
3. Present in Azure RG  `conf-operator-mgmt-rg`

## Layout of subnets in shared Vnet

| Subnet                                                                     | CIDR assigned (within the same vnet) | Contains CAPI controllers + operator                                                            | NSG                                                                                                                     |
| -------------------------------------------------------------------------- | ------------------------------------ | ----------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------- |
| `aks-subnet (this subnet hosts the capi controllers + operator)`           | 10.10.0.0/20                         | AKS node; operator static internal LBs `10.10.0.200` (Trustee), `10.10.0.201` (register-server) | AKS-managed                                                                                                             |
| `control-plane-subnet (this subnet hosts the control plane workload node)` | 10.10.16.0/24                        | workload Ubuntu control plane                                                                   | `control-plane-nsg`: needs explicit allow 6443 as CAPI doesnt configure self-brought (BYO) subnets (mandatory nsg rule) |
| `node-subnet (this subnet hosts the worker nodes)`                         | 10.10.17.0/24                        | FCOS confidential workers                                                                       | `node-nsg`: allow 22 from your IP (optional).                                                                           |

## Files in `shared/`

| File                      | What                                                                                                                                                           |
| ------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `setup-shared-network.sh` | Azure prep: VNet, subnets, NSGs, subnet role, federated creds for SA, most of the heavy lifting.                                                               |
| `cluster-aks-shared.yaml` | Workload cluster: `clusterctl` default + shared VNet Trimmed down from boilerplate `clusterctl generate cluster` command. (removed worker node configuration). |

---

## 0. Vars

```bash
cd /home/crao/conf-computing/demo
source .env        # AKS_RG, AKS_NAME, AKS_VNET, AKS_LOCATION, MI_NAME, KBS_IP, REG_IP, ..., modify env.local
```

## 1. Network: VNet, subnets, NSGs (before AKS)

```bash
shared/setup-shared-network.sh network
```

The VNet has to exist before `az aks create`, because a cluster's VNet is fixed when the cluster is created. CAPZ doesn't configure nsg in a subnet you bring yourself, so these nsg rules are needed. (to allow access to workload cluster 6443 control plane and optionally configure inbound traffic on port 22 on worker nodes for ssh).

Make sure you have appropriate permissions on Azure to create vnets, subnets, AKS clusters etc.

## 2. AKS management cluster in `aks-subnet`

```bash
# Get the capi controller + operator subnet id
AKS_SUBNET_ID=$(az network vnet subnet show -g "$AKS_RG" --vnet-name "$AKS_VNET" -n aks-subnet --query id -o tsv)
# Create AKS cluster with that subnet.
az aks create -g "$AKS_RG" -n "$AKS_NAME" -l "$AKS_LOCATION" \
  --node-count 1 --node-vm-size Standard_B2ms \
  --network-plugin azure --vnet-subnet-id "$AKS_SUBNET_ID" \
  --enable-oidc-issuer --enable-workload-identity \
  --ssh-key-value ~/.ssh/id_ed25519.pub # replace with your key
az aks get-credentials -g "$AKS_RG" -n "$AKS_NAME" --overwrite-existing
kubectl get nodes -o wide          # check nodes status and ip range. (internal IP should match 10.10.x.y)
```

## 3. CAPI/CAPZ + workload identity

```bash
# Initialize workload cluster (control plane node first)
clusterctl init --infrastructure azure

# Test that capi controllers have appropriate labels before proceeding.
kubectl -n capz-system get deploy capz-controller-manager azureserviceoperator-controller-manager \
  -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.template.metadata.labels.azure\.workload\.identity/use}{"\n"}{end}'
```

## 4.  Subnet role + federated credentials (after AKS)

```bash
# CAPI controllers authenticate to Azure via OIDC workload identity (secretless; preferred over a hardcoded service principal ID + secret).
# post-aks creates the managed identity, grants it access, creates the federated credentials, and annotates/labels + restarts the CAPZ controllers.
shared/setup-shared-network.sh post-aks
```

## 5. TEC operator + CRs

```bash
cd operator

# Make sure you clone the operator repo and the paths are right.

# operator.yaml ships localhost:5000 image refs (controller image + RELATED_IMAGE_* envs); repoint all to quay.io so AKS can pull them.
sed -i 's#localhost:5000#quay.io#g' config/deploy/operator.yaml
# config/rbac is a template: render its NAMESPACE placeholder for our namespace.
sed "s/NAMESPACE/trusted-execution-clusters/g" config/rbac/kustomization.yaml.in > config/rbac/kustomization.yaml
# TEC CR publicTrusteeAddr is immutable, so bake the fixed Trustee LB IP (KBS_IP) in before applying.
yq -i '.spec.publicTrusteeAddr = "'"$KBS_IP"':8080"' config/deploy/trusted_execution_cluster_cr.yaml

# Eyeball all configs before applying.
kubectl create namespace trusted-execution-clusters
kubectl apply -f config/deploy/operator.yaml
kubectl apply -f config/crd
kubectl apply -k config/rbac
kubectl -n trusted-execution-clusters wait --for=condition=Available deploy --all --timeout=300s

# Apply all approved images. make sure there is a reference to the custom approved image for the bootstrap node.
kubectl apply -f config/deploy/trusted_execution_cluster_cr.yaml 
kubectl apply -f config/deploy/approved_image_*.yaml
# Apply even the custom fcos image built using the shared/Containerfile with bootstrap components
kubectl apply -f config/deploy/approved_image_with_custom_fcos_boostrap_image_sha.yaml -f 
cd ..
```

## 6. Internal LBs for Trustee and register-server

```bash
# Trustee and register-server need load balancers assigned to the fixed IP as defined in .env file.
NS=trusted-execution-clusters
for pair in kbs-service:$KBS_IP register-server:$REG_IP; do
  kubectl -n $NS annotate svc "${pair%%:*}" --overwrite \
    service.beta.kubernetes.io/azure-load-balancer-internal="true" \
    service.beta.kubernetes.io/azure-load-balancer-ipv4="${pair#*:}"
  kubectl -n $NS patch svc "${pair%%:*}" -p '{"spec":{"type":"LoadBalancer"}}'
done
# KBS_IP assigned to 10.10.0.200 AND REG_IP assigned to 10.10.0.201
kubectl -n $NS get svc kbs-service -w     # wait for 10.10.0.200 / 10.10.0.201
kubectl -n $NS get svc register-server -w
# Verify
kubectl -n trusted-execution-clusters get svc kbs-service register-server -o wide
```

## 7. Workload cluster

```bash
# apply the cluster
kubectl apply -f shared/cluster-aks-shared.yaml
kubectl wait --for=condition=ControlPlaneInitialized cluster/conf-demo-control --timeout=20m   # ~5 min to create

# save the workload cluster kubeconfig to a file (internal apiserver endpoint, reachable from inside the VNet).
export WLK="$CONTROL_WORKLOAD_CLUSTER_NAME.kubeconfig"
clusterctl get kubeconfig "$CONTROL_WORKLOAD_CLUSTER_NAME" > "$WLK"
kubectl --kubeconfig "$WLK" get nodes      # NotReady until CNI: expected
```

## 8. Calico + cloud-provider-azure (control plane node needs pod networking, UPI based installation doesnt install it automatically).

```bash
# Install Calico for pod networking. CAPI is cloud agnostic and CNI agnostic, leaving pod networking and cloud provider decisions up to the user (We have defined cloud provider = external flag on kubelet).
kubectl --kubeconfig "$WLK" apply -f https://raw.githubusercontent.com/projectcalico/calico/v3.32.4/manifests/calico.yaml      # default pool 192.168.0.0/16 matches the Cluster

# IMP: Github is really flaky, so re run this couple of times for it to work. Expect random hangs and  intermittent delays.
# Install  azure external cloud-controllers on workload cluster.
helm install cloud-provider-azure cloud-provider-azure \
  --kubeconfig "$WLK" \
  --repo https://raw.githubusercontent.com/kubernetes-sigs/cloud-provider-azure/master/helm/repo \
  --version 1.35.3 \
  --set infra.clusterName="$CONTROL_WORKLOAD_CLUSTER_NAME" \
  --set cloudControllerManager.configureCloudRoutes=false \
  --set cloudControllerManager.clusterCIDR=192.168.0.0/16  # pod cidr as defined in cluster-aks-shared.yaml.
```

- `clusterCIDR`**:** the **pod** range from the Cluster object in cluster-aks-shared.yaml
- `configureCloudRoutes=false`**:** disable route tables to be created by CAPI as our subnet is pre created.

cloud-node-manager sets each node's `providerID`, which CAPI needs for `Running`. 

## 9. Worker Ignition + bootstrap secret

```bash
# worker nodes present this token when joining the control plane workload cluster; never expires.
JOIN=$(kubeadm token create --ttl 0 --print-join-command --kubeconfig "$WLK")
APISERVER=$(echo "$JOIN" | awk '{print $3}')
TOKEN=$(echo "$JOIN"     | sed -n 's/.*--token \([^ ]*\).*/\1/p')
CAHASH=$(echo "$JOIN"    | sed -n 's/.*--discovery-token-ca-cert-hash \([^ ]*\).*/\1/p')
SSH_PUB=$(cat ~/.ssh/id_ed25519.pub)      # your public key (plain text); adjust the path if needed

# Generate the Butane config with the join token, CA hash, apiserver endpoint, register-server IP
# and SSH key filled in from the vars above -- no secrets are hardcoded or committed.
cat > shared/worker.aks.bu <<EOF
variant: fcos
version: 1.7.0
ignition:
  config:
    merge:
      - source: "http://${REG_IP}:8000/ignition-clevis-pin-trustee"      # attestation + clevis/LUKS
systemd:
  units:
    - name: crio.service
      enabled: true
    - name: kubelet.service
      enabled: true
    - name: kubeadm-join.service
      enabled: true
      contents: |
        [Unit]
        Description=kubeadm join
        ConditionPathExists=!/etc/kubernetes/kubelet.conf
        After=network-online.target crio.service
        Wants=network-online.target
        Requires=crio.service
        [Service]
        Type=oneshot
        RemainAfterExit=yes
        ExecStartPre=/bin/sh -c 'until test -S /var/run/crio/crio.sock; do sleep 2; done'
        ExecStart=/usr/bin/kubeadm join ${APISERVER} \\
          --token ${TOKEN} \\
          --discovery-token-ca-cert-hash ${CAHASH} \\
          --cri-socket unix:///var/run/crio/crio.sock \\
          --node-name %H
        [Install]
        WantedBy=multi-user.target
storage:
  files:
    - path: /etc/sysconfig/kubelet          # --cloud-provider=external so cloud-node-manager sets providerID
      overwrite: true
      contents:
        inline: |
          KUBELET_EXTRA_ARGS=--cloud-provider=external
passwd:
  users:
    - name: core
      ssh_authorized_keys:
        - ${SSH_PUB}
EOF

butane --strict < shared/worker.aks.bu > shared/worker.aks.ign

# kubeadm bootstraps using this secret (no cabpk, no ignition-version mismatch).
kubectl -n default create secret generic fcos-worker-bootstrap \
  --from-file=value=shared/worker.aks.ign --from-literal=format=ignition \
  --dry-run=client -o yaml | kubectl apply -f -
```

- **Bootstrap secret:** goes on the CAPI **management** cluster (the one colocated with the operator), because CAPZ reads it there and passes it to the VM as custom data. The workload cluster never sees it.
- **Join token:** never expires.
- **Join endpoint:** CAPZ derives the endpoint name from the cluster name, so it stays the
same across rebuilds. The CA hash and token change every time.

## 10. FCOS pool + verify

```bash
# base64 of your SSH public key (the CAPZ schema requires sshPublicKey; FCOS itself logs in via the Ignition key from step 9).
SSH_PUB_B64=$(base64 -w0 ~/.ssh/id_ed25519.pub)

# Generate the confidential-VM worker pool. Image id ($TEST_IMAGE) and SSH key come from vars -- nothing personal hardcoded.
cat > shared/fcos-pool-aks.yaml <<EOF
apiVersion: infrastructure.cluster.x-k8s.io/v1beta1
kind: AzureMachineTemplate
metadata:
  name: conf-fcos-tmpl
  namespace: default
spec:
  template:
    spec:
      vmSize: Standard_DC2as_v5
      allocatePublicIP: true                 # worker outbound + SSH (node-subnet NSG must allow 22)
      disableExtensionOperations: true       # FCOS uses Ignition, not waagent/cloud-init extensions
      sshPublicKey: "${SSH_PUB_B64}"
      image:
        id: "${TEST_IMAGE}"
      osDisk:
        diskSizeGB: 128
        osType: Linux
        managedDisk:
          storageAccountType: Premium_LRS
          securityProfile:
            securityEncryptionType: VMGuestStateOnly     # confidential VM
      securityProfile:
        securityType: ConfidentialVM
        uefiSettings:
          secureBootEnabled: true
          vTpmEnabled: true
      diagnostics:
        boot:
          storageAccountType: Managed        # Azure-managed boot log storage
      networkInterfaces:
        - subnetName: "node-subnet"
          acceleratedNetworking: false        # unsupported on confidential sizes
---
apiVersion: cluster.x-k8s.io/v1beta1
kind: MachineDeployment
metadata:
  name: conf-fcos
  namespace: default
spec:
  clusterName: conf-demo-control
  replicas: 1
  selector:
    matchLabels:
      pool: conf-fcos
  template:
    metadata:
      labels:
        pool: conf-fcos
    spec:
      clusterName: conf-demo-control
      version: v1.35.10
      bootstrap:
        dataSecretName: fcos-worker-bootstrap    # the Ignition from step 9; cabpk never runs
      infrastructureRef:
        apiVersion: infrastructure.cluster.x-k8s.io/v1beta1
        kind: AzureMachineTemplate
        name: conf-fcos-tmpl
EOF

kubectl apply -f shared/fcos-pool-aks.yaml
kubectl get machines.cluster.x-k8s.io -n default -w                  # Pending -> Provisioned -> Running
kubectl get machines.trusted-execution-clusters.io -A                # attestation proof
kubectl --kubeconfig "$WLK" get node -l '!node-role.kubernetes.io/control-plane' \
  -o custom-columns=NODE:.metadata.name,PROVIDERID:.spec.providerID
```

## 11. Worker boot diagnostics (attestation + LUKS unlock)

```bash
# find the FCOS worker VM (CAPZ appends a random suffix to the name)
VM=$(az vm list -g conf-demo-control --query "[?starts_with(name,'conf-fcos')].name | [0]" -o tsv)

# Get the boot-log
URI=$(az vm boot-diagnostics get-boot-log-uris --name "$VM" -g conf-demo-control --query serialConsoleLogBlobUri -o tsv)
curl -sS -o "/tmp/$VM.serialconsole.log" "$URI"

# confirm the confidential-boot milestones: clevis attestation unlock, LUKS, then kubeadm join
grep -iE 'clevis-pin-trustee|clevis|luks|attest|unlock|kubeadm|crio|kubelet' "/tmp/$VM.serialconsole.log" | tail -40
```

The saved `shared/<vm>.serialconsole.log` can contain host details -- keep it gitignored.

## 12. SSH to a worker

```bash
shared/setup-shared-network.sh ssh-ip          # configure ssh from your public IP to the worker node.
WORKER_NODE_IP=$(az vm list-ip-addresses -g conf-demo-control \
  --query "[?starts_with(virtualMachine.name,'conf-fcos')].virtualMachine.network.publicIpAddresses[0].ipAddress" -o tsv | head -1)
ssh core@$WORKER_NODE_IP
```

(you can also try `kubectl scale with replicas=2` and watch new replicas being created and attested.

## Teardown (workload only)

```bash
kubectl delete cluster conf-demo-control     # CAPZ removes RG conf-demo-control; shared VNet + NSGs stay
```

Always delete the workload cluster **before** deleting the management AKS cluster, or its Azure  
resources are orphaned with nothing left to clean them up.

---

---

`az group delete -n conf-demo-control` - deletes the rg so it is possible to start fresh.

## Full teardown (start completely fresh)

Deletes everything this runbook creates while **keeping** the image gallery definition  
(`fcos_def_bootstrap`). Delete the **management** RG first so CAPZ is gone and can't recreate  
the workload resources mid-delete.

```bash
az group delete -n conf-operator-mgmt-rg --yes --no-wait                               # shared VNet + AKS + managed identity
az group delete -n conf-demo-control --yes --no-wait                                   # CAPZ workload cluster
az group delete -n MC_conf-operator-mgmt-rg_conf-operator-mgmt_eastus --yes --no-wait  # AKS node RG (if it lingers)
```

Deleting the managed identity leaves a **dangling subscription-scoped role assignment** for
its old principal (shows up with a null `principalName`). Harmless (`post-aks` creates a fresh
one on the next run), but to list/clean them up:

```bash
az role assignment list --scope /subscriptions/$AZURE_SUBSCRIPTION_ID --query "[?principalName==null]"
```
