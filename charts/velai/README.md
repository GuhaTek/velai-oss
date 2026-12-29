# VelAI Helm chart

Installs the VelAI **Admin Console + Orchestrator + On-call agent** (plus in-cluster
Redis and PostgreSQL) into your Kubernetes cluster. The chart contains **no secrets
and no application code** — only Kubernetes manifests. You provide the container
images and two pre-created Secrets.

## Prerequisites

- Kubernetes 1.24+ and Helm 3.8+
- A VelAI **licence bundle** (issued to you — tenant slug, licence URL, tenant key, CA cert)
- **Pull access** to the VelAI images (see "Images & pull access" below)

## 1. Get the chart

The chart is published to a Helm repository (always pin `--version`):

```bash
helm repo add velai https://guhatek.github.io/velai-oss
helm repo update
helm search repo velai/velai --versions
kubectl create namespace velai
```

### Verifying the chart

Every release is signed (a `.prov` provenance file next to the chart) with the key
**GuhaTek VelAI Charts**, fingerprint `11E1 246D D4B6 419D DD06 68DA 9B45 F52D 39E4 B069`
([`pgp/velai-charts.asc`](../../pgp/velai-charts.asc)). Helm reads a legacy binary keyring:

```bash
curl -fsSL https://raw.githubusercontent.com/GuhaTek/velai-oss/main/pgp/velai-charts.asc | gpg --dearmor > velai-charts.gpg
helm install velai velai/velai --version <chart-version> --verify --keyring ./velai-charts.gpg ...
```

`--verify` refuses to install a chart whose signature or SHA-256 doesn't match.

## 2. Create the required Secrets

**Licence** (from your credential bundle):
```bash
kubectl -n velai create secret generic velai-license \
  --from-literal=VELAI_TENANT_SLUG=<your-slug> \
  --from-literal=VELAI_LICENSE_URL=<your-licence-url> \
  --from-file=VELAI_LICENSE_KEY=./<slug>-tenant.key \
  --from-file=VELAI_LICENSE_CA=./<slug>-velai-ca.crt \
  --from-literal=VELAI_SEAL_KEY='<seal key from your bundle>'   # only for per-tenant images
```
`VELAI_SEAL_KEY` is needed only if VelAI built agent images just for you
(`velai-tenant/<slug>/...`); the standard images don't use it.

**Admin Console** login + session (password hash is in your bundle; session secret is any 32+ random chars):
```bash
kubectl -n velai create secret generic velai-admin-secrets \
  --from-literal=ADMIN_USERNAME=velaiadmin \
  --from-literal=ADMIN_PASSWORD_HASH='<scrypt hash from your bundle>' \
  --from-literal=SESSION_SECRET="$(openssl rand -hex 24)"
# For SSO, also: --from-literal=OIDC_CLIENT_SECRET='<your IdP client secret>'
```

## 3. Images & pull access

The VelAI images are private and come from `registry.guhatek.com` (the chart default for
`image.registry`; change it only if you mirror the images). Provide a pull secret:

```bash
kubectl -n velai create secret docker-registry velai-pull \
  --docker-server=registry.guhatek.com --docker-username=<user> --docker-password=<token>
```

```yaml
# my-values.yaml
imagePullSecrets:
  - name: velai-pull
adminConsole:
  image: "velai-shared/admin-console:<version>"
  ingress:
    enabled: true
    className: "nginx"
    host: "velai.your-company.com"
# Protected agent images (see below):
orchestrator:
  image: "velai-shared/orchestrator:<version>"
  protected: { enabled: true }
oncall:
  image: "velai-shared/oncall:<version>"
  protected: { enabled: true }
license:
  clusterUid: "<kube-system namespace UID>"
```

### Protected agent images

The Orchestrator and On-call images are **protected**: their compiled modules are sealed, and
the image's loader unseals them at start into a RAM-backed tmpfs, so they never touch disk.
With `<agent>.protected.enabled=true` the chart mounts that tmpfs.

At start the loader requests the image's key from the VelAI licence server, authenticating
with your licence Secret. The key is issued only while your licence is valid and is bound to
your cluster (the kube-system namespace UID), so a copied image won't start elsewhere. A new
pod therefore needs the licence server reachable; container restarts inside a running pod
don't. If VelAI built images just for your cluster (`velai-tenant/<slug>/...`), those use
`VELAI_SEAL_KEY` from the licence Secret instead and need no licence-server call at start.
Use the same `<version>` for every image.

### Automatic pull-secret refresh (recommended)

Instead of creating `velai-pull` by hand (its token expires), let the Admin Console
keep it fresh: it fetches short-lived registry credentials from the VelAI licence
server on a timer — returned **only while your licence is valid** — and rewrites the
secret. No long-lived token lives in your cluster, and a lapsed licence stops new
pulls automatically.

```yaml
pullRefresh:
  enabled: true
  secretName: velai-pull    # must match imagePullSecrets[].name
  intervalHours: 6
imagePullSecrets:
  - name: velai-pull
```

The chart grants the console tightly-scoped RBAC (create the secret, then get/patch
only that one secret). You don't pre-create `velai-pull` in this mode.

