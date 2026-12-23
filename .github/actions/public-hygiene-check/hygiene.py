"""Find internal names in what a pull request adds to a public repository.

Run by the public-hygiene-check action in the root of a full-history checkout.
Reads the added lines, the commit messages, and the title and description of
the pull request. All of them are public for good once pushed.

There is no list of private repositories here: this file is public, so the
list would be the leak. Each repository of the org that the pull request
mentions is looked up instead, and one that is not public is reported. A
repository that does not exist looks the same, and is worth a warning too.

A finding names the place and the kind, never the text, so that the public log
does not repeat it.

Environment: GH_TOKEN, REPO_PRIVATE, BASE_SHA, HEAD_SHA, GITHUB_EVENT_PATH,
GITHUB_REPOSITORY_OWNER, GITHUB_OUTPUT. Writes status (ok, warn, skip, error)
and total. Exits 0 whenever it could report a status.
"""

import json
import os
import re
import subprocess
import sys
import time

# The patterns run over whatever a pull request contains, a minified file on one
# line included, so each must be linear: start at a boundary, no nested repeats.
# re.ASCII: Japanese text has no spaces, so a kana next to a name is a boundary.

DOMAIN = "geolonia.com"
# Labels before the domain, besides single letters (a.tiles). A host with any
# other label counts as internal.
PUBLIC_HOSTS = {
    "api", "app", "assets", "blog", "cdn", "console", "docs", "glyphs",
    "sprites", "status", "support", "tile", "tiles", "tileserver", "www",
}

# Account ids that AWS uses in its own documentation.
EXAMPLE_ACCOUNTS = {
    "000000000000", "111111111111", "111122223333", "123456789012",
    "222222222222", "444455556666", "555555555555", "777788889999",
    "999999999999",
}
# In an ARN or an ECR host twelve digits are an account id.
ACCOUNT_CERTAIN = re.compile(
    r"arn:aws[a-z-]*:[a-z0-9-]*:[a-z0-9-]*:(\d{12})\b|\b(\d{12})\.dkr\.ecr\.", re.A
)
# Elsewhere only next to a word like "account": map data and timestamps are
# full of twelve-digit numbers.
ACCOUNT_BARE = re.compile(r"(?<![\w.-])(\d{12})(?![\w-]|\.\w)", re.A)
ACCOUNT_WORD = re.compile(
    r"(?<![a-z])(?:aws|iam)(?![a-z])|account|(?<![a-z])role|アカウント", re.I | re.A
)

HOST = re.compile(
    r"(?<![\w.-])((?:[a-z0-9_-]+\.)+)" + re.escape(DOMAIN) + r"(?![\w-]|\.\w)", re.I | re.A
)
AWS_HOST = re.compile(
    r"(?<![\w-])[\w-]+\.(?:(?:rds|cache|elb(?:\.[a-z0-9-]+)?)\.amazonaws\.com|compute\.internal)",
    re.I | re.A,
)
OP_REFERENCE = re.compile(r"\bop://[^\s/<>{}$\"'`]+/[^\s/<>{}$\"'`]+", re.I | re.A)

# Bounds for a change that mentions very many repositories: the job token has an
# hourly limit that the rest of the suite needs too.
MAX_LOOKUPS = 50
LOOKUP_SECONDS = 60

# Lock files hold hashes and numbers, and nobody writes them by hand.
SKIP_FILES = re.compile(
    r"(^|/)(package-lock\.json|pnpm-lock\.yaml|yarn\.lock|uv\.lock|poetry\.lock|"
    r"Cargo\.lock|go\.sum|Gemfile\.lock|composer\.lock)$"
)


def repository_pattern(owner):
    """`owner/name` as a link or as plain text. Not `@owner/name` (a team or an
    npm package), `group:owner/name` (the catalog) or a longer path."""
    owner = re.escape(owner)
    return re.compile(
        r"(?:(?:github\.com|githubusercontent\.com)[/:](?:repos/)?|(?<![\w@/.-])"
        r"(?<!group:)(?<!user:)(?<!team:)(?<!component:)(?<!system:)(?<!resource:))"
        + owner + r"/([A-Za-z0-9_.-]*[A-Za-z0-9_-])",
        re.I | re.A,
    )


def scan_line(text, repositories):
    """The kinds found in one line, and the repositories it mentions."""
    kinds = []
    accounts = [a or b for a, b in ACCOUNT_CERTAIN.findall(text)]
    if ACCOUNT_WORD.search(text):
        accounts += ACCOUNT_BARE.findall(text)
    if any(account not in EXAMPLE_ACCOUNTS for account in accounts):
        kinds.append("an AWS account id")
    labels = {x for m in HOST.finditer(text) for x in m.group(1).lower().split(".") if x[1:]}
    if labels - PUBLIC_HOSTS or AWS_HOST.search(text):
        kinds.append("an internal hostname")
    if OP_REFERENCE.search(text):
        kinds.append("a 1Password reference")
    names = {re.sub(r"\.git$", "", name) for name in repositories.findall(text)}
    return kinds, names


