#!/usr/bin/env python3
"""Convert Infera 2.x programs to 3.0 where the change is mechanical.

    python3 scripts/convert-to-3.py [--infera BIN] [--dry-run] PATH...

PATH is a file or a folder (searched for .infera and .nprolog files). The
converter rewrites the files in place and prints what it changed and what it
left for a person. It does:

- rename foo.nprolog to foo.infera;
- turn imports by module ID ("mod#hash", looked up in neoprolog.conf or
  infera.conf) into paths relative to the importing file ("./lib/mod"), and
  qualified names mod:f into mod.f;
- add an alias for each name a file uses from an imported standard module
  other than the prelude (split <- alias str.split.);
- replace the names 3.0 removed: false, all_distinct, labeling, memberchk, dif
  (false only where check reports it as a goal, not in data);
- split `unsafe` into `partial` (recursion not proved total) and `unsafe`
  (cut, dynamic facts or output), as `infera check --json` reports them.

It reports, without changing, what needs a person: anything it could not
resolve, lines it is unsure of, and IO that 3.0 moved into io predicates
(output and file reads in pure code, effects in queries), each with the line
and the replacement check names.
"""
import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
PRELUDE = {'list', 'order', 'aggregate'}

# The standard library's public names by module, read from std/ beside this
# script.
def std_names():
    names = {}
    for path in sorted((ROOT / 'std').glob('*.infera')):
        heads = set()
        for line in path.read_text().splitlines():
            m = re.match(r'([a-z][A-Za-z0-9_]*)\b(?![.:]|\s*:)', line)
            if m and not line.startswith('<-') and not m.group(1).startswith('std_'):
                heads.add(m.group(1))
        names[path.stem] = heads
    return names


def find_conf(start):
    """The module map 2.x used: the nearest neoprolog.conf or infera.conf."""
    for folder in [start, *start.parents, Path.cwd(), Path.home() / 'nprolog']:
        for name in ('neoprolog.conf', 'infera.conf'):
            conf = folder / name
            if conf.is_file():
                entries = {}
                for line in conf.read_text().splitlines():
                    parts = line.split(None, 1)
                    if len(parts) == 2 and not line.startswith('#'):
                        target = Path(parts[1].strip())
                        entries[parts[0]] = target if target.is_absolute() else conf.parent / target
                return entries
    return {}


def relative_ref(from_file, target):
    rel = os.path.relpath(target.with_suffix(''), from_file.parent)
    return rel if rel.startswith('..') else './' + rel


REMOVED = [
    # labeling [min C] Vs -> minimize C (label Vs)
    (re.compile(r'\blabeling \[min (\((?:[^()]|\([^()]*\))*\)|[^\]\s]+)\] (\[[^\]]*\]|[A-Z_][A-Za-z0-9_]*)'),
     r'minimize \1 (label \2)'),
    (re.compile(r'\blabeling (?=[\[A-Z_])'), 'label '),
    (re.compile(r'\ball_distinct\b'), 'all_different'),
    # memberchk X L -> once (member X L), for simple arguments
    (re.compile(r'\bmemberchk ((?:\([^()]*\)|[^\s(),]+)) ((?:\[[^\]]*\]|\([^()]*\)|[^\s(),.]+))'),
     r'once (member \1 \2)'),
    # dif A B -> A != B, for simple arguments
    (re.compile(r'\bdif ((?:\([^()]*\)|[^\s(),]+)) ((?:\([^()]*\)|[^\s(),.]+))'), r'\1 != \2'),
]


# Keep literals and comments opaque. A hash inside a constraint operator
# belongs to the code. Imports consume their quoted path as one token.
TOKEN = re.compile(
    r'(?P<import_decl><-\s*import\s+"(?P<path>[^"\n]+)"(?P<tail>(?:\s+as\s+[a-z][A-Za-z0-9_]*)?\s*\.))'
    r'|"(?:\\.|[^"\\])*"|' + r"'(?:\\.|[^'\\])*'" + r'|#(?!=|!|<|>)[^\n]*'
)


