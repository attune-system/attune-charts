{{- define "attune.recordedHeadlessService" -}}
{{- printf "%s-recorded" (include "attune.fullname" . | trunc 54 | trimSuffix "-") -}}
{{- end -}}

{{- define "attune.validateRecordedAdmission" -}}
{{- $profile := .Values.recordedAdmission | default dict -}}
{{- $common := include "attune.secretName" . -}}
{{- if or (empty $profile.sharedSecret) (eq $profile.sharedSecret $common) (eq $profile.sharedSecret (include "attune.identitySecretName" .)) -}}
{{- fail "recordedAdmission.sharedSecret must name a separate non-database runtime Secret" -}}
{{- end -}}
{{- if not .Values.workloadSecurity.enabled -}}
{{- fail "recordedAdmission requires workloadSecurity.enabled for private identity file ownership" -}}
{{- end -}}
{{- if .Values.database.postgresql.provisioning.enabled -}}
{{- fail "recordedAdmission requires offline provisioning; disable database.postgresql.provisioning" -}}
{{- end -}}
{{- if not $profile.quiesced -}}
  {{- if or (empty $profile.generation) (eq $profile.generation "00000000-0000-0000-0000-000000000000") -}}
    {{- fail "recordedAdmission.generation must name the activated rollout before starting the cohort" -}}
  {{- end -}}
  {{- $_ := required "recordedAdmission.caSecret is required for certificate-verified PostgreSQL" $profile.caSecret -}}
  {{- $_ := required "recordedAdmission.readinessSecret is required to check the recorded cohort" $profile.readinessSecret -}}
  {{- $_ := required "corePack.deploymentTokenSecret is required for recorded admission" .Values.corePack.deploymentTokenSecret -}}
{{- end -}}
{{- if or .Values.managerPools.pools
    (eq .Values.database.postgresql.majorUpgradeStage "cutover") .Values.storage.object.migrateFromSharedVolume
    (eq (include "attune.storageCutoverRequired" .) "true") -}}
{{- fail "recordedAdmission requires offline database management and cannot be combined with managerPools or a storage/database cutover" -}}
{{- end -}}
{{- if empty .Values.actionWorkers -}}
{{- fail "recordedAdmission requires at least one direct action worker" -}}
{{- end -}}
{{- $slots := dict -}}
{{- range $name := list "api" "executor" "notifier" "supervisor" -}}
  {{- $_ := set $slots $name (get $profile $name) -}}
{{- end -}}
{{- range $group := list "actionWorkers" "sensorWorkers" -}}
  {{- $expected := dict -}}
  {{- range $pool := get $.Values $group -}}
    {{- $_ := set $expected $pool.name true -}}
    {{- $_ := set $slots (printf "%s.%s" $group $pool.name) (get (get $profile $group) $pool.name) -}}
  {{- end -}}
  {{- range $name := keys (get $profile $group) -}}
    {{- if not (hasKey $expected $name) -}}
      {{- fail (printf "recordedAdmission.%s has unknown pool %s" $group $name) -}}
    {{- end -}}
  {{- end -}}
{{- end -}}
{{- $seen := dict $profile.sharedSecret true $common true (include "attune.identitySecretName" .) true -}}
{{- range $separate := list $profile.caSecret $profile.readinessSecret $profile.initialUserSecret .Values.corePack.deploymentTokenSecret -}}
  {{- if $separate -}}
    {{- if hasKey $seen $separate -}}
      {{- fail "recordedAdmission requires separate CA, readiness, initial-user, publication and runtime Secrets" -}}
    {{- end -}}
    {{- $_ := set $seen $separate true -}}
  {{- end -}}
{{- end -}}
{{- range $members := values $slots -}}
  {{- range $name := $members -}}
    {{- if or (not (kindIs "string" $name)) (empty $name) (hasKey $seen $name) -}}
      {{- fail "recordedAdmission requires distinct existing Secret names for every database process" -}}
    {{- end -}}
    {{- $_ := set $seen $name true -}}
  {{- end -}}
{{- end -}}
{{- end -}}

