#!/usr/bin/env python3
"""Independent standard-library, effects, handle and attribute acceptance."""
import argparse, ast, itertools, json, os, random, re, socket, subprocess, tempfile, time
from pathlib import Path

from native_mode import jit_env
ROOT = Path(__file__).resolve().parents[1]

def require(ok, detail):
    if not ok: raise AssertionError(detail)

class Tests:
    def __init__(self, binary, directory, env):
        self.binary, self.dir, self.env = binary, directory, env
        self.n = 0
    def execute(self, source, *args, code=0, stdin='', run=True, timeout=15):
        self.n += 1
        p = self.dir / f'test{self.n}.infera'; p.write_text(source)
        result = subprocess.run([str(self.binary), 'run' if run else 'query', str(p), *args],
                                input=stdin, text=True, capture_output=True,
                                cwd=self.dir, env=self.env, timeout=timeout)
        require(result.returncode == code, (source,result.returncode,result.stdout,result.stderr))
        return result
    def pure(self, source, goal, expected):
        p = self.execute(source+'\nprobe Result <- '+goal+'.\n> probe Result?\n',run=False)
        require('Error:' not in p.stdout and 'Error:' not in p.stderr, p)
        lines = re.findall(r'^Result = (.+)$', p.stdout,re.M)
        require(lines == [expected], (goal,expected,p.stdout))
    def check(self, source, error=False):
        self.n += 1; p=self.dir/f'check{self.n}.infera';p.write_text(source)
        result=subprocess.run([str(self.binary),'check','--json',str(p)],text=True,capture_output=True,cwd=self.dir,env=self.env)
        rows=json.loads(result.stdout)['diagnostics']
        require(any(x['severity']=='error' for x in rows)==error,(source,rows))
    def main(self, body, extra=''):
        return 'main : io.\nmain _ -> '+body+'.\n'+extra


