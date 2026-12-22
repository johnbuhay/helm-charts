# helm-pkg-and-push.sh: design

Design notes for `scripts/helm-pkg-and-push.sh`, a CI delivery script that packages a single Helm
chart and pushes it to JFrog Artifactory. Written 2026-12-21 from a read of the script at
226 lines, with the behaviours below exercised locally where they could be tested without
Artifactory access.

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
| `master` | `git diff HEAD HEAD~1 -- <chart>/` | `release_workflow` |
| anything else | `git diff origin/master -- <chart>/` | `pre_release_workflow` |

The two comparisons are not symmetrical, and that asymmetry is the point. A branch compares against
the trunk, because the question is "what does this branch propose to change". Master compares
against its own predecessor commit, because the question is "what did this merge actually land".

### 3. Fail the pull request, not the release

The most valuable behaviour is on branches whose version is already a *release* version. The script
does not push anything. It checks whether that version is free and packages the chart to prove the
package builds:

- version is free → report it and exit 0. Merging will succeed.
- version is taken → `FATAL ... exists already`, exit 1.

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

## Order of operations

```mermaid
flowchart TD
    Start(["sh helm-pkg-and-push.sh CHART_PATH"]) --> Helm3{"USE_HELM3 set?"}
    Helm3 -->|yes| Swap["cp helm3 over /usr/local/bin/helm"]
    Helm3 -->|no| Validate
    Swap --> Validate["Require CHART_PATH, ARTIFACTORY_APIKEY, CI_BRANCH"]

    Validate -->|any missing| Exit1["exit 1"]
    Validate -->|all present| Branch{"CI_BRANCH == master?"}

    Branch -->|yes| DiffMaster["git diff HEAD HEAD~1 -- CHART_PATH"]
    Branch -->|no| DiffBranch["git diff origin/master -- CHART_PATH"]

    DiffMaster -->|no files changed| Skip1["Skip, exit 0"]
    DiffBranch -->|no files changed| Skip2["Skip, exit 0"]

    DiffMaster -->|changed| RelSetup["setup: read name and version,<br/>classify release vs pre-release"]
    DiffBranch -->|changed| PreSetup["setup: read name and version,<br/>classify release vs pre-release"]

    RelSetup --> RelKind{"pre-release version?"}
    RelKind -->|yes| RelFatal["FATAL: pre-release not<br/>supported on master, exit 1"]
    RelKind -->|no| RelCheck["check_for_version<br/>GET /api/storage/helm/NAME.tgz"]

    RelCheck -->|"401"| Rel401["exit 401, seen as 145"]
    RelCheck -->|"200, exists"| RelExists["FATAL: exists already, exit 1"]
    RelCheck -->|"404, free"| RelPkg["pkg_chart"]
    RelPkg --> RelPush["helm_push to helm-local"]

    PreSetup --> PreKind{"pre-release version?"}
    PreKind -->|yes| PrePkg["pkg_chart"]
    PrePkg --> PrePush["helm_push to helm-snapshots-local"]
    PreKind -->|no| PreCheck["check_for_version"]

    PreCheck -->|"404, free"| PreOk["Package only.<br/>Report version available, exit 0"]
    PreCheck -->|"exists"| PreFatal["FATAL: exists already, exit 1"]

    RelPush --> Done(["done"])
    PrePush --> Done
    PreOk --> Done
```

### Inside pkg_chart and helm_push

```mermaid
flowchart TD
    Pkg(["pkg_chart"]) --> Deps{"requirements.yaml present<br/>and SKIP_DEP_UPDATE unset,<br/>OR USE_HELM3 set"}
    Deps -->|true| Fetch["fetch_deps:<br/>helm repo add x8, helm dep update"]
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
| `$1` | `CHART_PATH` | Path to the chart directory, e.g. `charts/microservice`. Despite the "var" wording in its error message, it is positional. |

### Environment

| Variable | Required | Used for |
|---|---|---|
| `ARTIFACTORY_APIKEY` | Yes, checked | `X-JFrog-Art-Api` header, and the `helm repo add` password |
| `CI_BRANCH` | Yes, checked | Selects release vs pre-release workflow |
| `ARTIFACTORY_URL` | Yes, **not checked** | Prefixed to every API call. Commented out at line 57 |
| `ARTIFACTORY_ORG` | Only by `fetch_deps`, not checked | Name of the `helm repo add` entry |
| `ARTIFACTORY_USER` | Only by `fetch_deps`, not checked | `helm repo add --username` |
| `SKIP_DEP_UPDATE` | No | Skip `helm dep update`. Ignored when `USE_HELM3` is set |
| `USE_HELM3` | No | Copy `helm3` over `helm` before running, and always fetch dependencies |

### Exit codes

| Code | Meaning |
|---|---|
| 0 | Delivered, skipped as unchanged, skipped as identical, or version confirmed available |
| 1 | Missing input, pre-release on master, or version already exists |
| 145 | Artifactory returned 401. The script writes `exit 401`; shells truncate to `401 & 255` |

## Assumptions worth knowing

- **GNU coreutils.** `sha256sum`, `sha1sum` and `md5sum` are GNU names. macOS ships `shasum` and
  `md5`, so the script is Linux-CI-only unless coreutils is installed.
- **`jq` on PATH.** Used to parse the Artifactory storage API response.
- **A real git history.** Both change checks need at least two commits, and the branch path needs
  `origin/master` to be fetched. A shallow clone of depth 1 breaks `HEAD~1`.
- **One chart per invocation.** Walking a `charts/` tree is the caller's job.
- **Trunk is named `master`.** The branch name is compared literally, in two places.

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
