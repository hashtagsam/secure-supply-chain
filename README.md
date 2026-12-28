# Secure Software Supply Chain Pipeline

[![pipeline](https://github.com/hashtagsam/secure-supply-chain/actions/workflows/pipeline.yml/badge.svg)](https://github.com/hashtagsam/secure-supply-chain/actions/workflows/pipeline.yml)

A GitHub Actions pipeline that **builds, scans, signs and attests** a container image, and a Kubernetes admission policy that **only runs images signed by that pipeline on `main`**.

It answers a question auditors (SOC 2, ISO 27001) ask and most teams can't: *can you prove that what runs in production was built from reviewed code, by your own pipeline, and hasn't been changed since?*

---

## Contents

- [What it does](#what-it-does)
- [Architecture](#architecture)
- [Security controls](#security-controls)
- [Repository layout](#repository-layout)
- [Prerequisites](#prerequisites)
- [Setup](#setup)
- [Verify an image yourself](#verify-an-image-yourself)
- [Run the cluster gate locally](#run-the-cluster-gate-locally)
- [Troubleshooting](#troubleshooting)
- [Known limitations](#known-limitations)
- [Teardown](#teardown)
- [Technologies](#technologies)

---

## What it does

| # | Requirement | How it's met | How it's proven |
|---|---|---|---|
| R1 | Code is linted, tested and statically analysed before it's built | ruff, pytest, Semgrep | A PR with a failing test or a SAST finding can't merge |
| R2 | No image with a known critical CVE is published | Trivy gate (`--severity CRITICAL --ignore-unfixed`) | Adding `pyyaml==5.3` (CVE-2020-14343) fails the pipeline |
| R3 | Every published image has an SBOM | Syft (CycloneDX) + `cosign attest` | `cosign verify-attestation` returns the SBOM |
| R4 | Every published image is signed by the pipeline, not a person | Cosign keyless signing (Sigstore) | `cosign verify` shows the workflow identity |
| R5 | Build provenance records the commit and workflow | GitHub artifact attestations (SLSA provenance) | `gh attestation verify` passes |
| R6 | The cluster only admits images signed by this pipeline on `main` | Kyverno `ImageValidatingPolicy`, fail-closed | An unsigned image is rejected at admission |
| R7 | No long-lived cloud credentials | GitHub OIDC → IAM role, push-only, `main` only | No AWS secrets exist in the repo or in GitHub |
| R8 | The pipeline itself is hardened | SHA-pinned actions, `permissions: {}`, verified tools, rulesets | See [Security controls](#security-controls) |

---

## Architecture

```mermaid
flowchart LR
    PR[Pull request] --> CHK[Lint, test, SAST<br/>ruff · pytest · Semgrep]
    CHK --> BLD[Build + Trivy gate<br/>fail on critical CVE]
    BLD -->|main only| PUB[Push by digest<br/>OIDC → push-only role]
    PUB --> EVD[Sign + attest<br/>Cosign · Syft SBOM · SLSA provenance]
    EVD --> ECR[(Amazon ECR<br/>image + signature + attestations)]
    EVD -. certificate + log entry .-> SIG[Sigstore<br/>Fulcio · Rekor]
    DEP[Deploy<br/>kubectl / Helm / Argo CD] --> KYV{Kyverno admission<br/>signed by pipeline.yml@main?<br/>SBOM attested?}
    ECR -. fetch signature + SBOM .-> KYV
    KYV -. verify .-> SIG
    KYV -->|yes| OK[Pod admitted]
    KYV -->|no| NO[Pod denied]
```

**Pull requests** run checks, build and scan, but never publish. **Merges to `main`** also push the image by digest, generate an SBOM, sign the image, attest the SBOM and generate SLSA provenance. **Kyverno** checks the signature and SBOM attestation whenever a pod is created.

### How keyless signing works

1. The workflow requests a GitHub OIDC token identifying it as `pipeline.yml` in this repo on `refs/heads/main`.
2. Cosign exchanges the token with **Fulcio** for a short-lived (≈10 minute) certificate containing that identity.
3. Cosign signs the image **digest** with a throwaway key and records the signature in **Rekor**, Sigstore's public transparency log.
4. The key is discarded. There is no private key to store, rotate or leak.

Verification checks the certificate came from Fulcio, the identity matches exactly, and Rekor proves the signature was made while the certificate was valid.

### The four pieces of evidence

| Evidence | Answers | Tool |
|---|---|---|
| Digest (`sha256:…`) | *Which exact bytes?* | Registry |
| SBOM | *What's inside?* | Syft (CycloneDX) |
| Signature | *Who published it, unchanged since?* | `cosign sign` |
| Provenance | *Which commit, workflow and run built it?* | `actions/attest-build-provenance` |

Everything refers to the image by **digest**, never by tag. Tags (`sha-<commit>`) are for humans; ECR tags are also immutable.

---

## Security controls

| Layer | Controls |
|---|---|
| **Source** | Ruleset on `main` (PR required, required checks, no force push), CODEOWNERS for `.github/`, `terraform/`, `k8s/`, secret scanning with push protection, gitleaks pre-commit hook |
| **Dependencies** | Exact version pins, base image pinned by digest, Dependabot (actions, pip, docker, terraform) gated by the full pipeline |
| **Pipeline** | `permissions: {}` by default with per-job grants, all actions pinned to commit SHAs, Trivy/Syft downloaded at pinned versions and checksum-verified, `persist-credentials: false`, no stored credentials |
| **Cloud access** | GitHub OIDC; trust policy pinned to this repo's **immutable owner/repo IDs** and `refs/heads/main` only; role can push to one ECR repository and nothing else; 1-hour sessions |
| **Artifact** | Critical-CVE gate, SBOM, keyless signature, SBOM attestation, SLSA provenance, immutable tags, push by digest, KMS encryption, scan on push |
| **Runtime** | Kyverno `ImageValidatingPolicy`: exact signer identity + issuer, required CycloneDX SBOM attestation, `failurePolicy: Fail`, rolled out Audit → Deny |

### Why the tools are pinned and verified

In March 2026 attackers used stolen credentials to publish a malicious Trivy release and force-push almost every tag of the official `trivy-action` to credential-stealing code ([GHSA-69fq-xp46-6x23](https://github.com/aquasecurity/trivy/security/advisories/GHSA-69fq-xp46-6x23)). Pipelines referencing tags or `latest` ran the malware. This project therefore:

- pins every action to a commit SHA resolved from the project's own release tag,
- downloads scanner binaries directly at a pinned version and checks a pinned SHA-256,
- verifies tool signatures with cosign before trusting a new version.

---

## Repository layout

```
secure-supply-chain/
├── app/
│   ├── __init__.py
│   └── main.py                      # minimal Flask service (/healthz, /)
├── tests/
│   └── test_app.py
├── Dockerfile                       # base pinned by digest, non-root UID 10001
├── .dockerignore
├── requirements.txt                 # exact pins
├── requirements-dev.txt             # pytest, ruff
├── pyproject.toml                   # pytest config (pythonpath)
├── terraform/                       # ECR repo + GitHub OIDC provider + push role (lz-sandbox)
│   ├── main.tf
│   ├── variables.tf
│   ├── ecr.tf
│   ├── oidc.tf
│   ├── outputs.tf
│   └── .terraform.lock.hcl
├── k8s/
│   └── require-pipeline-signature.yaml   # Kyverno ImageValidatingPolicy
├── .github/
│   ├── workflows/pipeline.yml
│   ├── dependabot.yml
│   └── CODEOWNERS
└── docs/
    ├── threat-model.md
    ├── compliance.md
    └── PROJECT-WRITEUP.md
```

Not committed (git-ignored): `terraform/backend.hcl`, `terraform/terraform.tfvars`, Terraform state, generated SBOMs and SARIF files.

---

## Prerequisites

- An AWS account for workloads. This project deploys into the **sandbox account** of my [multi-account landing zone](https://github.com/hashtagsam/aws-landing-zone) and stores Terraform state in its central state bucket. Any AWS account works with small changes to `terraform/main.tf`.
- Tools: `git`, `gh`, `docker`, `terraform` ≥ 1.10, `aws` CLI, `python3` ≥ 3.12, `jq`.
- For the cluster demo: `kind`, `kubectl`, `helm`.
- Security tools (installed pinned and verified, see below): `cosign`, `trivy`, `syft`, `gitleaks`; Semgrep runs from its container image.

### Installing a tool the verified way

Every binary is installed the same way: pin a release, download it with `curl -f`, check the published checksum.

```bash
TAG=$(gh release view -R anchore/syft --json tagName -q .tagName)
VER=${TAG#v}
curl -fsSLO "https://github.com/anchore/syft/releases/download/${TAG}/syft_${VER}_linux_amd64.tar.gz"
curl -fsSLO "https://github.com/anchore/syft/releases/download/${TAG}/syft_${VER}_checksums.txt"
sha256sum --ignore-missing -c "syft_${VER}_checksums.txt"
tar xzf "syft_${VER}_linux_amd64.tar.gz" syft && sudo install -m 0755 syft /usr/local/bin/syft
```

Trivy is additionally verified against its Sigstore bundle:

```bash
cosign verify-blob "trivy_${VER}_Linux-64bit.tar.gz" \
  --bundle "trivy_${VER}_Linux-64bit.tar.gz.sigstore.json" \
  --certificate-identity-regexp 'https://github\.com/aquasecurity/' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```

---

## Setup

### 1. Run the app and tests locally

```bash
python3 -m venv .venv && source .venv/bin/activate
pip install -r requirements.txt -r requirements-dev.txt
ruff check . && pytest -q
docker build -t ssc:dev .
docker run --rm -p 8080:8080 ssc:dev        # curl localhost:8080/healthz → {"status":"ok"}
```

### 2. Run the security tools locally

```bash
trivy image --exit-code 1 --severity CRITICAL --ignore-unfixed ssc:dev
syft ssc:dev -o cyclonedx-json=sbom.cdx.json && trivy sbom sbom.cdx.json
docker run --rm -v "$PWD:/src:ro" semgrep/semgrep semgrep scan --config p/default --config p/python --error
```

### 3. Create the AWS resources

```bash
cd terraform

# backend.hcl: the state bucket lives in the management account
cat > backend.hcl <<EOF
bucket     = "<state bucket>"
region     = "<region>"
kms_key_id = "<state KMS key ARN>"
profile    = "default"
EOF

# terraform.tfvars: the immutable GitHub IDs go into the OIDC trust policy
gh api repos/hashtagsam/secure-supply-chain --jq '
"region          = \"<region>\"
github_owner    = \"\(.owner.login)\"
github_owner_id = \"\(.owner.id)\"
github_repo     = \"\(.name)\"
github_repo_id  = \"\(.id)\""' > terraform.tfvars

terraform init -backend-config=backend.hcl
terraform plan
terraform apply
```

### 4. Give the pipeline its configuration

Repository **variables** (not secrets — none of these are sensitive):

```bash
gh variable set AWS_REGION     --body "<region>"
gh variable set ECR_REPOSITORY --body "$(terraform output -raw repository_url)"
gh variable set AWS_ROLE_ARN   --body "$(terraform output -raw push_role_arn)"
```

### 5. Protect `main`

Settings → Rules → Rulesets: require a pull request, require the `checks`, `sast` and `build` status checks, block force pushes, require Code Owner review. Enable secret scanning and push protection under Code security.

### 6. Ship a change

```bash
git checkout -b feature/my-change
# edit, commit
git push -u origin feature/my-change
gh pr create --fill && gh pr checks --watch
gh pr merge --squash --delete-branch
gh run watch          # the main run publishes, signs and attests
```

The digest of the published image is written to the run summary.

---

## Verify an image yourself

```bash
IMAGE=$(terraform -chdir=terraform output -raw repository_url)
DIGEST="sha256:<from the run summary>"
IDENTITY="https://github.com/hashtagsam/secure-supply-chain/.github/workflows/pipeline.yml@refs/heads/main"
ISSUER="https://token.actions.githubusercontent.com"

aws ecr get-login-password --profile lz-sandbox | docker login --username AWS --password-stdin "${IMAGE%%/*}"
```

**Signature (R4)**

```bash
cosign verify "$IMAGE@$DIGEST" --certificate-identity="$IDENTITY" --certificate-oidc-issuer="$ISSUER" | jq .
```

**SBOM attestation (R3)**

```bash
cosign verify-attestation "$IMAGE@$DIGEST" --type cyclonedx \
  --certificate-identity="$IDENTITY" --certificate-oidc-issuer="$ISSUER" > att.json
```

**Provenance (R5)**

```bash
gh attestation verify "oci://$IMAGE@$DIGEST" -R hashtagsam/secure-supply-chain
```

**Negative test** — a different branch's identity must fail:

```bash
cosign verify "$IMAGE@$DIGEST" \
  --certificate-identity="${IDENTITY%main}dev" --certificate-oidc-issuer="$ISSUER"   # → no matching signatures
```

---

## Run the cluster gate locally

### 1. Cluster and Kyverno

```bash
kind create cluster --name ssc
helm repo add kyverno https://kyverno.github.io/kyverno/ && helm repo update
helm install kyverno kyverno/kyverno -n kyverno --create-namespace
kubectl api-resources | grep -i imagevalidating     # confirm the API version the policy uses
```

### 2. Registry credentials

Kyverno (to read signatures) and the kubelet (to pull images) each need a secret, **in their own namespace**:

```bash
REG="${IMAGE%%/*}"
TOKEN="$(aws ecr get-login-password --profile lz-sandbox)"
kubectl create namespace demo
kubectl label namespace demo supply-chain=enforce
for ns in kyverno demo; do
  kubectl -n "$ns" create secret docker-registry ecr-creds \
    --docker-server="$REG" --docker-username=AWS --docker-password="$TOKEN"
done
kubectl -n demo patch serviceaccount default -p '{"imagePullSecrets":[{"name":"ecr-creds"}]}'
```

ECR tokens expire after 12 hours; recreate both secrets the next day. On EKS, use IAM roles for the Kyverno service account and nodes instead.

### 3. Apply the policy (Audit first, then Deny)

Edit `k8s/require-pipeline-signature.yaml` with your registry in `matchImageReferences`, then:

```bash
kubectl apply -f k8s/require-pipeline-signature.yaml
kubectl -n demo run good --image="$IMAGE@$DIGEST"
kubectl -n demo get policyreport -o wide            # → pass
```

Change `validationActions` to `[Deny]` and apply again.

### 4. Results

| Test | Command | Result |
|---|---|---|
| Signed image by digest | `kubectl -n demo run good --image="$IMAGE@$DIGEST"` | Admitted |
| Image pushed by hand (unsigned) | `kubectl -n demo run evil --image="$IMAGE:manual-test"` | **Denied** at admission |
| Signed image by tag | `kubectl -n demo run bytag --image="$IMAGE:sha-<short>"` | Admitted, pinned to `@sha256:…` |
| Image from an older, unsigned run | `kubectl -n demo run old --image="$IMAGE@<old digest>"` | **Denied** |

---

## Troubleshooting

Real problems hit while building this, and their fixes:

| Symptom | Cause | Fix |
|---|---|---|
| `ModuleNotFoundError: No module named 'app'` in pytest | pytest adds `tests/` to the import path, not the repo root | `pythonpath = ["."]` in `pyproject.toml` |
| gunicorn logs `Permission denied: '/home/appuser'` | Newer gunicorn writes under `$HOME`; user created with `--no-create-home` | `useradd --uid 10001 --create-home appuser` |
| `Cannot connect to the Docker daemon` while the service is running | A snap-installed Docker alongside the apt one, and/or user not in the `docker` group | `sudo snap remove docker`, `hash -r`, `usermod -aG docker $USER` |
| Download "succeeds" but checksum fails / "Not Found" | `curl` without `-f` saved GitHub's 404 page as the file; placeholder version left in | Always `curl -f`; resolve versions with `gh release view` |
| `sha256sum: no properly formatted checksum lines found` | Checksum pinned with a `sha256:` prefix | Use the bare 64-character hex |
| Old base image passes the Trivy gate | End-of-life Debian: CVEs recorded as unfixed, skipped by `--ignore-unfixed` | Prove the gate with a fixable dependency CVE (`pyyaml==5.3`) |
| `Unable to validate requested cosign version: 'v3.x.y'` | Placeholder left in `cosign-installer`; image pushed but never signed | Pin a real release; `grep` for placeholders before pushing |
| `cosign tree` shows nothing but `cosign verify` works | Cosign v3 stores signatures as OCI referrers, which `tree` doesn't list | Trust `cosign verify` |
| Pods stuck in `ImagePullBackOff`, event `FailedToRetrieveImagePullSecret` | Pull secret created in a different namespace | Create `ecr-creds` in the pod's namespace |
| Unsigned image still admitted under `Deny` | Verification *errored*; policy was fail-open | `failurePolicy: Fail` |
| `Not authorized to perform sts:AssumeRoleWithWebIdentity` | OIDC `sub` mismatch (GitHub's immutable `owner@id/repo@id` format) | Compare the `sub` in CloudTrail with the trust policy |

---

## Known limitations

This is a lab. The gaps below are deliberate and documented in [`docs/threat-model.md`](docs/threat-model.md):

- **Opt-in namespaces.** The policy only covers namespaces labelled `supply-chain=enforce`. Production should enforce everywhere and exempt system namespaces explicitly.
- **Images from other registries are not blocked.** Production adds a registry allow-list policy and mirrors third-party images through a scan-and-sign pipeline.
- **SLSA Build Level 2.** GitHub artifact attestations give Level 2; moving the build into a reusable workflow would reach Level 3.
- **One job builds and publishes.** The `build` job holds `id-token: write` on PRs (unused, and refused by the trust policy). A stricter design publishes from a separate `main`-only job using the scanned image as an artifact.
- **Short-lived pull secrets on kind.** EKS would use IAM roles for Kyverno and nodes.
- **A merged malicious change is still signed.** Signatures prove *where* an image came from, not that the code is safe; the source controls (rulesets, review, CODEOWNERS) carry that weight.

---

## Teardown

```bash
kind delete cluster --name ssc
terraform -chdir=terraform destroy        # force_delete also removes the images
```

The repository, its README and the signatures recorded in Rekor remain as the portfolio artefact.

---

## Technologies

GitHub Actions (OIDC, artifact attestations, rulesets, Dependabot) · Docker · Python (Flask, gunicorn, pytest, ruff) · Semgrep · Trivy · Syft (CycloneDX) · Sigstore (Cosign, Fulcio, Rekor) · SLSA provenance · Amazon ECR · AWS IAM · Terraform · Kubernetes (kind) · Kyverno (`ImageValidatingPolicy`) · Helm · gitleaks

---

## Further reading

- [Kyverno ImageValidatingPolicy](https://kyverno.io/docs/policy-types/image-validating-policy/)
- [GitHub artifact attestations](https://docs.github.com/actions/security-guides/using-artifact-attestations-to-establish-provenance-for-builds)
- [Sigstore / Cosign](https://docs.sigstore.dev/cosign/system_config/installation/)
- [SLSA](https://slsa.dev/)
- [GitHub immutable OIDC subject claims](https://github.blog/changelog/2026-04-23-immutable-subject-claims-for-github-actions-oidc-tokens)
