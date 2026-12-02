# Stage 3: Kubernetes

**Goal:** all of NexusDrive runs on a local Kubernetes cluster (Docker Desktop), started with one command. The images are the [Stage 1](stage-1-docker.md) images, unchanged. Only the way they are run changes, and most of the configuration carries over as it is.

Stage 2 (Compose) is skipped. This stage builds directly on Stage 1.

**Out of scope here:**

- **Ingress controller.** The web container's nginx already routes `/api/*` to the services (see [Stage 1](stage-1-docker.md#web-image)), so the app works without one. The controller gets picked on EKS (see [What changes on EKS](#what-changes-on-eks)).
- **NetworkPolicies.** Docker Desktop's network plugin doesn't enforce them, so they can't be tested here. The traffic they must allow is listed in [deployment-notes.md](deployment-notes.md#routing-ingress).
- **Autoscaling (HPA), a registry, CI, EKS.** Later stages.

## Setup: Docker Desktop

1. **Settings → Kubernetes → Enable Kubernetes**, with the **kubeadm** (single node) option. It runs on Docker Desktop's own Docker Engine, so images you `docker build` can be used without a registry.
2. **Settings → Resources → WSL integration:** turn it on for your distro. Without it, `docker` isn't found inside WSL.
3. **kubectl:** install it in WSL, or call Docker Desktop's bundled `kubectl.exe`. `~/.kube/config` already has the `docker-desktop` context. Check with `kubectl get nodes`.
4. **Memory:** give WSL at least 4 GB (`memory=` in `%UserProfile%\.wslconfig`). Keycloak is the heaviest container.
5. **Stop Stage 1 first** (`./deploy/docker-run/down.sh`). Both stages use the same localhost ports.

## What runs where

