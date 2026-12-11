# NexusDrive on AWS EKS — everything, step by step

> **Before you begin:** Your AWS account currently has no EKS cluster. This guide creates a new EKS cluster and supporting AWS infrastructure in your account, which will incur ongoing charges. The app will use plain HTTP and five AWS-generated load balancer hostnames; no purchased domain or ACM certificate is needed. HTTP sends credentials and app data without transport encryption, so use only for a temporary demo with non-sensitive data.

The deployment package is in the local `nexusdrive-aws/` folder. It supplies the Terraform, eksctl and Kubernetes files used below. The application source is checked out from the `feature/nassar` GitHub branch; use the local `k8s/` files here, not the GitHub `k8s/` directory.

```
<local package>/
├── config/keycloak/nexusdrive-realm.json   (HTTP realm for this deployment)
├── eksctl/cluster.yaml        STEP 4  creates VPC + EKS + private nodes (eksctl, NOT terraform)
├── terraform/                 STEP 5  creates EFS + RDS + private SSM endpoints
├── k8s/                       STEP 7  your manifests; overlays/eks/ is the AWS version
│   ├── up-eks.sh / down-eks.sh
│   └── EKS.md                 design notes + known limits
└── START-HERE.md              this file
```
**Run every command from `nexusdrive-aws/`.** In WSL, the package is `/mnt/d/depi-2/nexusdrive-aws`. Make the scripts executable once:
`chmod +x k8s/*.sh k8s/overlays/*/secrets/*.sh`

## What you are building

```
Internet → 5 Classic Load Balancers (public HTTP)
              web, Keycloak, uploads, draw.io, LiveKit each get an AWS hostname
           → worker nodes (PRIVATE subnets, 2 AZs, min 2 / max 6 nodes)
                 pods: web, user-service, file-service, chat-service, keycloak, livekit, drawio, redis, s3
                 s3 pod (SeaweedFS) keeps its data on  → EFS  (one filesystem, mount target in each AZ)
                 services/keycloak keep their data in  → RDS PostgreSQL Multi-AZ (primary + standby)
```

**Why this order:** Terraform has to put EFS/RDS inside the VPC that eksctl creates, so
eksctl → terraform → autoscaler → app.

**Time:** eksctl 15–25 min, terraform 10–20 min, app 5–10 min.
**Cost (rough, running 24/7):** EKS control plane ≈ $73/mo + 2 NAT gateways + 2 nodes + RDS Multi-AZ + 5 Classic LBs.
Delete everything when you finish testing (STEP 11).

---

## STEP 1 — Install the tools

You need: `aws` (AWS CLI v2), `eksctl`, `kubectl`, `terraform`, `helm`, `python3`.

**macOS**
```bash
brew install awscli eksctl kubectl helm python3
brew tap hashicorp/tap && brew install hashicorp/tap/terraform
```
**Linux**
```bash
curl "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o awscliv2.zip && unzip awscliv2.zip && sudo ./aws/install
curl -sL "https://github.com/eksctl-io/eksctl/releases/latest/download/eksctl_Linux_amd64.tar.gz" | tar xz -C /tmp && sudo mv /tmp/eksctl /usr/local/bin
curl -LO "https://dl.k8s.io/release/$(curl -L -s https://dl.k8s.io/release/stable.txt)/bin/linux/amd64/kubectl" && sudo install -m 0755 kubectl /usr/local/bin/kubectl
curl https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash
# terraform: https://developer.hashicorp.com/terraform/install   (python3 is normally preinstalled)
```
**Windows:** use WSL2 (Ubuntu) and follow the Linux commands; the scripts are bash.

**Log in to AWS and check**
```bash
aws configure                      # access key, secret, default region (e.g. us-east-1)
aws sts get-caller-identity        # must print your account id
eksctl version; kubectl version --client; terraform version; helm version; python3 --version
```
Your AWS identity needs rights on EC2, VPC, EKS, IAM, CloudFormation, EFS, RDS, Secrets Manager and Classic Load Balancers.
For learning, `AdministratorAccess` is simplest. Use the **same AWS profile/region** in every step.

## STEP 2 — Choose the values (they must match everywhere)

| Value | Where you set it | Default shipped |
|---|---|---|
| Region | `eksctl/cluster.yaml` (`region`), `terraform/terraform.tfvars` (`region`), `k8s/overlays/eks/eks.env` (`AWS_REGION`) | `us-east-1` |
| 2 Availability Zones | `eksctl/cluster.yaml` (`availabilityZones`) | `us-east-1a`, `us-east-1b` |
| Cluster name | `eksctl/cluster.yaml` (`metadata.name`), `terraform/terraform.tfvars` (`cluster_name`) | `nexusdrive-cluster` |
| Public URLs | AWS Classic Load Balancer hostnames | created during deployment |

Changing region? Edit the three files above, and list AZs with:
`aws ec2 describe-availability-zones --region <region> --query 'AvailabilityZones[].ZoneName'`.
Kubernetes version: `cluster.yaml` says `1.33`; use a version EKS currently supports
(AWS docs → "Amazon EKS Kubernetes versions").

