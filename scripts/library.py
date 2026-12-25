"""The library reference, docs/LIBRARY.md: read it, compare it with the
compiler, run its examples, and make the website page and the editor's
documentation from it. scripts/reference.py is the command."""
from concurrent.futures import ThreadPoolExecutor
import html
import json
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
# How an operator is written, and the name the compiler has for it.
OPERATORS = {"=": "unify", "==": "equiv", "!=": "neq", "is": "is", "<": "lt", ">": "gt", "<=": "lte", ">=": "gte",
             "in": "in", "#=": "int_eq", "#!=": "fd_ne", "#<": "fd_lt", "#>": "fd_gt", "#<=": "fd_le", "#>=": "fd_ge"}
# Grammars have the text before and after them as hidden arguments, and
# effects the state of the world.
HIDDEN = {"Goal": 0, "Grammar": 2, "Effect": 2}
PRELUDE = {"Lists": "std/list", "Order": "std/order", "Aggregation": "std/aggregate"}
# The compiler's own names, which no program should use.
INTERNAL = re.compile(r"\$|std_native_|std_")
# Hooks that the runtime calls, and helpers of modules that have no prefix.
UNLISTED = {"clpq", "delimited"}
HOOKS = {"attr_unify_hook", "attribute_goals", "domain_hook"}


class Entry:
    def __init__(self, section, kind, form, row=(), meaning=""):
        self.section, self.kind, self.row, self.meaning = section, kind, row, meaning
        words = split(form)
        operator = next((w for w in words[1:2] if w in OPERATORS), None)
        self.word = operator or words[0]
        self.name = OPERATORS[operator] if operator else words[0]
        self.arity = None if words[-1].endswith("...") else (2 if operator else len(words) - 1) + HIDDEN[kind]


def split(form):
    """The words of a goal, with a term in parentheses as one word."""
    return re.findall(r"\([^)]*\)|\S+", form)


def read(text):
    """The sections, each with its title and its blocks."""
    sections = []
    for part in re.split(r"(?m)^## ", text)[1:]:
        title, body = part.split("\n", 1)
        sections.append((title.strip(), blocks_of(body)))
    return sections


def blocks_of(body):
    blocks, lines = [], iter(body.strip().split("\n"))
    for line in lines:
        if line.startswith("```"):
            code = []
            for inner in lines:
                if inner == "```":
                    break
                code.append(inner)
            blocks.append(("code", code))
        elif line.startswith("| "):
            if blocks and blocks[-1][0] == "table":
                blocks[-1][1].append(line)
            else:
                blocks.append(("table", [line]))
        elif line.strip():
            blocks.append(("text", line))
    return blocks


def entries_of(sections):
    found = []
    for title, blocks in sections:
        for shape, lines in blocks:
            if shape != "table":
                continue
            kind = lines[0].split(" | ")[0].strip("| ")
            if kind not in HIDDEN:
                continue
            for row in lines[2:]:
                forms, meaning = re.fullmatch(r"\| (.*?) \| (.*) \|", row).groups()
                row_forms = re.findall(r"`([^`]+)`", forms)
                found += [Entry(title, kind, form, row_forms, meaning) for form in row_forms]
    return found


def compare(entries, binary):
    """What the reference and the compiler disagree about."""
    source = (ROOT / "src/Infera/Infer.hs").read_text()
    table = source[source.index("\nbuiltinDet name arity = case"):source.index("\ntype DetEnv")]
    known = {(n, None if a == "_" else int(a)) for n, a in re.findall(r'\("([^"]+)", (\d+|_)\) -> Just', table)}
    effects = (ROOT / "src/Infera/Effects.hs").read_text()
    known |= {(n, int(a)) for n, a in re.findall(r'\("([a-z_]+)",(\d+)\)', effects[effects.index("effectKeys ="):effects.index("isEffect ::")])}
    known.add(("all_different", 1))
    modules = sorted(p.stem for p in (ROOT / "std").glob("*.infera"))
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "all.infera"
        path.write_text("".join('<- import "std/%s".\n' % m for m in modules if "std/" + m not in PRELUDE.values()))
        shown = run([binary, "repl", path], tmp, ":preds\n:quit\n")
    preds = {(n, int(a)) for n, a in re.findall(r"(?m)^(?:> )?([a-z][\w.]*)/(\d+)$", shown)}
    if len(preds) < 100:
        raise SystemExit("Cannot read the predicates of the standard modules")
    hidden = {(n, a) for n, a in preds if n.partition(".")[0] in UNLISTED or n.rpartition(".")[2] in HOOKS}
    known = {k for k in known | preds if not INTERNAL.match(k[0].rpartition(".")[2]) and k != ("clpz.attribute_goals", 3)}
    listed = {(e.name, e.arity) for e in entries}
    return (["not in docs/LIBRARY.md: %s/%s" % k for k in sorted(known - listed - hidden, key=str)]
            + ["not in the compiler: %s/%s" % k for k in sorted(listed - known, key=str)])


