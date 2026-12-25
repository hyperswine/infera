"""Synchronize the public reference, website and editor with the built CLI.

The command help comes from the binary, and the library from docs/LIBRARY.md,
which has to name what the compiler has and show what its examples print."""
import argparse
import html
import json
from pathlib import Path
import re
import subprocess

import library

ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--write", action="store_true")
    args = parser.parse_args()
    version = re.search(r"(?m)^version:\s*(\S+)", (ROOT / "infera.cabal").read_text())[1]
    stale = []

    def update(path, text):
        if path.read_text() != text:
            if args.write:
                path.write_text(text)
            else:
                stale.append(str(path.relative_to(ROOT)))

    def cli(*params):
        return subprocess.check_output([args.binary.resolve(), *params], text=True).rstrip()

    if cli("--version") != "infera " + version:
        raise SystemExit("CLI and Cabal versions differ")
    if json.loads((ROOT / "lsp/package.json").read_text())["version"] != version:
        raise SystemExit("Update the editor manifest and lockfile for this release")
    overview = cli("--help")
    commands = re.findall(r"^  ([a-z]+) ", overview, re.M)
    if commands != ["run", "query", "check", "trace", "repl", "help"]:
        raise SystemExit("Review the 3.0 command list before updating the reference")
    entries = [overview]
    for name in commands:
        entry = cli(name, "--help")
        if entry != cli("help", name):
            raise SystemExit(f"Help spellings disagree for {name}")
        entries.append(entry)
    docs = ROOT / "docs"
    ref = docs / "REFERENCE.md"
    marker = "## Command help\n"
    body, sep, _ = ref.read_text().partition(marker)
    if not sep:
        raise SystemExit("Missing command help heading")
    help_text = "\n\n".join(entries)
    update(ref, body + marker + "\n```text\n" + help_text + "\n```\n")
    sections = library.read((docs / "LIBRARY.md").read_text())
    entries_known = library.entries_of(sections)
    wrong = library.compare(entries_known, args.binary.resolve()) + library.examples(sections, args.binary.resolve())
    if wrong:
        raise SystemExit("docs/LIBRARY.md is out of date\n" + "\n".join(wrong))
    update(ROOT / "lsp/server/library.json", library.editor(entries_known))
    # The reference uses paragraphs, headings, inline code and fenced examples.
    rendered = []
    for block in body.split("\n\n"):
        if block.startswith("```"):
            rendered.append("<pre><code>" + html.escape(block.split("\n", 1)[1].removesuffix("\n```")) + "</code></pre>")
            continue
        if not block:
            continue
        tag = "h2" if block.startswith("## ") else "p"
        text = html.escape(block.removeprefix("## "))
        text = re.sub(r"`([^`]+)`", r"<code>\1</code>", text)
        text = text.replace("[migration guide](../CHANGELOG.md)", '<a href="https://github.com/hyperswine/infera/blob/main/CHANGELOG.md">migration guide</a>')
        if not block.startswith("# "):
            rendered.append(f"<{tag}>{text}</{tag}>")
    rendered.append('<h2 id="usage" data-dash="Guide:Command help">Command help</h2>')
    rendered.append("<pre><code>" + html.escape(overview) + "</code></pre>")
    for name, entry in zip(commands, entries[1:]):
        rendered.append(f'<h3 id="cli-{name}" data-dash="Command:infera {name}">infera {name}</h3>')
        rendered.append("<pre><code>" + html.escape(entry) + "</code></pre>")
    for page in (docs / "website").glob("*.html"):
        text = re.sub(r'(<span class="version">|<footer>Infera )v[^< ]+', r'\1v' + version, page.read_text())
        if page.name == "tools.html":
            start = '<h2 id="cli"'
            end = '<h2 id="repl"'
            text = (text[:text.index(start)] + '<h2 id="cli" data-dash="Guide:Command line">Infera ' +
                    version + ' reference</h2>\n' + "\n".join(rendered) + "\n" + text[text.index(end):])
        if page.name == "builtins.html":
            start = '<h2 id="control"'
            end = '<div class="pager">'
            text = text[:text.index(start)] + library.page(sections) + text[text.index(end):]
        update(page, text)
    feed = docs / "dash/Infera.xml"
    update(feed, re.sub(r"<version>.*?</version>", "<version>" + version + "</version>", feed.read_text()))
    if stale:
        raise SystemExit("Run scripts/reference.py BINARY --write and review " + ", ".join(stale))


if __name__ == "__main__":
    main()
