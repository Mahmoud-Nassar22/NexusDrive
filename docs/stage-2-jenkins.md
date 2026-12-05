# Stage 2: CI with Jenkins

**Goal:** every change is checked automatically by Jenkins: lint, format, build, unit tests, Dockerfile lint, image build, a container smoke test and a Trivy vulnerability scan. Images that pass are pushed to Docker Hub. The images are the [Stage 1](stage-1-docker.md) images, unchanged. CI only builds, tests and scans them.

Compose was skipped (see [Stage 3](stage-3-kubernetes.md)), so CI is Stage 2.

**Out of scope here:** deploying anywhere (CD, Helm, Argo CD), pushing to ECR, Jenkins running inside Kubernetes. Those come in later stages.

## What the pipeline checks

The whole pipeline is one `Jenkinsfile` in the repo root. Any failing stage stops the build.

| Order | Stage            | What happens                                                       | Fails the build when                            |
| ----- | ---------------- | ------------------------------------------------------------------ | ----------------------------------------------- |
| 1     | Prepare          | Gets the Git commit hash and generates the image tag.              | `git` or `docker` is not available on the node  |
| 2     | Install          | Installs npm dependencies (`npm ci`).                              | `package-lock.json` is out of sync              |
| 3     | Lint and format  | Runs ESLint and Prettier in parallel.                              | A lint error, or any file Prettier would change |
| 4     | Build            | Builds the application and checks TypeScript.                      | A compile or type error                         |
| 5     | Unit tests       | Runs the Jest tests.                                               | A test fails                                    |
| 6     | Lint Dockerfiles | Checks all four Dockerfiles using Hadolint.                        | Hadolint reports a warning or worse             |
| 7     | Build images     | Builds the four Docker images in parallel.                         | A `docker build` fails                          |
| 8     | Smoke test       | Starts every container and checks that it is healthy.              | A container exits or is not healthy in ~30 s    |
| 9     | Trivy scan       | Scans all four images for critical vulnerabilities.                | A CRITICAL finding that has a fix               |
| 10    | Push images      | Pushes the images to the registry if the conditions are satisfied. | Login or push fails                             |
| 11    | Post             | Cleans up temporary containers and prints the result.              | Never (always runs)                             |

Node steps (install, lint, build, test) run inside a `node:22-alpine` container, so the Jenkins machine needs Docker but not Node.

### How the smoke test works

No ports are published, so builds cannot collide with anything else on the machine. The check runs inside each container with `docker exec`:

- **file-service, chat-service, user-service:** started with their own `.env.example`, then `GET /health` must return 200. `/health` never touches Postgres, Redis or Keycloak, so no infrastructure is needed.
- **web:** started with fake upstream names (nginx resolves them at start), `GET /healthz` must work, and `/config.js` must contain the `KEYCLOAK_URL` we passed. That proves the entrypoint script wrote the runtime config.

## Layout

```
finalproject/
├── Jenkinsfile          # the whole pipeline (see the table above)
├── .trivyignore         # accepted vulnerabilities, each with a written reason
└── .dockerignore        # from Stage 1
```

## Jenkins setup

