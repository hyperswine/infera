# Infera Correctness Audit

**Date:** 2026-12-27  
**Scope:** Read-only correctness, soundness, memory-safety, ABI, and GC audit across `src/` and `cbits/`.  
**Source files modified:** None.

## Summary

| # | Severity | Area | Location |
|---|---|---|---|
| 1 | Medium | Stratification misses negative edge in `(Cond -> Then ; Else)` | `src/Infera/Stratification.hs:86` |
| 2 | Low/Medium | Precision loss in mixed `Int`/`Double` numeric comparisons | `src/Infera/Arith.hs:33-35` |
| 3 | Low | `phrase/3` builtin-table and purity-check mismatch | `src/Infera/Purity.hs:54-57`, `src/Infera/Core/Compile.hs:1829,1892,1995`, `src/Infera/Core/Run.hs:1234,1371` |

Overall the codebase is in strong shape—the C runtime, JIT backends (AArch64/x86-64), store invariants, and GC relocation paths checked out without bugs.

---

## Verified Findings

### 1. [Medium] Stratification misses negative edge in `(Cond -> Then ; Else)`

**Location:** `src/Infera/Stratification.hs:86`

```haskell
Compound f [a, b] | f `elem` [",", ";", "->"] -> edges neg a ++ edges neg b
```

**Trigger & impact:** In `(Cond -> Then ; Else)` (parsed as `";"(("->"(Cond, Then)), Else)`), failing `Cond` routes execution to `Else`, making the `Else` branch depend negatively on `Cond`. Because `"->"` propagates `neg` unchanged into `a`, a tabled recursive cycle through `Cond` is not flagged as unstratified unless it is already nested inside `not` or `forall`. (Standalone `a -> b` without `; Else` simply fails when `a` fails, so only the `;` form with an `Else` branch introduces negation.)

**Fix:** Match `Compound ";" [Compound "->" [a, b], c]` before the generic `";"` case and emit:

```haskell
edges True a ++ edges neg b ++ edges neg c
```

---

### 2. [Low/Medium] Precision loss in mixed `Int`/`Double` numeric comparisons

**Location:** `src/Infera/Arith.hs:33-35`  
**Callers:** `src/Infera/Infer.hs:1122`, `src/Infera/TermToolkit.hs:36`, `src/Infera/Core/Run.hs:4260`, `src/Infera/Engine/TermOps.hs:197`

```haskell
compareNumeric :: NumericValue -> NumericValue -> Ordering
compareNumeric (NVInt a) (NVInt b) = compare a b
compareNumeric a b = compareFloat (numericDouble a) (numericDouble b)
```

**Trigger & impact:** Comparing an `NVInt` against an `NVFloat` converts the integer to `Double` via `fromIntegral`, rounding integers outside IEEE 754's 53-bit significand. For example, `2^53 + 1` compares `EQ` to `fromIntegral (2^53) :: Double`, breaking numeric ordering and equality for large integers vs. floats.

**Fix:** When one operand is `NVInt` and the other is a finite `NVFloat`, compare exact values (e.g., `compare (toRational i) (toRational d)` or via `decodeFloat`).

---

### 3. [Low] `phrase/3` builtin-table and purity-check mismatch

**Locations:**
- `src/Infera/Core/Compile.hs:1892` (`coreBuiltinGoal`)
- `src/Infera/Core/Compile.hs:1829` (`compileGoal`)
- `src/Infera/Core/Compile.hs:1995` (`plainUserCall`)
- `src/Infera/Purity.hs:54-57`
- `src/Infera/Core/Run.hs:1234,1371` (`GPhrase`)
- `src/Infera/Core/WFS.hs:279`
- `src/Infera/Stratification.hs:94`
- `src/Infera/Termination/Analysis.hs:199`

`coreBuiltinGoal` lists both `("phrase", 2)` and `("phrase", 3)`, and `Stratification.hs:94` / `Termination/Analysis.hs:199` accept `phrase/3` via `Compound "phrase" (p : _)`. However, `compileGoal`, `plainUserCall`, `Purity.hs`, `Core/WFS.hs`, and `Core/Run.hs` only handle `phrase/2`:

```haskell
Compound "phrase" [nt, input] -> case nt of
  Atom f -> goal (Compound f [input, Atom "nil"])
  Compound f as -> goal (Compound f (as ++ [input, Atom "nil"]))
  _ -> []
```

**Impact:** Latent inconsistency rather than a live runtime impurity bypass today—`phrase/3` cannot compile or execute yet, but adding execution support later without updating `Purity.hs` and `plainUserCall` would cause purity checks and call classification to silently diverge.

**Fix:** Either remove `("phrase", 3)` from `coreBuiltinGoal` until implemented, or wire `phrase/3` consistently through `compileGoal`, `plainUserCall`, `Purity.hs`, `Core/WFS.hs`, and `Core/Run.hs`.

---

## Checked & Confirmed Clean

- **GC trail compaction (`src/Infera/Core/Run.hs` + `src/Infera/Core/Store.hs`):** `compactTrail` writes `old` without calling `reloc` for `len == 2` entries; both `trailValueIf` callers (`Store.hs:1096,1141` in `isGroundWord` and `occursWalk`) only ever record functor words (`tagFun`), which are non-pointers.
- **Native runtime (`cbits/infera_jit.c`, `cbits/infera_memory.c`, `cbits/infera_poll.c`):** W^X / `MAP_JIT` / `sys_icache_invalidate`, page alignment, and `EINTR` handling checked out.
- **JIT emitters (`src/Infera/Core/Jit/AsmA64.hs`, `AsmX64.hs`, `IR.hs`, `Exclusive.hs`, `Jit.hs`, `Jit/Clause.hs`):** `JDeref`, checked arithmetic (`JModChecked`, `JDivChecked`, `JMulChecked`), `JBindRef`, and x86-64 callee-saved pushes vs. spill slots checked out.
- **Core VM & compiler:** `Core/Run.hs` (`evalFast`, `tryReclaimFrame`, `AltOptimize`/`nativeMinimumValues`, `retractFacts`, `drainNativeFindAll`, and GC relocation of continuations, choice points, attributes, watched sets, and logical IDs), `Core/Store.hs`, `Core/Compile.hs`, `Core/Assoc.hs`, `CLP/Mutable.hs`, `Infer.hs`, and `Arith.hs` (`div`/`mod` floored semantics).
- **Previously tracked:** Ground `plus/2` and `minus/2` normalization (`docs/2026-11-09-COMPETITOR-BENCHMARKS.md`, item #7) is omitted from this report.
