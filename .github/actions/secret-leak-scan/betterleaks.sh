#!/usr/bin/env bash
# betterleaks secret-leak scan of the commits a pull request adds.
#
# Run by the secret-leak-scan action, which reusable-secret-leak-check.yml
# and reusable-security-suite.yml both use, so the scan logic lives in one
# place. Runs in the root of a full-history checkout (fetch-depth: 0).
#
# Environment:
#   GH_TOKEN           token to fetch the centralized config
#   BETTERLEAKS_IMAGE  image pinned by multi-arch index digest; empty uses
#                      the pin below
#   BASE_OVERRIDE      ref to diff against; empty uses PR_BASE_SHA
#   PR_BASE_SHA        github.event.pull_request.base.sha (may be empty)
#   HEAD_REF           PR head sha, or github.sha
#   CONFIG_PATH        explicit .betterleaks.toml in the checkout, or empty
#   CONFIG_REPO        owner/repo of the centralized config, empty disables
#   CONFIG_REF         ref of the centralized config
#   VALIDATE_SECRETS   "true" to validate findings against live APIs
#   FAIL_ON_FINDINGS   "true": findings give status fail, else warn
#
# Config resolution, in order: CONFIG_PATH; a .betterleaks.toml or
# .github/.betterleaks.toml in the checkout; the centralized baseline from
# CONFIG_REPO; betterleaks' built-in defaults.
#
# Writes to $GITHUB_OUTPUT: scan_failed, total, status (ok, warn, fail or
# error). The report is $RUNNER_TEMP/betterleaks/findings.json. Exits 0 when
# it could report a status, findings included: the caller decides whether
# to fail.
set -uo pipefail

# The pinned image, used when the caller passes none. The suite and the
# standalone reusable both get it from here, so a bump is one edit.
# betterleaks v1.9.0, pinned by the multi-arch INDEX digest, as
# `docker manifest inspect ghcr.io/betterleaks/betterleaks:v1.9.0` reports
# it. Never the per-platform child an arm64 `docker pull` resolves to: that
# fails on amd64 runners with "exec format error". v1.9.0 adds 46 rules and
# no config-schema change; a clean scan writes `[]` instead of `null`, and
# the scan accepts both. Verified against the org base config: identical
# rule IDs and report fields on a planted-credential fixture.
BETTERLEAKS_IMAGE="${BETTERLEAKS_IMAGE:-ghcr.io/betterleaks/betterleaks@sha256:e3b95b0db6c2735db17165c009b0ad6d9cef34fb4578659232b98f69d7346cac}"

out() { echo "$1" >> "$GITHUB_OUTPUT"; }
fail_scan() {
  echo "::error::$1"
  out "scan_failed=true"
  out "total=0"
  out "status=error"
  exit 0
}

# github.event.pull_request.base.sha is the merge-base GitHub computed when
# the PR was opened or updated: everything not in this PR.
if [ -n "${BASE_OVERRIDE:-}" ]; then
  BASE_REF="${BASE_OVERRIDE}"
elif [ -n "${PR_BASE_SHA:-}" ]; then
  BASE_REF="${PR_BASE_SHA}"
else
  fail_scan "No base ref available. This scan expects a pull_request trigger, or callers must pass base-ref explicitly."
fi
echo "Diffing ${BASE_REF}..${HEAD_REF}"

# A digest is required; Docker validates the image name itself (a registry
# with a port is fine).
if [[ ! "${BETTERLEAKS_IMAGE}" =~ ^[^[:space:]@]+@sha256:[0-9a-f]{64}$ ]]; then
  fail_scan "betterleaks-image is not an image pinned by sha256 digest."
fi

# --platform makes a wrong pin fail here with "no matching manifest" instead
# of later with "exec format error": a digest that names a single-platform
# child manifest only runs on that platform, and the runners are amd64.
if ! docker pull --platform linux/amd64 "${BETTERLEAKS_IMAGE}" ||
  ! docker run --rm --platform linux/amd64 "${BETTERLEAKS_IMAGE}" version; then
  fail_scan "Could not pull or run ${BETTERLEAKS_IMAGE}."
fi

# The centralized file is written into the checkout so the scan's bind mount
# picks it up. It stays untracked, so it never appears in the PR diff the
# scan walks. A dangling symlink planted under that name is removed first, so
# the fetched file is never written through it outside the checkout.
if [ -L .betterleaks.toml ] && [ ! -e .betterleaks.toml ]; then
  rm -f .betterleaks.toml
