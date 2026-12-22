# helm-pkg-and-push.sh: design

Design notes for `scripts/helm-pkg-and-push.sh`, a CI delivery script that packages a single Helm
chart and pushes it to JFrog Artifactory. Written 2026-12-21 from a read of the script, and
updated the same day to describe it **after** the defects in [the review](helm-pkg-and-push-review.md)
were fixed. Behaviours below were exercised locally against a stubbed Artifactory and a stubbed
`helm`; nothing was run against a real Artifactory.

> The script itself is not committed to this repository. These notes describe
> `helm-pkg-and-push.sh`, a CI delivery script kept outside it.
>
> Created using Anthropic Claude. Keep on internal versions until a human has reviewed and
> verified the content. Share only with people authorised to see the source material.

See also [the review](helm-pkg-and-push-review.md) for defects found, and
[the how-to](helm-pkg-and-push-howto.md) for day-to-day use.

## What problem it solves

A chart repository holds many charts in one git repo. On any given commit, most of them have not
changed. The script answers three questions for one chart, and acts on the answers:

1. Did this chart change at all? If not, do nothing.
2. Is this a finished release or a work-in-progress? That decides which Artifactory repository
   receives it.
3. Has this exact version already been delivered? A released version must never be overwritten.

## The central idea: the version string is the control plane

Nothing in the script is configured by a flag that says "release this". The chart's own
`Chart.yaml: version` decides everything, using the SemVer rule that a hyphen introduces a
pre-release identifier.

| `version` in Chart.yaml | SemVer meaning | Destination repo | Overwritable |
|---|---|---|---|
| `1.4.0` | release | `helm-local` | No |
| `1.4.0-rc.2` | pre-release | `helm-snapshots-local` | Yes |

This is a deliberate choice with a real consequence: **to cut a release you edit a YAML file, not a
pipeline.** The reviewer of a pull request can see, in the diff, exactly what will be published.

The classification is one line:

```bash
REPLACEABLE=$(echo $CHART_VERSION | grep -q - || echo "false")
```

Read it backwards. `grep -q -` succeeds when the version contains a hyphen, so `|| echo "false"`
does *not* run and `REPLACEABLE` is left **empty**. No hyphen means grep fails, `echo` runs, and
`REPLACEABLE` is the string `false`. Every later test is `[[ "$REPLACEABLE" != "false" ]]`, which
reads as "is this replaceable", and an empty string passes it. Verified for `1.2.3` (release),
`1.2.3-rc.1` and `0.1.0-alpha.1` (both pre-release).

## The strategies

### 1. Immutable releases, mutable snapshots

Two physical Artifactory repositories, plus a virtual one that aggregates them for reads:

| Constant | Value | Role |
|---|---|---|
| `IMMUTABLE_REPO` | `helm-local` | Released versions. Written once. |
| `MUTABLE_REPO` | `helm-snapshots-local` | Pre-releases. Overwritten freely while iterating. |
| `VIRTUAL_REPO` | `helm` | Read-only aggregate, used for existence checks. |

Existence is always checked against the **virtual** repo, so a version counts as taken if it
exists in either physical repo. That stops `1.4.0` being released after `1.4.0` was already
pushed as a snapshot under the same name.

### 2. Branch decides the workflow, change decides whether to run

`CI_BRANCH` selects one of two paths, and each path first asks whether the chart changed:

| Branch | Change detection | Workflow |
|---|---|---|
| trunk (`CI_TRUNK_BRANCH`, default `master`) | `git diff "$CI_BEFORE_SHA" HEAD -- <chart>/`, falling back to `HEAD~1` | `release_workflow` |
| anything else | `git diff origin/<trunk> -- <chart>/` | `pre_release_workflow` |

The two comparisons are not symmetrical, and that asymmetry is the point. A branch compares against
the trunk, because the question is "what does this branch propose to change". Trunk compares against
what was there before the push, because the question is "what did this push actually land".

`HEAD~1` is correct for a squash merge and for a merge commit (its first parent is the previous
trunk tip). It is wrong only for a push containing several commits where the chart changed in an
earlier one. Set `CI_BEFORE_SHA` to the pre-push SHA your CI exposes — `GITHUB_EVENT_BEFORE`,
GitLab's `CI_COMMIT_BEFORE_SHA`, Jenkins' `GIT_PREVIOUS_SUCCESSFUL_COMMIT` — and that gap closes.

### 3. Fail the pull request, not the release

