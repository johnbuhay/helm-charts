# helm-pkg-and-push.sh: how to use it

A practical guide to delivering a Helm chart to Artifactory with
`scripts/helm-pkg-and-push.sh`. Read [the design doc](helm-pkg-and-push-design.md) for why it
works this way, and [the review](helm-pkg-and-push-review.md) before relying on it.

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

The chart path is the first argument, not an environment variable, despite what the error message
says if you forget it. One chart per run.

You need `bash`, `git`, `jq`, `helm` and GNU `sha256sum`, `sha1sum` and `md5sum`. On macOS those
last three are absent by default; install `coreutils` or run it in a Linux container.

`ARTIFACTORY_URL` is required but **not** validated. If you forget it, `curl` is handed a bare
path and the failure is confusing. Set it first.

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

On `master` the script sees a release version that does not exist yet, packages it, and uploads it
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

## When it does not run

The script exits 0 without doing anything if the chart's files did not change. How "changed" is
decided differs by branch:

- **On a branch:** `git diff origin/master -- charts/my-chart/`. Your branch must be able to see
  `origin/master`, so the CI checkout needs it fetched.
- **On master:** `git diff HEAD HEAD~1 -- charts/my-chart/`, comparing the merge commit to the one
  before it.

That second rule has a sharp edge. It only looks one commit back, so it works for squash merges
and fails for a merge commit or a push containing several commits — the chart change is in the
history, but not in the final step, so nothing publishes and nothing complains. If a merge seems
to have published nothing, this is the first thing to check. Re-run the job against a commit that
does touch the chart, or push an empty-ish commit that does.

## Common problems

**"Missing CHART_PATH var, required"** — pass the chart directory as the first argument. The
message says "var" but the script reads `$1`.

**A merge published nothing.** See the one-commit-lookback rule above.

**A pre-release reached master.** The script refuses, by design, and exits 1. Fix forward: set a
real version and merge that. Nothing was uploaded.

**The job fails with exit code 145.** That is an Artifactory `401`. Your API key is missing,
expired or lacks permission. The script writes `exit 401`, and shells truncate exit codes to one
byte, so `401` is reported as `145`. Treat it as "authentication failed", not as an unknown
crash.

**`sha256sum: command not found` on a developer Mac.** Install GNU coreutils or run it in Linux.

**The dependency update ran even though I set `SKIP_DEP_UPDATE`.** It is ignored whenever
`USE_HELM3` is set. Unset `USE_HELM3` if you need the skip to take effect.

**The chart was published under a strange name,** such as `my-chart-Application.tgz`. The version
was misread out of `Chart.yaml`. See the next section; this one bites hard.

## Before you trust it on a new chart

The script reads the version with `grep version Chart.yaml | awk '{print $2}' | head -1`. That
takes the **first line containing the lowercase word "version"**, which is not necessarily the
`version:` key.

Charts scaffolded by `helm create` carry comment lines above the key that contain the word, so the
version is read out of a comment. Checked against the `generic` chart in this repo, the script
resolves its version to `Application`, taken from the line beginning "# Application charts are a
collection of templates...". The chart would be treated as a release called
`generic-Application` and pushed to the immutable repository under that name.

Standard keys are safe, because `apiVersion`, `appVersion` and `kubeVersion` all capitalise the
V and so do not match. The danger is comments.

Until the script is fixed, check any chart before its first delivery:

```bash
grep version charts/my-chart/Chart.yaml | awk '{print $2}' | head -1
```

If that does not print exactly your version, strip the lowercase word "version" from comments above
the key, or reorder so `version:` comes first.

## What this script does not do

- It does not walk a directory of charts. Call it once per chart.
- It does not create git tags. The script's own notes list that as a todo.
- It does not generate or publish an `index.yaml`. Artifactory maintains the index.
- It does not lint, render or install the chart. Pair it with `ct lint` and `ct install`.
- It does not roll back. A release version, once uploaded, is meant to stay.