def library(t):
    rng=random.Random(2461)
    for _ in range(30):
        xs=[rng.randrange(-10,11) for _ in range(rng.randrange(0,15))]
        literal=json.dumps(xs)
        t.pure('',f'reverse {literal} Result',str(xs[::-1]))
        t.pure('',f'msort {literal} Result',str(sorted(xs)))
        t.pure('',f'sort {literal} Result',str(sorted(set(xs))))
        t.pure('',f'sum_list {literal} Result',str(sum(xs)))
        t.pure('',f'findall N (nth0 N {literal} _) Result',str(list(range(len(xs)))))
    t.pure('','length Result 4, Result = [a,b,c,d]','[a, b, c, d]')
    t.pure('member x [x].','findall X (member X [a,b]) Result','[]')
    t.pure('<- noprelude.\np a.','findall H (clause H true) Result','[p a]')
    t.pure('odd N <- R is N % 2, R = 1.','partition odd [1,2,3,4] A B, Result = [A,B]','[[1, 3], [2, 4]]')
    t.pure('add X A B <- B is X + A.','foldl add [1,2,3] 0 Result','6')
    choices = 'pick X _ X.\npick _ A A.'
    t.pure(choices, 'findall R (foldl pick [1,2] 0 R) Result', '[2, 1, 2, 0]')
    t.pure(choices, 'foldl pick [] A B, A == B, Result = yes', 'yes')
    t.pure(choices, 'findall R (foldl pick [1|bad] 0 R) Result', '[]')
    t.pure('foldl _ _ _ shadow.\nadd X A B <- B is X + A.',
           'foldl add [1,2] 0 Result', 'shadow')
    t.pure(choices + '\nrun F L A R <- foldl F L A R.',
           'findall R (run pick [1,2] 0 R) Dynamic, '
           'findall R (foldl pick [1,2] 0 R) Static, Static == Dynamic, Result = ok', 'ok')
    t.pure('plus K X A B <- B is A + X + K.',
           'foldl (plus 10) [1,2] 0 Result', '23')
    t.pure('first : unsafe.\nprobe : unsafe.\nfirst X _ X <- !.\nfirst _ A A.',
           'findall R (member S [0,1], foldl first [2] S R) Result', '[2, 2]')
    t.pure('dup : table.\ndup X _ X.\ndup X _ X.',
           'findall R (foldl dup [a] z R) Result', '[a]')
    t.pure('keep X _ X.', 'foldl keep [A,B] z R, R == B, var A, Result = ok', 'ok')
    t.pure('p a 2.\np b 1.\np a 1.\np a 2.', 'findall (pair K B) (bagof X (p K X) B) Result','[pair a [2, 1, 2], pair b [1]]')
    t.pure('p a 2.\np b 1.\np a 1.\np a 2.', 'setof X (K ^ (p K X)) Result','[1, 2]')
    t.pure('p K K.\np K (box K).', 'bagof T (p K T) [A,box B], A == B, Result = yes', 'yes')
    t.pure('','aggregate_all count (between 1 8 _) Result','8')
    t.pure('','keysort [pair b 0,pair a 1,pair a 2] Result','[pair a 1, pair a 2, pair b 0]')
    assoc='<- import "std/assoc".\nlist_to_assoc <- alias assoc.list_to_assoc.\n'
    for _ in range(20):
        pairs=[(rng.randrange(10),rng.randrange(50)) for _ in range(20)]
        src='['+','.join(f'pair {k} {v}' for k,v in pairs)+']'
        want='['+', '.join(f'pair {k} {v}' for k,v in sorted(dict(pairs).items()))+']'
        t.pure(assoc,f'list_to_assoc {src} A, assoc.assoc_to_list A Result',want)
    # del_assoc and map_assoc against a dictionary. `sound` checks the tree
    # itself: each node's recorded height is right and its two sides differ
    # by at most one, which a delete must restore on its way back up.
    sound=assoc+('sound empty 0.\n'
        'sound (node _ _ H A B) H <- sound A HA, sound B HB, D is HA - HB, D >= 0 - 1, D <= 1,\n'
        '  (HA >= HB -> H is HA + 1 ; H is HB + 1).\n'
        'drop [] A A.\n'
        'drop [K | Ks] A B <- (assoc.del_assoc K A _ C -> true ; C = A), sound C _, drop Ks C B.\n'
        'twice V W <- W is 2 * V.\n')
    for _ in range(20):
        model={rng.randrange(60):rng.randrange(50) for _ in range(rng.randrange(1,50))}
        src='['+','.join(f'pair {k} {v}' for k,v in model.items())+']'
        gone=[rng.randrange(60) for _ in range(rng.randrange(1,40))]
        left={k:v for k,v in model.items() if k not in gone}
        want='['+', '.join(f'pair {k} {2*v}' for k,v in sorted(left.items()))+']'
        t.pure(sound,f'list_to_assoc {src} A, drop {gone} A B, assoc.map_assoc twice B C, sound C _, assoc.assoc_to_list C Result',want)
    t.pure(assoc,'list_to_assoc [pair 1 a,pair 2 b] A, assoc.del_assoc 2 A V B, assoc.assoc_to_list A Old, assoc.assoc_to_list B New, Result = got V Old New','got b [pair 1 a, pair 2 b] [pair 1 a]')
    t.pure(assoc,'list_to_assoc [pair 1 a] A, (assoc.del_assoc 2 A _ _ -> Result = found ; Result = none)','none')
    # std/set against Python sets. Integers sort the same way in both.
    sets='<- import "std/set".\ndrop [] S S.\ndrop [X | Xs] S T <- (set.del_set X S U -> true ; U = S), drop Xs U T.\n'
    shown=lambda xs:'['+', '.join(str(x) for x in sorted(xs))+']'
    for _ in range(20):
        a=[rng.randrange(40) for _ in range(rng.randrange(0,30))]
        b=[rng.randrange(40) for _ in range(rng.randrange(0,30))]
        gone=[rng.randrange(40) for _ in range(rng.randrange(0,20))]
        A,B=set(a),set(b)
        t.pure(sets,f'set.list_to_set {a} A, set.list_to_set {b} B, set.set_union A B U, set.set_intersection A B I, '
               'set.set_difference A B D, set.set_to_list U Us, set.set_to_list I Is, set.set_to_list D Ds, set.set_size U N, '
               '(set.set_subset I A -> In = yes ; In = no), (set.set_subset A B -> Sub = yes ; Sub = no), Result = got Us Is Ds N In Sub',
               f'got {shown(A|B)} {shown(A&B)} {shown(A-B)} {len(A|B)} yes {"yes" if A<=B else "no"}')
        probe=rng.randrange(40)
        t.pure(sets,f'set.list_to_set {a} A, drop {gone} A B, set.put_set {probe} B C, set.set_to_list C L, '
               f'(set.in_set {probe} B -> Was = yes ; Was = no), Result = got L Was',
               f'got {shown((A-set(gone))|{probe})} {"yes" if probe in A-set(gone) else "no"}')
    # An element that is not ground is matched against every element, as member would.
    t.pure(sets,'set.list_to_set [edge a 1, node c, edge b 2] S, findall Y (set.in_set (edge _ Y) S) Ys, findall X (set.in_set X S) Xs, length Xs N, Result = got Ys N','got [1, 2] 3')
    t.pure(sets,'set.empty_set E, (set.in_set a E -> A = yes ; A = no), (set.del_set a E _ -> B = yes ; B = no), set.put_set a E S, set.put_set a S T, set.set_size T N, set.set_size E M, Result = got A B N M','got no no 1 0')
    # std/queue against a Python list: a random run of pushes, pushes of
    # several and pops, where a pop of an empty queue must fail.
    queues=('<- import "std/queue".\nrun [] Q Q [].\n'
        'run [push X | Ops] Q R Out <- queue.push_queue X Q S, run Ops S R Out.\n'
        'run [all Xs | Ops] Q R Out <- queue.push_all_queue Xs Q S, run Ops S R Out.\n'
        'run [pop | Ops] Q R [X | Out] <- (queue.pop_queue Q Y S -> X = Y ; X = none, S = Q), run Ops S R Out.\n')
    for _ in range(20):
        model,ops,out,n=[],[],[],0
        for _ in range(rng.randrange(1,60)):
            kind=rng.randrange(5)
            if kind<2:
                n+=1; model.append(n); ops.append(f'push {n}')
            elif kind==2:
                xs=list(range(n+1,n+1+rng.randrange(4))); n+=len(xs); model+=xs; ops.append(f'all {xs}')
            else:
                out.append(str(model.pop(0)) if model else 'none'); ops.append('pop')
        t.pure(queues,f'queue.empty_queue E, run [{", ".join(ops)}] E Q Out, queue.queue_to_list Q L, queue.queue_size Q N, '
               '(queue.empty_queue Q -> Empty = yes ; Empty = no), Result = got Out L N Empty',
               f'got [{", ".join(out)}] {model} {len(model)} {"no" if model else "yes"}')
    t.pure(queues,'queue.list_to_queue [a, b] Q, queue.push_queue c Q R, queue.pop_queue R X S, queue.queue_to_list Q Old, queue.queue_to_list S New, Result = got X Old New','got a [a, b] [b, c]')
    t.pure('<- import "std/str".','str.split "a::b::" "::" Result','["a", "b", ""]')
    t.pure('<- import "std/str".','str.join ["a","b","c"] "," Result','"a,b,c"')
    t.pure('<- import "std/str".','str.trim " \t abc \n" Result','"abc"')
    t.n+=1
    shown=subprocess.run([str(t.binary),'repl'],input=':sig seq\n:sig str_concat\n:sig copy_term_nat\n:quit\n',text=True,capture_output=True,cwd=t.dir,env=t.env)
    require(all(name+' :' in shown.stdout for name in ['seq','str_concat','copy_term_nat']),shown)
    t.check('bad Bag <- bagof X (write X) Bag.\n', True)
    t.check('bad Bag <- setof X (Y ^ (missing X Y)) Bag.\n', True)
    for name in ['list','order','aggregate','assoc','set','queue','str','dcg','io','net','os','coroutine']:
        t.check(f'<- import "std/{name}".\n')

