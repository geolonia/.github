# Security Suite

Geolonia's consolidated per-PR security gate. One workflow runs these checks
in a single job and posts a single "Security suite" PR comment:

- **bumblebee** - supply-chain package inventory vs. threat-intel catalogs
- **betterleaks** - secret-leak gate on the PR diff
- **pinact** - GitHub Actions SHA-pinning check
- **zizmor** - GitHub Actions static analysis
- **hygiene** - public repositories only: internal names in the pull request

## How it is enforced

The suite runs on every targeted repo with **no workflow file in that repo**,
via an organization **ruleset** ("Require workflows to pass before merging")
that points at:

```
geolonia/.github/.github/workflows/security-suite.yml@refs/tags/v1
```

`security-suite.yml` is a thin caller of `reusable-security-suite.yml` at `@v1`,
so a suite change ships with no per-caller bump. The reusable runs the
checks as steps of **one job**, one composite action per check under
`.github/actions/`. GitHub bills every job rounded up to a full minute and each
scanner takes 10 to 25 seconds, so one job is billed about 2 minutes per pull
request push where one job per scanner was billed 5.

The actions are referenced with GitHub's self-repository syntax
(`uses: $/.github/actions/...`), which resolves to `geolonia/.github` at the
commit of the workflow file that runs, whatever ref or SHA its caller used. The
standalone scanner reusables (`reusable-bumblebee-scan.yml`,
`reusable-secret-leak-check.yml`, `reusable-pinact-check.yml`) use the same
actions, so each scanner's logic exists once. Each action reports a status
(`ok`, `warn`, `fail` or `error`) through its outputs and never decides pass or
fail itself; the caller does.

The same suite is also offered in the "New workflow" picker
(`workflow-templates/security-suite.yml`) for repos that opt in manually.
**Do not enable both on one repo**, or every default-branch pull request runs
the suite twice.

### Which pull requests it covers (the ruleset decides, not the `on:` block)

A ruleset-injected run **ignores every event filter** in the workflow's `on:`
block: `branches`, `branches-ignore`, `paths`, `types`, all of it. The workflow
must declare `pull_request` for the ruleset to have something to inject, but
after that only the ruleset's own `ref_name` condition decides which pull
requests are covered ([GitHub docs][ruleset-workflows]).

```bash
gh api /orgs/geolonia/rulesets/<ruleset_id> --jq '.conditions.ref_name.include'
# ["~DEFAULT_BRANCH"]
```

### Do not widen `ref_name` to `~ALL`

It is the obvious fix for stacked pull requests and it **breaks all normal
development**. A ruleset rule that covers a branch gates **pushes** to that
branch as well as merges into it, and `do_not_enforce_on_create` exempts only
the branch's creation. So the first push to a new branch succeeds and every
follow up commit is rejected:

```
remote: error: GH013: Repository rule violations found for refs/heads/<branch>
remote: - Required workflow 'Security Suite' is not satisfied
```

The deadlock is structural: at push time the suite has not run on the new
commits, so the requirement can never be satisfied. Plain fast-forward pushes
fail, not just force pushes. This was tried on 2026-09-03 and reverted the same
day; it is a known GitHub behaviour, not a misconfiguration of ours.

### Stacked pull requests: not covered while stacked, by decision

Because the ruleset has to stay on the default branch, a pull request based on
another feature branch gets no injected run while it is stacked. When its base
merges, GitHub retargets it to the default branch, and under the default
`pull_request` activity types that retarget fires no workflow. So its first
scan happens at the moment it becomes a pull request into the default branch,
where the ruleset **blocks the merge until the suite passes**.

That is a delay in feedback, not a gap in safety: unscanned code cannot reach
the default branch. The operations team decided (2026-09-04) to accept that
delay rather than close it, and to keep the suite managed in exactly one place.

One operational consequence to know. Because the retarget itself starts nothing,
a freshly retargeted pull request shows the required check as **"Expected"**
and stays blocked until a `pull_request` event fires. Any of these does it:

```bash
git commit --allow-empty -m "chore: trigger the security suite" && git push
# or, without touching the branch:
gh pr close <n> && gh pr reopen <n>
```

A close and reopen is the lighter touch on someone else's pull request, since it
adds no commit and keeps any existing approvals.

A companion workflow that scanned stacked pull requests was tried on 2026-09-03
and removed the next day. It worked, and it was withdrawn on purpose. Know why
before proposing it again:

- It could not enforce anything. A workflow file is not a ruleset rule, so it
  could only show a red X, and making it required would mean a ruleset rule,
  which is the thing that gates pushes (see above).
- It put a workflow file in every enrolled repo and made the suite something to
  maintain in two places, which is precisely what the ruleset was adopted to
  avoid. Its only benefit was an earlier warning on a case the ruleset already
  catches at the finish line.
