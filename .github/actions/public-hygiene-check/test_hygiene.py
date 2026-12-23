"""Tests for hygiene.py. Run: python3 test_hygiene.py

Values that the check reports are put together from parts here, so that this
file does not trip it.
"""

import os
import sys
import time
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import hygiene  # noqa: E402

ORG = "geolonia"
ACCOUNT = "2109" + "8765" + "4321"
PUBLIC = {ORG + "/.github", ORG + "/embed"}


def kinds(text):
    findings, _ = hygiene.find([("x", text)], ORG, lambda r: r in PUBLIC)
    return [kind for _, kind in findings]


class Lines(unittest.TestCase):
    def test_reported(self):
        for text, kind in [
            ("arn:aws:iam::" + ACCOUNT + ":role/deploy", "an AWS account id"),
            (ACCOUNT + ".dkr.ecr.ap-northeast-1.amazonaws.com/app", "an AWS account id"),
            ("account: '" + ACCOUNT + "'", "an AWS account id"),
            ("https://portal.inside." + hygiene.DOMAIN + "/x", "an internal hostname"),
            ("db.abc.ap-northeast-1.rds" + ".amazonaws.com", "an internal hostname"),
            ("name-0123456789abcdef.elb.ap-northeast-1" + ".amazonaws.com", "an internal hostname"),
            ("name-123.ap-northeast-1.elb" + ".amazonaws.com", "an internal hostname"),
            ("KEY=op:" + "//team/item/field", "a 1Password reference"),
            ("AWSアカウントは" + ACCOUNT, "an AWS account id"),
            ("イメージは" + ACCOUNT + ".dkr.ecr.ap-northeast-1.amazonaws.com/app", "an AWS account id"),
            ("IAMは" + ACCOUNT, "an AWS account id"),
            ("AWS_ID=" + ACCOUNT, "an AWS account id"),
            ("参照はop:" + "//team/item/field", "a 1Password reference"),
            ("The AWS account is " + ACCOUNT + ".", "an AWS account id"),
            ("詳細はportal." + hygiene.DOMAIN + "を参照", "an internal hostname"),
            ("https://inside.app." + hygiene.DOMAIN, "an internal hostname"),
            ("詳細は" + ORG + "/hiddenです", "a repository that is not public"),
            ("repo:" + ORG + "/hidden:ref:refs/heads/main", "a repository that is not public"),
            ("see " + ORG + "/hidden#12", "a repository that is not public"),
            ("(" + ORG + "/hidden)", "a repository that is not public"),
            ("https://github.com/" + ORG + "/hidden/pull/3", "a repository that is not public"),
            ("git@github.com:" + ORG + "/hidden.git", "a repository that is not public"),
        ]:
            with self.subTest(text):
                self.assertEqual(kinds(text), [kind])

    def test_not_reported(self):
        for text in [
            "arn:aws:iam::123456789012:role/example",
            "arn:aws:s3:::bucket",
            "id: " + ACCOUNT,
            "draws: " + ACCOUNT,
            "https://s3.ap-northeast-1.amazonaws.com/bucket",
            "account 139.7" + ACCOUNT,
            "https://docs." + hygiene.DOMAIN + "/ and https://" + hygiene.DOMAIN,
            "https://a.tiles." + hygiene.DOMAIN + "/1/2/3",
            "someone@" + hygiene.DOMAIN,
            "op://<vault>/<item>",
            "op://${VAULT}/item",
            "uses: " + ORG + "/.github/.github/workflows/x.yml@v1",
            "https://github.com/" + ORG + "/embed.",
            "@" + ORG + "/hidden is a team or a package",
            "owner: group:" + ORG + "/hidden",
            "other/" + ORG + "/hidden",
        ]:
            with self.subTest(text):
                self.assertEqual(kinds(text), [])

    def test_failed_lookup_is_not_a_finding(self):
        findings, failed = hygiene.find([("x", ORG + "/hidden")], ORG, lambda r: None)
        self.assertEqual((findings, failed), ([], 1))

    def test_lookups_are_bounded(self):
        calls = []
        text = " ".join(ORG + "/r%d" % i for i in range(hygiene.MAX_LOOKUPS + 7))
        _, failed = hygiene.find([("x", text)], ORG, lambda r: calls.append(r) or True)
        self.assertEqual((len(calls), failed), (hygiene.MAX_LOOKUPS, 7))

    def test_a_very_long_line_is_quick(self):
        start = time.monotonic()
        for part in ["a", "a.", "a-", "1", ORG + "/", "arn:aws", "op:" + "//", "aws "]:
            kinds(part * (1_000_000 // len(part)))
        self.assertLess(time.monotonic() - start, 20)


class Diff(unittest.TestCase):
    def test_only_added_lines_with_their_numbers(self):
        diff = "\n".join([
            "diff --git a/a.md b/a.md", "--- a/a.md", "+++ b/a.md",
            "@@ -3 +3,2 @@ heading", "-old", "+new", "+++ looks like a header",
            "@@ -9,0 +11 @@", "+last",
            "diff --git a/pnpm-lock.yaml b/pnpm-lock.yaml", "--- a/pnpm-lock.yaml",
            "+++ b/pnpm-lock.yaml", "@@ -1 +1 @@", "-a", "+b",
            "diff --git a/gone b/gone", "--- a/gone", "+++ /dev/null",
            "@@ -1 +0,0 @@", "-x",
        ])
        self.assertEqual(list(hygiene.added_lines(diff)), [
            ("a.md", 3, "new"), ("a.md", 4, "++ looks like a header"), ("a.md", 11, "last"),
        ])

    def test_quoted_file_name(self):
        diff = '\n'.join(['diff --git "a/x" "b/x"', "--- /dev/null",
                          '+++ "b/日本 \\"q\\".md"', "@@ -0,0 +1 @@", "+new"])
        self.assertEqual(list(hygiene.added_lines(diff)), [('日本 "q".md', 1, "new")])

    def test_binary_files_are_listed(self):
        self.assertEqual(hygiene.binary_files("1\t0\ta.md\n-\t-\timg/日本 b.png\n"),
                         ["img/日本 b.png"])

    def test_file_names_cannot_inject_a_workflow_command(self):
        self.assertEqual(hygiene.escape("a,b:c\n%", True), "a%2Cb%3Ac%0A%25")


if __name__ == "__main__":
    unittest.main()
