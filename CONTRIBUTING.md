# Contributing to Infera

Open an issue before proposing a change to the language, compiler, CLI or standard modules. Include a small program, expected answers and the observed output. For a performance problem, include the input size, platform and a reproducible timing command.

Build with GHC 9.8.2 and Cabal. The compiler and editor live in this repository.

```sh
cabal build all --enable-tests --enable-benchmarks --enable-optimization=2
cabal test all --enable-optimization=2
binary="$(cabal list-bin exe:infera --enable-optimization=2)"
python3 test/cli.py "$binary"
python3 scripts/reference.py "$binary"
npm ci --prefix lsp
INFERA_BIN="$binary" npm test --prefix lsp
```

Add a reproducer for a bug. For evaluator changes, compare ordered answers, residual constraints, errors and exhaustion on Core and the reference interpreter. Preserve any failing generated seed and reduced program. For tooling changes, test both saved and unsaved modules.

The [3.0 reference](docs/REFERENCE.md) defines the compatibility contract. Update it and the [changelog](CHANGELOG.md) for additions. Run `python3 scripts/reference.py "$binary" --write` to regenerate command help and the website reference. Review the generated diff before opening a pull request. Describe any performance or compatibility impact and report the tests you ran.