> **On AWS/EKS and prefer no token at all?** Ask VelAI to enable a **cross-account
> ECR repository policy** for your AWS account id, then your nodes/IRSA pull directly
> (set `serviceAccount.annotations` for the IRSA role and leave `imagePullSecrets`
> empty). Most hands-off, but AWS-only.

## 4. Install

```bash
helm install velai velai/velai --version <chart-version> -n velai -f my-values.yaml   # add --verify --keyring ./velai-charts.gpg
kubectl -n velai get pods -w
```

Open the console (Ingress host, or `kubectl -n velai port-forward svc/velai-admin-console 8080:8080`).
The console shows agent health + your licence status, and generates the commands to add
more agents.

## 5. MCP servers (optional)

The built-in MCP servers (Kubernetes, Prometheus, New Relic, OpenSearch, GitLab) are the tools
your RCA and conversation agents call. They are off by default; enable each one on your existing
release. The Admin Console generates this command for you under **Integrations → MCP**:

```bash
helm repo update velai
helm upgrade velai velai/velai --version <chart-version> -n velai --reset-then-reuse-values \
  --set mcp.prometheus.enabled=true \
  --set mcp.prometheus.image=velai-shared/mcp-prometheus:<version>
kubectl -n velai rollout status deploy/velai-mcp-prometheus
```

- **Use `--reset-then-reuse-values`** (Helm 3.14+), not `--reuse-values`. Upgrading from a chart
  version without MCP support with `--reuse-values` skips the new `mcp` defaults; the chart then
  stops with an error that says so.
- **No registry to set.** The image is `image.registry` (from your install) + `mcp.<name>.image`.
- **Credentials** come from the Admin Console. Add the connection under Integrations, bind it to
  the RCA agent, and set `mcp.settingsScope` to that agent's scope: `rca` (the default) or
  `agent-instances/rca/<instance>` for a named instance. This needs `secretBackend` and
  `externalSecrets.enabled=true`. Each server receives only its own keys from that scope, never
  the LLM or Slack credentials stored beside them. Environment is read at start, so after changing
  a credential run `kubectl -n velai rollout restart deploy/velai-mcp-<name>`.
- **The Kubernetes server needs a cluster admin to install.** It reads pods, events, logs and
  workloads across all namespaces (read-only; never Secrets or ConfigMaps), so the chart creates
  a ClusterRole and ClusterRoleBinding. Someone with admin rights on the `velai` namespace only
  gets `cannot get resource "clusterroles"` from Helm. It authenticates with its own
  ServiceAccount, so no kubeconfig is needed for the cluster it runs in.
- **Caller token.** The servers refuse tool calls without `MCP_AUTH_TOKEN`, which the chart
  generates into the `velai-internal` Secret next to `INTERNAL_API_TOKEN`. An RCA agent in the same
  release gets it automatically. Without it the servers still answer `/health`.
- **Health.** Each enabled server appears on the console dashboard under **MCP health**: green
  when up and configured, amber "Degraded" when it runs but its credentials are missing or wrong.

## 6. Licensed agents (optional)

Conversation, RCA and Remediation are paid add-ons, off by default. Enable one only when your
licence includes it, and add it to `externalSecrets.agents` so it receives its configuration:

```bash
helm upgrade velai velai/velai --version <chart-version> -n velai --reset-then-reuse-values \
  --set rca.enabled=true --set rca.image=velai-shared/rca-agent:<version> \
  --set 'externalSecrets.agents={orchestrator,oncall,rca}'
```

