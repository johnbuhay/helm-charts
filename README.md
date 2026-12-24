# helm-charts

Helm charts published to <https://johnbuhay.github.io/helm-charts/>.

| Chart | Description |
|---|---|
| [generic](charts/generic) | Renders fully defined Kubernetes manifests, in order, as the items of a List. |
| [web](charts/web) | Serves a configurable static page with unprivileged NGINX. |

## Use

```sh
helm repo add johnbuhay https://johnbuhay.github.io/helm-charts/
helm repo update johnbuhay
helm search repo johnbuhay --versions
helm show values johnbuhay/generic
```

Browse releases in the [chart directory](https://johnbuhay.github.io/charts/),
whose source is [johnbuhay/charts](https://github.com/johnbuhay/charts).

## The generic chart

Hand it manifests you have already written. It validates them, applies any
common metadata, and emits them in the order given as the items of a single
Kubernetes `List`.

```yaml
resources:
  - apiVersion: v1
    kind: ConfigMap
    metadata:
      name: app-config
    data:
      key: value
  - apiVersion: v1
    kind: Service
    metadata:
      name: app
    spec:
      selector:
        app: app
      ports:
        - port: 80
```

```sh
helm template demo charts/generic -f my-resources.yaml
```

What the chart adds over pasting the YAML into a file:

- **Validation.** A manifest missing `apiVersion`, `kind` or `metadata.name`
  fails the render with the index that is wrong, instead of failing at the
  API server with a message that does not say which object it meant.
- **Templating.** Entries go through `tpl`, so a manifest can reference
  `{{ .Release.Namespace }}` and friends. Set `templating: false` globally or
  on one entry for manifests that contain Go template syntax of their own,
  such as a Grafana dashboard.
- **Common metadata.** `commonLabels`, `commonAnnotations` and
  `defaultNamespace` are merged into every resource. Anything a resource sets
  itself wins.
- **Per-entry controls.** Wrap an entry to toggle it with `enabled`, or to
  turn it into a Helm hook with `hook`, `hookWeight` and `hookDeletePolicy`.

### What "in order" means

The items appear in the List in the order you wrote them. That is not the
same as being *applied* in that order: Helm sorts what it installs by kind,
so a Service is created before a Deployment whatever the list says. Position
is honoured among objects of the same kind.

When you need ordering across kinds, make those entries hooks and give them
weights. Helm does sort hooks by weight, and runs them in their own phase.
Hooks are emitted as separate documents rather than as List items, because
Helm only reads `helm.sh/hook` annotations at the top level of a document.

Objects created by a hook are not tracked as part of the release, so they are
not removed on `helm uninstall` unless a delete policy says so.

## Layout

| Path | Purpose |
|---|---|
| `charts/<name>/` | One chart per directory. `ct` discovers charts here. |
| `charts/<name>/ci/*-values.yaml` | Fixtures. Each one is rendered by the test suite and installed by `ct install`. |
| `test/` | Go render tests. They run `helm template` and assert on typed Kubernetes objects, with no cluster. |
| `test/configs/` | `ct`, yamllint and kind configuration. |
| `scripts/publish-index-json.sh` | Writes `index.json` beside `index.yaml` on `gh-pages`. Run by the publish workflow. |
| `.github/workflows/` | Lint, render tests, README freshness, kind install, publish. |

## Docs

| Doc | Read it for |
|---|---|
| [helm-pkg-and-push-design.md](docs/helm-pkg-and-push-design.md) | An Artifactory chart-delivery script: its strategies, order of operations and interface |
| [helm-pkg-and-push-howto.md](docs/helm-pkg-and-push-howto.md) | How to deliver a chart with it, and what each log message means |
| [helm-pkg-and-push-review.md](docs/helm-pkg-and-push-review.md) | Review of it, with reproduced evidence and what to fix first |

These describe a script kept outside this repository. They are here as reference
for the versioning strategy it uses, which is the same idea the publish workflow
relies on: the chart version decides what gets released.

## Develop

Install the pinned tools, then run the checks CI runs:

```sh
mise install
```

`ct lint` also shells out to two Python tools that mise does not manage:

```sh
pipx install yamale && pipx install yamllint
```

```sh
make verify
```

`make verify` is `ct lint`, `go vet`, `gofmt`, the render tests and a README
freshness check. It needs no cluster. `make help` lists every target.

To exercise the charts on a real cluster, which needs Docker and kind:

```sh
make install
```

## Add or change a chart

1. `make create-chart NAME=<name>` scaffolds `charts/<name>/`.
2. Annotate each value in `values.yaml` with a `# --` comment. helm-docs turns
   those into the chart README, and CI fails if the README is stale.
3. Add a `charts/<name>/ci/<case>-values.yaml` for each distinct path through
   the templates. The render tests and `ct install` both read these.
4. Add a render test under `test/` asserting on the typed object, not on a
   substring of the YAML.
5. Bump `version` in `Chart.yaml`.

### Versioning

`version` is the chart version and must be bumped whenever a packaged file
changes. `appVersion` is the version of the software the chart deploys and
moves independently.

A published version is immutable. `ct lint` compares each changed chart
against `main` and fails if the contents changed without a version bump, and
the publish job skips a version that already has a release. Reusing a version
with different contents therefore publishes nothing rather than silently
replacing what people already pulled.

Bump the major version for anything that cannot be applied over an existing
release. The common case is a workload's `spec.selector`: Kubernetes treats it
as immutable, so adding or changing a selector label makes `helm upgrade` fail
and the release has to be uninstalled and reinstalled. Say so in the
`artifacthub.io/changes` annotation.

## Publish

Merging to `main` runs the publish workflow, which packages each chart whose
version has no release yet, attaches the archive to a per-chart GitHub
release, and refreshes `index.yaml` on the `gh-pages` branch. It then writes the
same index as `index.json` (`scripts/publish-index-json.sh`), which the
[chart directory](https://johnbuhay.github.io/charts/) reads. Removing a chart
directory does not unpublish versions that were already released.

`index.json` is rewritten only by this workflow. After editing `index.yaml` on
`gh-pages` by hand, run **Publish charts** so the two match.
