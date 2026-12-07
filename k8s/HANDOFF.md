# Kubernetes handoff: from local to EKS

Written for whoever builds the cloud deployment next. Everything under `base/` and `overlays/local/`
**has been run and works on Docker Desktop**. `overlays/eks/` is a **skeleton**: it renders, but has
never been applied, and every `CHANGE_ME` must be replaced first.

## Layout

```
k8s/
├── base/                    same on every cluster
│   ├── apps/                user-, file-, chat-service and web (Deployment + Service each)
│   ├── platform/            keycloak, livekit, drawio
│   └── data/                local stand-ins: postgres, redis, s3 (SeaweedFS). NOT used on EKS
├── overlays/
│   ├── local/               Docker Desktop: config, public LoadBalancers, seed Jobs, secrets script
│   └── eks/                 SKELETON: config, ingress, IRSA ServiceAccount, patches
├── namespace.yml
├── up.sh / down.sh          local only (refuse to run unless the context is docker-desktop)
```

Check what an overlay produces before applying anything:
`kubectl kustomize k8s/overlays/eks`

## Run locally (to see how it should behave)

See `README.md`. In short: `cp overlays/local/secrets/secrets.env.example overlays/local/secrets/secrets.env`, then `./k8s/up.sh`.

## The contract the base expects

**Secrets** (names and keys are referenced by the base Deployments; create them any way you like on EKS):

| Secret            | Keys                                                                          | Read by                  |
| ----------------- | ----------------------------------------------------------------------------- | ------------------------ |
| `keycloak-secret` | KC_DB_PASSWORD, KC_BOOTSTRAP_ADMIN_PASSWORD, NEXUSDRIVE_USER_SERVICE_SECRET   | keycloak                 |
| `user-secret`     | DATABASE_URL, KEYCLOAK_ADMIN_CLIENT_SECRET                                    | user-service             |
| `chat-secret`     | DATABASE_URL, LIVEKIT_API_KEY, LIVEKIT_API_SECRET                             | chat-service             |
| `file-secret`     | AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY (optional; do NOT create on AWS)      | file-service             |
| `postgres-secret` | POSTGRES_PASSWORD (local Postgres only)                                       | base/data/postgres       |

`NEXUSDRIVE_USER_SERVICE_SECRET` (keycloak-secret) and `KEYCLOAK_ADMIN_CLIENT_SECRET` (user-secret) must be the **same value**.

**ConfigMaps** (`user-config`, `file-config`, `chat-config`, `web-config`): one per service, supplied by the overlay.
Variable meanings: `docs/deployment-notes.md`. The exact validated variables: `services/*/src/config/env.ts`.

**ConfigMap `keycloak-realm`**: built from `config/keycloak/nexusdrive-realm.json` (`up.sh` shows how). Keycloak imports it on first start.

**Image tags**: Jenkins pushes `sayedoynat/<service>:latest` and `:<git-sha>` to Docker Hub.

## EKS checklist (the work still to do)

Decide first: ALB Ingress vs Gateway API; Docker Hub vs ECR; External Secrets vs a script; ElastiCache vs in-cluster Redis.

- [ ] **Cluster, IAM, DNS**: EKS, AWS Load Balancer Controller, ACM certificate, domain names (`drive.`, `auth.`, `drawio.`, `livekit.`).
- [ ] **RDS Postgres**: create the `nexusdrive` and `keycloak` databases. RDS Postgres 15+ forces SSL and the services connect with a plain `DATABASE_URL`: add `?sslmode=...` and test early (depends on the `pg` version; use the real RDS hostname in the URL, not an alias).
- [ ] **S3 bucket**: CORS allowing GET and PUT from the web origin with the `Content-Type` header (browsers upload with presigned URLs).
- [ ] **IRSA** for file-service: IAM role with s3:GetObject/PutObject/DeleteObject/ListBucket on the bucket; put its ARN in `serviceaccount-file-service.yml`.
- [ ] **Secrets**: real values in AWS Secrets Manager; External Secrets Operator (or a script like `create-secrets.sh`) creates the secrets in the table above. Never commit values.
- [ ] **`keycloak-realm` ConfigMap** must exist before Keycloak starts. Set `NEXUSDRIVE_WEB_URL` (in `patches/keycloak-prod.yml`), or login redirects stay on localhost.
- [ ] **Keycloak production mode**: verify `patches/keycloak-prod.yml` against the Keycloak 26 docs. Create a real admin; do **not** run the local seed Jobs (known test passwords).
- [ ] **LiveKit**: `--dev` mode (fixed keys, `--node-ip 127.0.0.1`) is for local only. Needs real keys, the public node IP and a UDP-capable NLB Service. This is the hardest part.
- [ ] **Ingress**: fill in `ingress.yml`. Keep `/admin` on the Keycloak host blocked.
- [ ] **Images**: set the real tags in `overlays/eks/kustomization.yaml`. Docker Hub anonymous pulls are rate-limited: use ECR or an imagePullSecret.
- [ ] **NetworkPolicies**: traffic to allow is listed in `docs/deployment-notes.md` (routing section).
- [ ] **Pin** the `:latest` upstream images in `base/` (SeaweedFS, LiveKit, draw.io) to tested versions.
- [ ] **HPAs, monitoring** (Prometheus/Grafana): not started.

## Gotchas already hit locally

- Service names become env vars in every pod (a Service called `s3` creates `S3_PORT=tcp://...`, which crashed SeaweedFS). That is why every pod spec has `enableServiceLinks: false`. Keep it.
- `web`'s nginx will not start if `file-service`, `user-service` or `chat-service` don't resolve as Service names.
- Keycloak keeps its data in Postgres so user IDs (and every file path in S3, which contains the user ID) survive restarts.
- Patches in an overlay must carry `namespace: nexusdrive` in their metadata, or kustomize reports "no resource matches".