def attributes(t):
    # A dynamically constructed name must still trigger the safe interpreter
    # fallback even if no hook or attribute builtin was spelled in the source.
    t.pure('', 'str_concat "put_" "attr" S, str_atom S F, call F X missing_module yes, Result = yes', 'yes')
    src='<- import "std/coroutine".\nfreeze <- alias coroutine.freeze.\nwhen <- alias coroutine.when.\n'
    t.pure(src,'freeze X (is Y 7), X = ready, Result = [X,Y]','[ready, 7]')
    t.pure(src,'findall [X,Y] (X != Y, member X [0,1], member Y [0,1]) Result','[[0, 1], [1, 0]]')
    t.pure(src,'when (ground (pair X Y)) (is Z 7), X = a, Y = b, Result = Z','7')
    t.pure(src,'freeze X (is Y 1), (X = a, fail ; X = b), Result = [X,Y]','[b, 1]')
    demo=src+'demo.attr_unify_hook V Other <- (var Other -> put_attr Other demo V ; V = Other).\n'
    t.pure(demo,'put_attr X demo a, copy_term (box X X) (box Y Y), get_attr Y demo a, Y = a, var X, Result = yes','yes')
    t.pure(demo,'put_attr X demo a, copy_term_nat X Y, not (get_attr Y demo _), Result = yes','yes')
    t.pure(demo,'put_attr X demo a, (del_attr X demo, fail ; get_attr X demo a), Result = yes','yes')
    t.pure(src,'freeze X (is N 1), when (ground (pair X Y)) (is M 2), X = a, Y = b, Result = [N,M]','[1, 2]')
    dpll=(ROOT/'examples/dpll.infera').read_text().split('\n> ')[0]
    rng=random.Random(917)
    for _ in range(30):
        n=3; clauses=[[(rng.randrange(n),rng.randrange(2)) for _ in range(rng.randrange(0,4))] for _ in range(rng.randrange(0,6))]
        names=['X','Y','Z']
        formula='['+','.join('['+','.join(f'lit {names[v]} {pol}' for v,pol in c)+']' for c in clauses)+']'
        want=[list(bits) for bits in itertools.product([0,1],repeat=n) if all(any(bits[v]==pol for v,pol in c) for c in clauses)]
        t.pure(dpll,f'findall [X,Y,Z] (sat {formula} [X,Y,Z]) Result',str(want))