The most valuable behaviour is on branches whose version is already a *release* version. The script
does not push anything. It checks whether that version is free and packages the chart to prove the
package builds:

- version is free → report it and exit 0. Merging will succeed.
- version is taken → `FATAL ... exists already`, exit 2.

So "you picked a version that is already published" is discovered on the pull request, days before
anyone merges it. This is the same guarantee that `ct lint --check-version-increment` gives in the
GitHub Actions world, reached by a different route.

### 4. Idempotent delivery by checksum

Before uploading, `helm_push` compares the local archive's SHA-256 against the checksum Artifactory
reported for the existing artifact. Identical content short-circuits:

```
Skipping push, same Chart exists
```

Re-running the pipeline on an unchanged chart is therefore free and harmless.

### 5. Let Artifactory verify the upload

The upload sends all three checksums as headers:

```
X-Checksum-Sha256, X-Checksum-Sha1, X-Checksum-MD5
```

Artifactory validates the body against them and rejects a corrupt transfer, so a truncated upload
fails loudly instead of publishing a broken chart.

### 6. Hydrate dependencies before packaging

`fetch_deps` registers a fixed set of upstream repositories (elastic, prometheus-community,
grafana, jetstack, hashicorp, kube-state-metrics, banzaicloud) plus the Artifactory repo itself,
then runs `helm dep update`. Umbrella charts therefore package with their subcharts resolved.

Two properties matter. Each `helm repo add` is **tolerant**: one unreachable upstream warns and the
run continues, because most charts do not depend on most of the list. And the Artifactory entry is
added with `--password-stdin`, so the API key never appears in the process table.

Dependencies are detected from either `requirements.yaml` (Helm 2) or a `dependencies:` key in
`Chart.yaml` (Helm 3). `SKIP_DEP_UPDATE=1` suppresses the hydration on both paths.

## Order of operations

```mermaid
flowchart TD
    Start(["helm-pkg-and-push.sh CHART_PATH"]) --> Validate["Require CHART_PATH, ARTIFACTORY_APIKEY,<br/>ARTIFACTORY_URL, CI_BRANCH"]

    Validate -->|any missing| Exit1["Report all missing, exit 1"]
    Validate -->|all present| Branch{"CI_BRANCH == trunk?"}

    Branch -->|yes| DiffMaster["git diff CI_BEFORE_SHA HEAD -- CHART_PATH<br/>(fallback HEAD~1)"]
    Branch -->|no| DiffBranch["git diff origin/trunk -- CHART_PATH"]

    DiffMaster -->|no files changed| Skip1["Skip, exit 0"]
    DiffBranch -->|no files changed| Skip2["Skip, exit 0"]

    DiffMaster -->|changed| RelSetup["setup: read name and version,<br/>validate SemVer (else exit 1),<br/>classify release vs pre-release"]
    DiffBranch -->|changed| PreSetup["setup: read name and version,<br/>validate SemVer (else exit 1),<br/>classify release vs pre-release"]

    RelSetup --> RelKind{"pre-release version?"}
    RelKind -->|yes| RelFatal["FATAL: pre-release not<br/>supported on trunk, exit 2"]
    RelKind -->|no| RelCheck["check_for_version<br/>GET /api/storage/helm/NAME.tgz"]

    RelCheck -->|"401 or 403"| Rel401["FATAL: credentials rejected, exit 3"]
    RelCheck -->|"200, exists"| RelExists["FATAL: exists already, exit 2"]
    RelCheck -->|"404, free"| RelPkg["pkg_chart"]
    RelPkg --> RelPush["helm_push to helm-local"]

    PreSetup --> PreKind{"pre-release version?"}
    PreKind -->|yes| PreCheckSnap["check_for_version<br/>in snapshots"]
    PreCheckSnap --> PrePkg["pkg_chart"]
    PrePkg --> PrePush["helm_push to helm-snapshots-local"]
    PreKind -->|no| PreCheck["check_for_version"]

    PreCheck -->|"404, free"| PreOk["Package only.<br/>Report version available, exit 0"]
    PreCheck -->|"exists"| PreFatal["FATAL: exists already, exit 2"]

    RelPush --> Done(["done"])
    PrePush --> Done
    PreOk --> Done
```

### Inside pkg_chart and helm_push

