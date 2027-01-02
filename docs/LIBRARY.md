# Infera 3.0 library

Every predicate, text grammar and effect that comes with Infera. `scripts/reference.py` compares the entries with the compiler, runs the examples, and makes the website page and the editor's documentation from this file.

A name with a dot belongs to a module. Import the module first: after `<- import "std/dcg".`, write `dcg.integer N`. All other names need no import. Use `:sig NAME` in the REPL for a predicate's signature.

`G` is a goal, `F` a predicate name with any first arguments (`foldl add`), and `NT` a text grammar such as `greeting N`. A builtin fails when its answer is no. An argument of the wrong kind is a fault, which a program cannot catch.

## Control

| Goal | Meaning |
| --- | --- |
| `true`, `fail` | Succeed; fail. |
| `!` | Cut: keep the current clause and the choices made so far. Needs `unsafe`. |
| `not G` | Succeed when `G` has no answer. |
| `once G` | The first answer of `G` only. |
| `forall G H` | `H` holds for every answer of `G`. |
| `findall T G L` | `L` is the list of `T` for every answer of `G`. Each is a copy, with fresh variables. |
| `minimize Cost G` | One answer of `G` with the least integer `Cost`. With `label Vs` as `G`, search by branch and bound. |
| `call F A...` | Call `F` with more arguments. A cut inside is local. |
| `note T` | Write `note: T` to stderr when the goal runs, for debugging. Allowed in pure code. |

`(C -> T ; E)` runs `T` for the first answer of `C`, or `E` when there is none. `A ; B` offers both.

```infera
size N small <- N < 10.
size N large <- N >= 10.
> once (member X [a, b])?
X = a
> findall Size (member N [1, 20], size N Size) L?
L = [small, large]
> forall (member X [1, 2]) (size X small)?
true.
> X in 1..9, C #= 10 - X, minimize C (label [X])?
X = 9, C = 1
```

## Unification and comparison

| Goal | Meaning |
| --- | --- |
| `A = B` | Unify, with an occurs check. |
| `A == B` | The same term now; binds nothing. |
| `A != B` | The terms are and stay different. Waits while that is open. |
| `V is E` | Evaluate the arithmetic expression `E`: `+ - * / % ^`, `abs`, `min` and `max`. Integers have no size limit, and `/` and `%` round down. |
| `A < B`, `A > B`, `A <= B`, `A >= B` | Compare the values of two expressions, or two strings, characters or atoms. |
| `compare O A B` | `O` is `lt`, `eq` or `gt` in the standard order of terms. Integers come before floats. |

```infera
> X is 7 / 2, Y is -7 % 3, Z is 7.0 / 2?
X = 3, Y = 2, Z = 3.5
> compare O (f 1) (f 2)?
O = lt
> X != a, X = b?
X = b
```

## Terms

| Goal | Meaning |
| --- | --- |
| `var X`, `nonvar X`, `ground X` | `X` is unbound; is bound; has no unbound variable in it. |
| `is_int X`, `is_float X`, `is_num X` | `X` is an integer; a float; either. |
| `is_str X`, `is_char X`, `is_atom X`, `is_list X` | `X` is a string; a character; an atom; a proper list. |
| `functor T Name N` | `T` is a compound with this name and `N` arguments. Takes one apart or makes one. |
| `arg N T A` | `A` is argument `N` of `T`, from 1. An unbound `N` gives them all in turn. |
| `univ T L` | `L` is the name of the compound `T` and its arguments. Works both ways. |
| `copy_term T C` | `C` is `T` with fresh variables. Attributes are copied and constraints are not. |
| `copy_term_nat T C` | The same without attributes. |
| `term_variables T Vs` | The unbound variables of `T`, each once, from left to right. |
| `term_str T S` | `S` is the text of `T`. |
| `clause Head Body` | A clause of the loaded program. A fact has the body `true`. |

