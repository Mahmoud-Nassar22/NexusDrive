# NexusDrive Monitoring

Prometheus, Grafana, and Alertmanager monitoring for the NexusDrive Kubernetes application.

This setup is currently configured and tested on **Docker Desktop Kubernetes**. The AWS EKS deployment is a separate follow-up task; do not assume the local configuration is production-ready for EKS.

## 1. Overview

The monitoring stack is installed with the community `kube-prometheus-stack` Helm chart.

| Component | Purpose |
|---|---|
| Prometheus | Scrapes and stores application and Kubernetes metrics; evaluates alert rules |
| Grafana | Displays the NexusDrive monitoring dashboard |
| Alertmanager | Groups and routes alerts to Discord |
| kube-state-metrics | Exposes Kubernetes object and deployment state metrics |
| Prometheus Operator | Manages Prometheus, Alertmanager, ServiceMonitor, and PrometheusRule resources |

The application metrics currently collected are from these NestJS services:

- `file-service`
- `chat-service`
- `user-service`

Each service exposes `GET /metrics`. The ServiceMonitor scrapes both replicas of each service, giving **6 application scrape targets** when all replicas are healthy.

### Monitoring flow

```text
NexusDrive NestJS services (/metrics)
              |
              v
       ServiceMonitor
              |
              v
          Prometheus
          /        \
         v          v
     Grafana    Alertmanager
                    |
                    v
                  Discord
```

## 2. Repository files

```text
k8s/monitoring/
├── README.md
├── values-local.yaml
├── values-alerting.yaml
├── servicemonitor-apps.yaml
├── alert-rules.yaml
└── dashboards/
    └── nexusdrive-overview.json
```

- `values-local.yaml`: Helm configuration for the local Docker Desktop environment.
- `values-alerting.yaml`: Alertmanager routing and Discord receiver configuration. It contains no webhook URL.
- `servicemonitor-apps.yaml`: tells Prometheus how to scrape the three NestJS services.
- `alert-rules.yaml`: NexusDrive availability and performance alert rules.
- `dashboards/nexusdrive-overview.json`: Grafana dashboard definition.

## 3. Prerequisites

- Docker Desktop running with Kubernetes enabled.
- `kubectl` configured for the local Docker Desktop cluster.
- Helm installed.
- The NexusDrive application deployed in the `nexusdrive` namespace.

Before making cluster changes, check the active context:

```bash
kubectl config current-context
```

For the local setup, it should print:

```text
docker-desktop
```

The local application is deployed from the repository root with:

```bash
./k8s/up.sh
```

Use the root `k8s/up.sh` for the local demo, not `nexusdrive-aws/k8s/up.sh`.

## 4. Install or upgrade the monitoring stack

Add the Helm repository and update its chart index:

```bash
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm repo update
```

Create the monitoring namespace if it does not already exist:

```bash
kubectl create namespace monitoring --dry-run=client -o yaml | kubectl apply -f -
```

Install the stack:

```bash
helm upgrade --install monitoring prometheus-community/kube-prometheus-stack \
  --namespace monitoring \
  --values k8s/monitoring/values-local.yaml
```

The local values file configures Grafana, Prometheus selectors, retention, and resource requests. It disables several control-plane and node-exporter components that are not suitable for this Docker Desktop setup. Review the values file before changing these settings.

### Apply the NexusDrive ServiceMonitor and alert rules

```bash
kubectl apply -f k8s/monitoring/servicemonitor-apps.yaml
kubectl apply -f k8s/monitoring/alert-rules.yaml
```

### Load or refresh the Grafana dashboard

The dashboard JSON is loaded into a ConfigMap labelled for the Grafana dashboard sidecar:

```bash
kubectl create configmap nexusdrive-dashboard \
  --namespace monitoring \
  --from-file=k8s/monitoring/dashboards/nexusdrive-overview.json \
  --dry-run=client -o yaml | kubectl apply -f -

kubectl label configmap nexusdrive-dashboard \
  --namespace monitoring \
  grafana_dashboard=1 \
  --overwrite
```

Grafana's sidecar detects the ConfigMap and loads the dashboard. Allow a short time for it to appear in Grafana.

