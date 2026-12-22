package test

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/gruntwork-io/terratest/modules/helm"
	"github.com/stretchr/testify/require"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"sigs.k8s.io/yaml"
)

const genericChart = "generic"

// list mirrors the rendered v1 List. The items stay as raw maps because the
// chart accepts any manifest, not a fixed set of kinds.
type list struct {
	APIVersion string                   `json:"apiVersion"`
	Kind       string                   `json:"kind"`
	Metadata   metav1.ObjectMeta        `json:"metadata"`
	Items      []map[string]interface{} `json:"items"`
}

// renderList renders the chart and returns the List document, failing the
// test if one was not produced.
func renderList(t *testing.T, valuesFiles []string, extraArgs ...string) list {
	t.Helper()

	out, err := renderTemplate(t, genericChart, "list.yaml", valuesFiles, extraArgs...)
	require.NoError(t, err)

	var l list
	require.NoError(t, yaml.Unmarshal([]byte(out), &l))
	require.Equal(t, "List", l.Kind)
	require.Equal(t, "v1", l.APIVersion)

	return l
}

// names returns each item's metadata.name, in list order.
func names(t *testing.T, l list) []string {
	t.Helper()

	out := make([]string, 0, len(l.Items))
	for _, item := range l.Items {
		meta, ok := item["metadata"].(map[string]interface{})
		require.True(t, ok, "item has no metadata")
		name, ok := meta["name"].(string)
		require.True(t, ok, "item has no metadata.name")
		out = append(out, name)
	}

	return out
}

// With nothing supplied the chart must render no document at all. An empty
// List would be sent to an API server that has no List resource.
func TestGenericRendersNothingWhenEmpty(t *testing.T) {
	t.Parallel()

	out, err := renderChart(t, genericChart, []string{fixture(genericChart, "default")})
	require.NoError(t, err)

	for _, line := range strings.Split(out, "\n") {
		trimmed := strings.TrimSpace(line)
		if trimmed == "" || trimmed == "---" || strings.HasPrefix(trimmed, "#") {
			continue
		}
		t.Fatalf("expected no rendered objects, got line %q", line)
	}
}

// The whole point of the chart: items come out in the order given.
func TestGenericPreservesOrder(t *testing.T) {
	t.Parallel()

	l := renderList(t, []string{fixture(genericChart, "ordered")})

	require.Equal(t, []string{"first", "second", "third"}, names(t, l))

	// Position is carried in the data, so a reordering that happened to keep
	// the names aligned would still be caught.
	for i, item := range l.Items {
		data, ok := item["data"].(map[string]interface{})
		require.True(t, ok)
		require.Equal(t, []string{"1", "2", "3"}[i], data["position"])
	}
}

// The List itself needs a name: helm lint --strict rejects an object without
// one, and that is what pushed this chart away from a List once already.
func TestGenericListIsNamed(t *testing.T) {
	t.Parallel()

	l := renderList(t, []string{fixture(genericChart, "ordered")})
	require.Equal(t, testRelease+"-generic", l.Metadata.Name)

	l = renderList(t, []string{fixture(genericChart, "ordered")},
		"--set", "fullnameOverride=my-resources")
	require.Equal(t, "my-resources", l.Metadata.Name)
}

// Manifests are passed through unchanged apart from the metadata the chart
// is configured to add.
func TestGenericPassesResourcesThrough(t *testing.T) {
	t.Parallel()

	l := renderList(t, []string{fixture(genericChart, "ordered")})
	require.Len(t, l.Items, 3)

	var cm corev1.ConfigMap
	raw, err := yaml.Marshal(l.Items[0])
	require.NoError(t, err)
	require.NoError(t, yaml.Unmarshal(raw, &cm))

	require.Equal(t, "ConfigMap", cm.Kind)
	require.Equal(t, "v1", cm.APIVersion)
	require.Equal(t, "first", cm.Name)
	require.Equal(t, "1", cm.Data["position"])
}

// Entries go through tpl by default, so they can reference release context.
func TestGenericExpandsTemplates(t *testing.T) {
	t.Parallel()

	l := renderList(t, []string{fixture(genericChart, "templated")})
	require.Len(t, l.Items, 1)

	require.Equal(t, []string{testRelease + "-config"}, names(t, l))

	data := l.Items[0]["data"].(map[string]interface{})
	require.Equal(t, testNamespace, data["namespace"])
}

// Common metadata is merged in, and anything the resource sets itself wins.
func TestGenericCommonMetadata(t *testing.T) {
	t.Parallel()

	l := renderList(t, []string{fixture(genericChart, "metadata")})
	require.Len(t, l.Items, 2)

	byName := map[string]metav1.ObjectMeta{}
	for _, item := range l.Items {
		raw, err := yaml.Marshal(item["metadata"])
		require.NoError(t, err)

		var meta metav1.ObjectMeta
		require.NoError(t, yaml.Unmarshal(raw, &meta))
		byName[meta.Name] = meta
	}

	inherited := byName["inherits-everything"]
	require.Equal(t, "platform", inherited.Labels["app.kubernetes.io/part-of"])
	require.Equal(t, "sre", inherited.Labels["team"])
	require.Equal(t, "helm", inherited.Annotations["example.com/source"])
	require.Equal(t, testNamespace, inherited.Namespace,
		"defaultNamespace must fill in the release namespace")

	own := byName["keeps-its-own"]
	require.Equal(t, "platform", own.Labels["team"],
		"a label set on the resource must win over commonLabels")
	require.Equal(t, "platform", own.Labels["app.kubernetes.io/part-of"],
		"other common labels must still be merged in")
}

