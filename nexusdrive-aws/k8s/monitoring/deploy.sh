#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"

NAMESPACE="monitoring"
RELEASE="monitoring"
CHART_VERSION="94.7.1"

VALUES_EKS="$SCRIPT_DIR/values-eks.yaml"
VALUES_ALERTING="$ROOT/k8s/monitoring/values-alerting.yaml"
SERVICE_MONITOR="$ROOT/k8s/monitoring/servicemonitor-apps.yaml"
ALERT_RULES="$ROOT/k8s/monitoring/alert-rules.yaml"
DASHBOARD="$ROOT/k8s/monitoring/dashboards/nexusdrive-overview.json"

echo "Checking required tools..."
for cmd in kubectl helm; do
    command -v "$cmd" >/dev/null 2>&1 || {
        echo "ERROR: $cmd is not installed."
        exit 1
    }
done

CONTEXT="$(kubectl config current-context)"
echo "Current Kubernetes context: $CONTEXT"

if [[ "$CONTEXT" != *"nexusdrive-cluster"* ]]; then
    echo "ERROR: This does not look like the NexusDrive EKS context."
    echo "Switch to the correct EKS context before deploying."
    exit 1
fi

echo "Checking EKS prerequisites..."

kubectl get namespace "$NAMESPACE" >/dev/null
kubectl get storageclass gp3 >/dev/null
kubectl get secret grafana-admin-credentials -n "$NAMESPACE" >/dev/null
kubectl get secret discord-webhook -n "$NAMESPACE" >/dev/null

for file in "$VALUES_EKS" "$VALUES_ALERTING" "$SERVICE_MONITOR" "$ALERT_RULES" "$DASHBOARD"; do
    [[ -f "$file" ]] || {
        echo "ERROR: Required file not found: $file"
        exit 1
    }
done

echo "All prerequisites passed."

echo "Updating Helm repository..."
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts --force-update
helm repo update

echo "Installing/upgrading Prometheus and Grafana..."
helm upgrade --install "$RELEASE" prometheus-community/kube-prometheus-stack \
    --version "$CHART_VERSION" \
    --namespace "$NAMESPACE" \
    -f "$VALUES_EKS" \
    -f "$VALUES_ALERTING" \
    --wait \
    --timeout 10m

echo "Applying NexusDrive monitoring resources..."
kubectl apply -f "$SERVICE_MONITOR" -f "$ALERT_RULES"

echo "Applying Grafana dashboard..."
kubectl create configmap nexusdrive-dashboard \
    --from-file=nexusdrive-overview.json="$DASHBOARD" \
    --namespace "$NAMESPACE" \
    --dry-run=client -o yaml \
    | kubectl label --local -f - grafana_dashboard=1 -o yaml \
    | kubectl apply -f -

echo "Monitoring deployment completed."
