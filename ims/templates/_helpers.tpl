{{- /*
# Copyright (C) 2026 Intel Corporation
#
# SPDX-License-Identifier: Apache-2.0
*/ -}}

{{/*
Labels shared by every object of a component.
Usage: {{ tuple "icscf" . | include "ims.labels" | indent 4 }}
*/}}
{{- define "ims.labels" -}}
{{- $app := index . 0 -}}
{{- $ctx := index . 1 -}}
release: {{ $ctx.Release.Name }}
app: {{ $app }}
{{- end -}}

{{/*
The ClusterIP of the IMS DNS Service. Every IMS pod uses that DNS as its only
resolver (it serves the IMS zones and forwards everything else to the cluster
DNS), and a pod's DNS config needs the address when the pod is rendered, so the
Service has a fixed address: dns.clusterIP, or the one an existing Service
already has.
*/}}
{{- define "ims.dnsClusterIP" -}}
{{- $ip := .Values.dns.clusterIP -}}
{{- if not $ip -}}
{{- $svc := lookup "v1" "Service" .Release.Namespace "dns" -}}
{{- if $svc -}}
{{- $ip = $svc.spec.clusterIP -}}
{{- end -}}
{{- end -}}
{{- required "dns.clusterIP must be set to a free address of the cluster's Service CIDR (kubectl cluster-info dump | grep -m1 service-cluster-ip-range)" $ip -}}
{{- end -}}

{{/*
Pod DNS settings: the IMS DNS first and only, with the cluster search domains so
that short Service names (mysql) keep resolving. Usable with hostNetwork too.
*/}}
{{- define "ims.podDns" -}}
dnsPolicy: None
dnsConfig:
  nameservers:
    - {{ include "ims.dnsClusterIP" . | trim }}
  searches:
    - {{ .Release.Namespace }}.svc.{{ .Values.clusterDomain }}
    - svc.{{ .Values.clusterDomain }}
    - {{ .Values.clusterDomain }}
  options:
    - name: ndots
      value: "2"
{{- end -}}

{{/*
Pod spec fields every IMS pod shares.
Usage: {{- include "ims.podCommon" . | nindent 6 }}
*/}}
{{- define "ims.podCommon" -}}
serviceAccountName: ims
{{- if hasKey .Values.images "pullSecrets" }}
imagePullSecrets:
{{ toYaml .Values.images.pullSecrets }}
{{- end }}
{{- end -}}

{{/*
securityContext of the containers of a component, its init containers included:
securityContext, with <name>.securityContext merged over it and then what the
chart needs of the container (required, e.g. privileged) merged over both.
The capabilities the chart adds are added to those of the values, not put in
their place, and a privileged container gets allowPrivilegeEscalation: true,
since Kubernetes rejects a privileged container that sets it to false.
Nothing when that is empty; otherwise a new line and the field, indented by
indent (10 by default, a container of a Deployment).
Usage: {{- include "ims.securityContext" (dict "ctx" . "name" "mysql") }}
*/}}
{{- define "ims.securityContext" -}}
{{- $sc := deepCopy (.ctx.Values.securityContext | default dict) -}}
{{- $component := index .ctx.Values .name | default dict -}}
{{- $sc = mustMergeOverwrite $sc (deepCopy ($component.securityContext | default dict)) -}}
{{- with .required -}}
{{- $add := list -}}
{{- with $sc.capabilities }}{{ $add = .add | default list }}{{ end -}}
{{- $sc = mustMergeOverwrite $sc (deepCopy .) -}}
{{- with .capabilities -}}
{{- $_ := set $sc.capabilities "add" (concat $add (.add | default list) | uniq) -}}
{{- end -}}
{{- if .privileged -}}
{{- $_ := set $sc "allowPrivilegeEscalation" true -}}
{{- end -}}
{{- end -}}
{{- if $sc -}}
{{- dict "securityContext" $sc | toYaml | trimSuffix "\n" | nindent (.indent | default 10) -}}
{{- end -}}
{{- end -}}

{{/*
The ConfigMap data of a component: every file of files/<dir>/, with the "/" of
its path replaced by "__" because a ConfigMap key cannot hold one.
Usage: {{- include "ims.configData" (dict "ctx" . "dir" "pcscf") | nindent 2 }}
*/}}
{{- define "ims.configData" -}}
{{- $dir := .dir -}}
{{- $prefix := printf "files/%s/" $dir -}}
{{- range $path, $_ := .ctx.Files.Glob (printf "files/%s/**" $dir) }}
{{ trimPrefix $prefix $path | replace "/" "__" | quote }}: {{ $.ctx.Files.Get $path | toJson }}
{{- end }}
{{- end -}}

