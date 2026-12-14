#!/usr/bin/env python3
"""Check that relative links in Markdown point at files that exist, and that
anchors in cross-document links resolve.

Broken links in a docs-heavy project are a slow rot: the set of documents here
is small enough that an automated check is cheap and stops "see risks.md" from
pointing at a heading that was renamed two commits ago.

Exit 0 = all links resolve, 1 = at least one does not.
"""
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# [text](target) - target may carry a #anchor and/or be a URL.
LINK = re.compile(r"\[[^\]]*\]\(([^)\s]+)(?:\s+\"[^\"]*\")?\)")
HEADING = re.compile(r"^(#{1,6})\s+(.*?)\s*$")


def slug(text):
    """GitHub's heading -> anchor rules.

    Lowercase, drop inline code, drop everything that is not a word character,
    space or hyphen, then turn spaces into hyphens. This matches GitHub for the
    ordinary cases; headings with characters GitHub treats specially (emoji,
    parentheses) are the known divergence, and none exist here. Duplicate
    headings get -1, -2... which callers handle.
    """
    text = re.sub(r"`([^`]*)`", r"\1", text)
    text = text.strip().lower()
    text = re.sub(r"[^\w\s-]", "", text)
    text = re.sub(r"\s+", "-", text)
    return text


def anchors(path):
    """Map every heading in a file to its anchor, honouring duplicates."""
    out = set()
    seen = {}
    try:
        with open(path, encoding="utf-8") as fh:
            in_fence = False
            for line in fh:
                if line.lstrip().startswith("```"):
                    in_fence = not in_fence
                    continue
                if in_fence:
                    continue
                m = HEADING.match(line)
                if not m:
                    continue
                s = slug(m.group(2))
                if s in seen:
                    seen[s] += 1
                    out.add(f"{s}-{seen[s]}")
                else:
                    seen[s] = 0
                    out.add(s)
    except OSError:
        pass
    return out


def md_files():
    for dirpath, dirnames, filenames in os.walk(ROOT):
        dirnames[:] = [d for d in dirnames if d not in
                       {".git", ".tmp", "node_modules", "__pycache__"}]
        for name in filenames:
            if name.endswith(".md"):
                yield os.path.join(dirpath, name)


def main():
    problems = []
    checked = 0
    for path in md_files():
        rel = os.path.relpath(path, ROOT)
        text = open(path, encoding="utf-8").read()

        # Skip fenced code blocks when looking for links.
        body = re.sub(r"```.*?```", "", text, flags=re.S)

        for target in LINK.findall(body):
            if re.match(r"^[a-z]+://", target) or target.startswith("mailto:"):
                continue
            checked += 1
            file_part, _, anchor = target.partition("#")
            dest = path if not file_part else os.path.normpath(
                os.path.join(os.path.dirname(path), file_part))

            if not os.path.exists(dest):
                problems.append(f"{rel}: broken path -> {target}")
                continue
            if anchor and dest.endswith(".md"):
                found = anchors(dest)
                if anchor not in found:
                    # Accept the doubled-hyphen spelling GitHub also serves
                    # when a heading had punctuation between two spaces.
                    alt = anchor.replace("--", "-")
                    if alt not in found:
                        problems.append(
                            f"{rel}: missing anchor #{anchor} in "
                            f"{os.path.relpath(dest, ROOT)}")

    print(f"  {checked} relative link(s) checked in a "
          f"{len(list(md_files()))}-document tree")
    if problems:
        for p in problems:
            print(f"  BROKEN  {p}")
        return 1
    print("  all relative links and anchors resolve")
    return 0


if __name__ == "__main__":
    sys.exit(main())