- Getting it right was not trivial: `edited` is needed to rescan after a base
  change, but `edited` also fires on title and body edits, so it needed a
  job-level guard and job-level concurrency to stop a rename cancelling a real
  scan.

If the trade is ever revisited, the requirement to meet is: covers stacked
pull requests, enforced, managed centrally, and does not gate pushes. No
GitHub ruleset configuration satisfies all four today.

The `push` trigger, where a caller has one, can keep a default-branch filter:
post-merge runs genuinely only need the default branch.

[ruleset-workflows]: https://docs.github.com/en/repositories/configuring-branches-and-merges-in-your-repository/managing-rulesets/available-rules-for-rulesets

## What blocks a PR

The suite fails (red required check) on **error-severity** findings, and warns
(does not block) otherwise:

| Check | Blocks the PR when | Warn-only |
|:--|:--|:--|
| bumblebee | a supply-chain exposure is matched | - |
| betterleaks | a secret is found in the PR diff | - |
| zizmor | an **error-severity** finding (high) | warnings + notices |
| pinact | (never - warn-only in the suite) | unpinned / mismatched pins |
| hygiene | (never - warn-only) | internal names, public repositories only |

Every scanner step is `continue-on-error`, so one scanner that errors does not
skip the others, and each always reports its status and counts; the last step
(the `security-suite-report` action) is the single gate and exits 1 only when
there is an error-severity finding, a hard-gate finding, or a scan that did not
complete. To
accept a specific zizmor finding, add a justified ignore to `zizmor.yml` rather
than turning the gate off.

## Internal names in public repositories

What is pushed to a public repository stays public, also after it is deleted. In
a public repository the `public-hygiene-check` action therefore looks for these
in the lines a pull request adds, its commit messages, its title and its
description:

- AWS account ids in an ARN or an ECR image name, and any other twelve-digit
  number on a line that also has a word like "AWS" or "account". A bare number
  without such a word is not reported. The example ids of the AWS documentation
  are fine
- internal hostnames: hosts under our domain with a label that is not in the
  `PUBLIC_HOSTS` list in `hygiene.py`, and RDS, ELB, ElastiCache and EC2 hosts
- 1Password `op://` references
- repositories of the organization that are not public, also in links to their
  issues and pull requests

There is no list of private repositories in the code, because that list would be
the leak. The check looks up each repository a pull request mentions and reports
the ones it cannot see, up to 50 per run. A repository written without the owner
is not found. Binary files are not checked, only listed in the log. A title or description that is edited later is checked with the next
push.

It only warns. An annotation names the file and line but not the text. If it is a
real one, reword it, but treat it as published: old commits of a pull request and
old versions of its description stay visible, also after a force push. Rotate a
credential. For the rest, squash merging keeps it out of the default branch, and
GitHub Support can remove it if it matters. If the check is wrong about a public
host, add its label to `PUBLIC_HOSTS`.

## Enrolling a repository: harden first, then enroll, then re-trigger

Enrollment is a single property flip, and on a live repository it has two
effects that are easy to miss. Doing it in this order avoids both.

**1. Harden the repository first, while it is still un-enrolled.** zizmor's
`unpinned-uses` is error severity, so a repository whose actions were never
SHA-pinned gets roughly one blocking finding per `uses:` reference. Enroll such a
repository and the very first run fails, which blocks every open pull request at
once. Run `pinact` against the canonical org `.pinact.yml` and fix the remaining
error-severity findings in code, then open the hardening pull request and read
its run before flipping the property.

**2. Re-trigger the repository's open pull requests as part of enrolling.** A
ruleset required workflow only runs on a **new** `pull_request` event. Pull
requests whose head commit predates the enrollment therefore have no run on that
commit, and GitHub leaves the required check at "Expected" indefinitely: the
pull request reports as blocked while every visible check is green, with nothing
red to click and no entry in the Actions tab. It looks to the author like the
gate never started, and it never will on its own.

So after setting the property, walk the repository's open pull requests and give
each one a fresh event. See the next section for how, which differs by author.

## Re-triggering a pull request

The method depends on who opened the pull request:

| Author | Method | Why not the other one |
|:--|:--|:--|
| A person | **Close and reopen** it | Preserves the head SHA and any approval. An empty commit is a push, and the org main-protection ruleset sets `dismiss_stale_reviews_on_push`, so it silently drops the approval. |
| Dependabot | Comment **`@dependabot recreate`** | Closing a Dependabot pull request is how you tell Dependabot never to recreate that update. Close and reopen would lose the update. |

A pull request with merge conflicts gets no run either way; it picks one up when
it is rebased. A draft may not receive an injected run until it is marked ready.

Confirm the run landed:

```bash
gh api "repos/geolonia/<repo>/actions/runs?head_sha=<head>" \
  --jq '[.workflow_runs[] | select(.name=="Security Suite")] | length'
# 0 means the required check does not exist on that commit, and the pull
# request cannot merge no matter how green everything else is.
```

