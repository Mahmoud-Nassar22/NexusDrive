# NexusDrive on Kubernetes (Docker Desktop)

```
k8s/
├── base/        apps/, platform/, data/ (local stand-ins)
├── overlays/
│   ├── local/   config, public Services, seed Jobs, secrets/ (secrets.env is git-ignored)
│   └── eks/     SKELETON for the cloud, see HANDOFF.md
├── namespace.yml
└── up.sh / down.sh
```

## Run

```bash
kubectl config use-context docker-desktop
cp k8s/overlays/local/secrets/secrets.env.example k8s/overlays/local/secrets/secrets.env
./k8s/up.sh              # add --restart to pull freshly pushed :latest images
```

Open http://localhost:5173. Test users: `demo alice carol dave erin` (password = username, demo is admin).

Stop: `./k8s/down.sh` (keeps data) or `./k8s/down.sh --volumes` (deletes everything).

## Secrets

Real values are never committed. `overlays/local/secrets/create-secrets.sh` reads `secrets.env` and runs
`kubectl create secret generic ... --dry-run=client | kubectl apply`, so it is safe to re-run.

| Secret            | Keys                                                              | Used by                        |
| ----------------- | ----------------------------------------------------------------- | ------------------------------ |
| `postgres-secret` | POSTGRES_PASSWORD                                                 | postgres                       |
| `keycloak-secret` | KC_DB_PASSWORD, KC_BOOTSTRAP_ADMIN_PASSWORD, NEXUSDRIVE_USER_SERVICE_SECRET | keycloak, seed-users Job |
| `user-secret`     | DATABASE_URL, KEYCLOAK_ADMIN_CLIENT_SECRET                        | user-service                   |
| `chat-secret`     | DATABASE_URL, LIVEKIT_API_KEY, LIVEKIT_API_SECRET                 | chat-service                   |
| `file-secret`     | AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY                          | file-service                   |

`USER_SERVICE_CLIENT_SECRET` feeds both `keycloak-secret` and `user-secret`, so the two can never drift apart.

## Notes

- Images are `sayedoynat/*:latest` from Jenkins, with `imagePullPolicy: Always`. Later: deploy by the git-SHA tag Jenkins also pushes.
- ConfigMap URLs are the local `localhost` addresses. For EKS, the issuer, S3 and LiveKit values change and the `public/` Services are replaced by an Ingress.
- Cloud: see `HANDOFF.md`.
- HPAs are not applied yet: Docker Desktop has no metrics-server.
- Postgres init (`CREATE DATABASE keycloak`) runs only on an empty volume. After a failed first start: `./k8s/down.sh --volumes`.
