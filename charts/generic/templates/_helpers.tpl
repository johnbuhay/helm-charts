{{/*
Name of the chart, overridable.
*/}}
{{- define "generic.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Fully qualified release name.
*/}}
{{- define "generic.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- $name := default .Chart.Name .Values.nameOverride -}}
{{- if contains $name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
Unwraps one entry of .Values.resources.

An entry is either a manifest itself, or a wrapper that carries chart-level
controls alongside a `resource:` key. Returns the dict:

  manifest   the manifest to render
  enabled    whether it should be rendered at all
  templating whether to run it through tpl
  hook       the helm.sh/hook value, empty when this is not a hook
  hookWeight the helm.sh/hook-weight value, empty when unset
  hookDelete the helm.sh/hook-delete-policy value, empty when unset

Call it through `include ... | fromYaml`.
*/}}
{{- define "generic.entry" -}}
{{- $ctx := .ctx -}}
{{- $index := .index -}}
{{- $entry := .entry -}}
{{- if not (kindIs "map" $entry) -}}
{{- fail (printf "resources[%d] must be a mapping, got %s" $index (kindOf $entry)) -}}
{{- end -}}
{{- $wrapped := hasKey $entry "resource" -}}
{{- if $wrapped -}}
{{- $unknown := without (keys $entry) "resource" "enabled" "templating" "hook" "hookWeight" "hookDeletePolicy" -}}
{{- if $unknown -}}
{{- fail (printf "resources[%d] is a wrapper but also sets unknown keys %s. A wrapper may only set resource, enabled, templating, hook, hookWeight and hookDeletePolicy." $index (join ", " $unknown)) -}}
{{- end -}}
{{- end -}}
{{- $manifest := ternary (get $entry "resource") $entry $wrapped -}}
{{- $result := dict
      "manifest" $manifest
      "enabled" (ternary (dig "enabled" true $entry) true $wrapped)
      "templating" (ternary (dig "templating" $ctx.Values.templating $entry) $ctx.Values.templating $wrapped)
      "hook" (ternary (dig "hook" "" $entry) "" $wrapped)
      "hookWeight" (ternary (dig "hookWeight" "" $entry) "" $wrapped)
      "hookDelete" (ternary (dig "hookDeletePolicy" "" $entry) "" $wrapped)
-}}
{{- toYaml $result -}}
{{- end -}}

{{/*
Renders one manifest: expands templates, validates it, and applies the
chart's common metadata. Returns the manifest as YAML.

Validation is deliberately strict. A manifest that reaches the API server
without an apiVersion, kind or name fails there with a far worse message,
and inside a List it is harder still to attribute.
*/}}
{{- define "generic.manifest" -}}
{{- $ctx := .ctx -}}
{{- $index := .index -}}
{{- $m := .manifest -}}

{{- if not (kindIs "map" $m) -}}
{{- fail (printf "resources[%d].resource must be a mapping, got %s" $index (kindOf $m)) -}}
{{- end -}}

{{- if .templating -}}
{{- $m = tpl (toYaml $m) $ctx | fromYaml -}}
{{- else -}}
{{- $m = deepCopy $m -}}
{{- end -}}

{{- if not (dig "apiVersion" "" $m) -}}
{{- fail (printf "resources[%d] has no apiVersion" $index) -}}
{{- end -}}
{{- if not (dig "kind" "" $m) -}}
{{- fail (printf "resources[%d] (apiVersion %s) has no kind" $index (dig "apiVersion" "" $m)) -}}
{{- end -}}
{{- if not (dig "metadata" "name" "" $m) -}}
{{- fail (printf "resources[%d] (%s) has no metadata.name" $index (dig "kind" "" $m)) -}}
{{- end -}}

{{- $meta := deepCopy (dig "metadata" dict $m) -}}

{{- $labels := deepCopy (dig "labels" dict $meta) -}}
{{- with $ctx.Values.commonLabels -}}
{{- $labels = merge $labels (deepCopy .) -}}
{{- end -}}
{{- if $labels -}}
{{- $_ := set $meta "labels" $labels -}}
{{- end -}}

{{- $annotations := deepCopy (dig "annotations" dict $meta) -}}
{{- with $ctx.Values.commonAnnotations -}}
{{- $annotations = merge $annotations (deepCopy .) -}}
{{- end -}}
{{- with .hook -}}
{{- $_ := set $annotations "helm.sh/hook" . -}}
{{- end -}}
{{- with .hookWeight -}}
{{- $_ := set $annotations "helm.sh/hook-weight" (printf "%v" .) -}}
{{- end -}}
{{- with .hookDelete -}}
{{- $_ := set $annotations "helm.sh/hook-delete-policy" . -}}
{{- end -}}
{{- if $annotations -}}
{{- $_ := set $meta "annotations" $annotations -}}
{{- end -}}

{{- if and $ctx.Values.defaultNamespace (not (dig "namespace" "" $meta)) -}}
{{- $_ := set $meta "namespace" $ctx.Release.Namespace -}}
{{- end -}}

{{- $_ := set $m "metadata" $meta -}}
{{- toYaml $m -}}
{{- end -}}
