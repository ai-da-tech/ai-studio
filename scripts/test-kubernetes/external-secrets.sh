#!/bin/bash
# External Secrets Operator on the test k3s (up.sh first), reading the test Vault of scripts/test-databases (its
# seed/vault.sh gives the token `eso-reader`): a SecretStore in shop and a ClusterSecretStore, and ExternalSecrets that
# sync, that name a path Vault doesn't have, and that the token may not read — for the Kubernetes page's Vault links.
set -euo pipefail
own="$HOME/.ai-studio/lima/docker/sock/docker.sock"
[ -S "$own" ] && export DOCKER_HOST="unix://$own"
name=ai-studio-k3s
kube() { docker exec -i "$name" kubectl "$@"; }
# The Vault container publishes 18200 on the Docker host, which the k3s container reaches as its network's gateway.
gateway=$(docker inspect "$name" -f '{{range .NetworkSettings.Networks}}{{.Gateway}}{{end}}')
kube apply -f - >/dev/null <<'YAML'
apiVersion: helm.cattle.io/v1
kind: HelmChart
metadata: {name: external-secrets, namespace: kube-system}
spec:
  repo: https://charts.external-secrets.io
  chart: external-secrets
  targetNamespace: external-secrets
  createNamespace: true
  valuesContent: |-
    installCRDs: true
YAML
echo "Waiting for External Secrets Operator…"
for _ in $(seq 1 90); do
  kube get crd externalsecrets.external-secrets.io >/dev/null 2>&1 && break
  sleep 2
done
kube -n external-secrets wait --for=condition=Available deployment --all --timeout=300s >/dev/null
kube -n shop create secret generic vault-token --from-literal=token=eso-reader --dry-run=client -o yaml | kube apply -f - >/dev/null
kube apply -f - >/dev/null <<YAML
apiVersion: external-secrets.io/v1
kind: SecretStore
metadata: {name: vault, namespace: shop}
spec:
  provider:
    vault:
      server: http://$gateway:18200
      path: secret
      version: v2
      auth:
        tokenSecretRef: {name: vault-token, key: token}
---
apiVersion: external-secrets.io/v1
kind: ClusterSecretStore
metadata: {name: vault-platform}
spec:
  provider:
    vault:
      server: http://$gateway:18200
      path: secret
      version: v2
      auth:
        tokenSecretRef: {name: vault-token, key: token, namespace: shop}
---
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata: {name: postgres, namespace: shop}
spec:
  refreshInterval: 1m
  secretStoreRef: {name: vault, kind: SecretStore}
  target: {name: postgres-credentials}
  data:
    - secretKey: username
      remoteRef: {key: shop/production/postgres, property: username}
    - secretKey: password
      remoteRef: {key: shop/production/postgres, property: password}
---
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata: {name: stripe, namespace: shop}
spec:
  refreshInterval: 1h
  secretStoreRef: {name: vault, kind: SecretStore}
  target: {name: stripe}
  dataFrom:
    - extract: {key: shop/production/stripe}
---
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata: {name: mail, namespace: shop}
spec:
  refreshInterval: 1h
  secretStoreRef: {name: vault, kind: SecretStore}
  target: {name: mail}
  data:
    - secretKey: password
      remoteRef: {key: shop/production/mail, property: password}
---
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata: {name: grafana, namespace: shop}
spec:
  refreshInterval: 1h
  secretStoreRef: {name: vault-platform, kind: ClusterSecretStore}
  target: {name: grafana-admin}
  data:
    - secretKey: admin-password
      remoteRef: {key: platform/grafana, property: admin_password}
YAML
echo "External Secrets on the test k3s: SecretStore vault and ClusterSecretStore vault-platform → http://$gateway:18200; ExternalSecrets postgres and stripe sync, mail names a missing path, grafana a path the token may not read."