fi
CONFIG=""
if [ -n "${CONFIG_PATH:-}" ]; then
  if [ ! -f "${CONFIG_PATH}" ]; then
    fail_scan "config-path '${CONFIG_PATH}' was set but no such file exists on the scanned ref."
  fi
  CONFIG="${CONFIG_PATH}"
  echo "::notice::Using caller-provided betterleaks config: ${CONFIG_PATH}"
elif [ -f .betterleaks.toml ]; then
  CONFIG=".betterleaks.toml"
  echo "::notice::Using this repo's own .betterleaks.toml."
elif [ -f .github/.betterleaks.toml ]; then
  CONFIG=".github/.betterleaks.toml"
  echo "::notice::Using this repo's own .github/.betterleaks.toml."
elif [ -n "${CONFIG_REPO:-}" ]; then
  if gh api "repos/${CONFIG_REPO}/contents/.betterleaks.toml?ref=${CONFIG_REF}" \
    -H "Accept: application/vnd.github.raw" >.betterleaks.toml 2>/dev/null && [ -s .betterleaks.toml ]; then
    CONFIG=".betterleaks.toml"
    echo "::notice::No .betterleaks.toml in this repo; using the centralized baseline from ${CONFIG_REPO}@${CONFIG_REF}."
  else
    rm -f .betterleaks.toml
    echo "::warning::Could not fetch the centralized .betterleaks.toml from ${CONFIG_REPO}@${CONFIG_REF}; betterleaks will use built-in defaults."
  fi
else
  echo "::warning::No betterleaks config in this repo and the centralized fallback is disabled; betterleaks will use built-in defaults."
fi

# --log-opts is forwarded to git log, so the scan covers exactly the commits
# the PR adds.
args=(
  git .
  --log-opts "${BASE_REF}..${HEAD_REF}"
  --report-format json
  --report-path /report/findings.json
  --exit-code 0
  --redact
  --no-banner
  --git-workers 4
)
if [ -n "${CONFIG}" ]; then
  args+=(--config "${CONFIG}")
fi
if [ "${VALIDATE_SECRETS:-false}" = "true" ]; then
  args+=(--validation)
fi
# The report goes to a fresh directory outside the checkout, so a
# findings.json committed in the pull request can never stand in for a scan
# that did not run (GHSA-qrh8-34qq-vr2c). Run as the runner user so the
# report is not root-owned.
REPORT_DIR="${RUNNER_TEMP}/betterleaks"
REPORT="${REPORT_DIR}/findings.json"
out "report=${REPORT}"
rm -rf "${REPORT_DIR}" && mkdir -p "${REPORT_DIR}"
# --exit-code 0 makes betterleaks exit 0 with findings too, so a non-zero
# exit means the scan did not complete.
if ! docker run --rm --platform linux/amd64 \
  --user "$(id -u):$(id -g)" \
  -v "${PWD}:/workspace" \
  -v "${REPORT_DIR}:/report" \
  -w /workspace \
  "${BETTERLEAKS_IMAGE}" \
  "${args[@]}" || [ ! -s "${REPORT}" ]; then
  fail_scan "betterleaks scan failed or produced no report"
fi

# A top-level array (empty when clean; up to v1.8.x a clean scan wrote
# `null`, still accepted). Anything else is a schema failure.
if ! jq empty "${REPORT}" >/dev/null 2>&1; then
  fail_scan "betterleaks produced an unreadable/invalid JSON file"
fi
if ! TOTAL=$(jq -er '
  if type == "null" then 0
  elif type == "array" then length
  else error("expected top-level array or null, got \(type)")
  end' "${REPORT}"); then
  fail_scan "betterleaks JSON has unexpected shape"
fi

if [ "${TOTAL}" = "0" ]; then
  STATUS="ok"
elif [ "${FAIL_ON_FINDINGS}" = "true" ]; then
  STATUS="fail"
else
  STATUS="warn"
fi
out "scan_failed=false"
out "total=${TOTAL}"
out "status=${STATUS}"

if [ "${TOTAL}" != "0" ]; then
  # One annotation per finding, shown inline in the PR's "Files changed".
  # Strip CR/LF and `::` from everything interpolated, so a file path, rule
  # ID or commit cannot inject workflow commands.
  jq -r '
    def safe: tostring | gsub("[\r\n]"; " ") | gsub("::"; "[colon-colon]");
    .[] |
    "::error file=" + ((.Attributes.path // "?") | safe) +
    ",line=" + ((.StartLine // 0) | tostring) +
    "::Secret leak detected: rule=" + ((.RuleID // "?") | safe) +
    " (commit " + (((.Attributes["git.sha"] // "?")[0:7]) | safe) + ")"
  ' "${REPORT}"
fi
