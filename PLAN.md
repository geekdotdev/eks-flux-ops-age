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
  eks-storage.yaml.tmpl      encrypted default StorageClass for EKS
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

`scripts/up.sh kind|kind-spire|eks|eks-spire` can be rerun safely:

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

A cluster uses one or the other: SPIRE for names ending in `-spire`. Each
`clusters/` folder selects the platform folder and, through `${spiffe}`, the
overlay its tenants deploy.

- SPIFFE IDs are the same, so checks between workloads don't change. The two
  have different CAs, so workloads in one cluster don't trust the other's.
- Pods mount a socket instead of files. `go-spiffe` reads it when
  `SPIFFE_ENDPOINT_SOCKET` is set. Software that needs files would need a
  `spiffe-helper` sidecar.
- Certificates also carry the DNS names of any Service in front of the pod.
- There is no cert-manager. If one is added, leave its default approver on.
- The SPIRE server keeps its CA key on a volume, so EKS has the EBS CSI driver.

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

On EKS, the server also writes an S3 object at startup and reads it back, using
a role from Pod Identity that only its service account has. `up.sh` puts the
bucket's name in the ConfigMap `aws`; without one, the server skips S3.

It uses `go-spiffe/v2` and reloads the certificate files as they rotate. Its
`GitRepository` points at this repository for now; moving the app out later
means changing the URL and path.

## Build order

Steps 1–4 were done on 2026-12-24. On 2026-12-26 every check passed on both
Kind clusters, including certificate renewal without a restart. The EKS config
and scripts for step 5 are written, and tested only with stand-ins for `aws`
and `eksctl`. README.md covers starting and stopping each cluster.

1. **Safety first:** `.gitignore`, keys, `.sops.yaml`, plaintext check and hook.
2. **Example app:** code, tests, image, encrypted Secret.
3. **Platform manifests:** Flux, cert-manager, SPIFFE, tenant.
4. **Prove it on Kind.** Flux reads from GitHub, so this needs a push.
5. **Prove it on EKS,** then tear it down.
6. **README:** setup and teardown are done; onboarding and key rotation remain.
7. **AWS workload identity,** once step 5 works. See the next section.

## Later: AWS workload identity

[IAM agent and workload identity](https://docs.aws.amazon.com/IAM/latest/UserGuide/agent-workload-identity.html)
adds a SPIFFE identity, issued by AWS, to a Pod Identity role session. It builds
on Pod Identity: the role still decides what a pod may do. It was in preview when
its documentation was read on 2026-12-26, so recheck that before starting.

**Part A: identities for AWS calls. Needs no CA.**

1. Create an identity provider, a template and its attestation policy. The
   policy admits only this cluster, namespace and service account.
2. Attach them to the `server`'s existing Pod Identity association
   (`--workload-identity-config`), and restart the pod.
3. Give the S3 bucket a policy that names the server's SPIFFE ID
   (`aws:OriginIdentity/Subject`, together with `aws:OriginIdentity/Issuer`).

Done when the server can still use S3, a pod with the same role but another
SPIFFE ID can't, CloudTrail shows the ID, and `down.sh` removes all of it.

**Part B: AWS in place of cert-manager or SPIRE. Optional.**

1. Add a cluster type `eks-iam`, with `clusters/demo-iam/` and no cert-manager
   or SPIRE. EKS only: the documentation doesn't cover clusters outside AWS.
2. Add an overlay `iam` that uses the Pod Identity agent's Workload API socket.
   The app already supports one, through `SPIFFE_ENDPOINT_SOCKET`.
3. Set `PEER_SPIFFE_ID` in the overlay. AWS's default IDs include the region and
   cluster name, unlike those of the other two.
4. Give the client a role, which it needs to get an identity, but no S3 access.
   Check 8c, "client has no AWS role", then has to test for S3 access instead.
5. Attach an AWS Private CA, which X.509 certificates require. **It is billed
   separately; check the price first.**

Certificates last 12 hours on EKS during the preview, so check 5 can't see a
renewal within an hour.

**Find out first:**

- Whether `eksctl` supports it by then. 0.232.0 doesn't, so `up.sh` and
  `down.sh` would call the AWS CLI, which probably needs to be newer than 2.27.38.
- Whether the cluster gets `eks-pod-identity-agent` v1.5.0-eksbuild.3 or later,
  which this needs. `cluster/eks.yaml.tmpl` doesn't pin a version.
- Whether the agent's socket is mounted into pods automatically, or the overlay
  has to do it.

## Done when `scripts/check.sh` passes on Kind and EKS

1. Every Flux resource is Ready.
2. The server uses the decrypted value, and git holds only ciphertext.
3. Client and server complete mutual TLS with the expected SPIFFE IDs.
4. A pod under a different service account is refused.
5. A certificate rotates without a pod restart.
6. A tenant manifest aimed at another namespace is refused.
7. An app's key can't decrypt a file encrypted for another app.
8. On EKS, the server can use its S3 bucket, and the client has no AWS role.
9. After `down.sh`, no cluster, node, volume or bucket remains in AWS.

## EKS details

- Nodes have public IPs but accept no inbound internet traffic. The API
  endpoint is public and requires IAM authentication.
- Pods can't reach the node's IAM credentials (`disablePodIMDS`).
- VPC CNI network policy is on, so Flux's NetworkPolicies are enforced.
- There is no load balancer, ingress or autoscaling. Nothing in the example
  needs them, and leaving them out keeps teardown clean.
- The EBS CSI driver is always installed, though only SPIRE uses it. `down.sh`
  deletes the volumes before the cluster, then checks for any left behind.
- Rough cost is $0.20 an hour. The control plane is $0.10 (AWS pricing page,
  2026-12-26); nodes, disks and public IPs are estimated from memory.

## Needed from you

- **Account and region:** set `AWS_PROFILE` and `AWS_REGION` for `up.sh eks`.
- **Container package:** 0.2.0 was published on 2026-12-26, but couldn't be
  pulled without a login. Make the package public in GitHub's settings.
- **Approval** before creating the EKS cluster.

## Not yet verified

- Anything against real AWS. `cluster/eks.yaml.tmpl` passes `eksctl`'s schema,
  and AWS lists 1.36 as supported, but `eksctl` needs a sign-in to check more.
- Flux's NetworkPolicies. Kind on podman cuts off all traffic for pods they
  select, so `up.sh` turns them off there. EKS will be their first test.

The cert-manager, csi-driver-spiffe, flux-operator, SPIRE server and SPIRE agent
images have arm64 builds. The other Flux and SPIRE images ran on arm64 Kind.