{{/*
The volume of a component's ConfigMap: the files go back to their paths and are
executable, as the init scripts run from it.
Usage: {{- include "ims.configVolume" (dict "ctx" . "dir" "pcscf" "name" "pcscf") | nindent 6 }}
*/}}
{{- define "ims.configVolume" -}}
{{- $dir := .dir -}}
{{- $prefix := printf "files/%s/" $dir -}}
- name: config
  configMap:
    name: {{ .name }}
    defaultMode: 0755
    items:
{{- range $path, $_ := .ctx.Files.Glob (printf "files/%s/**" $dir) }}
      - key: {{ trimPrefix $prefix $path | replace "/" "__" | quote }}
        path: {{ trimPrefix $prefix $path | quote }}
{{- end }}
{{- end -}}

{{/*
Shell that sets IMS_DOMAIN the way the init scripts do from MCC and MNC.
*/}}
{{- define "ims.domainShell" -}}
[ ${#MNC} == 3 ] && IMS_DOMAIN="ims.mnc${MNC}.mcc${MCC}.3gppnetwork.org" || IMS_DOMAIN="ims.mnc0${MNC}.mcc${MCC}.3gppnetwork.org"
{{- end -}}

{{/*
Environment shared by the components.
*/}}
{{- define "ims.commonEnv" -}}
- name: POD_IP
  valueFrom:
    fieldRef:
      fieldPath: status.podIP
- name: MCC
  value: {{ .Values.mcc | quote }}
- name: MNC
  value: {{ .Values.mnc | quote }}
- name: MYSQL_IP
  value: mysql
- name: PYHSS_BIND_PORT
  value: {{ .Values.pyhss.diameterPort | quote }}
- name: ICSCF_BIND_PORT
  value: {{ .Values.icscf.diameterPort | quote }}
- name: SCSCF_BIND_PORT
  value: {{ .Values.scscf.diameterPort | quote }}
- name: PCSCF_BIND_PORT
  value: {{ .Values.pcscf.diameterPort | quote }}
{{- end -}}

{{/*
nodeSelector of a pod; the pods that use the node's network (P-CSCF, RTPengine)
also take hostNodeSelector so that they land on the node whose address is pcscfIp.
Usage: {{- include "ims.nodeSelector" (dict "ctx" . "host" true) | nindent 6 }}
*/}}
{{- define "ims.nodeSelector" -}}
{{- $ns := dict -}}
{{- $ns = merge $ns (.ctx.Values.nodeSelector | default dict) -}}
{{- if .host -}}
{{- $ns = merge $ns (.ctx.Values.hostNodeSelector | default dict) -}}
{{- end -}}
{{- if $ns }}
nodeSelector:
{{ toYaml $ns | indent 2 }}
{{- end }}
{{- end -}}

{{/*
What the P-CSCF needs besides the common environment: the RTPengine it controls
and the AF (N5 proxy) it asks for QoS. Both are used as host names or addresses
in the configuration, so the AF is reached through the cluster DNS.
*/}}
{{- define "ims.pcscfEnv" -}}
- name: DEPLOY_MODE
  value: "5G"
{{- if .Values.pcscf.nonlocalBind }}
- name: NONLOCAL_BIND
  value: "true"
{{- end }}
- name: RTPENGINE_IP
  value: {{ required "pcscfIp must be set" .Values.pcscfIp | quote }}
- name: N5_PROXY_IP
  value: {{ .Values.af.host | quote }}
- name: N5_PROXY_PORT
  value: {{ .Values.af.port | quote }}
{{- end -}}

{{/*
The IMS domain, built from mcc and mnc as the init scripts do (a 2 digit MNC gets a leading 0).
*/}}
{{- define "ims.domain" -}}
{{- $mnc := .Values.mnc | toString -}}
ims.mnc{{ if ne (len $mnc) 3 }}0{{ end }}{{ $mnc }}.mcc{{ .Values.mcc }}.3gppnetwork.org
{{- end -}}

{{/*
subscribers.json of the provisioning Job.
*/}}
{{- define "ims.provisionConfig" -}}
{{- $p := .Values.provisioning -}}
{{- dict "imsDomain" (include "ims.domain" .) "scscfPort" .Values.scscf.sipPort "apns" $p.apns "defaultApn" $p.defaultApn "apnList" $p.apnList "workers" $p.workers "subscribers" $p.subscribers | toJson -}}
{{- end -}}
