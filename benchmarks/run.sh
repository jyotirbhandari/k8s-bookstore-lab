#!/usr/bin/env bash
# Same benchmark for every cluster variant. Run from the repo root:
#   benchmarks/run.sh calico-ambient
set -euo pipefail
LABEL=${1:?usage: benchmarks/run.sh <label>}
CLUSTER=$(kubectl config current-context | sed 's/^kind-//')
TARGET=http://edge-istio.istio-ingress/api/books
SITE=${SITE:-http://bookstore.localhost}            # override: SITE=http://bookstore.localhost:8081
OUT=benchmarks/results/${LABEL}-$(date +%Y%m%d-%H%M).txt
mkdir -p benchmarks/results
exec > >(tee "$OUT") 2>&1
now() { python3 -c 'import time; print(time.time())'; }

echo "=== 1. Environment: $LABEL ($(date))"
colima list
kubectl get nodes -o wide
kubectl get pods -n kube-system -o custom-columns=NAME:.metadata.name --no-headers | grep -E "calico|cilium|kube-proxy" || true
kubectl get pods -A --no-headers | grep -E "calico-node|cilium" || true
kubectl get hpa -n bookstore

echo; echo "=== 2. Latency from the Mac (200 sequential requests, seconds)"
for i in $(seq 200); do curl -s -o /dev/null -w '%{time_total}\n' "$SITE/api/books"; done | sort -n |
  awk '{a[NR]=$1; s+=$1} END {printf "avg %.4f  p50 %.4f  p95 %.4f  p99 %.4f  max %.4f\n", s/NR, a[int(NR*0.50)], a[int(NR*0.95)], a[int(NR*0.99)], a[NR]}'

echo; echo "=== 3. In-cluster latency (fortio, 4 connections, 50 req/s, 60s)"
kubectl apply -f benchmarks/fortio.yaml >/dev/null
kubectl wait --for=condition=Ready pod/fortio -n bench --timeout=120s >/dev/null
kubectl exec -n bench fortio -- fortio load -quiet -c 4 -qps 50 -t 60s -H "Host: bookstore.localhost" "$TARGET" 2>&1 |
  grep -E "Code 200|Code [45]|target 50%|target 90%|target 99%|All done"

echo; echo "=== 4. Max throughput (fortio, 8 connections, unlimited, 30s)"
kubectl exec -n bench fortio -- fortio load -quiet -c 8 -qps 0 -t 30s -H "Host: bookstore.localhost" "$TARGET" 2>&1 |
  grep -E "Code 200|Code [45]|target 50%|target 99%|All done"
kubectl get hpa -n bookstore

echo; echo "=== 5. Packet-rule count per node (kube-proxy / CNI rules)"
for n in $(kind get nodes --name "$CLUSTER"); do
  echo "$n  iptables-lines=$(docker exec "$n" sh -c 'iptables-save 2>/dev/null | wc -l')  nft-lines=$(docker exec "$n" sh -c 'nft list ruleset 2>/dev/null | wc -l')"
done

echo; echo "=== 6. Resource usage"
kubectl top nodes
kubectl top pods -A --sort-by=memory | head -25

echo; echo "=== 7. Pod start time (create → Ready, image pre-pulled)"
kubectl run warmup -n bench --image=busybox:1.37.0 --restart=Never --command -- sleep 5 >/dev/null
kubectl wait --for=condition=Ready pod/warmup -n bench --timeout=120s >/dev/null || true
kubectl delete pod warmup -n bench --wait=false >/dev/null
for i in 1 2 3; do
  t0=$(now)
  kubectl run start$i -n bench --image=busybox:1.37.0 --restart=Never --command -- sleep 30 >/dev/null
  kubectl wait --for=condition=Ready pod/start$i -n bench --timeout=60s >/dev/null
  t1=$(now)
  python3 -c "print('start$i: %.2f s' % ($t1 - $t0))"
  kubectl delete pod start$i -n bench --wait=false >/dev/null
done

echo; echo "Saved to $OUT"