## 5. Configure Discord notifications

Alertmanager reads the Discord webhook URL from a Kubernetes Secret. **Never put the webhook URL in this README, a values file, a screenshot, or a Git commit. Do not paste it into chat.**

Create a webhook in your Discord server, then create the Kubernetes Secret locally.

In Bash, enter the URL without displaying it:

```bash
read -rsp "Discord webhook URL: " DISCORD_WEBHOOK_URL
echo
kubectl create secret generic discord-webhook \
  --namespace monitoring \
  --from-literal=url="$DISCORD_WEBHOOK_URL"
unset DISCORD_WEBHOOK_URL
```

If the Secret already exists and you need to update it, use:

```bash
read -rsp "Discord webhook URL: " DISCORD_WEBHOOK_URL
echo
kubectl create secret generic discord-webhook \
  --namespace monitoring \
  --from-literal=url="$DISCORD_WEBHOOK_URL" \
  --dry-run=client -o yaml | kubectl apply -f -
unset DISCORD_WEBHOOK_URL
```

Apply the Alertmanager Helm configuration. Always pass **both** values files so the local settings are retained:

```bash
helm upgrade monitoring prometheus-community/kube-prometheus-stack \
  --namespace monitoring \
  --values k8s/monitoring/values-local.yaml \
  --values k8s/monitoring/values-alerting.yaml
```

Check that the Alertmanager pod is ready:

```bash
kubectl get pods --namespace monitoring
```

The Alertmanager configuration routes alerts labelled `project="nexusdrive"` to Discord. Other chart alerts use the null receiver, avoiding unnecessary notifications in the project channel. Resolved notifications are enabled.

## 6. Access the monitoring interfaces

Run each port-forward command in a **separate terminal** and leave those terminals open.

**Grafana**

```bash
kubectl --namespace monitoring port-forward svc/monitoring-grafana 3000:80
```

Open <http://localhost:3000>.

Local demo credentials: `admin` / `admin`, as configured in `values-local.yaml`. These credentials are for the local demonstration only and must be changed before any shared or production deployment.

**Prometheus**

```bash
kubectl --namespace monitoring port-forward svc/monitoring-kube-prometheus-prometheus 9090:9090
```

Open:

- <http://localhost:9090/targets> — scrape target health.
- <http://localhost:9090/alerts> — alert rule status.
- <http://localhost:9090/graph> — query metrics.

**Alertmanager**

```bash
kubectl --namespace monitoring port-forward svc/monitoring-kube-prometheus-alertmanager 9093:9093
```

Open <http://localhost:9093>.

## 7. Grafana dashboard

The dashboard is named **NexusDrive Overview** and has 10 panels:

1. Services up
2. Pods not ready
3. Container restarts
4. HTTP 5xx rate
5. Request rate
6. p95 request latency
7. HTTP 5xx per second
8. Node.js event-loop lag
9. Application process CPU
10. Application process memory

The CPU and memory panels use application process metrics. This is intentional for the local Docker Desktop demo because the local cAdvisor metrics do not provide the pod labels required by the original container-level queries.

## 8. Alert rules

The current `alert-rules.yaml` defines **seven NexusDrive alerts**.

### Availability

| Alert | Condition | Severity |
|---|---|---|
| `NexusDriveDeploymentUnavailable` | A deployment has zero available replicas for 1 minute | Critical |
| `NexusDriveDeploymentDegraded` | Available replicas are below desired replicas for 2 minutes | Warning |
| `NexusDrivePodCrashLooping` | Container restarts increase by more than 3 over 15 minutes, sustained for 5 minutes | Warning |
| `NexusDriveMetricsEndpointDown` | A NexusDrive metrics scrape target is down for 1 minute | Critical |

### Performance

| Alert | Condition | Severity |
|---|---|---|
| `NexusDriveHigh5xxRate` | HTTP 5xx responses exceed 5% of requests for 2 minutes | Critical |
| `NexusDriveHighLatencyP95` | p95 request latency exceeds 1 second for 5 minutes | Warning |
| `NexusDriveEventLoopLag` | Node.js event-loop lag exceeds 0.5 seconds for 5 minutes | Warning |

