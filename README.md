# eks-flux-ops-age

A demo cluster that deploys applications from git with Flux. Secrets are stored
in git, encrypted with SOPS and age. Workloads get SPIFFE certificates.
[PLAN.md](PLAN.md) explains the design.

## Clusters

| Name | Runs on | SPIFFE certificates from | Cost |
|---|---|---|---|
| `kind` | your Mac | cert-manager | free |
| `kind-spire` | your Mac | SPIRE | free |
| `eks` | AWS | cert-manager | roughly $0.20 an hour |
| `eks-spire` | AWS | SPIRE | roughly $0.20 an hour |

They are independent and can run at the same time. Each has its own kubeconfig,
`.kube/<name>`; `~/.kube/config` is never touched.

**Flux deploys what is on `main` on GitHub, not what is on your disk.** Commit
and push manifest changes before expecting to see them.

## Before the first start

- Install `git`, `jq`, `kubectl`, `helm`, `sops` and `age`. Kind clusters also
  need `kind` and `podman`; EKS needs `aws` and `eksctl`.
- Put the private keys in `keys/`. They are not in git, so on a new machine
  restore them from your backup. `up.sh` stops if an app's key is missing.

## Kind

The same commands work for `kind-spire`.

| To | Run |
|---|---|
| Start podman, after a reboot | `podman machine start` |
| Create the cluster (a few minutes) | `scripts/up.sh kind` |
| Check that it works | `scripts/check.sh kind` |
| Use `kubectl` | `export KUBECONFIG=$PWD/.kube/kind` |
| Stop it, keeping everything | `podman stop eks-flux-demo-control-plane` |
| Start it again | `podman start eks-flux-demo-control-plane` |
| Delete it | `scripts/down.sh kind` |

For `kind-spire` the container is `eks-flux-demo-spire-control-plane`. After
starting it again, allow a minute or two before running `check.sh`.

`up.sh` can be run again at any time, for example if it timed out. Check 5,
certificate renewal, says `WAIT` until the cluster is about an hour old.

## EKS

**Not yet run against AWS.** The scripts were tested with stand-ins for `aws`
and `eksctl`.

### Once: publish the example image

EKS nodes pull the image from GHCR. This tag makes CI build it from the tagged
commit:

```bash
git tag hello-spiffe/v0.2.0 && git push origin hello-spiffe/v0.2.0
```

If the new package is private, make it public in its settings on GitHub.
`up.sh` checks this before it creates anything.

### Start

Choose the account and region. `up.sh` never picks one for you.

```bash
export AWS_PROFILE=<profile> AWS_REGION=<region>
```

```bash
aws sso login
```

See what would be created, and in which account. This creates nothing:

```bash
scripts/up.sh eks
```

Create it. This usually takes 15 to 20 minutes, plus a few for Flux:

```bash
scripts/up.sh eks --yes
```

```bash
scripts/check.sh eks
```

### Shut down

EKS has no stop button: the control plane is billed until the cluster is
deleted. Everything needed to recreate it is in git and `keys/`.

With the same `AWS_PROFILE` and `AWS_REGION`:

```bash
scripts/down.sh eks
```

It stops Flux, deletes the volumes, the cluster, and **the S3 bucket with
everything in it**, then looks for anything left. **Only the line starting `gone:` means that billing has
stopped.** If it reports an error, run it again.

If `up.sh` fails partway through creating a cluster, run `down.sh` before
trying again.

For SPIRE, use `eks-spire` in each command.

### AWS access for applications

`hello-spiffe`'s server has its own IAM role, through EKS Pod Identity, and one
S3 bucket. Its client uses a different service account and has no AWS access.
On Kind there is no bucket, and the server skips S3.

To give another application access:

1. Add an entry to `iam.podIdentityAssociations` in `cluster/eks.yaml.tmpl`,
   naming its namespace, its service account and only the actions it needs.
2. Recreate the cluster, or use `eksctl create podidentityassociation` on a
   running one and restart the pods. `up.sh` doesn't update existing clusters.

`eks.yaml.tmpl` isn't an `eksctl` feature. `up.sh` replaces its `@...@` values
with `sed`, and gives `eksctl` the finished file.

## Everyday tasks

- **Edit a secret:** `SOPS_AGE_KEY_FILE=keys/personal.agekey sops edit <file>`
- **Add an application:** see "Tenants" in [PLAN.md](PLAN.md).
- **Install the commit hook** that refuses plaintext secrets:
  `scripts/install-hooks.sh`
