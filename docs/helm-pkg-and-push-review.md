# helm-pkg-and-push.sh: review

Review of `scripts/helm-pkg-and-push.sh` (226 lines) carried out 2026-12-21. Nothing was changed.
Behaviours marked **verified** were reproduced locally; the rest are read from the source and say
so. Artifactory was not contacted, so no HTTP path was exercised end to end.

> The script itself is not committed to this repository. These notes describe
> `helm-pkg-and-push.sh`, a CI delivery script kept outside it.
>
> Created using Anthropic Claude. Keep on internal versions until a human has reviewed and
> verified the content. Share only with people authorised to see the source material.

See [the design doc](helm-pkg-and-push-design.md) for what it is meant to do.

**Status: every finding below was fixed on 2026-12-21.** The review is kept as the record of what
was wrong and how each claim was established. The design doc and how-to describe the script as it
now stands.

## Summary

The design is sound and, in places, better than what replaced it. Using the SemVer hyphen to route
between a mutable snapshot repo and an immutable release repo means the version string in
`Chart.yaml` is the whole control plane, visible in a pull request diff. Checking on the branch
whether the intended release version is still free turns "you cannot publish that" into pull
request feedback rather than a failed release. Both ideas are worth keeping.

The implementation is where the problems are. One of them, H1, will mis-publish a chart scaffolded
by `helm create`, and it does so quietly.

| # | Severity | Finding | Fix |
|---|---|---|---|
| H1 | High | Version is read from the first line containing "version", often a comment | Anchored parse, plus a SemVer check that refuses anything else |
| H2 | High | `ARTIFACTORY_URL` is required but never validated | Validated with the other three |
| H3 | High | API key is passed as a command-line argument, and re-sent across redirects | `--password-stdin`, and redirects no longer followed |
| M1 | Medium | The checksum skip never fires on the pre-release path | `check_for_version` now runs on every push path |
| M2 | Medium | `exit 401` is reported as exit code 145 | Exit 3, with the status in the message |
| M3 | Medium | `SKIP_DEP_UPDATE` is ignored whenever `USE_HELM3` is set | Condition untangled; `USE_HELM3` replaced by `HELM_BIN` |
| M4 | Medium | Change detection on trunk can miss a multi-commit push | `CI_BEFORE_SHA` override, `HEAD~1` as fallback |
| M5 | Medium | `grep -q -` is an ambiguous pattern and misclassifies under some greps | `case` statement, no subprocess |
| M6 | Low-Medium | No `set -u`, so every unset variable degrades silently | `set -euo pipefail` |
| L1-L7 | Low | Dead code, misleading messages, stale references, portability | All addressed; see below |

## High

### H1. The chart version is read from a comment

Line 132:

```bash
CHART_VERSION=$(grep version $CHART_PATH/Chart.yaml | awk '{print $2}' | head -1)
```

This takes the second whitespace field of the **first line containing the lowercase word
"version"**. That is not necessarily the `version:` key.

The standard keys happen to be safe: `apiVersion`, `appVersion` and `kubeVersion` all capitalise
the V, so a case-sensitive `grep version` does not match them. Comments are the problem, and
`helm create` writes comments that contain the word.

**Verified** against the `generic` chart that exists in this repository
(`origin/generic:generic/Chart.yaml`, a stock `helm create` scaffold):

```
discovered CHART_VERSION: 'Application'   (correct: 0.1.0)
first matching lines:
   7: # Application charts are a collection of templates that can be packaged into versioned archives
  15: # This is the chart version. This version number should be incremented each time you make changes
  16: # to the chart and its templates, including the app version.
```

The failure then compounds, because the bad value feeds the routing decision:

1. `CHART_NAME` becomes `generic-Application`.
2. `Application` contains no hyphen, so it classifies as a **release**.
3. The existence check asks Artifactory about `generic-Application.tgz`, gets 404, and proceeds.
4. `helm package` produces `generic-0.1.0.tgz`, but `push_chart` uploads `$CHART_NAME.tgz`, so the
   upload references a file that does not exist.

The last step means this fails rather than silently publishing garbage, but it fails late, with a
message about a missing file rather than about the version. A chart whose comment happens to yield
a plausible token would get further.

Fix: anchor the key and parse it properly.

```bash
CHART_VERSION=$(awk '/^version:[[:space:]]/ { print $2; exit }' "$CHART_PATH/Chart.yaml")
CHART_RAW_NAME=$(awk '/^name:[[:space:]]/ { print $2; exit }' "$CHART_PATH/Chart.yaml")
```

Better still, use `helm show chart "$CHART_PATH" | yq .version`, since helm is already a
dependency and will not be fooled by formatting.

