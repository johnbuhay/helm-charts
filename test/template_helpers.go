package test

import (
	"fmt"
	"path/filepath"
	"testing"

	"github.com/gruntwork-io/terratest/modules/helm"
	"github.com/gruntwork-io/terratest/modules/k8s"
)

const (
	// testNamespace and testRelease are fixed so that expected values in
	// tests can be written as literals rather than built at runtime.
	testNamespace = "testing"
	testRelease   = "release-name"

	// kubeVersion is the API version templates are rendered against. Keep
	// it in step with the kind node image used by the CI install job.
	kubeVersion = "1.31.0"
)

// chartPath returns the path to a chart relative to the test directory.
func chartPath(chart string) string {
	return filepath.Join("..", "charts", chart)
}

// fixture returns the path to a ci/ values file for a chart.
func fixture(chart, name string) string {
	return filepath.Join("..", "charts", chart, "ci", name+"-values.yaml")
}

// testFixture returns the path to a values file under test/fixtures. These
// are cases that must not be installed, so they cannot live in a chart's ci/
// directory, which ct install runs against a real cluster.
func testFixture(name string) string {
	return filepath.Join("fixtures", name+"-values.yaml")
}

// renderTemplate renders exactly one template of a chart and returns its
// YAML. The error is returned rather than raised so that tests can assert on
// templates that are expected to be absent or to call fail.
func renderTemplate(t *testing.T, chart, template string, valuesFiles []string, extraArgs ...string) (string, error) {
	t.Helper()

	options := &helm.Options{
		ValuesFiles:    valuesFiles,
		KubectlOptions: k8s.NewKubectlOptions("", "", testNamespace),
	}

	args := append([]string{"--kube-version", kubeVersion}, extraArgs...)
	templatePath := fmt.Sprintf("templates/%s", template)

	return helm.RenderTemplateE(t, options, chartPath(chart), testRelease, []string{templatePath}, args...)
}

// renderChart renders every template of a chart. Use it to assert on the set
// of objects a values file produces, rather than on one object's contents.
func renderChart(t *testing.T, chart string, valuesFiles []string, extraArgs ...string) (string, error) {
	t.Helper()

	options := &helm.Options{
		ValuesFiles:    valuesFiles,
		KubectlOptions: k8s.NewKubectlOptions("", "", testNamespace),
	}

	args := append([]string{"--kube-version", kubeVersion}, extraArgs...)

	return helm.RenderTemplateE(t, options, chartPath(chart), testRelease, nil, args...)
}
