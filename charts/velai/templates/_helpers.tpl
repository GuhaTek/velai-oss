{{- define "velai.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/* "true" when the in-chart Redis is deployed: redis.enabled AND something in this release uses it
     (console, orchestrator, on-call, RCA, remediation, the meeting bot). A conversation-only
     instance release has no Redis client, so it gets no idle Redis Stack. */}}
{{- define "velai.redisDeployed" -}}
{{- $v := .Values -}}
{{- if and $v.redis.enabled (or $v.adminConsole.enabled $v.orchestrator.enabled $v.oncall.enabled ($v.rca | default dict).enabled ($v.remediation | default dict).enabled) -}}true{{- end -}}
{{- end -}}

{{/* Guard for `helm upgrade --reuse-values` across chart versions: Helm then uses the OLD release's
     values instead of this chart's defaults, so whole sections added in 0.5.0 are missing and the
     templates would die on a raw nil pointer. Called from velai.fullname, which every template
     includes first, so this message is what the user sees. */}}
{{- define "velai.valuesGuard" -}}
{{- $missing := list -}}
{{- range $k := list "observability" "vexa" "security" "networkPolicy" "egressProxy" "podDisruptionBudget" "resourceGovernance" "gitops" "agentKeys" }}
{{- if not (kindIs "map" (index $.Values $k)) }}{{- $missing = append $missing $k -}}{{- end }}
{{- end }}
{{- if $missing }}
{{- fail (printf "values for %s are missing: this looks like `helm upgrade --reuse-values` from an older chart version, which reuses the old values instead of this chart's defaults. Upgrade with --reset-then-reuse-values (Helm 3.14+), or pass your values files with -f." (join ", " $missing)) }}
{{- end }}
{{- end -}}

