#!/usr/bin/env bash
#
# Package one Helm chart and deliver it to JFrog Artifactory.
#
# The chart's own Chart.yaml version decides everything. A SemVer pre-release
# (a version containing a hyphen, such as 1.4.0-rc.1) is mutable and goes to
# the snapshot repository. A plain version is a release, goes to the immutable
# repository, and may never be overwritten.
#
# Branch selects the workflow:
#   trunk      release workflow. Publishes a release version, refuses a
#              pre-release, refuses a version that already exists.
#   any other  pre-release workflow. Publishes pre-releases freely; for a
#              release version it only checks that the version is still free
#              and packages the chart, so a pull request fails early rather
#              than the release failing later.
#
# Either way the chart is skipped entirely when its files did not change.
#
# Docs: docs/helm-pkg-and-push-design.md, docs/helm-pkg-and-push-howto.md
#
# Exit codes:
#   0  delivered, skipped as unchanged, skipped as identical, or version free
#   1  bad input or usage
#   2  version already exists, or a pre-release reached trunk
#   3  Artifactory rejected the credentials
#
# todo: release automation, create git tags with metadata for release watchers
# todo: tag naming schema <chart>-<version> must match Chart.yaml version

set -euo pipefail

readonly IMMUTABLE_REPO='helm-local'
readonly MUTABLE_REPO='helm-snapshots-local'
readonly VIRTUAL_REPO='helm'

# Repositories needed to resolve chart dependencies. One unreachable host must
# not stop every chart from publishing, so failures here warn rather than
# abort. Add entries as "<name> <url>".
readonly DEPENDENCY_REPOS=(
  "elastic https://helm.elastic.co"
  "prometheus-community https://prometheus-community.github.io/helm-charts"
  "kube-state-metrics https://kubernetes.github.io/kube-state-metrics"
  "grafana https://grafana.github.io/helm-charts"
  "jetstack https://charts.jetstack.io"
  "hashicorp https://helm.releases.hashicorp.com"
  "banzaicloud-stable https://kubernetes-charts.banzaicloud.com/branch/master"
)

log()  { printf '%s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
die()  { printf 'FATAL: %s\n' "$1" >&2; exit "${2:-1}"; }

usage() {
  cat <<'USAGE'
Usage: helm-pkg-and-push.sh <chart-path>

  <chart-path>   directory of one chart, e.g. charts/microservice

Required environment:
  ARTIFACTORY_URL      base URL, e.g. https://example.jfrog.io/artifactory
  ARTIFACTORY_APIKEY   API key, sent as the X-JFrog-Art-Api header
  CI_BRANCH            branch being built

Optional environment:
  CI_TRUNK_BRANCH      trunk branch name (default: master)
  CI_BEFORE_SHA        on trunk, the commit built previously. Strongly
                       recommended: without it this compares against HEAD~1
                       and a push of several commits can hide a chart change.
                       GitHub: github.event.before. GitLab: CI_COMMIT_BEFORE_SHA.
  ARTIFACTORY_ORG      helm repo name for the Artifactory dependency repo
  ARTIFACTORY_USER     username for that repo
  SKIP_DEP_UPDATE      set to any value to skip `helm dep update`
  HELM_BIN             helm executable to use (default: helm)

Exit codes: 0 ok, 1 bad input, 2 version conflict, 3 auth rejected.
USAGE
}

if [[ ${1:-} == "-h" || ${1:-} == "--help" ]]; then
  usage
  exit 0
fi

CHART_PATH=${1:-}

# Report everything that is missing in one pass, so a misconfigured pipeline
# is fixed in one iteration rather than three.
_missing=0
if [[ -z $CHART_PATH ]]; then
  log "Missing <chart-path> argument, required"
  _missing=1
fi
for _var in ARTIFACTORY_URL ARTIFACTORY_APIKEY CI_BRANCH; do
  if [[ -z ${!_var:-} ]]; then
    log "Missing $_var, required"
    _missing=1
  fi
done
if (( _missing )); then
  log ""
  usage
  exit 1
fi

[[ -d $CHART_PATH ]]             || die "No such chart directory: $CHART_PATH"
[[ -f $CHART_PATH/Chart.yaml ]]  || die "No Chart.yaml in $CHART_PATH"

CHART_PATH=${CHART_PATH%/}
readonly CHART_PATH
readonly TRUNK_BRANCH=${CI_TRUNK_BRANCH:-master}
HELM=${HELM_BIN:-helm}

for _cmd in "$HELM" git jq curl awk; do
  command -v "$_cmd" >/dev/null 2>&1 || die "Required command not found: $_cmd"
done

# GNU coreutils names are absent on macOS, so resolve each digest once.
sum_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'
  else shasum -a 256 "$1" | awk '{print $1}'; fi
}
sum_sha1() {
  if command -v sha1sum >/dev/null 2>&1; then sha1sum "$1" | awk '{print $1}'
  else shasum -a 1 "$1" | awk '{print $1}'; fi
}
sum_md5() {
  if command -v md5sum >/dev/null 2>&1; then md5sum "$1" | awk '{print $1}'
  else md5 -q "$1"; fi
}