```mermaid
flowchart TD
    Pkg(["pkg_chart"]) --> Deps{"requirements.yaml or Chart.yaml<br/>dependencies present,<br/>and SKIP_DEP_UPDATE unset"}
    Deps -->|true| Fetch["fetch_deps:<br/>tolerant helm repo add x8,<br/>--password-stdin, helm dep update"]
    Deps -->|false| NoFetch["Skip dependency update"]
    Fetch --> Package["helm package CHART_PATH"]
    NoFetch --> Package

    Package --> Push(["helm_push NAME.tgz REPO"])
    Push --> Sha["sha256sum of local archive"]
    Sha --> Compare{"matches checksum in<br/>PAYLOAD from Artifactory?"}
    Compare -->|yes| SkipPush["Skip push, print URI, exit 0"]
    Compare -->|no| Upload["PUT with X-Checksum-Sha256,<br/>X-Checksum-Sha1, X-Checksum-MD5"]
```

## Interface

### Arguments

| Position | Name | Meaning |
|---|---|---|
| `$1` | `CHART_PATH` | Path to the chart directory, e.g. `charts/microservice`. |

`--help` prints the full usage, the environment it reads and its exit codes.

### Environment

| Variable | Required | Used for |
|---|---|---|
| `ARTIFACTORY_URL` | Yes, checked | Prefixed to every API call |
| `ARTIFACTORY_APIKEY` | Yes, checked | `X-JFrog-Art-Api` header, and the `helm repo add` password |
| `CI_BRANCH` | Yes, checked | Selects release vs pre-release workflow |
| `ARTIFACTORY_ORG` | Only by `fetch_deps` | Name of the `helm repo add` entry. A warning, not an error, when unset |
| `ARTIFACTORY_USER` | Only by `fetch_deps` | `helm repo add --username` |
| `CI_TRUNK_BRANCH` | No, default `master` | Which branch name means "trunk" |
| `CI_BEFORE_SHA` | No | The pre-push SHA, for accurate change detection on trunk |
| `SKIP_DEP_UPDATE` | No | Skip `helm dep update` on both the Helm 2 and Helm 3 paths |
| `HELM_BIN` | No, default `helm` | Which helm binary to run |

`USE_HELM3` is gone. It did two unrelated things — copy a binary over `/usr/local/bin/helm`, and
force dependency hydration — and the first is `HELM_BIN`'s job while the second was a bug
([M3](helm-pkg-and-push-review.md)). A caller that set `USE_HELM3=1` should now set
`HELM_BIN=helm3`, or simply put the right `helm` on PATH; dependency hydration happens whenever
dependencies are declared.

### Exit codes

| Code | Meaning |
|---|---|
| 0 | Delivered, skipped as unchanged, skipped as identical, or version confirmed available |
| 1 | Bad input: a required variable is unset, the chart path is missing, or the version is not SemVer |
| 2 | Version conflict: already published, or a pre-release reached trunk |
| 3 | Artifactory rejected the credentials (HTTP 401 or 403) |

The three are distinct so CI can treat them differently: 1 is a configuration error, 2 is the
developer's to fix by bumping a version, 3 is an operations problem with the key.

## Assumptions worth knowing

- **`jq` on PATH.** Used to parse the Artifactory storage API response.
- **A real git history.** Both change checks need at least two commits, and the branch path needs
  `origin/<trunk>` to be fetched. A shallow clone of depth 1 breaks the `HEAD~1` fallback; set
  `CI_BEFORE_SHA`, or fetch more depth.
- **One chart per invocation.** Walking a `charts/` tree is the caller's job.
- **The version in `Chart.yaml` is SemVer.** Anything else is refused rather than guessed at.

Checksums are computed with whichever of `sha256sum`/`shasum -a 256`, `sha1sum`/`shasum -a 1` and
`md5sum`/`md5` is present, so the script runs on macOS as well as Linux CI. Redirects are **not**
followed: the `X-JFrog-Art-Api` header would otherwise be replayed to whatever host a redirect
names.

## How this compares to the GitHub Actions approach

The `helm-charts` repo now uses `chart-releaser` with GitHub Pages instead. The two solve the same
problem with the same core insight and different mechanics:

| Concern | This script | chart-releaser |
|---|---|---|
| Version is the gate | Yes, by SemVer hyphen | Yes, by "release already exists" |
| Immutability | Separate Artifactory repos | GitHub Releases are not recreated |
| Snapshot channel | `helm-snapshots-local` | None. Pre-releases need a separate mechanism |
| Pre-merge check | Built in, fails the PR | `ct lint --check-version-increment` |
| Hosting | Artifactory, authenticated | GitHub Pages, public |

The snapshot channel is the capability the script has that `chart-releaser` does not.