{{- define "velai.fullname" -}}
{{- include "velai.valuesGuard" . -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s" (include "velai.name" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{- define "velai.labels" -}}
app.kubernetes.io/name: {{ include "velai.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" }}
{{- end -}}

{{- define "velai.serviceAccountName" -}}
{{- if .Values.serviceAccount.create -}}
{{- default (include "velai.fullname" .) .Values.serviceAccount.name -}}
{{- else -}}
{{- default "default" .Values.serviceAccount.name -}}
{{- end -}}
{{- end -}}

{{- define "velai.image" -}}
{{- printf "%s/%s" (.registry | trimSuffix "/") .image -}}
{{- end -}}

{{/* Common env shared by every agent: licence + cluster binding. */}}
{{- define "velai.licenseEnv" -}}
{{- if .Values.license.clusterUid }}
- name: VELAI_CLUSTER_UID
  value: {{ .Values.license.clusterUid | quote }}
{{- end }}
{{- end -}}

{{/* VELAI_AGENT_VERSION, reported in licence check-ins (OneGT's version column): the image tag,
     e.g. velai-shared/orchestrator:0.1.535 -> 0.1.535. Images are reused byte-for-byte across
     releases, so the version can't be baked in; the tag is what's actually running. Omitted
     for a digest-pinned or untagged ref. Call with the component's image value. */}}
{{- define "velai.versionEnv" -}}
{{- $ref := toString . -}}
{{- $last := last (splitList "/" $ref) -}}
{{- if and (not (contains "@" $ref)) (contains ":" $last) }}
- name: VELAI_AGENT_VERSION
  value: {{ last (splitList ":" $last) | quote }}
{{- end }}
{{- end -}}

{{/* Secret-backend env for the Admin Console (which WRITES config to the backend). SECRET_BACKEND
     plus the non-secret connection params for the chosen provider. Blank backend => only
     SECRET_BACKEND="" so the console starts unconfigured. */}}
{{- define "velai.secretBackendEnv" -}}
- name: SECRET_BACKEND
  value: {{ .Values.secretBackend | quote }}
- name: SETTINGS_PREFIX
  value: {{ .Values.externalSecrets.prefix | quote }}
{{- if eq .Values.secretBackend "aws" }}
{{- if .Values.aws.region }}
- name: AWS_REGION
  value: {{ .Values.aws.region | quote }}
{{- end }}
{{- else if eq .Values.secretBackend "vault" }}
- name: VAULT_ADDR
  value: {{ .Values.vault.addr | quote }}
- name: VAULT_MOUNT
  value: {{ .Values.vault.mount | quote }}
- name: VAULT_K8S_ROLE
  value: {{ .Values.vault.k8sRole | quote }}
- name: VAULT_K8S_AUTH_PATH
  value: {{ .Values.vault.k8sAuthPath | quote }}
{{- else if eq .Values.secretBackend "azure" }}
- name: AZURE_VAULT_URL
  value: {{ .Values.azure.vaultUrl | quote }}
{{- else if eq .Values.secretBackend "gcp" }}
- name: GCP_PROJECT
  value: {{ .Values.gcp.project | quote }}
{{- else if eq .Values.secretBackend "oci" }}
- name: OCI_AUTH
  value: {{ .Values.oci.auth | quote }}
- name: OCI_REGION
  value: {{ .Values.oci.region | quote }}
- name: OCI_VAULT_ID
  value: {{ .Values.oci.vault | quote }}
- name: OCI_COMPARTMENT_ID
  value: {{ .Values.oci.compartment | quote }}
- name: OCI_KEY_ID
  value: {{ .Values.oci.key | quote }}
{{- end }}
{{- end -}}

{{/* Per-agent config envFrom: the Secret(s) ESO syncs from the backend for this agent. Call with
     (dict "root" $ "agent" "<key>"). No-op unless externalSecrets is enabled. */}}
{{- define "velai.agentConfigEnvFrom" -}}
{{- $root := .root -}}
{{- $agent := .agent -}}
{{- if $root.Values.externalSecrets.enabled -}}
{{- $full := include "velai.fullname" $root -}}
- secretRef:
    name: {{ $full }}-{{ $agent }}-secrets
    optional: true
{{- if eq $root.Values.secretBackend "aws" }}
- secretRef:
    name: {{ $full }}-{{ $agent }}-params
    optional: true
{{- end }}
{{- end -}}
{{- end -}}

{{/* envFrom sources shared by every agent (all optional so the chart installs cleanly). */}}
{{- define "velai.commonEnvFrom" -}}
- secretRef:
    name: {{ .Values.license.existingSecret | quote }}
    optional: true
{{- if .Values.agentConfig.existingSecret }}
- secretRef:
    name: {{ .Values.agentConfig.existingSecret | quote }}
    optional: true
{{- end }}
{{- end -}}

{{/* INTERNAL_API_TOKEN for the Console, Orchestrator and On-call agent (see internal-token.yaml). */}}
{{- define "velai.internalTokenEnv" -}}
- name: INTERNAL_API_TOKEN
  valueFrom:
    secretKeyRef:
      name: {{ .Values.internalToken.existingSecret | default (printf "%s-internal" (include "velai.fullname" .)) | quote }}
      key: INTERNAL_API_TOKEN
{{- end -}}

{{/* Protected image wiring for an agent (call with (dict "p" <agent>.protected)): the loader
     unseals the compiled modules into this RAM-backed, exec-capable tmpfs. */}}
{{- define "velai.protectEnv" -}}
{{- if .p.enabled }}
- name: VELAI_PROTECT_TMPDIR
  value: /var/velai-mods
{{- end }}
{{- end -}}
{{- /* Both also take an optional `root` (the chart context): set, they add the shared MCP token
       mount (see velai.mcpTokenEnv). No subPath, so kubelet can update the file in place.
       And an optional `tmp` (bool): set, they add a writable /tmp emptyDir — required by a
       container with readOnlyRootFilesystem (see velai.agentSecurityContext). */ -}}
{{- define "velai.protectMount" -}}
{{- if or .p.enabled .root .tmp }}
volumeMounts:
{{- if .p.enabled }}
  - name: velai-mods
    mountPath: /var/velai-mods
{{- end }}
{{- if .tmp }}
  - name: tmp
    mountPath: /tmp
{{- end }}
{{- with .root }}
  - name: mcp-token
    mountPath: {{ include "velai.mcpTokenDir" . }}
    readOnly: true
{{- end }}
{{- end }}
{{- end -}}
{{- define "velai.protectVolume" -}}
{{- if or .p.enabled .root .tmp }}
volumes:
{{- if .p.enabled }}
  - name: velai-mods
    emptyDir:
      medium: Memory
      sizeLimit: {{ .p.tmpfsSize | quote }}
{{- end }}
{{- if .tmp }}
  - name: tmp
    emptyDir: {}
{{- end }}
{{- with .root }}
  - name: mcp-token
    secret:
      secretName: {{ include "velai.mcpTokenSecret" . | quote }}
      optional: false
      # 0444: the pods run as uid 1000 with no fsGroup, and Secret files are owned by root.
      defaultMode: 0444
      items:
        - key: MCP_AUTH_TOKEN
          path: token
{{- end }}
{{- end }}
{{- end -}}

{{/* Built-in MCP servers, in display order, with the exact keys each one reads from the settings
     scope: `params` are plain settings, `secrets` secret values. Each pod gets ONLY its own keys
     (per-key secretKeyRef), never the whole scope — which also holds LLM/Slack credentials. Adding
     a field to an integration in the Admin Console means adding its key here too. */}}
{{- define "velai.mcpCatalog" -}}
kubernetes:
  params:  [K8S_AUTH_METHOD, K8S_CONTEXT, K8S_API_SERVER]
  secrets: [KUBECONFIG_CONTENT, K8S_TOKEN, K8S_CA_CERT]
prometheus:
  params:  [PROMETHEUS_URL, PROM_AUTH_METHOD, PROM_USERNAME, PROM_OAUTH_CLIENT_ID, PROM_OAUTH_TOKEN_URL, PROM_OAUTH_SCOPES, PROM_AWS_ACCESS_KEY_ID, PROM_AWS_REGION]
  secrets: [PROM_PASSWORD, PROM_BEARER_TOKEN, PROM_OAUTH_CLIENT_SECRET, PROM_AWS_SECRET_ACCESS_KEY, PROM_TLS_CERT, PROM_TLS_KEY, PROM_TLS_CA]
newrelic:
  params:  [NEWRELIC_ACCOUNT_ID, NEWRELIC_REGION]
  secrets: [NEWRELIC_API_KEY]
opensearch:
  params:  [OPENSEARCH_URL, OPENSEARCH_USER, OPENSEARCH_LOG_INDEX, OPENSEARCH_VERIFY_CERTS]
  secrets: [OPENSEARCH_PASSWORD]
gitlab:
  params:  [GITLAB_BASE_URL, GITLAB_REPO_MAP]
  secrets: [GITLAB_TOKEN]
{{- end -}}

{{/* Names of the enabled MCP servers, comma-joined in catalog order ("" when none). Nil-safe:
     `helm upgrade --reuse-values` from a chart without `mcp` carries no `mcp` key at all. */}}
{{- define "velai.mcpEnabled" -}}
{{- $mcp := .Values.mcp | default dict -}}
{{- $on := list -}}
{{- range $name := list "kubernetes" "prometheus" "newrelic" "opensearch" "gitlab" -}}
{{- if (index $mcp $name | default dict).enabled -}}{{- $on = append $on $name -}}{{- end -}}
{{- end -}}
{{- join "," $on -}}
{{- end -}}

{{- define "velai.imagePullSecrets" -}}
{{- with .Values.imagePullSecrets }}
imagePullSecrets:
{{- toYaml . | nindent 0 }}
{{- end }}
{{- end -}}

{{/* DATABASE_URL from the chart-managed secret (Postgres in-cluster or external). */}}
{{- define "velai.dbEnvFrom" -}}
{{- if or .Values.postgresql.enabled .Values.postgresql.externalUrl }}
- secretRef:
    name: {{ include "velai.fullname" . }}-db
    optional: true
{{- end }}
{{- end -}}

{{- define "velai.redisUrl" -}}
{{- if .Values.redis.url -}}
{{- .Values.redis.url -}}
{{- else if .Values.redis.enabled -}}
{{- if .Values.redis.auth -}}
redis://:$(REDIS_PASSWORD)@{{ include "velai.fullname" . }}-redis:{{ .Values.redis.port }}
{{- else -}}
redis://{{ include "velai.fullname" . }}-redis:{{ .Values.redis.port }}
{{- end -}}
{{- end -}}
{{- end -}}

{{/* Secret holding REDIS_PASSWORD: redis.existingSecret, else the generated <fullname>-redis-auth. */}}
{{- define "velai.redisSecretName" -}}
{{- .Values.redis.existingSecret | default (printf "%s-redis-auth" (include "velai.fullname" .)) -}}
{{- end -}}

{{/* REDIS_PASSWORD env for a Redis client of the in-chart Redis with auth on. MUST come before
     REDIS_URL in the env list: the kubelet expands $(REDIS_PASSWORD) inside REDIS_URL only from
     variables defined earlier. Emits nothing otherwise. Call with $. */}}
{{- define "velai.redisPasswordEnv" -}}
{{- if and .Values.redis.enabled .Values.redis.auth (not .Values.redis.url) }}
- name: REDIS_PASSWORD
  valueFrom:
    secretKeyRef:
      name: {{ include "velai.redisSecretName" . }}
      key: REDIS_PASSWORD
{{- end }}
{{- end -}}

{{/* Secret with RCA_API_KEY + QDRANT_API_KEY: agentKeys.existingSecret, else generated (agent-keys.yaml). */}}
{{- define "velai.agentKeysSecretName" -}}
{{- (.Values.agentKeys | default dict).existingSecret | default (printf "%s-agent-keys" (include "velai.fullname" .)) -}}
{{- end -}}

{{/* "true" when rendered without cluster access (helm template, ArgoCD, Flux, client dry-run):
     `lookup` then returns nothing, so the generated Secrets below can't find their previous values
     and get NEW random ones on every render. Probes a NAMESPACED object (the kube-root-ca.crt ConfigMap
     Kubernetes puts in every namespace), so an installer with only namespace rights isn't refused.
     A brand-new namespace created by --create-namespace may not have it yet: then only a spurious
     NOTES warning is shown. */}}
{{- define "velai.offlineRender" -}}
{{- if not (lookup "v1" "ConfigMap" .Release.Namespace "kube-root-ca.crt") -}}true{{- end -}}
{{- end -}}

{{/* The Secrets this release would GENERATE (random on first install, read back with `lookup` on
     upgrades), one "<value to set> (keys)" line each. Under helm template / ArgoCD / Flux they are
     regenerated on every render, so set these instead. Comma-separated; empty = none. */}}
{{- define "velai.generatedSecrets" -}}
{{- $v := .Values -}}
{{- $out := list -}}
{{- if not $v.internalToken.existingSecret }}{{ $out = append $out "internalToken.existingSecret (INTERNAL_API_TOKEN, MCP_AUTH_TOKEN)" }}{{ end -}}
{{- if and (or ($v.rca | default dict).enabled ($v.remediation | default dict).enabled) (not ($v.agentKeys | default dict).existingSecret) }}{{ $out = append $out "agentKeys.existingSecret (RCA_API_KEY, QDRANT_API_KEY)" }}{{ end -}}
{{- if and (include "velai.obsOn" .) (not $v.observability.existingSecret) }}{{ $out = append $out "observability.existingSecret (OPENSEARCH_PASSWORD, OPENSEARCH_BASIC_AUTH, GRAFANA_ADMIN_PASSWORD, OPENSEARCH_DASHBOARDS_PASSWORD, OPENSEARCH_EVENTS_PASSWORD, OPENSEARCH_COLLECTOR_PASSWORD, OPENSEARCH_COLLECTOR_BASIC_AUTH)" }}{{ end -}}
{{- if and (include "velai.obsOn" .) $v.observability.opensearch.security.enabled (not ($v.observability.opensearch.tls | default dict).existingSecret) }}{{ $out = append $out "observability.opensearch.tls.existingSecret (root-ca.pem, node.pem, node-key.pem, admin.pem, admin-key.pem)" }}{{ end -}}
{{- if and (include "velai.redisDeployed" .) $v.redis.auth (not $v.redis.existingSecret) }}{{ $out = append $out "redis.existingSecret (REDIS_PASSWORD)" }}{{ end -}}
{{- if and $v.oncall.enabled $v.vexa.enabled (not $v.vexa.existingSecret) }}{{ $out = append $out "vexa.existingSecret (BOT_CALLBACK_TOKEN)" }}{{ end -}}
{{- if and $v.postgresql.enabled (not $v.postgresql.externalUrl) }}{{ $out = append $out "postgresql.externalUrl (the in-chart PostgreSQL builds its DSN from a looked-up password)" }}{{ end -}}
{{- join "; " $out -}}
{{- end -}}

{{/* One key out of <fullname>-agent-keys (agent-keys.yaml). Call with (dict "root" $ "key" "<KEY>"). */}}
{{- define "velai.agentKeyEnv" -}}
- name: {{ .key }}
  valueFrom:
    secretKeyRef:
      name: {{ include "velai.agentKeysSecretName" .root }}
      key: {{ .key }}
{{- end -}}

{{/* The Secret every MCP server and every agent that calls them reads MCP_AUTH_TOKEN from:
     <fullname>-internal, which internal-token.yaml generates (the ONLY template that creates the
     token), or the pre-created internalToken.existingSecret. One Secret, so the two sides of a
     call can never hold different tokens. */}}
{{- define "velai.mcpTokenSecret" -}}
{{- .Values.internalToken.existingSecret | default (printf "%s-internal" (include "velai.fullname" .)) -}}
{{- end -}}

{{/* Where the token is mounted; the Python reader (read_mcp_token) defaults to the same file. */}}
{{- define "velai.mcpTokenDir" -}}/var/run/secrets/mcp{{- end -}}

{{/* MCP_AUTH_TOKEN for the MCP servers and the agents that call them. The code reads the mounted
     file first (kubelet rewrites it when the Secret changes, so a rotation needs no restart); the
     env var is the fallback for images that predate that reader. optional: false on both, so a
     missing key stops the pod at startup (CreateContainerConfigError) instead of starting it with
     no token and answering every tool call with 401. */}}
{{- define "velai.mcpTokenEnv" -}}
- name: MCP_AUTH_TOKEN_FILE
  value: {{ include "velai.mcpTokenDir" . }}/token
- name: MCP_AUTH_TOKEN
  valueFrom:
    secretKeyRef:
      name: {{ include "velai.mcpTokenSecret" . | quote }}
      key: MCP_AUTH_TOKEN
      optional: false
{{- end -}}

{{/* Pod annotation value that changes with the token, so `helm upgrade` rolls the MCP servers and
     the agents together when it changes. Generated token: the hash of internal-token.yaml's
     render. Pre-created Secret: the hash of its key, and the render FAILS when that Secret exists
     without MCP_AUTH_TOKEN. lookup is empty on client-side renders (helm template, --dry-run), so
     there the check is skipped and optional: false on the pods is the guard. */}}
{{- define "velai.mcpTokenChecksum" -}}
{{- with .Values.internalToken.existingSecret -}}
{{- $secret := lookup "v1" "Secret" $.Release.Namespace . -}}
{{- $data := ($secret).data | default dict -}}
{{- if and $secret (not (hasKey $data "MCP_AUTH_TOKEN")) -}}
{{- fail (printf "internalToken.existingSecret: Secret %s/%s has no key MCP_AUTH_TOKEN. The MCP servers and the agents that call them read the shared token from it, and without the key every MCP call fails with 401. Add the key (a random string), or unset internalToken.existingSecret so the chart generates it in %s-internal." $.Release.Namespace . (include "velai.fullname" $)) -}}
{{- end -}}
{{- index $data "MCP_AUTH_TOKEN" | default "" | sha256sum -}}
{{- else -}}
{{- include (print .Template.BasePath "/internal-token.yaml") . | sha256sum -}}
{{- end -}}
{{- end -}}

{{/* Pod template annotations: the token checksum plus the user's podAnnotations. */}}
{{- define "velai.mcpPodAnnotations" -}}
annotations:
  checksum/secret: {{ include "velai.mcpTokenChecksum" . | quote }}
  {{- with .Values.podAnnotations }}
  {{- toYaml . | nindent 2 }}
  {{- end }}
{{- end -}}

{{/* The agents' shared Redis (DB 1 — the orchestrator/console use DB 0). */}}
{{- define "velai.agentRedisUrl" -}}
{{- if .Values.redis.url -}}
{{- /* DB 1 replaces any DB in the path; a ?query (e.g. ssl_cert_reqs for managed TLS Redis) is kept
       after it: rediss://:pw@h:6380/0?ssl_cert_reqs=required -> rediss://:pw@h:6380/1?ssl_cert_reqs=required */ -}}
{{- $parts := splitn "?" 2 .Values.redis.url -}}
{{- regexReplaceAll "/[0-9]*$" $parts._0 "" }}/1{{ with $parts._1 }}?{{ . }}{{ end }}
{{- else if .Values.redis.auth -}}
redis://:$(REDIS_PASSWORD)@{{ include "velai.fullname" . }}-redis:{{ .Values.redis.port }}/1
{{- else -}}
redis://{{ include "velai.fullname" . }}-redis:{{ .Values.redis.port }}/1
{{- end -}}
{{- end -}}

{{/*
Save & Apply rules: the Deployments the Admin Console may restart and the ExternalSecrets it may
force-sync in this release — the enabled agents and MCP servers, the ExternalSecrets rendered for
externalSecrets.agents (+ the MCP pair), plus adminConsole.rbac.extraDeployments /
extraExternalSecrets. The ONE source for both the console's own Role (<fullname>-console) and the
Role an instance release grants a console in another namespace (<fullname>-console-apply, see
consoleAccess), so the two can never name different objects.
Args: dict "root" $ "deployVerbs" (list ...) — the own Role needs only patch (it already reads
every Deployment for health); the cross-namespace Role also needs get, for rollout status.
Renders nothing when the release has no such objects. Callers `trim` it and nindent.
*/}}
{{- define "velai.consoleApplyRules" -}}
{{- $root := .root -}}
{{- $fn := include "velai.fullname" $root -}}
{{- $agents := list -}}
{{- if $root.Values.orchestrator.enabled }}{{ $agents = append $agents "orchestrator" }}{{ end -}}
{{- if $root.Values.oncall.enabled }}{{ $agents = append $agents "oncall" }}{{ end -}}
{{- if ($root.Values.conversation | default dict).enabled }}{{ $agents = append $agents "conversation" }}{{ end -}}
{{- if ($root.Values.rca | default dict).enabled }}{{ $agents = append $agents "rca-agent" }}{{ end -}}
{{- $mcpOn := include "velai.mcpEnabled" $root -}}
{{- range $m := splitList "," $mcpOn }}{{ if $m }}{{ $agents = append $agents (printf "mcp-%s" $m) }}{{ end }}{{ end -}}
{{- $rbac := ($root.Values.adminConsole.rbac | default dict) -}}
{{- $deploys := list -}}
{{- range $a := $agents }}{{ $deploys = append $deploys (printf "%s-%s" $fn $a) }}{{ end -}}
{{- range $d := ($rbac.extraDeployments | default list) }}{{ $deploys = append $deploys $d }}{{ end -}}
{{- $deploys = uniq $deploys -}}
{{- $ess := list -}}
{{- if $root.Values.externalSecrets.enabled -}}
{{- range $a := splitList "," (include "velai.esAgents" $root) }}{{ $ess = append $ess (printf "%s-%s-params" $fn $a) }}{{ $ess = append $ess (printf "%s-%s-secrets" $fn $a) }}{{ end -}}
{{- if $mcpOn }}{{ $ess = append $ess (printf "%s-mcp-params" $fn) }}{{ $ess = append $ess (printf "%s-mcp-secrets" $fn) }}{{ end -}}
{{- if $root.Values.secretBackend }}{{ $ess = append $ess (printf "%s-events-opensearch" $fn) }}{{ if eq $root.Values.secretBackend "aws" }}{{ $ess = append $ess (printf "%s-events-opensearch-secret" $fn) }}{{ end }}{{ if include "velai.consoleDbOn" $root }}{{ $ess = append $ess (printf "%s-console-db" $fn) }}{{ end }}{{ end -}}
{{- end -}}
{{- range $e := ($rbac.extraExternalSecrets | default list) }}{{ $ess = append $ess $e }}{{ end -}}
{{- $ess = uniq $ess -}}
{{- if $deploys }}
# Save & Apply (restart to pick up re-synced config) and on/off (scale 0/1) — patch on this
# release's agent + MCP Deployments, plus any in adminConsole.rbac.extraDeployments.
- apiGroups: ["apps"]
  resources: ["deployments"]
  resourceNames: [{{ range $i, $d := $deploys }}{{ if $i }}, {{ end }}{{ $d | quote }}{{ end }}]
  verbs: [{{ range $i, $v := .deployVerbs }}{{ if $i }}, {{ end }}{{ $v | quote }}{{ end }}]
{{- end }}
{{- if $ess }}
# Save & Apply: force-sync the agents' and MCP servers' ExternalSecrets (the console's saved
# config), plus any in adminConsole.rbac.extraExternalSecrets.
- apiGroups: ["external-secrets.io"]
  resources: ["externalsecrets"]
  resourceNames: [{{ range $i, $e := $ess }}{{ if $i }}, {{ end }}{{ $e | quote }}{{ end }}]
  verbs: ["get", "patch"]
{{- end }}
{{- end -}}

{{/* ── Observability (templates/observability*.yaml) ─────────────────────────── */}}

{{/* Whether THIS release runs the observability stack: observability.enabled, and either the
     release runs the Admin Console (the core release) or observability.standalone. An agent-instance
     release (adminConsole.enabled=false) therefore doesn't start a second stack; its agents send to
     the core release's collector (velai.otelEndpoint). Returns "true" or "". */}}
{{- define "velai.obsOn" -}}
{{- $o := .Values.observability | default dict -}}
{{- if and $o.enabled (or (.Values.adminConsole | default dict).enabled $o.standalone) -}}true{{- end -}}
{{- end -}}

{{/* OTLP endpoint the agents export to: this release's collector when it runs the stack, else
     observability.remoteEndpoint, else — for an agent-instance release managed by a console
     (consoleAccess.namespace) — the core release's collector in that namespace. "" = none. */}}
{{- define "velai.otelEndpoint" -}}
{{- $o := .Values.observability | default dict -}}
{{- if include "velai.obsOn" . -}}
http://{{ include "velai.fullname" . }}-otel-collector:4318
{{- else if $o.remoteEndpoint -}}
{{- $o.remoteEndpoint -}}
{{- else if and $o.enabled (.Values.consoleAccess | default dict).namespace -}}
http://{{ include "velai.fullname" . }}-otel-collector.{{ .Values.consoleAccess.namespace }}.svc:4318
{{- end -}}
{{- end -}}

{{/* OTLP export env for an agent / MCP server (endpoint from velai.otelEndpoint). Emits nothing when
     there is no collector to send to, so the agents render exactly as before.
     Call with (dict "root" $ "service" "<name>"). */}}
{{- define "velai.otelEnv" -}}
{{- with (include "velai.otelEndpoint" .root) }}
- name: OTEL_EXPORTER_OTLP_ENDPOINT
  value: {{ . | quote }}
- name: OTEL_SERVICE_NAME
  value: {{ $.service | quote }}
{{- end }}
{{- end -}}

{{/* Secret holding the observability credentials (OPENSEARCH_PASSWORD, OPENSEARCH_BASIC_AUTH,
     GRAFANA_ADMIN_PASSWORD): observability.existingSecret, else the chart-generated one. */}}
{{- define "velai.obsSecretName" -}}
{{- .Values.observability.existingSecret | default (printf "%s-observability" (include "velai.fullname" .)) -}}
{{- end -}}

{{/* The OpenSearch security objects VelAI owns (security plugin on), as YAML. One source for both
     writers: init-security.sh puts them into the security files a NEW cluster loads, and the
     security-sync Job (sync-security.sh) creates / replaces exactly these, one object at a time,
     on a running cluster. Nothing else is written, so users / roles / mappings added in Dashboards
     are never touched. passwordEnv: the env var (from the observability Secret) with the password. */}}
{{- define "velai.osManagedSecurity" -}}
users:
  admin:
    passwordEnv: ADMIN_PASSWORD
    backend_roles: ["admin"]
    description: "VelAI admin (retention job, people signing in to Dashboards)"
  kibanaserver:
    passwordEnv: DASHBOARDS_PASSWORD
    description: "OpenSearch Dashboards server user"
  velai-events:
    passwordEnv: EVENTS_PASSWORD
    description: "Incident Flow: agents write and the console reads the events index only"
  velai-collector:
    passwordEnv: COLLECTOR_PASSWORD
    description: "OTel collector: writes traces and logs (ss4o_*) only"
roles:
  velai_events:
    cluster_permissions: ["cluster_monitor"]
    index_permissions:
      - index_patterns: [{{ .Values.observability.opensearch.eventsIndexPattern | default "velai-incident-events*" | quote }}]
        allowed_actions: ["crud", "create_index", "indices:admin/mapping/put", "indices_monitor"]
  velai_collector:
    cluster_permissions: ["cluster_monitor", "cluster_composite_ops", "indices:admin/template/*", "indices:admin/index_template/*", "indices:admin/data_stream/*"]
    index_permissions:
      - index_patterns: ["ss4o_*"]
        allowed_actions: ["crud", "create_index", "indices:admin/mapping/put", "indices:admin/data_stream/*", "indices_monitor"]
rolesmapping:
  velai_events:
    users: ["velai-events"]
  velai_collector:
    users: ["velai-collector"]
{{- end -}}

{{/* A string as one single-quoted shell word (embedded ' written as '\''). */}}
{{- define "velai.shQuote" -}}
'{{ replace "'" "'\\''" . }}'
{{- end -}}

{{/* Container securityContext for the observability components: no privilege escalation, every
     capability dropped, the runtime's default seccomp profile. */}}
{{- define "velai.obsContainerSecurityContext" -}}
allowPrivilegeEscalation: false
capabilities:
  drop:
    - ALL
seccompProfile:
  type: RuntimeDefault
{{- end -}}

{{/* Pod scheduling for the observability Deployments/StatefulSets: the chart-wide nodeSelector,
     tolerations and affinity, as the agents use. */}}
{{- define "velai.obsScheduling" -}}
{{- with .Values.nodeSelector }}
nodeSelector: {{- toYaml . | nindent 2 }}
{{- end }}
{{- with .Values.tolerations }}
tolerations: {{- toYaml . | nindent 2 }}
{{- end }}
{{- with .Values.affinity }}
affinity: {{- toYaml . | nindent 2 }}
{{- end }}
{{- end -}}

{{/* ── Workload hardening (values: security.*) ──────────────────────────────────
     Each helper emits nothing when security.hardened is false, so call sites wrapped in
     `with (include ... | trim)` render exactly as before. */}}

{{/* Whether a first-party agent container runs with a read-only root filesystem. Only for the
     agents VelAI runs that way (orchestrator, oncall, conversation): their code writes only to
     /tmp, which velai.protectMount/protectVolume (tmp=true) provide as an emptyDir. Returns
     "true" or "". Call with (dict "root" $). */}}
{{- define "velai.readOnlyRoot" -}}
{{- if and .root.Values.security.hardened .root.Values.security.readOnlyRootFilesystem -}}true{{- end -}}
{{- end -}}

{{/* Container securityContext for a first-party container: no privilege escalation, every
     capability dropped, the runtime's default seccomp profile, and optionally a read-only root
     filesystem. Call with (dict "root" $ "readOnly" <bool>). */}}
{{- define "velai.agentSecurityContext" -}}
{{- if .root.Values.security.hardened }}
securityContext:
  allowPrivilegeEscalation: false
  capabilities:
    drop:
      - ALL
  seccompProfile:
    type: RuntimeDefault
  {{- if .readOnly }}
  readOnlyRootFilesystem: true
  {{- end }}
{{- end }}
{{- end -}}

{{/* Pod-level settings for the agents that had none (orchestrator, oncall, admin-console): run as
     the images' non-root uid, and allow 30s for the preStop drain + graceful shutdown. Their
     ServiceAccount token stays mounted — the licence check reads the cluster UID with it.
     Call with (dict "root" $). */}}
{{- define "velai.agentPodSecurity" -}}
{{- if .root.Values.security.hardened }}
securityContext:
  runAsNonRoot: true
  runAsUser: 10001
terminationGracePeriodSeconds: 30
{{- end }}
{{- end -}}

{{/* startupProbe + preStop drain for an HTTP agent: the startup probe gives a slow start (client
     / model warm-up, protected-image unseal) up to 150s before liveness applies; preStop sleeps so
     the endpoints controller deregisters the pod before SIGTERM, so in-flight requests aren't
     dropped on rollout. Call with (dict "root" $ "port" <port>). */}}
{{- define "velai.agentLifecycle" -}}
{{- if .root.Values.security.hardened }}
startupProbe:
  httpGet: { path: /healthz, port: {{ .port }} }
  periodSeconds: 5
  failureThreshold: 30
lifecycle:
  preStop:
    # VELAI-39: the protected runtime images have no shell (VELAI-41 Layer 1 strips sh/tar), so a
    # ["sh","-c",...] hook fails (FailedPreStopHook, lost drain). /usr/bin/python3.14 is present in
    # BOTH the plaintext and protected images (same ubuntu:26.04 base), so it drains either way.
    exec:
      command: ["/usr/bin/python3.14", "-c", "import time; time.sleep(5)"]
{{- end }}
{{- end -}}

{{/* Egress-proxy env for a workload that calls out of the cluster (egressProxy.enabled). Both
     cases on purpose: Python requests/urllib3 read the lowercase names, other clients only the
     uppercase ones. Emits nothing when the proxy is off. Call with (dict "root" $). */}}
{{- define "velai.proxyEnv" -}}
{{- $root := .root -}}
{{- if ($root.Values.egressProxy | default dict).enabled }}
{{- $url := printf "http://%s-egress-proxy:%v" (include "velai.fullname" $root) $root.Values.egressProxy.port -}}
{{- range list "HTTP_PROXY" "HTTPS_PROXY" "http_proxy" "https_proxy" }}
- name: {{ . }}
  value: {{ $url | quote }}
{{- end }}
{{- /* In-cluster calls must bypass the proxy. Agents call Services by SHORT name
       (velai-oncall:8080, velai-otel-collector:4318, ...), which the .svc/.cluster.local suffixes in
       egressProxy.noProxy don't match, and httpx ignores CIDR entries — so without these names the
       calls go to squid and are denied. Every Service this chart can create is listed (harmless
       when not deployed), also as <svc>.<release namespace> and <svc>.<console namespace>. */}}
{{- $fn := include "velai.fullname" $root -}}
{{- $names := list -}}
{{- $nss := list $root.Release.Namespace -}}
{{- with ($root.Values.consoleAccess | default dict).namespace }}{{- $nss = append $nss . -}}{{- end }}
{{- range list "orchestrator" "oncall" "conversation" "rca-agent" "remediation" "embedding" "qdrant" "redis" "postgresql" "admin-console" "egress-proxy" "mcp-kubernetes" "mcp-prometheus" "mcp-newrelic" "mcp-opensearch" "mcp-gitlab" "otel-collector" "observability-opensearch" "observability-prometheus" "observability-grafana" "observability-dashboards" "observability-jaeger" "transcription-collector" "whisperlive" "vexa-bot-manager" "vexa-session-store" }}
{{- $svc := printf "%s-%s" $fn . -}}
{{- $names = append $names $svc -}}
{{- /* <svc>.<namespace> short form, listed per service: a bare ".<namespace>" suffix would also
       bypass the proxy for any internet host under a TLD of that name (a namespace called "dev"). */ -}}
{{- range $ns := $nss }}{{- $names = append $names (printf "%s.%s" $svc $ns) -}}{{- end }}
{{- end }}
{{- /* The Kubernetes API by IP (console Save & Apply / status / pull refresh, every agent's licence
       check): httpx ignores the CIDR entries, so the address itself must be listed. Expanded by the
       kubelet from the service environment. */ -}}
{{- $names = append $names "$(KUBERNETES_SERVICE_HOST)" -}}
{{- $noProxy := join "," (compact (concat (list $root.Values.egressProxy.noProxy) (uniq $names))) -}}
{{- range list "NO_PROXY" "no_proxy" }}
- name: {{ . }}
  value: {{ $noProxy | quote }}
{{- end }}
{{- end }}
{{- end -}}

{{/* Secret holding BOT_CALLBACK_TOKEN (vexa-secret.yaml): vexa.existingSecret, else generated. */}}
{{- define "velai.vexaSecretName" -}}
{{- .Values.vexa.existingSecret | default (printf "%s-vexa" (include "velai.fullname" .)) -}}
{{- end -}}

{{/* On-call's meeting-transcription wiring (vexa.enabled): use the Vexa bot + collector instead of
     the text-only `memory` provider, and the token that authenticates the bot's callbacks. */}}
{{- define "velai.oncallVexaEnv" -}}
{{- if .Values.vexa.enabled }}
- name: TRANSCRIPTION_PROVIDER
  value: "vexa"
- name: VEXA_BOT_MANAGER_URL
  value: "http://{{ include "velai.fullname" . }}-vexa-bot-manager:{{ .Values.vexa.port }}"
- name: VEXA_COLLECTOR_URL
  value: "http://{{ include "velai.fullname" . }}-transcription-collector:{{ .Values.vexa.port }}"
- name: BOT_CALLBACK_TOKEN
  valueFrom:
    secretKeyRef:
      name: {{ include "velai.vexaSecretName" . }}
      key: BOT_CALLBACK_TOKEN
{{- end }}
{{- end -}}

{{/* Agents that get a synced config Secret: externalSecrets.agents plus every agent this release
     actually deploys, so enabling e.g. rca without also listing it can't leave it with no config.
     Comma-joined; use with splitList ",". */}}
{{- define "velai.esAgents" -}}
{{- $out := list -}}
{{- range .Values.externalSecrets.agents }}{{- if not (has . $out) }}{{- $out = append $out . -}}{{- end }}{{- end -}}
{{- range $a := list "orchestrator" "oncall" "conversation" "rca" "remediation" }}
{{- $cfg := index $.Values $a | default dict -}}
{{- if and (kindIs "map" $cfg) $cfg.enabled (not (has $a $out)) }}{{- $out = append $out $a -}}{{- end }}
{{- end -}}
{{- join "," $out -}}
{{- end -}}

{{/* Incident Flow connection for an agent that writes incident-step events (orchestrator, on-call,
     RCA, conversation): the Secret(s) events-opensearch.yaml syncs, which hold ONLY the OPENSEARCH_*
     values the Admin Console saved, as envFrom (optional) under the shared OPENSEARCH_* names that
     today's velai_telemetry reads. ONLY for the orchestrator and on-call, which have no log-search
     OpenSearch of their own; RCA and conversation use those names for log search, so they get the
     connection only as VELAI_EVENTS_* (velai.eventsNamedEnv). Emits nothing without externalSecrets. */}}
{{/* The Incident Flow connection under its OWN names (VELAI_EVENTS_URL / _USER / _PASSWORD / _INDEX),
     for every agent that writes step events. The agents' log-search tools read OPENSEARCH_URL /
     _USER / _PASSWORD for the customer's log cluster, so sharing those names breaks one feature or
     the other whichever wins. velai_telemetry prefers these names when set (VelAI follow-up);
     optional, so nothing is set until the console has saved Incident Flow. Call with $. */}}
{{- define "velai.eventsNamedEnv" -}}
{{- if and .Values.externalSecrets.enabled .Values.secretBackend }}
{{- $fn := include "velai.fullname" . -}}
{{- $pw := ternary (printf "%s-events-opensearch-secret" $fn) (printf "%s-events-opensearch" $fn) (eq .Values.secretBackend "aws") -}}
{{- range $pair := list (list "VELAI_EVENTS_URL" "OPENSEARCH_URL") (list "VELAI_EVENTS_USER" "OPENSEARCH_USER") (list "VELAI_EVENTS_INDEX" "OPENSEARCH_EVENTS_INDEX") }}
- name: {{ index $pair 0 }}
  valueFrom:
    secretKeyRef:
      name: {{ $fn }}-events-opensearch
      key: {{ index $pair 1 }}
      optional: true
{{- end }}
- name: VELAI_EVENTS_PASSWORD
  valueFrom:
    secretKeyRef:
      name: {{ $pw }}
      key: OPENSEARCH_PASSWORD
      optional: true
{{- end }}
{{- end -}}

{{- define "velai.eventsOpenSearchEnvFrom" -}}
{{- if and .Values.externalSecrets.enabled .Values.secretBackend }}
{{- $fn := include "velai.fullname" . -}}
- secretRef:
    name: {{ $fn }}-events-opensearch
    optional: true
{{- if eq .Values.secretBackend "aws" }}
- secretRef:
    name: {{ $fn }}-events-opensearch-secret
    optional: true
{{- end }}
{{- end }}
{{- end -}}

{{/* DATABASE_URL saved in the Admin Console (Admin Configuration -> Durable state database), for the
     console, orchestrator and on-call (which share one database). A container `env` entry beats the
     same name from `envFrom`, so a saved DSN replaces the in-chart PostgreSQL's (<fullname>-db);
     optional, so until one is saved the variable is absent and the in-chart one applies.
     Needs externalSecrets; synced into <fullname>-console-db by events-opensearch.yaml. Call with $. */}}
{{/* whisperlive's speech-to-text settings, taken KEY BY KEY from the on-call agent's synced config
     (<fullname>-oncall-secrets / -params) instead of envFrom of the whole Secret: whisperlive is a
     third-party-derived image and must not receive on-call's Slack, LLM, Jira, ... credentials.
     These are exactly the keys it reads (vexa/whisperlive/src). On aws the console stores secret
     fields (*_API_KEY) in Secrets Manager (-secrets) and the rest in SSM (-params); other backends
     keep everything in -secrets (Azure dashes are rewritten to underscores by the ExternalSecret). All optional. Call with $. */}}
{{- define "velai.whisperliveConfigEnv" -}}
{{- if .Values.externalSecrets.enabled }}
{{- $fn := include "velai.fullname" . -}}
{{- $b := .Values.secretBackend -}}
{{- range $key := list "TRANSCRIBE_BACKEND" "TRANSCRIBE_PROVIDER" "TRANSCRIBE_MODEL" "TRANSCRIBE_ENDPOINT" "TRANSCRIBE_API_KEY" "TRANSCRIBE_AZURE_DEPLOYMENT" "TRANSCRIBE_AZURE_API_VERSION" "TRANSCRIBE_TEMPERATURE" "AZURE_OPENAI_ENDPOINT" "AZURE_OPENAI_API_KEY" }}
{{- $secretField := hasSuffix "_API_KEY" $key }}
- name: {{ $key }}
  valueFrom:
    secretKeyRef:
      name: {{ $fn }}-oncall-{{ ternary "params" "secrets" (and (eq $b "aws") (not $secretField)) }}
      key: {{ $key }}
      optional: true
{{- end }}
{{- end }}
{{- end -}}

{{/* External Secrets API version: externalSecrets.apiVersion, else external-secrets.io/v1 when the
     cluster serves it (a cluster-provided ESO >= 0.17 no longer serves v1beta1), else v1beta1 (the
     bundled ESO 0.9.20, and `helm template` without cluster access). */}}
{{- define "velai.esApiVersion" -}}
{{- if .Values.externalSecrets.apiVersion -}}{{- .Values.externalSecrets.apiVersion -}}
{{- else if .Capabilities.APIVersions.Has "external-secrets.io/v1/ExternalSecret" -}}external-secrets.io/v1
{{- else -}}external-secrets.io/v1beta1{{- end -}}
{{- end -}}

{{/* Which namespaces may use the chart-created ClusterSecretStores: this release's namespace and the
     console's agent-instance namespaces (velai-{oncall,conversation,rca,remediation}-<name>), or
     externalSecrets.storeNamespaceRegexes. Without it, any namespace that can create an
     ExternalSecret could read every VelAI setting through the store. */}}
{{- define "velai.storeConditions" -}}
{{- $re := .Values.externalSecrets.storeNamespaceRegexes | default (list (printf "^%s$" (regexQuoteMeta .Release.Namespace)) "^velai-(oncall|conversation|rca|remediation)-.+$") -}}
conditions:
  - namespaceRegexes:
      {{- range $re }}
      - {{ . | quote }}
      {{- end }}
{{- end -}}

{{/* "true" when this is the CORE release (it runs the console or the orchestrator): only there do the
     console, orchestrator and on-call share the console-saved DATABASE_URL (<fullname>-console-db).
     On-call INSTANCE releases (console-generated: oncall + their own in-chart PostgreSQL, console and
     orchestrator off) keep their own database and never receive the core DSN; conversation / RCA
     instances have no database. */}}
{{- define "velai.consoleDbOn" -}}
{{- if or .Values.adminConsole.enabled .Values.orchestrator.enabled -}}true{{- end -}}
{{- end -}}

{{/* ExternalSecret output template that writes ONLY the listed keys, and only those present in the
     source entry (`index` works on string or byte maps; a missing or empty key is left out rather
     than synced empty: an empty DATABASE_URL would
     override the in-chart database). Lets ESO read a whole "_config" entry (Secrets Manager JSON,
     Vault KV) in memory without that entry landing in a Kubernetes Secret. Call with a list of keys. */}}
{{- define "velai.esKeysTemplate" -}}
template:
  engineVersion: v2
  mergePolicy: Replace
  templateFrom:
    - target: Data
      literal: |
{{- range . }}
        {{ printf "{{- with index . %q }}" . }}
        {{ printf "%s: {{ . | toString | toJson }}" . }}
        {{ "{{- end }}" }}
{{- end }}
{{- end -}}

{{- define "velai.consoleDatabaseEnv" -}}
{{- if and .Values.externalSecrets.enabled .Values.secretBackend (include "velai.consoleDbOn" .) }}
{{- $fn := include "velai.fullname" . -}}
- name: DATABASE_URL
  valueFrom:
    secretKeyRef:
      name: {{ $fn }}-console-db
      key: DATABASE_URL
      optional: true
{{- end }}
{{- end -}}

{{/* "true" when <agent>'s HPA is in effect: the agent is enabled, <agent>.autoscaling.enabled, and —
     for the orchestrator — Redis is available (its replicas share alert correlation through Redis).
     Without Redis the orchestrator falls back to one fixed replica (NOTES warns) instead of failing.
     Gates hpa.yaml, pdb.yaml, the Deployments' replicas and the topology spread.
     Call with (dict "root" $ "agent" "orchestrator"|"conversation"). */}}
{{- define "velai.hpaOn" -}}
{{- $v := .root.Values -}}
{{- $cfg := index $v .agent | default dict -}}
{{- if and $cfg.enabled ($cfg.autoscaling | default dict).enabled -}}
{{- if or (ne .agent "orchestrator") $v.redis.enabled $v.redis.url -}}true{{- end -}}
{{- end -}}
{{- end -}}

{{/* Spread an autoscaled agent's replicas across nodes and zones (soft: never blocks scheduling),
     as in dev. Emits nothing unless <agent>.autoscaling.enabled. Call with
     (dict "root" $ "agent" "orchestrator"|"conversation"). */}}
{{- define "velai.topologySpread" -}}
{{- if include "velai.hpaOn" . }}
topologySpreadConstraints:
{{- range $key := list "kubernetes.io/hostname" "topology.kubernetes.io/zone" }}
  - maxSkew: 1
    topologyKey: {{ $key }}
    whenUnsatisfiable: ScheduleAnyway
    labelSelector:
      matchLabels:
        app.kubernetes.io/instance: {{ $.root.Release.Name }}
        app.kubernetes.io/component: {{ $.agent }}
{{- end }}
{{- end }}
{{- end -}}

{{/* A Vexa image reference. An image given WITHOUT a tag (e.g. "velai-shared/vexa-bot") takes the
     on-call agent's tag, since the release pipeline tags every velai-shared image with every
     release version (vexa-bot:0.1.552 exists alongside oncall:0.1.552), so the core-agents
     command's pinned on-call version applies to the meeting bot too. An explicit tag wins.
     Call with (dict "root" $ "image" <vexa.*.image>). */}}
{{- define "velai.vexaImage" -}}
{{- $img := .image -}}
{{- if not (regexMatch ":[^/]+$" $img) -}}
{{- if contains "@" .root.Values.oncall.image -}}
{{- fail (printf "oncall.image is pinned by digest (%s), so the meeting-bot images can't follow its version (each image has its own digest). Pin vexa.botManager.image, vexa.botManager.botImage, vexa.whisperLive.image and vexa.collector.image explicitly (tag or @sha256 digest), or set vexa.enabled=false." .root.Values.oncall.image) -}}
{{- end -}}
{{- $tag := regexFind ":[^/]+$" .root.Values.oncall.image | default ":latest" -}}
{{- $img = printf "%s%s" $img $tag -}}
{{- end -}}
{{- include "velai.image" (dict "registry" .root.Values.image.registry "image" $img) -}}
{{- end -}}