Note that line 133 already anchors the name with `grep ^name`. The version line is the one that
was missed.

### H2. `ARTIFACTORY_URL` is required but never checked

Three variables are validated at lines 33-46 with a deliberate "tell the user everything that is
missing in one pass" design. `ARTIFACTORY_URL` is not one of them, yet every API call depends on
it (line 66):

```bash
curl -sSL -H "X-JFrog-Art-Api:$ARTIFACTORY_APIKEY" ${ARTIFACTORY_URL}$@
```

It is also commented out at line 57, so nothing in the file hints at its expected shape. Unset, the
URL collapses to a bare path such as `/api/storage/helm/foo.tgz` and curl fails with a message
about a malformed URL, which does not point at the real cause. `ARTIFACTORY_ORG` and
`ARTIFACTORY_USER` have the same gap, but only matter inside `fetch_deps`.

Fix: add it to the same validation block.

### H3. The API key is exposed as a process argument

Line 93:

```bash
helm repo add ${ARTIFACTORY_ORG} ${ARTIFACTORY_URL}/helm --username ${ARTIFACTORY_USER} --password ${ARTIFACTORY_APIKEY}
```

Command-line arguments are readable by any process on the host via `/proc` or `ps`. On a shared or
multi-tenant runner this discloses the key. It also lands in the log verbatim if anything enables
`set -x`.

Separately, `carl` uses `-sSL`, which follows redirects. curl strips an `Authorization` header on a
cross-host redirect, but `X-JFrog-Art-Api` is a custom header and is **not** stripped, so a
redirect to another host would carry the key with it. Worth confirming against the curl version in
your image, but the safe form is to drop `-L`, or use `--location-trusted` never and pin the host.

Fix: feed the password on stdin (`helm repo add --password-stdin`) and reconsider `-L`.

## Medium

### M1. The checksum skip never fires where it matters

`helm_push` compares against `$PAYLOAD` (line 111), which is only ever assigned inside
`check_for_version` (line 71). Trace the pre-release path:

```
pre_release_workflow -> (REPLACEABLE) -> pkg_chart -> push_chart -> helm_push
```

`check_for_version` is **not** called on that path, so `PAYLOAD` is unset.

**Verified**: `echo "" | jq -r .checksums.sha256` exits 0 and prints an empty string. So this does
not crash under `set -eo pipefail`; `_sha256_remote` is simply empty, the comparison never matches,
and the upload always happens.

The effect is mild — a redundant upload to a repository that permits overwrites — but it means
strategy 4 of the design is inert on the only path that re-pushes the same version repeatedly.
Either call `check_for_version` first on that path, or drop the check and document that snapshots
always upload.

### M2. `exit 401` surfaces as 145

Line 79 exits with the HTTP status. Exit codes are one byte, so `401 & 255 = 145`.

**Verified**: `bash -c 'exit 401'` yields `145`.

Anyone reading CI output sees an exit code that appears in no documentation. Use a small code and
print the status.

### M3. `SKIP_DEP_UPDATE` is silently ignored under `USE_HELM3`

Line 151:

```bash
if [[ -f $CHART_PATH/requirements.yaml ]] && [[ -z $SKIP_DEP_UPDATE ]] || [[ ! -z "$USE_HELM3" ]]; then
```

`&&` and `||` have equal precedence and associate left to right, so this is
`(A && B) || C`. When `USE_HELM3` is set, C alone decides and `SKIP_DEP_UPDATE` has no effect.

**Verified**: with `SKIP_DEP_UPDATE=1 USE_HELM3=1` and no `requirements.yaml`, the branch taken is
`fetch_deps`.

Add parentheses to express whichever behaviour was intended.

### M4. On master, only the last commit is examined

Line 213 compares `HEAD` with `HEAD~1`. The author flagged this in a comment. The risk is narrower
than it first looks, and an earlier draft of this review overstated it.

**Verified** in a scratch repository:

- **Squash merge: safe.** One commit, and `HEAD~1` is the commit before it.
- **Merge commit: safe.** `HEAD~1` is the *first parent*, which is the previous trunk tip, so the
  diff covers everything the merge brought in. A chart changed on the branch is detected.
- **Multi-commit push: misses it.** With three commits pushed at once and the chart changed in the
  first, `git diff --name-only HEAD HEAD~1 -- <chart>/` returns nothing.

In that last case the script prints `Skipping; No change ... detected.` and exits **0**, so a
missed release looks exactly like a successful no-op. That is the worst shape for the failure, even
though the path to it is narrow.

The branch path never had the problem, because it compares against `origin/master` rather than a
single commit.

### M5. `grep -q -` is an ambiguous pattern

Line 139:

```bash
REPLACEABLE=$(echo $CHART_VERSION | grep -q - || echo "false")
```

