# zentinel

Mutation testing for [Zig](https://ziglang.org). Written in Zig, for Zig projects.

zentinel makes small, targeted changes to your source code (*mutants*) — flipping a
`<` to `<=`, swapping `and` for `or`, negating a boolean — and runs your test suite
against each one. If your tests still pass with the bug injected, the mutant
**survived**, and zentinel shows you exactly which behavior your tests never check.

Line coverage tells you your tests *ran* the code. Mutation testing tells you
whether they would *notice if it broke*.

## Status

- Requires **Zig 0.17.1** (pinned; pre-1.0 Zig changes quickly, and zentinel tracks it release by release).
- The **AST backend is the stable default**. A ZIR-based backend exists for cross-checking mutation sites against the compiler's intermediate representation; ZIR is an unstable internal compiler format, so this backend is validated per Zig release and should be considered advanced/experimental.
- AI-assisted features are **opt-in and disabled by default**. The core pipeline is deterministic and runs fully offline.

## Install

```sh
git clone https://github.com/oly-wan-kenobi/zentinel
cd zentinel
zig build -Doptimize=safe
# binary at zig-out/bin/zentinel — put it on your PATH
```

## Quickstart

In your Zig project:

```sh
zentinel init    # writes a zentinel.toml with safe defaults
zentinel check   # validates config and environment
zentinel run
```

Example output against a small project with a `clamp` function whose tests miss
the exact boundaries:

```text
survived 2 comparison_boundary src/main.zig:8
  -     if (x < lo) return lo;
  +     if (x <= lo) return lo;
  selected tests: zig test src/main.zig
  equivalent risk: missing exact-boundary inputs
survived 3 comparison_boundary src/main.zig:9
  -     if (x > hi) return hi;
  +     if (x >= hi) return hi;
  selected tests: zig test src/main.zig
  equivalent risk: missing exact-boundary inputs
3 mutants: 1 killed, 2 survived
```

Each survivor is a concrete, reproducible gap in your test suite: the diff that
was applied, the test command that failed to catch it, and a hint about what
kind of input is missing.

## Commands

| Command | What it does |
|---|---|
| `zentinel init` | create a commented `zentinel.toml` |
| `zentinel check` | validate config and environment |
| `zentinel list-mutants` | list generated mutants without running tests |
| `zentinel run` | run mutation testing |
| `zentinel doctest` | verify the code examples in your docs actually compile and pass |
| `zentinel version` | print the zentinel version and the version of the `zig` on `PATH` (with the required one when they differ) |
| `zentinel explain` / `suggest` / `review-tests` | advisory AI review of mutants/survivors (opt-in) |

Run `zentinel <command> --help` for per-command flags.

## Mutation operators

Enabled by default: `arithmetic_add_sub`, `arithmetic_mul_div`, `equality_swap`,
`comparison_boundary`, `logical_and_or`, `boolean_literal`. Operators are
selected per project in `zentinel.toml`. See
[docs/MUTATOR_SPEC.md](docs/MUTATOR_SPEC.md) for exact semantics, including the
cases each operator deliberately skips to avoid generating uncompilable or
trivially-equivalent mutants.

## CI usage

```sh
zentinel run --fail-on-survivors --report junit
```

- Exit code `0` when the run completes, `1` with `--fail-on-survivors` when any mutant survives, `3` when the baseline fails, and `4` when zentinel itself could not generate or apply a mutant (see [docs/CLI_SPEC.md](docs/CLI_SPEC.md) "Exit Codes").
- `--report <text|json|jsonl|junit>` selects what `run` prints to stdout. The canonical `report.json` is always written to `report.output_dir` (default `zig-out/zentinel`), plus one file per format listed in `report.formats` (`report.txt`, `report.jsonl`, `report.junit.xml`). Schemas are documented in [docs/REPORT_FORMAT.md](docs/REPORT_FORMAT.md).
- A baseline (unmutated) test run is required before mutants execute, so a broken suite fails fast instead of producing nonsense scores. It runs in a copy of the project, like every mutant, so your working tree is not touched and a suite that only passes outside a copy is reported instead of "killing" every mutant.

## Configuration

`zentinel init` generates a ready-to-edit config with safe defaults. The shape
(the inline comments below are illustrative, not part of the generated file):

```toml
[project]
name = "my-project"
include = ["src/**/*.zig"]
exclude = [".zig-cache/**", "zig-out/**", "test/**"]

[mutators]
enabled = ["comparison_boundary", "logical_and_or", "boolean_literal", ...]

[test]
commands = ["zig build test"]
timeout_ms = 30000

[run]
jobs = 1            # parallel workers; each runs in an isolated workspace

[ai]
enabled = false     # advisory AI is opt-in; nothing leaves your machine by default
```

Full reference: [docs/CONFIG_SPEC.md](docs/CONFIG_SPEC.md).

## Doctest verification

`zentinel doctest --file README.md` extracts the tagged code examples from a
document, compiles and runs them, and reports drift — so your README examples
can't silently rot. Without `--file` it checks the default documentation set
listed in [docs/DOCTEST_POLICY.md](docs/DOCTEST_POLICY.md). It can also run the
mutation pipeline against one document's examples
(`zentinel doctest --mutate --file <doc>`) to check that your examples actually
assert behavior rather than just executing. See
[docs/DOCTEST_SPEC.md](docs/DOCTEST_SPEC.md).

## Performance: what to expect

Honest numbers up front: **every mutant currently compiles your project from a
cold Zig cache.** Mutant workspaces are fully isolated — each gets its own
working tree and its own `ZIG_LOCAL_CACHE_DIR` — which makes results
deterministic and prevents any cross-mutant cache poisoning, but it means a run
costs roughly `(your clean build time + test time) × number of mutants`. On a
small project that's seconds per mutant; on a large one it adds up.

This is a deliberate correctness-over-speed default, not an oversight: sharing
a warm compiler cache across mutants would break the per-worker isolation
invariant the result semantics are built on, and under today's non-incremental
Zig compilation a warm cache saves less than you'd hope (a mutated source file
forces full semantic analysis anyway). That last point is now measured rather
than asserted — see [docs/PERFORMANCE_STRATEGY.md](docs/PERFORMANCE_STRATEGY.md):
profiling zentinel against its own tree found a warm *local* cache saves only
**0–9%** on a real mutant, because the dominant cost is test execution (which no
cache touches) and a mutated file re-invalidates most of the build graph. So the
highest-payoff lever is cutting the mutant *count*, not warming the cache.

