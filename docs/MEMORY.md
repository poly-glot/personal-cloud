# Project memory — runbooks & gotchas

Things future-me (or future-Claude) needs to know that aren't visible from reading the code.

---

## OKE Kubernetes upgrade runbook

Use this whenever bumping the cluster's Kubernetes version. Verified working on the v1.34.1 → v1.34.2 upgrade in April 2026, which initially failed in 4 different ways before settling. Verified again on v1.35.2 → v1.36.1 on 2026-09-06 (which also moved node OS from Oracle Linux 8.10 to 9.8 — ~35 min wall clock, ~4 min ingress downtime). Verified again on v1.36.1 → v1.37.1 on 2026-12-14 with the surge cycle below (~17 min from workflow start to all pods Ready, Traefik back Running within ~2 min of its eviction; the exact ingress gap was not measured).

**There is no LTS in Kubernetes or OKE.** OKE supports three minors on a rolling window; upgrades are one minor at a time (`oci ce cluster list --query 'data[*]."available-kubernetes-upgrades"'` shows the only options). Take the latest patch of the next minor.

### Pre-flight checks (do these before running the workflow)

1. **Confirm target version is supported by OKE**:
   ```
   open https://docs.oracle.com/en-us/iaas/Content/ContEng/Concepts/contengaboutk8sversions.htm
   ```
   Look for the target version in the "currently supported" table. Note its planned EOL date.

2. **Verify an OKE-tagged image exists for the target version**:
   ```bash
   oci ce node-pool-options get --node-pool-option-id all \
     --query 'data."sources"[?contains("source-name",`aarch64`) && contains("source-name",`OKE-1.34.2-`)] | reverse(sort_by(@,&"source-name")) | [0]'
   ```
   If empty, the node pool stage of the upgrade will fail with `Invalid index` (data source returns empty list). Replace `1.34.2` with the target.

   **OS-jump trap:** `cluster.tf` picks the image with a *lexical* `reverse(sort(keys))[0]`, so `Oracle-Linux-9.x` beats `Oracle-Linux-8.x` regardless of build date. From 1.36.1 onward OKE ships both, and the picker silently chose OL 9.8 (cgroup v2, newer kernel). Decide this consciously: to hold the OS, tighten the regex to `Oracle-Linux-8.*aarch64.*OKE-${local.k8s_ver}-` and push that to main *before* running the workflow (the workflow applies from main).

   **OL 9 enforces registry short-name mode.** Namespaced image references without a registry host (`bitnami/kubectl:latest`, `curlimages/curl`) fail on OL 9 nodes with `short name mode is enforcing, but image name … returns ambiguous list` → `ImagePullBackOff`, and the pod never starts. OL 8 resolved these to Docker Hub silently. Single-name images (`busybox:latest`, `redis:7`) still work because OL 9 ships an alias table for the popular ones — that is why Traefik's `volume-permissions` init container survived. Qualify every image with its registry (`docker.io/…`). Verified 2026-09-06: `deployment/node-labeler/job.yaml` used `bitnami/kubectl:latest` and the workflow's `label-nodes` job would have failed on OL 9 nodes; it is now `docker.io/bitnami/kubectl:latest` (tag confirmed pulling on OL 9, kubectl v1.37.0 client). If Bitnami retires that tag (most free images moved to `bitnamilegacy/` in 2025), `docker.io/alpine/kubectl:<version>` is the fallback, but it has `sh` not `bash`.

3. **Audit PodDisruptionBudgets**:
   ```bash
   kubectl get pdb -A
   ```
   Any `minAvailable: N` where N >= deployment replicas means **drain will hang forever**. Either:
   - Convert to `maxUnavailable: 1`
   - Or scale the deployment to (N+1) replicas
   - Or, if downtime is acceptable, leave the PDB alone and drain with `--disable-eviction` (uses delete instead of the eviction API, which bypasses PDBs). Used on the Sept 2026 cycle for `ticketlist-api-develop/app-v1` (minAvailable 1, 1 replica; that namespace was removed on 2026-09-07 along with `ticketlist-api-main`).
   - The OKE node pool eviction policy should already be `isForceDeleteAfterGraceDuration: true` (1h timeout); confirm with:
     ```bash
     oci ce node-pool get --node-pool-id $(oci ce node-pool list --compartment-id <tenancy> --query 'data[0].id' --raw-output) \
       --query 'data."node-eviction-node-pool-settings"'
     ```