- **RCA** uses the chart Redis (DB 1) and a Qdrant vector store the chart deploys with it
  (`qdrant.persistence`, 10Gi by default). Its alert webhook requires `RCA_API_KEY`, generated into
  the `velai-agent-keys` Secret; the orchestrator and on-call agent in the same release get it
  automatically. Its tools are the MCP servers above (`mcp.settingsScope` = the RCA agent's scope).
- **Remediation** deploys with an embedding service and shares the RCA agent's Qdrant and Redis,
  so enable it on the release that runs `rca`. It can act only in `remediation.allowedNamespaces`
  (one namespaced Role each); empty = it plans but every action is refused.
- **Named instances / tenants.** The Admin Console can run extra copies of an agent, each with its
  own configuration (`<agent>.settingsScope`, e.g. `agent-instances/rca/<name>`), as a separate
  release in its own namespace with the Console, orchestrator, on-call and Postgres turned off. Its
  instance and tenant pages print the exact commands. Object names stay `velai-*` (the MCP
  hostnames the console configures), so it's one release per namespace. Set
  `pullRefresh.enabled=true` + `pullRefresh.consoleNamespace=<console namespace>` on such a release
  so the console keeps its image-pull secret refreshed; it needs a copy of the `velai-license`
  Secret. Set `consoleAccess.namespace=<console namespace>` (and `consoleAccess.serviceAccount`
  when the console's ServiceAccount has another name) so the instance page's **Save & Apply** can
  force-sync and restart the release: it grants that ServiceAccount a Role
  (`<fullname>-console-apply`) on this release's ExternalSecrets and agent Deployments only. Each
  instance is its own release, so several instances of one agent keep separate credentials.

## 6b. Meeting bot + live transcript (Vexa)

On by default together with the on-call agent (`vexa.enabled: true`). When on-call opens a war room
it starts a meeting bot (Google Meet / Teams / Zoom) that records the call, transcribes it with
whisperlive and feeds the transcript into the incident summaries.

| Pod | What |
|---|---|
| `velai-vexa-bot-manager` | starts one bot Job per live meeting (Role: Jobs create/get/list/delete; Secrets create/patch/delete, namespace-wide because the names are created at run time) |
| `velai-whisperlive` | speech-to-text, on CPU |
| `velai-transcription-collector` | stores transcript segments in Redis for on-call |
| `velai-vexa-bot-prewarm` | one idle pod per node keeping the bot image cached (refreshed nightly) |
| `vexa-bot-…` (Job) | the bot itself, one per live meeting, created at runtime |

**Before installing:** whisperlive needs a node with about **3Gi free memory** (6Gi limit) and its image is about
**6GB**; each live meeting adds a bot pod (250m CPU / 1Gi). Place whisperlive with
`vexa.whisperLive.nodeSelector` / `tolerations` / `affinity` if you use a dedicated node pool. The bot needs
outbound access to the meeting provider. Set `vexa.enabled=false` for a text-only on-call agent.

The bot leaves after 2 hours of meeting (`vexa.botManager.maxActiveMs`). If you raise it, raise
`vexa.botManager.jobActiveDeadlineSeconds` too, or Kubernetes stops the bot before it saves the transcript.

### Signed-in bot (optional)

Google Meet refuses most guest bots at "Ask to join". With `vexa.botManager.authenticated=true` every bot
joins as one Google account. The account's browser session lives in an in-cluster SeaweedFS S3 store
(`vexa.sessionStore`, Apache-2.0; image `velai-shared/seaweedfs`, SeaweedFS 4.56 with its Alpine packages
upgraded). Bots only read it. A CronJob refreshes it every 6 hours. It needs bot, bot-manager and seaweedfs
images from VELAI-38 or later.

1. Create the Secret. It has six keys, each 16 to 128 characters of `[A-Za-z0-9/+=._-]`:

   ```sh
   kubectl -n <ns> create secret generic <secret-name> \
     --from-literal=adminAccessKey="$(openssl rand -hex 20)" --from-literal=adminSecretKey="$(openssl rand -hex 20)" \
     --from-literal=rwAccessKey="$(openssl rand -hex 20)"    --from-literal=rwSecretKey="$(openssl rand -hex 20)" \
     --from-literal=roAccessKey="$(openssl rand -hex 20)"    --from-literal=roSecretKey="$(openssl rand -hex 20)"
   ```

2. Install with `vexa.sessionStore.enabled=true`, `vexa.sessionStore.existingSecret=<secret-name>` and
   `vexa.botManager.authenticated=true`. Use an encrypted `vexa.sessionStore.storageClass`: the volume holds
   a live Google session.
3. Sign in once. The provision CronJob is suspended; start it by hand and sign in through a port-forward.
   Object names start with `velai`, whatever the release name; if you set `fullnameOverride`, use that
   value instead, here and in the commands below:

   ```sh
   kubectl -n <ns> create job --from=cronjob/velai-vexa-session-provision vexa-session-provision-$(date +%s)
   kubectl -n <ns> port-forward pod/<that Job's pod> 9222:9222
   # In local Chrome: chrome://inspect → Configure → localhost:9222 → inspect the page → sign in.
   ```

The DevTools port listens on 127.0.0.1 in the pod, so only a port-forward reaches it. Until the first
sign-in, bot starts fail with `503 auth_session_missing`. If the bundled Redis restarts, it loses the
pointer to the current session; the next bot start restores it from the newest complete session in the store
(bot-manager reads the store with the read-only key). With
`networkPolicy.egress.restrict=true` the refresher reaches Google through the egress proxy; that path is not
yet tested.

**Replacing the store's volume.** The store's PVC holds the only copy of the Google session. A new volume
(a `storageClass` change, a resize the class cannot do in place, a deleted PVC) starts empty: no bucket and no
session, and signed-in bots fail until you sign in again.

A plain Job (not a Helm hook) creates the bucket. Its name hashes its spec and `vexa.sessionStore.storageClass`
and `size`, so a new volume from a change to those values gets the bucket on the next upgrade. A bound PVC's
`storageClass` cannot change, so replace the PVC first. Delete the Job too: if you already ran `helm upgrade`
and it failed on the PVC, Helm still created the new Job, which ran against the old store and does not run
again:

```sh
kubectl -n <ns> scale deployment/velai-vexa-session-store --replicas=0
kubectl -n <ns> delete pvc velai-vexa-session-store
kubectl -n <ns> delete job -l app.kubernetes.io/component=vexa-session-store-init
helm upgrade <release> ...     # Helm creates the PVC, the store and the bucket Job
```

If you replace the volume with the same values (delete the PVC by hand, wipe the disk), the Job name does not
change and the Job does not run again. Delete it before the upgrade, or the provision Job fails after the
sign-in (its key cannot create buckets):

```sh
kubectl -n <ns> delete job -l app.kubernetes.io/component=vexa-session-store-init
helm upgrade <release> ...     # same values; Helm creates the Job again
```

Then run the provision Job again (step 3). A snapshot restore of the volume keeps the bucket and the session;
it needs neither step.

## 7. Observability (traces, metrics, container logs)

On by default (`observability.enabled: true`). The chart runs an in-cluster stack in the release
namespace and points every agent and MCP server at it:

| Component | What it does |
|---|---|
| OTel Collector | receives the agents' OTLP traces, metrics and logs |
| OpenSearch + OpenSearch Dashboards | stores traces (`ss4o_traces-*`) and container logs (`ss4o_logs-*`); 30-day retention |
| Prometheus + Grafana | stores metrics; Grafana ships the VelAI dashboards (folder **VelAI**) |
| `otel-agent` DaemonSet | per-node pod CPU / memory |
| `otel-logs` DaemonSet | ships every container's stdout/stderr in this namespace to OpenSearch |

**Before installing:**

- **cluster-admin** is needed: the stack creates two ClusterRoles (`otel-agent` reads node stats,
  Prometheus discovers pods).
- **Three PVCs** are created (OpenSearch 20Gi, Prometheus 4Gi, Grafana 4Gi) from the default
  StorageClass; set `observability.*.persistence.storageClass` otherwise. The OpenSearch size
  can't be changed through values after install — grow its PVC instead.
- **`otel-logs` runs as root (uid 0)** with a read-only `hostPath` of `/var/log/pods`, because the
  kubelet writes pod logs root-owned. All capabilities are dropped and its filesystem is
  read-only, but a namespace enforcing the Pod Security `baseline`/`restricted` profile will
  reject it — set `observability.logs.enabled=false` there.
- The images are public (Docker Hub, ghcr.io). Mirror them and override the `observability.*.image`
  values if your cluster can't pull from there.
- Traces can contain model prompts/completions and logs contain whatever the agents print; agree
  `observability.opensearch.retention.days` with your data-protection requirements.

**Open the UIs** (passwords are generated into the `velai-observability` Secret):

```bash
kubectl -n velai get secret velai-observability -o jsonpath='{.data.GRAFANA_ADMIN_PASSWORD}' | base64 -d; echo
kubectl -n velai port-forward svc/velai-observability-grafana 3000:3000        # Grafana, user admin
kubectl -n velai get secret velai-observability -o jsonpath='{.data.OPENSEARCH_PASSWORD}' | base64 -d; echo
kubectl -n velai port-forward svc/velai-observability-dashboards 5601:5601     # OpenSearch Dashboards, user admin
```

In OpenSearch Dashboards create the index pattern `ss4o_logs-*` and use **Discover** for logs.
Only log lines written after `otel-logs` starts are shipped.

To publish the UIs, set `observability.ingress` (TLS required; put an authenticating proxy in
front — Prometheus has no login of its own; Dashboards asks for an OpenSearch user). For a lighter
install without any of this, set `observability.enabled=false`.

## What each agent needs (handled by the chart)

| You enable | The chart also deploys / wires | Notes |
|---|---|---|
| (default) orchestrator, on-call, console | Redis Stack (password), PostgreSQL, ESO; agent URLs; observability; meeting bot (Vexa) | |
| `rca.enabled` | Qdrant (API key), Redis DB 1, memory-retention CronJob; orchestrator + on-call get `RCA_BASE_URL` + `RCA_API_KEY` | enable MCP servers so RCA has tools |
| `remediation.enabled` | Qdrant, embedding service, nightly ingest CronJob; orchestrator gets `REMEDIATION_BASE_URL` | set `remediation.allowedNamespaces` to let it act |
| `conversation.enabled` | MCP token; on-call URL when on-call is in the release | |
| `mcp.<name>.enabled` | MCP token Secret; config from `mcp.settingsScope` | `kubernetes` adds a ClusterRole |
| any agent + `externalSecrets.enabled` | its config ExternalSecrets — every enabled agent is added to `externalSecrets.agents` automatically | |

The install stops with a clear message for combinations that can't work (e.g. RCA, remediation or
the meeting bot without Redis), and `helm install` prints warnings for risky ones (RCA without MCP
servers, licensed agents without any configuration source).

## Durable state database (Admin Console)

The Admin Console, orchestrator and on-call agent share one PostgreSQL database (chat history,
saved analyses, short incident IDs, on-call state). By default that's the in-chart PostgreSQL
(`postgresql.enabled`). To use your own: in the console open **Admin Configuration → Durable state
database**, save the DSN, then restart the console and **Save & Apply** the agents — the saved DSN
replaces the in-chart one for all three (needs `externalSecrets.enabled`). You can then set
`postgresql.enabled=false` to stop the in-chart database (copy its data first if you need it).
The DSN is synced into the Secret `<fullname>-console-db` (key `DATABASE_URL` only) and only in the
release that runs the console, orchestrator or on-call: agent instance namespaces never receive it.
Settings themselves (LLM keys, integrations, users) are not in this database: they live in the
secret backend you chose (`secretBackend`).

## Incident Flow (Admin Console)

The console's Incident Flow view shows each agent step of an incident (which step ran, failed, and
which tool / query it used). The agents write those steps to an OpenSearch index you choose: in the
console open **Admin Configuration → OpenSearch**, enter URL, user, password and events index (e.g.
`velai-incident-events`), save, then **Save & Apply** (or restart the agents) so they pick it up.
Needs `externalSecrets.enabled` (the values reach the orchestrator, on-call, RCA and conversation agents
through ESO; only those four values, never the rest of the console's configuration: where the backend
keeps the console's settings as one entry, ESO reads it in memory and writes only those keys — this
uses ESO output templates, so a cluster-provided ESO must be 0.9 or newer; on ESO 0.17+, which serves only
`external-secrets.io/v1`, the chart switches to v1 automatically — set `externalSecrets.apiVersion` for
GitOps renders). You can point it
at the in-chart OpenSearch (`https://velai-observability-opensearch.<namespace>.svc:9200`: the full name, so agents in
instance namespaces resolve it too; user `velai-events`, password = key `OPENSEARCH_EVENTS_PASSWORD` of
the `velai-observability` Secret, events index `velai-incident-events`) or your own. `velai-events` may only
read and write indices matching `observability.opensearch.eventsIndexPattern` (default
`velai-incident-events*`), so it can't read traces or logs. The in-chart OpenSearch uses a self-signed certificate:
set `adminConsole.opensearch.verifySsl=false` (or `caBundle`) so the console can read the events.

