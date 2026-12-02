#!/usr/bin/env bash
# Count zizmor findings by severity, for the suite summary. Run from the root
# of the checkout, after the zizmor-action step.
#
# A second zizmor pass emitting SARIF. Same pinned version and the same
# auto-discovered zizmor.yml as the action step, so the counts match the
# inline annotations. pipx is preinstalled on GitHub-hosted runners. The
# token is the one zizmor-action passes too, so both passes run the online
# audits (known-vulnerable-actions and others) and find the same issues.
#
# Environment:
#   GH_TOKEN        token for zizmor's online audits
#   ZIZMOR_VERSION  zizmor CLI version, the same as the action step's
#
# Writes to $GITHUB_OUTPUT: status ("error" when no valid report, "ok" with
# no findings, "warn" otherwise), errors, warnings, notices. The status comes
# from this count pass only (GHSA-qrh8-34qq-vr2c): the action step only adds
# annotations, so its own failure (a Docker pull error, say) cannot turn into
# "warn". Always exits 0.
set -uo pipefail

out() { echo "$1" >> "$GITHUB_OUTPUT"; }

# The report goes outside the checkout, so a pull request cannot break it
# with a file or directory named zizmor.sarif. In SARIF mode zizmor exits 0
# with findings too, so a non-zero exit, or a report without a run, means the
# pass failed.
SARIF="${RUNNER_TEMP}/zizmor.sarif"
rm -rf "${SARIF}"
if ! pipx run --spec "zizmor==${ZIZMOR_VERSION}" zizmor --persona regular --format sarif . >"${SARIF}" ||
  ! jq -e '(.runs | type == "array") and (.runs | length) >= 1' "${SARIF}" >/dev/null 2>&1; then
  echo "::error::The zizmor SARIF count pass produced no valid report."
  out "status=error"
  exit 0
fi
count() { jq -e --arg L "$1" '[.runs[].results[]? | select(.level == $L)] | length' "${SARIF}"; }
# Each count is checked: a failed count must not be written as blank (read
# as 0 later) next to a valid status.
if ! { ERRORS=$(count error) && WARNINGS=$(count warning) && NOTICES=$(count note); }; then
  echo "::error::Could not count the zizmor findings."
  out "status=error"
  exit 0
fi
if [ $((ERRORS + WARNINGS + NOTICES)) -eq 0 ]; then
  out "status=ok"
else
  out "status=warn"
fi
out "errors=${ERRORS}"
out "warnings=${WARNINGS}"
out "notices=${NOTICES}"
