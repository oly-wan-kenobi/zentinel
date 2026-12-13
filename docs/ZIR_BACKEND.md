# ZIR Backend

The ZIR backend is an experimental backend that aims, eventually, to explore mutation at Zig's intermediate representation level before full semantic lowering.

## Current scope (honest)

The ZIR backend does **real ZIR lowering for every binary-operator mutation**: comparison (`equality_swap`, `comparison_boundary`), short-circuit logical (`logical_and_or`), and arithmetic (`arithmetic_add_sub`, `arithmetic_mul_div`). `src/zir_backend.zig` `fromTree`/`listFromTrees` lowers each source file to ZIR with `std.zig.AstGen.generate` and recognizes mutation sites from the instructions ZIR emits — `cmp_*`, `bool_br_and`/`bool_br_or`, and `add`/`sub`/`mul`/`div` — mapping each back to its exact AST node via the `pl_node.src_node` declaration-relative offset (`expectedAstTag` → `matchInstructions`). Candidate metadata is held in exact differential parity with the AST recognizers (`comparison.zig`, `logical.zig`, `arithmetic.zig`) — pinned by the `zir_backend` parity tests, including `arithmetic_*`'s `expected_compile = .may_fail` — so each ZIR candidate that *is* recognized is byte-identical to its AST counterpart in a runtime context, re-tagged `backend = zir`, `backend_stability = experimental`. Completeness is achieved by maximum bipartite matching (`matchInstructions`, Kuhn's augmenting paths): each recognized instruction is matched to a distinct candidate AST node (an edge where `node - off` is a declaration base), so same- and cross-offset collisions are resolved without stranding a site. Over `src/` the ZIR set equals the AST set exactly — the full-tree oracle sweep asserts `ast_only == 0` — and the declaration-base fixtures below pin the same equality for container fields and container-level `comptime`. That is parity on the code these tests cover, not a proof for every Zig construct: see "Declaration bases" and "When ZIR recovers less than the AST". (Earlier resolvers — innermost-base, then claim-aware — dropped ~22% then ~10% of sites; max-matching closed the gap.) Surplus ZIR lowerings — more instructions than the operator has source nodes — match nothing and produce no duplicate candidate. The **one** in-context refinement ZIR adds is comptime-aware `expected_compile`: a binary-operator site inside a `comptime { ... }` block (located via the ZIR `block_comptime` instructions; see `comptimeBlockSpans`) has its `.compiles` bucket downgraded to `.may_fail`, because comptime evaluation is strict (a swap can surface a *compile* error a runtime context would defer). AstGen-injected operators (for-bounds, array indexing, switch ranges) resolve to no source node and become out-of-report diagnostics, never mutants.

### Declaration bases

A `pl_node.src_node` offset is relative to the AST node AstGen treats as the enclosing declaration, so an instruction can be mapped only when that base node is known. The backend marks as bases every node AstGen 0.17.1 uses as a `src_baseline`:

- function prototypes, variable declarations, `test` declarations and container declarations;
- a container-level `comptime { ... }` declaration (its block is also a comptime span, so sites inside it get `expected_compile = .may_fail`);
- the **first field** of each container, which is the base for the type, alignment and default-value expressions of *every* field of that container — the file root included, since a file is a struct;
- a container's argument expression (the backing integer of a packed struct, the tag type of an enum or union).