The agents receive the Incident Flow connection as `VELAI_EVENTS_URL` / `_USER` / `_PASSWORD` /
`_INDEX`, separate from the `OPENSEARCH_URL` / `_USER` / `_PASSWORD` the RCA and conversation agents
use to search your logs. Orchestrator and on-call also get it under the `OPENSEARCH_*` names today's
images read. **Known gap until the VelAI step-event code reads `VELAI_EVENTS_*`:** RCA and
conversation steps don't appear in Incident Flow yet (they no longer write events into your log
cluster either).

## OpenSearch security (observability)

With `observability.opensearch.security.enabled` (default) OpenSearch does **not** use its demo
configuration (whose certificates and admin client certificate have publicly known keys, and whose
demo users have well-known passwords). Instead:
- TLS certificates come from a private CA the chart generates once into
  `<fullname>-observability-tls` (or `observability.opensearch.tls.existingSecret`); it also holds an
  `admin.pem` / `admin-key.pem` client certificate (the superadmin credential) used only by the
  security-sync Job below.
- Only four users exist, each with a generated password in `<fullname>-observability`:
  `admin` (retention job; people signing in to Dashboards), `kibanaserver` (the Dashboards server),
  `velai-events` (Incident Flow: the events index only) and `velai-collector` (the collector:
  writes `ss4o_*` traces and logs only). An init container hashes
  them at pod start, so nothing secret is rendered into a manifest.