def effects(t):
    t.execute(t.main('say "hello\\n"'),code=0)
    t.execute(t.main('{ fail }'),code=1)
    p=t.execute(t.main('{ X is 1 / 0 }'),code=2);require("Fault: I can't divide by zero." in p.stderr,p)
    t.execute(t.main('halt 7'),code=7)
    # Inline queries are never executed by infera run.
    p=t.execute(t.main('say "only-main\\n"')+'\n> write "inline"?');require(p.stdout=='only-main\n',p)
    t.check('main : io.\nmain A W0 W <- open (string "") read R W0 W1, close R W0 W.\n',True)
    t.check('bad X Y Z <- open (file "x") read X Y Z.\n',True)
    t.check('main : io.\nmain _ -> { findall X (open (file "x") read X A B) _ }.\n',True)
    p=t.execute(t.main('{ member X [a,b] }, say (fmt "~w" [X])'),code=2);require("I can't backtrack across an effect" in p.stderr,p)
    p=t.execute(t.main('say "before\\n", { member X [a,b] }'),code=2);require("I can't backtrack across an effect" in p.stderr,p)
    p=t.execute(t.main('open (string "abc") read (ok H), close H, close H'),code=2);require('closed' in p.stderr,p)
    p=t.execute(t.main('open (file "missing-unique-file") read R, say (fmt "~w" [R])'));require('err enoent' in p.stdout,p)
    body='open (string Text) write (ok H), say_to H "αβ", close H, open (string Text) read (ok R), read_chars R 2 Chars, close R, { Chars = ok Value }, say Value'
    p=t.execute(t.main(body));require(p.stdout=='αβ',p)
    # On-demand parsing returns without waiting for EOF and retains read-ahead.
    extra='one C -> [C].\n'
    p=t.execute(t.main('open (string "ab\\ncd") read (ok H), phrase_from H (one C), read_line H R, say (fmt "~w ~w" [C,R]), close H',extra))
    require(p.stdout=="'a' ok \"b\"",p)
    target=t.dir/'out.txt'
    p=t.execute(t.main(f'open (file {json.dumps(str(target))}) write (ok H), say_to H "saved", close H'))
    require(target.read_text()=='saved',p)
    wc=ROOT/'examples/wc.infera'
    text='one two\nthree λ\nlast'
    target.write_text(text)
    p=subprocess.run([str(t.binary),'run',str(wc),str(target)],text=True,capture_output=True,cwd=t.dir,env=t.env)
    require(p.returncode==0 and p.stdout==f'{text.count(chr(10))} {len(text.split())} {len(text)}\n',p)
    p=t.execute(t.main('open (string "ab\\n") read (ok H), phrase_from H prefix, read_line H R, say (fmt "~w" [R]), close H', 'prefix -> "a", ("x" -> [] ; []).\n'))
    require(p.stdout=='ok "b"',p)
    t.execute(t.main('open (string "a") read (ok H), phrase_from H wanted, close H','wanted -> "z".\n'),code=1)
    root=t.dir/'managed-dir'; a=root/'a'; b=root/'b'
    body=f'make_dir {json.dumps(str(root))} ok, open (file {json.dumps(str(a))}) (binary write) (ok H), write_bytes H [0,255,10,128] ok, close H, rename {json.dumps(str(a))} {json.dumps(str(b))} ok, stat {json.dumps(str(b))} (ok (stat file 4)), list_dir {json.dumps(str(root))} (ok Names), open (file {json.dumps(str(b))}) (binary read) (ok R), read_bytes R 4 (ok Bs), close R, remove {json.dumps(str(b))} ok, say (fmt "~w ~w" [Names,Bs])'
    p=t.execute(t.main(body));require(p.stdout=='["b"] [0, 255, 10, 128]',p)
    p=t.execute(t.main('now T, monotonic A, sleep 1, monotonic B, { B >= A, T > 0 }, getenv "INFERA_MISSING_ENV_TEST" Missing, say (fmt "~w" [Missing])'))
    require(p.stdout=='err enoent',p)
    p=t.execute('> say "inline\\n"?\n',run=False,code=2);require('queries are pure' in p.stderr,p)
    for name,stdin,stdout,stderr in [
        ('lisp','(plus 2 (times 3 4))\n','14\n',''),
        ('log_report','','sum: 6\n','visiting 1\nvisiting 2\nvisiting 3\n'),
        ('wc','one two\nlast', '1 3 12\n','')]:
        t.n+=1
        p=subprocess.run([str(t.binary),'run',str(ROOT/'examples'/(name+'.infera'))],input=stdin,text=True,capture_output=True,cwd=t.dir,env=t.env,timeout=10)
        require(p.returncode==0 and p.stdout==stdout and p.stderr==stderr,p)
    # Pure random state is reproducible.
    t.pure('<- import "std/os".','os.random 1 S Result','1015568748')


