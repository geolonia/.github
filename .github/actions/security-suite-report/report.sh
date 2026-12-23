#!/usr/bin/env bash
# Post the Security Suite summary comment and gate the pull request.
#
# Run by the security-suite-report action, with each scanner's
# status and counts in the environment (SUPPLY_*, SECRET_*, PIN_STATUS,
# ZIZMOR_*, HYGIENE_*) plus GH_TOKEN, REPO, PR_NUMBER, RUN_URL and HEAD_SHA. Exits 1
# when an error-severity condition blocks the pull request.
set -euo pipefail
MARKER="<!-- security-suite-v1 -->"

# Map a status token (ok|warn|fail|error) to a glyph.
glyph() {
  case "$1" in
    ok) printf '✅' ;;
    warn) printf '⚠️' ;;
    fail) printf '❌' ;;
    *) printf '🟠' ;;
  esac
}

# Default empty outputs (e.g. a job that errored before setting one)
# to "error" so the row is never blank.
SUPPLY_STATUS="${SUPPLY_STATUS:-error}"
SECRET_STATUS="${SECRET_STATUS:-error}"
PIN_STATUS="${PIN_STATUS:-error}"
ZIZMOR_STATUS="${ZIZMOR_STATUS:-error}"

msg() {
  local status="$1" ok="$2" some="$3"
  case "${status}" in
    ok) echo "${ok}" ;;
    warn|fail) echo "${some}" ;;
    *) echo "Scan error (see run)" ;;
  esac
}

SUPPLY_MSG=$(msg "${SUPPLY_STATUS}" "No exposure matches" "${SUPPLY_TOTAL:-?} match(es)")
SECRET_MSG=$(msg "${SECRET_STATUS}" "No secrets in diff" "${SECRET_TOTAL:-?} potential secret(s)")
case "${PIN_STATUS}" in
  ok) PIN_MSG="All actions pinned" ;;
  warn) PIN_MSG="Unpinned or mismatched (warn-only; see run)" ;;
  fail) PIN_MSG="Unpinned or mismatched (see run)" ;;
  *) PIN_MSG="Did not complete" ;;
esac

# zizmor is warn-only. Show the full severity breakdown (from the
# SARIF count pass) so errors are never understated as warnings.
ZE="${ZIZMOR_ERRORS:-0}"; ZW="${ZIZMOR_WARNINGS:-0}"; ZN="${ZIZMOR_NOTICES:-0}"
ZIZMOR_BREAKDOWN="${ZE} error(s), ${ZW} warning(s), ${ZN} notice(s) (warn-only; see annotations)"
if [ "${ZIZMOR_STATUS}" = "ok" ]; then
  ZIZMOR_GLYPH="✅"; ZIZMOR_SEV="ok"; ZIZMOR_MSG="No findings"
elif [ "${ZIZMOR_STATUS}" != "warn" ]; then
  # status defaulted to "error" (the actions-audit job did not
  # publish outputs, e.g. it failed/was skipped) -> surface it as a
  # scan error, not warning-only findings.
  ZIZMOR_GLYPH="🟠"; ZIZMOR_SEV="error"; ZIZMOR_MSG="Scan error (see run)"
elif [ "${ZE}" -gt 0 ]; then
  ZIZMOR_GLYPH="❗"; ZIZMOR_SEV="error"; ZIZMOR_MSG="${ZIZMOR_BREAKDOWN}"
elif [ "${ZW}" -gt 0 ] || [ "${ZN}" -gt 0 ]; then
  ZIZMOR_GLYPH="⚠️"; ZIZMOR_SEV="warn"; ZIZMOR_MSG="${ZIZMOR_BREAKDOWN}"
else
  # status=warn but counts came back 0 (e.g. the count pass failed);
  # do not claim "no findings".
  ZIZMOR_GLYPH="⚠️"; ZIZMOR_SEV="warn"; ZIZMOR_MSG="Findings (warn-only; see annotations)"
fi

# Public repositories only: skip (a private repository) and an empty status
# show no row. Never part of the gate.
case "${HYGIENE_STATUS:-}" in
  ok) HYGIENE_MSG="No internal names in the change" ;;
  warn) HYGIENE_MSG="${HYGIENE_TOTAL:-?} possible internal name(s) (warn-only; see annotations)" ;;
  ""|skip) HYGIENE_MSG="" ;;
  *) HYGIENE_MSG="Did not complete (warn-only; see run)" ;;
esac

