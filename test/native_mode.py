"""Environment for a test run with the native-code engine on or off.

By default a predicate is compiled at its 64th call, which small test programs
rarely reach: their "JIT on" runs would test the interpreter a second time.
Suites that compare answers therefore compile at the first call. Suites that
measure time or memory keep the default, so the switch at call 64 is tested
there. An INFERA_JIT_THRESHOLD set by the caller wins.
"""
import os


def jit_env(jit, **extra):
    env = dict(os.environ, INFERA_JIT=str(jit), **extra)
    if str(jit) != "0":
        env.setdefault("INFERA_JIT_THRESHOLD", "1")
    return env