```infera
> functor (point 1 2) Name N?
Name = point, N = 2
> univ T [point, 1, 2]?
T = point 1 2
> arg N (point 5 7) A?
N = 1, A = 5
N = 2, A = 7
> term_str (point 1 "a") S?
S = "point 1 \"a\""
```

## Strings and characters

| Goal | Meaning |
| --- | --- |
| `str_concat A B S` | `S` is `A` followed by `B`. With only `S` bound, gives every split. |
| `str_length S N` | `S` has `N` characters. |
| `str_chars S Cs` | A string and the list of its characters. Works both ways. |
| `str_atom S A` | A string and the atom with that name. Works both ways. |
| `str_num S N` | A string and the number it spells. Works both ways; fails for other text. |
| `str_upper S U`, `str_lower S L` | `S` in capitals; in small letters. |
| `str_lines S Ls` | The lines of `S`. |
| `char_code C N` | A character and its code. Works both ways. |
| `phrase NT Text` | `NT` describes all of `Text`, a string or a list of characters. |
| `text NT S` | `S` is the string that `NT` describes. With `S` bound, parses it. |

```infera
> str_concat A B "ab"?
A = "", B = "ab"
A = "a", B = "b"
A = "ab", B = ""
> str_num "42" N, str_upper "abc" U?
N = 42, U = "ABC"
> text (fmt "~w of ~w" [1, 3]) S?
S = "1 of 3"
```

## Text grammars

| Grammar | Meaning |
| --- | --- |
| `seq Xs` | The items of a list, or the characters of a string. |
| `wr T` | The text of a term; a string without its quotes. |
| `nl`, `sp` | A newline; a space. |
| `fmt Text Args` | `Text` with an argument for each `~w` (term), `~d` (integer), `~s` (string) and `~a` (atom). `~n` is a newline and `~~` a tilde. |
| `padl T Width`, `padr T Width` | The text of `T` after spaces that fill the width; before them. |

```infera
row Name N -> padr Name 6, padl N 4.
> text (row pears 12) S?
S = "pears   12"
```

## Integer constraints

| Goal | Meaning |
| --- | --- |
| `X in Lo..Hi` | `X`, or each item of a list, is an integer in this range. `inf` and `sup` leave an end open. |
| `A #= B`, `A #!= B` | The integer expressions are equal; are different. |
| `A #< B`, `A #> B`, `A #<= B`, `A #>= B` | Order of two integer expressions. |
| `all_different Xs` | No two of the integers are the same. |
| `reify (A #< B) T` | `T` is 1 if the relation holds and 0 if not. Takes all six relations and works both ways. |
| `label Xs` | Try every value of the variables, smallest domain first. |

```infera
> X in 1..9, X #> 6?
X in 7..9
> [X, Y] in 1..3, X + Y #= 5, label [X, Y]?
X = 2, Y = 3
X = 3, Y = 2
> X in 1..5, reify (X #> 2) 0?
X in 1..2
```

## Dynamic facts

| Goal | Meaning |
| --- | --- |
| `assert Fact` | Add a fact of a `dynamic` predicate. Undone on backtracking. |
| `retract Fact` | Remove a fact that matches. |
| `retractall Fact` | Remove all facts that match. |

These need `unsafe`. Queries may use them directly.

```infera
seen : dynamic.
> assert (seen 1), assert (seen 2), retract (seen X), findall Y (seen Y) L?
X = 1, L = [2]
X = 2, L = [1]
```

## Attributes

| Goal | Meaning |
| --- | --- |
| `put_attr V Module Value` | Give the unbound variable `V` this value for `Module`. Undone on backtracking. |
| `get_attr V Module Value` | Read it; fails if there is none. For the module `clpz`, the domain of `V`. |
| `del_attr V Module` | Remove it. |

When `V` is bound, `Module.attr_unify_hook Value Other` runs next and may refuse. `Module.attribute_goals V` is a grammar for what an answer shows.

```infera
> X in 1..5, get_attr X clpz D?
D = 1 .. 5, X in 1..5
```

## Effects