Before the container bases were added, an operator in a field default (`x: u32 = 1 + 2`), in a field type (`buf: [n - 1]u8`, a union's `small: [2 + 1]u8`) or in a container-level `comptime` block (`if (N == 5) ...`) found no base, so a real source operator was dropped from the listing and mislabeled as compiler-injected. `test/zir_parity_regression_test.zig` pins these.

### When ZIR recovers less than the AST

The listing is never silently shorter than the stable one:

- **A site ZIR did not recover.** `listFromTrees` receives the AST candidates for the same selection. An AST candidate of a ZIR-lowered operator with no ZIR candidate at the same span is reported as a `ZNTL_ZIR_UNSUPPORTED` diagnostic ("the AST backend lists this site but the ZIR backend did not recover it"), so a source-mapping gap in a construct the tests do not cover is visible instead of looking like "no mutant here".
- **A file AstGen rejects.** A file that parses but that AstGen reports compile errors for (an unused local, an undeclared identifier) yields one diagnostic naming the file (`operator = "lowering"`) and no ZIR candidates; the other files still list. A file that does not even parse is a hard error naming it, as on the stable backend.

### Selection

The ZIR listing honors the same selection as the stable backend: only operators in `[mutators] enabled` are listed, narrowed by `list-mutants --operator <name>`. (It used to list every lowered operator regardless of both.)

### Scope boundary: ZIR covers binary operators, and only those

The remaining operators are **AST-only by principle**, not a backlog — because ZIR represents them in a form that is worse than the AST, not better:

- **Literal mutations** — `boolean_literal` (`true`/`false`) and `integer_literal_boundary` (number literals) lower to operand **refs** (`Inst.Ref.bool_true`/`.zero`/`.one`/…), never instructions, so there is no instruction to recognize and no recoverable literal span. There is nothing for ZIR to do here; the AST is the correct (lexical) layer.
- **Control-flow / structural mutations** — `error_catch_unreachable` (`catch`), `optional_orelse_unreachable` (`orelse`), `errdefer_remove`, and `loop_boundary` **desugar into multi-instruction patterns** (`is_non_err`/`err_union_code`/`condbr`/blocks). The clean single AST node (`.catch`, `.@"orelse"`, `.@"errdefer"`) is the right recognition layer; reconstructing it from the ZIR shape is strictly harder and more fragile, with no benefit. `optional_null_check` is a `cmp_*` against the `null` ref — lowerable, but with no advantage over the AST's null-token check.

The principle: **ZIR is the right layer for operators that survive as a single instruction (the binary operators) and the wrong layer for literal/lexical and control-flow-structural mutations.** The payoff those would want — types, reachability, equivalent-mutant filtering — is a post-`Sema` (**AIR**) property, not a ZIR one. Each unlowered operator is emitted as an out-of-report diagnostic carrying the specific reason, so a previously-listed operator is never silently dropped.

The ZIR backend has a single code path: `listFromTrees` / `listFromTreesWith` (real ZIR lowering). The legacy `fromAst` relabel adapter has been retired. It is reachable **only from `list-mutants`** — with `--backend zir`, or without `--backend` when the config sets `backend.default = "zir"`; the `run` command always uses the stable AST backend and rejects `--backend` with a clear usage error.

## Purpose

The future ZIR backend could expose semantic structure that is difficult to infer from source syntax alone, especially around comptime execution, inferred types, and generic instantiations. The current prototype takes the first concrete step here — comptime-context-aware `expected_compile` (above), derived from the ZIR `block_comptime` instructions rather than source syntax — but inferred types and generic instantiations remain post-`Sema` (AIR) properties it does not yet expose.

The ZIR backend exists to answer:

- can zentinel identify better semantic mutation points?
- can source mapping remain trustworthy?
- can ZIR candidates map back to the same shared mutant model?

## Stability Expectation

| Property | Requirement |
| --- | --- |
| Default status | Disabled. |
| Activation | Explicit config or CLI opt-in only: `list-mutants --backend zir` is the CLI opt-in for one invocation; `backend.experimental = ["zir"]` is the config opt-in, required for `backend.default = "zir"`. |
| Report stability | Shared report v1 fields stay schema-valid; `backend_stability` is `experimental`. |
| Source mapping | Required before a candidate can be executed. |
| Failure mode | Backend diagnostic and fallback to no ZIR candidates, per file (see "When ZIR recovers less than the AST"). |

## Architecture

```text
Zig compiler frontend data
  -> ZIR extraction adapter
  -> semantic candidate recognizers
  -> source location mapper
  -> source replacement planner
  -> shared Mutant model
```

The ZIR backend must not bypass the shared runner or reporter.

The backend targets pinned Zig `0.17.1`. Because the `pl_node.src_node` decoding is coupled to that exact toolchain, `listFromTrees` actively declines (`error.UnsupportedZigVersion`, surfaced as a clear `--backend zir` diagnostic) on any other version — including a same-version nightly or a missing Zig — via `toolchainSupported`, rather than risk silent mis-resolution on a moving release. This is why the `zir` backend is the one `list-mutants` path that needs the external `zig` binary (`docs/CLI_SPEC.md`, External Zig binary requirement): a missing compiler is reported as `ZNTL_ZIG_NOT_FOUND`, a different one as `ZNTL_ZIG_UNSUPPORTED_VERSION`. As a standing cross-check, `differentialOracle` compares the ZIR-recognized binary-operator set against the AST recognizers' set; a test sweeps it over `src/` on every `zig build test`, asserting the invariant that ZIR never recognizes a site the AST backend misses — and, with maximum matching, full parity over that tree (ZIR == AST, zero residual).

## Source Mapping Strategy

ZIR candidates are executable only when mapped to an exact source span. If a ZIR instruction cannot map to source:

- it may be recorded in out-of-report backend diagnostics
- it must not become an executable mutant
- it must not affect mutation score or survivor counts

The report must include only the closed report v1 backend fields:

```json
{
  "backend": "zir",
  "backend_stability": "experimental"
}
```

The report v1 schema is closed. It accepts `backend` and `backend_stability`, but report v1 does not define backend-specific diagnostic fields. Source-mapping inventories, unsupported-instruction notes, and compiler-internal evidence are out-of-report backend diagnostics until a future schema task adds a namespaced field. At CLI runtime these diagnostics are surfaced as stderr `note[...]` lines. The schema-versioned diagnostics artifact (`zir_backend.diagnosticsToJson` → `zentinel.experimental_backend_diagnostics.v1`) is defined and tested, but writing it to disk is not yet implemented.

## Mutation Generation Strategy

Initial ZIR candidates should focus on semantics with clear source equivalents:

- comptime branch conditions
- optional null checks
- error propagation forms
- integer constants used in type-level calculations

ZIR must emit the same operator names defined in `docs/MUTATOR_SPEC.md` when equivalent to AST operators.

## Risks

| Risk | Impact | Mitigation |
| --- | --- | --- |
| Zig internals change | Backend breaks between Zig releases. | Pinned Zig `0.17.1` gate and out-of-report backend diagnostics. |
| Poor source mapping | Misleading reports. | Require exact mapping for executable mutants. |
| Generic instantiation duplication | Duplicate logical mutants. | Stable dedupe keys using source span and operator. |
| Inactive comptime branch behavior | Compile errors surprise users. | `expected_compile: may_fail` and fixture coverage. |

## Testing Requirements

ZIR tests must include:

- version gate tests
- exact source mapping tests
- parity tests with AST for overlapping operators
- generic function fixture
- comptime branch fixture
- diagnostic output for unmapped instructions

Live compiler-internal tests may be isolated from the default suite until the backend is stabilized, but deterministic adapter tests must run by default.

## Future Roadmap

1. Add backend adapter behind feature flag.
2. Emit diagnostics-only candidate inventory.
3. Enable exact-mapped candidates in fixtures.
4. Compare with AST candidates for duplicate detection.
5. Stabilize only if source mapping and version coupling are acceptable.
