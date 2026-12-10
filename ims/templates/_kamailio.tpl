{{- /*
# Copyright (C) 2026 Intel Corporation
#
# SPDX-License-Identifier: Apache-2.0
*/ -}}

{{/*
A Kamailio based component (I-CSCF, S-CSCF, P-CSCF, SMSC): the same image runs
files/<name>/<name>_init.sh, selected by COMPONENT_NAME.
Parameters:
  ctx        the root context
  name       icscf, scscf, pcscf or smsc
  ipVar      the environment variable that holds the address the component binds
  ipValue    its value; $(POD_IP) unless the component uses the node's network
  port       TCP port of the startup and readiness probes, 0 for none
  hostNet    run in the node's network namespace
  privileged run privileged (the P-CSCF sets a sysctl)
  extraEnv   more environment, as YAML list items
*/}}
{{- define "ims.kamailio" -}}
{{- $ctx := .ctx -}}
{{- $name := .name -}}
{{- $values := index $ctx.Values $name -}}
apiVersion: apps/v1
kind: Deployment
metadata:
  name: {{ $name }}
  labels:
{{ tuple $name $ctx | include "ims.labels" | indent 4 }}
spec:
  replicas: 1
  selector:
    matchLabels:
{{ tuple $name $ctx | include "ims.labels" | indent 6 }}
  template:
    metadata:
      labels:
{{ tuple $name $ctx | include "ims.labels" | indent 8 }}
      annotations:
        checksum/config: {{ include "ims.configData" (dict "ctx" $ctx "dir" $name) | sha256sum | quote }}
    spec:
      {{- include "ims.podCommon" $ctx | nindent 6 }}
      {{- if .hostNet }}
      hostNetwork: true
      {{- end }}
      {{- include "ims.podDns" $ctx | nindent 6 }}
      {{- include "ims.nodeSelector" (dict "ctx" $ctx "host" .hostNet) | nindent 6 }}
      initContainers:
        # The components resolve each other through the IMS zone: start once it answers.
        - name: wait-dns
          image: {{ $ctx.Values.images.repository }}{{ $ctx.Values.images.tags.kamailio }}
          imagePullPolicy: {{ $ctx.Values.images.pullPolicy }}
          {{- include "ims.securityContext" (dict "ctx" $ctx "name" $name) }}
          env:
            - name: MCC
              value: {{ $ctx.Values.mcc | quote }}
            - name: MNC
              value: {{ $ctx.Values.mnc | quote }}
          command: ["bash", "-c"]
          args:
            - |
              {{ include "ims.domainShell" . }}
              until getent hosts pcscf.$IMS_DOMAIN >/dev/null; do echo "waiting for the IMS DNS"; sleep 3; done
      containers:
        - name: {{ $name }}
          image: {{ $ctx.Values.images.repository }}{{ $ctx.Values.images.tags.kamailio }}
          imagePullPolicy: {{ $ctx.Values.images.pullPolicy }}
          {{- $required := .privileged | ternary (dict "privileged" true "capabilities" (dict "add" (list "NET_ADMIN"))) dict }}
          {{- include "ims.securityContext" (dict "ctx" $ctx "name" $name "required" $required) }}
          env:
            {{- include "ims.commonEnv" $ctx | nindent 12 }}
            - name: COMPONENT_NAME
              value: {{ $name }}
            - name: {{ .ipVar }}
              value: {{ .ipValue | quote }}
            {{- if .extraEnv }}
            {{- .extraEnv | nindent 12 }}
            {{- end }}
          {{- if .port }}
          startupProbe:
            tcpSocket:
              port: {{ .port }}
            periodSeconds: 10
            failureThreshold: 60
          readinessProbe:
            tcpSocket:
              port: {{ .port }}
            periodSeconds: 10
          {{- end }}
          {{- with $values.resources }}
          resources:
{{ toYaml . | indent 12 }}
          {{- end }}
          volumeMounts:
            - name: config
              mountPath: /mnt/{{ $name }}
      volumes:
        {{- include "ims.configVolume" (dict "ctx" $ctx "dir" $name "name" $name) | nindent 8 }}
{{- end -}}
