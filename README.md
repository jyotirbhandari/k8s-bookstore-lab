# k8s-bookstore-lab: learning Kubernetes and OpenShift by building a real app

A hands-on learning repo. It deploys a small **Bookstore** app (nginx + Node.js API + PostgreSQL + MongoDB) to a **Red Hat OpenShift Developer Sandbox**, using **standard Kubernetes YAML** so the same app can later run on a local cluster (kind/Colima) with Istio, Cilium, Argo CD and Vault.

> **Who is this for?** Anyone who knows basic Docker and wants to understand *why* each Kubernetes object exists, not just copy commands. Every step lists the concept, the YAML, the command (`kubectl` **and** `oc`), how to verify it, and what went wrong when we did it.

> **Living document.** This README is updated as the project grows. The [Roadmap](#14-roadmap) shows what's done and what's next.

---

## Table of contents
1. [Architecture](#1-architecture)
2. [Tech stack](#2-tech-stack)
3. [Repository layout](#3-repository-layout)
4. [Prerequisites](#4-prerequisites)
5. [OpenShift Developer Sandbox: what to know first](#5-openshift-developer-sandbox-what-to-know-first)
6. [Deploy from scratch (step by step)](#6-deploy-from-scratch-step-by-step)
7. [Daily start-up (after the sandbox idles)](#7-daily-start-up-after-the-sandbox-idles)
8. [Verify everything](#8-verify-everything)
9. [Operations runbook](#9-operations-runbook)
10. [CI/CD: building the API image](#10-cicd-building-the-api-image)
11. [Troubleshooting and lessons learned](#11-troubleshooting-and-lessons-learned)
12. [Concepts cheat sheet](#12-concepts-cheat-sheet)
13. [kubectl vs oc](#13-kubectl-vs-oc)
14. [Roadmap](#14-roadmap)
15. [Teardown](#15-teardown)
16. [Local cluster: Colima + kind + Calico](#16-local-cluster-colima--kind--calico)
17. [Secrets from Vault (local): Vault CE + External Secrets](#17-secrets-from-vault-local-vault-ce--external-secrets)
18. [ServiceAccounts: one identity per component](#18-serviceaccounts-one-identity-per-component)
19. [Istio (sidecar mode)](#19-istio-sidecar-mode)

---

## 1. Architecture

```
Browser
  │  https://bookstore-<namespace>.apps.<cluster-domain>
  ▼
Ingress  ──(OpenShift converts it to a Route, TLS edge)──►  OpenShift router
  ▼
Service "nginx"  ──►  nginx Deployment (2 pods)
                        ├── /        → index.html          (ConfigMap nginx-content)
                        └── /api/*   → proxy_pass api:8080  (ConfigMap nginx-proxy)
                                         ▼
                      Service "api"  ──►  Node.js API Deployment (2–5 pods, HPA)
                                           ├── Service "postgres" (headless) → StatefulSet postgres-0 + PVC   (books)
                                           └── Service "mongo"    (headless) → StatefulSet mongo-0    + PVC   (reviews)

Job      db-migrate  → creates SQL tables + seed data + Mongo indexes (safe to re-run)
CronJob  pg-backup   → nightly pg_dump to its own PVC (pg-backups)
Job      pg-restore  → manual restore from a backup file (runbook only)
NetworkPolicies      → default deny; only nginx→api, api/migrate/backup→postgres, api/migrate→mongo
```

**Why two databases?** Each does what it's good at:
- **PostgreSQL (relational):** books and orders. Fixed schema, joins, transactions.
- **MongoDB (document):** reviews. Flexible shape (rating, comment, optional fields).

---

## 2. Tech stack

| Layer | Choice | Why |
|---|---|---|
| Cluster | Red Hat OpenShift Developer Sandbox (ROSA, on AWS) | Free; real OpenShift with real restrictions (no admin) |
| CNI | OVN-Kubernetes (OpenShift default) | Enforces NetworkPolicy |
| Storage | AWS EBS `gp3` (cluster default StorageClass) | `WaitForFirstConsumer`, ReadWriteOnce |
| Reverse proxy | `registry.access.redhat.com/ubi9/nginx-124` | Runs as non-root, OpenShift-friendly |
| API | Node.js 24 (`ubi9/nodejs-24`), Express, `pg`, `mongodb` | Small; uses 12-factor env config |
| PostgreSQL | `quay.io/sclorg/postgresql-16-c9s` | Same as the RHEL image but public; non-root (UID 26) |
| MongoDB | `docker.io/library/mongo:7.0` | No Red Hat image exists; runs under OpenShift's random UID |
| Images | GitHub Actions → **GHCR** (`ghcr.io/jyotirbhandari/bookstore-api`) | Free, public, any cluster can pull |
| Manifests | Plain YAML + **Kustomize** (`kubectl apply -k`) | Built into kubectl; Argo CD uses it later |

---

## 3. Repository layout

```
k8s-bookstore-lab/
├── .github/workflows/
│   └── build-api.yml            CI: build + push the API image on changes to app/api/**
├── app/api/                     SOURCE CODE (what we build)
│   ├── Dockerfile               UBI Node.js image; group-0 permissions for OpenShift's random UID
│   ├── package.json
│   ├── src/
│   │   ├── db.js                Postgres pool (reads PG* env vars) + Mongo client
│   │   ├── server.js            HTTP API: /api/healthz, /api/readyz, /api/info, /api/books, /api/books/:id/reviews
│   │   └── migrate.js           One-shot migration runner (schema_migrations table, exit 0/1)
│   └── migrations/              001_create_books.sql, 002_seed_books.sql
├── platform/                    CLUSTER SETUP (local only; OpenShift provides its own)
│   ├── kind/cluster.yaml        2 nodes, default CNI off, podSubnet 10.244.0.0/16, ports 80/443
│   ├── calico/values.yaml       Tigera operator values: IP pool = podSubnet, VXLANCrossSubnet
│   ├── metrics-server/values.yaml   --kubelet-insecure-tls (kind's self-signed kubelet certs; lab only)
│   ├── traefik/values.yaml      ingress controller: control-plane node, hostPort 80/443, Service ClusterIP
│   ├── vault/
│   │   ├── values.yaml          Vault CE standalone: file storage 1Gi PVC, injector off, UI on
│   │   ├── bookstore-read.hcl   policy: read secret/data/bookstore/*
│   │   └── configure.sh         KV engine, policy, Kubernetes auth, role "eso" (no secrets; rerunnable)
│   ├── istio/
│   │   ├── istiod-values.yaml   istiod 1.32.0: top-level fields, small requests, no HPA, access logs on
│   │   └── ingress-gateway/     "manual" gateway: Deployment (inject.istio.io/templates: gateway, hostPort 80/443),
│   │                            Service 80→8080 / 443→8443, ServiceAccount, Namespace istio-ingress
│   └── external-secrets/
│       ├── values.yaml          ESO chart values (SA name external-secrets = Vault role binding)
│       └── cluster-secret-store.yaml   how ESO reaches Vault (address, KV v2, k8s auth, audience vault)
└── deploy/                      KUBERNETES YAML (how it runs)
    ├── base/                    THE SAME ON EVERY CLUSTER ("main recipe"). Never applied directly.
    │   ├── kustomization.yaml   lists: postgres, mongo, api, nginx, backup, policies (NOT migrate)
    │   │                        every component folder also has serviceaccount.yaml (own identity, no API token)
    │   ├── postgres/            secret(.example).yaml, service.yaml (headless), statefulset.yaml
    │   ├── mongo/               secret(.example).yaml, service.yaml (headless), statefulset.yaml
    │   ├── migrate/             job.yaml (run separately, at the right moment)
    │   ├── api/                 deployment.yaml, service.yaml, hpa.yaml
    │   ├── nginx/               configmap-content.yaml, configmap-proxy.yaml, deployment.yaml, service.yaml
    │   ├── backup/              pvc.yaml, cronjob.yaml, restore-job.yaml (manual, NOT in kustomization)
    │   └── policies/            default-deny-ingress.yaml, allow-*.yaml
    └── overlays/                WHAT'S DIFFERENT PER CLUSTER ("sticky note"). This is what you apply.
        ├── openshift/           + ingress.yaml (sandbox host, openshift-default class, route edge annotation)
        └── local/               + namespace.yaml (bookstore), ingress.yaml (Traefik, bookstore.localhost),
            │                      allow-ingress-to-nginx.yaml (Traefik ns → nginx:8080),
            │                      externalsecret-{postgres,mongo}.yaml (Secrets created from Vault by ESO),
            │                      images: multi-arch API tag, patches: nginx 1 replica, HPA min 1
            └── migrate/         the migration Job for kind: base/migrate + namespace + multi-arch tag
        └── local-istio/         = ../local + injection label + Gateway/VirtualService (Istio front door),
                                   policy patched traefik → istio-ingress, Traefik Ingress removed ($patch: delete)
```

**Rules used in this repo**
- `app/` = code. `deploy/` = YAML. Never mix them.
- **Every folder has a `kustomization.yaml`** listing exactly which files or folders to include. Apply with **`-k`** (not `-f`).
- **Apply an overlay, never the base:** `kubectl apply -k deploy/overlays/<cluster>`. The base has no entry point (Ingress), so applying it on the sandbox would remove the public URL.
- **Real secrets are never committed.** `secret.yaml` is in `.gitignore`; only `secret.example.yaml` (placeholders) is in Git.
- **Standard Kubernetes first.** Cluster-specific bits live only in overlays, so the base runs on OpenShift, kind, minikube and k3s.
- **Platform vs. app:** cluster setup (CNI such as Calico/Cilium, Istio control plane, ingress controller, Argo CD) will live in `platform/`. App differences per cluster live in `deploy/overlays/`.

### Kustomize base + overlays, in plain words
One **main recipe** (`base/`) and one small **sticky note per kitchen** (`overlays/<cluster>/`) listing only what's different there. Kustomize combines them: `final YAML = base + overlay`.

| Kustomize feature | Plain meaning | Used in |
|---|---|---|
| `resources:` | Include these files/folders (folders = nested kustomizations) | everywhere |
| `namespace:` | Put every object into this namespace | `local` → `bookstore` |
| `images:` | Change an image tag everywhere it appears, in one place | `local` → multi-arch `sha-b41a021` |
| `patches:` | Change specific fields of an object (strategic merge or JSON patch `op/path/value`) | `local` → nginx `replicas: 1`, HPA `minReplicas: 1` |

Preview without applying, and compare with the cluster:
```bash
kubectl kustomize deploy/overlays/local | less                 # render the final YAML
kubectl diff -k deploy/overlays/openshift; echo "exit: $?"     # 0 = cluster already matches
```
**Refactoring safely:** when we restructured `deploy/` into base + overlays, `kubectl diff -k deploy/overlays/openshift` returned **exit 0**: the structure changed, but what runs didn't.

---

## 4. Prerequisites

| Tool | Install (macOS) | Used for |
|---|---|---|
| `oc` | `brew install openshift-cli` | OpenShift CLI (includes every kubectl command + OpenShift extras) |
| `kubectl` | `brew install kubectl` | Standard Kubernetes CLI (portable skills) |
| `helm` | `brew install helm` | Later stages |
| `git` | Xcode CLT / brew | Repo |
| A Red Hat account | developers.redhat.com → Developer Sandbox | The cluster |
| A GitHub account | Fork/clone this repo | CI + image registry (GHCR) |

**Log in to the sandbox.** In the web console, click your username → **Copy login command** → **Display Token**, then run:
```bash
oc login --token=sha256~XXXX --server=https://api.<cluster>.openshiftapps.com:6443
oc whoami && oc project          # kubectl now works too (same ~/.kube/config)
```
⚠️ The token works like a password. Never paste it anywhere public.

---

## 5. OpenShift Developer Sandbox: what to know first

| Fact | Impact |
|---|---|
| **One namespace** (`<username>-dev`), **no cluster-admin** | Can't create projects, CRDs, operators, or cluster-scoped objects (no Argo CD or Istio here) |
| **ResourceQuota** `compute-deploy`: `requests.cpu: 3`, `limits.cpu: 30`, memory 30Gi | Every pod's requests/limits add up; exceeding any line → pod **rejected** (see [§11](#11-troubleshooting-and-lessons-learned)) |
| **ResourceQuota** `compute-build`: separate budget for pods with a deadline (Jobs with `activeDeadlineSeconds`, builds) | Jobs don't use up your app's budget |
| **LimitRange** default: request `10m / 64Mi`, limit `1 CPU / 1000Mi` | Pods without `resources:` get these automatically |
| **SCC `restricted-v2`** | Containers run as a **random UID** (e.g. 1008100000), never root. Root-only images fail. |
| **Idling** after ~12h | Deployments/StatefulSets are scaled to 0. **PVCs, Secrets, Services, Jobs survive.** See [§7](#7-daily-start-up-after-the-sandbox-idles). |
| **10 pre-created NetworkPolicies**, including `allow-same-namespace` | NetworkPolicies are additive: `allow-same-namespace` makes our restrictions useless until it's removed ([§9.4](#94-network-policies)) |
| **Ingress → Route conversion** | An Ingress with `tls:` but **no `secretName` is silently ignored**. Use the annotation `route.openshift.io/termination: edge` instead ([§11](#11-troubleshooting-and-lessons-learned)) |

Inspect them yourself:
```bash
kubectl describe quota
kubectl describe limitrange
kubectl get networkpolicy
kubectl get storageclass
```

---

## 6. Deploy from scratch (step by step)

> **Two ways to deploy:**
> - **Learning (this section):** apply one component at a time from `deploy/base/<component>`, so you see each piece work before the next.
> - **Everyday:** `kubectl apply -k deploy/overlays/openshift` deploys everything at once (then run the migration Job). See [§7](#7-daily-start-up-after-the-sandbox-idles).
>
> **Order matters:** secrets → databases → migrations → API → nginx → ingress → backup → network policies.
> Every `kubectl` command below also works with `oc`.
> **Always dry-run first:** `kubectl apply -k <folder> --dry-run=server`

```bash
git clone https://github.com/jyotirbhandari/k8s-bookstore-lab.git
cd k8s-bookstore-lab
```

### Step 1: Secrets (credentials for the databases)
**Concept:** a Secret keeps passwords out of the YAML that's in Git. Pods read them as environment variables. (Base64 is **not** encryption; Vault comes later.)
```bash
cp deploy/base/postgres/secret.example.yaml deploy/base/postgres/secret.yaml
cp deploy/base/mongo/secret.example.yaml    deploy/base/mongo/secret.yaml
# edit both files: replace CHANGE_ME with real passwords
git status        # secret.yaml must NOT appear (it's gitignored)

# Apply the secrets SEPARATELY: they are not part of any kustomization
kubectl apply -f deploy/base/postgres/secret.yaml
kubectl apply -f deploy/base/mongo/secret.yaml
# (local kind cluster: add  -n bookstore  after creating the namespace)
```
> ℹ️ **Why aren't the secrets in the kustomizations?** `secret.yaml` exists only on your machine (gitignored). If a kustomization listed it, anyone who clones the repo, **including Argo CD**, would fail with `secret.yaml: no such file or directory`, and the whole overlay would fail to build. So Git describes the app without secrets, and secrets are delivered separately: by hand now, by **Vault + External Secrets** later.
>
> **When do you need to apply them?** Only when they don't exist yet in a cluster: a new cluster, or after a teardown. They survive sandbox idling and `kubectl apply` (apply never deletes objects that disappear from your files; that's called *pruning*).
>
> **Test that the repo builds without local files** (simulates Argo CD; commit first, because clone copies committed files only):
> ```bash
> cd /tmp && rm -rf clone-test && git clone -q ~/tools/repos/k8s-bookstore-lab clone-test
> kubectl kustomize clone-test/deploy/overlays/openshift > /dev/null && echo "BUILD OK"
> kubectl kustomize clone-test/deploy/overlays/local     > /dev/null && echo "BUILD OK"
> rm -rf /tmp/clone-test
> ```

### Step 2: PostgreSQL (StatefulSet + PVC + headless Service)
**Concept:** a **StatefulSet** gives the database a stable name (`postgres-0`) and **its own disk** (PVC `data-postgres-0`) that survives pod restarts. A **headless Service** (`clusterIP: None`) gives it a DNS name: `postgres`.
```bash
kubectl apply -k deploy/base/postgres/ --dry-run=server
kubectl apply -k deploy/base/postgres/
kubectl get pvc,pods -l app=postgres -w     # PVC Pending → Bound once the pod starts (WaitForFirstConsumer)
```

### Step 3: MongoDB
Same pattern as Postgres; different image, port (27017) and data path (`/data/db`).
```bash
kubectl apply -k deploy/base/mongo/
kubectl get pods -l app=mongo -w            # wait for 1/1
kubectl exec mongo-0 -- id                  # random UID assigned by OpenShift
```

### Step 4: Migration Job (schema + seed data)
**Concept:** a **Job** runs to completion. It uses the **same API image** with a different command (`node src/migrate.js`). Exit code 0 = success, 1 = retry (up to `backoffLimit`). A `schema_migrations` table makes it **safe to re-run**.
```bash
kubectl apply -k deploy/base/migrate/
kubectl get pods -l app=db-migrate -w       # Completed
kubectl logs job/db-migrate                 # apply 001…, apply 002…, mongo indexes ensured
kubectl exec postgres-0 -- psql -d bookstore -c 'SELECT * FROM books;'
```

### Step 5: API (Deployment + Service + HPA)
**Concept:** the API reads DB credentials from Secrets (`secretKeyRef` renames `POSTGRESQL_USER` → `PGUSER`).
- **readinessProbe** `/api/readyz` (checks both DBs): failing → the pod gets no traffic.
- **livenessProbe** `/api/healthz`: failing → the container is restarted.
- **HPA** scales 2–5 pods at 60% of the CPU request. The Deployment has **no `replicas:` field**, because the HPA owns it.
```bash
kubectl apply -k deploy/base/api/
kubectl get pods -l app=api -w              # 0/1 → 1/1 once readyz passes
kubectl get hpa api                         # cpu: 4%/60%, REPLICAS 2
```

### Step 6: nginx + Ingress (public URL)
**Concept:** nginx serves `index.html` and forwards `/api/` to the `api` Service. The UBI nginx image loads extra config from `/opt/app-root/etc/nginx.default.d/*.conf`, so the proxy rule is mounted there from a ConfigMap. The **Ingress** is standard Kubernetes; OpenShift turns it into a Route.

The Ingress is **cluster-specific**, so it lives in the overlay, not the base.

⚠️ **Edit the host first:** `deploy/overlays/openshift/ingress.yaml` → `host: bookstore-<your-namespace>.apps.<your-cluster-domain>` (find your domain in the console URL).
```bash
kubectl apply -k deploy/base/nginx/                 # nginx Deployment, Service, ConfigMaps
kubectl apply -k deploy/overlays/openshift/         # adds the Ingress (everything else is unchanged)
kubectl get ingress bookstore
oc get route                                # auto-created route, TERMINATION: edge
```
Open `https://bookstore-<namespace>.apps.<cluster-domain>`. You should see the Bookstore with 3 books.

### Step 7: Backups (PVC + CronJob)
**Concept:** a **CronJob** creates a Job on a schedule (`0 2 * * *` = 02:00 **UTC**). It runs `pg_dump` (same major version as the server) into a **separate PVC**.
```bash
kubectl apply -k deploy/base/backup/
kubectl get cronjob pg-backup
```
Test it right away (see [§9.2](#92-backups-and-restore)).

### Step 8: Network policies
**Concept:** NetworkPolicies are a firewall for pods, based on labels. **Allows add up; there's no "deny" rule.** `default-deny-ingress` selects all pods and allows nothing, and the `allow-*` policies open only what's needed.
```bash
kubectl apply -k deploy/base/policies/ --dry-run=server
kubectl apply -k deploy/base/policies/
```
In the **sandbox**, you must also remove `allow-same-namespace`, or nothing is restricted. Follow [§9.4](#94-network-policies) (save a backup first, **after** applying our policies).

---

## 7. Daily start-up (after the sandbox idles)

The sandbox scales workloads to 0 after ~12h. Data (PVCs) is safe. Re-applying the overlay restores everything:
```bash
cd k8s-bookstore-lab
kubectl get deploy,sts,pods,pvc                           # what's there?
kubectl diff -k deploy/overlays/openshift                 # what would change?

kubectl apply -k deploy/overlays/openshift                # everything except the migration Job
kubectl get pods -l 'app in (postgres,mongo)' -w          # wait for 1/1 on both DBs

kubectl delete job db-migrate --ignore-not-found          # a Job can't be re-applied
kubectl apply -k deploy/base/migrate/
kubectl logs -f job/db-migrate                            # expect "skip" lines

kubectl get pods                                          # everything 1/1
```
**Why is it OK to start everything at once?** If the API starts before the DBs, `/api/readyz` fails and its pods stay `0/1` (not ready, but not broken). They become ready on their own once the DBs are up. The **migration Job** is the exception: run it after the DBs are ready. (Later, Argo CD sync waves/hooks will handle this ordering automatically.)

---

## 8. Verify everything

```bash
kubectl get pods,svc,ingress,hpa,cronjob,pvc,networkpolicy
kubectl top pods                                          # needs metrics (built into OpenShift)

# API directly (bypasses nginx): Ctrl+C to stop the port-forward
kubectl port-forward svc/api 8080:8080 &
curl -s localhost:8080/api/readyz                         # {"status":"ready"}
curl -s localhost:8080/api/books
curl -s -X POST localhost:8080/api/books/1/reviews -H 'Content-Type: application/json' \
     -d '{"rating":5,"comment":"Great"}'
curl -s localhost:8080/api/books/1/reviews

# Through the public URL (load-balanced across API pods)
URL=https://bookstore-<namespace>.apps.<cluster-domain>
for i in 1 2 3 4 5 6; do curl -s $URL/api/info; echo; done   # pod name varies
```
> Note: `port-forward` sticks to **one** pod; use the public URL to see load balancing.

---

## 9. Operations runbook

### 9.1 Migrations
```bash
kubectl delete job db-migrate
kubectl apply -k deploy/base/migrate/
kubectl logs job/db-migrate          # already-applied files print "skip"
kubectl exec postgres-0 -- psql -d bookstore -c 'SELECT * FROM schema_migrations;'
```
- To add a migration: create `app/api/migrations/003_<name>.sql` → push (CI builds a new image) → update the image tag in `deploy/base/migrate/job.yaml` and `deploy/base/api/deployment.yaml` → run the Job.
- Each file runs in **one transaction**: a failure rolls back the whole file and isn't recorded, so it's retried next time.

### 9.2 Backups and restore
**Take a backup now** (same template as the nightly run):
```bash
kubectl create job pg-backup-manual-$(date +%s) --from=cronjob/pg-backup
kubectl get pods -l app=pg-backup -w
kubectl logs job/<job-name>          # "backup written: /backups/bookstore-YYYYMMDD-HHMMSS.sql"
```
Backups older than 7 days are deleted automatically by the CronJob script.

**Restore (disaster drill)**
```bash
# 1. (drill only) simulate an accident
kubectl exec postgres-0 -- psql -d bookstore -c 'DROP TABLE books;'

# 2. set BACKUP_FILE in deploy/base/backup/restore-job.yaml to the file from the backup logs
# 3. run the restore: applied with -f because it's NOT part of the kustomization
kubectl apply -f deploy/base/backup/restore-job.yaml
kubectl logs -f job/pg-restore       # "restore complete"
kubectl exec postgres-0 -- psql -d bookstore -c 'SELECT id, title FROM books;'

# 4. clean up
kubectl delete job pg-restore
```
Why the restore works: backups are taken with `pg_dump --clean --if-exists` (drop + recreate). The restore uses `psql -v ON_ERROR_STOP=1` (fail loudly), `backoffLimit: 0` (a human decides about retries) and mounts the backups `readOnly`.

> ⚠️ Re-running migrations does **not** fix a dropped table: `schema_migrations` still says 001/002 were applied. That's exactly why backups exist.

**Pause or resume the nightly schedule**
```bash
kubectl patch cronjob pg-backup -p '{"spec":{"suspend":true}}'
kubectl patch cronjob pg-backup -p '{"spec":{"suspend":false}}'
```

### 9.3 Autoscaling (HPA)
```bash
kubectl get hpa api -w                                     # tab 1
kubectl get pods -l app=api -w                             # tab 2
kubectl run load --image=registry.access.redhat.com/ubi9/ubi-minimal --restart=Never \
  --command -- /bin/sh -c 'for i in 1 2 3 4; do (while true; do curl -s -o /dev/null http://api:8080/api/books; done) & done; wait'
# watch it scale up, then:
kubectl delete pod load                                    # scale-down follows after ~5 minutes
kubectl get hpa api -o yaml | grep -A20 behavior           # the defaults: scaleUp 0s, scaleDown 300s windows
```
The HPA percentage is relative to the **request** (API request = 50m, so 60% = 30m).

### 9.4 Network policies
**Test connectivity** (bash's `/dev/tcp`, no extra tools needed):
```bash
t() { kubectl exec deploy/$1 -- bash -c "timeout 3 bash -c '</dev/tcp/$2/$3' && echo '$1 -> $2:$3 OPEN' || echo '$1 -> $2:$3 BLOCKED'"; }
t nginx postgres 5432     # expected: BLOCKED
t nginx mongo 27017       # expected: BLOCKED
t api   postgres 5432     # expected: OPEN
t api   mongo 27017       # expected: OPEN
```

**Remove the sandbox's `allow-same-namespace`** (only after our policies are applied):
```bash
mkdir -p ~/k8s-bookstore-lab-backups
kubectl get networkpolicy allow-same-namespace -o yaml > ~/k8s-bookstore-lab-backups/allow-same-namespace.backup.yaml
kubectl delete networkpolicy allow-same-namespace
# re-run the tests above + refresh the website
```

**Restore it** (undo):
```bash
kubectl apply -f ~/k8s-bookstore-lab-backups/allow-same-namespace.backup.yaml
```
> Keep the backup **outside** the repo (or add `*.backup.yaml` to `.gitignore`). It's sandbox-specific.

**Remove our policies** (everything back to open):
```bash
kubectl delete -k deploy/base/policies/
```

**Allowed traffic**

| Destination | Allowed sources | Port |
|---|---|---|
| nginx | OpenShift router (sandbox policy `allow-from-openshift-ingress`) | 8080 |
| api | `app=nginx` | 8080 |
| postgres | `app in (api, db-migrate, pg-backup, pg-restore)` | 5432 |
| mongo | `app in (api, db-migrate)` (least privilege) | 27017 |

### 9.5 Rollouts and rollbacks
```bash
kubectl rollout status deployment/api
kubectl rollout history deployment/api
kubectl rollout undo deployment/api --to-revision=<n>   # always name a revision: "previous" may be the broken one
```

---

## 10. CI/CD: building the API image

`.github/workflows/build-api.yml` runs on every push to `main` that changes `app/api/**` (or via **Run workflow** in the Actions tab):
1. Checkout → **QEMU** → Buildx → log in to GHCR with the built-in `GITHUB_TOKEN` (`permissions: packages: write`; no secrets to manage)
2. Tags: `sha-<short-commit>` (immutable, used in the YAML) + `latest`
3. **Multi-arch:** `linux/amd64` (sandbox / x86 nodes) + `linux/arm64` (kind on Apple Silicon). One tag points to a **manifest list**, and each cluster pulls the build that matches its nodes, so the YAML is the same everywhere.

**Build time:** about 37s for amd64 only → about 1m42s with arm64. The arm64 half is **emulated by QEMU** on GitHub's x86 runner. That's fine here (pure-JavaScript dependencies). Apps with native modules (bcrypt, sharp…) can take far longer under emulation; teams then build each architecture on native runners (e.g. `ubuntu-24.04-arm`) and merge the manifests.

Check an image without pulling it:
```bash
oc image info ghcr.io/jyotirbhandari/bookstore-api:sha-<commit> --filter-by-os=linux/amd64
```
- Without `--filter-by-os` you see the manifest list: `linux/amd64`, `linux/arm64`, and `unknown/unknown`.
- `unknown/unknown` = a **build provenance attestation** (one per architecture), not an image.
- Check that a base image supports your architectures **before** adding them to `platforms` (e.g. `oc image info registry.access.redhat.com/ubi9/nodejs-24` lists `linux/arm64/v8`).
- The package is public because it's linked to the public repo (inherited access).

**Deploying a new version:**
- **OpenShift:** the tag is still set in `deploy/base/api/deployment.yaml` and `deploy/base/migrate/job.yaml`. Update both → `kubectl apply -k deploy/overlays/openshift`.
- **Local:** the tag is set once in `deploy/overlays/local/kustomization.yaml` → `images:` → `newTag`.
- (Argo CD will automate this later.)

> ⚠️ **Known gap:** `migrate/` isn't part of the base kustomization, so an overlay's `images:` and `namespace:` don't reach the migration Job. It's handled when we run it locally (Stage 1).

> ℹ️ First multi-arch image: `sha-b41a021`. The sandbox YAML still uses `sha-4b616d7` (amd64-only), which works there because sandbox nodes are amd64.

---

## 11. Troubleshooting and lessons learned

Real problems we hit while building this, and how we found them.

| Symptom | Cause | How we found it | Fix |
|---|---|---|---|
| `ImagePullBackOff` | Typo in the image name (`redhat/com` instead of `redhat.com`) | `kubectl describe pod` → `Image:` + Events | Fix the name (`kubectl set image` or edit the YAML) |
| `CrashLoopBackOff`, logs print "This is a S2I … base image" | `ubi9/nginx-*` is an S2I **builder** image; its default command prints usage and exits | `kubectl logs <pod>` | `command: ["nginx", "-g", "daemon off;"]` |
| Deployment stuck at `READY 1/2`, no pod errors | **Quota exceeded**: the ReplicaSet couldn't create the pod | `kubectl describe rs -l app=<x>` / `kubectl get events \| grep quota` | Lower the requests or the replicas |
| `no matches for kind "Kustomization"` | Used `-f` on a folder with `kustomization.yaml` | Error text | Use **`-k`** for folders with a kustomization |
| Secret applied twice | `-f folder/` picks up `secret.example.yaml` too | Dry-run output | Use `-k` (only listed files) |
| PVC stays `Pending` | StorageClass `WaitForFirstConsumer` (EBS is zonal) | `kubectl describe pvc` | Normal; it binds when a pod uses it |
| API pods `0/1 Running` | readinessProbe failing (DBs not reachable yet) | `kubectl describe pod` → Events | Start the DBs first; it recovers by itself |
| `pg_dump: permission denied for table test` | The table was created by hand as the **postgres superuser** (via `kubectl exec psql`) | Job logs + `\dt` Owner column | Drop it or `ALTER TABLE … OWNER TO bookstore`. Make schema changes via migrations only. |
| Ingress created, **no Route**, no events, "Application is not available" | `tls:` without `secretName` → the sandbox's Ingress-to-Route conversion ignores it | `oc get route` empty; removed one thing at a time | Remove `tls:`, add the annotation `route.openshift.io/termination: edge` |
| API dropped to 1 pod briefly when adding the HPA | Removing `replicas:` from the YAML → apply deleted the field → default 1 → HPA scaled back to 2 | `kubectl get pods` | Expected; in production use `kubectl apply edit-last-applied` first |
| NetworkPolicy has no effect | The sandbox's `allow-same-namespace` (policies add up) | `kubectl get networkpolicy` | Remove it ([§9.4](#94-network-policies)) |
| Port-forward always hits the same pod | `port-forward svc/x` picks one pod | `/api/info` | Test load balancing via the public URL |
| Fresh clone: `accumulating resources … secret.yaml: no such file or directory` | A kustomization listed a gitignored file | Clone the repo to `/tmp` and run `kubectl kustomize` | Remove secrets from kustomizations; apply them separately |
| Clone test still fails after fixing | The fix wasn't **committed**; `git clone` copies committed files only | `git status` shows ` M …kustomization.yaml` | Commit, then re-test |
| Pod `Completed` + restarts with empty logs | `server.js` was missing `app.listen()` (file truncated) | Code review before the build | Keep files complete; `node --check` |
| `helm install` Calico: `no matches for kind "Installation" … ensure CRDs are installed first` | Since Calico v3.32 the CRDs are **not** in the `tigera-operator` chart | `helm show crds … \| grep -c CustomResourceDefinition` → 0; chart README | Apply the `crd.projectcalico.org.v1` chart first (`helm template … \| kubectl apply --server-side -f -`) |
| Traefik chart: `at '/service': additional properties 'type' not allowed` | Chart 43 moved the Service type to `service.spec.type`; its values **schema** rejects unknown keys | `helm install … --dry-run=server`; `helm show values … \| grep -n -B6 'type: LoadBalancer'` | `service: { spec: { type: ClusterIP } }` |
| `zsh: no such file or directory: VERSION` | A `<VERSION>` placeholder was pasted; zsh reads `<` as input redirection | Error text | Put the real chart version |
| `bookstore.localhost` **hangs**, then `504 Gateway Timeout` from Traefik | `default-deny-ingress` blocks Traefik → nginx (Calico silently drops). On the sandbox, OpenShift's own `allow-from-openshift-ingress` hid this | `curl -v -m 40` → `Connected` + 504 after ~30s; port-forward works (bypasses policies) | `allow-ingress-to-nginx` in the overlay (from the ingress controller's namespace) |
| Fresh cluster: API `CrashLoopBackOff`, then fine after ~2 min | `server.js` exits if Mongo isn't reachable within 3s at start-up; all pods start together on a new cluster | `kubectl logs deploy/api --previous` | Self-heals once Mongo is up. Better: retry in the app, or an initContainer |
| Migration Job on kind: `exec format error` (expected if not fixed) | `base/migrate` has the amd64-only tag; `migrate/` isn't in the overlay, so `images:` doesn't reach it | `kubectl kustomize deploy/overlays/local \| grep image:` (Job missing) | `deploy/overlays/local/migrate/` with its own `images:` |
| `jq '.data.data \| keys, .data.metadata.version'` prints `null` for the version | jq precedence: the comma runs **inside** `.data.data` | Output | Use brackets: `jq '(.data.data \| keys), .data.metadata.version'` |
| `No value found at secret/data/bookstore/mongo` | The pipe was stopped before `vault kv put` (and the values were printed on screen) | `vault kv get` | Run the **whole** pipe: get → jq → `kubectl exec -i … vault kv put … -` |
| A script never ends / repeats itself | The "run it" line was pasted **into** the script (it called itself) | `tail` the file | Keep terminal commands out of script files |
| `secret/` missing in a real Vault | Only **dev mode** mounts KV at `secret/` automatically | `vault secrets list` | `vault secrets enable -path=secret kv-v2` |
| Pod `CreateContainerConfigError` | The Secret referenced by `secretKeyRef` doesn't exist (e.g. between deleting the manual Secret and ESO creating it) | `kubectl describe pod` → Events | Create the Secret / wait for ESO; the kubelet retries by itself |
| `kubectl kustomize` renders fine but `apply` fails (`apiVersion not set`, a boolean like `fals`) | Kustomize only rearranges YAML; it does **not** validate against Kubernetes rules | `kubectl apply -k … --dry-run=server` | Always dry-run against the API server before applying |
| Re-applying the migration Job: `field is immutable` | A Job's pod template can't change after creation | Dry-run error | `kubectl delete job db-migrate` → apply again (migrations are idempotent → "skip") |
| Istio Helm repo's newest chart is 1.30.x while `istioctl` (brew) is 1.32.0 | The **old** repo URL `istio-release.storage.googleapis.com/charts` no longer gets new releases. 1.30 doesn't even support Kubernetes 1.37 | Compare `helm search repo istio/istiod` with `istioctl version --remote=false`; Istio's supported-releases table | `helm repo add istio https://blob.istio.io/istio-release/charts` |
| `Upgrade Required` (HTTP 426) after adding sidecars | nginx `proxy_pass` uses **HTTP/1.0** by default; nginx's Envoy sidecar rejects HTTP/1.0 | curl body; worked before Istio | `proxy_http_version 1.1;` + `proxy_set_header Connection "";` in `configmap-proxy.yaml` (base), restart nginx |
| API exits with `getaddrinfo ENOTFOUND mongo` | `mongo` is a **headless** Service: DNS only returns **Ready** pods; mongo was restarting at the same time | `kubectl logs deploy/api -c api --previous` | Self-heals when Mongo is Ready. Restart DBs first, then the API |
| A fix "doesn't work" right after `rollout restart` | The **old** pod still serves until the new one is Ready | `kubectl rollout status` | Wait for the rollout, then test. Check the file inside the pod with `kubectl exec … -c nginx` |
| `kubectl logs/exec` on a `2/2` pod picks the wrong container | Two containers: app + `istio-proxy` | Hint in the output | Add `-c <container>` |
| Istio gateway: `curl` → `000` (connection refused) | Envoy only opens ports that a `Gateway` resource asks for (Traefik always listens → 404) | `kubectl get gateway -A` | Create the `Gateway` + `VirtualService` |
| Objects from an overlay-on-overlay land in the wrong namespace | `namespace:` in `../local` only applies to what **local** includes; new files in `local-istio` had none | Render: no `namespace:` line | `namespace: bookstore` in `local-istio/kustomization.yaml` too |
| A resource removed from the overlay (`$patch: delete`) still exists | `kubectl apply` never deletes (no **pruning**) | `kubectl get ingress` | Delete by hand; Argo CD can prune automatically |
| `istio/gateway` chart: no hostPort option, Service `LoadBalancer` stays `<pending>` on kind | kind has no load balancer; the chart targets clouds | `helm show values … \| grep -i hostport` (empty) | Manual gateway YAML with hostPort (`platform/istio/ingress-gateway/`) |
| After `PeerAuthentication STRICT`: home page 200 but `/api/books` **503**; nginx sidecar log: `UC … PassthroughCluster … allow_any` | nginx sent `Host: bookstore.localhost` to the api. Envoy's outbound routing matches on Host, found no mesh service, used **PassthroughCluster** (plain text, no mTLS) → the STRICT api sidecar reset it. PERMISSIVE had hidden this | `kubectl logs <nginx-pod> -c istio-proxy \| grep api/books` | Remove `proxy_set_header Host $host;` (nginx then sends `Host: api:8080`); keep the original host in `X-Forwarded-Host` |
| A pod copying another app's label (`app: nginx`) | NetworkPolicy lets it in; it is listed in the Service's EndpointSlices (with `ports: null` if it lacks the named port → no traffic); `kubectl logs deploy/nginx` may pick it | `kubectl get endpointslices …`; "Found 2 pods" | Identity, not labels: STRICT mTLS + AuthorizationPolicy by ServiceAccount |
| Prometheus targets for `bookstore` pods DOWN (`context deadline exceeded`) | `default-deny-ingress` blocks Prometheus (istio-system) → sidecar agent :15020 (AuthorizationPolicy does NOT apply to 15020) | Prometheus UI → Status → Targets | NetworkPolicy `allow-prometheus-scrape` (from istio-system, port 15020) in `overlays/local-istio` |
| Kiali `KIA0106 Service Account not found for this principal` on postgres/mongo AuthorizationPolicies | Kiali only knows SAs of workloads it sees running; `db-migrate`/`pg-backup` are Job-only SAs | `kubectl get sa db-migrate pg-backup -n bookstore`; `istioctl analyze` shows no issue | False positive; keep the principals (removing them breaks migrations/backups). Proof: `kubectl create job pg-backup-manual --from=cronjob/pg-backup` completes |
| `istioctl analyze`: `IST0118` port name doesn't follow Istio convention | Istio picks the protocol from the port name prefix or `appProtocol`; otherwise it sniffs | `istioctl analyze -n bookstore` | `appProtocol: tcp` on the postgres/mongo Service ports |
| `IST0103` pod missing the Istio proxy | Pod created before injection was enabled (e.g. old Completed Job pods) | `istioctl analyze` | Delete / recreate the pod |
| Argo CD `OutOfSync` forever on HTTPRoute `api` although sync "Succeeded"; live route unchanged | `RespectIgnoreDifferences` with an ignore path inside `.spec.rules[]` keeps the live list when its structure changes; server defaults (`matches`, `group`, `kind`) then differ from Git | `kubectl get application bookstore -n argocd -o jsonpath='{range .status.resources[?(@.status=="OutOfSync")]}{.kind}/{.name}{"\\n"}{end}'`; Argo CD UI → DIFF | `kubectl apply -n bookstore -f <git file>` once; write server defaults explicitly in Git |
| Gateway API `Gateway` PROGRAMMED `False`, generated pod Pending | The generated pod can't start (here: hostPort 80 still held by the old gateway); or no address on kind if the Service stays `LoadBalancer` | `kubectl get pods -n istio-ingress -o wide`; `kubectl describe pod` | Free the port / set `service: spec: type: ClusterIP` in the `parametersRef` ConfigMap |
| Ingress gateway restart hangs: new pod `Pending` forever, old pod keeps running (found 161 min later) | Gateway uses hostPort 80/443 on the only `ingress-ready` node; a default rolling update starts the new pod first, but the ports are still held by the old one. No error, just Pending | `kubectl get pods -n istio-ingress -o wide` | `strategy.rollingUpdate: {maxSurge: 0, maxUnavailable: 1}` in `platform/istio/ingress-gateway/deployment.yaml` (old pod stops first, short gap) |
| Whole site 503 right after `helm upgrade istiod` with `profile: ambient`; gateway log `URX,UC upstream_reset_before_response_started{connection_termination}`, nothing in nginx's sidecar log; api→DB still fine | The (26h-old, stuck) gateway proxy started before the profile change; the new istiod sent it an nginx endpoint without `tlsMode: istio` → the gateway sent plain text → nginx STRICT cut it. Best explanation (proxy bootstrap metadata vs new control-plane config), not fully proven | `istioctl proxy-config endpoint <gw-pod> -n istio-ingress --cluster "outbound\|8080\|\|nginx.bookstore.svc.cluster.local" -o json \| grep tlsMode` (missing) | Restart the gateway (fresh proxy from the new istiod) → 200. Rule: after changing istiod's profile/mesh config, restart the proxies |
| `istio-cni-node` CrashLoopBackOff on one node, exits after 1s; log `couldn't initialize inotify: too many open files` | All kind nodes share the Colima VM kernel; `fs.inotify.max_user_instances` is 128 and the control-plane node runs the most file watchers | `docker exec bookstore-control-plane sh -c 'crictl logs --tail 40 $(crictl ps -a --name install-cni -q \| head -1)'`; `colima ssh -- sysctl fs.inotify.max_user_instances` | `colima ssh -- sudo sysctl -w fs.inotify.max_user_instances=512`, delete the pod; persist via `provision: [{mode: system, script: sysctl -w fs.inotify.max_user_instances=512}]` in `~/.colima/default/colima.yaml`. A Helm `--wait` interrupted with Ctrl+C leaves the release `failed` → `helm upgrade` with the same values |
| Mac slept for days: site 503, Argo CD `bookstore` **Degraded**, `pg-backup` Job Failed with `pg_dump: … server closed the connection unexpectedly` | Ambient certificates (ztunnel/waypoint/edge, 24h) expired. The TCP connection opens and ztunnel then cuts it (mTLS fails). Argo CD marks the app Degraded because the CronJob's **last Job** failed | Postgres pod never restarted; error is "closed", not "refused" (server down) or a timeout (NetworkPolicy) | §21.1 restarts (ztunnel, api-waypoint, edge-istio), then `kubectl create job pg-backup-manual-<date> --from=cronjob/pg-backup` and delete the failed Job → Healthy at once |
| After `colima stop/start`: whole site 503, edge log `10.244.x.x:15008 … Connection refused`, api CrashLoop, pg-backup Error | Node restart starts app pods, istio-cni and ztunnel simultaneously; pods created before istio-cni/ztunnel were ready get no in-pod ztunnel listener (not enrolled in ambient) | `istioctl ztunnel-config workloads --node bookstore-worker` → protocol `TCP` instead of `HBONE` | Recreate the bookstore pods once istio-cni/ztunnel are Running (§21.1) |
| `colima start`: `config load failed … did not find expected key` / `mapping key "provision" already defined`, then `Resize instance colima's disk from 100GiB to 60GiB … Shrinking is currently unavailable` | A YAML error makes Colima **rewrite `~/.colima/default/colima.yaml` with defaults**; for an existing VM Colima also keeps a saved copy `~/.colima/_lima/colima/colima.yaml` whose `disk: 60` was smaller than the real 100 GiB disk | `python3 -c "import yaml; yaml.safe_load(open('$HOME/.colima/default/colima.yaml'))"`; `grep ^disk ~/.colima/_lima/colima/colima.yaml`; `ls -l ~/.colima/_lima/colima/diffdisk` | Edit with exact commands (perl replace of `provision: []`), validate with python, fix `disk` in the saved copy, `colima start --cpu 6 --memory 11 --disk 100`. Disks only grow |
| First Argo CD sync of `platform/istio/edge-gateway` (adopting the hand-applied Gateway) restarted `edge-istio` (new pod hash) although the DIFF showed only the tracking annotation | Istio copies the **Gateway's** labels/annotations into the Deployment and pod template it generates; the new `argocd.argoproj.io/tracking-id` annotation changed the pod template. Argo CD does not adopt the generated Deployment (the id names the Gateway), so it is a one-time effect | `kubectl get deploy edge-istio -n istio-ingress -o jsonpath='{.spec.template.metadata.annotations}'` shows the tracking-id; the app's resource list has only Namespace/ConfigMap/Gateway | Expect a few seconds of downtime (maxSurge 0) on first adoption; on a fresh cluster the Gateway is born with the annotation, so no restart |
| After the Mac slept overnight: api pods `CrashLoopBackOff` / not Ready, `MongoNetworkError: read ECONNRESET`; client sidecar log `UF,URX … CERTIFICATE_VERIFY_FAILED … certificate has expired` | A pod's Istio workload certificate (24h) wasn't renewed in time: the agent's renewal timer doesn't advance while the Colima VM is suspended, but expiry is wall-clock time. Every NEW mTLS connection to that pod fails | `istioctl proxy-config secret <pod> -n bookstore` (NOT AFTER in the past); `kubectl logs <client-pod> -c istio-proxy \| grep <port>` | Restart the affected (old) pods: `kubectl rollout restart statefulset/mongo statefulset/postgres deployment/nginx -n bookstore` + the ingress gateway. Daily start: restart pods older than ~24h |
| kind nodes `NotReady`, CoreDNS `Pending` | No CNI yet (`disableDefaultCNI: true`) | `kubectl describe node` → `cni plugin not initialized` | Expected until Calico is running |
| `docker.io` pull fails with `toomanyrequests` | Docker Hub anonymous rate limit | Events | Use `mirror.gcr.io/library/<image>` |

**General debugging order:** `get` → `describe` (Events!) → `logs` / `logs --previous` → `get events --sort-by=.lastTimestamp` → `exec` into the pod.

---

## 12. Concepts cheat sheet

| Object | One-line purpose | In this repo |
|---|---|---|
| Pod | Smallest unit: one or more containers sharing a network | Created by the controllers below |
| Deployment → ReplicaSet → Pod | Stateless apps; rolling updates; rollback via old ReplicaSets | `api`, `nginx` |
| StatefulSet | Stable names + one PVC per pod; ordered startup | `postgres`, `mongo` |
| Job / CronJob | Run to completion / on a schedule | `db-migrate`, `pg-backup`, `pg-restore` |
| Service (ClusterIP) | Stable virtual IP + DNS name, load-balances by label | `api`, `nginx` |
| Service (headless) | DNS → pod IP directly | `postgres`, `mongo` |
| Ingress / Route | HTTP(S) from outside → Service | `bookstore` (Ingress → auto Route) |
| ConfigMap / Secret | Config / credentials outside the image | nginx files / DB passwords |
| PVC / StorageClass | Persistent disk request / how disks are created | `data-postgres-0`, `pg-backups` / `gp3` |
| HPA | Scale replicas on metrics | `api` 2–5 |
| NetworkPolicy | Pod firewall (L3/L4, label-based, additive) | `deploy/base/policies/` |
| ResourceQuota / LimitRange | Namespace budget / per-pod defaults | Set by the sandbox |
| requests vs limits | Guaranteed (scheduling, quota, HPA %) vs maximum (CPU throttled, memory OOMKilled) | All pods |
| QoS class | Guaranteed (req = lim) > Burstable > BestEffort (evicted first) | `api` = Burstable |
| Probes | readiness = traffic on/off, liveness = restart | `api`, `nginx`, DBs |

---

## 13. kubectl vs oc

`oc` includes every `kubectl` command. Both use `~/.kube/config`.

| Task | kubectl | oc |
|---|---|---|
| Log in | (kubeconfig set up beforehand) | `oc login --token=… --server=…` |
| Switch namespace | `kubectl config set-context --current --namespace=x` | `oc project x` |
| Routes | `kubectl get routes` (works on OpenShift) | `oc get route`, `oc expose service x` |
| Inspect a remote image | none | `oc image info <image> --filter-by-os=linux/amd64` |
| Pod metrics | `kubectl top pods` | `oc adm top pods` |
| Builds (OpenShift only) | none | `oc new-app`, `oc start-build`, `oc logs -f bc/x` |

---

## 14. Roadmap

**OpenShift sandbox**
- [x] Pods, Deployments, rollouts/rollbacks, quotas, LimitRange, QoS
- [x] PostgreSQL + MongoDB StatefulSets with PVCs
- [x] Node.js API, GitHub Actions → GHCR
- [x] Migration Job (idempotent)
- [x] API Deployment with probes
- [x] nginx reverse proxy + Ingress (→ Route, edge TLS)
- [x] Backup CronJob + restore drill
- [x] HPA
- [x] NetworkPolicies (incl. removing the sandbox's `allow-same-namespace`)

**Before going local**
- [x] Multi-arch image (`linux/amd64` + `linux/arm64`), first tag `sha-b41a021`
- [x] Kustomize `base/` + `overlays/{openshift,local}` (verified with `kubectl diff`: exit 0)
- [x] Secrets out of `kustomization.yaml` (fresh-clone build test: BUILD OK for both overlays)

**Local cluster (Colima + kind)**
- [x] Stage 1: kind (multi-node) + **Calico** + metrics-server + ingress + Bookstore
  - [x] kind cluster `bookstore` (2 nodes, Kubernetes v1.37) on Colima
  - [x] Calico v3.33.1 (Tigera operator); nodes Ready
  - [x] metrics-server 3.14.0 (`kubectl top` works)
  - [x] Traefik 43.0.0 (ingress controller; ingress-nginx is retired)
  - [x] Bookstore via `deploy/overlays/local` → http://bookstore.localhost (books from local Postgres)
- [x] Stage 2: **Istio sidecar mode** (Calico stays) (tag `stage2-sidecar-final`)
  - [x] 2a concepts: istiod, Envoy sidecars, injection, CRDs, Linux namespaces vs K8s namespaces
  - [x] 2b install Istio 1.32.0 (Helm: base → istiod; istioctl 1.32.0 for debugging); gateway comes in 2d (Traefik holds ports 80/443 until then)
  - [x] 2c sidecar injection on `bookstore` → pods 2/2 (`overlays/local-istio`)
  - [x] 2d Istio ingress gateway replaces Traefik (manual gateway YAML + Gateway/VirtualService + policy patch)
  - [x] 2e security: STRICT mTLS (nginx Host-header fix) + AuthorizationPolicy by ServiceAccount (allow-nothing baseline, L7 rule on api)
  - [x] 2f observability: Prometheus, Kiali, Grafana (tracing later: needs header propagation in the API)
  - [ ] Later: admission policy (ValidatingAdmissionPolicy) "app ServiceAccounts only via Deployment/StatefulSet/Job" + RBAC/GitOps (Stage 2.5)
  - [x] 2g-1..3 v2 + DestinationRule, canary weights, blue-green + header routing
  - [x] 2g-4 fault injection (abort, delay), timeouts, retries
  - [x] 2g-5 outlier detection (FAIL_RATE bad release) → **Stage 2 core done**
  - [ ] 2h optional: gateway TLS, egress/ServiceEntry, Gateway API in sidecar mode, Istio CNI, revision upgrades; tracing (header propagation)
- [x] Stage 2.5: **GitOps + progressive delivery**
  - [x] Argo CD 3.6.3: root app-of-apps, AppProject bookstore, bookstore app (auto-sync, self-heal)
  - [x] Argo Rollouts 1.10.2: `Rollout` replaces the api Deployments; Git-driven canary (manual promote), Prometheus analysis → auto-promote (3.0) and auto-abort (4.0 FAIL_RATE) + `git revert`
  - [x] 2.5g blue-green with Rollouts (preview Service + header routing, manual promote)
  - [x] platform AppProject (Stage 4a)
  - [ ] Extras: migrate PreSync hook, admission policy + RBAC, blue-green prePromotionAnalysis
- [x] Stage 3: **Istio ambient mode** (sidecar → ztunnel + waypoint); Gateway API `HTTPRoute`; Argo Rollouts via its Gateway API plugin (§22; tags `stage3-*`)
- [x] Stage 4: **Cilium** (eBPF) + Hubble, by **cluster blue-green** (§23–24; tag `stage4-cilium`)
  - [x] 4a whole platform in Argo CD (sync waves, adoption without restarts, `platform` project)
  - [x] 4b concepts + benchmark baseline (`benchmarks/`)
  - [x] 4c Colima 11 GiB, cluster `bookstore2` (no kube-proxy), Cilium 1.20.5 (Istio-compatible values)
  - [x] 4d bootstrap from Git (Argo CD + root app; new Vault init; same passwords)
  - [x] 4e write freeze (Istio DENY) + Postgres/Mongo migration (identical data)
  - [x] 4f LB container in front, cut-over (~1–3 s gap), writes on the new cluster, Cilium benchmark
  - [x] 4g Hubble vs Kiali (NetworkPolicy drop vs ztunnel AuthZ), old cluster deleted
  - [ ] Optional: health-gated waves + `retry` in Applications, CiliumNetworkPolicy (L7/DNS) demo, restrict 15008 by source
- [ ] Stage 5: **Crossplane** with the official AWS Emulator as the "cloud" (§25)
  - [x] 5a Crossplane 2.5.0 via Argo CD (wave -1, `defaultActivations: []`); platform AppProject moved to wave -3
  - [x] 5b XRD `Database` (v2, namespaced) + Composition `database-local` → in-cluster Postgres (go-templating); drift self-heal; immutable-field test
  - [x] 5c AWS Emulator on the kind network (`--auth off`) + `aws-endpoint` HTTP adapter (cert only valid for localhost); signed AWS CLI call from a pod works
  - [x] 5d ESO second ClusterSecretStore `aws-secrets-manager` → emulator (Vault stays for the live bookstore); ExternalSecret + rotation test
  - [x] 5e AWS provider family + ProviderConfig → emulator; own MRAP; first managed resource (`rds-test`)
  - [x] 5f Composition `database-aws` → RDS (managed password) + composed ExternalSecret; login proven
  - [x] 5g drift / deletion without `Delete` permission + adoption / emulator-restart demos → **STAGE 5 COMPLETE**
- [ ] Next (JD gaps): Loki + OpenTelemetry tracing + SLO alerting; Trivy/cosign/Kyverno/kube-bench; Terraform + Ansible; multi-cluster mesh; cluster ops (PDBs, quotas/RBAC, upgrades); Kafka (Strimzi)
- [x] Vault (Community Edition 2.0.4, standalone) + External Secrets Operator 2.15.0 on kind: app Secrets now come from Vault
- [x] Dedicated ServiceAccount per component (`api`, `nginx`, `postgres`, `mongo`, `db-migrate`, `pg-backup`) + `automountServiceAccountToken: false`

---

## 15. Teardown

```bash
kubectl delete -k deploy/base/migrate/ --ignore-not-found   # the Job isn't part of the overlay
kubectl delete -k deploy/overlays/openshift                 # everything else (incl. the Ingress)
kubectl delete secret postgres-credentials mongo-credentials  # secrets are not part of the overlay

# StatefulSet PVCs are NOT deleted automatically (on purpose: data safety).
kubectl get pvc
kubectl delete pvc data-postgres-0 data-mongo-0       # ⚠️ permanently deletes the data (ReclaimPolicy: Delete)
```
To restore the sandbox's default network behaviour, re-apply `allow-same-namespace` ([§9.4](#94-network-policies)).

---

## 16. Local cluster: Colima + kind + Calico

**Layers:** Mac → **Colima** VM (Linux, Docker engine) → **kind** "nodes" (Docker containers running kubeadm-built Kubernetes, containerd inside) → your pods.

| Tool | Role |
|---|---|
| Colima | The Linux machine (6 CPU / 8 GiB used here; k3s **off**) |
| kind | Builds a multi-node, upstream Kubernetes cluster from `platform/kind/cluster.yaml` |
| Calico | The CNI: pod IPs, routing (VXLAN), NetworkPolicy enforcement |

### 16.1 Create the cluster
```bash
colima list                                     # Running, docker runtime
kind create cluster --config platform/kind/cluster.yaml
kubectl config current-context                  # kind-bookstore  ⚠️ check before every apply
kubectl get nodes                               # NotReady: expected, no CNI yet
```
- `disableDefaultCNI: true` turns off kindnet so Calico can be the CNI.
- `podSubnet` must match Calico's IP pool `cidr`.
- `extraPortMappings` 80/443 + label `ingress-ready=true` let `http://bookstore.localhost` reach the ingress controller.
- Switch clusters with `kubectl config use-context <name>`; `kubectl config get-contexts` lists them.

### 16.2 Install Calico (CRDs first, then the operator)
```bash
helm repo add projectcalico https://docs.tigera.io/calico/charts && helm repo update

# 1. CRDs (separate chart since v3.32; server-side apply because some CRDs are very large)
helm template calico-crds projectcalico/crd.projectcalico.org.v1 --version v3.33.1 \
  | kubectl apply --server-side -f -

# 2. Operator + Installation (built from platform/calico/values.yaml)
helm install calico projectcalico/tigera-operator --version v3.33.1 \
  --namespace tigera-operator --create-namespace -f platform/calico/values.yaml

kubectl get pods -n calico-system -w            # calico-node (1 per node) → Running
kubectl get nodes                               # Ready
kubectl get tigerastatus                        # AVAILABLE True
kubectl get installation default -o jsonpath='{.spec.calicoNetwork.ipPools[*].cidr}{"\n"}'   # 10.244.0.0/16
```

### 16.3 metrics-server and Traefik
```bash
# metrics-server: needed by kubectl top and the HPA (OpenShift ships it; kind doesn't)
helm repo add metrics-server https://kubernetes-sigs.github.io/metrics-server/
helm install metrics-server metrics-server/metrics-server --version 3.14.0 \
  --namespace kube-system -f platform/metrics-server/values.yaml
kubectl top nodes            # ⚠️ on kind each node reports the WHOLE VM as capacity, so % is misleading

# Traefik: the ingress controller (local equivalent of the OpenShift router)
helm repo add traefik https://traefik.github.io/charts
helm install traefik traefik/traefik --version 43.0.0 --namespace traefik --create-namespace \
  -f platform/traefik/values.yaml --dry-run=server     # validate against the chart's schema first
helm install traefik traefik/traefik --version 43.0.0 --namespace traefik --create-namespace \
  -f platform/traefik/values.yaml
kubectl get ingressclass                               # traefik → use in ingressClassName
curl -s -o /dev/null -w '%{http_code}\n' http://localhost/   # 404 = Traefik reached, no rule yet
```
Why ingress-nginx isn't used: the Kubernetes project retired it (maintenance ended March 2026). Its successor direction is **Gateway API** (Stage 2+ with Istio).

| Exposure | Defined on | Opens | Used here |
|---|---|---|---|
| ClusterIP | Service | nothing (in-cluster only) | all app Services, Traefik's Service |
| hostPort | Pod | the pod's own node | Traefik 80/443 on the control plane (mapped to the Mac by kind) |
| NodePort | Service | 30000–32767 on every node | — |
| LoadBalancer | Service | a cloud LB (stays `<pending>` on kind) | — (likely what fronts the OpenShift router on ROSA) |

**Scheduling:** `nodeSelector` = *must* run on matching nodes; `toleration` = *allowed* on a tainted node. Traefik needs both to land on the control plane.
**DaemonSet vs Deployment:** a DaemonSet runs 1 pod **per node** (calico-node, kube-proxy); a Deployment runs N replicas anywhere (metrics-server, Traefik, CoreDNS, operators).

### 16.4 Deploy the Bookstore
```bash
kubectl config current-context                                   # kind-bookstore
kubectl config set-context --current --namespace=bookstore       # default namespace (like oc project)

# 1. Secrets come from Vault via ESO (§17): set up Vault + ESO FIRST, then the overlay's
#    ExternalSecrets create postgres-credentials / mongo-credentials automatically.
#    (Without Vault: kubectl apply -f deploy/base/{postgres,mongo}/secret.yaml -n bookstore
#     and remove the externalsecret-*.yaml lines from the overlay.)

# 2. The app (everything except the migration Job)
kubectl apply -k deploy/overlays/local --dry-run=server
kubectl apply -k deploy/overlays/local
kubectl get pods -w              # API may restart a few times until Mongo is up (see §11)

# 3. Migration Job (after the DBs are Ready). Its own entry point: timing + Jobs are immutable
kubectl apply -k deploy/overlays/local/migrate
kubectl logs job/db-migrate

# 4. Test
curl -s http://bookstore.localhost/api/books                     # *.localhost → 127.0.0.1, no hosts file needed
```
Open **http://bookstore.localhost**.

**Why the ingress policy lives in the overlay:** *which* ingress controller lets traffic in is cluster-specific (Traefik here, the OpenShift router on OpenShift, the Istio gateway in Stage 2), so the policy sits next to the Ingress it serves. The base keeps `default-deny-ingress` + the app-internal allows.

### 16.5 Concepts met here
- **CRD** = a new object type the API server accepts (like loading an LDAP **schema**). A **CR** is one object of that type (like an LDAP **entry**). On its own it's just data.
- **Operator** = a pod with RBAC that **watches** CRs and **reconciles** (makes reality match the spec), level-triggered. The tigera-operator reads `Installation "default"` (Helm rendered it from `values.yaml`) and builds `calico-system`. If the operator dies, Calico keeps running; only repairs and upgrades stop.
- **The pod start-up relay:** helm → API server → Deployment controller → ReplicaSet controller → scheduler → kubelet → **CRI** → containerd → runc. Control-plane components are **static pods** from `/etc/kubernetes/manifests` on the control-plane node.
- **Plugs:** CRI (containers: containerd on kind, **CRI-O** on OpenShift), CNI (network: Calico here, OVN-Kubernetes on OpenShift), CSI (storage).

| Calico pod | Job |
|---|---|
| tigera-operator | Builds and maintains everything below |
| calico-node (DaemonSet) | Per-node networking + policy enforcement (Felix) |
| calico-typha | Cache between the API server and calico-node |
| calico-kube-controllers | Housekeeping (IPAM cleanup, sync) |
| calico-apiserver | Serves the `projectcalico.org/v3` API |
| goldmane / whisker | Flow-log aggregator / flow-log web UI |

### 16.6 Daily stop / start and switching clusters
```bash
# Stop for the day (frees the Mac's CPU/RAM; data on the PVCs is kept)
colima stop

# Start again
colima start
docker ps --filter name=bookstore      # both node containers Up? If not: docker start bookstore-control-plane bookstore-worker
kubectl --context kind-bookstore get nodes
kubectl --context kind-bookstore get pods -n bookstore
```
**Two clusters, one kubectl:**
```bash
kubectl config get-contexts                     # * = current
kubectl config use-context kind-bookstore       # switch (oc: same command, or oc login for OpenShift)
kubectl --context <other> get pods              # one command against another cluster, without switching
```
⚠️ Always check `kubectl config current-context` before `apply` / `delete`.

### 16.7 Delete / rebuild
```bash
kind delete cluster --name bookstore            # everything gone in seconds; recreate with 16.1–16.2
```

---

## 17. Secrets from Vault (local): Vault CE + External Secrets

**Goal:** passwords live only in **Vault**; **External Secrets Operator (ESO)** creates the same Kubernetes Secrets (`postgres-credentials`, `mongo-credentials`) from it, so the app YAML doesn't change.
```
Vault (ns vault)  ◄── ESO logs in with its ServiceAccount token (Kubernetes auth, TokenReview)
      │ policy: read secret/data/bookstore/*
      ▼
ESO ──creates──► Secret "postgres-credentials" (ns bookstore) ──► api / postgres pods (unchanged)
```
| Term | Meaning |
|---|---|
| Vault Community Edition | Free, self-managed Vault (BSL 1.1: free to use, incl. production; not to resell as a service). Enterprise adds namespaces, replication, HSM… (not needed) |
| ServiceAccount | A pod's **identity** (badge). ESO is a **program** that uses its badge to fetch secrets |
| Seal / unseal | Data is encrypted; the key exists only **in memory** after unsealing. **Every restart → sealed again** |
| Delivery options | ESO (chosen: app unchanged, works with any secret backend), Vault Secrets Operator (HashiCorp's equivalent), Vault Agent Injector (sidecar writes files; app must read files), CSI provider |

### 17.1 Install Vault (standalone)
```bash
helm repo add hashicorp https://helm.releases.hashicorp.com
helm install vault hashicorp/vault --version 0.34.1 --namespace vault --create-namespace \
  -f platform/vault/values.yaml
kubectl get pods -n vault                         # vault-0 0/1 Running = EXPECTED (not initialised/unsealed)
kubectl exec -n vault vault-0 -- vault status     # Initialized false, Sealed true (exit code 2 = sealed)
kubectl get clusterrolebinding | grep vault       # vault-server-binding → system:auth-delegator (TokenReview)
```

### 17.2 Initialise (once, ever) and unseal
⚠️ `init` shows the unseal key + root token **once**. Keep them **outside the repo**, never in Git or chat.
```bash
mkdir -p ~/k8s-bookstore-lab-backups && chmod 700 ~/k8s-bookstore-lab-backups
kubectl exec -n vault vault-0 -- vault operator init -key-shares=1 -key-threshold=1 -format=json \
  > ~/k8s-bookstore-lab-backups/vault-init.json
chmod 600 ~/k8s-bookstore-lab-backups/vault-init.json
jq 'keys' ~/k8s-bookstore-lab-backups/vault-init.json         # field names only

# Unseal (lab: 1 share, threshold 1; production: e.g. 5/3 held by different people, or KMS auto-unseal)
jq -r '.unseal_keys_b64[0]' ~/k8s-bookstore-lab-backups/vault-init.json | pbcopy
kubectl exec -it -n vault vault-0 -- vault operator unseal    # paste at the hidden prompt
pbcopy < /dev/null                                            # clear the clipboard
kubectl get pods -n vault                                     # vault-0 1/1
```
**After every Colima/kind restart:** Vault comes back **sealed** (`0/1`) → run the unseal lines again.

### 17.3 Configure Vault (policy, Kubernetes auth, role)
```bash
jq -r '.root_token' ~/k8s-bookstore-lab-backups/vault-init.json | pbcopy
kubectl exec -it -n vault vault-0 -- vault login -no-print     # paste; token stays inside the pod
pbcopy < /dev/null
./platform/vault/configure.sh                                  # rerunnable; "already enabled" is fine
kubectl exec -n vault vault-0 -- vault read auth/kubernetes/role/eso
```
| Vault piece | Answers | AWS analogy |
|---|---|---|
| Policy `bookstore-read` | **What**: read `secret/data/bookstore/*` (KV v2 adds `data/` to the API path) | IAM permission policy |
| Auth method `kubernetes` | **How** a client proves who it is (SA token → TokenReview) | OIDC provider (IRSA) |
| Role `eso` | **Who** gets the policy: SA `external-secrets` in ns `external-secrets`, audience `vault`, token TTL 1h | IAM role + trust policy |
Vault is **default deny**: a write with this policy → `403 permission denied`.

### 17.4 Load the credentials into Vault (never printed, never in shell history)
```bash
# From an existing Kubernetes Secret:
kubectl get secret postgres-credentials -n bookstore -o json | jq '.data | map_values(@base64d)' \
  | kubectl exec -i -n vault vault-0 -- vault kv put -mount=secret bookstore/postgres -
# Or from the local, gitignored secret.yaml (works for data: or stringData:):
kubectl apply --dry-run=client -f deploy/base/mongo/secret.yaml -o json \
  | jq '(.stringData // {}) + ((.data // {}) | map_values(@base64d))' \
  | kubectl exec -i -n vault vault-0 -- vault kv put -mount=secret bookstore/mongo -

kubectl exec -n vault vault-0 -- vault kv get -mount=secret -format=json bookstore/postgres \
  | jq '(.data.data | keys), .data.metadata.version'           # key names + version only
```
KV v2 keeps versions: a second `kv put` → version 2; old versions stay (`-version=1`, `vault kv rollback`).

### 17.5 Install ESO + connect it to Vault
```bash
helm repo add external-secrets https://charts.external-secrets.io
helm install external-secrets external-secrets/external-secrets --version 2.15.0 \
  --namespace external-secrets --create-namespace -f platform/external-secrets/values.yaml
kubectl get pods -n external-secrets          # controller, webhook, cert-controller: wait for 1/1 (webhook!)
kubectl api-resources --api-group=external-secrets.io      # ExternalSecret / ClusterSecretStore = v1
kubectl apply -f platform/external-secrets/cluster-secret-store.yaml
kubectl get clustersecretstore vault          # Valid, READY True
```
The chart installs its own CRDs (`installCRDs: true`), unlike Calico. If the store isn't Valid, `kubectl describe clustersecretstore vault` → the **Message** names the broken piece:

| Message contains | Check |
|---|---|
| `no such host` / `connection refused` | `server:` address |
| `Vault is sealed` | unseal (§17.2) |
| `invalid role name` / `service account name not authorized` | role name / `bound_service_account_*` |
| `invalid audience (aud) claim` | `audiences:` in the store vs `audience=` in the role |
| `permission denied` (on the ExternalSecret) | policy path (`secret/data/...`) |

### 17.6 Switch the app to Vault-backed Secrets
```bash
kubectl delete secret postgres-credentials mongo-credentials -n bookstore   # running pods unaffected
kubectl apply -k deploy/overlays/local                                      # creates the 2 ExternalSecrets
kubectl get externalsecrets -n bookstore                                    # SecretSynced, READY True
kubectl get secret postgres-credentials -n bookstore -o jsonpath='{.metadata.ownerReferences[0].kind}'   # ExternalSecret
kubectl rollout restart deployment/api -n bookstore && kubectl rollout status deployment/api -n bookstore
curl -s http://bookstore.localhost/api/books                                # still works = proof
```
The app YAML didn't change: the **Secret name is the contract**. Delete an ESO-owned Secret and ESO recreates it (it watches what it owns).

**ECS comparison:** ECS agent (execution role) fetches from Secrets Manager into env at task start. In Kubernetes that job is split: **ESO** (its SA → Vault role) keeps a K8s Secret in sync; the **kubelet** puts it into env at container start (`secretKeyRef`). A pod's own `serviceAccountName` ≈ ECS **task role**.

### 17.7 Runbook
| Task | Commands |
|---|---|
| After a Colima/kind restart | Unseal (§17.2). While sealed, ExternalSecrets show `SecretSyncedError`, but existing Secrets stay, so running pods keep working |
| Rotate a password | `vault kv put` new version → `kubectl annotate externalsecret postgres-credentials force-sync=$(date +%s) --overwrite -n bookstore` (or wait ≤1h) → restart the pods (env vars only load at start). ⚠️ The **database's** password must be changed too (e.g. `ALTER USER`); Mongo's `MONGO_INITDB_*` only apply to an **empty** data dir |
| Rebuild order on a new cluster | platform (Calico, metrics-server, Traefik, **Vault → init/unseal → configure.sh → load secrets**, **ESO → ClusterSecretStore**) → `apply -k deploy/overlays/local` → migrate. Applying the overlay before ESO exists → `no matches for kind "ExternalSecret"` |
| Where the keys are | `~/k8s-bookstore-lab-backups/vault-init.json` (unseal key + root token), outside the repo, `chmod 600` |

---

## 18. ServiceAccounts: one identity per component

Every pod runs as a **ServiceAccount** (its badge). Before this step all pods used the namespace's `default`; now each component has its own:

| ServiceAccount | Pods |
|---|---|
| `api` | api Deployment |
| `nginx` | nginx Deployment |
| `postgres` / `mongo` | the StatefulSets |
| `db-migrate` | migration Job |
| `pg-backup` | backup CronJob **and** `restore-job.yaml` (the restore Job needs `backup/` applied first, or `serviceaccount "pg-backup" not found`) |

```yaml
# deploy/base/<component>/serviceaccount.yaml          # + listed in that folder's kustomization.yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: api
automountServiceAccountToken: false    # no Kubernetes API token inside the container
# Deployment/StatefulSet/Job: spec.template.spec.serviceAccountName: api
# CronJob:                    spec.jobTemplate.spec.template.spec.serviceAccountName
```
```bash
kubectl apply -k deploy/overlays/local --dry-run=server && kubectl apply -k deploy/overlays/local
kubectl get pods -n bookstore -o custom-columns=NAME:.metadata.name,SA:.spec.serviceAccountName
kubectl exec -n bookstore deploy/api -- ls /var/run/secrets/kubernetes.io/serviceaccount   # No such file = hardened
```
- Changing `serviceAccountName` changes the **pod template** → pods are replaced (rolling update; StatefulSet pods restart one by one). A running pod's SA can't be changed.
- **Credentials still work:** the **kubelet** fills env vars from Secrets for any SA (same namespace only). App SAs never talk to Vault; only ESO's SA does.
- **What the SAs give:** today, no token in containers and per-component RBAC/audit. With **Istio**, the SA becomes the workload identity: `spiffe://cluster.local/ns/bookstore/sa/api` in mTLS certificates, used by AuthorizationPolicy (`only sa/nginx may call api`). NetworkPolicies still match **labels**.
- **The common pattern:** SA token → trusted authority checks it with the API server (TokenReview) → issues something. ESO → Vault → Vault token; Istio sidecar → istiod → certificate; EKS pod → AWS STS (IRSA) → temporary credentials.

---

## 19. Istio (sidecar mode)

Calico stays (pod network + NetworkPolicy). Istio adds a **control plane** (`istiod`: config → Envoy, certificate authority, injection webhook) and a **data plane** (an Envoy `istio-proxy` sidecar in every pod).

### 19.1 Versions first
```bash
brew install istioctl && istioctl version --remote=false          # 1.32.0
helm repo add istio https://blob.istio.io/istio-release/charts      # ⚠️ NOT the old storage.googleapis.com URL (stuck at 1.30)
helm search repo istio/istiod --versions | head -3                 # chart must match istioctl
istioctl x precheck                                                # K8s version, permissions, leftovers
```
Istio 1.32 supports Kubernetes 1.33–1.37 (1.30 stops at 1.36). Keep `istioctl` within one minor version of the control plane.

### 19.2 Install: base (CRDs) → istiod
```bash
helm install istio-base istio/base --version 1.32.0 -n istio-system --create-namespace --set defaultRevision=default
kubectl get crds | grep -c istio.io                                # 15 CRDs, 0 pods (schema only)

# Values are TOP-LEVEL in this chart (not "pilot:"; never "_internal_defaults_do_not_set:")
helm template istiod istio/istiod --version 1.32.0 -n istio-system -f platform/istio/istiod-values.yaml \
  | grep -E 'memory: 512Mi|cpu: 100m|accessLogFile|^kind: HorizontalPodAutoscaler'   # prove values are USED
helm install istiod istio/istiod --version 1.32.0 -n istio-system -f platform/istio/istiod-values.yaml --wait
kubectl get mutatingwebhookconfigurations | grep istio             # istio-sidecar-injector
istioctl version                                                   # client = control plane = 1.32.0; data plane none
```

| CRD group | Main kinds |
|---|---|
| `networking.istio.io` | VirtualService, DestinationRule, Gateway, ServiceEntry, Sidecar |
| `security.istio.io` | PeerAuthentication (mTLS), AuthorizationPolicy, RequestAuthentication |
| `telemetry.istio.io` | Telemetry |
Gateway API CRDs (`Gateway`, `HTTPRoute`) are a separate project, installed later.

**Concepts:** a pod's containers share one Linux **net namespace**, so the sidecar's iptables rules capture the app's traffic. Injection happens only when a pod is **created** (namespace label → mutating webhook), so existing pods need a restart. Linux namespaces (pid, net, mnt…) + cgroups are what every container is made of; a Kubernetes namespace is just an API folder.

### 19.3 Sidecar injection (`overlays/local-istio`)
```yaml
# deploy/overlays/local-istio/kustomization.yaml: an overlay ON TOP of overlays/local
resources: [../local]
patches:
- target: {kind: Namespace, name: bookstore}
  patch: |-
    - op: add
      path: /metadata/labels
      value: {istio-injection: enabled}
```
```bash
kubectl diff -k deploy/overlays/local-istio          # only the Namespace label changes → nothing restarts
kubectl apply -k deploy/overlays/local-istio
# Injection only happens to NEW pods. Restart DBs first, then the apps (headless DNS needs Ready DB pods)
kubectl rollout restart statefulset/postgres statefulset/mongo -n bookstore
kubectl rollout status statefulset/mongo -n bookstore
kubectl rollout restart deployment/api deployment/nginx -n bookstore
kubectl get pods -n bookstore                         # 2/2 = app + istio-proxy
istioctl proxy-status                                 # sidecars connected to istiod (CDS/LDS/EDS/RDS = Envoy config types)
istioctl version                                      # data plane version: 1.32.0
```
- mTLS mode is **PERMISSIVE** by default: Traefik (no sidecar) still reaches nginx in plain HTTP; sidecar-to-sidecar traffic (nginx→api→DBs) is mTLS automatically.
- NetworkPolicies keep working: same labels, same ports.
- Pods created before the label (finished Jobs) have no sidecar.

### 19.4 Ingress gateway (replaces Traefik)
On EKS/clouds the `istio/gateway` Helm chart + `Service type: LoadBalancer` gives a cloud LB. **kind has no load balancer** and the chart has no hostPort option, so the gateway is written as plain YAML: a Deployment whose pod has `inject.istio.io/templates: gateway` (istiod turns it into a standalone Envoy; `image: auto`). Envoy runs non-root on 8080/8443; hostPort 80/443 and the Service (80→8080) map the standard ports.
```bash
kubectl apply -k platform/istio/ingress-gateway --dry-run=server
helm uninstall traefik -n traefik                    # only one pod per node can own hostPort 80
kubectl apply -k platform/istio/ingress-gateway
curl -s -o /dev/null -w '%{http_code}\n' http://localhost/      # 000: no Gateway config yet

kubectl apply -k deploy/overlays/local-istio         # Gateway + VirtualService + policy patch
kubectl delete ingress bookstore -n bookstore        # leftover: apply doesn't prune
curl -s http://bookstore.localhost/api/books
istioctl proxy-status | grep ingressgateway
```
| Object | Job | Traefik equivalent |
|---|---|---|
| `Gateway` (selects pods `istio: ingressgateway`) | Listener: port 80, host `bookstore.localhost` | entry point |
| `VirtualService` (`gateways: [bookstore]`) | Route → `nginx.bookstore.svc.cluster.local:8080` | Ingress rules |
| Policy `allow-ingress-to-nginx` (patched) | Allow namespace `istio-ingress` → nginx:8080 | allow `traefik` |
JSON-patch path tip: a `/` inside a key is written `~1` (`kubernetes.io~1metadata.name`).
**Back to the plain `local` overlay?** Reinstall Traefik (§16.3) and remove/scale down the Istio gateway (both want hostPort 80).

### 19.5 Security: identity, STRICT mTLS
```bash
# Every sidecar has a ~24h certificate whose identity is its ServiceAccount
istioctl proxy-config secret deploy/api -n bookstore -o json \
  | jq -r '.dynamicActiveSecrets[] | select(.name=="default") | .secret.tlsCertificate.certificateChain.inlineBytes' \
  | base64 -d | openssl x509 -noout -ext subjectAltName -dates     # URI:spiffe://cluster.local/ns/bookstore/sa/api

# Label-spoofing test pod: label app=nginx, NO sidecar (tests/fake-nginx.yaml)
kubectl apply -f tests/fake-nginx.yaml
kubectl exec -n bookstore fake-nginx -- curl -sS -m 5 http://api:8080/api/books
#   PERMISSIVE (default): books returned  → NetworkPolicy fooled by a copied label, plain text accepted
#   STRICT:               curl: (56) Connection reset by peer → rejected at TLS level (no HTTP status)
kubectl delete -f tests/fake-nginx.yaml
```
`deploy/overlays/local-istio/peerauthentication.yaml`: `PeerAuthentication` named **`default`** = whole namespace, `mtls.mode: STRICT`.
**Before STRICT, ask "who sends plain text in?"** Gateway, sidecars, Jobs with native sidecars and kubelet probes are fine. A request that leaves a sidecar via **PassthroughCluster** (unknown Host header) is plain text and breaks; see §11.

### 19.6 Security: AuthorizationPolicy (who may call whom, by identity)
| Policy (`deploy/overlays/local-istio/authorizationpolicy-*.yaml`) | Allows |
|---|---|
| `allow-nothing` (`spec: {}`, no selector) | nothing: namespace-wide **deny baseline** (like `default-deny-ingress`) |
| `nginx` | `istio-ingress/sa/istio-ingressgateway` |
| `api` | `bookstore/sa/nginx`, **GET/POST on `/api/*`** (L7) |
| `postgres` | `sa/api`, `sa/db-migrate`, `sa/pg-backup`, port 5432 (TCP: principals + ports only) |
| `mongo` | `sa/api`, `sa/db-migrate`, port 27017 |

Structure: `selector` (where) + `action` (ALLOW/DENY/CUSTOM/AUDIT; order CUSTOM → DENY → ALLOW) + `rules` (rules OR'd; inside a rule `from` AND `to` AND `when`). No policy = allow all; **any ALLOW policy on a workload = everything else denied**. In TCP rules, HTTP fields (`methods`, `paths`) never match → silent deny.

Test (`tests/impostors.yaml`: two sidecar pods labelled `app: nginx`):
| Test | Result | Layer |
|---|---|---|
| SA `default` → api | `403 RBAC: access denied` | Istio (identity) |
| SA `nginx` → `GET /api/books` | 200 | Istio allows `sa/nginx` (any pod running as that SA **is** nginx to Istio) |
| SA `nginx` → `DELETE /api/books` | 403 | Istio L7 rule |
| label `app: nginx` → postgres:5432 | hangs | NetworkPolicy (Calico drops) |

| Denied by | Looks like |
|---|---|
| NetworkPolicy | hang / timeout |
| STRICT mTLS (no cert) | connection reset (TLS) |
| AuthorizationPolicy HTTP | 403 `RBAC: access denied` |
| AuthorizationPolicy TCP | connection closed right after connect |

**Chain of trust:** NetworkPolicy trusts labels (anyone can set) → Istio trusts ServiceAccounts (only pod creators choose) → **RBAC** decides who may create pods. Knowing an SA name is not enough; using it needs `create pods` (or `serviceaccounts/token`) in that namespace. Close the gap with RBAC, GitOps and an admission policy (planned).

### 19.7 Observability: Prometheus + Kiali (Istio 1.32 sample addons)
```bash
# Files pinned in the repo (demo setup: one pod, emptyDir, 15d retention, Kiali anonymous login)
curl -sfL https://raw.githubusercontent.com/istio/istio/release-1.32/samples/addons/prometheus.yaml -o platform/istio/addons/prometheus.yaml
curl -sfL https://raw.githubusercontent.com/istio/istio/release-1.32/samples/addons/kiali.yaml      -o platform/istio/addons/kiali.yaml
kubectl apply -f platform/istio/addons/prometheus.yaml -f platform/istio/addons/kiali.yaml
kubectl port-forward -n istio-system svc/prometheus 9090:9090     # http://localhost:9090/targets
kubectl port-forward -n istio-system svc/kiali 20001:20001        # http://localhost:20001
curl -sfL https://raw.githubusercontent.com/istio/istio/release-1.32/samples/addons/grafana.yaml    -o platform/istio/addons/grafana.yaml
kubectl apply -f platform/istio/addons/grafana.yaml
kubectl port-forward -n istio-system svc/grafana 3000:3000        # http://localhost:3000 → Dashboards → istio
```
- Grafana: Istio dashboards (Mesh, Service, Workload, Control Plane, Performance; Ztunnel for ambient later). Kiali = topology + config validation; Grafana = time-series history.
- Prometheus **pulls** (scrapes) every 15s. Sidecars expose `istio_requests_total`, `istio_request_duration_milliseconds` on **:15020** (`/stats/prometheus`), found via pod annotations.
- `bookstore` needs `allow-prometheus-scrape` (NetworkPolicy, istio-system → 15020). Port 15020 bypasses Envoy, so mTLS/AuthorizationPolicy don't apply.
- Kiali reads Prometheus + the Kubernetes API (no policy needed). No Prometheus → empty graph.
- Request count (like ALB `RequestCount` in CloudWatch): `sum(increase(istio_requests_total{destination_workload="nginx"}[1d]))`.
- **Lab vs production:** one Prometheus pod with emptyDir and 15d retention. Production: kube-prometheus-stack, 2 replicas, PVC, long-term store (Thanos / Mimir / VictoriaMetrics / Amazon Managed Prometheus) via sidecar or remote_write, Alertmanager + Watchdog alert.

### 19.8 Traffic management: v2, canary, blue-green (by hand)
Files in `deploy/overlays/local-istio/`:
- `api-v2-deployment.yaml`: same image, `APP_VERSION=v2`, labels `app: api, version: v2`, SA `api` (policies already allow it). Full image tag: the `images:` transformer in `../local` doesn't reach files in this overlay.
- kustomization patch: existing `api` gets pod label `version: v1` + `APP_VERSION=v1` (selector unchanged; it is immutable).
- `destinationrule-api.yaml`: subsets `v1` / `v2` by the `version` label ("target groups").
- `virtualservice-api.yaml`: **mesh** VirtualService (no `gateways:`), applied in the caller's (nginx) sidecar. Needs nginx to send `Host: api:8080` (see the Host-header fix).

```bash
for i in $(seq 1 100); do curl -s http://bookstore.localhost/api/info; echo; done | sort | uniq -c       # who answered
for i in $(seq 1 20); do curl -s -H 'x-version: v2' http://bookstore.localhost/api/info; echo; done | sort | uniq -c
```
| Setup | Result |
|---|---|
| No api VirtualService, 1 v1 + 1 v2 pod | ~50/50: split = pod count (like a rolling update) |
| Weights 90/10 | ~10% v2 (8-13 per 100; weighted random per request), independent of pod count |
| Header rule `x-version: v2` → v2, catch-all → v1 | Blue-green: testers see green, users stay on blue; switch/rollback = change the catch-all subset |

Rules are checked top to bottom, first match wins: keep the catch-all **last**. A rolling update can't do 1% steps, pause on metrics or route by header; Argo Rollouts (Stage 2.5) automates these same weight edits plus Prometheus analysis and automatic rollback.

### 19.9 Resilience testing: fault injection, timeouts, retries
| Test | Config | Result |
|---|---|---|
| Abort | api VS rule `testers-to-green`: `fault.abort` 50%, 503 | ~50% `503` body `fault filter abort`; users 100% 200. Metrics: only `reporter="source"`, `response_flags="FI"` (api never sees it) |
| Delay + timeout | api VS: `fault.delay` 3s; **edge** VS: `timeout: 1s` | `504 in 1.008s`; users `200` in ms. Edge request cancelled → nginx metric `response_code="0"` |
| Retries | api VS: abort 50%; **edge** VS: `retries: {attempts: 2, perTryTimeout: 2s, retryOn: 5xx}` | ~87% 200 (1 − 0.5³ = 87.5%) instead of 50%; nginx receives ~1.75 attempts per request |

- Faults run in the **caller's** sidecar, **before** its router: a timeout or retry on the **same** rule doesn't apply to them. Put timeouts/retries on a different hop (here: the gateway).
- **Canary analysis should use `reporter="source"`**: failures before the pod (fault, timeout, no upstream) are invisible with `reporter="destination"`.
- Retries multiply backend load and are only safe for idempotent requests. A timeout doesn't undo work already started downstream.

### 19.10 Outlier detection + the final traffic setup
API switch (`app/api/src/server.js`, image `sha-89ffae7`+): `FAIL_RATE=0.5` → 50% of requests return 500; `/api/healthz` and `/api/readyz` are excluded, so the pod stays **Ready** (Kubernetes can't see the problem). Used again in Stage 2.5 as the "bad release".

| Setup (api-v2 with `FAIL_RATE=0.5`, 50% of traffic to v2) | Errors per 100 |
|---|---|
| No outlier detection | ~25 (50% to v2 × 50% failing) |
| `outlierDetection` in the DestinationRule (`consecutive5xxErrors: 3`, `interval: 5s`, `baseEjectionTime: 30s`, `maxEjectionPercent: 50`) | 11 in the first batch, then 0 over the next 1,400 |

- Passive health check by the **caller's** sidecar (nginx's): real 5xx responses → the pod is ejected; on re-entry it's ejected again for longer (30s × times ejected).
- Works **within a pool**: route to the whole Service (or a subset with several pods). A one-pod subset just becomes `503 no healthy upstream`.
- `maxEjectionPercent` stops a shared problem (DB down) from ejecting every pod.
- It **protects users but doesn't roll back**: the bad version stays deployed. Rollback = human or Argo Rollouts.

**Final state committed in `overlays/local-istio`** (experiments off):
| File | State |
|---|---|
| `virtualservice-api.yaml` | Blue-green: `x-version: v2` → subset v2, everyone else → v1 |
| `destinationrule-api.yaml` | Subsets v1/v2 + outlier detection |
| `virtualservice.yaml` (edge) | Retries on `connect-failure,refused-stream,unavailable,gateway-error` (not every 5xx: avoids duplicate writes) |
| `api-v2-deployment.yaml` | Healthy v2 (`sha-89ffae7`, no `FAIL_RATE`) |

## 20. Argo CD (GitOps)
Argo CD **v3.6.3** (chart `argo/argo-cd` **10.20.0**), namespace `argocd` (not in the mesh: it only talks to GitHub and the Kubernetes API).

```bash
helm repo add argo https://argoproj.github.io/argo-helm && helm repo update argo
helm install argocd argo/argo-cd --version 10.20.0 -n argocd --create-namespace -f platform/argocd/values.yaml --wait
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d | pbcopy   # password to clipboard
kubectl port-forward -n argocd svc/argocd-server 8080:80      # http://localhost:8080, user admin

# bootstrap (once): root app-of-apps manages everything in deploy/argocd/apps/
kubectl apply -f deploy/argocd/root.yaml
kubectl get applications,appprojects -n argocd
```
`platform/argocd/values.yaml`: `dex.enabled: false`, `notifications.enabled: false`, `configs.params.server.insecure: true`.

| File | Kind | Purpose |
|---|---|---|
| `deploy/argocd/root.yaml` | Application `root` (project `default`) | Bootstrap; watches `deploy/argocd/apps/`; auto-sync, self-heal, **prune**. Lives OUTSIDE `apps/` so it doesn't manage itself |
| `deploy/argocd/apps/project-bookstore.yaml` | AppProject `bookstore` (sync-wave `-1`) | Fence: only this repo, only namespace `bookstore`, cluster-scoped kinds only `Namespace` |
| `deploy/argocd/apps/bookstore.yaml` | Application `bookstore` (project `bookstore`) | `deploy/overlays/local-istio`; auto-sync + self-heal, prune off |

- **Adoption:** existing objects get the `argocd.argoproj.io/tracking-id` annotation on sync; no pod restarts (pod templates unchanged).
- **Self-heal:** a `kubectl patch` is reverted within seconds (the controller watches the cluster); Git changes are polled every ~3 min. Repeated drift → growing self-heal **backoff**; a manual SYNC skips it. Emergency manual change = disable auto-sync first.
- Objects created by hand (not from Git) are invisible to Argo CD (no tracking annotation).
- Without the `resources-finalizer.argocd.argoproj.io` finalizer, deleting an Application leaves its resources running (orphaned).

## 21. Argo Rollouts (progressive delivery)
Argo Rollouts **v1.10.2** (chart 2.43.12), installed by Argo CD from `deploy/argocd/apps/argo-rollouts.yaml` (Helm chart as an Application source; `ServerSideApply=true` for the big CRDs). kubectl plugin: download `kubectl-argo-rollouts-darwin-arm64` v1.10.2 from the GitHub release, verify `shasum -a 256` against `argo-rollouts-checksums.txt`, move to `/usr/local/bin/kubectl-argo-rollouts` (Homebrew needed newer Xcode Command Line Tools).

```bash
kubectl argo rollouts get rollout api -n bookstore --watch
kubectl port-forward -n argo-rollouts svc/argo-rollouts-dashboard 3100:3100     # http://localhost:3100
kubectl argo rollouts promote api -n bookstore      # continue past a pause
kubectl argo rollouts abort api -n bookstore        # back to 100% stable
```
`deploy/overlays/local-istio/`:
| File | Role |
|---|---|
| `rollout-api.yaml` | Rollout `api` (replaces Deployments `api` + `api-v2`). New version = change image/env in Git. Steps: 20% → pause (manual) → 50% → 30s → 100% |
| `virtualservice-api.yaml` | Route `primary`: subset `stable` 100 / `canary` 0. Rollouts edits the weights |
| `destinationrule-api.yaml` | Subsets `stable` / `canary` (`app: api`); Rollouts adds `rollouts-pod-template-hash` to each |
| `kustomization.yaml` | `$patch: delete` the base `api` Deployment; HPA `scaleTargetRef` → `Rollout/api` |

`deploy/argocd/apps/bookstore.yaml`: `ignoreDifferences` on the VS weights and the DR `rollouts-pod-template-hash` label (otherwise Argo CD self-heal fights Rollouts), `RespectIgnoreDifferences=true` (enable only AFTER the VS/DR were migrated, or old live values get copied into the new structure), `prune: true` + `PruneLast=true` (old Deployments deleted only after the Rollout is healthy).

- The first revision skips the steps (nothing to compare with) → straight to stable.
- When idle, both subsets point to the same (stable) hash.
- Gotcha: after `git mv`, `git commit` without `git add` commits only the rename. Run `git status` before every commit.

### 21.1 Daily start after the Mac slept (Istio certificates)
**Current cluster (`kind-bookstore2`, Istio ambient) — use this block.** In ambient mode the app pods hold no certificates; ztunnel, the waypoint and the edge gateway do (24h leaf certs). Their renewal timers don't advance while the Mac sleeps, but expiry is wall-clock time. Symptoms: site 503, `pg-backup` Job Failed (`server closed the connection unexpectedly`), Argo CD `bookstore` Degraded. Daily start:
```bash
curl -s -o /dev/null -w '%{http_code}\n' http://bookstore.localhost/api/books
kubectl --context kind-bookstore2 -n istio-system rollout restart daemonset/ztunnel
kubectl --context kind-bookstore2 -n bookstore rollout restart deployment/api-waypoint
kubectl --context kind-bookstore2 -n istio-ingress rollout restart deployment/edge-istio
kubectl --context kind-bookstore2 -n istio-system rollout status daemonset/ztunnel
```
Expect ~10 s of 503s: restarting ztunnel drops open connections; the api exits when its Mongo connection breaks (known start-up/resilience gap) and restarts once. If last night's backup failed: `kubectl --context kind-bookstore2 -n bookstore create job pg-backup-manual-$(date +%Y%m%d) --from=cronjob/pg-backup`, then delete the failed Job.
Optional evidence before restarting (`istioctl` takes `--context` too):
```bash
istioctl --context kind-bookstore2 ztunnel-config certificates --node bookstore2-worker | head
istioctl --context kind-bookstore2 proxy-config secret deploy/api-waypoint -n bookstore
istioctl --context kind-bookstore2 proxy-config secret deploy/edge-istio -n istio-ingress
```

**Historical: Stage 2 sidecar mode only (old cluster, deleted).** There each pod's sidecar held the certificate (seen 2026-11-30: mongo-0 expired → `certificate has expired`), and the gateway was `istio-ingressgateway`, which no longer exists:
```bash
kubectl rollout restart statefulset/mongo statefulset/postgres deployment/nginx -n bookstore
kubectl rollout restart deployment/istio-ingressgateway -n istio-ingress
```
(Plus Vault: unseal after a Colima/cluster restart, see §17.)

**After a Colima / node restart (ambient):** all pods come back at the same moment, so app pods can start before istio-cni and ztunnel are ready and are never enrolled. Symptom: 503 everywhere, edge log `"<pod-ip>:15008" … UF,URX … Connection refused`, `istioctl ztunnel-config workloads --node <node>` shows `TCP` instead of `HBONE`. Fix after istio-cni/ztunnel are Running: unseal Vault, then recreate the app pods:
```bash
kubectl delete pod -n bookstore -l app=postgres
kubectl delete pod -n bookstore -l app=mongo
kubectl delete pod -n bookstore -l app=nginx
kubectl delete pod -n bookstore -l app=api
kubectl delete pod -n bookstore --field-selector=status.phase=Failed
```

### 21.2 Automatic analysis and rollback
`deploy/overlays/local-istio/analysistemplate-success-rate.yaml`: PromQL success rate of `api` (non-5xx / all, `reporter="source"`, `[1m]`), `successCondition: result[0] >= 0.95`, `initialDelay: 30s`, `interval: 20s`, `failureLimit: 1`. The Rollout runs it as **background analysis** (`strategy.canary.analysis`, `startingStep: 1`, arg `service=api`); steps are timed (`pause: {duration: 1m}`), no human pause.

| Release | Result |
|---|---|
| 3.0 (good) | AnalysisRun `Successful` (5 × `[1]`) → promoted to 100% automatically (~3 min) |
| 4.0 (`FAIL_RATE=0.5`) | Measurements 0.958 ✔ → 0.929 ✖ → 0.902 ✖ → `RolloutAborted … failed (2) > failureLimit (1)` → weights back to 100% stable, canary scaled down, Rollout `Degraded`, Argo CD `Degraded`; users ~10% errors for ~2 min only |
| `git revert` of 4.0 | Spec = the stable revision → Rollouts switches instantly (no new pods, no steps); Rollout + Argo CD `Healthy` |

```bash
kubectl get analysisrun -n bookstore
kubectl get analysisrun <name> -n bookstore -o jsonpath='{.status.phase}{"\n"}{range .status.metricResults[*].measurements[*]}{.phase} {.value}{"\n"}{end}'
kubectl argo rollouts retry rollout api -n bookstore     # re-run an aborted rollout (only after fixing the cause!)
```
- After an abort, Git still describes the bad version (Argo CD `Synced` + `Degraded`). The GitOps fix is `git revert`, not `retry`.
- Analysis needs traffic: no requests → no data → measurement fails. Keep a traffic generator (or synthetic checks) running.
- Tuning: the 4.0 canary reached 50% before aborting because the first measurement still contained pre-canary traffic. Use an analysis **step** (must pass before the next `setWeight`) or a longer pause at the first weight.
- Progressive delivery protects against bad **releases**, not shared **infrastructure** failures (e.g. the expired Mongo certificate broke stable and canary alike; the canary never became Ready, so Rollouts waited at step 0). Those need monitoring and alerting.

### 21.3 Blue-green with Rollouts
| File | Change |
|---|---|
| `service-api-preview.yaml` | Service `api-preview` (selector `app: api`; Rollouts adds the green hash) |
| `rollout-api.yaml` | `strategy.blueGreen`: `activeService: api`, `previewService: api-preview`, `autoPromotionEnabled: false`, `scaleDownDelaySeconds: 60` |
| `virtualservice-api.yaml` | `x-version: preview` → host `api-preview`; everything else → host `api` (no subsets/weights) |
| `deploy/argocd/apps/bookstore.yaml` | `ignoreDifferences` on Service `.spec.selector["rollouts-pod-template-hash"]` (Rollouts edits the selectors) |

```bash
for i in $(seq 1 10); do curl -s http://bookstore.localhost/api/info; echo; done                       # users  → active (blue)
for i in $(seq 1 10); do curl -s -H 'x-version: preview' http://bookstore.localhost/api/info; echo; done # testers → preview (green)
kubectl get svc api api-preview -n bookstore -o custom-columns=NAME:.metadata.name,HASH:.spec.selector.rollouts-pod-template-hash
kubectl argo rollouts promote api -n bookstore
```
| Release | Result |
|---|---|
| 5.0 (same commit as the canary → blue-green switch) | Went live **without a pause**: in canary mode the `api` Service had no hash, so Rollouts treated it as the first blue-green deploy |
| 6.0 | `BlueGreenPause`: users 5.0 (`api` → blue hash), testers 6.0 (`api-preview` → green hash); promote → all users on 6.0 at once; blue scaled down after 60s |

- **Migrate strategies in two commits:** first the strategy change alone (same version), then the release.
- Rollback inside `scaleDownDelaySeconds`: blue pods still running → instant switch back. After it: new pods must start (like a fresh deploy).
- Canary vs blue-green: canary = real users test it gradually, cheap (1 extra pod), auto-abort with analysis; blue-green = nobody exposed until the switch, all-at-once, needs a full second copy. Blue-green can also use `prePromotionAnalysis` (against the preview) and `autoPromotionEnabled: true`.

## 22. Stage 3: Istio ambient mode (no sidecars)
Same cluster, Calico stays. The sidecar's job is split in two:

| Component | Where | Does |
|---|---|---|
| **ztunnel** | DaemonSet, one per node | L4: mTLS (HBONE tunnel on port 15008), identity per ServiceAccount, L4 AuthorizationPolicy, TCP metrics |
| **waypoint** | Envoy Deployment created by istiod from a Gateway API `Gateway` (class `istio-waypoint`), only for services that need L7 | HTTP AuthorizationPolicy, HTTPRoute (header routing), DestinationRule traffic policy, retries, HTTP metrics |
| **istio-cni** | DaemonSet, one per node, chained after Calico in `/etc/cni/net.d/10-calico.conflist` | Redirects each ambient pod's traffic into ztunnel (no init container, no restart needed to join) |
| **Ingress gateway** | unchanged (north-south) | Edge; talks HBONE to ambient pods |

Rule: L7 runs at the **destination's** waypoint (sidecar mode ran it in the **caller's** sidecar).

### 22.1 Install (Istio 1.32.0, Gateway API v1.7.0)
```bash
git tag stage2-sidecar-final                                   # way back to the sidecar version
# platform/istio/istiod-values.yaml: add  profile: ambient
helm upgrade istiod istio/istiod --version 1.32.0 -n istio-system -f platform/istio/istiod-values.yaml --wait
kubectl rollout restart deployment/istio-ingressgateway -n istio-ingress     # restart proxies after a profile change!
colima ssh -- sudo sysctl -w fs.inotify.max_user_instances=512                # kind + istio-cni (persist in colima.yaml provision)
helm install istio-cni istio/cni --version 1.32.0 -n istio-system -f platform/istio/cni-values.yaml --wait        # profile: ambient
helm install ztunnel istio/ztunnel --version 1.32.0 -n istio-system -f platform/istio/ztunnel-values.yaml --wait   # profile: ambient, 50m/128Mi
kubectl apply --server-side -k platform/gateway-api           # CRDs; istiod then creates GatewayClasses istio, istio-waypoint, istio-remote
istioctl ztunnel-config workloads                             # PROTOCOL TCP = known but not captured
```

### 22.2 Migrate the namespace (order from the Istio docs)
1. `allow-ambient.yaml`: NetworkPolicy allowing **TCP 15008** (HBONE) and probes from **169.254.7.127/32** (ambient SNATs kubelet probes to this address; default-deny would make every pod NotReady).
2. Prepare L7 while still in sidecar mode (all in `deploy/overlays/local-istio/`):
   - `waypoint.yaml`: `Gateway api-waypoint` (class `istio-waypoint`, listener HBONE 15008, label `istio.io/waypoint-for: service`)
   - Services `api` + `api-preview` labelled `istio.io/use-waypoint: api-waypoint` (patch / file)
   - `httproute-api.yaml` replaces the api VirtualService (VS in ambient = alpha; never mix VS + HTTPRoute on one service). Sidecars understand HTTPRoute too.
   - DestinationRule: subsets removed (HTTPRoute uses one Service per version), outlier detection kept
   - `authorizationpolicy-api-waypoint.yaml`: L7 rule via `targetRefs` (Services) → enforced by the waypoint
   - `authorizationpolicy-api-from-waypoint.yaml`: L4 rule on api pods allowing `sa/api-waypoint` (behind a waypoint the destination sees the **waypoint's** identity)
3. Switch: Namespace label `istio-injection: enabled` → `istio.io/dataplane-mode: ambient`, delete the old selector-based L7 api policy (ztunnel would turn it into a DENY), then restart all workloads:
```bash
kubectl rollout restart statefulset/postgres statefulset/mongo deployment/nginx -n bookstore
kubectl argo rollouts restart api -n bookstore
istioctl ztunnel-config workloads | grep bookstore    # app pods HBONE, waypoint TCP (it terminates HBONE itself)
istioctl ztunnel-config services | grep bookstore     # api / api-preview → waypoint api-waypoint
```
Result: pods `1/1`, site 200, preview header works, Argo CD Synced/Healthy. With L7 policies, zero-downtime migration isn't possible (short gap during the restart).

Two `Gateway` kinds now exist: `networking.istio.io` (edge `bookstore`) and `gateway.networking.k8s.io` (`api-waypoint`) → use `kubectl get gateways.gateway.networking.k8s.io`.

### 22.3 Security and observability checks in ambient
| Test (`tests/impostors.yaml`, pods without sidecars) | Result | Enforced by |
|---|---|---|
| SA `default` → `http://api:8080/api/books` | 403 `RBAC: access denied` | waypoint (L7 policy `api-waypoint`) |
| SA `nginx` GET | 200 | waypoint |
| SA `nginx` DELETE | 403 | waypoint |
| SA `nginx` straight to the api **pod IP** (bypassing the waypoint) | `000`, ztunnel log `connection closed due to policy rejection: allow policies exist, but none allowed` | ztunnel (L4 policy `api-from-waypoint`: only `sa/api-waypoint`) |

| Metric | Reporter in ambient |
|---|---|
| HTTP `istio_requests_total` for `api` / `api-preview` | **only** `reporter="waypoint"` (no `source`/`destination`) |
| HTTP into `nginx` | `reporter="source"` from the edge gateway (nginx has no waypoint) |
| TCP `istio_tcp_*` | ztunnel, **both** `reporter="source"` and `"destination"` with equal values → filter one or you double count |

Kiali: lock icons on all edges (mTLS by ztunnel), `api-waypoint` node between nginx and api (two hops), green = HTTP edges, blue = TCP-only (api → postgres/mongo).

**AnalysisTemplate fix:** `reporter="source"` → `reporter="waypoint"` (otherwise the query returns no data → every analysis fails → every release rolled back). When changing the mesh, re-check everything that reads its metrics (analysis, dashboards, alerts).

### 22.4 Edge on Gateway API (replaces the hand-made Istio ingress gateway)
| Object | Owner | File |
|---|---|---|
| `Gateway edge` (class `istio`, listener HTTP 80, `allowedRoutes` only from namespace `bookstore`) | platform | `platform/istio/edge-gateway/gateway.yaml` |
| ConfigMap `edge-options` (`infrastructure.parametersRef`, strategic merge onto the generated objects): Service `ClusterIP`, nodeSelector `ingress-ready`, control-plane toleration, `containerPort 80 / hostPort 80`, `maxSurge: 0` | platform | `platform/istio/edge-gateway/configmap.yaml` |
| `HTTPRoute bookstore` (`parentRefs: edge/istio-ingress`, host `bookstore.localhost`, → nginx:8080, `retry: {attempts: 2, codes: [502,503,504]}`) | app | `deploy/overlays/local-istio/httproute-edge.yaml` |

istiod creates Deployment/Service/ServiceAccount **`edge-istio`** (`<gateway>-<class>`); the nginx AuthorizationPolicy now allows `cluster.local/ns/istio-ingress/sa/edge-istio`.

```bash
kubectl apply -k platform/istio/edge-gateway                     # pod Pending while the old gateway holds hostPort 80
kubectl get httproute bookstore -n bookstore -o jsonpath='{range .status.parents[*].conditions[*]}{.type}={.status}{"\n"}{end}'
kubectl delete deployment istio-ingressgateway -n istio-ingress  # swap (~10-20 s gap); NOT delete -k (it contained the namespace)
kubectl get gateways.gateway.networking.k8s.io edge -n istio-ingress   # PROGRAMMED True
```
Removed: Istio `Gateway bookstore`, edge `VirtualService bookstore`, `platform/istio/ingress-gateway/` (namespace.yaml moved to edge-gateway), stale Argo CD ignoreDifferences (VS weights, DR hash).

In ambient: **403** = denied by a waypoint (L7); **connection reset → 503 at the caller** = denied by ztunnel (L4, e.g. a missing principal on nginx's policy).

### 22.5 Argo Rollouts canary through Gateway API (ambient)
| Piece | File / setting |
|---|---|
| Plugin `argoproj-labs/gatewayAPI` v0.18.0 (`linux-arm64`, `sha256` pinned; controller restart to load it) | `deploy/argocd/apps/argo-rollouts.yaml` → `controller.trafficRouterPlugins` (chart already has `providerRBAC.gatewayAPI`) |
| Two Services: `api` (stable) + `api-canary` (both `istio.io/use-waypoint`) | `service-api-canary.yaml` (replaces `service-api-preview.yaml`) |
| HTTPRoute `api`: one rule, backends `api` 100 / `api-canary` 0 (server defaults written out) | `httproute-api.yaml` |
| Rollout `strategy.canary`: `stableService`/`canaryService`, `trafficRouting.plugins.argoproj-labs/gatewayAPI.httpRoute: api`, background analysis, 20% → 1m → 50% → 1m | `rollout-api.yaml` |
| Argo CD ignores HTTPRoute `api` weights + label `rollouts.argoproj.io/gatewayapi-canary` | `deploy/argocd/apps/bookstore.yaml` |
| Analysis: `reporter="waypoint"`, `destination_service_name=~"api\|api-canary"` | `analysistemplate-success-rate.yaml` |

| Release | Result |
|---|---|
| strategy switch (same 6.0) | no new revision (same pod-template hash) |
| 7.0 | HTTPRoute 80/20 (label `in-progress`), 15×6.0 / 5×7.0, Argo CD Synced/Suspended → auto-promoted, weights back to 100/0 |
| 8.0 (`FAIL_RATE=0.5`) | analysis failed → abort, weights 100/0, canary scaled down, users on 7.0 → `git revert` |

Lessons:
- The waypoint reports canary requests as `destination_service_name="api-canary"` (the backend it chose). Measuring only `api` would measure the healthy stable pods → a broken canary would pass. Better still: analyse only `api-canary`.
- A good release passing proves nothing about the safety net; test the failure path once after every pipeline change.
- `RespectIgnoreDifferences` + an ignored field **inside** a list whose structure changes = Argo CD keeps the old live list ("successfully synced" but nothing changed). Fix once with `kubectl apply -f` of the Git file, or change structure before enabling the option.
- Server-filled defaults (HTTPRoute `matches`, backendRef `group`/`kind`) + `RespectIgnoreDifferences` → endless OutOfSync. Write the defaults in Git (or use Argo CD server-side diff).

Checkpoint tags: `stage2-sidecar-final` (sidecar, blue-green), `stage3-ambient` (ambient, blue-green, Istio edge), `stage3-ambient-gateway-api` (ambient, blue-green, Gateway API edge), `stage3-ambient-rollouts-canary` (ambient, canary via plugin), `stage4a-platform-gitops` (Calico, whole platform in Argo CD), `stage4-cilium` (Cilium + Istio ambient, built from Git).

## 23. Stage 4a: the whole platform in Argo CD (GitOps for the cluster itself)
Goal: a **new** cluster builds itself from Git. Before this, only the app and Argo Rollouts were in Argo CD; Istio, Vault, ESO, metrics-server, the edge gateway and the addons were `helm install` / `kubectl apply` by hand.

### 23.1 What stays manual (on purpose)
| Step | Why it can't be in Argo CD |
|---|---|
| CNI (Calico now, Cilium in Stage 4) | No pod network → Argo CD itself can't run |
| Argo CD (`helm install … -f platform/argocd/values.yaml`) + `kubectl apply -f deploy/argocd/root.yaml` | Chicken and egg |
| Vault `operator init` / `unseal` + loading secrets (`platform/vault/configure.sh`) | Unseal key and passwords must never be in Git |

### 23.2 Applications and sync waves (`deploy/argocd/apps/`)
Root creates the Applications in wave order (lower first; same wave = parallel; no annotation = 0). ⚠️ By default Argo CD does **not** wait for a child Application to be Healthy (no health check for kind `Application` since Argo CD 1.8): waves order the **creation** only; things that start too early fail and retry. Strict gating needs a `resource.customizations.health.argoproj.io_Application` health check in `argocd-cm` (then Vault's manual unseal becomes the gate for everything after wave -1).

| Wave | Applications | Why this position |
|---|---|---|
| -1 | AppProjects `platform`, `bookstore` | Apps reference their project |
| -2 | `gateway-api` (v1.7.0 CRDs), `istio-base` (Istio CRDs + validation webhook) | The "words" (CRDs) everything else uses |
| -1 | `istiod`, `istio-cni`, `ztunnel`, `metrics-server`, `argo-rollouts`, `vault`, `external-secrets` | The controllers that act on those words |
| 0 | `edge-gateway`, `observability` (Prometheus/Kiali/Grafana), `cluster-secret-store` | Objects that need CRDs **and** a running controller (a Gateway with no istiod stays unprogrammed) |
| 1 | `bookstore` | Needs everything above |

Project `platform`: any namespace, any cluster-scoped kind, but only six sources (our repo, Istio, argo-helm, HashiCorp, ESO, metrics-server chart repos). Helm charts use **multi-source** Applications: chart from its repo + `$values/platform/...-values.yaml` from ours (`ref: values`), so the values files stay the single source.

Sync policy for platform apps: `automated: {selfHeal: true, prune: false}`: Argo CD updates and repairs, but never deletes platform objects by itself (a CRD removed by a bad merge would delete every object of that kind cluster-wide).

### 23.3 Ignore rules (fields other controllers own)
| App | Object | Ignored | Owner |
|---|---|---|---|
| istio-base | ValidatingWebhookConfiguration `istiod-default-validator` | `caBundle`, `failurePolicy` (shipped `Ignore`, istiod sets `Fail`) | istiod |
| istiod | `istio-sidecar-injector`, `istio-validator-istio-system` | `caBundle` (+ `failurePolicy`) | istiod |
| external-secrets | Secret `external-secrets-webhook` | `/data` (TLS certs) | ESO cert-controller |
| external-secrets | both ValidatingWebhookConfigurations | `caBundle` | ESO cert-controller |

All with `RespectIgnoreDifferences=true`, so a sync never writes the shipped values back (a missing caBundle with `failurePolicy: Fail` would reject every create/update of those kinds).

### 23.4 Adopting existing Helm installs (no restarts)
1. Application with the **same chart, version, release name and values** as the `helm install`, **without** `automated`.
2. Check the DIFF: only `argocd.argoproj.io/tracking-id` expected. A pod-template diff = a restart → fix values first.
3. Record pod names/ages, sync by hand (`kubectl patch application <app> -n argocd --type merge -p '{"operation":{"initiatedBy":{"username":"admin"},"sync":{}}}'` = the UI's SYNC button), compare ages.
4. Then enable `automated`. From now on: **no `helm upgrade`/`helm uninstall`** for these (the Helm release records are stale; uninstall would delete live objects Argo CD manages). Change versions/values in Git.

Results: no pod restarted except `edge-istio` (once: Istio copies the Gateway's tracking-id annotation into the generated pod template, see troubleshooting). Vault stayed unsealed: its StatefulSet uses `updateStrategy: OnDelete`, so even a template change can't restart vault-0.

### 23.5 Vault sealing in one paragraph
Vault keeps its master key only in RAM; every vault-0 restart = **sealed** until someone unseals with the unseal key (ours: `~/k8s-bookstore-lab-backups/vault-init.json`, never in Git). Sealed Vault does not break a running app: the Kubernetes Secrets are ESO's copies; ESO just shows `SecretSyncedError` at the next refresh. A **fresh** cluster has no copies → DB/API pods `CreateContainerConfigError` until Vault is initialised, unsealed and loaded. Production: KMS auto-unseal (e.g. `seal "awskms"`) + 3-node Raft HA, or a managed store (AWS Secrets Manager) behind the same ESO with a different ClusterSecretStore provider.

### 23.6 Benchmark baseline before Cilium (`benchmarks/`)
`benchmarks/run.sh <label>` (from the repo root) runs the same 7 checks on any cluster variant; raw output goes to `benchmarks/results/` (gitignored). `benchmarks/fortio.yaml` = load-generator pod in namespace `bench` (not in Argo CD), calling the edge gateway from inside the cluster: edge → nginx → waypoint → api → postgres. Fair comparison: same Colima CPUs, only one cluster running, run twice.

| Metric | Calico + kube-proxy + Istio ambient (2026-12-01) | Cilium + Istio ambient |
|---|---|---|
| Colima | 6 CPU / 8 GiB, 2 kind nodes, k8s 1.37.0 | 6 CPU / 11 GiB (old cluster stopped), 2 kind nodes, k8s 1.37.0, Cilium 1.20.5, no kube-proxy |
| Mac → site, 200 sequential (avg / p50 / p95 / p99) | 4.4 / 4.0 / 7.5 / 10.7 ms | 3.8 / 3.5 / 4.9 / 9.3 ms (`SITE=…:8081`, straight to the node) |
| In-cluster 50 req/s, 60 s (p50 / p90 / p99) | 3.6 / 5.9 / 12.3 ms, 100 % 200 | 3.6 / 5.8 / 12.1 ms, 100 % 200 |
| Max throughput, 8 conns, 30 s | 644 req/s (p50 2.8 ms, p99 94 ms), HPA 1 → 2 | 561 req/s (p50 4.1 ms, p99 99 ms), HPA 1 → 3 (api CPU 228 %) |
| Packet-rule lines per node (iptables / nft) | control-plane 542 / 980, worker 1725 / 2645 | **92 / 174 on both nodes** (Service routing in eBPF maps; what's left is masquerade + Istio) |
| Networking agents (CPU / RAM) | calico-node 2 × (25m / ~100 Mi) + kube-controllers 97 Mi + apiserver 2 × ~55 Mi + goldmane 39 Mi + tigera-operator 115 Mi (≈ 600 Mi); plus kube-proxy | cilium agent 2 × (36–66m / 242–288 Mi) + operator 66 Mi (≈ 600 Mi) + cilium-envoy ×2 + hubble-relay/ui (below the top-25 cut) |
| Pod start (create → Ready, image cached) | 0.66–0.74 s | 0.65–0.79 s |

Reading it (one run each, a laptop, so ±10–15 % is noise): latency is the same in-cluster (the mesh hops dominate) and slightly better from the Mac; throughput is limited by the single Node.js api pod (CPU 228 %, HPA scaling during the test), not the network; the clear difference is **~95 % fewer packet rules** (O(1) eBPF map lookups instead of iptables chains that grow with every Service); agent memory is similar to Calico's, and Hubble + cilium-envoy add more. Cilium's gains show at scale (thousands of Services/policies) and in visibility (Hubble), not on a 2-node lab.

## 24. Stage 4: second cluster with Cilium (cluster blue-green)
Plan: build `bookstore2` (Cilium, no kube-proxy, Istio ambient) next to `bookstore` (Calico), let Argo CD deploy the same repo, migrate the data, switch traffic, delete the old cluster.

### 24.1 Colima for two clusters
`colima start --cpu 6 --memory 11 --disk 100` and in `~/.colima/default/colima.yaml`:
```yaml
provision:
  - mode: system
    script: sysctl -w fs.inotify.max_user_instances=1024 fs.inotify.max_user_watches=524288
```
Edit that file with exact commands and validate it (`python3 -c "import yaml; yaml.safe_load(open('$HOME/.colima/default/colima.yaml'))"`): on a YAML error Colima silently rewrites it with defaults (see troubleshooting).

### 24.2 Cluster `bookstore2` (`platform/kind/cluster-cilium.yaml`)
`kind create cluster --config platform/kind/cluster-cilium.yaml` (switches the current context to `kind-bookstore2`; always pass `--context` / `--kube-context` from now on).

| Setting | Value | Why |
|---|---|---|
| `kubeProxyMode` | `none` | Cilium eBPF replaces kube-proxy |
| `disableDefaultCNI` | `true` | Cilium installed by Helm |
| pod / service subnet | 10.245.0.0/16 / 10.97.0.0/16 | no overlap with `bookstore` (multi-cluster later) |
| Mac ports | 8081 → 80, 8444 → 443 | 80/443 belong to the old cluster; 8080 is used by the Argo CD port-forward |

Before Cilium: nodes `NotReady`, no kube-proxy pods, coredns `Pending` (static control-plane pods run on the host network).

### 24.3 Cilium 1.20.5 (`platform/cilium/values.yaml`)
```bash
helm repo add cilium https://helm.cilium.io && helm repo update cilium
helm install cilium cilium/cilium --version 1.20.5 -n kube-system --kube-context kind-bookstore2 -f platform/cilium/values.yaml
kubectl --context kind-bookstore2 exec -n kube-system ds/cilium -- cilium-dbg status
```
| Value | Why (source) |
|---|---|
| `kubeProxyReplacement: true` + `k8sServiceHost: bookstore2-control-plane`, `k8sServicePort: 6443` | no kube-proxy; Cilium must reach the API server directly because it is the thing that makes Service IPs work |
| `ipam.mode: kubernetes` | use the kind podSubnet (per-node /24); default cluster-pool would use 10.0.0.0/8 |
| `cni.exclusive: false` | otherwise Cilium deletes istio-cni's chained config (Istio + Cilium docs) |
| `socketLB.hostNamespaceOnly: true` | otherwise Cilium translates Service IP → pod IP inside the app's socket, before ztunnel sees it (Cilium "Integration with Istio") |
| `bpf.masquerade: false` | eBPF masquerade not supported with ambient (Istio platform prerequisites) |
| `operator.replicas: 1`, Hubble relay + UI | lab size; flow visibility |

Cilium's docs call "keep kube-proxy" the recommended Istio setup; full replacement with the two settings above is the supported alternative (chosen here). Istio also notes: with Cilium, a default-deny policy can block kubelet probes SNAT-ed from `169.254.7.127`; the fix is a `CiliumClusterwideNetworkPolicy` (`allow-ambient-hostprobes`).

Healthy status: `KubeProxyReplacement: True`, `CNI Config file: … 05-cilium.conflist`, `IPAM … 10.245.0.0/24`, `Routing: Tunnel [vxlan]`, `Masquerading: IPTables`, `Hubble: Ok`, `Cluster health: 2/2 reachable`. Image pull on first install takes a few minutes per node (`Init:0/6`, `PodInitializing`).

### 24.4 Bootstrap from Git (what really happened on the first run)
```bash
helm install argocd argo/argo-cd --version 10.20.0 -n argocd --create-namespace --kube-context kind-bookstore2 -f platform/argocd/values.yaml --wait
kubectl --context kind-bookstore2 apply -f deploy/argocd/root.yaml     # before Argo CD: "no matches for kind Application"
```
| Symptom | Cause | Fix |
|---|---|---|
| All `istio-system` apps OutOfSync / ztunnel Missing | On the old cluster `helm --create-namespace` had created `istio-system`; the Applications had no `CreateNamespace=true` | Added to istio-base, istiod, istio-cni, ztunnel |
| istio-base stayed OutOfSync on `ServiceAccount/istio-reader-service-account` | Its first sync ran before the namespace existed: cluster-scoped CRDs succeeded, the one namespaced object failed, no retry | Manual sync once; better: a `retry` block in `syncPolicy` |
| bookstore `Degraded` → pods `CreateContainerConfigError` | New Vault is uninitialised → ESO can't create the Secrets | Init + unseal (new keys!), `configure.sh`, load secrets (below); pods start by themselves |
| bookstore `Progressing` | PVC `pg-backups` Pending (`WaitForFirstConsumer`) until the first backup Job | Harmless; run a backup |

Vault on the new cluster (own keys, own file; never overwrite the old `vault-init.json`):
```bash
kubectl --context kind-bookstore2 exec -n vault vault-0 -- vault operator init -key-shares=1 -key-threshold=1 -format=json > ~/k8s-bookstore-lab-backups/vault-init-bookstore2.json
chmod 600 ~/k8s-bookstore-lab-backups/vault-init-bookstore2.json
# unseal + vault login as in §17.2/17.3 with --context kind-bookstore2
kubectl config use-context kind-bookstore2        # configure.sh uses the current context
./platform/vault/configure.sh
# same passwords as the old cluster (the restored databases expect them), piped, never printed:
kubectl --context kind-bookstore get secret postgres-credentials -n bookstore -o json | jq '.data | map_values(@base64d)' \
  | kubectl --context kind-bookstore2 exec -i -n vault vault-0 -- vault kv put -mount=secret bookstore/postgres -
kubectl --context kind-bookstore get secret mongo-credentials -n bookstore -o json | jq '.data | map_values(@base64d)' \
  | kubectl --context kind-bookstore2 exec -i -n vault vault-0 -- vault kv put -mount=secret bookstore/mongo -
```
Result: whole path works on Cilium without kube-proxy (`curl http://bookstore.localhost:8081/api/books` → `relation "books" does not exist` = Postgres answered, DB empty); pods `HBONE` (started after ztunnel), waypoint `TCP` (normal). Kubelet probes from `169.254.7.127` passed without an extra Cilium policy. Plugins take `--context` **after** the plugin name: `kubectl argo rollouts get rollout api -n bookstore --context kind-bookstore2`.

### 24.5 Data migration
1. **Write freeze on the old cluster only** (`deploy/migration/write-freeze.yaml`, not in any kustomization, applied by hand with `--context kind-bookstore`): an Istio `DENY` policy on the api waypoint for every method except GET/HEAD/OPTIONS. Result: POST 201 → **403** (waypoint), GET 200. Both clusters follow the same Git branch, so a cluster-specific temporary change can't go through Git; Argo CD ignores objects it doesn't track. (Istio warns that HTTP-only DENY rules also hit plain-TCP ports in scope; add `ports` to be explicit.)

### 24.6 Cut-over (cluster blue-green)
`platform/edge-lb/nginx.conf`: an nginx container on Docker's `kind` network = the lab's cloud load balancer (`upstream bookstore2-control-plane:80`, `proxy_set_header Host $host`). Tested first on :8082, then:
```bash
docker create --name edge-lb --network kind --restart unless-stopped -p 80:80 nginx:1.30.8-alpine
docker cp platform/edge-lb/nginx.conf edge-lb:/etc/nginx/conf.d/default.conf
docker stop bookstore-control-plane bookstore-worker && docker start edge-lb    # the switch
```
Measured with a 0.2 s curl loop: **2 × `000`** (~1–3 s) then 200 from the new cluster. The gap exists only because the old cluster's node owned host port 80 directly; with an LB in front from day one the switch is a config change (zero downtime). Rollback: `docker stop edge-lb && docker start bookstore-control-plane bookstore-worker`, then unseal the old Vault and recreate the bookstore pods (§21.1). After the switch: POST 201 (no freeze on the new cluster), all 14 apps Synced/Healthy.

### 24.7 Hubble vs Kiali (who sees what)
| Test | Client sees | Hubble (Cilium, kernel) | Istio (ztunnel log / Kiali) |
|---|---|---|---|
| `bench/intruder` (not in the mesh) → postgres:5432 (`tests/intruder.yaml`) | hang, curl exit 28 | `bench/intruder → bookstore/postgres-0:5432 … policy-verdict:none INGRESS DENIED` / `Policy denied DROPPED (TCP Flags: SYN)`; red edge in Hubble UI | **nothing** (packet dropped before any proxy) |
| `bookstore/impostor-default` (ambient, SA `default`) → postgres:5432 (`tests/impostors.yaml`) | curl exit 0 but 0 bytes (the local ztunnel accepted, then the tunnel was refused) | `impostor-default → postgres-0:15008 … FORWARDED`: only encrypted HBONE, port 15008, not 5432 | ztunnel: `src.identity=…/sa/default … dst.identity=…/sa/postgres … connection closed due to policy rejection: allow policies exist, but none allowed` (outbound side: `401 Unauthorized`) |

Lessons:
- Hubble = network view (every attempt, drops and the reason, by Cilium identity); Kiali/Istio = mesh view (service names, mTLS, HTTP codes) but only for traffic that reached a proxy. Hubble is part of Cilium (any mesh on top), not of Istio; Calico's equivalent is Goldmane + Whisker.
- In ambient, mesh traffic arrives on **15008**, so Kubernetes NetworkPolicy port rules (5432) no longer apply to it: `allow-ambient` lets 15008 through and **Istio AuthorizationPolicy** (by SA identity) is the real L4 guard. NetworkPolicy still guards everything **outside** the mesh. Defence in depth = both (optionally restrict 15008 by source namespace).
- Hubble can't see HTTP inside HBONE (encrypted by ztunnel); L7 visibility comes from the waypoint.

### 24.8 Stage 4 summary and rebuild from scratch
What changed vs Stage 3: CNI Calico → **Cilium 1.20.5**, **no kube-proxy** (eBPF Service routing), Hubble; everything else (Istio ambient, Gateway API edge, Argo CD, Rollouts, Vault/ESO, app) unchanged and deployed from the same Git. Old cluster `bookstore` deleted 2026-12-01 (`platform/kind/cluster.yaml` + tags still recreate it).

Rebuild `bookstore2` from zero (tag `stage4-cilium`):
1. Colima 6 CPU / ≥ 8 GiB, inotify provision (§24.1).
2. `kind create cluster --config platform/kind/cluster-cilium.yaml`; `kubectl config set-context kind-bookstore2 --namespace bookstore`.
3. Cilium: `helm install cilium cilium/cilium --version 1.20.5 -n kube-system --kube-context kind-bookstore2 -f platform/cilium/values.yaml`.
4. Argo CD + `kubectl --context kind-bookstore2 apply -f deploy/argocd/root.yaml` (waves; first boot retries itself, see §24.4).
5. Vault: init (own key file) → unseal → `vault login` → `configure.sh` (current context!) → `vault kv put` the two secrets.
6. Data: restore dumps (`psql` / `mongorestore --drop --archive`, §24.5) or run the migrate Job (`kubectl apply -k deploy/overlays/local/migrate` adjusted) for an empty start.
7. Front door: `edge-lb` container on :80 (§24.6) or use http://bookstore.localhost:8081 directly.
8. After any Colima restart: unseal Vault, recreate bookstore pods (§21.1).

| Manual (by design) | Why |
|---|---|
| Colima/kind, Cilium | no pod network = nothing else can run |
| Argo CD + root app | chicken and egg |
| Vault init/unseal + secret values | keys and passwords never in Git |
| Data restore | data isn't configuration |

---

## 25. Stage 5: Crossplane (infrastructure as Kubernetes objects)

**Idea:** Argo CD keeps the *objects in the cluster* equal to Git; Crossplane turns certain objects into *real infrastructure* (RDS, secrets, …) and keeps reconciling them. Two loops: Git → cluster (Argo CD), cluster → cloud (Crossplane). The "cloud" here is AWS's official local **AWS Emulator** (free, CC0).

### 25.1 AWS Emulator fidelity check (before trusting it)
Built locally from AWS's Dockerfile (aarch64 RPM; v1.0.1046, 2026-12-04), run with `--telemetry off`, port 9297 + endpoint port range 9298–9317, `~/.aws/emulator` mounted.

| Test | Result |
|---|---|
| STS, Secrets Manager | ✅ real ARN format (account `000000000000`, 6-char suffix) |
| `rds create-db-instance --manage-master-user-password` | ✅ `rds!db-…` secret created; `available` within seconds (**no realistic timing**); endpoint `127.0.0.1:9298` |
| `psql` to that endpoint | ✅ Postgres wire protocol + password check |
| Real Postgres behaviour | ❌ `version()` is a literal, `pg_backend_pid()=2`, **`serial` IDs NULL** (PK allows NULL), `numeric*2` → `79.8`, booleans → `1` (looks SQLite-like); UNIQUE and ROLLBACK do work |

**Conclusion:** use the emulator for the **AWS control plane** (create RDS/secrets, IAM wiring, Crossplane/Terraform/ESO flows) and a **real Postgres container** for data/SQL tests, plus a short real-AWS test for timing/IAM/networking.

### 25.2 Crossplane core (5a)
- App `deploy/argocd/apps/crossplane.yaml`: chart `crossplane` **2.5.0** (`https://charts.crossplane.io/stable`), wave -1, project `platform` (repo added to `sourceRepos`), `CreateNamespace`, ServerSideApply, `prune: false`. Values `platform/crossplane/values.yaml`.
- **The chart has no CRDs:** Crossplane's init container installs its 21 CRDs at start-up (68 → 89): `pkg.*` (package manager: providers, functions, revisions, runtime configs), `apiextensions.*` (XRD, Composition, **MRD/MRAP** activation), `ops.*` (Operations/Cron/Watch – v2 day-2 pipelines), `protection.*` (Usages – block deletes while in use).
- `provider.defaultActivations: []`: the default `["*"]` makes the init container create a **runtime** MRAP that activates every resource type of every provider (CRD explosion, not in Git). We activate only what we use with our own MRAP in Git (5d). Check: `kubectl get managedresourceactivationpolicies,managedresourcedefinitions` → none.
- Lesson: the `platform` AppProject was in the **same wave** as its apps → `InvalidSpecError: repo … not permitted in project` until a refresh. Moved the project to wave **-3** (before the wave -2 apps too).

### 25.3 Our own API: `Database` → in-cluster Postgres (5b)
Files (synced by Argo CD app `crossplane-config`, wave 0, `platform/crossplane/config/`):

| File | Role (restaurant) |
|---|---|
| `functions.yaml` | `function-go-templating` v0.13.3 — the cook (runs as a pod; Crossplane pulls the package) |
| `rbac.yaml` | ClusterRole with `rbac.crossplane.io/aggregate-to-crossplane: "true"` → Crossplane may manage StatefulSets/Services |
| `xrd-database.yaml` | The menu: `Database` (`apiextensions.crossplane.io/v2`, `scope: Namespaced`), `size` small/medium, `version` 17/18, required `credentialsSecret`, `status.endpoint`, `defaultCompositionRef: database-local` |
| `composition-database-local.yaml` | The recipe: Go template → headless Service + StatefulSet (`postgres:<version>-alpine`, disk at `/var/lib/postgresql` for 17 and 18), readiness via `getComposedResource` (`readyReplicas ≥ 1` → `gotemplating.fn.crossplane.io/ready: "True"`; `function-auto-ready` can't, StatefulSets have no Ready condition), XR status `endpoint` |

The order (`tests/crossplane/orders-db.yaml`, applied by hand in ns `xp-test`; password Secret made with `openssl rand`, never shown) → `READY True` in ~90 s, PVC `data-orders-db-0`, endpoint `orders-db.xp-test.svc.cluster.local:5432`, real PostgreSQL 18.7.

Tools: `crossplane render <xr> <composition> <functions>` = offline "plan" (runs the function in Docker; on Colima first `export DOCKER_HOST=$(docker context inspect colima --format '{{.Endpoints.docker.Host}}')`; render does not apply XRD defaults). `crossplane resource trace database/<name> -n <ns> [-o wide]` (CLI 2.5: no more `beta trace`). CLI installed from `cli.crossplane.io/stable/v2.5.0/bin/darwin_arm64` with sha256 check.

| Experiment | Result |
|---|---|
| Delete the composed Service | Recreated by Crossplane within seconds (Argo CD doesn't manage the order) |
| `kubectl scale --replicas=0` | Reset to 1 within seconds (v2 watches composed resources); pod recreated, data on PVC kept |
| Order `small` → `medium` | `SYNCED False, READY True, ReconcileError: Unsynced resources: postgres` — `volumeClaimTemplates` are immutable, the whole update is rejected (memory stays 256Mi), running DB unharmed. Design options: immutable `size` via XRD CEL rule, split disk (PVC expansion) from compute, operator-style recreate, or a managed service (RDS) |

Lessons: one owner per object (never order `Database/postgres` into `bookstore`, it would collide with Argo CD's StatefulSet); `18-alpine` is a moving tag (got 18.7) → pin in production; alert on SYNCED False, not only READY.

### 25.4 The emulator on the cluster's network (5c)
Problem: pods can't use `127.0.0.1:9297` (inside a pod that is the pod itself).

| Layer | Test from a pod | Result |
|---|---|---|
| DNS + network | `curl -k https://aws-emulator:9297/__admin/health` | `200 172.18.0.3`: pod DNS → CoreDNS → node → Docker DNS works |
| TLS | same without `-k` | ❌ the self-signed cert (`CN=rcgen self signed cert`) lists only `localhost`, `127.0.0.1`, `::1`, and it is **regenerated at every start**, so a CA can't be distributed once |

Fix (lab only), the same pattern as `edge-lb`: a plain-HTTP adapter container `aws-endpoint` (nginx, config `platform/aws-emulator/nginx.conf`) forwards to `https://aws-emulator:9297` with `proxy_ssl_verify off`. It uses a variable in `proxy_pass` + `resolver 127.0.0.11`, so a new emulator IP is picked up without a reload. Clients use the endpoint `http://aws-endpoint`.

```bash
# emulator (image built in ~/tools/aws-emulator, see 25.1); --auth off = no keys file, any signature accepted
docker run -d --name aws-emulator --restart unless-stopped --network kind \
  --memory=2g --memory-swap=2g -p 127.0.0.1:9297:9297 -p 127.0.0.1:9298-9317:9298-9317 \
  -e EMULATOR_LISTENER_PORT_RANGE=9298-9317 -e HOME="$HOME" \
  -v "$HOME/.aws/emulator:$HOME/.aws/emulator" aws-emulator -p 9297 --auth off --telemetry off
# adapter (no -p: only the cluster needs it)
docker create --name aws-endpoint --network kind --restart unless-stopped nginx:1.30.8-alpine
docker cp platform/aws-emulator/nginx.conf aws-endpoint:/etc/nginx/conf.d/default.conf
docker start aws-endpoint
```

| Test from a pod | Result | Why |
|---|---|---|
| raw `curl -d 'Action=GetCallerIdentity…'` | `UnknownService … 'aws-emulator'` | Unsigned: the emulator picks the service from the signature scope (`…/sts/aws4_request`), otherwise from the Host name |
| `amazon/aws-cli:2.43.4` with dummy keys, `AWS_ENDPOINT_URL=http://aws-endpoint`, `sts get-caller-identity` | Account `000000000000` | Real SDKs always sign; `--auth off` only skips the **check** |

nginx's access log shows the caller as `172.18.0.4` (= `bookstore2-worker`): Cilium masquerades pod traffic leaving the cluster to the node IP. Remember: the emulator keeps everything **in memory**, so after a restart (or a Colima restart) all secrets and "RDS instances" are gone.

### 25.5 ESO reads "AWS Secrets Manager" (5d)
Goal: DB credentials come from Secrets Manager, ESO is the middleman (Vault stays for the live bookstore).

| File / object | Role |
|---|---|
| `platform/external-secrets/values.yaml` → `extraEnv` `AWS_SECRETSMANAGER_ENDPOINT` + `AWS_STS_ENDPOINT` = `http://aws-endpoint` | ESO 2.15 has **no endpoint field** in the store (`secretstore_aws_types.go`); the controller reads env vars (`providers/v1/aws/*/resolver.go`). Only the controller pod restarts. Applies to **every** AWS store in the cluster (lab only) |
| Secret `external-secrets/aws-emulator-creds` (dummy keys `test`, created by command, not in Git) | SDKs always sign; `--auth off` doesn't check. Real AWS: IRSA / EKS Pod Identity (`auth.jwt`), no keys |
| `platform/external-secrets/cluster-secret-store-aws.yaml` | `ClusterSecretStore aws-secrets-manager` (service `SecretsManager`, region `us-east-1`, `auth.secretRef`). The Argo CD app `cluster-secret-store` now has `directory.include: 'cluster-secret-store*.yaml'` |
| `tests/eso/orders-db-credentials-aws.yaml` (applied by hand) | ExternalSecret in `xp-test`, `refreshInterval: 1m`, `dataFrom.extract` of JSON secret `xp-test/orders-db` → K8s Secret keys `username` + `password` |

```bash
# Mac shell for the emulator with --auth off (no keys file any more)
unset AWS_PROFILE AWS_SESSION_TOKEN AWS_SHARED_CREDENTIALS_FILE AWS_CONFIG_FILE
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_REGION=us-east-1
export AWS_ENDPOINT_URL=https://127.0.0.1:9297 AWS_CA_BUNDLE="$HOME/.aws/emulator/9297/ca.pem" \
  AWS_EC2_METADATA_DISABLED=true AWS_DISABLE_HOST_PREFIX_INJECTION=true
# secret created/rotated with the password generated inside the command (never shown)
aws secretsmanager create-secret --name xp-test/orders-db \
  --secret-string "$(jq -nc --arg p "$(openssl rand -base64 24 | tr -d '/+=')" '{username:"orders",password:$p}')" \
  --query ARN --output text
```

| Observation | Lesson |
|---|---|
| Store `Valid` but **no** call in the `aws-endpoint` log | ESO's AWS `Validate()` only loads the credentials (`Credentials.Retrieve`), no network call. A green store is not an end-to-end test; only a synced ExternalSecret is |
| ARN ends in `-UHknoN` | 6 random characters: a deleted and recreated secret with the same name gets a new ARN (IAM: `…:secret:name-??????`) |
| ESO's call in the adapter log: `aws-sdk-go-v2/1.47.8 … api/secretsmanager#1.50.11` | user-agent = which SDK, which service |
| `put-secret-value` → new version `AWSCURRENT`, old `AWSPREVIOUS` | Secrets Manager keeps versions and staging labels (the basis of rotation) |
| The K8s Secret fingerprint (`shasum` of `.data.password`) changed only at the next refresh | `refreshInterval` counts from the last sync, it isn't event-driven. Every ExternalSecret = 1 API call per interval (500 × `1m` = 720k calls/day → cost and rate limits; use `1h`) |
| Pods with the password as an **env var** don't see the rotation | Needs a rollout (Stakater Reloader or a checksum annotation). Mounted Secret volumes update after about a minute (not with `subPath`). The **database's** own password must change too: that is the rotation Lambda's / RDS managed rotation's job, not ESO's |

### 25.6 Crossplane creates an RDS instance (5e)

| File / object | Role |
|---|---|
| `platform/crossplane/config/provider-aws-rds.yaml` | `provider-aws-rds` v2.10.0 from `xpkg.crossplane.io/crossplane-contrib` (no login). Brings `provider-family-aws` (the `ProviderConfig` kinds) automatically |
| `platform/crossplane/config/mrap.yaml` | ManagedResourceActivationPolicy: switches on **only** `instances.rds.aws.m.upbound.io` → 1 RDS CRD; all other RDS kinds stay `Inactive` MRDs |
| Secret `crossplane-system/aws-emulator-creds` (by command, not in Git) | Dummy keys as an AWS credentials file (INI `[default]`), key `credentials` |
| `platform/crossplane/config/providerconfig-aws.yaml` | `ClusterProviderConfig/default` = used when a resource has no `providerConfigRef`. Static endpoint `http://aws-endpoint`; `services: [rds, sts]` (only listed services are redirected in the Terraform half) |
| `tests/crossplane/rds-test.yaml` (applied by hand) | One RDS `Instance` in `xp-test`, `manageMasterUserPassword: true` |

```bash
printf '[default]\naws_access_key_id = test\naws_secret_access_key = test\n' \
  | kubectl --context kind-bookstore2 -n crossplane-system create secret generic aws-emulator-creds \
    --from-file=credentials=/dev/stdin
```

| Observation | Lesson |
|---|---|
| Provider image: 238 MB compressed, 232 MB in one layer | Upjet compiles Terraform's AWS provider into the binary |
| `SYNCED False`: `InvalidParameterCombination: Cannot find version  for postgres` | Keys, endpoint and network were fine (the emulator's RDS API answered 400). Fixed by setting `engineVersion: "18.3"` (quoted: otherwise YAML reads a number). First guess (instance class not offered) was wrong: `describe-orderable-db-instance-options` listed it |
| Each retry used a new `terraform-<random>` name | Always set `identifier` |
| `EXTERNAL-NAME db-I71…` although `identifier` is `rds-test` | AWS's permanent resource ID; Crossplane uses it to find the same database on every check |
| `SYNCED True`, `READY True` in 81 s | `status.atProvider.endpoint` and `status.atProvider.masterUserSecret[0].secretArn` match `aws rds describe-db-instances`: the two values 5f needs |
| Endpoint is `127.0.0.1:9298` | Emulator only: inside a pod that is the pod itself, so 5f needs a lab override for the host |

### 25.7 One order → RDS database + password (5f)
The same `Database` order form now has two recipes. The order picks one with `spec.crossplane.compositionRef.name` (default: `database-local`).

```
Database order ──► database-local ──► StatefulSet + Service (5b)
               └─► database-aws   ──► RDS Instance ──(secret ARN)──► ExternalSecret ──► K8s Secret
```

| File | Role |
|---|---|
| `platform/crossplane/config/rbac.yaml` | Adds `externalsecrets` (not `secrets`): Crossplane writes the request, ESO fetches the password, Crossplane never sees it. RDS kinds need no rule: Crossplane's RBAC manager grants provider kinds automatically |
| `platform/crossplane/config/composition-database-aws.yaml` | The AWS recipe: translates size/version into AWS values, reads the ARN and endpoint back from the Instance status |
| `tests/crossplane/orders-aws.yaml` | The order (by hand, ns `xp-test`) |
| `tests/crossplane/orders-aws-login.yaml` | One-off Job: `psql` logs in with the delivered Secret |

How the recipe works in two rounds (the template is re-run whenever something changes):

| Round | Known | Created |
|---|---|---|
| 1 | Only the order | RDS `Instance` (`crossplane render` shows this round only) |
| 2 | Secret ARN + endpoint from the Instance status | `ExternalSecret` (`if $arn`) and `status.endpoint` (`if $endpoint`) |

The secret name `rds!db-…` is random and created by RDS, so the ExternalSecret can't be written in Git in advance.

| Observation | Lesson |
|---|---|
| `credentialsSecret` must already exist for `database-local`, but is **created** by `database-aws` | Same field, two meanings: a better API would separate them |
| Pod → `127.0.0.1:9298` no response; pod → `aws-emulator:9298` accepting connections | Lab-only host `replace` in the recipe; remove for real RDS |
| `rds-test` on 9298, `orders-aws` on 9299 | The emulator shares one address; real RDS gives each DB its own hostname on 5432 |
| ExternalSecret shows `SYNCED -` in `crossplane resource trace` | Not a Crossplane resource, so it has no Synced condition |
| Login Job prints `PostgreSQL 18.3` | End to end: nobody typed or saw the password |

When is it worth it? A few databases: Terraform. Many teams ordering often: Crossplane. Before production: IAM roles instead of keys, final snapshot + deletion protection, private subnets, Multi-AZ, encryption, backups, and a limited DB user instead of the master user.

### 25.8 Breaking things: drift, deletion, disaster (5g)

| Test | What we did | Result |
|---|---|---|
| **Drift** | `aws rds modify-db-instance … --publicly-accessible` behind Crossplane's back | Set back to `false` (event `UpdatedExternalResource`). Nobody tells Crossplane about AWS changes, so it polls (about every 10 min by default); changing an annotation on the object forces a check now. Not a security control: prevent with IAM/SCPs |
| **Deletion** | `spec.managementPolicies: [Observe, Create, Update, LateInitialize]` (no `Delete`) on `rds-test`, then `kubectl delete` | The Kubernetes object is gone, the database stays in AWS (an orphan: no drift correction, still costs money) |
| **Adoption** | Re-applied with annotation `crossplane.io/external-name: <DbiResourceId>` | Adopted in 6 s with the same ID = Crossplane's `terraform import` |
| **Disaster** | `docker restart aws-emulator` (in-memory: everything in "AWS" lost) | Both databases rebuilt with **new** IDs, a new secret ARN, a new password; the whole chain went green by itself |

```bash
# make Crossplane check AWS now
kubectl --context kind-bookstore2 -n xp-test annotate instances.rds.aws.m.upbound.io <name> \
  lab/check-now="$(date +%s)" --overwrite
```

Lessons:
- **Green does not mean your data is back.** Crossplane restores the *infrastructure*; the rebuilt database is **empty**. Data needs backups/snapshots and restore tests.
- The new password arrived without waiting for `refreshInterval: 1h`, because the new ARN changed the ExternalSecret's spec and ESO syncs on a spec change. A normal rotation (same ARN) still waits for the interval.
- After a rebuild, an `external-name` written in a file is stale: remove or update it before applying again.
- By default (`managementPolicies: ["*"]`) deleting the order **deletes the database**, and `skipFinalSnapshot: true` means no backup. Lab only.