// defaultNamespace fills in only where the resource is silent. The fixture
// for this is render-only: see test/fixtures for why it cannot be a ci case.
func TestGenericDefaultNamespaceDoesNotOverride(t *testing.T) {
	t.Parallel()

	l := renderList(t, []string{testFixture("explicit-namespace")})
	require.Len(t, l.Items, 2)

	byName := map[string]string{}
	for _, item := range l.Items {
		meta := item["metadata"].(map[string]interface{})
		namespace, _ := meta["namespace"].(string)
		byName[meta["name"].(string)] = namespace
	}

	require.Equal(t, "somewhere-else", byName["pinned"],
		"defaultNamespace must not overwrite a namespace the resource sets")
	require.Equal(t, testNamespace, byName["unpinned"],
		"defaultNamespace must fill in where the resource is silent")
}

// A ci/ fixture is installed by ct install into a namespace it creates per
// case, so a resource pinned to a namespace fails the install. Keep that
// mistake out of ci/ rather than rediscovering it in CI.
func TestCIFixturesDoNotPinNamespaces(t *testing.T) {
	t.Parallel()

	paths, err := filepath.Glob(filepath.Join("..", "charts", "*", "ci", "*.yaml"))
	require.NoError(t, err)
	require.NotEmpty(t, paths, "expected to find ci fixtures")

	for _, path := range paths {
		t.Run(filepath.Base(filepath.Dir(filepath.Dir(path)))+"/"+filepath.Base(path), func(t *testing.T) {
			t.Parallel()

			raw, err := os.ReadFile(path)
			require.NoError(t, err)

			var values struct {
				Resources []map[string]interface{} `json:"resources"`
			}
			require.NoError(t, yaml.Unmarshal(raw, &values))

			for i, entry := range values.Resources {
				manifest := entry
				if wrapped, ok := entry["resource"].(map[string]interface{}); ok {
					manifest = wrapped
				}

				meta, ok := manifest["metadata"].(map[string]interface{})
				if !ok {
					continue
				}

				require.Empty(t, meta["namespace"],
					"resources[%d] pins a namespace, which ct install cannot create", i)
			}
		})
	}
}

// A disabled entry disappears, and templating can be turned off for one
// entry without affecting the rest.
func TestGenericWrapperControls(t *testing.T) {
	t.Parallel()

	l := renderList(t, []string{fixture(genericChart, "wrapped")})

	require.Equal(t, []string{"plain", "raw-template"}, names(t, l),
		"the disabled entry must not render, and the hook must not be a List item")

	data := l.Items[1]["data"].(map[string]interface{})
	require.Equal(t, "{{ not_a_helm_variable }}", data["dashboard"],
		"templating: false must leave Go template syntax untouched")
}

// Hook annotations are only read at the top level of a document, so a hook
// has to be its own document rather than an item of the List.
func TestGenericHooksRenderAsSeparateDocuments(t *testing.T) {
	t.Parallel()

	out, err := renderTemplate(t, genericChart, "hooks.yaml",
		[]string{fixture(genericChart, "wrapped")})
	require.NoError(t, err)

	var cm corev1.ConfigMap
	helm.UnmarshalK8SYaml(t, out, &cm)

	require.Equal(t, "runs-first", cm.Name)
	require.Equal(t, "pre-install,pre-upgrade", cm.Annotations["helm.sh/hook"])
	require.Equal(t, "-5", cm.Annotations["helm.sh/hook-weight"])
	require.Equal(t, "before-hook-creation", cm.Annotations["helm.sh/hook-delete-policy"])

	require.NotContains(t, out, "kind: List",
		"a hook must not be wrapped in a List")
}

// An incomplete or malformed entry must stop the render with a message that
// names the index, rather than reaching the API server.
func TestGenericValidatesEntries(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name    string
		args    []string
		wantErr string
	}{
		{
			name: "no apiVersion",
			args: []string{
				"--set", "resources[0].kind=ConfigMap",
				"--set", "resources[0].metadata.name=a",
			},
			wantErr: "resources[0] has no apiVersion",
		},
		{
			name: "no kind",
			args: []string{
				"--set", "resources[0].apiVersion=v1",
				"--set", "resources[0].metadata.name=a",
			},
			wantErr: "resources[0] (apiVersion v1) has no kind",
		},
		{
			name: "no metadata.name",
			args: []string{
				"--set", "resources[0].apiVersion=v1",
				"--set", "resources[0].kind=ConfigMap",
			},
			wantErr: "resources[0] (ConfigMap) has no metadata.name",
		},
		{
			name: "the index names the offending entry, not the first",
			args: []string{
				"--set", "resources[0].apiVersion=v1",
				"--set", "resources[0].kind=ConfigMap",
				"--set", "resources[0].metadata.name=fine",
				"--set", "resources[1].apiVersion=v1",
				"--set", "resources[1].kind=Secret",
			},
			wantErr: "resources[1] (Secret) has no metadata.name",
		},
		{
			name: "a wrapper may not carry unknown keys",
			args: []string{
				"--set", "resources[0].resource.apiVersion=v1",
				"--set", "resources[0].resource.kind=ConfigMap",
				"--set", "resources[0].resource.metadata.name=a",
				"--set", "resources[0].enabledd=true",
			},
			wantErr: "resources[0] is a wrapper but also sets unknown keys enabledd",
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			_, err := renderChart(t, genericChart, nil, tc.args...)
			require.Error(t, err)
			require.Contains(t, err.Error(), tc.wantErr)
		})
	}
}