def convert_text(path, text, std, notes):
    # Imports by module ID, and mod:f.
    conf = None
    imported = []
    def import_ref(m):
        nonlocal conf
        ref, rest = m.group('path', 'tail')
        if ref.startswith("std/") and rest.strip() == ".":
            imported.append(ref[4:])
        if '#' not in ref:
            return m.group(0)
        if conf is None:
            conf = find_conf(path.parent)
        target = conf.get(ref)
        if target is None:
            notes.append(f'{path}: import "{ref}" is not in a neoprolog.conf or infera.conf; write it as <- import "./PATH".')
            return m.group(0)
        name = ref.split('#', 1)[0]
        new = relative_ref(path, target)
        alias = '' if Path(new).name == name or rest.strip() != "." else f' as {name}'
        return f'<- import "{new}"{alias}{rest}'
    result, code_parts = [], []

    def rewrite(fragment):
        fragment = re.sub(r'\b([a-z][A-Za-z0-9_]*):([a-z][A-Za-z0-9_]*)\b', r'\1.\2', fragment)
        for pattern, replacement in REMOVED:
            fragment = pattern.sub(replacement, fragment)
        result.append(fragment)
        code_parts.append(fragment)

    start = 0
    for match in TOKEN.finditer(text):
        rewrite(text[start:match.start()])
        token = import_ref(match) if match['import_decl'] else match[0]
        result.append(token)
        code_parts.append(re.sub(r'[^\n]', ' ', token))
        start = match.end()
    rewrite(text[start:])
    text = ''.join(result)
    code = ''.join(code_parts)
    if re.search(r'\b(memberchk|dif|labeling)\b', code):
        notes.append(f'{path}: a removed name (memberchk, dif or labeling) has arguments the converter could not rewrite.')
    own = set(re.findall(r'^([a-z][A-Za-z0-9_]*)\b', code, flags=re.M))
    aliases = []
    for module in dict.fromkeys(imported):
        if module in PRELUDE:
            continue
        for name in sorted(std.get(module, ())):
            if name in own:
                continue
            if re.search(r'(?<![\w.])' + re.escape(name) + r'\b(?!\.[a-z])', code):
                aliases.append(f'{name} <- alias {module}.{name}.')
    if aliases:
        lines = text.splitlines(keepends=True)
        last = max(i for i, l in enumerate(lines) if re.match(r'\s*<-\s*import\s', l))
        text = ''.join(lines[:last + 1]) + '\n'.join(aliases) + '\n' + ''.join(lines[last + 1:])
    return text


def check(path, infera):
    result = subprocess.run([infera, 'check', '--json', str(path)], capture_output=True, text=True)
    try:
        return json.loads(result.stdout), ''
    except ValueError:
        return None, result.stderr.strip() or result.stdout.strip()


def fix_false(path, infera, notes):
    """Rewrite false only at goal positions reported by the checker."""
    report, err = check(path, infera)
    if report is None:
        notes.append(f'{path}: infera check failed:\n{err}')
        return False
    text = path.read_text()
    # The checker pinpoints individual goals in UTF-16 columns. A clause
    # can also contain the atom false as data, so never replace a whole line.
    lines = text.splitlines(keepends=True)
    positions = set()
    for diagnostic in report['diagnostics']:
        # The message names the predicate first, in backquotes since 3.0.0-beta.3.
        if (diagnostic['code'] == 'removed-name' and diagnostic['message'].lstrip('`').startswith('false/0')
                and Path(diagnostic['file']).resolve() == path.resolve()):
            start = diagnostic['range']['start']
            positions.add((start['line'], start['character']))
    for row, column in sorted(positions, reverse=True):
        line = lines[row]
        offset = len(line.encode('utf-16-le')[:column * 2].decode('utf-16-le'))
        if line.startswith('false', offset):
            lines[row] = line[:offset] + 'fail' + line[offset + 5:]
    new = ''.join(lines)
    if new != text:
        path.write_text(new)
        return True
    return False


