# Plan: EKS + Flux Operator + SOPS/age + csi-driver-spiffe

Written 2026-12-24. When checked that day, this repository had no commits, and
its GitHub remote was publicly readable.

**Goal:** a disposable EKS cluster that deploys applications from other git
repositories. Secrets live in those repositories as SOPS files encrypted with
age, so AWS Secrets Manager isn't needed. Workloads get SPIFFE certificates
from cert-manager's `csi-driver-spiffe`. An example Go app exercises all of it.

## Decisions

| Topic | Choice | Reason |
|---|---|---|
| SPIFFE | cert-manager `csi-driver-spiffe` by default | Certificates as files, with no SPIRE server or agents |
| SPIFFE, second option | SPIRE, chosen per cluster | DNS names in certificates, and the Workload API |
| Provisioning | `eksctl` ClusterConfig and shell scripts | Your choice; close to an earlier project |
| Lifetime | Brought up and torn down; public subnets, no NAT gateway | Your choice; cheapest |
| Age keys | One per app, in that app's namespace | A leaked key exposes one app |
| Key type | Post-quantum (`age-keygen -pq`) | Public ciphertext can be collected now and attacked later. Flux supports it from 2.9 |
| Tenancy | Flux multitenant mode | Another repository can change only its own namespace |
| Nodes | 2 × `t4g.medium` (arm64), one zone | Cheap, and matches images built on your Mac |
| Images | GHCR, built by GitHub Actions | No registry credentials, and no AWS account ID in a public repository |

### Versions to pin

Kubernetes 1.36 (EKS standard support until 2027-08-02), Flux 2.10.2,
flux-operator and flux-instance charts 0.65.0, cert-manager v1.22.0,
csi-driver-spiffe v0.16.0.

## Layout

```text
cluster/
  eks.yaml.tmpl              eksctl ClusterConfig; AWS_REGION is required, no default
  kind.yaml                  local cluster for testing without AWS
  flux-values.yaml           FluxInstance: multitenant, syncs clusters/demo
clusters/demo/               what Flux reads first, with cert-manager issuing
clusters/demo-spire/         the same, with SPIRE issuing
infrastructure/
  cert-manager/              HelmRelease, default approver off
  spiffe/cert-manager/       CA, ClusterIssuer and csi-driver-spiffe
  spiffe/spire/              SPIRE server, agents and CSI driver
tenants/
  hello-spiffe/              namespace, RBAC, GitRepository, Kustomization
examples/hello-spiffe/       stands in for a separate application repository
  main.go, main_test.go, go.mod, Containerfile
  deploy/base/               Deployments, Service, secret.sops.yaml
  deploy/overlays/           cert-manager (files) and spire (socket)
scripts/                     up.sh, down.sh, new-key.sh, check-encrypted.sh, check.sh
.github/workflows/           test and image build
.sops.yaml                   recipients by path
keys/                        age private keys, gitignored
```

## How it works

### Bootstrap

`scripts/up.sh kind|eks` can be rerun safely:

1. Create the cluster, with its own kubeconfig and never `~/.kube/config`.
   For EKS it prints what will be billed and refuses to run without `--yes`.
2. Create each app's namespace and install its key as the Secret `sops-age`.
3. Install the `flux-operator` chart, then the `flux-instance` chart.
4. Flux applies the rest: cert-manager, then SPIFFE, then tenants.

The repository is public, so Flux needs no git credential for it. A private app
repository needs a read-only deploy key in its tenant namespace.

### Secrets

- Files are ordinary Kubernetes Secrets named `*.sops.yaml`. Only `data` and
  `stringData` are encrypted, because Flux has to read the metadata.
- Each file has two recipients: the app's key, for the cluster, and your
  personal key, for editing. To edit one:
  `SOPS_AGE_KEY_FILE=keys/personal.agekey sops edit <file>`.
- The tenant's Kustomization names its own key in `decryption.secretRef`.
- Flux's `--sops-age-secret` flag stays unset. It is a controller-wide fallback
  key, which would undo the separation between apps.
- A pre-commit hook and CI run `check-encrypted.sh` to refuse plaintext.

**Difference from the earlier SOPS proof of concept:** there, etcd held only ciphertext and an
init container decrypted. Here Flux decrypts and creates a normal Secret, so
anyone who can read Secrets in the namespace can read the value.

**Back up `keys/`.** Keys outlive each cluster, and `up.sh` reinstalls them.

### SPIFFE with cert-manager

- IDs look like `spiffe://eks-flux.internal/ns/<namespace>/sa/<serviceaccount>`.
- Pods mount `tls.crt`, `tls.key` and `ca.crt`. Certificates last one hour and
  the driver renews them, so apps must reload the files.
- **Certificates carry no DNS names.** Peers must check the SPIFFE ID. Software
  that only checks hostnames can't use them, which is why
  an earlier project dropped this driver.