4. **Verify ocirsecret exists in `default` namespace and every app namespace**:
   ```bash
   kubectl get secret ocirsecret --all-namespaces 2>&1 | grep ocirsecret
   ```
   If missing in any namespace pulling from OCIR, new pods on freshly-cycled nodes will hit `ImagePullBackOff` with `denied: Anonymous users…`. Recreate via the [ocirsecret recovery](#ocirsecret-recovery) section below.

5. **Check single points of failure for stateful workloads**:
   - Traefik, Redis and both ticketd replicas keep their data on one volume, `junaid-shared-data` (see [Shared data volume](#shared-data-volume)). It attaches to one node at a time, so they all move together, and they stay Pending until OCI has moved the volume and the new node has the `role=main` label (Traefik).
   - `kubectl get pvc -A` must list only the five `shared-data` claims. Any other claim is a volume of its own.

6. **Sanity baseline**:
   ```bash
   kubectl get nodes -o 'custom-columns=NAME:.metadata.name,STATUS:.status.conditions[-1].type,VERSION:.status.nodeInfo.kubeletVersion'
   kubectl get pods -A --no-headers | awk '$4!="Running"&&$4!="Completed"'
   ```
   Should be an empty list of broken pods. Don't start an upgrade with broken state — you won't be able to tell what broke from the upgrade vs what was already broken.

### Running the upgrade

```bash
gh workflow run kubernetes-upgrade.yaml --repo poly-glot/personal-cloud --ref main \
  -f kubernetes_version=v1.34.2
```

**The workflow does NOT cycle existing nodes.** It updates the node pool template (kubernetes_version + image) but existing VMs keep running their old kubelet/image until replaced. The workflow's `wait-for-nodes` step only checks that nodes are Ready (which they will be — on the OLD version). After the workflow's "successful" completion, you may still see old kubelets via `kubectl get nodes`.

**The workflow often reports overall `failure` even when the upgrade worked.** Observed May 2026: the `Wait for Node Pool to be Ready` job died at its "Configure Kubectl" step with `Unexpected HTTP response: 404`, which then **skipped all downstream jobs** (Apply Node Labels, Deploy Traefik, Update NLB, Verify). The two jobs that matter — `Update Kubernetes Version in Code` and `Deploy Infrastructure Changes` — had already succeeded, so the control plane + node pool template were correctly on the new version. Check the *individual job* conclusions, not just the overall red X, then do the manual node-cycling below. Same 404 in Sept and Dec 2026. **Root cause (found 2026-12-14):** `oracle-actions/configure-kubectl-oke@v1.3.2` downloads kubectl matching the cluster version from the frozen `storage.googleapis.com/kubernetes-release` bucket, which has nothing after 1.28 (v1.28.2 → 200; v1.31.10 and every 1.34–1.37 → 404; `dl.k8s.io` serves them all). Not transient: it fails on every run against a cluster newer than 1.28. Fixed by moving every use to `@v1.5.0` (downloads from `dl.k8s.io`, same inputs, node20). From then on, the jobs after "Wait for Node Pool" run for real.

**Until Dec 2026 the jobs after "Deploy Infrastructure" had never run** (all three upgrade runs since April 2026 stopped at the 404, and `traefik.yaml` had never run). Traefik was installed by hand on 2026-01-23 as chart `traefik-39.0.0` (app v3.6.7).

**The 404 was hiding a second failure: Helm v3.9.0.** Both workflows pinned `azure/setup-helm` to `v3.9.0`, which cannot parse chart 39.0.0: `UPGRADE FAILED: parse error at (traefik/templates/_helpers.tpl:366): function "break" not defined` (run 49191946881). The failure is at template parse, so nothing reaches the cluster. Fixed by pinning Helm `v3.22.2` in `kubernetes-upgrade.yaml` and `traefik.yaml`; the rerun (49194274453) went green end to end. It produced Helm revision 10 with identical values, so the Traefik pod did not restart, and the StorageClass and redirect manifests were `unchanged`. Keep Helm on 3.x in CI: Helm 4 (local is v4.3.3) changes how applies work. With both fixes, the next upgrade run will execute the labeler, StorageClass, Traefik and NLB jobs for real. The chart is now pinned to `--version 39.0.0` in the workflow, `traefik.yaml` and `scripts/upgrade-kubernetes.sh`: unpinned, a run that got past the 404 would have jumped to chart 43.x mid-upgrade. Upgrading Traefik is its own job: bump the pin deliberately. The labeler keeps `main` on the node that already has it (changed 2026-12-14; it used to hand `main` to the lexically lowest node name, which would have moved it from `10.0.1.52` to `10.0.1.187`). Only when no node is labelled does the lowest name become `main`. Run by hand on 2026-12-14: labels unchanged.

### ⚠️ AD-pinning trap (this WILL bite you — it caused real downtime on the v1.34.2 → v1.35.2 cycle, May 2026)

The shared volume that holds the **Traefik**, **Redis** and **ticketd** data is **hard-pinned to `UK-LONDON-1-AD-1`** via PV `nodeAffinity` (`topology.kubernetes.io/zone In [UK-LONDON-1-AD-1]`). Verify with:

```bash
kubectl get pv shared-data-kube-system -o jsonpath='{.spec.nodeAffinity}'
```

But the node pool's `placement_configs` span **AD-1, AD-2, AND AD-3** (terraform's `dynamic placement_configs for_each = local.azs`). So when you delete a node, **OKE can place the replacement in any AD**. If the node hosting the stateful pods (must be AD-1) gets replaced by a node in AD-2/AD-3, the pods go `Pending` forever with:

```
FailedScheduling: node(s) didn't match PersistentVolume's node affinity
```

Traefik is a **single replica with hard `nodeSelector: role=main`** — if its AD-1 node dies and the only `role=main` node is in another AD, ingress stays down.

**The fix that works: pin the node pool to AD-1 only BEFORE cycling, then the replacement is guaranteed AD-1.** Terraform's `lifecycle` block ignores `node_config_details[0].placement_configs`, so a CLI change here causes **no terraform drift**:

```bash
SUBNET=$(oci ce node-pool get --node-pool-id "$NODE_POOL_ID" --query 'data."node-config-details"."placement-configs"[0]."subnet-id"' --raw-output)
echo "[{\"availabilityDomain\":\"gRyn:UK-LONDON-1-AD-1\",\"subnetId\":\"$SUBNET\"}]" > /tmp/pc-ad1.json
oci ce node-pool update --node-pool-id "$NODE_POOL_ID" --placement-configs file:///tmp/pc-ad1.json \
  --force --wait-for-state SUCCEEDED
```

**Side effect to expect:** restricting placement to AD-1 makes OKE reconcile the *whole* pool into AD-1 — it will replace any existing AD-2/AD-3 node too. On the May 2026 cycle this collapsed a (AD-1 + AD-2) pair into two AD-1 nodes in one shot, which actually finished the upgrade faster but cost a brief Traefik outage while the new nodes came up unlabeled.

**Current state (left intentionally): `placement_configs` = AD-1 only.** This matches the AD-1-pinned volume and makes node cycling reliable. It sacrifices AD-failure resilience — but a single AD-1 volume has no AD resilience anyway, so it's the honest config. To restore the 3-AD spread you'd re-run the CLI update with all three ADs, but expect OKE to immediately rebalance (cycling a node to AD-2/3 → Traefik breaks again). Don't restore casually.

**After cycling, a new node comes up with NO `role` label** → label it `role=main` or Traefik stays `Pending`.

### Preferred: surge cycle

**The pool is one node: 1 × VM.Standard.A1.Flex, 4 OCPU / 24 GB** (since 2026-12-31; before that 2 × 2 OCPU / 12 GB). The node reports 4 CPU and 23496080 KiB capacity, 3815m / 19673 MiB allocatable. Requests on 2026-12-31 were 1170m / 3000 MiB, DaemonSets included.

To replace the node, add the new one before removing the old one:

1. `oci ce node-pool update --node-pool-id "$NODE_POOL_ID" --size 2 --force --wait-for-state SUCCEEDED`. New node A comes up from the pool template in AD-1. This needs 8 OCPU for a few minutes. 8 has not been tried in this tenancy (6 has, on 2026-12-14 and 2026-12-31); the 4 above the Always-Free allowance cost pence.
2. Wait until `kubectl get csinode <A> -o jsonpath='{.spec.drivers[*].name}'` lists `blockvolume.csi.oraclecloud.com` before moving any PVC pod onto it.
3. `kubectl label node <A> role=main --overwrite; kubectl label node <old> role=worker --overwrite; kubectl cordon <old>`.
4. Move CoreDNS first. `kube-dns-autoscaler` counts only schedulable nodes, so it holds CoreDNS at 1 replica, possibly on the old node: delete that pod and wait for the new one on A.
5. Drain the old node (flags below). Traefik, Redis and both ticketd replicas go down together: the shared volume detaches from the old node and attaches to A, and their pods wait in `ContainerCreating` until it has. Do not move `ticketd-1` ahead of the leader: it would sit on A waiting for a volume the old node still holds, and the leader would block writes without its standby. Expect every stateful service to be down for the whole move.
6. Wait until every pod is Ready.
7. `oci ce node-pool delete-node … --is-decrement-size true --force` (pool back to 1). As soon as the old node is DELETING, `gh workflow run terraform-network-loadbalancer.yaml`, then check with the backend-set list command below.
8. Compare ticketd LSNs again (see [Verification](#verification)).

`--query 'opc-work-request-id'` on `delete-node` prints a JMESPath error (`^`), but the delete still happens. Check the pool state before retrying.

- `clustersecret/ocirsecret` (SAP operator, `core.cs.sap.com`) was in `Error` from 2026-04-26 until 2026-12-14. toolbox's `cd.yaml` left a plain `toolbox/ocirsecret` that the operator could not take over (`secrets "ocirsecret" already exists`). Cause, found 2026-12-14: its `kubectl create namespace --dry-run | kubectl apply` dropped the `registry=oci` label (the namespace's last-applied config has it), so the operator deleted its copy, and the next line copied a plain one from default into the gap. Fixed in toolbox `4d4cad4` (copy removed) and `ae67270` (applies `deployment/base/namespace.yaml` instead); a deploy now leaves the secret untouched. zig-directory's `cd.yaml` had the same two lines for `dmozdb`; fixed in zig-directory `07c20e9`. The ClusterSecret template also still held the 2023-09-14 "Docker Registry" token. Fixed 2026-12-14: template refreshed to the 2026-04-26 token, the plain toolbox copy deleted, and the operator recreated it. The ClusterSecret is now `Ready` and owns toolbox and dmozdb (namespaces labelled `registry=oci`); default and redis keep plain copies. The 2023 token was deleted later that day; see [Before deleting an OCI auth token](#before-deleting-an-oci-auth-token). Note: the CR's `last-applied-configuration` annotation, which held the deleted 2023 token, was removed on 2026-12-14; `secrets/docker-registry.yaml` holds a `BASE64DATA` placeholder. Never `kubectl apply` that file as-is.

#### Collapsing two nodes into one (2026-12-31)

The template was changed first with `oci ce node-pool update --node-shape-config '{"ocpus":4,"memoryInGBs":24}'`, which does not touch running nodes. The old worker was drained and deleted with `--is-decrement-size false`, so OKE built a 4 OCPU node from the new template (Ready with CSI about 3 minutes after the delete). After steps 3 to 6 the old main was deleted with `--is-decrement-size true`. The tenancy ran 6 OCPU for about 10 minutes. Ingress was down twice: about 100 s while the old main drained and the volumes moved, and about 90 s from the old main's deletion until the NLB workflow had applied.

### Cycling nodes manually (the missing step)

With one node, `--is-decrement-size false` removes it before its replacement is Ready, so everything is down for the replacement window (5–8 min) and until the NLB is re-applied. Use it only if the surge cycle above is refused.

```bash
TENANCY=ocid1.tenancy.oc1..aaaaaaaaje52yql3f2nlli7zur5fvweb3xizhkmjbx65eocerfkqge7hkyaq
NODE_POOL_ID=$(oci ce node-pool list --compartment-id "$TENANCY" --query 'data[0].id' --raw-output)

# The node still on the old version:
NODE_NAME=10.0.1.X    # kubectl name (the InternalIP)
NODE_OCID=$(oci ce node-pool get --node-pool-id "$NODE_POOL_ID" \
  --query "data.nodes[?\"private-ip\"=='$NODE_NAME' && \"lifecycle-state\"=='ACTIVE'].id | [0]" --raw-output)

kubectl cordon "$NODE_NAME"
# --disable-eviction only if a PDB would block and downtime is acceptable (see pre-flight 3)
kubectl drain "$NODE_NAME" --ignore-daemonsets --delete-emptydir-data --grace-period=60 --timeout=300s

# CRITICAL: --is-decrement-size false. Default decrements pool size, no replacement created.
oci ce node-pool delete-node \
  --node-pool-id "$NODE_POOL_ID" \
  --node-id "$NODE_OCID" \
  --is-decrement-size false \
  --force

# Wait for the replacement, then label it and re-apply the NLB
until kubectl get nodes --no-headers | grep -v "^$NODE_NAME " | grep -q " Ready "; do sleep 15; done
```

### Post-cycle: re-apply NLB stack (otherwise traffic dies)

When old nodes are deleted, NLB backend IPs still point at the dead nodes. **All ingress (web traffic) goes to a black hole until this is run**.

```bash
gh workflow run terraform-network-loadbalancer.yaml --repo poly-glot/personal-cloud --ref main
```

The 03 stack uses `local.main_node_ip = local.active_nodes[0].private_ip` to derive backend IPs. Re-applying picks up the new node IP and updates `junaid-backend-set` (port 32080 → Traefik HTTP) and `junaid-backend-set-https` (port 32443 → Traefik HTTPS). Traefik's Service is NodePort with the default `externalTrafficPolicy: Cluster`, so any ACTIVE node works as the backend. Run it once the old node is DELETING and the new one is ACTIVE.

Check what the NLB actually points at (there are three NLBs in the tenancy; only `junaid-nlb` is terraform-managed — the two `ticketlist/ticketd-*-nlb` ones are created by `Service type=LoadBalancer` and the OCI cloud controller keeps their backends current on its own):

```bash
NLB=$(oci nlb network-load-balancer list --compartment-id "$TENANCY" --all --query 'data.items[?"display-name"==`junaid-nlb`].id | [0]' --raw-output)
oci nlb backend-set list --network-load-balancer-id "$NLB" --all --query 'data.items[*].{name:name,backends:join(`, `,backends[*].name)}' --output table
```

### Post-cycle: ensure node labels

Traefik has a hard `nodeSelector: role=main`; Redis master has a *preferred* (weight 100) affinity for `role=main`, so it follows Traefik. A new node doesn't get the label automatically. The kubernetes-upgrade workflow has a `label-nodes` job that runs `deployment/node-labeler/` (the node already labelled `main` keeps it; with none labelled, the lowest lexically-sorted node name → `main`; rest → `worker`), but if the workflow failed mid-flight you may need to label manually. In the surge cycle, label the new node `main` by hand before draining the old one.

```bash
kubectl label node 10.0.1.X role=main --overwrite
```

### Verification

```bash
# All nodes on target version + Ready
kubectl get nodes
oci ce node-pool list --compartment-id "$TENANCY" --query 'data[*].{name:name,"k8s":"kubernetes-version"}'

# All ingress hosts reachable
for host in toolbox.junaid.guru directory.junaid.guru; do
  echo "$host: $(curl -s -o /dev/null -w '%{http_code}' -L -m 10 "https://$host/" 2>&1)"
done

# Pods all Running
kubectl get pods -A --no-headers | awk '$4!="Running"&&$4!="Completed"'
```

**ticketd replica does not re-follow a restarted leader — restart it (bit us 2026-09-06).** `ticketlist/ticketd` runs with `TICKETD_SYNC_STANDBYS=1` and `ZIGSTORE_QUORUM_DEADLINE_MS=15000`. When the node hosting the leader (`ticketd-0`) is cycled, the replica (`ticketd-1`) logs `receiver session ended: error.ConnectionClosed — reconnecting` and then never reconnects to the *new* leader pod (stale IP for `ticketd-0.ticketd`). The leader then has no sync standby, so **every write blocks for the 15 s quorum deadline** while reads stay fast. The Cloud Run edge (`ticketlist-edge`) times out at 10 s → users see "internal error" on join-queue, its logs say `engine timeout after 10000ms`, `/api/cart/start` takes 10012 ms, `/healthz/` 503. Pods all look Running; the tell is the agents' `/status` LSNs diverging (`wget -qO- http://<pod-ip>:7001/status` → `durableLsn` leader 114 vs replica 98) and the watchdog's `lagLsn` climbing. Fix: `kubectl -n ticketlist delete pod ticketd-1` — it reboots, fetches a base backup from the current leader, and LSNs converge within seconds. Do this after any node cycle that moved `ticketd-0`. It happened again on 2026-12-31: `ticketd-1` had already moved to the new node, the drain then moved `ticketd-0`, which came back as leader, and the replica stayed at LSN 1931667 while the leader reached 1931670 until it was deleted. Since the shared volume, both replicas restart together. In the drill on 2026-12-31 (all four stateful pods deleted at once) the replica restarted once while the leader booted, then converged without help. On 2026-12-14 the `failover-controller` promoted the replica instead and no delete was needed, so compare LSNs either way (read them twice, a few seconds apart). (Real fix belongs in the ticketd agent: re-resolve the leader on reconnect.)

Fresh nodes show scary-looking transient events for the first ~2 minutes while daemonsets register: `FailedCreatePodSandBox … /run/flannel/subnet.env: no such file`, `CSINode … does not contain driver blockvolume.csi.oraclecloud.com`, and `FailedAttachVolume … device attribute /dev/oracleoci/oraclevdb is already in use` (two PVCs attaching at once). All self-heal. Don't act on them before the 3-minute mark.

### Estimated downtime

- **Control plane upgrade**: ~5–10 min, no workload impact (kubelets keep talking to old API server which is rolling).
- **Node replacement with the surge cycle**: the single Traefik replica has no HA, so expect ~2 min of ingress downtime while it moves (measured with one volume per workload; the shared volume moves in one detach and attach, not yet timed on a node change) and ~90 s more between deleting the old node and the NLB apply.
- **NLB backend re-apply**: the workflow takes about a minute, and **all HTTP/HTTPS traffic is down between the old node's deletion and the apply**. Don't forget it.

---

## Shared data volume

One 150 GB OCI volume holds the data of every stateful pod, one folder each. It replaced four 50 GB volumes on 2026-12-31.

| Folder | Pod | Claim |
|---|---|---|
| `traefik` | `kube-system/traefik` | `kube-system/shared-data` |
| `redis` | `redis/redis-master` | `redis/shared-data` |
| `ticketd-0`, `ticketd-1` | `ticketlist/ticketd-0`, `ticketlist/ticketd-1` | `ticketlist/shared-data` |
| `elasticsearch` | `elasticsearch/elasticsearch-0`, only while awake | `elasticsearch/shared-data` |
| `zig-cdc` | `zig-cdc/zig-cdc` | `zig-cdc/shared-data` |

The volume is `junaid-shared-data`, `ocid1.volume.oc1.uk-london-1.abwgiljr2kc27d7wiodxp6mh5uo3wlhlqmvzbrfzs2b2sg2ndetu74pr2oqa`, created by hand and outside Terraform:

```bash
oci bv volume create --compartment-id "$TENANCY" --availability-domain gRyn:UK-LONDON-1-AD-1 \
  --display-name junaid-shared-data --size-in-gbs 150 --vpus-per-gb 10 --wait-for-state AVAILABLE
```

**Growing it.** The claims have no StorageClass, so Kubernetes volume expansion is not available: grow the volume and the filesystem by hand. An OCI volume cannot be shrunk. These steps took it from 50 GB to 150 GB on 2026-12-31:

1. Scale `traefik`, `redis-master`, `ticketd`, `elasticsearch` and `zig-cdc` to 0 and wait until `kubectl get volumeattachment` is empty.
2. `oci bv volume update --volume-id <ocid> --size-in-gbs <size>` and wait for `AVAILABLE`.
3. Change the size in `shared-storage/`. Check that all five PVs are `Retain`, delete the five PVCs and PVs by name, then `kubectl apply -k shared-storage`.
4. Run a privileged pod that mounts `redis/shared-data` and run `resize2fs <device>` in it (the device is the one `/proc/mounts` shows for the mount). The volume is ext4 with no partition table, so it grows while mounted.
5. Delete the pod and scale back: `traefik` 1, `redis-master` 1, `ticketd` 2, `zig-cdc` 1. Elasticsearch starts with its next request.

A claim cannot cross namespaces, so `shared-storage/` declares one PV and one PVC per namespace, and the five PVs carry the same `volumeHandle`. Kubernetes treats them as one disk: `kubectl get volumeattachment` shows a single attachment, named after whichever PV was used first. `kubectl apply -k shared-storage` needs the `elasticsearch`, `redis`, `ticketlist` and `zig-cdc` namespaces to exist. The ticketd side is in ticketlist-zigstore, `k8s/oke/kustomization.yaml`.

**Rules**

- **Every PV is `Retain`.** With `Delete`, removing one claim would destroy the data of every pod.
- **Every pod mounts with `subPath` or `subPathExpr`,** init containers included. Without it the pod sees, and can overwrite, everyone's data.
- **Never set `fsGroup` on a pod that uses the volume.** The kubelet applies it to the whole disk, not to the folder, and changes the owner of everyone's files.
- **A new folder is created `root:root 0755`.** A workload that does not run as root needs its folder prepared by a root init container or a helper pod. Traefik (uid 65532) relies on its `volume-permissions` init container, which creates `acme.json` and hands it over.
- **One disk, shared fate.** A full disk, a lost volume or a slow neighbour hits every pod on it. ticketd's two replicas protect against a crashed process, not against losing the disk. The volume has no backup policy, so nothing else holds a copy.
- **One node only.** The volume attaches to one node at a time. A second node cannot run any of these pods while the first still does.
- **To add a stateful pod:** pick a new folder name, mount `shared-data` with that `subPath`, and add a PV and PVC pair to `shared-storage/` if the namespace is new.

**Performance.** The volume has run at 10 VPU (Balanced) since 2026-12-31: 60 IOPS and 480 KB/s per GB, so 9,000 IOPS and 72 MB/s for all pods together. It was created at 0 VPU (Lower Cost, 300 IOPS and 36 MB/s) and raised online, with about 3.5 minutes in `PROVISIONING`:

```bash
oci bv volume update --volume-id ocid1.volume.oc1.uk-london-1.abwgiljr2kc27d7wiodxp6mh5uo3wlhlqmvzbrfzs2b2sg2ndetu74pr2oqa --vpus-per-gb 10
```

The PVs still say `volumeAttributes.vpusPerGB: "0"`, which no longer describes the real tier. A PV's volume source is immutable, so the manifests in `shared-storage/` are left as they are.

Measured on 2026-12-31, at 10 VPU unless stated:

| Measurement | Result |
|---|---|
| Random 4 KB read and write, direct I/O, queue depth 64 | 9,700 IOPS |
| Random 4 KB read and write, queue depth 1 | 2,000 IOPS |
| Sequential 1 GB with `dd`, direct I/O | write 85 MB/s, read 74 to 83 MB/s |
| 4 KB `fdatasync` in a ticketd pod, p50 / p95 | 0.5 / 0.7 ms (29 ms p50 at 0 VPU and 50 GB) |
| 4 KB `fdatasync` while 2.3 GB was copied in at 39 MB/s, p50 / p95 / max | 0.6 / 39 / 217 ms |
| Elasticsearch 9.5.9, 2 GB index, cold page cache: first search / first kNN from scale-up | 27 / 41 s (32 / 61 s at 0 VPU) |

Cost: the boot and shared volumes total 197 GB, inside the 200 GB allowance, and December's usage report charged performance units only on the GB above it, so the expected charge is £0 (see [free-tier facts](#oci-free-tier-facts-that-bit-me)). If they were charged on the whole volume, December's rate of £0.68 per 50 GB a month at 10 VPU gives about £2.04.

---

## Elasticsearch, asleep when idle

A single Elasticsearch 9.5.9 node for any consumer that needs one, in its own namespace. It runs only while someone uses it: the first request with an API key starts it, and 30 minutes after the last one it is scaled to zero. Nothing in its manifests refers to a consumer. A consumer needs the endpoint and a key, and nothing else.

### For a consumer

- **Endpoint:** `https://elasticsearch.junaid.guru`, with `Authorization: ApiKey <key>` on every request.
- **Allow up to 60 seconds for the first response.** While Elasticsearch is asleep the request is held, for about 32 seconds, and then answered by Elasticsearch itself. Set the response timeout to 60 seconds and no retry is needed.
- **With a shorter timeout, retry for at least 45 seconds in total.** A request the client abandons still starts Elasticsearch, so a later attempt succeeds.
- **Retry 502, 503 and 504.** They mean that Elasticsearch did not start in time or is not reachable yet. The wake path never sends a redirect or an HTML page.

| Client | Cold wake, 2026-12-31 |
|---|---|
| zig-cdc's Elasticsearch sink: 60 s response timeout, 6 attempts, 200 ms doubling | Succeeds on the first attempt, after 32 s |
| 3 s response timeout, 6 attempts, 200 ms doubling | Fails after 25 s |
| 3 s response timeout, 7 attempts, 1 s doubling | Succeeds on attempt 6, after 47 s |

### How it works

| Piece | Where | Role |
|---|---|---|
| StatefulSet `elasticsearch`, 2 GB heap, 4500 MiB requested, 5 GiB limit | `elasticsearch/` | Data in the `elasticsearch` folder of the [shared volume](#shared-data-volume) |
| Sablier 1.22.2 | `sablier/`, namespace `sablier` | Scales the StatefulSet up and down |
| Sablier plugin v1.5.1 | `terraform/02-traefik/values.yaml` | Lets Traefik ask Sablier before it forwards a request |
| Middleware and IngressRoute `wake-on-request` | `elasticsearch/wake-on-request.yaml` | Hold requests that carry an API key until Elasticsearch is ready |
| Ingress `elasticsearch` | `elasticsearch/ingress.yaml` | Certificate, and every other request |

**Only a request with an `Authorization: ApiKey` header wakes it.** The two routes share the host, and the IngressRoute wins because its rule is longer. Without this split Elasticsearch would never sleep: within 12 minutes of the certificate being issued about 100 requests from strangers had arrived, and more kept coming every few minutes. One in half an hour is enough to keep it awake. On the Ingress they get a 503 while it sleeps and Elasticsearch's 401 while it is awake, and they neither start it nor keep it awake. The header is matched, not checked, so a request with an invalid key does wake it.

**The idle timeout is a sliding window.** Each request with an API key moves the end to 30 minutes after that request. For the request that wakes it, the window starts when Elasticsearch is ready, not when the request was sent. If that client gives up early, the window starts at the moment it gave up. Example: a request at 10:00 is answered at 10:01, so Elasticsearch sleeps at 10:31. Another request at 10:15 moves that to 10:45.

**Settings that look optional and are not**

- **`nativeLB: true` on the IngressRoute.** Traefik normally forwards to pod addresses, and it keeps the list it had when the request arrived. For a request that was held, that list is empty, so the plugin answers with a redirect to the same address (302, or 307 for a POST). With `nativeLB` Traefik forwards to the Service address, which never changes. This is why the plugin's README says that blocking is not supported on Kubernetes.
- **`sablierapp.dev/ready-after: 2s`.** kube-proxy needs a moment to route to a new pod. In the test, 21 of 30 requests released on a wake got a 502 without the delay, and none of 30 with it.
- **`blocking` in the middleware.** The plugin's `dynamic` strategy answers 200 with an HTML waiting page, even to a POST.
- **`timeout: 55s`.** Traefik's default read timeout is 60 seconds, so the wait has to end before it.
- **No `replicas` in the StatefulSet.** `kubectl apply` then leaves a sleeping Elasticsearch asleep and a running one running.

**Permissions.** Sablier can read Deployments and StatefulSets in the whole cluster, and can scale only the workloads that grant it. The grant for this one is the Role `sablier-scale` in the `elasticsearch` namespace. To put another workload to sleep, copy that Role, the labels, the annotations and the routes.

### Credentials

Two Secrets in the namespace `elasticsearch`, created by hand and not in git. These commands print them:

```bash
kubectl -n elasticsearch get secret elasticsearch-credentials -o jsonpath='{.data.password}' | base64 -d
kubectl -n elasticsearch get secret elasticsearch-api-key-zig-cdc -o jsonpath='{.data.api-key}' | base64 -d
```

`elasticsearch-credentials` holds the `elastic` superuser. It has to exist before the first deploy:

```bash
openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 40 \
  | kubectl -n elasticsearch create secret generic elasticsearch-credentials --from-literal=username=elastic --from-file=password=/dev/stdin
```

**An API key for another consumer.** Elasticsearch has to be awake: `kubectl -n elasticsearch scale statefulset elasticsearch --replicas=1` starts it, and Sablier puts it back to sleep after five idle minutes. The key goes straight into a Secret and is not printed. Replace `"*"` with the consumer's index names to keep it away from other consumers' data.

```bash
CONSUMER=my-app
kubectl -n elasticsearch exec -i elasticsearch-0 -c elasticsearch -- sh -c \
  'curl -fsS -u "elastic:$ELASTIC_PASSWORD" -H "Content-Type: application/json" -d @- localhost:9200/_security/api_key' <<JSON \
  | jq --arg consumer "$CONSUMER" '{apiVersion: "v1", kind: "Secret", metadata: {name: ("elasticsearch-api-key-" + $consumer), namespace: "elasticsearch"}, stringData: {"api-key": .encoded, id: .id}}' \
  | kubectl create -f -
{"name": "$CONSUMER", "role_descriptors": {"$CONSUMER": {"cluster": [], "indices": [{"names": ["*"], "privileges": ["create_index", "delete_index", "maintenance", "read", "view_index_metadata", "write"]}]}}}
JSON
```

The key `zig-cdc` was created this way. It can create, fill, search and delete indices. It gets a 403 on everything at cluster level, and that includes `GET /` and `/_cluster/health`. Spring Boot's Elasticsearch health check calls `/_cluster/health`, so the consumer has to switch it off (`management.health.elasticsearch.enabled=false`) or use a key with the cluster privilege `monitor`. With the check on, every probe would also keep Elasticsearch awake.

To revoke a key, send `DELETE /_security/api_key` with `{"ids": ["<id from the Secret>"]}` as `elastic`, then delete the Secret.

### Operating it

- **Change the idle timeout:** `sessionDuration` in `elasticsearch/wake-on-request.yaml`, then `kubectl apply -k elasticsearch`. A running session keeps its old end until the next request. Never go below one minute: when the client gives up early, a shorter session ends before Elasticsearch is ready and stops it again.
- **Start or stop it by hand:** `kubectl scale`. After a start by hand, or a restart of Sablier while Elasticsearch is up, Sablier adopts it within 30 seconds with a five-minute session.
- **See what Sablier did:** `kubectl -n sablier logs deploy/sablier`. `dispatched` is a wake, `expired` is a sleep.
- **Deploy order:** the namespace, `shared-storage`, Traefik, `sablier`, `elasticsearch`. Both workflows follow it.

**Upgrading Traefik.** Plugin v1.5.1 is the last version for Traefik 3.6 and 3.7, and v1.6.0 needs 3.8. When the chart pin moves, move `experimental.plugins.sablier.version` in the same change, then test a cold wake. Traefik downloads the plugin every time it starts. If the download fails, it logs `Plugins are disabled because an error has occurred`, starts anyway and serves every other host. Requests with an API key then fall through to the Ingress: they work while Elasticsearch is awake and get a 503 while it sleeps, and nothing wakes it. Restart Traefik once the plugins site is reachable.

### Measured on 2026-12-31

| Measurement | Result |
|---|---|
| First request from cold, over the internet, to Elasticsearch's answer | 32.1 to 33.9 s |
| Request while awake | 0.1 to 0.4 s |
| Scale to zero, until the pod is gone | 4 s |
| Node memory in use, awake / asleep, nearly empty data folder | 5,040 MiB / 2,563 MiB |
| Ingress downtime when the plugin was added (rolling update) | none in 179 requests over 35 s |

A larger index makes the first searches slower and fills more of the 5 GiB (see [Performance](#shared-data-volume)).

### When something fails

| Situation | What a client with a key gets |
|---|---|
| Elasticsearch does not become ready in 55 s | 504 with a JSON body. The start goes on, so a later request can succeed |
| Sablier is down, Elasticsearch awake | Normal answers, because of `failOpen` |
| Sablier is down, Elasticsearch asleep | 502 at once, until Sablier is back |
| Traefik restarts while a request is held | Not tested. Traefik's default grace period is 10 seconds, so expect a closed connection. The start goes on, so a retry succeeds |
| The node is replaced | Not tested. Nothing answers until the shared volume has moved and Traefik is back. The first request with a key then starts Elasticsearch on the new node, which also has to pull its image, so expect more than 55 s and a 504 or two |
| A primary shard is lost | The start-up check waits for all primary shards, so Elasticsearch never becomes ready and its container restarts every five to ten minutes. `/_cluster/health` in the pod shows `red` |

---

## zig-cdc connector

[zig-cdc](https://github.com/poly-glot/zig-cdc) copies changes of the `directory` database on the HeatWave instance into Elasticsearch. One replica in namespace `zig-cdc`, strategy `Recreate`, no Service.

| Piece | Where |
|---|---|
| Deployment, views and MySQL CA | zig-cdc-directory, `k8s/oke/` |
| Namespace | `zig-cdc/namespace.yaml` |
| Volume claim, state in the `zig-cdc` folder of the [shared volume](#shared-data-volume) | `shared-storage/zig-cdc.yaml` |
| Database `directory` | firebase-cloud, `terraform/apps/cdc-directory.tf` |
| MySQL user `directory-cdc`, password in the GSM secret `cdc-directory-repl-pass` | `terraform/06-mysql-apps/` |

The views file is outside `k8s/oke/`, so `kubectl apply -k` refuses it. From the zig-cdc-directory checkout:

```bash
kubectl kustomize --load-restrictor LoadRestrictionsNone k8s/oke | kubectl apply -f -
```

Its two Secrets are created by hand. Neither command prints a value:

```bash
gcloud secrets versions access latest --secret=cdc-directory-repl-pass --project=firebase-cloud-491613 \
  | kubectl -n zig-cdc create secret generic mysql-replication --from-file=password=/dev/stdin

kubectl -n elasticsearch get secret elasticsearch-api-key-zig-cdc -o json \
  | jq '{apiVersion: "v1", kind: "Secret", metadata: {name: .metadata.name, namespace: "zig-cdc"}, data: {"api-key": .data["api-key"]}}' \
  | kubectl create -f -
```

- **Elasticsearch only through `https://elasticsearch.junaid.guru`.** The request with the API key is what wakes it (see [below](#elasticsearch-asleep-when-idle)). The in-cluster Service bypasses the wake.
- **The binlog is kept for one hour.** A connector that was down for longer stops with MySQL error 1236 and has to take a new snapshot: scale it to 0, delete the two state files, leave the marker that makes it empty its own indices first, and scale it to 1. Without the marker it refuses an index that already holds documents.

```bash
kubectl -n zig-cdc scale deployment zig-cdc --replicas=0
kubectl -n zig-cdc run reset --rm -i --restart=Never --image=docker.io/library/busybox:1.37 --overrides='{"spec":{"containers":[{"command":["sh","-c","rm /state/gtid_executed /state/schema_history && echo unfinished > /state/gtid_executed.snapshot && chown 1000:1000 /state/gtid_executed.snapshot"],"image":"docker.io/library/busybox:1.37","name":"reset","volumeMounts":[{"mountPath":"/state","name":"data","subPath":"zig-cdc"}]}],"volumes":[{"name":"data","persistentVolumeClaim":{"claimName":"shared-data"}}]}}'
kubectl -n zig-cdc scale deployment zig-cdc --replicas=1
```

- **It reads the whole binlog of the instance,** including every other app's changes, and filters on its side. A partial JSON update from any database stops it while `binlog_row_value_options` is `PARTIAL_JSON`, and so does a single row over 1 MiB (`CDC_EVENT_BYTES_MAX`).
- **The CA certificate expires on 2029-12-01.** It is `k8s/oke/mysql-ca.pem` in zig-cdc-directory. A replaced HeatWave instance has a new one.

---

## Security lists have two writers

`junaid-public-subnet-sl` and `junaid-private-subnet-sl` are written by Terraform (`terraform/01-infrastructure/sg.tf`) and by OCI's cloud controller. The two `Service type=LoadBalancer` objects `ticketlist/ticketd-leader-nlb` and `ticketlist/ticketd-read-nlb` set `security-list-management-mode: All`, so the controller adds:

| List | Direction | Peer | TCP ports |
|---|---|---|---|
| public | ingress | `0.0.0.0/0` | 19111 |
| public | egress | `10.0.1.0/24` | 31137, 31542, 10256 |
| private | ingress | `10.0.0.0/24` | 31137, 31542, 10256 |

**Terraform owns the whole list, so every apply removes any rule `sg.tf` does not declare.** Both `terraform-infrastructure.yaml` and `kubernetes-upgrade.yaml` apply with `-auto-approve`. On 2026-12-31 an apply removed the controller's rules and both load balancers refused connections on 19111 for about two minutes, until the Services were re-synced. The controller restored the rules within ten seconds of a Service change:

```bash
for svc in ticketd-leader-nlb ticketd-read-nlb; do
  kubectl -n ticketlist annotate svc "$svc" resync="$(date +%s)" --overwrite
  kubectl -n ticketlist annotate svc "$svc" resync-
done
```

**The node ports are declared in Terraform and must stay equal to the Services'.** `local.ticketd_node_ports` in `sg.tf` matches the `nodePort` of each Service in ticketlist-zigstore, `k8s/oke/services-nlb.yaml`: 31137 for the leader, 31542 for reads. Change both together. A new `Service type=LoadBalancer` with this mode needs its rules in `sg.tf` before the next apply.

---

## ocirsecret recovery

If ocirsecret is missing or stale, every fresh image pull from OCIR fails with `denied: Anonymous users are only allowed read access`.

### Before deleting an OCI auth token

The user has one ACTIVE auth token, `OCIR ocirsecret 2026-04-26`. The 2023-09-14 `Docker Registry` token was deleted on 2026-12-14. Consumers of the 2026 token:

| Consumer | How we know |
|---|---|
| Cluster `ocirsecret` (all namespaces) and the ClusterSecret template | Content fingerprints match `default/ocirsecret`, created 2026-04-26 07:56 |
| Devbox Docker login (`/dev/shm/devbox-docker`) | Fingerprint of the `lhr.ocir.io` auth matches the cluster secret |
| `poly-glot/toolbox` CI (`cd.yaml`, `login-ocir`, repo secret `OCI_AUTH_TOKEN`) | Proven by CD run 49281246474 |
| `poly-glot/zig-directory` CI (same setup) | Proven by rerunning PR run 49040315785 and by CD run 49293224360 |
| `poly-glot/ticketlist-api` and `poly-glot/guestbook` CI (same setup) | Secret set 2026-12-14; not run since |
| `poly-glot/personal-cloud` `secrets-copy*.yaml` (manual; pushes every `OCI_*` secret to question-time and guestbook) | Secret set 2026-12-14 |
| shehryar, question-time, crea8ivedesign, crea8ivedesign-wp, thehighlands, pakistan-2003, amazingcar-2003 | Hold `OCI_AUTH_TOKEN` but no workflow reads it; set 2026-12-14 so no stale value lingers |

OCI does not show when a token was last used, and GitHub does not reveal secret values. So before deleting a token (for example, to make room when rotating):

1. Find every repo holding the secret, not just the ones whose code mentions OCIR: `gh repo list poly-glot -L 200 --json name -q '.[].name' | while read n; do gh secret list -R poly-glot/$n | grep -q '^OCI_AUTH_TOKEN' && echo $n; done`. On 2026-12-14 that found 12 repos; `gh search code "ocir.io"` had suggested 2.
2. Set `OCI_AUTH_TOKEN` in all of them to the token you keep.
3. Prove the repos whose CI logs in to OCIR: the "Log into OCIR" step must pass. GitHub reruns only runs younger than 30 days, and these `cd.yaml` files have no `workflow_dispatch`, so an empty commit to `main` may be the only way.
4. Delete the token.

```bash
# OCI auth token (legacy, free, max 2 per user). Quota check:
USER_ID=ocid1.user.oc1..aaaaaaaaedaopebst3ct5zy4grlijiho3tdyxawx4rpk6epcveegtuwsjafa
oci iam auth-token list --user-id "$USER_ID"

# Create one (token shown ONCE in response, capture it):
TOKEN=$(oci iam auth-token create --user-id "$USER_ID" --description "OCIR ocirsecret $(date +%Y-%m-%d)" \
  --query 'data.token' --raw-output)

# Mirror to GSM for future readability:
echo -n "$TOKEN" | gcloud secrets versions add oci-auth-token-ocirsecret --data-file=- --project=firebase-cloud-491613

# Create secret in default. NOTE: do NOT name the bash var USERNAME — zsh
# treats USERNAME as a built-in variable that holds the OS user. Use OCIR_USER.
OCIR_USER='lrhvckxzwf3l/oracleidentitycloudservice/junaid@simpleux.co.uk'
kubectl delete secret ocirsecret -n default --ignore-not-found
kubectl create secret docker-registry ocirsecret \
  --docker-server=lhr.ocir.io \
  --docker-username="$OCIR_USER" \
  --docker-password="$TOKEN" \
  --namespace=default

# toolbox (labelled registry=oci) is owned by the ClusterSecret:
# refresh its template from default. Never hand-create a copy there, or the
# operator jams on "already exists" and its template goes stale.
umask 077
kubectl get secret ocirsecret -n default -o json | jq '{spec:{template:{data:.data}}}' > /tmp/csec-patch.json
kubectl patch clustersecrets.core.cs.sap.com ocirsecret --type merge --patch-file /tmp/csec-patch.json && rm -f /tmp/csec-patch.json
kubectl get clustersecrets.core.cs.sap.com ocirsecret -o jsonpath='{.status.state}'   # Ready

# redis is not labelled: plain copy
kubectl delete secret ocirsecret -n redis --ignore-not-found
kubectl get secret ocirsecret -n default -o yaml \
  | sed "s/namespace: default/namespace: redis/" \
  | kubectl create -f -
```

The operator does not watch Secret deletions and backs off after errors. If an operator-owned copy goes missing, nudge a reconcile with `kubectl annotate clustersecrets.core.cs.sap.com ocirsecret reconcile-trigger="$(date +%s)" --overwrite`, then remove the annotation with `reconcile-trigger-`.

Long-term fix: switch OKE to **Instance Principal** auth for OCIR (no token rotation, no per-namespace copying). Requires a one-time IAM dynamic group + policy. Not done yet.

---

## OCI Container Registry — what NOT to delete

`oci artifacts container image delete` on an "untagged" image is dangerous.

OCIR multi-arch images use a **manifest list** (index) at the tag, which references per-platform child manifests that themselves are untagged. Deleting an untagged child leaves the tag pointing at a list that can't resolve, and `kubelet` fails with `manifest unknown`. **Old nodes hide this** because they have layers cached locally; new nodes (post node-cycle) can't pull.

Safe pruning:

- Walk every tagged manifest and exclude the digests it references.
- Or just keep ALL manifests within an N-day window regardless of tag status.
- **Tag versions are full git SHAs (40 chars), not 20**. Truncating in `kubectl set image` produces `manifest unknown`.

Side-effect from April 2026 cleanup: shehryar/ticketlist-api/toolbox images broke when the cluster cycled to new nodes. Recovery required pushing fresh builds from each app repo.

---

## Cross-repo MySQL provisioning

See `docs/superpowers/specs/2026-04-25-mysql-app-provisioning-design.md`. Adding a new app DB:

1. In `firebase-cloud`: edit `terraform/apps/<app>.tf`, add `module "<app>_db"` with `source = "../modules/app-with-mysql"`. Add to `locals.mysql_apps` in `mysql-catalog.tf`. Push to main.
2. firebase-cloud auto-applies → creates SA, secret shells (`<app>-db-{user,pass,name}`), IAM bindings, updates `mysql-app-catalog` GSM secret, and dispatches personal-cloud's `terraform-mysql-apps.yaml`.
3. personal-cloud workflow reads catalog → provisions OCI MySQL DB + user + writes secret versions.
4. App's Cloud Run reads the GSM secrets via `secret_key_ref`.

Stale MySQL admin creds live in GSM as `db-admin-user` / `db-admin-pass`. OCI tfstate creds live in GSM as `oci-tf-aws-access-key-id` / `oci-tf-aws-secret-access-key`.

---

## OCI free-tier facts that bit me

- **Block volume minimum**: 50 GB. Kubernetes PVCs requesting `1Gi` get a 50 GiB volume. Cannot shrink.
- **Put new stateful data on the [shared volume](#shared-data-volume), not in a new claim.** Every claim on the default `oci-bv` class is another 50 GB volume at 10 VPU. Above the 200 GB allowance that costs ≈ £1.02/mo for storage plus ≈ £0.68/mo for "Block Volume - Performance Units".
- **Performance units are free inside the 200 GB allowance.** In the December 2026 usage report the boot volume counted as "Block Volume - Free" ran at 10 VPU and had no performance-unit charge. Only volumes above the allowance were charged for them.
- **A volume's VPU tier CAN be changed in place with the OCI CLI, without touching the PVC.** `oci bv volume update --volume-id <ocid from the PV's spec.csi.volumeHandle> --vpus-per-gb 10` is online (state goes PROVISIONING → AVAILABLE while attached and in use). The StorageClass on the PVC then no longer describes the real tier, so note it here. Done on 2026-10-27 for the dmozdb volume, since deleted.
- **A PVC's storage class and a StatefulSet's `volumeClaimTemplates` are both immutable.** Moving data means: scale to 0, mount the old claim read-only and the new one in a root helper pod, `cp -a`, compare checksums, then start the workload on the new claim. A StatefulSet has to be deleted and recreated; its claims survive that when `persistentVolumeClaimRetentionPolicy` is `Retain`. Set the old PV to `Retain` before anything else, because the default classes delete the OCI volume with the claim.
- **denokv's SQLite lives in the WAL.** `denokv.sqlite` is a 4 KB stub; the data is in `denokv.sqlite-wal` (~170 KB). Copy all three files (`.sqlite`, `-shm`, `-wal`) or a restore silently yields an empty database, and reading with `?immutable=1` reports `no such table: kv` because the WAL isn't replayed.
- **Volume backup billing**: orphan backups from deleted boot volumes still cost ~$0.018/GB·mo on `unique-size-in-gbs`. The bronze policy backup naming `Auto-backup ... via policy: bronze` indicates auto-attached policy from console (not terraform). Check periodically.
- **NLB**: Network Load Balancers are **free** — the August 2026 usage report shows £0 for NLB with three running all month (`junaid-nlb` on 80/443/3306/33060, plus `ticketlist/ticketd-read-nlb` and `ticketlist/ticketd-leader-nlb` auto-created by `Service type=LoadBalancer`). The earlier "$17/mo" note was wrong; that price is for the L7 Load Balancer, which we don't use.
- **The only paid line item is block storage.** Verified via `oci usage-api usage-summary request-summarized-usages … --query-type COST --group-by '["resourceId","skuName"]'` for August 2026: total £6.84, all "Block Volume - Storage" + "Performance Units". Always Free covers 200 GB of boot + block combined. The cluster holds 197 GB (one 47 GB OKE boot volume and the 150 GB shared volume), 3 GB under the allowance, so the volumes bill £0; volume backups are charged separately. A surge cycle adds a second 47 GB boot volume, which is billed for the minutes it exists. A PVC requesting 1Gi or 10Gi still gets a 50 GB volume (OCI minimum), so the bill counts 50 GB per provisioned claim regardless of what the manifest asks for. Compute (1 × A1.Flex 4 OCPU/24 GB = exactly the 4 OCPU/24 GB ceiling), MySQL.Free, the BASIC OKE cluster, object storage and VCNs all bill £0.
- **NAT gateways**: free. Multiple stale gateways from old `oke-vcn-quick-*` VCNs are harmless cost-wise.
- **OCI auth tokens**: 2 per user max. Check quota before generating.
- **Customer Secret Keys** (S3-compat for OCI Object Storage): also 2 per user max. Used for terraform tfstate backend.

---

## Player

A small Swift web server for the kids' videos, in `player/`, served at player.junaid.guru and player-oci.junaid.guru.

- It has no persistent volume. Videos live in the Google Cloud Storage bucket `firebase-cloud-491613-player-data`; `/data` is scratch space that empties on every restart.
- The pod signs in to Google with its service-account token. Google trusts the cluster's service-account signing key, whose public half is stored in the firebase-cloud repo at `terraform/apps/oke-jwks.json`. If the key ever changes, refresh that file from `kubectl get --raw /openid/v1/jwks`.
- The `player-panel` secret (key `PANEL_PASSWORD`) is made by hand, is not in git, and must exist before the pod can start. Create the namespace first: `kubectl apply -f player/namespace.yaml`.
- Apply: `kubectl apply -k player`
- New image: `kubectl -n player set image deployment/player player=ghcr.io/poly-glot/kids-player-server:<sha>`. Applying the folder again puts the image back to the tag in `player/deployment.yaml`.
