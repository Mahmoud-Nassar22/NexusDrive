# NexusDrive on OUR EKS (EFS + RDS + Classic Load Balancers)

Nothing in `base/` or `overlays/local/` was changed. Everything for EKS lives in `overlays/eks/`
plus two scripts: `up-eks.sh` and `down-eks.sh`.

## What runs where

| Part | Local (Docker Desktop) | OUR EKS |
|---|---|---|
| Database | Postgres pod | **RDS PostgreSQL Multi-AZ** (databases `nexusdrive` + `keycloak`) |
| File storage | SeaweedFS (S3 API) on a local volume | SeaweedFS (S3 API) with its data on **EFS** (multi-AZ, ReadWriteMany) |
| Public access | `*-public` LoadBalancer on localhost | `*-public` Services = **Classic Load Balancers** with plain HTTP and AWS-generated hostnames |
| Redis | in-cluster | in-cluster (unchanged) |
| Users | seed Job (test passwords) | none: you create them in Keycloak |

## Before you start

1. Cluster from `eksctl` and EFS + RDS from Terraform (the `eks-project` we built earlier).
   Use these Terraform values so the names match what the services expect
   (`DATABASE_URL` user/db and `KC_DB_USERNAME` are `nexusdrive` in the base files):
   ```hcl
   project     = "nexusdrive"
   db_name     = "nexusdrive"
   db_username = "nexusdrive"
   ```
   The `keycloak` database is created automatically by `up-eks.sh`.
2. No domain or ACM certificate is used. The five services each get an AWS-generated ELB hostname and serve HTTP.
   Browser Web Crypto is unavailable on a public HTTP origin. The EKS overlay patches the web image at container
   startup to disable PKCE and supplies a `Math.random()` UUID fallback so sign-in can be attempted over HTTP. This
   materially weakens login protection. Plain HTTP is unencrypted; use only non-sensitive demo data. Brave may require
   each user to choose whether to continue past its HTTP warning.
3. Tools: `kubectl`, `aws`, `python3`, and `terraform` (only to auto-read outputs).
4. `kubectl` pointed at the EKS cluster: `aws eks update-kubeconfig --name <cluster> --region <region>`
5. The repo root must contain `config/keycloak/nexusdrive-realm.json` (same file `up.sh` uses).

## Deploy

```bash
cp k8s/overlays/eks/eks.env.example            k8s/overlays/eks/eks.env             # region
cp k8s/overlays/eks/secrets/secrets.env.example k8s/overlays/eks/secrets/secrets.env # admin password, client secret
./k8s/up-eks.sh
```
EFS id / access point / RDS endpoint are read from `terraform output` (set `TF_DIR` in `eks.env` if your
terraform folder is elsewhere), or paste them into `eks.env`.

What `up-eks.sh` does, in order:
1. namespace, then secrets (`create-secrets.sh`: RDS password pulled from Secrets Manager and URL-encoded
   into `DATABASE_URL`), then the `keycloak-realm` ConfigMap
2. Job `init-rds-databases`: creates the `keycloak` database on RDS
3. applies `overlays/eks` (placeholders filled on the fly, your files keep them)
4. waits for SeaweedFS (EFS volume) and Redis, runs the existing `seed-bucket` Job, waits for all Deployments
5. prints the five Classic LB hostnames: web, Keycloak, S3, draw.io and LiveKit.

Check:
```bash
kubectl -n nexusdrive get pods,pvc,svc
kubectl get pv efs-pv-s3                 # Bound to nexusdrive/data-s3-0
kubectl -n nexusdrive logs deploy/user-service | tail
```
Re-deploy fresh images: `./k8s/up-eks.sh --restart`.

## How the storage works

`base/data/s3.yml` has a `volumeClaimTemplate` (claim name `data-s3-0`). Two EKS-only pieces change it
without touching the base: `patches/s3-efs.yml` (class `efs-sc`, `ReadWriteMany`) and
`storage/pv-s3-efs.yml` (a PV pointing at `fs-xxx::fsap-xxx` that is pre-bound to that exact claim).
The access point makes files owned by uid/gid 1000, so permissions never block the pod.

## Known limits (read before real use)

1. **S3 has no authentication.** SeaweedFS runs like local (open S3 API) and `s3-public` exposes it to the
   internet, because browsers upload with presigned URLs. Anyone who finds the URL could list or delete files.
   Fine for a test environment. Before real data, choose one: (a) real S3 + IRSA (what the original
   `overlays/eks` skeleton planned: `serviceaccount-file-service.yml` and `patches/file-service-irsa.yml`
   are still in the folder), or (b) configure SeaweedFS identities. Say which and we adapt it.
2. **LiveKit calls will not carry media.** The current HTTP Classic LB service only exposes signaling and cannot forward UDP (7882); the base also runs
   `--dev --node-ip 127.0.0.1`. Audio/video needs an NLB,
   a public node IP and real keys. This was already the "hardest part" in HANDOFF.md.
3. **Keycloak admin is reachable** at the public Keycloak ELB hostname over HTTP. Use a strong `KEYCLOAK_ADMIN_PASSWORD` and never enter it on an untrusted network.
4. **RDS SSL**: URLs use `sslmode=no-verify` (encrypted, CA not verified). HANDOFF.md asked to test this early:
   if user-service logs a TLS error, tell me which driver it uses and I adjust.
5. SeaweedFS, Keycloak and LiveKit are single replicas. Nodes pull images from Docker Hub through the NAT
   gateway IPs, which can hit anonymous rate limits: use an imagePullSecret or ECR if pods show `ImagePullBackOff`.
6. 5 Classic LBs cost money (one per hostname). The app Deployments keep their `:latest` tags until you
   enable the `images:` block in `overlays/eks/kustomization.yaml`.

## Troubleshooting

| Symptom | Check |
|---|---|
| `s3-0` Pending / ContainerCreating | `kubectl describe pod s3-0 -n nexusdrive`; `kubectl get pv,pvc`; EFS mount targets `available` in both AZs |
| `init-rds-databases` fails | `kubectl logs job/init-rds-databases -n nexusdrive`; RDS SG must allow the cluster SG on 5432 |
| Keycloak CrashLoop | `kubectl logs deploy/keycloak -n nexusdrive`; RDS reachable, `keycloak` DB exists |
| Login redirects to localhost | realm imported earlier with other URLs: `NEXUSDRIVE_WEB_URL` is only read on first import |
| `EXTERNAL-IP <pending>` | public subnets need tag `kubernetes.io/role/elb=1` (eksctl adds it) |
| Login blocked by browser | Confirm `web-config` has the real Keycloak ELB hostname and `web-http-pkce` is mounted. Clear the browser cache. This HTTP-only demo disables PKCE and uses a non-cryptographic state UUID fallback. |

## Stop / clean up

```bash
./k8s/down-eks.sh             # removes workloads + Classic LBs; EFS data, secrets, RDS stay
./k8s/down-eks.sh --volumes   # also deletes the namespace, PVC and PV object (EFS files stay until terraform destroy)
```
Order for a full teardown: `down-eks.sh --volumes` → `terraform destroy` → `eksctl delete cluster`.
