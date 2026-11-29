{{/* Chart name, truncated to the 63-char DNS label limit. */}}
{{- define "securegitops.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "securegitops.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{- define "securegitops.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "securegitops.labels" -}}
helm.sh/chart: {{ include "securegitops.chart" . }}
{{ include "securegitops.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: securegitops-platform
securegitops.io/environment: {{ .Values.app.environment }}
{{- end }}

{{- define "securegitops.selectorLabels" -}}
app.kubernetes.io/name: {{ include "securegitops.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/component: api
{{- end }}

{{- define "securegitops.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "securegitops.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{/*
Immutable image reference. Digest wins over tag; "latest" and an empty
reference are rejected at render time so a bad value never reaches the cluster
(Kyverno enforces the same rule at admission as a second line of defence).
*/}}
{{- define "securegitops.imageRef" -}}
{{- $img := . -}}
{{- if $img.digest -}}
{{- if not (regexMatch "^sha256:[a-f0-9]{64}$" $img.digest) -}}
{{- fail (printf "image.digest %q is not a valid sha256 digest" $img.digest) -}}
{{- end -}}
{{- if $img.tag -}}
{{- printf "%s:%s@%s" $img.repository $img.tag $img.digest -}}
{{- else -}}
{{- printf "%s@%s" $img.repository $img.digest -}}
{{- end -}}
{{- else if and $img.tag (ne $img.tag "latest") -}}
{{- printf "%s:%s" $img.repository $img.tag -}}
{{- else -}}
{{- fail "image: set an immutable `digest` (preferred) or a non-latest `tag`" -}}
{{- end -}}
{{- end }}

{{- define "securegitops.dbHost" -}}
{{- if .Values.database.host -}}
{{- .Values.database.host -}}
{{- else if .Values.postgresql.enabled -}}
{{- printf "%s-postgresql" (include "securegitops.fullname" .) -}}
{{- else -}}
{{- fail "database.host is required when postgresql.enabled=false" -}}
{{- end -}}
{{- end }}