{{- define "attune.databaseWorkloads" -}}
{{- $root := .root -}}
{{- $profile := $root.Values.recordedAdmission | default dict -}}
{{- if not $profile.enabled -}}
{{ .base }}
{{- else -}}
{{- $original := fromYaml .base -}}
{{- $baseName := $original.metadata.name -}}
{{- if or (not (kindIs "slice" .members)) (ne (len .members) (int $original.spec.replicas)) (and .reporter (empty .members)) -}}
{{- fail (printf "%s needs one recordedAdmission Secret per configured replica" $baseName) -}}
{{- end -}}
{{- range $index, $secret := .members }}
{{- if $index }}
---
{{- end }}
{{- $workload := deepCopy $original -}}
{{- $slot := printf "%s-r%s-%d" ($baseName | trunc 47 | trimSuffix "-") ($baseName | sha256sum | trunc 6) $index -}}
{{- $_ := set $workload "kind" "StatefulSet" -}}
{{- $_ := set $workload.metadata "name" $slot -}}
{{- $_ := set $workload.spec "replicas" (ternary 0 1 $profile.quiesced) -}}
{{- $_ := set $workload.spec "serviceName" (include "attune.recordedHeadlessService" $root) -}}
{{- $_ := set $workload.spec "updateStrategy" (dict "type" "OnDelete") -}}
{{- $_ := set $workload.spec.selector.matchLabels "attune.dev/recorded-slot" $slot -}}
{{- $_ := set $workload.spec.template.metadata.labels "attune.dev/recorded-slot" $slot -}}
{{- $_ := set $workload.spec.template.metadata.labels "attune.dev/recorded-profile" "true" -}}
{{- $_ := unset $workload.spec.template.metadata.labels "attune.dev/release-revision" -}}
{{- with $workload.spec.template.metadata.annotations -}}
  {{- $_ := unset . "attune.dev/release-revision" -}}
{{- end -}}
{{- if $profile.generation -}}
{{- $_ := set $workload.spec.template.metadata.labels "attune.dev/recorded-generation" $profile.generation -}}
{{- end -}}
{{- $pod := $workload.spec.template.spec -}}
{{- $main := index $pod.containers 0 -}}
{{- if $profile.caSecret -}}
  {{- $_ := set $pod "volumes" (append $pod.volumes (include "attune.recordedPostgresCAVolume" $root | fromYaml)) -}}
  {{- $_ := set $main "volumeMounts" (append $main.volumeMounts (include "attune.recordedPostgresCAMount" $root | fromYaml)) -}}
{{- end -}}
{{- $common := include "attune.secretName" $root -}}
{{- range $from := $main.envFrom -}}
  {{- if and $from.secretRef (eq $from.secretRef.name $common) -}}
    {{- $_ := set $from.secretRef "name" $profile.sharedSecret -}}
  {{- end -}}
{{- end -}}
{{- $env := list -}}
{{- range $entry := $main.env -}}
  {{- if ne $entry.name "ATTUNE__DATABASE__URL" -}}
    {{- if and $entry.valueFrom $entry.valueFrom.secretKeyRef (eq $entry.valueFrom.secretKeyRef.name $common) -}}
      {{- $_ := set $entry.valueFrom.secretKeyRef "name" $profile.sharedSecret -}}
    {{- end -}}
    {{- $env = append $env $entry -}}
  {{- else if not (and $entry.valueFrom $entry.valueFrom.secretKeyRef (eq $entry.valueFrom.secretKeyRef.name $common)) -}}
    {{- fail (printf "%s sets a duplicate ATTUNE__DATABASE__URL" $baseName) -}}
  {{- end -}}
  {{- if eq $entry.name "ATTUNE_RECORDED_CONSUMER_IDENTITY_FILE" -}}
    {{- fail (printf "%s sets a duplicate ATTUNE_RECORDED_CONSUMER_IDENTITY_FILE" $baseName) -}}
  {{- end -}}
{{- end -}}
{{- $env = append $env (dict "name" "ATTUNE__DATABASE__URL" "valueFrom" (dict "secretKeyRef" (dict "name" $secret "key" "database-url"))) -}}
{{- $init := list -}}
{{- range $container := $pod.initContainers -}}
  {{- if ne $container.name "wait-for-schema" -}}
    {{- $init = append $init $container -}}
  {{- end -}}
{{- end -}}
{{- if $.reporter -}}
  {{- $path := "/var/run/attune-recorded" -}}
  {{- $env = append $env (dict "name" "ATTUNE_RECORDED_CONSUMER_IDENTITY_FILE" "value" (printf "%s/private/identity.json" $path)) -}}
  {{- $uid := required "recorded consumer needs a nonroot runAsUser" $main.securityContext.runAsUser -}}
  {{- $gid := required "recorded consumer needs a nonroot runAsGroup" $main.securityContext.runAsGroup -}}
  {{- if or (le (int $uid) 0) (le (int $gid) 0) -}}
    {{- fail "recorded consumer requires positive runAsUser and runAsGroup" -}}
  {{- end -}}
  {{- $initSecurity := include "attune.containerSecurityContext" (dict "root" $root "identity" "helper"
        "override" (dict "runAsUser" (int $uid) "runAsGroup" (int $gid) "allowPrivilegeEscalation" false "runAsNonRoot" true)) | fromYaml -}}
  {{- $copy := dict "name" "install-recorded-identity" "image" "busybox:1.36" "command" (list "/bin/sh" "-ec")
       "args" (list "umask 077; mkdir -p /output/private; cat /input/identity.json > /output/private/identity.json; chmod 600 /output/private/identity.json")
       "securityContext" $initSecurity.securityContext "volumeMounts" (list
        (dict "name" "recorded-projection" "mountPath" "/input" "readOnly" true)
        (dict "name" "recorded-identity" "mountPath" "/output")) -}}
  {{- $init = append $init $copy -}}
  {{- $_ := set $pod "volumes" (concat $pod.volumes (list
        (dict "name" "recorded-projection" "secret" (dict "secretName" $secret "items" (list (dict "key" "identity.json" "path" "identity.json"))))
        (dict "name" "recorded-identity" "emptyDir" (dict "medium" "Memory" "sizeLimit" "1Mi")))) -}}
  {{- $_ := set $main "volumeMounts" (append $main.volumeMounts (dict "name" "recorded-identity" "mountPath" $path "readOnly" true)) -}}
{{- end -}}
{{- $_ := set $main "env" $env -}}
{{- if $init -}}
  {{- $_ := set $pod "initContainers" $init -}}
{{- else -}}
  {{- $_ := unset $pod "initContainers" -}}
{{- end }}
{{ toYaml $workload }}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "attune.recordedPostgresCAMount" -}}
name: recorded-postgres-ca
mountPath: /var/run/attune-postgres
readOnly: true
{{- end -}}