def texts(t):
    # A handle on a string reads and writes at one position, like a file.
    show='say (fmt "~w" [[A, B, C]])'
    p=t.execute(t.main('open (string "abcdef\\ngh") update (ok H), read_chars H 2 A, write H "XY" ok, read_line H B, read_line H C, close H, '+show))
    require(p.stdout=='[ok "ab", ok "ef", ok "gh"]',p)
    p=t.execute(t.main('open (string "abc") append (ok H), read_line H A, write H "d" ok, read_bytes H 1 B, { C = none }, close H, '+show))
    require(p.stdout=='[eof, eof, none]',p)
    p=t.execute(t.main('open (string "a\\n\\nb") read (ok H), read_line H A, read_line H B, read_bytes H 5 C, close H, '+show))
    require(p.stdout=='[ok "a", ok "", ok [98]]',p)
    p=t.execute(t.main('open (string Text) write (ok H), write H "one\\n" ok, read_line H A, write_bytes H [50, 10] B, say_to H "", say_to H (wr 3), close H, { C = Text }, '+show))
    require(p.stdout=='[eof, ok, "one\\n2\\n3"]',p)


def io_calls(t):
    # An io clause head or the result of an effect can bind a frozen
    # variable, and its goal then runs before anything else does.
    co='<- import "std/coroutine" as co.\n'
    clauses='set : io.\nset 5 -> [].\nset 6 -> [].\n'
    show='say (fmt "~w" [Y])'
    p=t.execute(co+t.main('{ co.freeze X (Y = woken) }, set X, '+show,clauses));require(p.stdout=='woken',p)
    p=t.execute(co+t.main('{ co.freeze X (Y = woken) }, open (file "missing-unique-file") read X, '+show));require(p.stdout=='woken',p)
    p=t.execute(co+'seen : dynamic.\n'+t.main('{ co.freeze X (Y = woken) }, set X, '+show,clauses));require(p.stdout=='woken',p)
    # A goal that fails rejects the clause that woke it, so the next is tried.
    p=t.execute(co+t.main('{ co.freeze X (X > 5) }, set X, say (fmt "~d" [X])',clauses));require(p.stdout=='6',p)
    t.execute(co+t.main('{ co.freeze X fail }, set X',clauses),code=1)
    # Variables made while a constraint is pending stay apart from the ones
    # the next io clause brings.
    source=t.main('{ X in 1..9, length L 3 }, both hello world L, { X = 2, L = [a,b,c] }, say (fmt "~w ~w" [L,X])',
                  'both : io.\nboth A B L -> { C = A, D = B, length L N }, say (fmt "~w ~w ~d " [C,D,N]).\n')
    p=t.execute(source);require(p.stdout=='hello world 3 [a, b, c] 2',p)
    # A grammar can match without binding its variables. They stay unbound,
    # and two that it made equal stay equal.
    source=t.main('open (string "abc") read (ok H), phrase_from H (first X Y Z), { X = 1, Z = 3 }, say (fmt "~d~d~d" [X,Y,Z]), close H',
                  'first A A _ -> "a".\n')
    p=t.execute(source,timeout=5);require(p.stdout=='113',p)
    # A table holds for the facts it was made from. The next goal can find
    # other facts.
    source=t.main('{ assert (seen 1), count A }, say (wr A), { assert (seen 2), count B }, say (wr B)',
                  'seen : dynamic.\ncount : table.\ncount N <- findall X (seen X) Xs, length Xs N.\n')
    p=t.execute(source);require(p.stdout=='12',p)
    # A fault shows the goal with the values of its variables, except a value
    # too long to read.
    source=t.main('{ numlist 1 200 L, X = pair 1 "a" }, both X L, { fail }','both : io.\nboth _ _ -> now _.\n')
    p=t.execute(source,code=2);require('\nGoal: both (pair 1 "a") _' in p.stderr and '199' not in p.stderr,p)