## STEP 3 — AWS default hostnames over HTTP

No domain or ACM certificate is required. Kubernetes creates five public HTTP load balancers and AWS assigns each an `elb.amazonaws.com` hostname. On this HTTP-only demo, the web startup patch disables PKCE and substitutes a `Math.random()` UUID fallback because browsers do not expose the required Web Crypto APIs on the public HTTP origin. This materially weakens sign-in protection, and HTTP sends passwords, tokens and files without transport encryption. Use only for a temporary demo with non-sensitive data. Brave may show an HTTP security warning for Keycloak; each user must choose whether to continue.

## STEP 4 — Create the EKS cluster (eksctl)

```bash
eksctl create cluster -f eksctl/cluster.yaml --dry-run     # prints the final config, creates nothing
eksctl create cluster -f eksctl/cluster.yaml               # 15–25 min
```
What it builds: a new VPC (2 public + 2 private subnets, a NAT gateway per AZ), the EKS control plane,
a managed node group (**min 2 / max 6**, private subnets only, no public IPs), the OIDC provider, and the
add-ons (VPC CNI, CoreDNS, kube-proxy, metrics-server, **EFS CSI driver** with its IAM role).

Verify:
```bash
aws eks update-kubeconfig --name nexusdrive-cluster --region us-east-1   # only if kubectl isn't configured
kubectl get nodes -L topology.kubernetes.io/zone       # 2 Ready nodes, one per AZ
kubectl get pods -n kube-system | grep efs             # efs-csi-controller + efs-csi-node Running
```

## STEP 5 — Create EFS + RDS + private SSM endpoints (terraform)

```bash
cd terraform
terraform init
terraform plan                 # read it: EFS, RDS, SSM endpoints and their security groups
terraform apply                # type yes; 10–20 min (RDS Multi-AZ is slow)
terraform output               # EFS/RDS outputs plus SSM endpoint IDs and endpoint SG ID
cd ..
```
What it does: finds the VPC and the **private subnets** that eksctl made (by tag), then creates an encrypted
EFS with a mount target in each AZ and an access point (files owned by uid 1000), a private, encrypted
RDS PostgreSQL **Multi-AZ** with user/db `nexusdrive` and a password generated by AWS (kept in Secrets Manager,
never in code), and private Systems Manager interface endpoints (`ssm` and `ssmmessages`) in the worker subnets.
The endpoint security group accepts HTTPS (TCP 443) only from the EKS cluster/node security group. Existing
worker egress and NAT remain in place for image pulls and other existing workloads. EKS optimized worker AMIs
include the SSM Agent; the eksctl node role receives `AmazonSSMManagedInstanceCore`. No public node IP, SSH rule,
or inbound worker-node port is added.

### Connect to a private worker with SSM Session Manager

The worker role policy lets the instance register with Systems Manager. Your own AWS identity also needs
permission to list managed instances and start Session Manager sessions (for example, the appropriate SSM
session permissions). After STEP 5 has completed, list registered instances and copy a worker's `InstanceId`:

```bash
aws ssm describe-instance-information --region us-east-1 --output table
aws ssm start-session --target i-0123456789abcdef0 --region us-east-1
```

The `ssm` and `ssmmessages` PrivateLink endpoints carry the control and session traffic privately; the SSM Agent
initiates outbound HTTPS connections, so workers need no inbound rules. This configuration targets the current
EKS optimized AMI/SSM Agent. If you deliberately use an SSM Agent older than 3.3.40, check regional support and
add the `ec2messages` interface endpoint as well. The NAT gateways remain for workloads such as Docker Hub pulls.

## STEP 6 — Autoscaling 2 → 6 nodes

`minSize/maxSize` are only limits; the Cluster Autoscaler is what adds nodes when pods can't be placed.
(The node role already has the permission: `autoScaler: true` in `cluster.yaml`.)

```bash
helm repo add autoscaler https://kubernetes.github.io/autoscaler && helm repo update
helm install cluster-autoscaler autoscaler/cluster-autoscaler -n kube-system \
  --set autoDiscovery.clusterName=nexusdrive-cluster \
  --set awsRegion=us-east-1 \
  --set image.tag=v1.33.0          # use the latest patch of YOUR cluster's minor version (autoscaler releases page)
kubectl -n kube-system get pods | grep autoscaler
```

## STEP 7 — Deploy NexusDrive

**7a. Settings file**
```bash
cp k8s/overlays/eks/eks.env.example k8s/overlays/eks/eks.env
```
Edit `eks.env`: `AWS_REGION`. Leave the EFS/RDS lines empty: the script reads them from
`terraform output`.

**7b. Secrets file**
```bash
cp k8s/overlays/eks/secrets/secrets.env.example k8s/overlays/eks/secrets/secrets.env
openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | head -c 24; echo     # run twice, use one for each value below
```
Edit `secrets.env`: `KEYCLOAK_ADMIN_PASSWORD` (strong; the admin console is internet-reachable) and
`USER_SERVICE_CLIENT_SECRET` (letters/digits only). Never commit this file (`.gitignore` covers it).
The database password is **not** here; the script fetches it from Secrets Manager. The local package includes its HTTP Keycloak realm at `config/keycloak/nexusdrive-realm.json`.

