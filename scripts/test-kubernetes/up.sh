#!/bin/bash
# A throwaway Kubernetes (k3s) on AI Studio's own Docker engine (Lima), to try what changes a cluster — YAML edits,
# deletes, scale, Helm — without touching a real one. Its kubeconfig is written to ~/.ai-studio/test-k3s/kubeconfig
# (context ai-studio-test), never into ~/.kube/config. `up.sh stop` stops it, `up.sh down` removes it.
set -euo pipefail
own="$HOME/.ai-studio/lima/docker/sock/docker.sock"
[ -S "$own" ] && export DOCKER_HOST="unix://$own"
name=ai-studio-k3s
image=rancher/k3s:v1.36.7-k3s1
folder="$HOME/.ai-studio/test-k3s"
case "${1:-up}" in
  stop) docker stop "$name" >/dev/null; exit ;;
  down) docker rm -f "$name" >/dev/null; rm -f "$folder/kubeconfig"; exit ;;
esac
if [ -z "$(docker ps -aq -f name="^$name$")" ]; then
  docker run -d --privileged --name "$name" -p 127.0.0.1:16443:6443 "$image" server \
    --disable traefik --disable servicelb --tls-san 127.0.0.1 >/dev/null
else
  docker start "$name" >/dev/null
fi
echo "Waiting for k3s…"
for _ in $(seq 1 60); do
  docker exec "$name" kubectl get nodes 2>/dev/null | grep -q " Ready" && break
  sleep 2
done
mkdir -p "$folder"
docker exec "$name" cat /etc/rancher/k3s/k3s.yaml \
  | sed -e 's#https://127.0.0.1:6443#https://127.0.0.1:16443#' -e 's/: default$/: ai-studio-test/' > "$folder/kubeconfig"
chmod 600 "$folder/kubeconfig"
docker exec "$name" kubectl create namespace shop --dry-run=client -o yaml | docker exec -i "$name" kubectl apply -f - >/dev/null
docker exec -i "$name" kubectl apply -n shop -f - >/dev/null <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata: {name: web}
spec:
  replicas: 2
  selector: {matchLabels: {app: web}}
  template:
    metadata: {labels: {app: web}}
    spec:
      containers: [{name: web, image: "busybox:1.37", command: ["sh", "-c", "while true; do echo tick; sleep 5; done"]}]
---
apiVersion: v1
kind: ConfigMap
metadata: {name: settings}
data: {mode: test, retries: "3"}
---
apiVersion: v1
kind: Secret
metadata: {name: db}
stringData: {password: not-a-real-one}
YAML
echo "k3s is up: KUBECONFIG=$folder/kubeconfig, context ai-studio-test, namespace shop (a Deployment, a ConfigMap, a Secret)"