Done once per Jenkins server. The install steps are in the [official Linux guide](https://www.jenkins.io/doc/book/installing/linux/).

- **Port.** Jenkins listens on 8080 by default, the same port as Keycloak in Stage 1. Run Jenkins on another port, for example 8090 (`JENKINS_PORT` in the systemd override).
- **Docker access.** The `jenkins` user must be allowed to run Docker: `sudo usermod -aG docker jenkins`, then restart Jenkins.
- **Agent label.** The pipeline asks for a node labelled `docker`. Add that label to the node that has Docker, or the build waits forever for an executor.
- **Plugins.** Docker Pipeline (for the Node containers), plus the suggested plugins (Git, Pipeline, Multibranch).
- **Credentials.** Create a "Username with password" credential with the ID `registry-credentials`. For Docker Hub use your username and an access token, never your account password.
- **Job.** New Item, type **Multibranch Pipeline**, branch source Git with the GitHub repo URL, Script Path `Jenkinsfile`.

## Image tags and pushing

Images are named `<dockerhub-user>/<service>` (the user is `IMAGE_PREFIX` in the `Jenkinsfile`, currently `sayedoynat`) and get two tags:

| Tag      | Meaning                                                                                 |
| -------- | --------------------------------------------------------------------------------------- |
| `<sha>`  | The 7-character commit hash. Immutable, so use this one to deploy (Stages 3 and later). |
| `latest` | Moves with every push. Handy for a quick `docker pull`, never for deployment.           |

**Only `main` should publish images.** A feature branch must never overwrite `latest`. The push stage is controlled by the `PUSH_IMAGES` parameter, and the `when` block of that stage must also require `branch 'main'`.

New Docker Hub repositories are public by default. The images contain only compiled code (`.env` files stay out through `.dockerignore`), but publishing them is still a team decision.

## Security scanning

Trivy scans each image with `--severity CRITICAL --ignore-unfixed`. Only CRITICAL vulnerabilities that already have a fix fail the build (`TRIVY_EXIT_CODE=1`). To start in report-only mode, set it to `0`.

### First scan: what Trivy found

9 distinct CRITICAL CVEs (10 findings across image layers) in the four images. None came from NexusDrive's own code. All were inherited from the base images `node:22-alpine` and `nginxinc/nginx-unprivileged:1.28-alpine`.

| CVE             | Image(s)                   | Package              | Installed → fixed     | Impact                                                        |
| --------------- | -------------------------- | -------------------- | --------------------- | ------------------------------------------------------------- |
| CVE-2026-137199 | file-, chat-, user-service | cross-spawn (in npm) | 7.0.6 → 7.1.0         | Command injection on Windows through `.bat` / `.cmd` files    |
| CVE-2026-111497 | web                        | brotli-libs          | 1.2.0-r0 → 1.2.1-r0   | Out-of-bounds write when decompressing crafted input          |
| CVE-2026-31789  | web                        | libcrypto3, libssl3  | 3.5.5-r0 → 3.5.6-r0   | Heap overflow on 32-bit platforms (oversized X.509 extension) |
| CVE-2026-113425 | web                        | nginx                | 1.28.2-r1 → 1.28.3-r8 | Use-after-free in the mail proxy module                       |
| CVE-2026-121810 | web                        | nginx                | 1.28.2-r1 → 1.28.3-r8 | Use-after-free when handling HTTP/3                           |
| CVE-2026-123007 | web                        | nginx                | 1.28.2-r1 → 1.28.3-r8 | Flow-control window integer overflow in HTTP/2                |
| CVE-2026-123633 | web                        | nginx                | 1.28.2-r1 → 1.28.3-r8 | Use-after-free when handling HTTP/2                           |
| CVE-2026-42945  | web                        | nginx                | 1.28.2-r1 → 1.28.3-r1 | Arbitrary code execution in worker processes                  |
| CVE-2026-97205  | web                        | nginx                | 1.28.2-r1 → 1.28.3-r8 | Memory safety flaw in `ngx_http_core_module`                  |

### Fix for the Node services: accept one finding, with a reason

Trivy flagged `cross-spawn` inside the global npm of `node:22-alpine`. The flaw only affects Windows, and our containers run `node dist/main.js` directly, never npm. So the CVE is suppressed in `.trivyignore`, with the reason written next to it:

```
# cross-spawn 7.0.6, bundled in the global npm of node:22-alpine.
# Windows-only command injection. Our containers run `node dist/main.js` and never call npm.
# Review again whenever the node base image is updated.
CVE-2026-137199
```

The Trivy stage mounts the workspace read-only and passes the file: `-v "${env.WORKSPACE}:/workspace:ro"` and `--ignorefile /workspace/.trivyignore`.

Considered and not used: removing `npm`, `npx`, `yarn` and `corepack` from the runtime stage. It removes the finding instead of hiding it, and may replace the ignore rule later.

### Fix for the web image: patch, then change the base image

1. **`apk upgrade --no-cache`.** The runtime stage switches to `USER 0`, upgrades the OS packages, then drops back to `USER 101`, so the container still runs as non-root and Hadolint's DL3002 stays quiet. This fixed brotli-libs and OpenSSL: 9 findings became 6.
2. **New base image.** `nginxinc/nginx-unprivileged:1.28-alpine` pins nginx from NGINX's own package repository, so `apk upgrade` cannot move it. The runtime stage now uses the maintained `nginx/nginx-unprivileged:alpine` (Alpine 3.24.4, patched nginx) and keeps `apk upgrade`. The remaining 6 nginx findings were fixed.

`:alpine` is a moving tag, so builds are not reproducible. The Trivy gate is what keeps it safe. Once the image is stable, pin a specific version.

### After the fixes

| Image        | Base                              | CRITICAL before | CRITICAL after | Pipeline |
| ------------ | --------------------------------- | --------------- | -------------- | -------- |
| file-service | `node:22-alpine`                  | 1               | 0              | Passed   |
| chat-service | `node:22-alpine`                  | 1               | 0              | Passed   |
| user-service | `node:22-alpine`                  | 1               | 0              | Passed   |
| web          | `nginx/nginx-unprivileged:alpine` | 9               | 0              | Passed   |

New CVEs appear every day. A build can turn red with no code change. That is the scan doing its job. Fix it by rebuilding on an updated base image, and only add to `.trivyignore` with a written reason.

## Troubleshooting

| Symptom                                       | Cause and fix                                                                   |
| --------------------------------------------- | ------------------------------------------------------------------------------- |
| "Waiting for next available executor" forever | No node has the label `docker`. Add it to a node (Manage Jenkins, Nodes).       |
| `permission denied` on `/var/run/docker.sock` | Add `jenkins` to the `docker` group and restart Jenkins.                        |
| Prettier stage fails on a `.md` file          | Run `npm run format` locally. Prettier checks the docs too.                     |
| Smoke test: container not healthy             | The log is printed by the stage. Run the image locally with its `.env.example`. |
| Trivy fails and nobody changed code           | A new CVE with a fix. Rebuild on an updated base image.                         |
| Push stage fails at login                     | Wrong `registry-credentials`. Docker Hub needs an access token, not a password. |

## Done when

- [ ] The Multibranch job builds every branch, and all 11 stages are green on `main`
- [ ] A deliberate lint error, a failing test and a Hadolint warning (each on a throwaway branch) fail the build at the right stage
- [ ] The smoke test passes for all four images, including the generated `config.js` of web
- [ ] `trivy image` reports no CRITICAL findings with a fix for all four images, and every line in `.trivyignore` has a written reason
- [ ] After a build on `main`, Docker Hub shows `<service>:latest` and `<service>:<sha>` for all four images
- [ ] A build on a feature branch does not push anything
- [ ] The results table below is filled in

## Results (fill in)

Measured on one laptop (Ubuntu, Docker Desktop). Image size is `DISK USAGE` from `docker images`. The compressed size (`CONTENT SIZE`, what a registry stores and a pull downloads) is in brackets. Cold build: build cache emptied with `docker builder prune -af`, base images already pulled. Cached build: the same build again with nothing changed.

| Image        | CRITICAL before | CRITICAL after | Image size (disk, compressed) | Build cold | Build cached |
| ------------ | --------------- | -------------- | ----------------------------- | ---------- | ------------ |
| file-service | 1               | 0              | 480 MB (106 MB)               | 64 s       | 3 s          |
| chat-service | 1               | 0              | 480 MB (106 MB)               | 61 s       | 2 s          |
| user-service | 1               | 0              | 480 MB (106 MB)               | 66 s       | 2 s          |
| web          | 9               | 0              | 104 MB (29.6 MB)              | 50 s       | 2 s          |

The three Node images have exactly the same size. Each runtime stage copies the `package.json` of every workspace and runs `npm ci --omit=dev` without `-w`, so every service image also contains the production dependencies of the other services and of the web app. Installing only the service's own workspace (`npm ci --omit=dev -w @nexusdrive/common -w @nexusdrive/<service>`) is the next size optimisation. Measure again after it and add the before and after sizes here.

Take the pipeline times from the build page in Jenkins (successful runs only).