## ⚠️ The one rule you must not forget: keep `v1` a LIGHTWEIGHT tag

**The `v1` tag must be a lightweight tag (a direct ref to a commit), never an
annotated tag object.**

The ruleset resolves the required workflow at `security-suite.yml@refs/tags/v1`.
GitHub's "require workflows" **injector cannot resolve an annotated `v1` tag**:
when `v1` is annotated it **silently produces no run at all** - no check-run,
not even a failure - and the required "Security Suite" check hangs at
**"Expected / waiting for workflow to run" forever**, blocking merge on every
consumer PR. This is not documented by GitHub; it was learned the hard way (the
v1.27-v1.31 outage). Note the failure is silent - `@v1` moving to a new release
is **not** proof the gate works.

Check the tag type any time:

```bash
# Annotated if the two SHAs differ; lightweight if the peel is empty/equal.
git ls-remote https://github.com/geolonia/.github refs/tags/v1 'refs/tags/v1^{}'
```

Floating **reusable** refs (`reusable-security-suite.yml@v1`, the scanner
reusables `@v1`) are **fine** - they are not the tag the ruleset resolves, and
they resolve normally at runtime. Do not SHA-pin them thinking it fixes an
"Expected" hang; that was a red herring during the outage.

## What makes `v1` annotated (and how we prevent it)

`v1` is moved by the release workflow (`reusable-release-auto-on-tag.yml`) on
each `vX.Y.Z` push. If the release tag is **annotated** (`git tag -a`), a naive
`git tag -f v1 <tag>` copies the annotated object into `v1`. Two guards:

1. **The release workflow peels to the commit** (`git tag -f v1 "$TAG^{commit}"`),
   so the moved `v1`/minor tags are always lightweight regardless of the release
   tag's type. This is the durable guard.
2. **Cut release tags lightweight anyway** (`git tag vX.Y.Z`, not `git tag -a`),
   as a backstop.

## Releasing a change to the suite

Because everything floats on `@v1`, a suite or scanner change is a **single
release**, no chain-bump:

1. Edit the reusable (`reusable-security-suite.yml` or a scanner reusable) or
   a scanner action under `.github/actions/`, open a PR, merge. A PR that
   changes an action runs `test-security-actions.yml`, which runs the actions
   from the PR's own commit in the suite's one-job layout against this
   repository.
2. Cut a `vX.Y.Z` tag on `main` (lightweight). The release workflow moves `v1`
   (lightweight, per the peel above); every consumer on `@v1` picks it up.

## Verify after every release

`@v1` moving is **not** proof the gate works - the injector failure is silent.
After releasing, confirm the suite actually runs on a real consumer PR:

Re-trigger an open consumer pull request (see
[Re-triggering a pull request](#re-triggering-a-pull-request) for the method,
which is not an empty commit when the pull request is approved), then read the
runs on its head commit:

```bash
gh api "repos/geolonia/<repo>/actions/runs?head_sha=<head>" \
  --jq '.workflow_runs[].name'
# Expect a "Security Suite" run, not just the repo's own CI.
```

If you see only the repo's own CI and no "Security Suite" run, **check the `v1`
tag type first** - it is almost always an annotated `v1`.

## Ref creation is exempt, and must stay exempt

The ruleset's workflow rule has **"Do not enforce on creation" enabled**
(`do_not_enforce_on_create: true` over the REST API). Leave it enabled.

A repository is enrolled by its `security-suite=true` custom property, and that
property can be set when the repository is created, before it has any commits.
The first push is the one that creates the default branch, so with the flag off
the rule is evaluated against a required workflow run that cannot exist yet:
no branch, no PR, nothing to run. GitHub declines the push with "push declined
due to repository rule violations", and automated repository provisioning fails
outright with an empty repo.

The exemption covers the ref creation event only. Every later push and pull
request to the default branch of an enrolled repo still requires the suite to
pass, and the ruleset keeps an empty bypass list.

Read the current value with:

```bash
gh api /orgs/geolonia/rulesets/<ruleset_id> \
  --jq '.rules[] | select(.type=="workflows") | .parameters.do_not_enforce_on_create'
```

## geolonia/.github is not a ruleset target

The repo that **hosts** the required workflow must **not** also be in the
ruleset's target repos. On its own PRs GitHub runs the local branch copy of
`security-suite.yml` (the normal job checks), but the injected required check
expects the `@v1` version and hangs at "Expected". Keep `geolonia/.github`
excluded; it dogfoods the suite via its own `.github/workflows/security-suite.yml`.

## Troubleshooting

See the shared tips in [Reusable Workflow Templates](../workflows.md#troubleshooting).
The failure mode unique to this suite is the silent "Expected" hang above;
it is almost always an **annotated `v1` tag**.