def run(args, folder, text=""):
    env = {"XDG_STATE_HOME": str(folder), "PATH": "/usr/bin:/bin"}
    result = subprocess.run([str(a) for a in args], cwd=folder, env=env, input=text, capture_output=True, text=True, timeout=60)
    return result.stdout + result.stderr


def example(job):
    """An example's lines as they should be."""
    binary, code = job
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "example.infera"
        command = next((k for k, line in enumerate(code) if line.startswith("$ ")), None)
        if command is not None:
            path.write_text("\n".join(code[:command]) + "\n")
            return code[:command + 1] + run([binary] + code[command].split()[2:], tmp).splitlines()
        program = [line for k, line in enumerate(code) if not any(q.startswith("> ") for q in code[:k + 1])]
        queries = [line for line in code if line.startswith("> ")]
        path.write_text("\n".join(program + queries) + "\n")
        # The answers come after each query as the compiler reads it.
        asked = iter(queries)
        shown = run([binary, "query", path], tmp).splitlines()
        return program + [next(asked, line) if line.startswith("> ") else line for line in shown]


def examples(sections, binary):
    """Examples whose output is not what the reference shows."""
    codes = [(title, lines) for title, blocks in sections for shape, lines in blocks if shape == "code"]
    with ThreadPoolExecutor(4) as pool:
        got = list(pool.map(example, [(binary, code) for _, code in codes]))
    return ["example in %s:\n%s" % (title, "\n".join("    " + line for line in now))
            for (title, code), now in zip(codes, got) if now != code]


def inline(text):
    return re.sub(r"`([^`]+)`", r"<code>\1</code>", html.escape(text, quote=False))


def anchor(name):
    symbols = {"!": "cut", "=": "unify", "==": "equiv", "!=": "neq", "is": "is"}
    return symbols.get(name) or OPERATORS.get(name) or name.replace(".", "-")


def page(sections):
    """The website's page: the same text, tables and examples."""
    out, used = [], set()
    for title, blocks in sections:
        ident = re.sub(r"[^a-z0-9]+", "-", title.lower()).strip("-")
        out.append('<h2 id="%s" data-dash="Guide:%s">%s <a class="anchor" href="#%s">#</a></h2>' % (ident, html.escape(title), html.escape(title), ident))
        used.add(ident)
        for shape, lines in blocks:
            if shape == "text":
                out.append("<p>%s</p>" % inline(lines))
            elif shape == "code":
                out.append("<pre><code>%s</code></pre>" % html.escape("\n".join(lines), quote=False))
            else:
                kind = lines[0].split(" | ")[0].strip("| ")
                out.append("<table>\n<tr><th>%s</th><th>Meaning</th></tr>" % kind)
                for row in lines[2:]:
                    forms, meaning = re.fullmatch(r"\| (.*?) \| (.*) \|", row).groups()
                    cells = []
                    for form in re.findall(r"`([^`]+)`", forms):
                        code = "<code>%s</code>" % html.escape(form, quote=False)
                        if kind in HIDDEN:
                            word = Entry(title, kind, form).word
                            dash = "Operator" if word in OPERATORS or word == "!" else "Builtin"
                        else:
                            word, dash = re.search(r"import|alias|\w+(?=\.$)", form)[0], "Directive"
                        name = anchor(word) if kind in HIDDEN else "dir-" + word
                        if name not in used:
                            used.add(name)
                            code = '<span id="%s" data-dash="%s:%s">%s</span>' % (name, dash, html.escape(word), code)
                        cells.append(code)
                    out.append("<tr><td>%s</td><td>%s</td></tr>" % (", ".join(cells), inline(meaning)))
                out.append("</table>")
    return "\n".join(out) + "\n"


def editor(entries):
    """What the editor shows for each name: the rows that have it, whole, as
    their meaning tells the forms apart."""
    names = {}
    for e in entries:
        item = names.setdefault(e.word, {"kind": e.kind.lower(), "docs": []})
        if e.section.startswith("std/") or e.section in PRELUDE:
            item["module"] = PRELUDE.get(e.section, e.section)
        doc = {"forms": e.row, "meaning": e.meaning}
        if doc not in item["docs"]:
            item["docs"].append(doc)
    lines = [json.dumps(name) + ": " + json.dumps(item, ensure_ascii=False) for name, item in names.items()]
    return "{\n" + ",\n".join(lines) + "\n}\n"