An effect is a step of a grammar whose predicate is declared `io`. Pure goals go in braces. A program starts at `main` with `infera run`, and the REPL takes `:do GOAL`.

| Effect | Meaning |
| --- | --- |
| `say NT`, `say NT R` | Write text to stdout. |
| `say_to H NT`, `say_to H NT R` | Write text to a handle. |
| `open Address Mode R` | `R` is `ok Handle` or `err Reason`. |
| `close H` | Close a handle that `open` or `accept` gave. |
| `read_line H R` | `R` is `ok Line` without its newline, `eof` or `err Reason`. |
| `read_chars H N R` | At most `N` characters as a string, `eof` or `err Reason`. |
| `read_bytes H N R` | At most `N` bytes as a list of integers, `eof` or `err Reason`. |
| `write H S R` | Write a string; `R` is `ok` or `err Reason`. |
| `write_bytes H Bytes R` | Write a list of integers from 0 to 255; `R` is `ok` or `err Reason`. |
| `phrase_from H NT` | Parse from a handle. What `NT` does not take is left for the next read. |
| `phrase_from_file NT Path` | Parse a whole file, then close it. |
| `accept Listener R` | Wait for a connection; `R` is `ok Handle` or `err Reason`. |
| `wait Hs Ms Ready` | Wait at most `Ms` milliseconds. `Ready` are the handles with something to read, or at their end. |
| `send_to H Address Bytes R` | Send a packet from a `udp` handle to `udp Host Port`. |
| `recv_from H N R` | `R` is `ok (packet Peer Bytes)` or `err Reason`. |
| `handle_address H Address` | The address a socket has, with the port the system chose for port 0. |
| `getenv Name R` | `R` is `ok Value` or `err enoent`. |
| `now T`, `monotonic T` | Seconds since 1970 as a float; nanoseconds of a clock that never goes back. |
| `sleep Ms` | Wait this many milliseconds. |
| `random_seed S` | An integer from the clock, to start `os.random` with. |
| `list_dir Path R` | `R` is `ok Names` or `err Reason`. |
| `stat Path R` | `R` is `ok (stat file Bytes)`, `ok (stat directory 0)` or `err Reason`. |
| `remove Path R`, `rename From To R`, `make_dir Path R` | Delete a file; rename; make a directory. `R` is `ok` or `err Reason`. |
| `halt N` | End the program with status `N`. |

Addresses are `stdin`, `stdout`, `stderr`, `file Path`, `string Text`, `tcp Host Port`, `listen Port`, `listen Host Port`, `unix Path`, `listen (unix Path)` and `udp Port`. Modes are `read`, `write`, `append`, `update` and `binary Mode`. `open (string Text) write (ok H)` binds `Text` when `H` is closed.

Reasons are `enoent`, `eacces`, `eexist`, `econnrefused`, `eaddrinuse`, `etimedout` and `eio`. `say` without a result is a fault when the text cannot be written.

```infera
main : io.
lines : io.
main Args -> { length Args N }, say (fmt "~d arguments" [N]), say nl,
  open (string "one\ntwo\n") read (ok H), lines H, close H.
lines H -> read_line H R, ({ R = ok L } -> say (wr L), say nl, lines H ; { R = eof }).
$ infera run example.infera a b
2 arguments
one
two
```

## Directives

| Directive | Meaning |
| --- | --- |
| `<- import "std/dcg".`, `<- import "./lib/shapes".` | Make a namespace: `dcg.number`, `shapes.area`. Paths start at the importing file. `as NAME` picks another name. |
| `number <- alias dcg.number.` | A short name for one predicate, in this file. |
| `<- table.`, `<- notable.` | Tabling on or off for this file unless a predicate says otherwise. |
| `<- index.`, `<- noindex.` | The same for indexing. |
| `<- noprelude.` | Do without `std/list`, `std/order` and `std/aggregate`. |

## Lists

The module `std/list` needs no import.

