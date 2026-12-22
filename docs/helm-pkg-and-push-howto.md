# helm-pkg-and-push.sh: how to use it

A practical guide to delivering a Helm chart to Artifactory with
`scripts/helm-pkg-and-push.sh`. Read [the design doc](helm-pkg-and-push-design.md) for why it
works this way, and [the review](helm-pkg-and-push-review.md) for the defects that were found and
fixed on 2026-12-21. This guide describes the script **after** those fixes.

> The script itself is not committed to this repository. These notes describe
> `helm-pkg-and-push.sh`, a CI delivery script kept outside it.
>
> Created using Anthropic Claude. Keep on internal versions until a human has reviewed and
> verified the content. Share only with people authorised to see the source material.

## The one thing to understand

**The chart's version string decides what happens.** There is no "publish" button and no flag.

- A version with a hyphen (`1.4.0-rc.1`) is a pre-release. It goes to the snapshot repository and
  you can overwrite it as often as you like.
- A version without one (`1.4.0`) is a release. It goes to the release repository, once, and can
  never be replaced.

Everything below follows from that.

## Running it

```bash
export ARTIFACTORY_URL=https://<your-artifactory-host>/artifactory
export ARTIFACTORY_APIKEY=<key>
export CI_BRANCH=$(git rev-parse --abbrev-ref HEAD)
```

```bash
./scripts/helm-pkg-and-push.sh charts/my-chart
```

The chart path is the first argument. One chart per run. `--help` prints the full usage.

You need `bash`, `git`, `jq` and `helm`. Checksums use GNU `sha256sum`/`sha1sum`/`md5sum` where
they exist and fall back to the macOS `shasum` and `md5`, so a developer Mac works too.

All four variables above are checked before anything happens, and a run that is missing more than
one tells you about all of them at once:

```
Missing ARTIFACTORY_URL, required
Missing CI_BRANCH, required

Usage: helm-pkg-and-push.sh <chart-path>
```

Two optional variables are worth knowing:

- `CI_TRUNK_BRANCH` if your trunk is not called `master`.
- `CI_BEFORE_SHA`, set to the pre-push commit your CI exposes (`GITHUB_EVENT_BEFORE`,
  `CI_COMMIT_BEFORE_SHA`, `GIT_PREVIOUS_SUCCESSFUL_COMMIT`). See "When it does not run".

## The development loop

### 1. Start a branch and pick a pre-release version

```yaml
# charts/my-chart/Chart.yaml
version: 1.4.0-rc.1
```

Push. Every pipeline run packages the chart and overwrites `1.4.0-rc.1` in
`helm-snapshots-local`. Iterate as much as you want without bumping the suffix, or bump it to
`-rc.2` when you want to keep the earlier one around.

Install a snapshot the same way you install anything else, pointing at the snapshot repo.

### 2. Switch to the real version in the last commit of the PR

```yaml
version: 1.4.0
```

Now the pipeline stops pushing. On a branch with a release version it only *checks*:

```
Determine if helm chart already exists in pkg repository, no
INFO: 1.4.0 for my-chart-1.4.0 is available
```

That is the green light. The version is free and the package builds, so the merge will publish
cleanly.

If instead you see:

```
FATAL: 1.4.0 for my-chart-1.4.0 exists already
```

the version is taken. Pick a higher one. This is the check doing its job: you found out on the
pull request rather than on a failed release.

### 3. Merge

On trunk the script sees a release version that does not exist yet, packages it, and uploads it
to `helm-local`. Done.

## What to expect in the log