{{- define "attune.recordedPostgresCAVolume" -}}
name: recorded-postgres-ca
secret:
  secretName: {{ .Values.recordedAdmission.caSecret | quote }}
  items:
    - key: ca.pem
      path: ca.pem
{{- end -}}

{{- define "attune.recordedReadinessConfig" -}}
{{- $fullname := include "attune.fullname" . -}}
{{- $name := printf "%s-recorded-ready" $fullname -}}
{{- if gt (len $name) 63 -}}
{{- $suffix := printf "-%s-recorded-ready" (sha256sum $fullname | trunc 8) -}}
{{- printf "%s%s" ($fullname | trunc (int (sub 63 (len $suffix))) | trimSuffix "-") $suffix -}}
{{- else -}}
{{- $name -}}
{{- end -}}
{{- end -}}

{{- define "attune.recordedReadinessEnv" -}}
- {name: PGSERVICEFILE, value: /var/run/attune-recorded-readiness/pg_service.conf}
- {name: APP_SCHEMA, value: {{ .Values.database.schema | quote }}}
- {name: ROLLOUT_GENERATION, value: {{ .Values.recordedAdmission.generation | quote }}}
- {name: API_COUNT, value: {{ len .Values.recordedAdmission.api | quote }}}
- {name: EXECUTOR_COUNT, value: {{ len .Values.recordedAdmission.executor | quote }}}
- {name: NOTIFIER_COUNT, value: {{ len .Values.recordedAdmission.notifier | quote }}}
{{- $workers := 0 }}
{{- range .Values.recordedAdmission.actionWorkers }}
  {{- $workers = add $workers (len .) }}
{{- end }}
- {name: WORKER_COUNT, value: {{ $workers | quote }}}
{{- end -}}

{{- define "attune.recordedReadinessMounts" -}}
- name: recorded-readiness
  mountPath: /var/run/attune-recorded-readiness
  readOnly: true
- name: recorded-readiness-check
  mountPath: /opt/attune/recorded-readiness
  readOnly: true
- {{- include "attune.recordedPostgresCAMount" . | nindent 2 }}
{{- end -}}

{{- define "attune.recordedReadinessVolumes" -}}
- name: recorded-readiness
  secret:
    secretName: {{ .Values.recordedAdmission.readinessSecret | quote }}
    items: [{key: pg_service.conf, path: pg_service.conf}]
- name: recorded-readiness-check
  configMap:
    name: {{ include "attune.recordedReadinessConfig" . | quote }}
{{- end -}}

{{- define "attune.recordedReadinessContainer" -}}
- name: recorded-ready
  image: postgres:18-alpine
  {{- include "attune.containerSecurityContext" (dict "root" . "identity" "postgres") | nindent 2 }}
  command: ["/bin/sleep", "2147483647"]
  readinessProbe:
    exec:
      command: ["/bin/sh", "/opt/attune/recorded-readiness/recorded-ready.sh"]
    periodSeconds: 10
    timeoutSeconds: 8
    failureThreshold: 1
  env:
    {{- include "attune.recordedReadinessEnv" . | nindent 4 }}
  volumeMounts:
    {{- include "attune.recordedReadinessMounts" . | nindent 4 }}
{{- end -}}