| Component                                | Kind        | Replicas | Storage                        | Probes                                                        |
| ---------------------------------------- | ----------- | -------- | ------------------------------ | ------------------------------------------------------------- |
| file-service, chat-service, user-service | Deployment  | 2        | none                           | liveness `GET /health`, readiness `GET /ready`                |
| web                                      | Deployment  | 2        | none                           | `GET /healthz` on 8080                                        |
| keycloak                                 | Deployment  | 1        | in Postgres ([why](#keycloak)) | `/health/live`, `/health/ready` on 9000, plus a startup probe |
| postgres                                 | StatefulSet | 1        | PVC                            | `pg_isready`                                                  |
| s3 (SeaweedFS)                           | StatefulSet | 1        | PVC                            | TCP 8333                                                      |
| redis                                    | Deployment  | 1        | none (only used for pub/sub)   | `redis-cli ping`                                              |
| livekit                                  | Deployment  | 1        | none                           | TCP 7880                                                      |
| drawio                                   | Deployment  | 1        | none                           | `GET /` on 8080                                               |
| bucket + test users                      | Job         | -        | -                              | -                                                             |

Our services run **2 replicas** to prove they're stateless. chat-service works with 2 because the browser uses WebSocket transport only and the socket.io Redis adapter fans messages out between replicas, so no sticky sessions are needed. Keycloak stays at **1** because dev mode doesn't cluster.

Postgres and SeaweedFS are **StatefulSets** so that each pod gets its own PVC (`volumeClaimTemplates`) and gets the same one back when it's rescheduled. Docker Desktop's default StorageClass is `hostpath`.

## Layout

```
deploy/k8s/
├── up.sh                          # build, render, apply, wait (see "up.sh and down.sh")
├── down.sh
├── base/                          # the same on every cluster
│   ├── apps/                      # our images
│   │   ├── kustomization.yaml
│   │   ├── user-service.yaml      # Deployment + Service in one file
│   │   ├── file-service.yaml
│   │   ├── chat-service.yaml
│   │   └── web.yaml
│   ├── platform/                  # upstream images that stay in the cluster on EKS too
│   │   ├── kustomization.yaml     # also generates the realm ConfigMap
│   │   ├── keycloak.yaml
│   │   ├── livekit.yaml
│   │   └── drawio.yaml
│   └── data/                      # local stand-ins (on AWS maybe RDS / S3 / ElastiCache)
│       ├── kustomization.yaml
│       ├── postgres.yaml          # StatefulSet + Service + init-script ConfigMap
│       ├── redis.yaml
│       └── s3.yaml
└── overlays/
    └── local/                     # Docker Desktop only
        ├── kustomization.yaml     # namespace, image tags, generators, includes base/*
        ├── config/                # non-secret KEY=VALUE files, one per service (committed)
        │   ├── user-service.properties
        │   └── ...
        ├── secrets.env.example    # committed; copy to secrets.env (ignored by git)
        ├── public-services.yaml   # LoadBalancer Services on the Stage 1 localhost ports
        └── seed/                  # Jobs: bucket and test users
```

**base** holds what is the same on every cluster. **overlays/local** holds what is specific to Docker Desktop: namespace, image tags, config values, secrets, how the browser gets in, and test data.

The base is split into three folders because an overlay can easily _include_ a folder but can't easily _remove_ resources from one (that takes a `$patch: delete` patch per object). The EKS overlay can include `apps` and `platform` and simply leave out `data`.

### Rendering: `kubectl apply -k` won't work

The realm ConfigMap is generated from [`config/keycloak/nexusdrive-realm.json`](../config/keycloak/nexusdrive-realm.json). Keep that single copy, because `npm run dev` and Stage 1 use it too. Kustomize refuses to read files outside the kustomization folder by default, so render with the restriction turned off and pipe into `kubectl apply`:

```bash
kubectl kustomize --load-restrictor LoadRestrictionsNone deploy/k8s/overlays/local | kubectl apply -f -
```

## Networking: same names as Stage 1

Put everything in **one namespace, `nexusdrive`** (set with `namespace:` in the overlay), and give every Service **exactly its Stage 1 container name:** `keycloak`, `postgres`, `redis`, `s3`, `livekit`, `drawio`, `user-service`, `file-service`, `chat-service`, `web`. Inside a pod, `user-service` resolves to `user-service.nexusdrive.svc.cluster.local` through the namespace's DNS search path. So every in-cluster address in `deploy/docker-run/*.env` (`http://keycloak:8080`, `http://s3:8333`, `postgres:5432`, ...) works unchanged.

This matters for web in particular: [`nginx.conf`](../apps/web/docker/nginx.conf) hard-codes `file-service:3001`, `user-service:3003` and `chat-service:3002`. nginx resolves these names once at startup, and **it won't start if any of them doesn't exist**. Kustomize puts Services before Deployments in its output, so applying everything together is enough.

### How the browser gets in

The browser can't use cluster names, so the overlay adds **`<name>-public` Services of type `LoadBalancer`**. They select the same pods as the normal ClusterIP Service. Docker Desktop binds LoadBalancer ports to localhost on Windows. Use the Stage 1 ports:

| Service (overlay) | localhost port               | Target         | Used for                                     |
| ----------------- | ---------------------------- | -------------- | -------------------------------------------- |
| `web-public`      | 5173                         | web 8080       | the app                                      |
| `keycloak-public` | 8080                         | keycloak 8080  | login; `KEYCLOAK_ISSUER_URL`, `KEYCLOAK_URL` |
| `s3-public`       | 9000                         | s3 8333        | presigned URLs (`S3_PUBLIC_ENDPOINT`)        |
| `livekit-public`  | 7880/tcp, 7881/tcp, 7882/udp | livekit (same) | `LIVEKIT_URL` and media                      |
| `drawio-public`   | 8081                         | drawio 8080    | `DRAWIO_URL`                                 |

Every browser-facing address stays the same as in Stage 1. So nothing changes in the Keycloak redirect URIs (`NEXUSDRIVE_WEB_URL` defaults to `http://localhost:5173`), the token issuer, or the env values.

Traps:

- **Don't add Keycloak's management port 9000 to `keycloak-public`.** The probes reach 9000 from inside the cluster, and on localhost 9000 already belongs to `s3-public`.
- **LiveKit mixes TCP and UDP in one LoadBalancer.** If Docker Desktop rejects that, split it into a TCP Service and a UDP Service. Keep LiveKit's flags from Stage 1 (`--dev --bind 0.0.0.0 --node-ip 127.0.0.1`). If UDP doesn't get through, media falls back to TCP 7881. Meetings are the riskiest part of this stage, so test them last.
- **Our three services get no public Service.** In Stage 1 they were published only for `curl /ready`. Here, use `kubectl port-forward svc/file-service 3001:3001`, then `curl localhost:3001/ready`.

## Config and secrets

**ConfigMaps:** one per service, from a `configMapGenerator` over a committed `KEY=VALUE` file in `overlays/local/config/`. Start from the matching `deploy/docker-run/*.env` file, minus the secrets. **Don't name these files `*.env`:** `.gitignore` ignores `*.env`, so they would never get committed. Use `*.properties`. Pass them in with `envFrom`.

**Secrets:** one `secretGenerator` over `overlays/local/secrets.env`, which git ignores. Commit a `secrets.env.example` with the dev values. Pass each key in with **`secretKeyRef`**, not `envFrom`, so a pod only gets the keys it needs:

| Secret key                                   | Container: env var                                                                                       |
| -------------------------------------------- | -------------------------------------------------------------------------------------------------------- |
| `POSTGRES_PASSWORD`                          | postgres: `POSTGRES_PASSWORD`; keycloak: `KC_DB_PASSWORD`; user-service, chat-service: in `DATABASE_URL` |
| `USER_SERVICE_CLIENT_SECRET`                 | keycloak: `NEXUSDRIVE_USER_SERVICE_SECRET`; user-service: `KEYCLOAK_ADMIN_CLIENT_SECRET`                 |
| `KEYCLOAK_ADMIN_PASSWORD`                    | keycloak: `KC_BOOTSTRAP_ADMIN_PASSWORD`; seed-users Job                                                  |
| `LIVEKIT_API_KEY`, `LIVEKIT_API_SECRET`      | chat-service (same names). LiveKit's `--dev` mode fixes them to `devkey` / `secret`                      |
| `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | file-service (same names). Only for the SeaweedFS stand-in                                               |

Generators append a content hash to the object name (`nexusdrive-secrets-7f9k2…`) and update every reference to it. So changing a value creates a new name, and that rolls the Deployments that use it. Plain `ConfigMap` YAML doesn't do this.

**One source for each shared value.** Stage 1's `up.sh` copied the client secret out of `user-service.env` with `sed`. Here, both containers read the same Secret key. The password is shared the same way: `$(VAR)` in an env value expands a variable defined **earlier in the same `env` list**:

```yaml
env:
  - name: POSTGRES_PASSWORD
    valueFrom: { secretKeyRef: { name: nexusdrive-secrets, key: POSTGRES_PASSWORD } }
  - name: DATABASE_URL
    value: postgres://nexusdrive:$(POSTGRES_PASSWORD)@postgres:5432/nexusdrive
```

(Use a password without `@ : / ?`, or URL-encode it.) The exact variable names each service validates at startup are in `services/*/src/config/env.ts`.

## Keycloak

**It must keep its data in Postgres.** In Stage 1, Keycloak's dev database lived inside the container, which survived restarts. A pod's filesystem doesn't survive. If Keycloak lost its data, every restart would re-create the test users with **new IDs (`sub`)**. Each user's files are stored under `users/<sub>/` in S3, and department memberships reference the same IDs, so all of that would be orphaned.

| Env var                                     | Value                                                   |
| ------------------------------------------- | ------------------------------------------------------- |
| `KC_DB`                                     | `postgres`                                              |
| `KC_DB_URL`                                 | `jdbc:postgresql://postgres:5432/keycloak`              |
| `KC_DB_USERNAME` / `KC_DB_PASSWORD`         | `nexusdrive` / from the Secret                          |
| `KC_HEALTH_ENABLED`                         | `true` (serves `/health/*` on the management port 9000) |
| `KC_BOOTSTRAP_ADMIN_USERNAME` / `_PASSWORD` | `admin` / from the Secret                               |
| `NEXUSDRIVE_USER_SERVICE_SECRET`            | from the Secret (see above)                             |

- **The `keycloak` database:** add a ConfigMap with `CREATE DATABASE keycloak;` and mount it at `/docker-entrypoint-initdb.d` in the postgres pod. Postgres runs those scripts **only when its data folder is empty**. If a PVC from an earlier attempt exists, delete it (or create the database by hand).
- **PGDATA:** set it to a subfolder of the mount (`/var/lib/postgresql/data/pgdata`). Some volumes have a `lost+found` folder at their root, and `initdb` refuses to run in a non-empty folder.
- **Realm:** mount the realm ConfigMap at `/opt/keycloak/data/import` and run `start-dev --import-realm`, as in Stage 1. The import only creates the realm if it doesn't exist yet. Changing `USER_SERVICE_CLIENT_SECRET` later therefore needs a re-import or a change in the admin console.
- **Probes:** Keycloak takes 30–60 s to start. Use a **startup probe** (e.g. `/health/started`, allowing about 2 minutes) so the liveness probe doesn't kill it while it's still starting.
- **Issuer:** unchanged from Stage 1. The browser reaches `localhost:8080`, so tokens say `iss: http://localhost:8080/realms/nexusdrive`, and the services fetch keys from `http://keycloak:8080` (`KEYCLOAK_INTERNAL_URL`).

## Our Deployments

Requirements for file-service, chat-service, user-service and web:

- [ ] **Image tag set by the overlay** (`images:` in `kustomization.yaml`), never `latest`. `latest` turns on `imagePullPolicy: Always`, and pulling an image that only exists locally fails with `ErrImagePull`.
- [ ] The local overlay uses the tag **`local`**. Kubernetes doesn't notice a rebuilt image that reuses a tag, so `up.sh` restarts the Deployments after building. Git-SHA tags come back with the registry in Stage 4.
- [ ] **Liveness `GET /health`, readiness `GET /ready`.** `/ready` checks the dependencies, so a database outage makes pods NotReady (no traffic) instead of restarting them. What each one checks: chat → postgres, redis; file → s3; user → keycloak-admin, postgres.
- [ ] **Readiness `timeoutSeconds` of at least 5.** Each `/ready` check may take up to 3 s ([health.module.ts](../packages/common/src/health/health.module.ts)), and the probe's default timeout is 1 s.
- [ ] **`runAsNonRoot: true` _and_ `runAsUser: 1000`.** The Dockerfiles say `USER node`, a name, and the kubelet can't verify a name is non-root, so `runAsNonRoot` alone fails with `CreateContainerConfigError`. For web, the nginx-unprivileged image runs as 101.
- [ ] `allowPrivilegeEscalation: false`, `capabilities: { drop: [ALL] }`, `seccompProfile: { type: RuntimeDefault }`.
- [ ] `readOnlyRootFilesystem: true` with an `emptyDir` on `/tmp` for the three Node services. Not for web: its entrypoint writes `config.js` and nginx writes temp files.
- [ ] `automountServiceAccountToken: false`: none of them call the Kubernetes API.
- [ ] Requests and limits on every container. Starting points (measure and adjust): Node services 50m CPU / 128Mi requested, 256Mi limit; web 10m / 32Mi, 64Mi limit.
- [ ] Rolling update with `maxUnavailable: 0`, so a new pod is Ready before an old one goes.
- [ ] **web gets its config from env vars** (a ConfigMap with the `web.env` values: `KEYCLOAK_URL`, `KEYCLOAK_REALM`, `KEYCLOAK_CLIENT_ID`, `DRAWIO_URL`). Don't mount a file over `/config.js`: the [entrypoint script](../apps/web/docker/40-runtime-config.sh) writes that file, and a read-only mount there makes the container fail at start.

**Shutdown:** Kubernetes has no `docker run --init`. `node` runs as PID 1, which is fine here because the services handle SIGTERM themselves (`enableShutdownHooks()` in [bootstrap.ts](../packages/common/src/bootstrap.ts)). Deleting a pod should take about a second, not the 30 s grace period.

## Upstream images

- **Pin versions.** Stage 1 used `latest` for SeaweedFS, LiveKit and draw.io. In Kubernetes, `latest` means a pull on every pod start, and the version can change under you. Keep `keycloak:26.4`, `postgres:17-alpine` and `redis:7-alpine`.
- Give these containers requests and limits too (Keycloak needs the most: about 512Mi requested, 1Gi limit).

## Seeding with Jobs

`up.sh`'s seeding steps become two Jobs in `overlays/local/seed/`:

- **Bucket:** `curlimages/curl` sends `PUT http://s3:8333/nexusdrive-files` until it gets 200 (created) or 409 (exists).
- **Test users:** the Keycloak image runs a `kcadm.sh` script from a ConfigMap. The logic is in [`deploy/docker-run/up.sh`](../deploy/docker-run/up.sh) (the "Test users" loop): log in, create `demo alice carol dave erin` if they're missing, set password = username, make `demo` an admin.

Both must be **idempotent**, and both must **wait inside the script** (loop until Keycloak or S3 answers, with an `activeDeadlineSeconds` on the Job). A failed attempt does get retried, but the backoff between retries doubles each time, which slows down the first start.

Set **`ttlSecondsAfterFinished`** (e.g. 300). A Job's pod template can't be changed after creation, so re-applying a finished Job with a changed spec is rejected. A Job that has already been cleaned up is simply created again, and it runs again, which is harmless because it's idempotent.

## `up.sh` and `down.sh`

Same role as in Stage 1. `up.sh` should:

1. **Refuse to run unless `kubectl config current-context` is `docker-desktop`.** Without this check, the script could deploy test users with known passwords to whatever cluster the shell points at.
2. Check that `overlays/local/secrets.env` exists and that the Stage 1 containers aren't running (`docker ps --filter network=nexusdrive`).
3. Create the `nexusdrive` namespace if it's missing. Keep the Namespace **out of the rendered manifests**: then `down.sh` can delete everything it rendered without the namespace and its PVCs going too.
4. Build the four images from the repo root (Stage 1 commands, tag `local`).
5. Render and apply ([command above](#rendering-kubectl-apply--k-wont-work)).
6. `kubectl rollout restart` the four app Deployments (rebuilt images, same tag).
7. Wait: `kubectl rollout status` for each Deployment/StatefulSet, and `kubectl wait --for=condition=complete` for the Jobs.
8. Print the URLs and test users, as Stage 1 does.

`down.sh` deletes what `up.sh` rendered and **keeps the data** (the PVCs were created by the StatefulSets, so they aren't in the rendered output). `down.sh --volumes` deletes the whole namespace, data included.

## What changes on EKS

This is why the overlay split exists. Stage 4 adds `overlays/eks/`, which:

- includes `base/apps` and `base/platform` but not `base/data` (managed services instead, decided in Stage 4)
- replaces the `-public` Services with an Ingress for web, `/api/*`, Keycloak and draw.io, plus an NLB for LiveKit (UDP). ingress-nginx was retired in March 2026, so choose a controller then (e.g. the AWS Load Balancer Controller, or Gateway API).
- drops the `AWS_*` keys and uses IRSA / Pod Identity, and leaves `S3_ENDPOINT` / `S3_PUBLIC_ENDPOINT` unset
- pulls images from ECR by git SHA
- adds the NetworkPolicies from [deployment-notes.md](deployment-notes.md#routing-ingress)

## Done when

- [ ] `./deploy/k8s/up.sh` on a fresh cluster brings everything up: every pod Ready, both Jobs Complete
- [ ] It refuses to run against any context other than `docker-desktop`
- [ ] The [README walkthrough](../README.md#4-try-it-out) works at http://localhost:5173: login, upload/download, chat between two windows (with 2 chat-service replicas), a meeting
- [ ] After `kubectl delete pod` on Keycloak, users can still log in and still see their files
- [ ] `kubectl scale statefulset postgres --replicas=0`: user-service and chat-service go NotReady but **don't restart**; scaled back to 1, they become Ready again on their own
- [ ] `kubectl delete pod` on one of our services finishes in about 1–2 s
- [ ] `kubectl rollout restart deployment/file-service` while using the app causes no errors
- [ ] No container runs as root, and every container has requests and limits
- [ ] `kubectl apply --dry-run=server` on the rendered manifests passes
- [ ] No secret values are committed: `secrets.env` is ignored by git, and no manifest or `.properties` file contains a password or key
- [ ] `down.sh` followed by `up.sh` keeps users, files and chat history; `down.sh --volumes` doesn't
- [ ] The results table below is filled in

## Results (fill in)

For the final presentation.

| Measurement                                    | Value |
| ---------------------------------------------- | ----- |
| `up.sh` on a fresh cluster until all Ready     |       |
| `up.sh` again (images cached)                  |       |
| Keycloak start until Ready                     |       |
| Deleted service pod until replacement Ready    |       |
| `rollout restart` of one service, start to end |       |
| Total memory of all pods (requests / actual)   |       |
