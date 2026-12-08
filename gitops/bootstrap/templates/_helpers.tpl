{{/* Shared sync policy. Argument: list of extra syncOptions. */}}
{{- define "bootstrap.syncPolicy" -}}
syncPolicy:
  automated:
    prune: true
    selfHeal: true
  retry:
    limit: 10
    backoff:
      duration: 15s
      factor: 2
      maxDuration: 3m
  syncOptions:
    - CreateNamespace=true
    {{- range . }}
    - {{ . }}
    {{- end }}
{{- end }}