- OpenSearch itself loads these users only into an empty security index (its first start). The
  `<fullname>-observability-security-sync-r<revision>` Job (`observability.opensearch.securitySync`,
  default on) runs on every install and upgrade and creates or updates **only** VelAI's objects:
  the four users above, the roles `velai_events` / `velai_collector` and their role mappings. It
  uses the security REST API, one object per call, with the admin client certificate. So a
  rotated password in the Secret or a user added by a chart upgrade takes effect, while
  **users, roles and mappings you add in Dashboards (Security) are kept.** A VelAI user whose
  password still works is not rewritten; a repeat run changes nothing. If any object fails, the
  Job lists it and ends Failed (`kubectl logs job/<name>`); re-running is safe. `helm upgrade`
  does not wait for it. Under GitOps (revision stays 1) it runs once: recreate the Job after
  changing passwords.
- Requirements: with `observability.opensearch.tls.existingSecret`, the Secret must also hold
  `admin.pem` / `admin-key.pem`. If the chart can read that Secret at install it refuses to
  install without them; otherwise the Job stops with the same message. The Job verifies the
  node certificate against `root-ca.pem`, including the hostname, so `node.pem` needs the DNS
  name `<fullname>-observability-opensearch`. Set `securitySync=false` to manage users yourself.
- Security of the admin certificate: it is mounted read-only only into the short-lived sync pod
  (no service-account token, the CA and admin pair only, never the node key). curl reads it in
  place; it is never copied, logged or put on a command line. Passwords reach the pod as
  `secretKeyRef` env and go to curl and `hash.sh` through stdin or an env-var name, not argv.
  Anyone who can read Secrets or create pods in this namespace could already read that
  certificate. The Job does not widen that, but keep namespace RBAC tight.

## Sizing and changes from 0.4.x

A default 0.5.0 install (console, orchestrator, on-call) requests about **1.5 vCPU / 7.3 GiB**,
plus three per-node DaemonSets (log and metrics agents, meeting-bot image cache: about 0.1 vCPU /
0.3 GiB per node). 0.4.4 requested about 0.4 vCPU / 0.9 GiB. Most of the difference is the
observability stack (OpenSearch, Dashboards, Prometheus, Grafana, collector: ~0.6 vCPU / 2.4 GiB)
and the meeting bot (bot manager, whisperlive, collector: ~0.45 vCPU / 3.5 GiB; each live meeting
adds a bot pod of 0.25 vCPU / 1 GiB; every on-call **instance** added from the console runs its own
meeting-bot stack, so add ~0.45 vCPU / 3.5 GiB per on-call instance). RCA adds ~0.35 vCPU / 3.25 GiB (rca-agent 3Gi/4Gi + Qdrant).
Volumes: PostgreSQL 5 GiB, OpenSearch 20 GiB, Prometheus 4 GiB, Grafana 4 GiB, and with RCA Qdrant
10 GiB + 2 GiB snapshots. Plan for at least 8 vCPU / 32 GiB allocatable for the full product.

