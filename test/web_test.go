package test

import (
	"testing"

	"github.com/stretchr/testify/require"
	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	"sigs.k8s.io/yaml"
)

const webChart = "web"

type web struct {
	config     corev1.ConfigMap
	deployment appsv1.Deployment
	service    corev1.Service
}

func renderWeb(t *testing.T, valuesFiles []string, extraArgs ...string) web {
	t.Helper()

	var w web
	for template, object := range map[string]interface{}{
		"configmap.yaml":  &w.config,
		"deployment.yaml": &w.deployment,
		"service.yaml":    &w.service,
	} {
		out, err := renderTemplate(t, webChart, template, valuesFiles, extraArgs...)
		require.NoError(t, err)
		require.NoError(t, yaml.Unmarshal([]byte(out), object))
	}

	return w
}

func TestWebObjectsAreWiredTogether(t *testing.T) {
	w := renderWeb(t, nil)
	pod := w.deployment.Spec.Template

	require.Equal(t, int32(1), *w.deployment.Spec.Replicas)
	require.Equal(t, int32(80), w.service.Spec.Ports[0].Port)
	require.Equal(t, w.service.Spec.Selector, w.deployment.Spec.Selector.MatchLabels)
	require.Subset(t, pod.Labels, w.service.Spec.Selector)
	require.Equal(t, testRelease, w.service.Spec.Selector["app.kubernetes.io/instance"])
	require.Equal(t, pod.Spec.Containers[0].Ports[0].Name, w.service.Spec.Ports[0].TargetPort.StrVal)
	require.Equal(t, w.config.Name, pod.Spec.Volumes[0].ConfigMap.Name)
}

func TestWebOverrides(t *testing.T) {
	base := renderWeb(t, nil)
	updated := renderWeb(t, []string{fixture(webChart, "override")}, "--is-upgrade")

	require.Equal(t, int32(0), *updated.deployment.Spec.Replicas)
	require.Equal(t, int32(9090), updated.service.Spec.Ports[0].Port)
	require.Equal(t, "Updated page", updated.config.Data["index.html"])
	require.NotEqual(t,
		base.deployment.Spec.Template.Annotations["checksum/config"],
		updated.deployment.Spec.Template.Annotations["checksum/config"],
		"a page change must roll the Pods")
}

func TestWebRejectsInvalidValues(t *testing.T) {
	for _, invalid := range []string{"servicePort=65536", "replicaCount=-1", "servicePort=false"} {
		t.Run(invalid, func(t *testing.T) {
			_, err := renderChart(t, webChart, nil, "--set", invalid)
			require.Error(t, err)
		})
	}
}