def split_unsafe(path, infera, notes):
    """Rewrite `unsafe` by the reason check reports for each predicate."""
    report, err = check(path, infera)
    if report is None:
        notes.append(f'{path}: infera check failed, so unsafe was left as it is:\n{err}')
        return False
    facts = report.get('predicates', [])
    reasons = {}
    for fact in facts:
        if Path(fact['file']).resolve() == path.resolve():
            reasons.setdefault(fact['name'], set()).update(
                r for r in ('effects', 'recursion not proven total') if r in fact.get('unsafeReason', ''))
    lines = path.read_text().splitlines(keepends=True)
    changed = False
    for i, line in enumerate(lines):
        m = re.match(r'(\s*([a-z][A-Za-z0-9_.]*)\s*:\s*)(.*\bunsafe\b.*)$', line.rstrip('\n'))
        if not m or m.group(2) not in reasons:
            continue
        why = reasons[m.group(2)]
        words = []
        if 'effects' in why:
            words.append('unsafe')
        if 'recursion not proven total' in why and not re.search(r'\bpartial\b', m.group(3)):
            words.append('partial')
        if not words:
            continue  # check reports neither: leave it, check says it is unnecessary
        new = m.group(1) + re.sub(r'\bunsafe\b', ' '.join(words), m.group(3), count=1) + '\n'
        if new != line:
            lines[i] = new
            changed = True
    if changed:
        path.write_text(''.join(lines))
    return changed


def report_remaining(path, infera, notes):
    """Show outstanding errors with their original location and suggested fix."""
    report, err = check(path, infera)
    if report is None:
        notes.append(f'{path}: check failed: {err}')
        return
    for d in report.get('diagnostics', []):
        if d['severity'] == 'error':
            notes.append(f"{path}: {d['file']}:{d['range']['start']['line'] + 1}: {d['message']}")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('paths', nargs='+', type=Path)
    parser.add_argument('--infera', help='3.x executable (default: bundled binary, then PATH)')
    parser.add_argument('--dry-run', action='store_true', help='preview lexical changes without writing files or running the compiler')
    args = parser.parse_args()
    if not args.dry_run:
        # Resolve the archive or keg before PATH, which may still contain 2.7.
        if not args.infera:
            bundled = [ROOT / 'infera']
            if ROOT.parent.name == 'share':
                bundled.append(ROOT.parent.parent / 'bin/infera')
            args.infera = next((p for p in bundled if p.is_file()), shutil.which('infera'))
        if not args.infera:
            parser.error('Pass --infera PATH to an Infera 3.x executable. No files changed.')
        try:
            version = subprocess.check_output([args.infera, '--version'], text=True, timeout=10)
        except (OSError, subprocess.SubprocessError) as error:
            parser.error(f'Cannot run {args.infera}: {error}. No files changed.')
        if not re.fullmatch(r'infera 3\.\d+\.\d+', version.strip()):
            parser.error('Pass --infera PATH to an Infera 3.x executable. No files changed.')
    files = []
    for p in args.paths:
        files += sorted(p.rglob('*.nprolog')) + sorted(p.rglob('*.infera')) if p.is_dir() else [p]
    std = std_names()
    notes, changed = [], []
    converted = []
    collisions = {p.with_suffix('.infera') for p in files if p.suffix == '.nprolog' and p.with_suffix('.infera').exists()}
    for path in dict.fromkeys(files):
        if path in collisions:
            continue
        text = path.read_text()
        if path.suffix == '.nprolog':
            new = path.with_suffix('.infera')
            if new.exists():
                notes.append(f'{path}: {new.name} exists too; rename one by hand.')
                continue
            if not args.dry_run:
                path.rename(new)
            changed.append(f'{path} -> {new.name}')
            path = new
        converted.append(path)
        out = convert_text(path, text, std, notes)
        if out != text:
            changed.append(str(path))
            if not args.dry_run:
                path.write_text(out)
    if not args.dry_run:
        for path in converted:
            if path.exists() and fix_false(path, args.infera, notes):
                changed.append(f'{path} (false as a goal is now fail)')
            if path.exists() and split_unsafe(path, args.infera, notes):
                changed.append(f'{path} (unsafe split into partial and unsafe)')
        for path in converted:
            report_remaining(path, args.infera, notes)
    for line in dict.fromkeys(changed):
        print('changed:', line)
    for note in notes:
        print('check by hand:', note)
    return 0


if __name__ == '__main__':
    sys.exit(main())