Turning a new feature's flag off removes that feature, but a 0.5.0 install with every new flag off
is **not** byte-identical to 0.4.4:
- Redis is Redis Stack with a generated password, extra args, probes and a `/data` emptyDir, and
  the orchestrator gets `CORRELATION_STORE=redis` whenever Redis exists.
- rca-agent requests 3Gi / limit 4Gi (was 512Mi / 2Gi).
- Pods run hardened (`security.hardened`), and orchestrator / on-call use protected images.
- New install-time checks fail combinations that can't work: RCA / remediation / Vexa / the Redis
  queue without Redis, `replicas` pinned while the HPA is on, `egress.restrict` without
  NetworkPolicies, Dashboards ingress without the security plugin.
- Orchestrator and conversation have an HPA (1–2 replicas) by default.

## What Save & Apply does not refresh

The console's **Save & Apply** force-syncs and restarts the agent you are editing (and, for RCA, its
MCP servers). It does **not** refresh:
- **Incident Flow / durable-database settings** (Admin Configuration → OpenSearch, Durable state
  database): they sync on `externalSecrets.refreshInterval` (default 1h). To apply them now:
  ```bash
  kubectl -n velai annotate externalsecret velai-events-opensearch velai-console-db \
    force-sync=$(date +%s) --overwrite        # on aws also: velai-events-opensearch-secret
  kubectl -n velai rollout restart deploy/velai-admin-console deploy/velai-orchestrator deploy/velai-oncall
  ```
  (and Save & Apply each RCA / conversation agent, so they pick up the Incident Flow values).
- **Meeting transcription settings** for whisperlive (TRANSCRIBE_*, saved on the On-call page): after
  Save & Apply on On-call, also run `kubectl -n velai rollout restart deploy/velai-whisperlive`.

## GitOps (ArgoCD, Flux, `helm template`)

On first install the chart **generates** passwords and tokens and, on every upgrade, reads them back
from the cluster with Helm's `lookup`. GitOps tools render the chart **without cluster access**, so
`lookup` returns nothing and every sync generates **new** values. OpenSearch and Grafana keep the
first password on their volumes, so logins fail; Redis clients and the server disagree until
everything restarts. Plain `helm install` / `helm upgrade` is not affected.

For GitOps, pre-create these Secrets (with your secret tooling, e.g. Sealed Secrets or ESO) and set:

| Value | Secret keys | Needed when |
|---|---|---|
| `internalToken.existingSecret` | `INTERNAL_API_TOKEN`, `MCP_AUTH_TOKEN` | always |
| `observability.existingSecret` | `OPENSEARCH_PASSWORD`, `OPENSEARCH_BASIC_AUTH` (base64 of `admin:<password>`), `GRAFANA_ADMIN_PASSWORD`, `OPENSEARCH_DASHBOARDS_PASSWORD`, `OPENSEARCH_EVENTS_PASSWORD`, `OPENSEARCH_COLLECTOR_PASSWORD`, `OPENSEARCH_COLLECTOR_BASIC_AUTH` (base64 of `velai-collector:<password>`) | observability on (the console release) |
| `observability.opensearch.tls.existingSecret` | `root-ca.pem`, `node.pem`, `node-key.pem`, `admin.pem`, `admin-key.pem` (+ `nodeDn` / `adminDn` if your subjects differ) | OpenSearch security on |
| `redis.existingSecret` | `REDIS_PASSWORD` | in-chart Redis with `redis.auth` |
| `vexa.existingSecret` | `BOT_CALLBACK_TOKEN` | on-call with the meeting bot |
| `agentKeys.existingSecret` | `RCA_API_KEY`, `QDRANT_API_KEY` | RCA or remediation |
| `postgresql.externalUrl` | — (a full DSN) | the in-chart PostgreSQL builds its DSN from a looked-up password, so use your own database |

Set `gitops.requireExistingSecrets=true` to make the render fail while any of these would still be
generated. A `helm install --dry-run` without cluster access also prints this list as a warning.

## Key values