# Overall callout + gate. Any error-severity condition FAILS the
# suite (this job exits 1 at the end): a hard gate
# (bumblebee/betterleaks/pinact) that failed or errored, OR a zizmor
# error-severity finding. Warnings and notices (incl. warn-only
# pinact and zizmor warning/notice findings) never block.
SUITE_FAILED=0
GATES="${SUPPLY_STATUS} ${SECRET_STATUS} ${PIN_STATUS}"
if printf '%s' "${GATES}" | grep -qwE "fail|error"; then
  CALLOUT="> [!CAUTION]"$'\n'"> A required check did not pass. See the rows above and the workflow run."
  SUITE_FAILED=1
elif [ "${ZIZMOR_SEV}" = "error" ]; then
  CALLOUT="> [!CAUTION]"$'\n'"> zizmor found error-severity issues. These block this PR. Fix them, or add a justified ignore to \`zizmor.yml\`."
  SUITE_FAILED=1
elif printf '%s' "${GATES}" | grep -qw "warn" || [ "${ZIZMOR_SEV}" = "warn" ] ||
  printf '%s' "${HYGIENE_STATUS:-}" | grep -qwE "warn|error"; then
  CALLOUT="> [!WARNING]"$'\n'"> Warnings only. These do not block the PR, but please review them."
else
  CALLOUT="> [!NOTE]"$'\n'"> All security checks passed."
fi

BODY_FILE="${RUNNER_TEMP}/suite-comment.md"
{
  echo "${MARKER}"
  echo ""
  echo "## 🛡️ Security suite"
  echo ""
  echo "| Check | Result |"
  echo "|:--|:--|"
  echo "| $(glyph "${SUPPLY_STATUS}") Supply chain · \`bumblebee\` | ${SUPPLY_MSG} |"
  echo "| $(glyph "${SECRET_STATUS}") Secrets · \`betterleaks\` | ${SECRET_MSG} |"
  echo "| $(glyph "${PIN_STATUS}") Action pinning · \`pinact\` | ${PIN_MSG} |"
  echo "| ${ZIZMOR_GLYPH} Actions audit · \`zizmor\` | ${ZIZMOR_MSG} |"
  if [ -n "${HYGIENE_MSG}" ]; then
    echo "| $(glyph "${HYGIENE_STATUS}") Public repository · \`hygiene\` | ${HYGIENE_MSG} |"
  fi
  echo ""
  echo "${CALLOUT}"
  echo ""
  echo "<sub>Updated for \`${HEAD_SHA:0:7}\` · <a href=\"${RUN_URL}\">workflow run</a></sub>"
} > "${BODY_FILE}"

# Without a pull request (another trigger) there is nothing to comment on,
# and POST_COMMENT=false only logs the summary; the gate below still applies.
if [ "${POST_COMMENT:-true}" = "false" ]; then
  cat "${BODY_FILE}"
elif [ -n "${PR_NUMBER:-}" ]; then
  # Find a prior consolidated comment by its marker. Reads work even
  # with the read-only token on fork PRs, so this lookup is strict:
  # an empty result means "no match" (jq's // empty), but a real
  # API/auth failure exits non-zero and fails the job (set -e) rather
  # than being masked into a duplicate post. Note: gh's --slurp is
  # incompatible with --jq, so use plain --paginate + .[].
  EXISTING=$(gh api "repos/${REPO}/issues/${PR_NUMBER}/comments" \
    --paginate \
    --jq "[.[] | select(.body | startswith(\"${MARKER}\"))] | .[0].id // empty")

  # Posting is best-effort: PRs from forks (and Dependabot) get a
  # read-only GITHUB_TOKEN regardless of the permissions block, so the
  # write 403s. Warn instead of failing the whole suite; zizmor
  # findings still surface as inline annotations.
  if [ -n "${EXISTING}" ]; then
    if gh api -X PATCH "repos/${REPO}/issues/comments/${EXISTING}" \
         -f body="$(cat "${BODY_FILE}")" >/dev/null; then
      echo "Updated consolidated comment (#${EXISTING})."
    else
      echo "::warning::Could not update the consolidated comment (read-only token on a fork PR?)."
    fi
  else
    if gh pr comment "${PR_NUMBER}" --repo "${REPO}" --body-file "${BODY_FILE}" >/dev/null; then
      echo "Posted consolidated comment."
    else
      echo "::warning::Could not post the consolidated comment (read-only token on a fork PR?)."
    fi
  fi
fi

# Gate LAST, after the comment is posted, so the result is always
# visible even when the suite fails. Comment-post failures (fork /
# read-only token) are warn-only above and do not affect this.
if [ "${SUITE_FAILED}" = "1" ]; then
  echo "::error::Security Suite: error-severity findings block this PR. See the summary comment and the rows above."
  exit 1
fi