Mitigations that exist now:

- `run.jobs = N` runs mutants in parallel.
- **Diff-scoped runs** mutate only the files you changed (opt-in, default off):
  - `zentinel run --changed-only` — files changed in your working tree (vs `HEAD`).
  - `zentinel run --diff <ref>` — files changed vs a base ref (e.g. `main`), for CI.
  - `zentinel run --scope-files a.zig,b.zig` — an explicit list (git-free).
  These narrow which files are mutated; every retained mutant's verdict is
  byte-for-byte identical to the full run (scoping omits, never changes, results).
- Scoped `include` globs and operator selection keep the mutant count down.
- The result cache skips unchanged mutants on re-runs (single-mode runs). A
  mutant is re-run whenever anything its workspace can see changes, including
  tests and build files: the key is the digest of the snapshot of the project
  that every workspace of a run is copied from, plus everything readable
  through a `project.workspace_siblings` link. zentinel's own outputs
  (`cache.directory`, `report.output_dir`, `--output`) are neither copied nor
  hashed, and edits made while a run is going reach neither its workspaces nor
  its key. Details in
  [docs/PERFORMANCE_STRATEGY.md](docs/PERFORMANCE_STRATEGY.md#what-the-project-hash-covers).
  `--no-cache` or `cache.enabled = false` turns it off.

Next on the roadmap is coverage-guided test selection (run only the tests that
exercise a mutant).

## Security model

Mutants are arbitrary code compiled and executed on your machine — the same
trust model as running your own test suite, but zentinel still constrains the
blast radius: mutant workspaces are sandboxed per worker, environment is
reduced to a minimal allowlist, and all report/cache writes are confined to the
project root (symlink escapes are rejected). Details in
[docs/SANDBOX_SECURITY.md](docs/SANDBOX_SECURITY.md).

## AI features (opt-in)

`explain`, `suggest`, and `review-tests` are the advisory interface for
explaining a surviving mutant or drafting the missing test. These are advisory
only — they never gate a run, are disabled by default (`ai.enabled = false`,
`remote_allowed = false`), and the context built for a provider passes through
a redaction layer (secret-pattern and path redaction with an audit trail). This
release ships only the deterministic built-in `stub` provider; the `local` and
`remote` provider modes are reserved and fail with
`ZNTL_AI_PROVIDER_UNAVAILABLE` rather than answer with stub output. The
deterministic pipeline never requires a network.

## Documentation

User docs:
[CLI](docs/CLI_SPEC.md) ·
[Configuration](docs/CONFIG_SPEC.md) ·
[Mutation operators](docs/MUTATOR_SPEC.md) ·
[Report formats](docs/REPORT_FORMAT.md) ·
[Doctest](docs/DOCTEST_SPEC.md) ·
[Error codes](docs/ERROR_CODES.md)

Contributor docs:
[Architecture](docs/ARCHITECTURE.md) ·
[Style](docs/STYLE.md) ·
[Invariants](docs/INVARIANTS.md) ·
[ADRs](docs/adr/)

Full documentation index: [docs/README.md](docs/README.md).

zentinel runs on itself: `scripts/dogfood.sh`.

## Contributing

Contributions are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md) for how to
build, test, and submit changes, and [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)
for community expectations. Found a security issue? Please follow
[SECURITY.md](SECURITY.md) — don't open a public issue. Release history is in
[CHANGELOG.md](CHANGELOG.md).

## License

[MIT](LICENSE)
