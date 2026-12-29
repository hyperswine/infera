"""Verify a release archive from a relocated directory without the checkout."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


def main():
    archive = Path(sys.argv[1]).resolve()
    expected, filename = Path(str(archive) + '.sha256').read_text().split()
    assert filename == archive.name and hashlib.sha256(archive.read_bytes()).hexdigest() == expected
    revision = subprocess.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip()
    tests = Path(__file__).resolve().parent
    with tempfile.TemporaryDirectory() as temp:
        work = Path(temp).resolve()
        subprocess.run(['tar', '-xzf', archive, '-C', work], check=True)
        root = (work / archive.name.removesuffix('.tar.gz')).rename(work / 'Infera install')
        binary = root / 'infera'
        meta = json.loads((root / 'release.json').read_text())
        assert meta['revision'] == revision
        env = dict(os.environ, HOME=str(work), XDG_STATE_HOME=str(work / 'state'), GHCRTS='-N1')
        assert subprocess.check_output([binary, '--version'], env=env, cwd=work, text=True).strip() == 'infera ' + meta['version']
        for item in ['CHANGELOG.md', 'LICENSE', 'std/list.infera', 'scripts/convert-to-3.py', 'docs/REFERENCE.md', 'docs/LIBRARY.md']:
            assert (root / item).is_file(), item

        # The same CLI tests now resolve the example programs inside this archive.
        (root / 'test/fixtures').mkdir(parents=True)
        shutil.copy(tests / 'fixtures/invalid-declarations.infera', root / 'test/fixtures')
        shutil.copy(tests / 'native_mode.py', root / 'test')
        for suite in ['cli.py', 'example_programs.py', 'general_purpose.py']:
            driver = shutil.copy(tests / suite, root / 'test')
            subprocess.run([sys.executable, driver, binary], cwd=work, env=env, check=True, timeout=900)

        for name, witness in [('jumpman', 'shortest: '), ('breadboard', 'ok: every net is joined and no two nets touch')]:
            result = subprocess.check_output([binary, 'run', root / 'examples' / (name + '.infera')],
                                             cwd=work, env=env, text=True, timeout=180)
            assert witness in result, (name, result[:200])
        project = work / 'original'
        project.mkdir()
        for name in ['facts', 'facts2']:
            shutil.copy(root / 'examples' / (name + '.infera'), project)
        subprocess.run(['git', 'init', '-q'], cwd=project, env=env, check=True)
        subprocess.run(['git', 'add', '.'], cwd=project, env=env, check=True)
        subprocess.run(['git', '-c', 'user.name=Test', '-c', 'user.email=test@example.invalid',
                        'commit', '-qm', 'Portable example'], cwd=project, env=env, check=True)
        clone = work / 'clone'
        subprocess.run(['git', 'clone', '-q', project, clone], cwd=work, env=env, check=True)
        moved = project.rename(work / 'relocated')
        for folder in [clone, moved]:
            result = subprocess.check_output([binary, 'query', folder / 'facts2.infera', 'facts.factorial 4 R'],
                                             cwd=work, env=env, text=True)
            assert result == 'R = 24\n', result
        if '--migration' in sys.argv:
            subprocess.run([sys.executable, tests / 'migration.py', root], env=env, check=True)
        print('Verified installed archive', archive.name, revision)


if __name__ == '__main__':
    main()