| Goal | Meaning |
| --- | --- |
| `member X Xs` | `X` is an item of `Xs`; one answer for each. |
| `append Xs Ys Zs` | `Zs` is `Xs` followed by `Ys`. With only `Zs` bound, gives every split. |
| `length Xs N` | `Xs` has `N` items. |
| `nth0 N Xs X`, `nth1 N Xs X` | `X` is item `N`, counting from 0; from 1. |
| `last Xs X` | `X` is the last item. |
| `reverse Xs Ys` | `Ys` is `Xs` backwards. |
| `select X Xs Rest` | `Rest` is `Xs` without one `X`. |
| `permutation Xs Ys` | `Ys` has the items of `Xs` in some order. |
| `sum_list Xs N`, `max_list Xs N`, `min_list Xs N` | The sum; the largest; the smallest. An empty list has the sum 0 and no largest or smallest. |
| `between Lo Hi X` | `X` is each integer from `Lo` to `Hi` in turn. |
| `numlist Lo Hi Xs` | The list of these integers. |
| `take Xs N Ys`, `drop Xs N Ys` | The first `N` items; all but the first `N`. |
| `zip Xs Ys Ps` | `Ps` has `pair X Y` for the items at the same place. |
| `maplist F Xs`, `maplist F Xs Ys`, `maplist F Xs Ys Zs`, `maplist F Xs Ys Zs Ws` | `F` holds for the items at each place. |
| `foldl F Xs A R`, `foldl F Xs Ys A R`, `foldl F Xs Ys Zs A R` | From `A`, call `F X A B` for each item in turn; the last `B` is `R`. |
| `include F Xs Ys`, `exclude F Xs Ys` | The items for which `F` holds; does not hold. |
| `partition F Xs Ys Zs` | Both at once. |

```infera
add X A B <- B is A + X.
big X <- X > 2.
> foldl add [1, 2, 3] 0 S?
S = 6
> partition big [1, 2, 3, 4] Yes No?
Yes = [3, 4], No = [1, 2]
> take [a, b, c] 2 Xs, nth1 3 [a, b, c] X?
Xs = [a, b], X = c
```

## Order

The module `std/order` needs no import.

| Goal | Meaning |
| --- | --- |
| `sort Xs Ys` | In the standard order, each item once. |
| `msort Xs Ys` | The same, with repeated items kept. |
| `sort Field Order Xs Ys` | By argument `Field` of each item, or 0 for the whole item. `lt` and `gt` keep one item of each key; `lte` and `gte` keep all. |
| `predsort F Xs Ys` | By `F O X Y`, which gives `lt`, `gt`, or `eq` to drop one of the two. |
| `keysort Ps Qs` | Items `pair Key Value` by key. Equal keys stay in their order. |
| `pairs_keys_values Ps Ks Vs` | The items `pair K V` and the lists of keys and values. Works both ways. |
| `pairs_keys Ps Ks`, `pairs_values Ps Vs` | The keys; the values. |

```infera
> sort [c, a, b, a] Xs, sort 0 gte [1, 3, 2, 3] Ys?
Xs = [a, b, c], Ys = [3, 3, 2, 1]
> keysort [pair 2 b, pair 1 x, pair 2 a] Ps?
Ps = [pair 1 x, pair 2 b, pair 2 a]
```

## Aggregation

The module `std/aggregate` needs no import.

| Goal | Meaning |
| --- | --- |
| `aggregate_all Spec G R` | `Spec` is `count`, `sum X`, `max X`, `min X`, `bag X` or `set X` over the answers of `G`. `max` and `min` fail when there are none. |
| `bagof T G Xs` | Like `findall`, with one list for each value of the other variables in `G`. Fails when there are no answers. `V ^ G` ignores `V`. |
| `setof T G Xs` | The same, sorted and each item once. |

```infera
age ann 30.
age bob 25.
age cy 30.
> aggregate_all count (age _ _) N, aggregate_all (max A) (age _ A) M?
N = 3, M = 30
> setof P (age P A) Ps?
A = 25, Ps = [bob]
A = 30, Ps = [ann, cy]
```

