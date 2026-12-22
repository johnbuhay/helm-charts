<!-- Describe what changes and why. Link an issue if there is one. -->

## What changed

## Why

## Checklist

- [ ] `Chart.yaml` `version` bumped for every chart whose packaged files changed.
      A published version is immutable; CI refuses to overwrite one.
- [ ] Breaking change? Major bump, and the `Chart.yaml` annotation says what breaks.
      Adding or changing a workload `spec.selector` is breaking: Kubernetes
      rejects the upgrade and the release must be reinstalled.
- [ ] `make verify` passes locally (`ct lint`, render tests, README freshness).
- [ ] New or changed behaviour has a render test under `test/`.
- [ ] New values are annotated with `# --` so helm-docs documents them,
      and `make docs` has been run.
- [ ] A `ci/<case>-values.yaml` fixture covers the new path, so `ct install`
      exercises it on a real cluster.
- [ ] No credentials, tokens or hostnames in values, fixtures or templates.
