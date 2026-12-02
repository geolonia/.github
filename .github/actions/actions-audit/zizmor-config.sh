#!/usr/bin/env bash
# Resolve the zizmor config for the suite's zizmor step. Run from the root
# of the checkout.
#
# When the repo ships no zizmor.yml, fetch the canonical one so org-wide
# accepted findings are suppressed in one place. zizmor auto-discovers a
# zizmor.yml at the repo root. A repo can override with its own.
#
# Environment:
#   GH_TOKEN     token to fetch the centralized config
#   CONFIG_REPO  owner/repo of the centralized zizmor.yml
#   CONFIG_REF   ref of the centralized zizmor.yml
set -uo pipefail

# A dangling symlink planted as zizmor.yml is removed first, so the fetched
# file is never written through it outside the checkout.
if [ -L zizmor.yml ] && [ ! -e zizmor.yml ]; then
  rm -f zizmor.yml
fi
if [ -f zizmor.yml ] || [ -f zizmor.yaml ] || [ -f .github/zizmor.yml ] || [ -f .github/zizmor.yaml ]; then
  echo "Using this repo's own zizmor config."
elif gh api "repos/${CONFIG_REPO}/contents/zizmor.yml?ref=${CONFIG_REF}" \
  -H "Accept: application/vnd.github.raw" >zizmor.yml 2>/dev/null && [ -s zizmor.yml ]; then
  echo "::notice::No zizmor.yml in this repo; using the centralized ignore-list from ${CONFIG_REPO}@${CONFIG_REF}."
else
  rm -f zizmor.yml
  echo "No centralized zizmor config available; zizmor uses its defaults."
fi