def carried(t):
    # A goal gets a large value from before an effect by its address. Its
    # contracts have to accept what they accept in a goal that spells it out.
    program='''<- notable.
main : io.
first : det (int: <=) (any: =>).
first : semidet (any: =>) (list str: <=).
first X [X | _].
total : det (list int: <=) (int: =>).
total [] 0.
total [X | Xs] S <- total Xs T, S is X + T.
copy X X.
line X -> wr X, "\\n".
'''
    names='['+', '.join(['"a"']*20)+']'
    # Which declaration holds depends on what is known of the arguments.
    p=t.execute(program+f'main _ -> {{ copy Names {names} }}, now _, {{ first X Names }}, say (line X).\n');require(p.stdout=='a\n',p)
    # Arithmetic in an argument of a numeric sort is evaluated.
    for bind in ('L = [1 + 2 | Ns]','copy L [1 + 2 | Ns]'):
        p=t.execute(program+f'main _ -> {{ numlist 1 30 Ns }}, now _, {{ {bind} }}, now _, {{ total L T }}, say (line T).\n');require(p.stdout=='468\n',p)
    p=t.execute(program+'main _ -> { numlist 1 30 Ns }, now _, { copy L [a | Ns] }, now _, { total L T }, say (line T).\n',code=2)
    require(p.stderr.startswith('Fault: I expected a value of sort `list int` for argument 1 of `total/2`, but I found `[a, 1, 2'),p)


