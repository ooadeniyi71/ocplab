# Rubrik backup agent (9.6.2) – GitOps runbook

Deploys the Rubrik Kubernetes backup agent to ACM-managed OpenShift clusters
with OpenShift GitOps (Argo CD). Hub-side rollout objects live in
[`gitops/acm/rubrik-agent`](../../gitops/acm/rubrik-agent); controller RBAC in
[`gitops/rbac/rubrik-agent-rbac.yaml`](../../gitops/rbac/rubrik-agent-rbac.yaml).

> **Status:** not yet deployed. `overlays/local-cluster` still needs the agent
> args and the sealed registration/pull secrets from a real RSC manifest, and the
> manifests have not had a server-side dry-run against a cluster yet.

## Layout

```
rubrik-agent/
├── base/                     Namespace rubrik-kupr, SA rubrik-backup-agent, RBAC,
│                             nonroot-v2 SCC binding, Deployment (tag 9.6.2 pinned here)
├── overlays/
│   ├── local-cluster/        hub cluster: image path + sealed secrets (per cluster)
│   │   └── secret.example.yaml   template only, never committed with real values
│   └── test/                 CI fixture: fake values matching test/sample-rsc-manifest.yaml
└── test/
    ├── sample-rsc-manifest.yaml  SYNTHETIC manifest used by CI
    └── verify.sh                 render an overlay and diff it against an RSC manifest
```

| Object | Name |
|---|---|
| Namespace | `rubrik-kupr` |
| ServiceAccount / Deployment | `rubrik-backup-agent` (container `backup-agent`) |
| ClusterRole / binding | `rubrik-backup-role` / `rubrik-backup-agent-binding` |
| Config secret | `rubrik-agent-config` |
| Image pull secret | `rubrik-regcred` |
| Image | `registry.rubrik.com/kupr/backup-agent:9.6.2` |
| SCC | built-in `nonroot-v2` |

## Prerequisites

- OpenShift GitOps operator on the hub; ACM with the target clusters imported.
- CSI snapshots on each target cluster. With LVMS the `LVMCluster` needs a
  `thinPoolConfig` (the repo's `lvmcluster.yaml` has one); check
  `oc get volumesnapshotclass` shows `lvms-vg1`.
- Sealed Secrets controller on each target cluster, and `kubeseal` locally
  (`brew install kubeseal`). External Secrets works too – swap the sealed files
  for an `ExternalSecret` that produces the same Secret names.
- Network access from the cluster to RSC and `registry.rubrik.com`
  (or mirror the image and change `newName` in the overlay).
- Local tools: `oc`, `jq`, `yq`.

## Finish-up steps

### 1. Get the real manifest from RSC
RSC → **Inventory → Kubernetes → Add cluster**. Save the generated YAML outside
the repo (it contains a registration token), e.g. `~/Downloads/rsc-local-cluster.yaml`.

### 2. Compare it with the overlay
```bash
cd acm-operators-config/rubrik-agent
test/verify.sh overlays/local-cluster ~/Downloads/rsc-local-cluster.yaml
```
Every `FAIL` names a value to copy into the overlay:
- **args** → add a `patches:` entry to `overlays/local-cluster/kustomization.yaml`
  (see `overlays/test/kustomization.yaml` for the pattern).
- **image** → `images[].newName` in the overlay (keep the tag in `base`).
- **ClusterRole rules / SCC** → if Rubrik's manifest needs more than `base/rbac.yaml`
  or `nonroot-v2`, change `base/` (affects every cluster).
- **secret keys** → use the manifest's key names in step 3.

If the RSC manifest uses different object names, update the variables at the top
of `test/verify.sh` (`NS`, `DEPLOY`, `CLUSTERROLE`, `SECRET`).

### 3. Seal the secrets (run against the *target* cluster)
```bash
cd overlays/local-cluster
cp secret.example.yaml /tmp/rubrik-secret.yaml    # fill in real values, outside the repo
kubeseal --format yaml -n rubrik-kupr < /tmp/rubrik-secret.yaml \
  > rubrik-agent-config.sealedsecret.yaml

oc create secret docker-registry rubrik-regcred -n rubrik-kupr \
  --docker-server=registry.rubrik.com --docker-username=<user> --docker-password=<pass> \
  --dry-run=client -o yaml | kubeseal --format yaml > rubrik-regcred.sealedsecret.yaml
rm /tmp/rubrik-secret.yaml
```
Uncomment both lines under `resources:` in `overlays/local-cluster/kustomization.yaml`.

### 4. Verify, then open a PR
```bash
test/verify.sh overlays/local-cluster ~/Downloads/rsc-local-cluster.yaml
```
While logged in to the cluster this also runs `oc apply --dry-run=server`.
CI (`.github/workflows/rubrik-agent-verify.yaml`) re-checks every overlay and
rejects plaintext Secrets outside the test fixtures.

### 5. Apply the hub-side objects (once)
```bash
oc apply -f gitops/rbac/rubrik-agent-rbac.yaml
oc apply -k gitops/acm/rubrik-agent
```
Nothing in the cluster watches these paths automatically. To manage them through
GitOps instead, add `gitops/acm/rubrik-agent` to the hub's root Application.

### 6. Onboard a cluster
```bash
oc label managedcluster local-cluster backup=rubrik
```
For another cluster `<name>`: copy `overlays/local-cluster` to `overlays/<name>`,
seal that cluster's own secrets (step 3), merge, then label it.
The Placement keeps unreachable clusters selected so a network blip does not
prune the agent.

### 7. Check it
```bash
oc get applicationset,applications -n openshift-gitops | grep rubrik
oc get pods -n rubrik-kupr                     # on the target cluster
oc logs -n rubrik-kupr deploy/rubrik-backup-agent | tail
```
In RSC the cluster should show **Connected**; then assign SLA domains to namespaces.

## Upgrading the agent
Change `newTag` in `base/kustomization.yaml` and the `app.kubernetes.io/version`
labels in `base/deployment.yaml`, update `EXPECTED_TAG` in `test/verify.sh`,
and open a PR.

## Troubleshooting

| Symptom | Likely cause / fix |
|---|---|
| Pod `CreateContainerConfigError` | `rubrik-agent-config` missing – sealed secret not added or controller can't decrypt (sealed for a different cluster). |
| `ImagePullBackOff` | `rubrik-regcred` missing/wrong, or no egress to the registry. |
| `unable to validate against any security context constraint` | Agent needs more than `nonroot-v2`; bind the SCC Rubrik's manifest requires in `base/scc-rolebinding.yaml`. |
| Argo sync: `attempting to grant RBAC permissions not currently held` | `gitops/rbac/rubrik-agent-rbac.yaml` not applied (needs `escalate`/`bind`). |
| No Application generated | Cluster not labelled `backup=rubrik`, not in the `default` ManagedClusterSet, or `overlays/<name>` missing. |
| Snapshots fail | No `VolumeSnapshotClass` – LVMS without a thin pool. |