All seven rules have the label `project: nexusdrive`, which is used by Alertmanager to route only these project alerts to Discord.

## 9. Verify the setup

Check the monitoring pods:

```bash
kubectl get pods --namespace monitoring
```

Check the application pods:

```bash
kubectl get pods --namespace nexusdrive
```

Check that the ServiceMonitor and PrometheusRule exist:

```bash
kubectl get servicemonitor nexusdrive-apps --namespace monitoring
kubectl get prometheusrule nexusdrive-alerts --namespace monitoring
```

Then verify in the browser:

- Prometheus `/targets`: `nexusdrive-apps` should show **6/6 targets UP** when all three services have two healthy replicas.
- Prometheus `/alerts`: the seven NexusDrive rules should be loaded and should not show evaluation errors. In a healthy environment, they should normally be inactive.
- Grafana: the NexusDrive Overview dashboard should display data in all 10 panels.
- Discord: test notifications should arrive for firing and resolved alerts.

## 10. Demo: self-healing, outage, and recovery

Use this only against the local Docker Desktop demo cluster. Confirm the context first:

```bash
kubectl config current-context
```

It must be `docker-desktop`.

### A. Show the healthy state

Open the Grafana dashboard and show that the application is healthy. Use the NexusDrive app at <http://localhost:5173> to generate some activity.

### B. Demonstrate Kubernetes self-healing

Delete the current File Service pods:

```bash
kubectl delete pods --namespace nexusdrive -l app=file-service
```

Watch Kubernetes create replacement pods:

```bash
kubectl get pods --namespace nexusdrive -w
```

Stop watching with `Ctrl+C` after the replacement pods are Running and Ready. The Deployment controller recreates deleted pods to maintain the desired replica count.

### C. Trigger a real availability alert

Scale File Service to zero replicas:

```bash
kubectl scale deployment/file-service --namespace nexusdrive --replicas=0
```

After the alert's evaluation period, show `NexusDriveDeploymentUnavailable` in Prometheus `/alerts`, Alertmanager, and the Discord channel.

### D. Restore the service

Restore the two replicas:

```bash
kubectl scale deployment/file-service --namespace nexusdrive --replicas=2
```

Wait for both replacement pods to become Ready:

```bash
kubectl get pods --namespace nexusdrive -l app=file-service
```

Show that the alert resolves and that Discord receives the resolved notification. Confirm the Grafana dashboard returns to its healthy state.

**Important:** Do not leave File Service scaled to zero after the demonstration.

## 11. Current limitations and future work

This is a working local monitoring demonstration, not a complete production observability platform.

Known application-metric limitations:

- Requests rejected by authentication guards (HTTP 401/403) are not currently counted by the application request metrics.
- Business-level metrics have not been added.
- Keycloak, Redis, and LiveKit do not currently have application-specific monitoring exporters configured in this setup.
- The local dashboard uses application process CPU and memory metrics because of Docker Desktop cAdvisor label limitations.

Potential future improvements:

- Prepare a separate EKS Helm values file and validate storage, resource sizing, access control, and persistence before deployment.
- Confirm the EKS CSI drivers, IAM permissions, and available StorageClasses with the infrastructure owner. Prometheus persistent storage must use a supported storage configuration; do not assume an EBS-backed PVC will work without the EBS CSI driver.
- Consider Keycloak metrics and a Redis exporter.
- Add centralized logs with Loki.
- Add distributed tracing with OpenTelemetry and Tempo or Jaeger.
- Add business metrics and SLO-based alerts.
- Review authentication, credentials, network exposure, and resource sizing before production use.

## 12. Git and secret-safety checklist

Before committing monitoring changes:

```bash
git status --short
git diff -- k8s/monitoring
```

Confirm that no webhook URL, Kubernetes Secret manifest containing credentials, or other private configuration is staged. The Discord webhook should exist only in the cluster Secret and should never be committed.

Stage only the intended monitoring documentation and configuration files, review the staged changes, then commit and push from the project branch.

---

**Local demo endpoints:** NexusDrive `http://localhost:5173` · Grafana `http://localhost:3000` · Prometheus `http://localhost:9090` · Alertmanager `http://localhost:9093`
