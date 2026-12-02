#!/usr/bin/env bash
# Prepare the checkout for the pinact step: resolve .pinact.yml and remove
# aqua configs. Shared by reusable-pinact-check.yml and
# reusable-security-suite.yml. Run from the root of the checkout.
#
# Environment:
#   GH_TOKEN     token to fetch the centralized config
#   CONFIG_REPO  owner/repo of the centralized .pinact.yml, empty disables
#   CONFIG_REF   ref of the centralized .pinact.yml
# errexit: a failed removal of an aqua config must stop here, before pinact
# runs with it in the checkout.
set -euo pipefail

# A dangling symlink planted as .pinact.yml is removed first, so the fetched
# file is never written through it outside the checkout.
if [ -L .pinact.yml ] && [ ! -e .pinact.yml ]; then
  rm -f .pinact.yml
fi
if [ -f .pinact.yaml ] || [ -f .pinact.yml ] || [ -f .github/pinact.yaml ] || [ -f .github/pinact.yml ]; then
  echo "Using this repo's own pinact config."
elif [ -n "${CONFIG_REPO:-}" ]; then
  if gh api "repos/${CONFIG_REPO}/contents/.pinact.yml?ref=${CONFIG_REF}" \
    -H "Accept: application/vnd.github.raw" >.pinact.yml 2>/dev/null && [ -s .pinact.yml ]; then
    echo "::notice::No .pinact.yml in this repo; using the centralized config from ${CONFIG_REPO}@${CONFIG_REF}."
  else
    rm -f .pinact.yml
    echo "::warning::Could not fetch the centralized .pinact.yml from ${CONFIG_REPO}@${CONFIG_REF}; pinact will use built-in defaults."
  fi
else
  echo "::warning::No pinact config in this repo and the centralized fallback is disabled; pinact will use built-in defaults."
fi

# pinact-action installs pinact with aqua, which prefers a project config
# (aqua.yaml, ...) in the working directory over the action's own. A pull
# request could add one and choose which "pinact" runs (GHSA-mgxj-6f6g-63xf).
# pinact reads only workflow and action.yml files, so the checkout's aqua
# configs are removed first. A symlinked aqua/ or .aqua/ directory is removed
# as a link, never followed.
removed=()
for d in aqua .aqua; do
  if [ -L "$d" ]; then
    rm -f -- "$d"
    removed+=("$d (symlink)")
  fi
done
for f in aqua.yaml aqua.yml .aqua.yaml .aqua.yml \
  aqua/aqua.yaml aqua/aqua.yml .aqua/aqua.yaml .aqua/aqua.yml; do
  if [ -e "$f" ] || [ -L "$f" ]; then
    rm -rf -- "$f"
    removed+=("$f")
  fi
done
if [ "${#removed[@]}" -gt 0 ]; then
  echo "::notice::Removed aqua config from the checkout before the pin check: ${removed[*]}"
fi