def added_lines(diff):
    """(file, line number, text) of every line a `git diff -U0` adds."""
    path, number, header = None, 0, True
    for line in diff.split("\n"):
        if line.startswith("diff --git "):
            path, header = None, True
        elif header and line.startswith("+++ "):
            # git ends a name that has a space with a tab.
            name = line[4:].rstrip("\t")
            if name.startswith('"'):
                name = name[1:-1].encode().decode("unicode_escape")
                name = name.encode("latin-1", "replace").decode("utf-8", "replace")
            path = name[2:] if name.startswith("b/") else None
        elif line.startswith("@@ "):
            header = False
            number = int(re.match(r"@@ -\S+ \+(\d+)", line).group(1))
        elif not header and line.startswith("+"):
            if path and not SKIP_FILES.search(path):
                yield path, number, line[1:]
            number += 1


def binary_files(numstat):
    """Files whose content git doesn't show, so that nobody takes them for checked."""
    return [line[4:] for line in numstat.split("\n") if line.startswith("-\t-\t")]


def git(*args):
    result = subprocess.run(["git", *args], capture_output=True, check=True)
    return result.stdout.decode("utf-8", "replace")


def is_public(repository):
    """True, False, or None when the lookup itself failed."""
    try:
        result = subprocess.run(
            ["gh", "api", "repos/" + repository, "--jq", ".visibility"],
            capture_output=True, text=True, timeout=10,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if result.returncode == 0:
        return result.stdout.strip() == "public"
    return False if "HTTP 404" in result.stderr else None


def find(places, owner, lookup):
    """((path, line) or label, kind) for every finding, and the number of
    repositories that could not be looked up."""
    pattern = repository_pattern(owner)
    findings, mentions = [], {}
    for place, text in places:
        kinds, names = scan_line(text, pattern)
        findings += [(place, kind) for kind in kinds]
        for name in sorted(names):
            mentions.setdefault(name.lower(), []).append(place)
    failed = 0
    deadline = time.monotonic() + LOOKUP_SECONDS
    for number, (name, where) in enumerate(mentions.items()):
        in_bounds = number < MAX_LOOKUPS and time.monotonic() < deadline
        public = lookup(owner + "/" + name) if in_bounds else None
        if public is None:
            failed += 1
        elif not public:
            findings += [(p, "a repository that is not public") for p in where]
    return findings, failed


def escape(value, is_property=False):
    """Escape a value for a workflow command: file names come from the PR."""
    value = value.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")
    if is_property:
        value = value.replace(":", "%3A").replace(",", "%2C")
    return value


def write_output(status, total):
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
        output.write("status=%s\ntotal=%d\n" % (status, total))


def main():
    if os.environ.get("REPO_PRIVATE") != "false":
        print("Not a public repository: nothing to check.")
        return write_output("skip", 0)
    base, head = os.environ.get("BASE_SHA"), os.environ["HEAD_SHA"]
    if not base:
        print("::error::No base commit. This check expects a pull_request trigger.")
        return write_output("error", 0)

    diff = git(
        "-c", "core.quotePath=false", "diff", "--unified=0", "--no-color",
        "--no-ext-diff", "--no-textconv", "--src-prefix=a/", "--dst-prefix=b/",
        base + "..." + head,
    )
    numstat = git("-c", "core.quotePath=false", "diff", "--numstat", "--no-renames",
                  "--no-ext-diff", "--diff-filter=d", base + "..." + head)
    # No warning: images are ordinary changes.
    for name in binary_files(numstat):
        print("Not checked, binary: " + name)
    places = [((path, line), text) for path, line, text in added_lines(diff)]
    for commit in git("rev-list", base + ".." + head).split():
        message = git("show", "-s", "--format=%B", commit)
        places += [("the message of commit " + commit[:7], t) for t in message.splitlines()]
    with open(os.environ["GITHUB_EVENT_PATH"], encoding="utf-8") as event:
        pull = json.load(event).get("pull_request") or {}
    places.append(("the pull request title", pull.get("title") or ""))
    body = pull.get("body") or ""
    places += [("the pull request description", t) for t in body.splitlines()]

    findings, failed = find(places, os.environ["GITHUB_REPOSITORY_OWNER"], is_public)
    for place, kind in findings:
        advice = "This repository is public: describe it in general terms instead."
        if isinstance(place, tuple):
            path, line = place
            # The place is in the text too: the log shows only the text, and
            # GitHub shows no more than ten annotations per step.
            print("::warning file=%s,line=%d::%s:%d looks like %s. %s"
                  % (escape(path, True), line, escape(path), line, kind, advice))
        else:
            print("::warning::%s contains what looks like %s. %s"
                  % (place[0].upper() + place[1:], kind, advice))
    if failed:
        print("::warning::%d mentioned repositories were not looked up." % failed)
    print("%d finding(s)." % len(findings))
    write_output("warn" if findings else "error" if failed else "ok", len(findings))
    return None


if __name__ == "__main__":
    sys.exit(main())