- cert-manager's default approver must be off, or it races the SPIFFE approver
  and defeats its checks. `autoApproveNonSPIFFE: true` makes the SPIFFE
  approver handle all other issuers, so ordinary certificates still work.
- The CA certificate and the driver go in **one** Flux Kustomization. The CA
  needs the driver chart's approver, and the driver's pods need the CA, so
  ordering one after the other would deadlock.
- The driver mounts only the CA's `ca.crt`, never its private key.
- The CA is self-signed and new for each cluster.

### SPIFFE with SPIRE

A cluster uses one or the other: `up.sh kind` or `up.sh kind-spire`. Each
`clusters/` folder selects the platform folder and, through `${spiffe}`, the
overlay its tenants deploy.

- SPIFFE IDs are the same, so checks between workloads don't change. The two
  have different CAs, so workloads in one cluster don't trust the other's.
- Pods mount a socket instead of files. `go-spiffe` reads it when
  `SPIFFE_ENDPOINT_SOCKET` is set. Software that needs files would need a
  `spiffe-helper` sidecar.
- Certificates also carry the DNS names of any Service in front of the pod.
- There is no cert-manager. If one is added, leave its default approver on.
- The SPIRE server keeps its CA key on a volume, so **EKS would need the EBS
  CSI driver**, which the EKS details below leave out.

### Tenants

Multitenant mode blocks cross-namespace references and stops anything without a
named service account from running with controller privileges. Therefore:

- Each tenant has its own `GitRepository`, `Kustomization` and service account,
  which has `admin` on that namespace only.
- The tenant folder also lets the namespace's pods create
  `CertificateRequests`, which the SPIFFE driver requires.
- Platform Kustomizations and HelmReleases stay in `flux-system` and name their
  service accounts explicitly.

To onboard an app: run `new-key.sh <app>`, copy the tenant folder, change the
repository URL and path, and add `.sops.yaml` to the app's repository.

### Example app

One Go binary with two modes, each under its own service account:

- **server:** requires mutual TLS, accepts only the client's SPIFFE ID, and
  reads its greeting from the decrypted Secret. It never logs the value.
- **client:** calls the server in a loop and checks the server's SPIFFE ID.

It uses `go-spiffe/v2` and reloads the certificate files as they rotate. Its
`GitRepository` points at this repository for now; moving the app out later
means changing the URL and path.

## Build order

Steps 1–4 were done on 2026-12-24. On Kind, every check passes,
including certificate renewal without a restart. EKS support in the scripts
and `cluster/eks.yaml.tmpl` come with step 5.

1. **Safety first:** `.gitignore`, keys, `.sops.yaml`, plaintext check and hook.
2. **Example app:** code, tests, image, encrypted Secret.
3. **Platform manifests:** Flux, cert-manager, SPIFFE, tenant.
4. **Prove it on Kind.** Flux reads from GitHub, so this needs a push.
5. **Prove it on EKS,** then tear it down.
6. **README:** setup, onboarding, key rotation, teardown.

## Done when `scripts/check.sh` passes on Kind and EKS

1. Every Flux resource is Ready.
2. The server uses the decrypted value, and git holds only ciphertext.
3. Client and server complete mutual TLS with the expected SPIFFE IDs.
4. A pod under a different service account is refused.
5. A certificate rotates without a pod restart.
6. A tenant manifest aimed at another namespace is refused.
7. An app's key can't decrypt a file encrypted for another app.
8. After `down.sh`, no cluster, node or volume remains in AWS.

## EKS details

- Nodes have public IPs but accept no inbound internet traffic. The API
  endpoint is public and requires IAM authentication.
- Pods can't reach the node's IAM credentials (`disablePodIMDS`).
- VPC CNI network policy is on, so Flux's NetworkPolicies are enforced.
- There is no EBS driver, load balancer, ingress or autoscaling. Nothing in the
  example needs them, and leaving them out keeps teardown clean.
- Rough cost is $0.20 an hour (control plane about $0.10, plus nodes, disks and
  public IPs). This is an estimate from memory; check current pricing.

## Needed from you

- **Region:** set `AWS_REGION` when you run `up.sh eks`.
- **Image:** push the tag `hello-spiffe/v0.1.0` to publish the version the
  example uses. Kind can load a local build instead.
- **Container package:** a new GHCR package may start private. If so, make it
  public once in GitHub's settings.
- **Approval** before creating the EKS cluster.

## Not yet verified

- That this `eksctl` build accepts Kubernetes 1.36. The offline check stopped
  at AWS authentication.
- Flux's NetworkPolicies. Kind on podman cuts off all traffic for pods they
  select, so `up.sh` turns them off there. EKS will be their first test.

The cert-manager and csi-driver-spiffe images all have arm64 builds (checked
2026-12-24). The Flux images haven't been checked.
