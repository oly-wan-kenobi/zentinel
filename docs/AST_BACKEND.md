# AST Backend

The AST backend is zentinel's stable default mutation backend.

## Purpose

The AST backend parses Zig source, identifies syntactic mutation candidates, maps them to source spans, and emits source-text replacements. It is designed to be predictable, debuggable, and suitable for normal CI use.

## Stability Expectation

| Property | Requirement |
| --- | --- |
| Default status | Enabled by default once Phase 1 is complete. |
| Report stability | Stable fields and operator names. |
| Source mapping | Required for every mutant. |
| Zig version coupling | Coupled to pinned Zig `0.17.1` syntax only. |
| Failure mode | Clear diagnostic; no silent candidate loss. |

## Architecture

```text
source file
  -> lexer/parser
  -> AST traversal
  -> candidate recognizers
  -> mutator-specific validation
  -> source span extraction
  -> replacement rendering
  -> shared Mutant model
```

The backend must keep parsing and mutation generation separate:

- parser builds syntax representation
- recognizers find candidate nodes
- mutators validate contexts and replacements
- renderer emits exact source replacement

## Parser API Surface

The parser layer is built on Zig's standard-library parser (`std.zig.Ast`) for the pinned Zig `0.17.1`, not a hand-rolled parser. Because `std.zig.Ast` node tags and accessors change across Zig releases, the exact API surface is a pinned contract, not an assumption:

- The `std.zig.Ast` API surface is verified against an installed Zig `0.17.1`, recording the exact entry points used: the parse function, the node tag enumeration, token/source-location accessors, and any node-data accessors needed for span extraction.
- The parser adapter wraps these entry points behind zentinel's own interface so a future Zig pin change is isolated to one module.
- If the pinned `std.zig.Ast` API is unavailable or does not provide what a recognizer needs, the work stops and the limitation is recorded explicitly instead of guessing or silently degrading source mapping.

Recorded surface (verified against an installed Zig `0.17.1`):

| Entry point | Use |
| --- | --- |
| `std.zig.Ast.parse(gpa, source: [:0]const u8, .{ .mode = .zig })` | Parse. Zig 0.17 replaced the bare `Mode` argument with `ParseOptions{ .recover = true, .mode }`; zentinel keeps the default `recover = true`, which matches 0.16 diagnostics. |
| `Ast.deinit`, `Ast.source`, `Ast.errors`, `Ast.errorOffset`, `@tagName(Error.tag)` | Diagnostics and ownership. `errorOffset` is an offset within the error's token, so a diagnostic's file offset is `tokenStart(Error.token) + errorOffset(Error)`. |
| `Ast.nodes.items(.tag)`, `nodeMainToken`, `nodeData` | Node traversal. A loop counter becomes a `Node.Index` through `@fromBackingInt` (0.17's replacement for `@enumFromInt`). |
| `Ast.tokens.items(.tag)`, `tokenStart`, `tokenSlice`, `firstToken`, `lastToken` | Token and span extraction. |
| `fullContainerField`, `grouped_expression` `node_and_token` data | Operator-specific recognizers (tuple-field types, null-operand unwrapping). |
| `std.zig.AstGen.generate(gpa, tree)`, `Zir.loweringFailed`, `Zir.hasCompileErrors` | Uncompilable-candidate filter: lowers a mutated file in memory to learn whether the compiler front end still accepts it. Requires an error-free tree. |
| `std.zig.Tokenizer`, `std.zig.primitives.isPrimitive` | Same filter: decides whether the replaced text names anything that could be orphaned, so text such as `return null` needs no lowering. The tokenizer also backs the nesting guard below. |

## Source Mapping Strategy

Every AST mutant must include:

- project-relative path
- byte start and byte end offsets
- 1-based line and column range
- original source text
- replacement source text

Line and column values are for humans. Byte offsets are authoritative for patching.

## Mutation Generation Strategy

The AST backend generates one mutant per operator replacement. It does not combine multiple changes.

Example:

```zig
pub fn add(a: i32, b: i32) i32 {
    return a + b;
}
```

emits:

```json
{
  "operator": "arithmetic_add_sub",
  "original": "+",
  "replacement": "-"
}
```

## Risks

| Risk | Mitigation |
| --- | --- |
| Zig grammar changes | Pinned Zig `0.17.1` policy and version gate. |
| Precedence changes | Renderer tests for each operator. |
| Same-file tests mutated accidentally | AST traversal excludes `test` bodies by default. |
| Formatting churn | Minimal token replacement only. |
| Pathologically nested source | `std.zig.Ast.parse` recurses once per nesting level and overflows the stack on a file with a few thousand nested brackets (so does `zig ast-check` at larger depths). The adapter counts `(`, `[` and `{` nesting on the token stream first (`max_nesting_depth = 256`; brackets in strings and comments do not count) and refuses a deeper file with the parse diagnostic `nesting_too_deep` instead of parsing it. |
| Long expression chains | The parser, AstRlAnnotate and AstGen also recurse once per level of an expression without any brackets: an operator chain `a + a + ... + a`, `x orelse y orelse ...`, `!!...!x`, or an `else if` chain. A few thousand links overflowed the default stack (`zig ast-check` itself overflows its larger stack near 16,000). The same token scan computes an upper bound on the expression depth (every operator, keyword and opening bracket counts one; `,`, `;` and a `}` followed by a token that begins a new declaration or statement start a new sibling, so a long table, a long function or a file of many functions counts little) and refuses a file whose bound exceeds `max_expression_depth = 32768` with the parse diagnostic `expression_too_deep`. Every parse and AstGen run (the AST backend, the AstGen filter, the ZIR backend) happens on a thread whose stack grows with the bound: 16 MiB plus 32 KiB per level, about twice what the costliest level takes in a Debug build. |
| Context-free invalid mutants | Classify compile errors; add semantic filters only with tests. One such filter exists: candidates of `optional_orelse_unreachable`, `error_catch_unreachable`, and `errdefer_remove` whose mutated file no longer passes `std.zig.AstGen` are dropped (`src/astgen_filter.zig`, `docs/MUTATOR_SPEC.md` "Uncompilable candidates"). |

## Testing Requirements

AST backend tests must cover:

- every stable operator in `docs/MUTATOR_SPEC.md`
- source span accuracy
- line/column accuracy
- parse diagnostics located at the offending token, and the nesting guard on input the parser cannot survive
- same-file test exclusion
- deterministic candidate ordering
- compile-error classification for `may_fail` operators
- report serialization from generated mutants

## Future Roadmap

AST backend evolution:

1. Phase 1 syntactic operators.
2. Phase 2 Zig-native semantic operators with conservative validation.
3. Phase 3 performance improvements through parsed-file caching.
4. Phase 5 parity tests against ZIR where semantic mapping overlaps.

The AST backend remains the stable default even after experimental backends exist.