| Message | What it means |
|---|---|
| `Skipping; No change to chart <path> detected.` | The chart's files did not change. Not a failure. |
| `Determine if version is replaceable, yes` | Pre-release. Heading for the snapshot repo. |
| `Determine if version is replaceable, no` | Release. Heading for the release repo. |
| `INFO: <v> for <name> is available` | Branch check passed. Safe to merge. |
| `Skipping push, same Chart exists` | Byte-identical archive is already there. Nothing to do. |
| `Delivering chart` | The upload is happening. |
| `FATAL: ... exists already` | Version is taken. Bump it. |
| `FATAL: ... is a pre-release version and is not supported on master` | A `-suffix` version reached trunk. See below. |
| `FATAL: Chart version '<v>' ... is not SemVer` | The version in `Chart.yaml` is not a version. Nothing was published. |
| `FATAL: Artifactory rejected the credentials (HTTP 401)` | The API key is missing, expired or unprivileged. |
| `WARN: ARTIFACTORY_ORG or ARTIFACTORY_USER unset ...` | Dependency hydration skips the Artifactory repo. Fine unless a subchart lives there. |

## When it does not run

The script exits 0 without doing anything if the chart's files did not change. How "changed" is
decided differs by branch:

- **On a branch:** `git diff origin/<trunk> -- charts/my-chart/`. Your branch must be able to see
  `origin/<trunk>`, so the CI checkout needs it fetched.
- **On trunk:** `git diff "$CI_BEFORE_SHA" HEAD -- charts/my-chart/`, or `HEAD~1` when
  `CI_BEFORE_SHA` is unset.

The `HEAD~1` fallback has one sharp edge, verified in a scratch repository:

| Landing style | Detected? |
|---|---|
| Squash merge | Yes. One commit, `HEAD~1` is the commit before it. |
| Merge commit | Yes. `HEAD~1` is the first parent, the previous trunk tip, so the whole merge is in the diff. |
| Push of several commits, chart changed in an earlier one | **No.** Nothing publishes and nothing complains. |

Set `CI_BEFORE_SHA` and that last row goes away. Without it, if a push seems to have published
nothing, this is the first thing to check.

## Common problems

Exit codes are distinct, so start there:

| Code | Meaning | What to do |
|---|---|---|
| 1 | Bad input | A required variable is unset, the chart path is wrong, or the version is not SemVer. The message names which. |
| 2 | Version conflict | The version is published already, or a pre-release reached trunk. Bump it. |
| 3 | Credentials rejected | The API key is missing, expired or lacks permission on the repo. |

**A push published nothing.** See the `CI_BEFORE_SHA` rule above.

**A pre-release reached trunk.** The script refuses, by design, and exits 2. Fix forward: set a
real version and merge that. Nothing was uploaded.

**`helm repo add` warned about an upstream.** Expected. The upstream list is tolerant: one
unreachable repository warns and the run continues, because most charts need none of them. It only
matters if the subchart you actually depend on lives there, and then `helm dep update` fails
loudly.

**I set `SKIP_DEP_UPDATE` and dependencies were still fetched.** That was a bug and is fixed. The
variable is now honoured whether dependencies come from `requirements.yaml` or from a
`dependencies:` key in `Chart.yaml`.

**I used to set `USE_HELM3`.** It no longer exists. Set `HELM_BIN=helm3`, or put the helm you want
on PATH. The old variable also forced dependency hydration, which is why `SKIP_DEP_UPDATE` used to
be ignored.

## A note on versions read from Chart.yaml

The original script read the version with `grep version Chart.yaml | awk '{print $2}' | head -1`,
which takes the first line containing the lowercase word "version" — often a comment. Against the
`generic` chart in this repo it resolved to `Application`, from the line beginning "# Application
charts are a collection of templates...", and would have published `generic-Application.tgz` into
the immutable repository.

That parse is now anchored to the `version:` key, and the result is validated as SemVer, so a
future parsing mistake fails with exit 1 instead of publishing. Against the same chart it now
reads `0.1.0`.

You do not need to pre-check a chart any more. If you want to anyway:

```bash
./scripts/helm-pkg-and-push.sh --help
```

## What this script does not do

- It does not walk a directory of charts. Call it once per chart.
- It does not create git tags. The script's own notes list that as a todo.
- It does not sign or provenance-stamp the archive (`helm package --sign`).
- It does not generate or publish an `index.yaml`. Artifactory maintains the index.
- It does not lint, render or install the chart. Pair it with `ct lint` and `ct install`.
- It does not roll back. A release version, once uploaded, is meant to stay.