# Read one top-level scalar from Chart.yaml.
#
# Anchored to the start of the line on purpose. The previous implementation
# used `grep version`, which takes the first line merely containing the word,
# and charts scaffolded by `helm create` carry comments above the key that
# contain it. That read the version out of a comment.
chart_field() {
  local key=$1 value
  value=$(sed -n -E "s/^${key}:[[:space:]]*//p" "$CHART_PATH/Chart.yaml" | head -1)
  value=${value%%#*}                                  # drop trailing comment
  value=${value%"${value##*[![:space:]]}"}            # right trim
  value=${value#[\"\']}                               # drop opening quote
  value=${value%[\"\']}                               # drop closing quote
  printf '%s' "$value"
}

# c-Artifactory-rl
# https://jfrog.com/help/r/jfrog-rest-apis/artifactory-rest-apis
#
# Redirects are deliberately not followed: curl re-sends custom headers such
# as X-JFrog-Art-Api across hosts, so a redirect would disclose the API key.
carl() {
  local path=$1
  shift
  curl -sS -H "X-JFrog-Art-Api: $ARTIFACTORY_APIKEY" "$@" "${ARTIFACTORY_URL}${path}"
}

# Sets PAYLOAD and STATUS. Must be called before helm_push on any path that
# wants the "already delivered, identical content" short circuit.
check_for_version() {
  printf '%s' 'Determine if helm chart already exists in pkg repository'
  PAYLOAD=$(carl "/api/storage/$VIRTUAL_REPO/$CHART_NAME.tgz" || true)
  STATUS=$(printf '%s' "$PAYLOAD" | jq -r 'if .errors then .errors[].status else 200 end' 2>/dev/null || printf 'unknown')

  case $STATUS in
    200) log ', yes' ;;
    404) log ', no' ;;
    401|403) log ''; die "Artifactory rejected the credentials (HTTP $STATUS)" 3 ;;
    *)   log ''; warn "Artifactory returned $STATUS, which is unknown to me, continuing" ;;
  esac
}