## std/assoc

Balanced trees from keys to values. An update gives a new tree and leaves the old one as it was.

| Goal | Meaning |
| --- | --- |
| `assoc.empty_assoc M` | `M` has no keys. |
| `assoc.get_assoc K M V` | `V` is the value of `K`; fails if there is none. |
| `assoc.put_assoc K M V N` | `N` is `M` with the value `V` for `K`. |
| `assoc.del_assoc K M V N` | `N` is `M` without `K`, whose value was `V`; fails if there is none. |
| `assoc.map_assoc G M N` | `N` has the keys of `M`; each value `W` comes from the value `V` by `call G V W`. |
| `assoc.list_to_assoc Ps M` | From a list of `pair K V`. The last value of a repeated key counts. |
| `assoc.assoc_to_list M Ps` | The items `pair K V` in the order of the keys. |
| `assoc.assoc_to_keys M Ks`, `assoc.assoc_to_values M Vs` | The keys in order; their values. |

```infera
<- import "std/assoc".
ages M <- assoc.list_to_assoc [pair bob 25, pair ann 30] M.
added Ks A <- ages M, assoc.get_assoc ann M A, assoc.put_assoc cy M 41 N, assoc.assoc_to_keys N Ks.
> added Ks A?
Ks = [ann, bob, cy], A = 30
```

## std/set

Sets of terms, kept as `std/assoc` trees whose keys are the elements. A test or an update costs the height of the tree, where `member` on a list walks the list. An update gives a new set and leaves the old one as it was. Store ground elements.

| Goal | Meaning |
| --- | --- |
| `set.empty_set S` | `S` has no elements. |
| `set.in_set X S` | `X` is an element of `S`. An `X` that is not ground is matched against each element in turn. |
| `set.put_set X S T` | `T` is `S` with `X`. |
| `set.del_set X S T` | `T` is `S` without `X`; fails if `X` is not in `S`. |
| `set.list_to_set Xs S` | From a list. Repeats count once. |
| `set.set_to_list S Xs` | The elements in the standard order. |
| `set.set_size S N` | The number of elements, found by counting them. |
| `set.set_union A B C` | The elements of `A` or `B`. Those of `B` are added one at a time, so give the larger set first. |
| `set.set_intersection A B C`, `set.set_difference A B C` | The elements of both; those of `A` that are not in `B`. |
| `set.set_subset A B` | Every element of `A` is in `B`. |

```infera
<- import "std/set".
visit X Seen Next New <- (set.in_set X Seen -> Next = Seen, New = no ; set.put_set X Seen Next, New = yes).
seen Xs New Old <- set.list_to_set [b, a, b] S, visit c S T New, visit a T U Old, set.set_to_list U Xs.
> seen Xs New Old?
Xs = [a, b, c], New = yes, Old = no
```

## std/queue

First-in, first-out queues as values. A push or a pop on the latest queue costs a fixed amount of work per item on average, where `append Queue [X] Next` copies the queue. A queue is `queue Front Back`, with the items of `Back` in reverse.

| Goal | Meaning |
| --- | --- |
| `queue.empty_queue Q` | `Q` has no items. |
| `queue.push_queue X Q R` | `R` is `Q` with `X` at the back. |
| `queue.push_all_queue Xs Q R` | `R` is `Q` with the items of `Xs` at the back, in their order. |
| `queue.pop_queue Q X R` | `X` is the front item of `Q` and `R` the rest; fails if `Q` is empty. |
| `queue.list_to_queue Xs Q` | The first item of `Xs` is at the front. |
| `queue.queue_to_list Q Xs` | The items from front to back. |
| `queue.queue_size Q N` | The number of items, found by counting them. |

```infera
<- import "std/queue".
served X Xs <- queue.list_to_queue [a, b] Q, queue.push_queue c Q R, queue.pop_queue R X S, queue.queue_to_list S Xs.
> served X Xs?
X = a, Xs = [b, c]
```

