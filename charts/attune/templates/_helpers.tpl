{{- define "attune.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "attune.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name (include "attune.name" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{- define "attune.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" -}}
{{- end -}}

{{- define "attune.labels" -}}
helm.sh/chart: {{ include "attune.chart" . | quote }}
app.kubernetes.io/name: {{ include "attune.name" . | quote }}
app.kubernetes.io/instance: {{ .Release.Name | quote }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service | quote }}
{{- end -}}

{{- define "attune.selectorLabels" -}}
app.kubernetes.io/name: {{ include "attune.name" . | quote }}
app.kubernetes.io/instance: {{ .Release.Name | quote }}
{{- end -}}

{{- define "attune.componentLabels" -}}
{{ include "attune.selectorLabels" .root }}
app.kubernetes.io/component: {{ .component | quote }}
{{- end -}}

{{- define "attune.image" -}}
{{- $root := .root -}}
{{- $image := .image -}}
{{- $registry := $root.Values.global.imageRegistry -}}
{{- $namespace := $root.Values.global.imageNamespace -}}
{{- $repository := $image.repository -}}
{{- $tag := default $root.Values.global.imageTag $image.tag -}}
{{- $name := $repository -}}
{{- if and $registry $namespace -}}
{{- $name = printf "%s/%s/%s" $registry $namespace $repository -}}
{{- else if $registry -}}
{{- $name = printf "%s/%s" $registry $repository -}}
{{- end -}}
{{- if $image.digest -}}
{{- if not (regexMatch "^sha256:[0-9a-f]{64}$" $image.digest) -}}
{{- fail "images.*.digest must be an actual sha256:<64 lowercase hex> OCI manifest digest" -}}
{{- end -}}
{{- printf "%s@%s" $name $image.digest -}}
{{- else -}}
{{- printf "%s:%s" $name $tag -}}
{{- end -}}
{{- end -}}

{{- define "attune.secretName" -}}
{{- required "security.existingSecret is required; store runtime credentials in a Kubernetes Secret" .Values.security.existingSecret -}}
{{- end -}}

{{- define "attune.identitySecretName" -}}
{{- if .Values.security.identitySecret.existingSecret -}}
{{- .Values.security.identitySecret.existingSecret -}}
{{- else -}}
{{- printf "%s-identity" (include "attune.fullname" .) -}}
{{- end -}}
{{- end -}}

{{- define "attune.postgresqlAdminSecretName" -}}
{{- if .Values.database.postgresql.admin.existingSecret -}}
{{- .Values.database.postgresql.admin.existingSecret -}}
{{- else -}}
{{- include "attune.secretName" . -}}
{{- end -}}
{{- end -}}

{{- define "attune.rabbitmqAdminSecretName" -}}
{{- if .Values.rabbitmq.admin.existingSecret -}}
{{- .Values.rabbitmq.admin.existingSecret -}}
{{- else -}}
{{- include "attune.secretName" . -}}
{{- end -}}
{{- end -}}

{{- define "attune.postgresqlServiceName" -}}
{{- if .Values.database.host -}}
{{- .Values.database.host -}}
{{- else if .Values.database.postgresql.enabled -}}
{{- printf "%s-postgresql" (include "attune.fullname" .) -}}
{{- else -}}
{{- fail "database.host is required when database.postgresql.enabled is false" -}}
{{- end -}}
{{- end -}}

{{- define "attune.postgresqlMaintenanceServiceName" -}}
{{- printf "%s-postgresql-maintenance" (include "attune.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "attune.postgresqlMajorCutover" -}}
{{- if eq .Values.database.postgresql.majorUpgradeStage "cutover" -}}true{{- else -}}false{{- end -}}
{{- end -}}

{{- define "attune.databaseMutationHost" -}}
{{- if and .Values.database.postgresql.enabled (eq .Values.database.postgresql.majorUpgradeStage "complete") -}}
{{- include "attune.postgresqlMaintenanceServiceName" . -}}
{{- else -}}
{{- include "attune.postgresqlServiceName" . -}}
{{- end -}}
{{- end -}}

{{- define "attune.rabbitmqServiceName" -}}
{{- if .Values.rabbitmq.host -}}
{{- .Values.rabbitmq.host -}}
{{- else if .Values.rabbitmq.enabled -}}
{{- printf "%s-rabbitmq" (include "attune.fullname" .) -}}
{{- else -}}
{{- fail "rabbitmq.host is required when rabbitmq.enabled is false" -}}
{{- end -}}
{{- end -}}

{{- define "attune.apiServiceName" -}}
{{- printf "%s-api" (include "attune.fullname" .) -}}
{{- end -}}

{{- define "attune.notifierServiceName" -}}
{{- printf "%s-notifier" (include "attune.fullname" .) -}}
{{- end -}}

{{- define "attune.mcpServiceName" -}}
{{- printf "%s-mcp" (include "attune.fullname" .) -}}
{{- end -}}

{{- define "attune.apiServiceAccountName" -}}
{{- default (printf "%s-api" (include "attune.fullname" .)) .Values.serviceAccounts.api.name -}}
{{- end -}}

{{- define "attune.supervisorServiceAccountName" -}}
{{- default (printf "%s-supervisor" (include "attune.fullname" .)) .Values.serviceAccounts.supervisor.name -}}
{{- end -}}

{{- define "attune.storageMigrationApiServiceAccountName" -}}
{{- if .Values.serviceAccounts.api.create -}}
{{- printf "%s-storage-migration-api" (include "attune.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- include "attune.apiServiceAccountName" . -}}
{{- end -}}
{{- end -}}

{{- define "attune.storageMigrationSupervisorServiceAccountName" -}}
{{- if .Values.serviceAccounts.supervisor.create -}}
{{- printf "%s-storage-migration-supervisor" (include "attune.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- include "attune.supervisorServiceAccountName" . -}}
{{- end -}}
{{- end -}}

{{- define "attune.bootstrapApiServiceName" -}}
{{- $suffix := printf "-api-r%d" .Release.Revision -}}
{{- $recorded := .Values.recordedAdmission | default dict -}}
{{- if $recorded.enabled -}}
{{- $suffix = printf "-api-g%s" (replace "-" "" $recorded.generation) -}}
{{- end -}}
{{- printf "%s%s" (include "attune.fullname" . | trunc (int (sub 63 (len $suffix))) | trimSuffix "-") $suffix -}}
{{- end -}}

{{- define "attune.platformApiServiceName" -}}
{{- $recorded := .Values.recordedAdmission | default dict -}}
{{- if $recorded.enabled -}}
{{- include "attune.bootstrapApiServiceName" . -}}
{{- else -}}
{{- include "attune.apiServiceName" . -}}
{{- end -}}
{{- end -}}

{{- define "attune.bootstrapApiClientLabel" -}}
{{- $recorded := .Values.recordedAdmission | default dict -}}
{{- if $recorded.enabled -}}
attune.dev/bootstrap-api-client: "true"
{{- end -}}
{{- end -}}

{{- define "attune.previousReleaseUsesObjectStorage" -}}
{{- $configMap := lookup "v1" "ConfigMap" .Release.Namespace (printf "%s-config" (include "attune.fullname" .)) -}}
{{- $configData := get ($configMap | default dict) "data" | default dict -}}
{{- $config := get $configData "config.yaml" | default "" | fromYaml | default dict -}}
{{- $storage := get $config "storage" | default dict -}}
{{- $provider := get $storage "provider" | default "" -}}
{{- if or (eq $provider "s3") (eq $provider "gcs") -}}true{{- else -}}false{{- end -}}
{{- end -}}

{{- define "attune.storageCutoverRequired" -}}
{{- $packs := lookup "v1" "PersistentVolumeClaim" .Release.Namespace (printf "%s-packs" (include "attune.fullname" .)) -}}
{{- $runtimeEnvs := lookup "v1" "PersistentVolumeClaim" .Release.Namespace (printf "%s-runtime-envs" (include "attune.fullname" .)) -}}
{{- $artifacts := lookup "v1" "PersistentVolumeClaim" .Release.Namespace (printf "%s-artifacts" (include "attune.fullname" .)) -}}
{{- $hasLegacyClaims := or $packs $runtimeEnvs $artifacts -}}
{{- $previousObjectMode := eq (include "attune.previousReleaseUsesObjectStorage" .) "true" -}}
{{- if and .Release.IsUpgrade (eq .Values.storage.mode "object") $hasLegacyClaims (not $previousObjectMode) -}}true{{- else -}}false{{- end -}}
{{- end -}}

{{- define "attune.localCacheVolume" -}}
{{- if eq .root.Values.storage.local.mode "genericEphemeralVolume" -}}
ephemeral:
  volumeClaimTemplate:
    spec:
      accessModes:
        - ReadWriteOnce
      resources:
        requests:
          storage: {{ .volume.sizeLimit | quote }}
      {{- if .volume.storageClassName }}
      storageClassName: {{ .volume.storageClassName | quote }}
      {{- end }}
{{- else -}}
emptyDir:
  sizeLimit: {{ .volume.sizeLimit | quote }}
{{- end }}
{{- end -}}

{{- define "attune.podSecurityContext" -}}
{{- $root := .root -}}
{{- if $root.Values.workloadSecurity.enabled -}}
{{- $context := deepCopy $root.Values.workloadSecurity.podSecurityContext -}}
{{- if .useLocalStorage -}}
{{- $context = mergeOverwrite $context (deepCopy $root.Values.storage.local.podSecurityContext) -}}
{{- end -}}
{{- with .override -}}
{{- $context = mergeOverwrite $context (deepCopy .) -}}
{{- end -}}
securityContext:
  {{- toYaml $context | nindent 2 }}
{{- end -}}
{{- end -}}

{{- define "attune.containerSecurityContext" -}}
{{- $root := .root -}}
{{- if $root.Values.workloadSecurity.enabled -}}
{{- $context := deepCopy $root.Values.workloadSecurity.containerSecurityContext -}}
{{- $identityName := default "attune" .identity -}}
{{- $identity := index $root.Values.workloadSecurity.identities $identityName -}}
{{- $context = mergeOverwrite $context (deepCopy $identity) -}}
{{- with .override -}}
{{- $context = mergeOverwrite $context (deepCopy .) -}}
{{- end -}}
securityContext:
  {{- toYaml $context | nindent 2 }}
{{- end -}}
{{- end -}}

{{- define "attune.localStoragePodSecurityContext" -}}
{{- include "attune.podSecurityContext" (dict "root" . "useLocalStorage" true) -}}
{{- end -}}

{{- define "attune.workerPodSecurityContext" -}}
{{- $root := .root -}}
{{- $override := deepCopy (.worker.podSecurityContext | default dict) -}}
{{- if and (ne $root.Values.storage.mode "object") (not (hasKey $override "fsGroup")) -}}
{{- $_ := set $override "fsGroup" $root.Values.workloadSecurity.identities.worker.runAsGroup -}}
{{- end -}}
{{- if and (ne $root.Values.storage.mode "object") (not (hasKey $override "fsGroupChangePolicy")) -}}
{{- $_ := set $override "fsGroupChangePolicy" "OnRootMismatch" -}}
{{- end -}}
{{- include "attune.podSecurityContext" (dict "root" $root "useLocalStorage" (eq $root.Values.storage.mode "object") "override" $override) -}}
{{- end -}}

{{- define "attune.waitForApiPlatform" -}}
- name: wait-for-api-platform
  image: busybox:1.36
  {{- include "attune.containerSecurityContext" (dict "root" . "identity" "helper") | nindent 2 }}
  command: ["/bin/sh", "-ec"]
  args:
    - |
      deadline=$(( $(date +%s) + 300 ))
      until wget -T 5 -t 1 -qO- "http://{{ include "attune.platformApiServiceName" . }}:{{ .Values.api.service.port }}/health/ready" >/dev/null; do
        [ "$(date +%s)" -lt "$deadline" ] || { echo "api platform readiness timed out after 300s"; exit 1; }
        echo "waiting for api platform readiness"
        sleep 2
      done
{{- end -}}

{{- define "attune.secretEnvironment" -}}
{{- $root := .root -}}
{{- $optional := .optional | default false -}}
{{- range .keys }}
- name: {{ . | quote }}
  valueFrom:
    secretKeyRef:
      name: {{ include "attune.secretName" $root | quote }}
      key: {{ . | quote }}
      {{- if $optional }}
      optional: true
      {{- end }}
{{- end -}}
{{- end -}}

{{- define "attune.databaseCredentialEnvironment" -}}
{{- if and .Values.database.postgresql.enabled (eq .Values.database.postgresql.majorUpgradeStage "complete") }}
- name: DB_HOST
  value: {{ include "attune.databaseMutationHost" . | quote }}
{{- else }}
{{ include "attune.secretEnvironment" (dict "root" . "keys" (list "DB_HOST")) }}
{{- end }}
{{ include "attune.secretEnvironment" (dict "root" . "keys" (list "DB_PORT" "DB_USER" "DB_PASSWORD" "DB_NAME" "DB_SCHEMA")) }}
{{ include "attune.secretEnvironment" (dict "root" . "keys" (list "PGSSLMODE") "optional" true) }}
{{- end -}}

{{- define "attune.waitForDatabaseCredentials" -}}
- name: wait-for-database-credentials
  image: postgres:18-alpine
  {{- include "attune.containerSecurityContext" (dict "root" . "identity" "postgres") | nindent 2 }}
  command: ["/bin/sh", "-ec"]
  args:
    - |
      until PGPASSWORD="$DB_PASSWORD" psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" -tAc 'SELECT 1' >/dev/null 2>&1; do
        echo "waiting for provisioned PostgreSQL service account"
        sleep 2
      done
  env:
    {{- include "attune.databaseCredentialEnvironment" . | nindent 4 }}
{{- end -}}

{{- define "attune.waitForRabbitmqCredentials" -}}
- name: wait-for-rabbitmq-credentials
  image: {{ printf "%s:%s" .Values.rabbitmq.provisioning.image.repository .Values.rabbitmq.provisioning.image.tag | quote }}
  imagePullPolicy: {{ .Values.rabbitmq.provisioning.image.pullPolicy | quote }}
  {{- include "attune.containerSecurityContext" (dict "root" . "identity" "helper") | nindent 2 }}
  command: ["python3", "-c"]
  args:
    - |
      import os
      import socket
      import struct
      import time

      def read_exact(connection, size):
          data = b""
          while len(data) < size:
              chunk = connection.recv(size - len(data))
              if not chunk:
                  raise ConnectionError("RabbitMQ closed the connection")
              data += chunk
          return data

      def read_frame(connection):
          frame_type, channel, size = struct.unpack(">BHI", read_exact(connection, 7))
          payload = read_exact(connection, size)
          if read_exact(connection, 1) != b"\xce" or frame_type != 1 or channel != 0:
              raise ConnectionError("unexpected AMQP frame")
          return payload

      def method_frame(payload):
          return b"\x01" + struct.pack(">HI", 0, len(payload)) + payload + b"\xce"

      def short_string(value):
          return bytes([len(value)]) + value

      def long_string(value):
          return struct.pack(">I", len(value)) + value

      def authenticate():
          with socket.create_connection(
              (os.environ["RABBITMQ_HOST"], int(os.environ["RABBITMQ_PORT"])),
              timeout=10,
          ) as connection:
              connection.sendall(b"AMQP\x00\x00\x09\x01")
              start = read_frame(connection)
              if struct.unpack(">HH", start[:4]) != (10, 10):
                  raise ConnectionError("RabbitMQ did not send connection.start")

              username = os.environ["RABBITMQ_USER"].encode()
              password = os.environ["RABBITMQ_PASSWORD"].encode()
              response = b"\x00" + username + b"\x00" + password
              start_ok = (
                  struct.pack(">HHI", 10, 11, 0)
                  + short_string(b"PLAIN")
                  + long_string(response)
                  + short_string(b"en_US")
              )
              connection.sendall(method_frame(start_ok))

              tune = read_frame(connection)
              if struct.unpack(">HH", tune[:4]) != (10, 30):
                  raise PermissionError("RabbitMQ rejected the service credentials")
              channel_max, frame_max, heartbeat = struct.unpack(">HIH", tune[4:12])
              tune_ok = struct.pack(
                  ">HHHIH", 10, 31, channel_max, frame_max, heartbeat
              )
              connection.sendall(method_frame(tune_ok))

              connection_open = (
                  struct.pack(">HH", 10, 40)
                  + short_string(b"/")
                  + short_string(b"")
                  + b"\x00"
              )
              connection.sendall(method_frame(connection_open))
              open_ok = read_frame(connection)
              if struct.unpack(">HH", open_ok[:4]) != (10, 41):
                  raise PermissionError("RabbitMQ rejected access to the vhost")

              connection_close = (
                  struct.pack(">HHH", 10, 50, 200)
                  + short_string(b"")
                  + struct.pack(">HH", 0, 0)
              )
              connection.sendall(method_frame(connection_close))
              close_ok = read_frame(connection)
              if struct.unpack(">HH", close_ok[:4]) != (10, 51):
                  raise ConnectionError("RabbitMQ did not close cleanly")

      while True:
          try:
              authenticate()
              break
          except (OSError, struct.error, ValueError):
              print("waiting for provisioned RabbitMQ service account", flush=True)
              time.sleep(2)
  env:
    - name: RABBITMQ_HOST
      value: {{ include "attune.rabbitmqServiceName" . | quote }}
    - name: RABBITMQ_PORT
      value: {{ .Values.rabbitmq.port | quote }}
    {{- include "attune.secretEnvironment" (dict "root" . "keys" (list "RABBITMQ_USER" "RABBITMQ_PASSWORD")) | nindent 4 }}
{{- end -}}

{{- define "attune.waitForRabbitmqPort" -}}
- name: wait-for-rabbitmq
  image: busybox:1.36
  {{- include "attune.containerSecurityContext" (dict "root" . "identity" "helper") | nindent 2 }}
  command: ["/bin/sh", "-ec"]
  args:
    - |
      until nc -z {{ include "attune.rabbitmqServiceName" . }} {{ .Values.rabbitmq.port }}; do
        echo "waiting for RabbitMQ"
        sleep 2
      done
{{- end -}}

{{- define "attune.managerDatabaseEnabled" -}}
{{- $enabled := false -}}
{{- range .Values.managerPools.pools -}}
{{- if eq (.mode | default "apiOnly") "managedPostgres" -}}
{{- $enabled = true -}}
{{- end -}}
{{- end -}}
{{- $enabled -}}
{{- end -}}

{{- define "attune.managerDatabaseName" -}}
{{- $scope := printf "%s/%s" .Release.Namespace .Release.Name -}}
{{- printf "%s-manager-db-%s" ((include "attune.fullname" .) | trunc 34 | trimSuffix "-") (sha256sum $scope | trunc 10) -}}
{{- end -}}

{{- define "attune.managerDatabasePoolName" -}}
{{- $scope := printf "%s/%s/%s/%s" .root.Release.Namespace .root.Release.Name .pool.role .pool.name -}}
{{- printf "%s-%s-%s" (.pool.role | trunc 6) (.pool.name | trunc 25 | trimSuffix "-") (sha256sum $scope | trunc 12) -}}
{{- end -}}

{{- define "attune.managerDatabaseCAMount" -}}
{{- if .Values.managerDatabase.caSecret -}}
- {name: manager-postgres-ca, mountPath: /var/run/attune-postgres, readOnly: true}
{{- end -}}
{{- end -}}

{{- define "attune.managerDatabaseCAVolume" -}}
{{- if .Values.managerDatabase.caSecret -}}
- name: manager-postgres-ca
  secret:
    secretName: {{ .Values.managerDatabase.caSecret | quote }}
    items: [{key: ca.crt, path: ca.crt}]
{{- end -}}
{{- end -}}

{{- define "attune.bubblewrapPod" -}}
{{- if .pool.bubblewrapProfiles -}}
{{- $sandbox := list -}}
{{- range $entry := .pool.env -}}
  {{- if eq $entry.name "ATTUNE_WORKLOAD_SANDBOX" -}}
    {{- $sandbox = append $sandbox ($entry.value | default "") -}}
  {{- end -}}
{{- end -}}
{{- if or (not .root.Values.workloadSecurity.enabled) (empty .pool.nodeSelector)
    (not (deepEqual $sandbox (list "bubblewrap"))) -}}
{{- fail "bubblewrapProfiles requires workloadSecurity, a nodeSelector and exactly one ATTUNE_WORKLOAD_SANDBOX=bubblewrap entry" -}}
{{- end -}}
hostUsers: false
{{- end -}}
{{- end -}}

{{- define "attune.workerContainerOverride" -}}
{{- $override := deepCopy (.containerSecurityContext | default dict) -}}
{{- with .bubblewrapProfiles -}}
{{- $_ := set $override "procMount" "Unmasked" -}}
{{- $_ := set $override "appArmorProfile" (dict "type" "Localhost" "localhostProfile" .appArmor) -}}
{{- $_ := set $override "seccompProfile" (dict "type" "Localhost" "localhostProfile" .seccomp) -}}
{{- end -}}
{{- toYaml $override -}}
{{- end -}}
