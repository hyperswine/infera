"""Exercise the installed converter on an isolated copy of the v2.7.0 examples."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile


def convert(root, directory, *args):
    return subprocess.check_output(
        [sys.executable, root / 'scripts/convert-to-3.py', '--infera', root / 'infera',
         *args, directory], cwd=directory, text=True, timeout=300)


def main():
    root = Path(sys.argv[1]).resolve()
    with tempfile.TemporaryDirectory() as temp:
        work = Path(temp).resolve()
        old = work / 'sample.nprolog'
        original = 's "a:b memberchk X Y". # m:note\np <- false.\n'
        old.write_text(original)
        missing = work / 'missing.nprolog'
        missing.write_text('<- import "lib#123".\n')
        preview = convert(root, work, '--dry-run')
        assert 'lib#123' in preview and 'check by hand' in preview, preview
        assert old.read_text() == original and not old.with_suffix('.infera').exists()
        missing.unlink()
        convert(root, work)
        actual = old.with_suffix('.infera').read_text()
        assert actual == original.replace('false.', 'fail.'), actual

    with tempfile.TemporaryDirectory() as temp:
        work = Path(temp).resolve()
        snapshot = subprocess.check_output(['git', 'archive', 'v2.7.0', 'examples', 'infera.conf'])
        subprocess.run(['tar', '-xf', '-', '-C', work], input=snapshot, check=True)
        examples = work / 'examples'
        paths = sorted(p.with_suffix('.infera') for p in examples.glob('*.nprolog'))
        assert len(paths) == 53, len(paths)
        report = convert(root, examples)
        manual = []
        for path in paths:
            assert path.is_file() and not path.with_suffix('.nprolog').exists()
            result = subprocess.run([root / 'infera', 'check', '--json', path],
                                    capture_output=True, text=True, timeout=30, cwd=work)
            assert result.returncode in (0, 1), (path, result.stderr)
            errors = [d for d in json.loads(result.stdout)['diagnostics'] if d['severity'] == 'error']
            if errors:
                assert f'check by hand: {path}:' in report, (path, errors)
                manual.append(path.name)
        print(f'2.7 migration: {len(paths) - len(manual)} clean, {len(manual)} require review', manual)
        assert 'facts2.infera' not in manual
        assert '"./facts"' in (examples / 'facts2.infera').read_text()
        assert 'facts.factorial' in (examples / 'facts2.infera').read_text()


if __name__ == '__main__':
    main()