def network(t):
    # Real loopback, including two simultaneously connected clients for wait.
    p=subprocess.Popen([str(t.binary),'run',str(ROOT/'examples/http_hello.infera'),'0'],text=True,stdout=subprocess.PIPE,stderr=subprocess.PIPE,cwd=t.dir,env=t.env)
    try:
        line=p.stdout.readline(); match=re.search(r'(\d+)\s*$',line.strip());require(match is not None,line)
        with socket.create_connection(('127.0.0.1',int(match.group(1))),timeout=5) as s:
            s.sendall(b'GET / HTTP/1.1\r\nHost: localhost\r\n\r\n')
            data=b''
            while True:
                chunk=s.recv(4096)
                if not chunk:break
                data+=chunk
        require(data.endswith(b'hello\n') and b'200 OK' in data,data)
        require(p.wait(timeout=5)==0,p.stderr.read())
    finally:
        if p.poll() is None:p.kill();p.wait()
    p=subprocess.Popen([str(t.binary),'run',str(ROOT/'examples/chat.infera'),'0'],text=True,stdout=subprocess.PIPE,stderr=subprocess.PIPE,cwd=t.dir,env=t.env)
    try:
        line=p.stdout.readline();port=int(re.search(r'(\d+)\s*$',line.strip()).group(1))
        with socket.create_connection(('127.0.0.1',port),timeout=5) as a, socket.create_connection(('127.0.0.1',port),timeout=5) as b:
            for i in range(4):
                src,dst=(a,b) if i%2==0 else (b,a)
                message=f'message-{i}\n'.encode();src.sendall(message);require(dst.recv(100)==message,'chat readiness relay')
        require(p.wait(timeout=5)==0,p.stderr.read())
    finally:
        if p.poll() is None:p.kill();p.wait()
    # A late third client is registered before relaying, and the relay ends
    # only when the last client leaves.
    t.n+=1
    p=subprocess.Popen([str(t.binary),'run',str(ROOT/'examples/chat.infera'),'0'],text=True,stdout=subprocess.PIPE,stderr=subprocess.PIPE,cwd=t.dir,env=t.env)
    try:
        line=p.stdout.readline();port=int(re.search(r'(\d+)\s*$',line.strip()).group(1))
        a=socket.create_connection(('127.0.0.1',port),timeout=5); b=socket.create_connection(('127.0.0.1',port),timeout=5)
        a.sendall(b'one\n');require(b.recv(100)==b'one\n','chat first relay')
        c=socket.create_connection(('127.0.0.1',port),timeout=5)
        # c joined before this line was sent, so it receives it too.
        b.sendall(b'hello\n');require(a.recv(100)==b'hello\n' and c.recv(100)==b'hello\n','chat relay to early and late clients')
        c.sendall(b'late\n');require(a.recv(100)==b'late\n' and b.recv(100)==b'late\n','chat relay from a late client')
        a.close();b.sendall(b'two\n');require(c.recv(100)==b'two\n','chat after a client left')
        b.close();c.close()
        require(p.wait(timeout=5)==0,p.stderr.read())
    finally:
        if p.poll() is None:p.kill();p.wait()
    # A fault must close its listening socket before the process exits.
    t.n+=1;path=t.dir/'fault-socket.infera'
    path.write_text(t.main('open (listen "127.0.0.1" 0) update (ok L), handle_address L A, say (fmt "~w\\n" [A]), { X is 1 / 0 }'))
    p=subprocess.run([str(t.binary),'run',str(path)],text=True,capture_output=True,cwd=t.dir,env=t.env,timeout=10)
    require(p.returncode==2 and str(path) in p.stderr,p)
    port=int(re.search(r'(\d+)\s*$',p.stdout.strip()).group(1))
    with socket.socket(socket.AF_INET,socket.SOCK_STREAM) as probe:
        probe.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1);probe.bind(('127.0.0.1',port))
    # UDP echo through the same handle registry.
    source=t.main('open (udp 0) update (ok H), handle_address H Address, say (fmt "~w\\n" [Address]), recv_from H 100 (ok (packet Peer Bytes)), send_to H Peer Bytes ok, close H')
    t.n+=1;path=t.dir/'udp.infera';path.write_text(source)
    p=subprocess.Popen([str(t.binary),'run',str(path)],text=True,stdout=subprocess.PIPE,stderr=subprocess.PIPE,cwd=t.dir,env=t.env)
    try:
        line=p.stdout.readline();port=int(re.search(r'(\d+)\s*$',line.strip()).group(1))
        with socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as s:
            s.settimeout(5);s.sendto(b'udp-bytes\x00\xff',('127.0.0.1',port));data,_=s.recvfrom(100)
        require(data==b'udp-bytes\x00\xff',data);require(p.wait(timeout=5)==0,p.stderr.read())
    finally:
        if p.poll() is None:p.kill();p.wait()
    # Unix-domain client, served by an independent Python process.
    sockpath=str(t.dir/'socket')
    with socket.socket(socket.AF_UNIX,socket.SOCK_STREAM) as listener:
        listener.bind(sockpath);listener.listen()
        source=t.main(f'open (unix {json.dumps(sockpath)}) update (ok H), say_to H "hello\\n", read_line H R, say (fmt "~w" [R]), close H')
        path=t.dir/'unix.infera';path.write_text(source)
        p=subprocess.Popen([str(t.binary),'run',str(path)],text=True,stdout=subprocess.PIPE,stderr=subprocess.PIPE,cwd=t.dir,env=t.env)
        try:
            listener.settimeout(5)
            peer,_=listener.accept()
            with peer:
                require(peer.recv(100)==b'hello\n','unix request');peer.sendall(b'world\n')
            out,err=p.communicate(timeout=5);require(p.returncode==0 and out=='ok "world"',(out,err))
        finally:
            if p.poll() is None:p.kill();p.wait()


def main():
    ap=argparse.ArgumentParser();ap.add_argument('binary',type=Path);ap.add_argument('--all-modes',action='store_true');args=ap.parse_args()
    modes=[('0','0'),('0','1'),('1','0'),('1','1')] if args.all_modes else [('1','1')]
    for jit,stream in modes:
        with tempfile.TemporaryDirectory(prefix='infera-general-') as d:
            t=Tests(args.binary.resolve(),Path(d),jit_env(jit,INFERA_CORE_STREAM=stream))
            library(t);attributes(t);effects(t);texts(t);io_calls(t);carried(t);network(t)
            print(json.dumps({'status':'ok','jit':jit,'stream':stream,'checks':t.n}),flush=True)
if __name__=='__main__':main()