## std/str

| Goal | Meaning |
| --- | --- |
| `str.split S Sep Parts` | The parts of `S` between the separators. |
| `str.join Parts Sep S` | The parts with a separator between each two. |
| `str.trim S T` | `S` without white space at its ends. |
| `str.sub_str S Before Length After Sub` | `Sub` has `Length` characters, with this many before and after it. Unbound numbers give every place. |
| `str.str_code_list S Ns` | The character codes of `S`. |

```infera
<- import "std/str".
> str.split "a,b,,c" "," Parts?
Parts = ["a", "b", "", "c"]
> str.join ["x", "y"] "-" S, str.trim "  hi " T?
S = "x-y", T = "hi"
> str.sub_str "banana" B _ _ "an"?
B = 1
B = 3
```

## std/dcg

| Grammar | Meaning |
| --- | --- |
| `dcg.integer N`, `dcg.number N` | An integer; an integer or a float. Takes all the digits there are. Also writes a number. |
| `dcg.digit` | One digit. |
| `dcg.digits` | All the digits there are, or none. |
| `dcg.blank`, `dcg.blanks` | One space or tab; all there are, or none. |
| `dcg.whites` | All the white space there is, newlines too, or none. |
| `dcg.string_without Stop Cs` | `Cs` are the characters before the first one in the list `Stop`. |
| `dcg.rest Cs` | Everything that is left. |
| `dcg.eos` | The end of the text. |
| `dcg.note Event` | Add an event to the list of events. |
| `dcg.with_events NT Es Rest` | Run `NT`, which has two more arguments for events. |

```infera
<- import "std/dcg".
field S -> dcg.string_without [','] Cs, dcg.rest _, { str_chars S Cs }.
sum N -> dcg.integer A, dcg.blanks, "+", dcg.blanks, dcg.integer B, { N is A + B }.
> phrase (sum N) "12 + 30"?
N = 42
> phrase (field S) "ab,c"?
S = "ab"
```

## std/coroutine

| Goal | Meaning |
| --- | --- |
| `coroutine.freeze V G` | Run `G` when `V` is bound. |
| `coroutine.when Condition G` | Run `G` when the condition holds: `nonvar X`, `ground T`, `A, B` or `A ; B`. |
| `coroutine.frozen V Gs` | The goals that wait for `V`. |

```infera
<- import "std/coroutine".
> coroutine.freeze X (Y is X + 1), X = 4?
X = 4, Y = 5
> coroutine.when (ground (p X Y)) (Z is X + Y), X = 1?
X = 1, coroutine.when (ground (p 1 Y)) (Z is 1 + Y)
```

## std/clpz

More constraints over integers.

| Goal | Meaning |
| --- | --- |
| `clpz.sum Xs N` | The integers add up to `N`. |
| `clpz.element I Xs V` | `V` is item `I` of the integers, from 1. |
| `clpz.cumulative Tasks Limit` | The tasks `task Start Duration Use` never use more than `Limit` at once. |

```infera
<- import "std/clpz".
> [A, B] in 0..9, clpz.sum [A, B] 17, A #< B, label [A, B]?
A = 8, B = 9
> clpz.element I [10, 20, 30] 20?
I = 2
```

## std/clpq

Exact linear constraints over fractions. A value is an integer, or `rat N D` in lowest terms.

| Goal | Meaning |
| --- | --- |
| `clpq.lin C` | Post `=`, `!=`, `<`, `<=`, `>` or `>=` between two linear expressions. |
| `clpq.lin_entailed C` | `C` follows from what is posted. |
| `clpq.lin_min E V`, `clpq.lin_max E V` | The least value `E` can have; the greatest. |
| `clpq.rat_float Q F` | The float nearest to a value. |

```infera
<- import "std/clpq".
> clpq.lin (2 * X + Y = 4), clpq.lin (X - Y = 1)?
X = rat 5 3, Y = rat 2 3
> clpq.rat_float (rat 1 4) F?
F = 0.25
```