**7c. Preview (optional, changes nothing)**
```bash
kubectl kustomize k8s/overlays/eks | less       # no Postgres, s3 uses efs-sc, 5 *-public Services
```

**7d. Deploy**
```bash
./k8s/up-eks.sh
```
It runs, in order: namespace → five HTTP load balancers → waits for their AWS hostnames → secrets (RDS password URL-encoded into `DATABASE_URL`) → HTTP Keycloak realm ConfigMap → RDS job to create the `keycloak` database → local EKS overlay (storage, apps and data services) → bucket job → waits for Deployments → prints all five AWS hostnames.

Check:
```bash
kubectl -n nexusdrive get pods,pvc,svc
kubectl get pv efs-pv-s3                        # STATUS Bound, claim nexusdrive/data-s3-0
```

## STEP 8 — Open the app

The script prints five AWS load balancer hostnames. Open the web hostname at `http://<web-ELB-hostname>/`. Find them again with `kubectl -n nexusdrive get svc web-public keycloak-public s3-public drawio-public livekit-public`.

## STEP 9 — Use it

1. Open the printed Keycloak hostname → Administration Console → login `admin` + your `KEYCLOAK_ADMIN_PASSWORD`.
2. Create users in the `nexusdrive` realm (no test users are created on AWS).
3. Open the printed web hostname, log in, upload a file. The browser may still block OIDC on plain HTTP; verify login before using the deployment.
4. Prove EFS and RDS are really used:
```bash
kubectl -n nexusdrive exec s3-0 -- ls /data                       # files land on EFS
kubectl -n nexusdrive logs deploy/user-service | tail             # no DB errors
```
5. Test high availability: `kubectl delete pod -n nexusdrive s3-0` → pod returns on any node, data still there.

## STEP 10 — Day 2

```bash
./k8s/up-eks.sh --restart          # pull freshly pushed :latest images and restart the 4 app Deployments
kubectl -n nexusdrive logs deploy/<name> -f
kubectl -n nexusdrive describe pod <pod>
kubectl top nodes                  # metrics-server is installed
```

## STEP 11 — Delete everything (ORDER MATTERS)

```bash
./k8s/down-eks.sh --volumes        # removes the 5 load balancers first (they block VPC deletion)
helm uninstall cluster-autoscaler -n kube-system
cd terraform && terraform destroy && cd ..       # set deletion_protection=false first if you enabled it
eksctl delete cluster -f eksctl/cluster.yaml
```
No DNS records or ACM certificates are created by this guide.

## Troubleshooting (quick)

| Symptom | What to check |
|---|---|
| `eksctl` fails creating the cluster | quotas (VPCs, Elastic IPs, NAT gateways), unsupported Kubernetes version, wrong AZ names |
| `terraform plan`: no subnets found | cluster name/region mismatch between `terraform.tfvars` and `cluster.yaml` |
| `up-eks.sh`: "terraform output empty" | run STEP 5 first, or fill `EFS_ID`, `EFS_AP_ID`, `RDS_ENDPOINT`, `RDS_SECRET_ARN` in `eks.env` |
| `s3-0` stuck `ContainerCreating` | `kubectl describe pod s3-0 -n nexusdrive`; mount targets must be `available` in both AZs |
| Keycloak CrashLoop | `kubectl logs deploy/keycloak -n nexusdrive`: RDS reachable? `keycloak` DB created? |
| `EXTERNAL-IP <pending>` | wait 2–3 min; public subnets need tag `kubernetes.io/role/elb=1` (eksctl adds it) |
| Login fails or browser blocks auth | Clear the browser cache and reload. Confirm the web ConfigMap points to the actual Keycloak ELB hostname. The HTTP demo patch disables PKCE and uses a non-cryptographic UUID fallback; a browser may also show an HTTP security warning. |
| `ImagePullBackOff` | Docker Hub anonymous rate limit through the NAT IPs: use an imagePullSecret or ECR |
| Login bounces to localhost | the realm keeps the URLs of its first import; recreate the realm or fix redirect URIs in Keycloak |

## Known limits (details in `k8s/EKS.md`)

1. **The S3 stand-in (SeaweedFS) has no authentication and is reachable from the internet** (browsers upload with presigned URLs). OK for a test; before real data, switch to real S3 + IRSA or enable auth.
2. **LiveKit audio/video will not work**: a Classic LB cannot carry UDP and the base runs `--dev`. Chat and files are unaffected.
3. Keycloak admin is internet-reachable over plain HTTP; use a strong password and do not enter it over untrusted networks.
4. RDS connections use `sslmode=no-verify`: if user-service shows a TLS error in its logs, send me the log line.
5. I validated the Terraform syntax, the eksctl config against eksctl's own schema, and the Kustomize render, but I have not run this against a live AWS account, so expect to iterate on the first run.
