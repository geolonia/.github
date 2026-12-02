#!/usr/bin/env bash
# Bumblebee supply-chain scan: download, scan, count, status, annotations.
#
# Run by the supply-chain-scan action, which reusable-bumblebee-scan.yml
# and reusable-security-suite.yml both use, so the scan logic lives in one
# place. Runs in the root of the checkout.
#
# Environment:
#   GH_TOKEN           token for `gh release download`
#   BUMBLEBEE_VERSION  release tag, also the source of threat_intel/; empty
#                      uses the pin below
#   PROFILE            baseline, project or deep
#   ECOSYSTEMS         comma-separated ecosystems, empty for all
#   FAIL_ON_FINDINGS   "true": findings give status fail, else warn
#
# Writes to $GITHUB_OUTPUT: version (the release used), scan_failed (true
# when the scan did not complete), total, status (ok, warn, fail or error). The findings file is
# $RUNNER_TEMP/bumblebee/findings.ndjson. Exits 0 when it could report a
# status, findings included: the caller decides whether to fail.
set -uo pipefail

# The pinned release, used when the caller passes none. The suite and the
# standalone reusable both get it from here, so a bump is one edit.
BUMBLEBEE_VERSION="${BUMBLEBEE_VERSION:-v0.1.2}"

# The token is only for the release download: the scanner itself does not
# inherit it.
TOKEN="${GH_TOKEN:-}"
unset GH_TOKEN

out() { echo "$1" >> "$GITHUB_OUTPUT"; }
fail_scan() {
  echo "::error::$1"
  out "scan_failed=true"
  out "total=0"
  out "status=error"
  exit 0
}

# Validated before anything is written to $GITHUB_OUTPUT, so a multiline
# value cannot add output records. The raw value is not echoed.
if [[ ! "${BUMBLEBEE_VERSION}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  fail_scan "bumblebee-version is not a release tag like v1.2.3."
fi
out "version=${BUMBLEBEE_VERSION}"

# Outside the checkout and fresh: files a pull request adds under
# .bumblebee/ can neither join the threat catalog nor stand in for the
# report (GHSA-qrh8-34qq-vr2c).
DIR="${RUNNER_TEMP}/bumblebee"
if ! rm -rf "${DIR}" || [ -e "${DIR}" ] || ! mkdir -p "${DIR}"; then
  fail_scan "Could not reset ${DIR}."
fi
FINDINGS="${DIR}/findings.ndjson"
out "report=${FINDINGS}"

ASSET="bumblebee_${BUMBLEBEE_VERSION#v}_linux_amd64.tar.gz"
if ! (
  cd "${DIR}" &&
    GH_TOKEN="${TOKEN}" gh release download "${BUMBLEBEE_VERSION}" -R perplexityai/bumblebee -p "${ASSET}" -p "checksums.txt" &&
    shasum -a 256 -c <(grep -F "${ASSET}" checksums.txt) &&
    tar -xzf "${ASSET}" &&
    ./bumblebee version
); then
  fail_scan "Could not download and verify bumblebee ${BUMBLEBEE_VERSION}."
fi

args=(
  scan
  --profile "${PROFILE}"
  --root "${GITHUB_WORKSPACE}"
  --exposure-catalog "${DIR}/threat_intel"
  --findings-only
  --output file
  --output-file "${FINDINGS}"
  --max-duration 10m
)
if [ -n "${ECOSYSTEMS:-}" ]; then
  args+=(--ecosystem "${ECOSYSTEMS}")
fi

# bumblebee exits 0 with findings too, so a non-zero exit means the scan did
# not complete: an error, whatever file exists.
if ! "${DIR}/bumblebee" "${args[@]}" || [ ! -f "${FINDINGS}" ]; then
  fail_scan "bumblebee scan failed or produced no output file"
fi
# A complete scan ends with one scan_summary record. bumblebee stops at
# --max-duration and still exits 0 (timed_out: true), so a pull request that
# makes the walk slow could otherwise skip files and pass.
if ! jq -se '[.[] | select(.record_type == "scan_summary")]
             | length == 1 and .[0].status == "complete" and .[0].timed_out == false' \
  "${FINDINGS}" >/dev/null 2>&1; then
  fail_scan "bumblebee did not complete the scan (no scan_summary with status complete, or it timed out)"
fi

TOTAL=$(grep -c '"record_type":"finding"' "${FINDINGS}" || true)
TOTAL="${TOTAL:-0}"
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
  # Sanitize interpolated fields (newlines, `::`) to prevent workflow-command
  # injection from a maliciously named package.
  grep '"record_type":"finding"' "${FINDINGS}" | jq -r '
    def safe: tostring | gsub("[\r\n]"; " ") | gsub("::"; "[colon-colon]");
    "::error file=" + ((.source_file // "(unknown)") | safe) +
    "::Bumblebee finding: " + ((.ecosystem // "?") | safe) +
    " package " + ((.package_name // "?") | safe) +
    "@" + ((.version // "?") | safe) +
    " matches catalog " + ((.catalog_id // "?") | safe) +
    " (severity " + ((.severity // "unspecified") | safe) +
    ", confidence " + ((.confidence // "?") | safe) + ")"
  '
fi