| Key | Default | Notes |
|---|---|---|
| `image.registry` | `registry.guhatek.com` | the VelAI registry host (change only to mirror) |
| `imagePullSecrets` | `[]` | docker-registry secret name(s) |
| `license.existingSecret` | `velai-license` | licence bundle secret |
| `license.clusterUid` | `""` | set to bind Guard 1 to this cluster (else read in-cluster) |
| `orchestrator.protected.enabled` / `oncall.protected.enabled` | `true` | RAM tmpfs for protected (sealed) agent images |
| `internalToken.existingSecret` | `""` | agents' shared internal + MCP tokens (`INTERNAL_API_TOKEN`, `MCP_AUTH_TOKEN`); generated + kept when empty |
| `mcp.<name>.enabled` / `mcp.<name>.image` | `false` / `velai-shared/mcp-<name>:latest` | built-in MCP servers: `kubernetes`, `prometheus`, `newrelic`, `opensearch`, `gitlab` |
| `mcp.settingsScope` | `rca` | console scope the MCP credentials are synced from |
| `mcp.protected.enabled` | `true` | the published MCP images are protected (sealed) builds |
| `conversation` / `rca` / `remediation` `.enabled` / `.image` | `false` / `velai-shared/<agent>:latest` | licensed agents (section 6); `rca`/`remediation` add Qdrant, `remediation` the embedding service |
| `<agent>.settingsScope` | `""` (= the agent key) | console scope an agent's config is synced from (`oncall`, `conversation`, `rca`, `remediation`) |
| `remediation.allowedNamespaces` | `[]` | namespaces the remediation agent may act in |
| `pullRefresh.consoleNamespace` | `""` | release without its own console: the console namespace that refreshes its pull secret |
| `consoleAccess.namespace` / `.serviceAccount` | `""` / `""` (= this release's SA name) | release without its own console: the console that may Save & Apply it (Role `<fullname>-console-apply`: get/patch on its ExternalSecrets and agent Deployments) |
| `adminConsole.oidc.*` / `allowedDomain` | `""` | generic OIDC SSO (Google/JumpCloud/Okta) |
| `adminConsole.ssoAllowedEmails` / `requireAssignedRole` / `signinUrl` / `chatHistoryTurns` | `""` / `false` / `""` / console default (5) | SSO address allow-list, reject users without a role, central sign-in page, chat context length — passed only when set |
| `adminConsole.oidc.roleGroups` | `""` | IdP group → console role, e.g. `velai-admins=admin,velai-ops=operator,velai-viewers=member` (highest wins; a Users-page assignment overrides) |
| `adminConsole.ingress.*` | disabled | expose the console |
| `adminConsole.ingress.orchestratorPaths` | `[]` | paths on the console host routed to the orchestrator, e.g. `["/webhook"]` for alerts |
| `adminConsole.rbac.extraDeployments` | `[]` | foreign-owned or standalone Deployment names the console may `patch` (Save & Apply restart, on/off scale) |
| `adminConsole.rbac.extraExternalSecrets` | `[]` | foreign-owned ExternalSecret names the console may `get`/`patch` (Save & Apply force-sync) |
| `postgresql.enabled` | `true` | in-cluster DB; set `externalUrl` to use your own |
| `vexa.enabled` | `true` | meeting bot + live transcript with the on-call agent (section 6b) |
| `vexa.*.image` | `velai-shared/<name>` (no tag) | an untagged Vexa image takes the on-call image's tag (`oncall.image`), so pinning on-call pins the meeting bot; add a tag to pin one explicitly |
| `vexa.whisperLive.resources` / `.nodeSelector` | 3Gi/6Gi, `{}` | speech-to-text sizing and placement (CPU only) |
| `vexa.botManager.maxConcurrentBots` | `15` | simultaneous meetings |
| `redis.enabled` | `true` | in-cluster Redis Stack (RediSearch + RedisJSON — required by the RCA agent's checkpointer) |
| `redis.auth` / `redis.existingSecret` | `true` / `""` | Redis password, generated into `<fullname>-redis-auth` and kept across upgrades |
| `redis.url` | `""` | use your own Redis Stack instead (`redis.enabled=false`); the password in this URL is visible in the pod spec |
| `security.hardened` | `true` | no privilege escalation, all capabilities dropped, RuntimeDefault seccomp on the VelAI workloads + Redis; non-root uid 10001, startup probe and preStop drain on orchestrator / on-call / console |
| `security.readOnlyRootFilesystem` | `true` | read-only root filesystem (+ `/tmp` emptyDir) for orchestrator, on-call and conversation |
| `orchestrator.autoscaling.enabled` / `conversation.autoscaling.enabled` | `true` (min 1, max 2) | CPU HPA (target 70%); takes the replica count over from the Admin Console's on/off switch; without Redis the orchestrator runs one fixed replica; needs metrics-server to scale up (without it the agent stays at 1); setting `<agent>.replicas` while it is on fails the install (use min/maxReplicas) |
| `podDisruptionBudget.enabled` | `true` | PDB (maxUnavailable 1) for agents with autoscaling on; nothing rendered otherwise |
| `resourceGovernance.limitRange.enabled` / `.quota.enabled` | `false` / `false` | namespace LimitRange defaults + ceiling, ResourceQuota totals; enable the LimitRange first |
| `qdrant.persistence.snapshotsSize` | `2Gi` | `/qdrant/snapshots` volume (Qdrant runs non-root as uid 1000 with `security.hardened`) |
| `orchestrator.queueBackend` | `inproc` | `redis` = durable alert queue (Redis Streams, at-least-once) |
| `adminConsole.prometheusUrl` | `""` | Prometheus for the console's metric cards; empty = the in-chart one |
| `adminConsole.opensearch.verifySsl` / `caBundle` | console default (verify) / `""` | TLS on the console's Incident Flow query; `false` for the in-chart (self-signed) OpenSearch |
| `gitops.requireExistingSecrets` | `false` | fail the render while a password/token would be generated (GitOps, see above) |
| `agentKeys.existingSecret` | `""` | your own Secret with `RCA_API_KEY` + `QDRANT_API_KEY` |
| `rca.memoryRetention.enabled` / `.days` | `true` / `90` | daily CronJob deleting RCA memory (Qdrant) older than `days`; `dryRun: true` to preview |
| `rca.resources` | `3Gi` / `4Gi` memory | raised from 512Mi / 2Gi to the dev size; needs a node with 3Gi free |
| `networkPolicy.enabled` | `true` | default-deny ingress for VelAI pods + per-component allows (datastores, MCP servers, agent APIs reachable only by their callers); needs an enforcing CNI |
| `networkPolicy.ingressControllerNamespaces` / `publicIngressCidrs` | `[]` / `[]` (= any source) | optionally admit console / webhook / Slack traffic only from your ingress controller namespace or load-balancer CIDRs |
| `networkPolicy.rcaWebhookNamespaces` | `[]` (= RCA port public like the rows above) | admit the RCA alert webhook port only from these namespaces (e.g. `monitoring` for Alertmanager; add the ingress controller's if alerts come through an Ingress). Not path-level: those sources still reach RCA's unauthenticated `/`, `/healthz`, `/health`, `/ready`, `/api/license/status`, `/metrics` |
| `egressProxy.enabled` | `false` | squid forward proxy with a destination allowlist; agents get `HTTP(S)_PROXY`. Add your LLM provider etc. to `egressProxy.extraAllowlist` |
| `networkPolicy.egress.restrict` | `false` | only DNS, in-namespace, `egress.vpcCidrs` and the proxy are reachable (needs `egressProxy.enabled` + `networkPolicy.enabled`); enable after the proxy log shows no needed DENIED hosts |
| `observability.enabled` | `true` | in-cluster OTel Collector, OpenSearch, Prometheus, Grafana (section 7) |
| `observability.standalone` / `remoteEndpoint` | `false` / `""` | the stack runs only in the release with the Admin Console; agent-instance releases export to it (via `consoleAccess.namespace`) and its log shipper also collects their namespaces (`velai-<type>-<name>`). `standalone=true` for a separate cluster |
| `observability.logs.enabled` | `true` | ship container logs to OpenSearch (`otel-logs` DaemonSet, runs as root) |
| `observability.opensearch.retention.days` | `30` | delete trace/log indices older than this |
| `observability.opensearch.persistence.size` | `20Gi` | OpenSearch volume (traces + logs); not changeable after install |
| `observability.existingSecret` | `""` | pre-created Secret with `OPENSEARCH_PASSWORD`, `OPENSEARCH_BASIC_AUTH`, `GRAFANA_ADMIN_PASSWORD`; generated + kept when empty |
| `observability.ingress.*` | disabled | publish Grafana / Dashboards / Prometheus (TLS required) |

Full list: [`values.yaml`](values.yaml).

## Troubleshooting / gotchas

- **Overriding an image tag** — the image is composed as `image.registry` + `<component>.image`, so override the component key, e.g. `--set adminConsole.image=velai-shared/admin-console:<version>` (also `orchestrator.image`, `oncall.image`). There is **no** `images.adminConsole` value — setting it is silently ignored and the old tag stays.
- **Changing a ServiceAccount's IRSA role ARN** (`serviceAccount.annotations.eks.amazonaws.com/role-arn`, or the same under `external-secrets.serviceAccount.annotations`) does **not** restart the pods. IRSA injects `AWS_ROLE_ARN` at pod admission, so a running pod keeps the old value — `kubectl -n <ns> rollout restart deploy/<name>` after the change. Symptom of a stale/placeholder ARN: `botocore ParamValidationError: Invalid length for parameter RoleArn` in the pod logs, and AWS-backed pages (Admin Configuration, Add-an-Agent) failing.
- **`helm upgrade --reuse-values`** carries the previous release's values but can drop keys across chart-version changes (e.g. `externalSecrets.paramsStore`/`secretsStore` rendering as `null`). For anything non-trivial, keep your overrides in a values file and pass `-f my-values.yaml` instead.
- **AWS secret backend** — the chart creates the ClusterSecretStores for azure/gcp/oci/vault, but **not** for AWS: create `aws-parameter-store` + `aws-secrets-manager` ClusterSecretStores yourself (pointed at the ESO controller's IRSA SA), and the console + ESO SAs need read/write on `ssm:/velai/*` and `secretsmanager:velai/*`. Give those stores the same `spec.conditions[].namespaceRegexes` the chart sets on its own stores (`^velai$`, `^velai-(oncall|conversation|rca|remediation)-.+$`), so other namespaces can't read VelAI settings through them.

- **A pod fails after upgrading to 0.5.0 with a permission / read-only filesystem error** — the workloads are hardened by default (`security.hardened`). Set `security.readOnlyRootFilesystem=false` first; if it still fails, `security.hardened=false` restores the 0.4.x pod settings. Please report which pod and error.

## Uninstall

```bash
helm uninstall velai -n velai
# the generated Postgres password, internal token and agent key secrets are kept by design; delete manually if wanted:
kubectl -n velai delete secret velai-postgresql velai-internal velai-agent-keys velai-observability
# the OpenSearch and Prometheus volumes are kept too (StatefulSet PVCs); delete them to drop stored traces/logs/metrics:
kubectl -n velai delete pvc data-velai-observability-opensearch-0 data-velai-observability-prometheus-0
```
