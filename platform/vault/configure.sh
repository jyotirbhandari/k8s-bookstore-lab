#!/usr/bin/env bash
# Configure Vault for the Bookstore. Run from the repo root, AFTER init + unseal + `vault login`.
# Contains NO secrets. Secret values are loaded separately (README §17).
set -euo pipefail
V="kubectl exec -n vault vault-0 --"

$V vault secrets enable -path=secret kv-v2 || echo "kv-v2 already enabled"
kubectl exec -i -n vault vault-0 -- vault policy write bookstore-read - < platform/vault/bookstore-read.hcl
$V vault auth enable kubernetes || echo "kubernetes auth already enabled"
$V vault write auth/kubernetes/config kubernetes_host="https://kubernetes.default.svc:443"
$V vault write auth/kubernetes/role/eso \
  bound_service_account_names=external-secrets \
  bound_service_account_namespaces=external-secrets \
  audience=vault policies=bookstore-read ttl=1h