The lone `-` is intended as the pattern "a hyphen". GNU and BSD grep accept it.

**Verified** with BSD grep 2.6.0: `1.2.3` classifies as a release, `1.2.3-rc.1` and
`0.1.0-alpha.1` as pre-releases. Correct.

**Also verified**: with `ugrep` providing `grep` (as on the machine this review was written on),
the same command fails with `ugrep: no search PATTERN specified`. The `||` then fires and
`REPLACEABLE` becomes `false` for **every** version, so a pre-release would be classified as a
release and pushed to the immutable repository.

The script never runs on a developer laptop today, so this is latent rather than live. It is still
a one-character fix: `grep -q -e -`, or avoid the subprocess entirely with
`case "$CHART_VERSION" in *-*) ... esac`.

### M6. No `set -u`

Line 2 sets `-e` and `-o pipefail` but not `-u`. Every finding above that involves an unset
variable — H2, M1 — would have been caught at the first use. Adding it now would need the
optional variables given defaults first.

## Low

- **L1.** The three validation messages say "Missing CHART_PATH var", but `CHART_PATH` is
  positional (`$1`, line 31). Say "argument".
- **L2.** Lines 53-55 test `$_EXIT == "yes"`, which is never assigned. Dead code.
- **L3.** `USE_HELM3` copies `helm3` over `/usr/local/bin/helm` (line 5). This needs root and
  mutates the runner image for everything downstream. A `PATH` prepend or an alias would be
  reversible.
- **L4.** `fetch_deps` adds eight repositories unconditionally, one over plain HTTP (line 92).
  Under `set -e`, a single `helm repo add` failure aborts the whole run, so one unreachable
  third-party host stops every chart from publishing. Make the list data, not code, and tolerate
  failures for repos the chart does not use.
- **L5.** The dependency guard tests for `requirements.yaml`, which is Helm 2. A Helm 3 umbrella
  chart declaring `dependencies:` in `Chart.yaml` skips `helm dep update` unless `USE_HELM3` is
  set. Test `helm show chart` for dependencies instead.
- **L6.** The embedded README refers to `$DIR` twice (lines 20, 28); the variable is called
  `CHART_PATH`. The same block lists git tagging as a todo, which is still outstanding.
- **L7.** Portability: `sha256sum`, `sha1sum` and `md5sum` are GNU names and absent on macOS.
  `[ $_sha256_local == ... ]` (line 112) uses `==` inside `[`, which is a bashism, with the left
  operand unquoted — if the local file were missing, the test becomes a syntax error rather than a
  clean failure.

## What was fixed first

1. **H1**, before this ran against any chart made with `helm create`. It was the one defect that
   produced a wrong artifact name from a correct chart. The fix anchors the parse *and* refuses a
   version that is not SemVer, so a future parsing mistake fails loudly instead of publishing.
2. **H3**, because a leaked key is not recoverable by re-running anything.
3. **M4**, because it failed silently and successfully.
4. **H2** and **M6** together, as one change: validate what is required, then turn on `set -u`.

M1, M2, M3 and M5 were each a line or two and rode along.

### Verified after the fix

Run against a stub Artifactory and a stub helm, with the chart being the same `helm create`
scaffold that triggered H1:

| Case | Result |
|---|---|
| Version read from the scaffold | `0.1.0`, was `Application` |
| Pre-release on a branch | Delivered to `helm-snapshots-local` |
| Release on trunk, version free | Delivered to `helm-local` |
| Release on trunk, version taken | `FATAL: ... exists already`, exit 2 |
| Pre-release on trunk | `FATAL: ... is a pre-release`, exit 2 |
| Release on a branch, version free | `is available`, nothing pushed, exit 0 |
| Release on a branch, version taken | `FATAL: ... exists already`, exit 2 |
| Credentials rejected | `FATAL: Artifactory rejected the credentials (HTTP 401)`, exit 3 |
| Non-SemVer version | `FATAL: ... is not SemVer`, exit 1 |
| Unchanged chart | `Skipping; No change`, exit 0 |
| Identical archive already published | `Skipping push, same Chart exists` |
| `SKIP_DEP_UPDATE` with dependencies declared | Dependency update skipped |

Not covered: no request ever reached a real Artifactory, so the upload path, the checksum headers
and the storage API response shape are still only exercised against a stub.

## Worth keeping if this is ever rewritten

- The version string as the only control plane.
- Two repositories, one mutable and one not, with existence checked against a virtual repo that
  spans both.
- The pre-merge "is this version still free" check. `chart-releaser` has no equivalent; the
  closest the GitHub Actions setup gets is `ct lint --check-version-increment`.
- Uploading with all three checksum headers so the registry validates the transfer.
