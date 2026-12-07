{{/*
Pod security context — SOC 2 hardened defaults.
On OpenShift, set podSecurityContext.fsGroup: null in values (the SCC assigns UIDs).
*/}}
{{- define "kodus-common.podSecurityContext" -}}
runAsNonRoot: true
{{- if not (kindIs "invalid" .Values.podSecurityContext.fsGroup) }}
fsGroup: {{ .Values.podSecurityContext.fsGroup }}
{{- end }}
seccompProfile:
  type: {{ .Values.podSecurityContext.seccompProfile.type | default "RuntimeDefault" }}
{{- end }}

{{/*
Container security context — SOC 2 hardened defaults.
readOnlyRootFilesystem requires a writable /tmp emptyDir (see tmpVolume below).
*/}}
{{- define "kodus-common.containerSecurityContext" -}}
runAsNonRoot: true
readOnlyRootFilesystem: {{ .Values.containerSecurityContext.readOnlyRootFilesystem | default true }}
allowPrivilegeEscalation: false
capabilities:
  drop:
    - ALL
{{- end }}

{{/*
Pod security context for a bundled datastore StatefulSet. On Kubernetes we pin
the image's uid/gid (999); on OpenShift we omit them so the restricted SCC
assigns the range (bundled DBs on OpenShift may still need a permissive SCC —
operator/external is recommended there).

fsGroupChangePolicy OnRootMismatch: with the default (Always) the kubelet
re-applies fsGroup to every file on the PVC whenever it sets the volume up again,
which includes a kubelet restart under a running pod (node/k3s upgrade). That
turns RabbitMQ's .erlang.cookie into 0660 behind the fix-cookie-perms init
container, and every rabbitmq-diagnostics call (the readiness probe) then
refuses it. The volume root keeps gid 999 after the first mount, so later
mounts skip the recursive change.
*/}}
{{- define "kodus-common.datastorePodSecurityContext" -}}
runAsNonRoot: true
seccompProfile:
  type: RuntimeDefault
{{- if ne .Values.platform "openshift" }}
fsGroup: 999
fsGroupChangePolicy: OnRootMismatch
runAsUser: 999
{{- end }}
{{- end }}

{{/*
Writable /tmp volume mount + volume, needed alongside readOnlyRootFilesystem
(Node.js writes to /tmp). All Kodus services log to stdout, so /app/logs is not
required to be writable.
*/}}
{{- define "kodus-common.tmpVolumeMount" -}}
- name: tmp
  mountPath: /tmp
{{- end }}

{{/* Resolve a volume limit: component name > global name > global default > legacy default. */}}
{{- define "kodus-common.emptyDirSizeLimit" -}}
{{- $global := .root.Values.emptyDir | default dict -}}
{{- $local := (.config | default dict).emptyDir | default dict -}}
{{- $globalLimits := $global.sizeLimits | default dict -}}
{{- $localLimits := $local.sizeLimits | default dict -}}
{{- index $localLimits .name | default (index $globalLimits .name) | default $global.defaultSizeLimit | default .fallback -}}
{{- end }}

{{/* Accept the original root context as well as {root, config, fallback} for per-component limits.
fallback is the component's own default, used only when no limit is set at any level. */}}
{{- define "kodus-common.tmpVolume" -}}
{{- $root := .root | default . -}}
{{- $config := .config | default dict -}}
{{- $fallback := .fallback | default "100Mi" -}}
- name: tmp
  emptyDir:
    sizeLimit: {{ include "kodus-common.emptyDirSizeLimit" (dict "root" $root "config" $config "name" "tmp" "fallback" $fallback) | quote }}
{{- end }}
