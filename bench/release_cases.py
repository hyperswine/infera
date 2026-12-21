"""Reconstruct the November 10 workload shapes for same-runner comparisons.

The original generators were external. Keep these sources and witnesses in
the repository so subsequent releases can use identical programs.
"""
from pathlib import Path

TAK = """
tak X Y Z Z <- X <= Y.
tak X Y Z R <- X > Y, A is X - 1, B is Y - 1, C is Z - 1,
  tak A Y Z P, tak B Z X Q, tak C X Y S, tak P Q S R.
"""
DERIV = """
tsize X 1 <- is_int X.
tsize x 1.
tsize (neg E) N <- tsize E A, N is A + 1.
tsize (ex E) N <- tsize E A, N is A + 1.
tsize (ln E) N <- tsize E A, N is A + 1.
""" + ''.join(f'tsize ({op} X Y) N <- tsize X A, tsize Y B, N is A + B + 1.\n'
              for op in ['add', 'sub', 'times', 'quo', 'pw']) + """
derive P Q R S <- expr1 A, d A x P, expr2 B, d B x Q, expr3 C, d C x R, expr4 D, d D x S.
nodes N <- derive P Q R S, tsize P A, tsize Q B, tsize R C, tsize S D, N is A+B+C+D.
keep 0 A A.
keep K A N <- K > 0, once (derive (add _ _) (quo _ _) (add _ _) (quo _ _)),
  B is A + 1, M is K - 1, keep M B N.
consume 0 A A.
consume K A N <- K > 0, once (nodes I), B is A + I, M is K - 1, consume M B N.
"""
DYNAMIC = """
fact : dynamic.
fill : unsafe.
fill 0.
fill N <- N > 0, assert (fact N), M is N - 1, fill M.
collect : unsafe.
collect R <- fill 100000, findall X (fact X) L, sum_list L R.
"""
FIND = """
btw I N I <- I <= N.
btw I N X <- I < N, J is I + 1, btw J N X.
collect R <- findall X (btw 1 50000 X) L, sum_list L R.
"""
INDEX = """
look 0 A A.
look I A R <- I > 0, k I Y, B is A + Y, J is I - 1, look J B R.
rounds 0 A A.
rounds N A R <- N > 0, look 2000 A B, M is N - 1, rounds M B R.
""" + ''.join(f'k {i} {i}.\n' for i in range(1, 2001))


def cases():
    base = Path(__file__).with_name('bench.infera').read_text()
    for name, extra, goal, answer in [
        ('hello', '', 'R = hello', 'hello'),
        ('nrev30k', '', 'bench_nrev 30000, R = 30', 30),
        ('tak24', TAK, 'tak 24 16 8 R', 9),
        ('fib27', '', 'fib 27 R', 196418),
        ('queens9', 'countq R <- findall Q (queens 9 Q) L, len L R.', 'countq R', 352),
        ('primes20k', '', 'primes 20000 R', 2262),
        ('zebra300', '', 'bench_zebra 300 R', 'japanese'),
        ('derivr', DERIV, 'bench_deriv 30000, nodes R', 377),
        ('derivrkeep', DERIV, 'keep 30000 0 R', 30000),
        ('derivracc2', DERIV, 'consume 30000 0 R', 11310000),
        ('assertz', DYNAMIC, 'collect R', 5000050000),
        ('findall', FIND, 'collect R', 1250025000),
        ('index', INDEX, 'rounds 20 0 R', 40020000),
    ]:
        common = '<- notable.\n' if name in ('hello', 'assertz', 'findall', 'index', 'tak24') else base
        yield name, common + '\n' + extra + '\n> once (' + goal + ')?\n', str(answer)