## std/clpb

Constraints over 0 and 1. A formula has variables, `0`, `1`, `and A B`, `or A B`, `not A`, `xor A B`, `iff A B`, `implies A B` and `ite A B C`.

| Goal | Meaning |
| --- | --- |
| `clpb.sat F` | The formula is true. |
| `clpb.taut F T` | `T` is 1 when the formula must be true, and 0 when it cannot be. Fails when both are possible. |
| `clpb.sat_count F N` | `N` ways to make the formula true. |
| `clpb.bool_label Vs` | Try 0 and 1 for each variable. |

```infera
<- import "std/clpb".
> clpb.sat (and X (not Y))?
X = 1, Y = 0
> clpb.taut (or X (not X)) T, clpb.sat_count (or A B) N?
T = 1, N = 3
```

## std/bdd

Decision diagrams as values, for programs that build their own solver. `S` and `T` are the tables of nodes before and after a step.

| Goal | Meaning |
| --- | --- |
| `bdd.bdd_new S` | A table with no nodes. |
| `bdd.bdd_var V S T B` | The diagram `B` that is true when variable number `V` is. |
| `bdd.bdd_ite A B C S T D` | `D` is `B` where `A` is true and `C` elsewhere. |
| `bdd.bdd_formula F S T B` | The diagram of a formula over `var V`. |
| `bdd.bdd_count N B S Count` | How many ways `N` variables have to make `B` true. |
| `bdd.bdd_weight Ws B S W` | The probability that `B` is true, from that of each variable. |
| `bdd.bdd_model B S Ps` | Values that make `B` true, as `pair V 0` or `pair V 1`. Leaves out variables that do not matter. |

```infera
<- import "std/bdd".
count F N <- bdd.bdd_new S, bdd.bdd_formula F S T B, bdd.bdd_count 2 B T N.
> count (or (var 0) (var 1)) N?
N = 3
```

## std/delimited

Stop a computation, keep the rest of it, and go on with it later. For pure code.

| Goal | Meaning |
| --- | --- |
| `delimited.reset G Ball K` | Run `G` up to a `shift`. `K` is the rest of it, or `none` when `G` came to its end. |
| `delimited.shift Ball` | Stop, and give `Ball` to the nearest `reset`. |
| `delimited.resume K` | Go on with the rest, as often as you like. |
| `delimited.run G` | Run `G`; a `shift` that no `reset` takes is a fault. |

```infera
<- import "std/delimited".
ask X <- delimited.shift (question X).
double Y <- ask X, Y is X * 2.
answer Y <- delimited.reset (double Y) (question X) K, X = 21, delimited.resume K.
> answer Y?
Y = 42
```

## std/io

| Grammar | Meaning |
| --- | --- |
| `io.events Es` | Each event on a line of its own. |

## std/net

| Grammar | Meaning |
| --- | --- |
| `net.crlf` | The end of a line in network protocols. |

## std/os

| Goal | Meaning |
| --- | --- |
| `os.random Seed Next Value` | A pseudo-random integer below 2^32, and the seed for the next. The same seed gives the same numbers. |

```infera
<- import "std/os".
> os.random 1 Next V?
Next = 1015568748, V = 1015568748
```

## std/verify

Check a claim for every input of a finite domain.

| Goal | Meaning |
| --- | --- |
| `verify.verify_all Domain Check R` | `Domain X` gives the inputs and `Check X Why` finds something wrong. `R` is `proved`, `refuted X Why` or `empty_domain`. |
| `verify.verify_one Valid Answers` | There is exactly one answer, it has no variables, and `Valid` holds for it. |
| `verify.verify_outcomes X G Answers` | All answers, repeated ones too. |

```infera
<- import "std/verify".
input X <- between 0 9 X.
wrong X (square Y) <- Y is X * X, Y > 50.
> verify.verify_all input wrong R?
R = refuted 8 (square 64)
```