fetch_deps() {
  local entry name url
  for entry in "${DEPENDENCY_REPOS[@]}"; do
    name=${entry%% *}
    url=${entry#* }
    "$HELM" repo add "$name" "$url" >/dev/null 2>&1 ||
      warn "could not add helm repo $name ($url); dependencies from it will not resolve"
  done

  if [[ -n ${ARTIFACTORY_ORG:-} && -n ${ARTIFACTORY_USER:-} ]]; then
    # The key goes in on stdin. As an argument it would be readable by any
    # process on the host and echoed by `set -x`.
    printf '%s' "$ARTIFACTORY_APIKEY" |
      "$HELM" repo add "$ARTIFACTORY_ORG" "${ARTIFACTORY_URL}/${VIRTUAL_REPO}" \
        --username "$ARTIFACTORY_USER" --password-stdin >/dev/null 2>&1 ||
      warn "could not add the Artifactory helm repo; internal dependencies will not resolve"
  else
    warn "ARTIFACTORY_ORG or ARTIFACTORY_USER unset; skipping the Artifactory helm repo"
  fi

  log 'Getting dependency charts'
  "$HELM" dep update "$CHART_PATH"
}

chart_has_dependencies() {
  # Helm 2 kept these in requirements.yaml, Helm 3 in Chart.yaml.
  [[ -f $CHART_PATH/requirements.yaml ]] && return 0
  grep -qE '^dependencies:[[:space:]]*$' "$CHART_PATH/Chart.yaml"
}

pkg_chart() {
  log 'Packaging chart'
  if chart_has_dependencies && [[ -z ${SKIP_DEP_UPDATE:-} ]]; then
    fetch_deps
  else
    log "Skipping dep update for $CHART_RAW_NAME package"
  fi
  "$HELM" package "$CHART_PATH"
}

helm_push() {
  local archive=$1 repo=$2 local_sha256 remote_sha256

  [[ -f $archive ]] || die "Expected $archive after packaging, but it is missing"

  local_sha256=$(sum_sha256 "$archive")
  remote_sha256=$(printf '%s' "${PAYLOAD:-}" | jq -r '.checksums.sha256 // empty' 2>/dev/null || printf '')

  if [[ -n $remote_sha256 && $local_sha256 == "$remote_sha256" ]]; then
    log 'Skipping push, same Chart exists'
    printf '%s' "${PAYLOAD:-}" | jq -r '.uri // empty'
    return 0
  fi

  log 'Delivering chart'
  carl "/$repo/$archive" \
    -H "X-Checksum-Sha256:$local_sha256" \
    -H "X-Checksum-Sha1:$(sum_sha1 "$archive")" \
    -H "X-Checksum-MD5:$(sum_md5 "$archive")" \
    -T "$archive"
}

push_chart() {
  helm_push "$CHART_NAME.tgz" "$REPO_TYPE"
}

# Work out what we are delivering, and where it is allowed to go.
setup() {
  log 'Discovering chart Name and Version'
  CHART_VERSION=$(chart_field version)
  CHART_RAW_NAME=$(chart_field name)

  [[ -n $CHART_VERSION ]] || die "No 'version:' key found in $CHART_PATH/Chart.yaml"
  [[ -n $CHART_RAW_NAME ]] || die "No 'name:' key found in $CHART_PATH/Chart.yaml"

  # Reject anything that is not SemVer, rather than discovering later that a
  # comment or a stray token was picked up and published under that name.
  if [[ ! $CHART_VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$ ]]; then
    die "Chart version '$CHART_VERSION' in $CHART_PATH/Chart.yaml is not SemVer"
  fi

  CHART_NAME=$CHART_RAW_NAME-$CHART_VERSION

  # A hyphen introduces a SemVer pre-release, which is the mutable case.
  printf '%s' 'Determine if version is replaceable'
  case $CHART_VERSION in
    *-*) IS_PRERELEASE=1; REPO_TYPE=$MUTABLE_REPO;   log ', yes' ;;
    *)   IS_PRERELEASE=0; REPO_TYPE=$IMMUTABLE_REPO; log ', no'  ;;
  esac
}

pre_release_workflow() {
  setup
  if (( IS_PRERELEASE )); then
    # Off trunk with a pre-release version: package and push, overwriting the
    # previous snapshot of the same version.
    check_for_version
    pkg_chart
    push_chart
  else
    # Off trunk with a release version: push nothing, but prove the version is
    # still free and that the chart packages, so merging will succeed.
    check_for_version
    if [[ $STATUS == "404" ]]; then
      pkg_chart
      log 'Skipping push, did not meet conditions'
      log "INFO: $CHART_VERSION for $CHART_NAME is available"
      exit 0
    fi
    die "$CHART_VERSION for $CHART_NAME exists already" 2
  fi
}

release_workflow() {
  setup
  if (( IS_PRERELEASE )); then
    die "$CHART_NAME is a pre-release version and is not supported on $CI_BRANCH" 2
  fi
  check_for_version
  if [[ $STATUS == "404" ]]; then
    pkg_chart
    push_chart
  else
    die "$CHART_NAME exists already" 2
  fi
}

# Skip the chart entirely when its files did not change.
chart_changed() {
  local base
  if [[ $CI_BRANCH == "$TRUNK_BRANCH" ]]; then
    # CI_BEFORE_SHA is what the pipeline actually built last. Falling back to
    # HEAD~1 is correct for a squash merge and for a merge commit, whose first
    # parent is the previous trunk tip, but it misses a chart change made in
    # an earlier commit of a multi-commit push.
    base=${CI_BEFORE_SHA:-HEAD~1}
    if ! git rev-parse --verify --quiet "$base^{commit}" >/dev/null; then
      warn "cannot resolve $base; treating the chart as changed"
      return 0
    fi
    [[ -n $(git diff --name-only "$base" HEAD -- "$CHART_PATH/") ]]
  else
    if ! git rev-parse --verify --quiet "origin/$TRUNK_BRANCH^{commit}" >/dev/null; then
      warn "origin/$TRUNK_BRANCH is not available; treating the chart as changed"
      return 0
    fi
    [[ -n $(git diff --name-only "origin/$TRUNK_BRANCH" -- "$CHART_PATH/") ]]
  fi
}

main() {
  if ! chart_changed; then
    log "Skipping; No change to chart ${CHART_PATH} detected."
    exit 0
  fi

  if [[ $CI_BRANCH == "$TRUNK_BRANCH" ]]; then
    release_workflow
  else
    pre_release_workflow
  fi
}

main "$@"
