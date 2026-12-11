# Performance Strategy

zentinel should feel fast without hiding evidence. Performance work must preserve deterministic IDs, ordering, reports, and result semantics.

## Goals

- minimize repeated Zig compilation work
- run independent mutants in parallel
- reuse safe caches
- stop early when a mutant is killed if configured
- select relevant tests without losing diagnostic clarity
- provide benchmark evidence for regressions

## Caching Strategy

Cache keys must include:

- zentinel version
- Zig version
- Zig compiler cache namespace metadata when local or global Zig cache configuration can affect observable results
- backend name and backend version
- operator name
- source file content hash
- project hash: every discovered source, plus a digest of every other input a mutant's workspace can observe (see "What the project hash covers" below). A verdict depends on the tests as much as on the mutated source: without this, strengthening a test would keep serving the old `survived`. A project entry that cannot be read is in no workspace and so in no key; if a `project.workspace_siblings` input cannot be read, the run uses no result cache rather than a key that could miss a change.
- config hash
- test command
- mode
- relevant environment normalization

### What the project hash covers

At its start a run copies the project once, into `.zig-cache/zentinel/workspaces/<run_id>/snapshot`. Every workspace of the run (the baseline, each selection preflight, each mutant) is copied from that snapshot, the discovered sources are read from it, and its digest is computed in the same pass from the bytes written. Copy and key are one walk with one exclusion list, so the key covers exactly what a workspace receives:

- each regular file: its path, its content, and whether it is executable;
- each symlink the copy recreates (a relative target that stays inside the project): its path and target;
- each directory that is empty in the copy: its path.

Left out of the snapshot, and therefore of every workspace and of the key:

- directories named `.zig-cache`, `zig-out` or `.git`, at any depth;
- symlinks with an absolute target or one that leaves the project, and entries that are not regular files, directories or symlinks;
- files and directories zentinel's process may not read (each is named in a stderr warning): a test run as the same user could not read them in the project either. An unreadable discovered source stops the run instead;
- zentinel's own outputs: `cache.directory`, `report.output_dir`, and an explicit `--output` file together with the files beside it named `<output>.<suffix>` (the temporary files of a write). A test that reads under these locations does not find them in a workspace.

A file saved while a run is going (an editor, a `git checkout`) reaches no workspace of that run and does not change its key: the run tests, and caches, the tree it started with.

`project.workspace_siblings` entries are not part of the snapshot: they are linked beside every workspace, never copied, so tests read them live. The key therefore covers everything a test can read through such a link:

- every file of the sibling tree (path, content, executable bit), every directory, every symlink's target, and every special file's path, `zig-out` included. The only directories left out are those named `.git` or `.zig-cache`, at any depth: VCS metadata and Zig's build cache, which change on every build without being test inputs;
- for a symlink inside a sibling, also what it resolves to: a file's content, or, for a directory outside the sibling, that directory's tree, followed at most 8 links deep;
- a sibling that is a single file: its content.

An entry that cannot be read, a link cycle, or more than 1,000,000 entries in all disables the result cache for the run, with a stderr note naming the path. Because siblings are read live, a run takes their digest at its start and again at its end, and stores none of its results when it changed in between (a stderr note says so); the results of the next run with unchanged siblings are stored as usual.

Cache keys use `backend_version` values such as `ast.v1.zig-0.17.1` rather than a loose backend name when backend mapping, patch generation, or Zig coupling can affect observable results.

Cache entries may store:

- baseline pass result
- generated mutant list
- individual mutant execution result
- parsed source metadata
- test discovery metadata

Cache entries must not store:

- AI output as deterministic evidence
- results from unsupported Zig versions
- data keyed only by file path without content hash

## Zig Cache Reuse

Compilation cost is the primary performance constraint for zentinel. Incremental reuse must use Zig's build cache safely instead of forcing full rebuilds for every mutant.

zentinel should preserve and reuse Zig's own cache where safe:

- use stable cache directories
- avoid deleting project `.zig-cache`
- isolate mutant workspace outputs, local `.zig-cache`, and `zig-out` paths per worker or per mutant when they are writable
- avoid cross-mutant source contamination

Mutant workspaces may share compiler cache inputs only when source content hashes make reuse safe. Result reuse is valid only when the cache key covers source content, config, Zig version, mode, selected test command, backend/operator metadata, and any Zig cache namespace inputs that affect command behavior. A warm Zig build cache may reduce compile time, but it must not change report statuses, ordering, or evidence. Report v1 still requires baseline execution unless a future schema or ADR defines fresh-cache proof.

## Measured Evidence (2026-06, zentinel self-profile)

Profiling zentinel against its own source tree (16-core Apple Silicon, Zig 0.16.0) replaced assumption with measurement and chose the first speed lever:

| Per-mutant cost component (`zig build test`, fresh local cache) | Time | Share |
| --- | --- | --- |
| workspace tree copy (caches excluded) | 0.07 s | ~0.1% |
| cold compile + test | 46.5 s | ~99.7% |
| ↳ test *execution* alone (warm re-run, nothing recompiled) | 31.3 s | — |
| ↳ compile portion (cold − warm) | ~15 s | — |
| cleanup (`deleteTree` of a 518 MB cache) | 0.06 s | ~0.1% |

Warm *local* cache savings after a one-file mutation: `cache.zig` ~0%, `report.zig` ~9%, `root.zig` ~0%. The global compiler cache is already shared (only `ZIG_LOCAL_CACHE_DIR` is per-workspace), so std is warm regardless. **Conclusion: a shared warm cache saves only 0–9% on a real mutant** — test execution dominates and a mutated file re-invalidates most of the many per-test-file build artifacts. Workspace copy and cleanup are negligible, so copy-on-write workspaces are not worth it either.

Because per-mutant wall-clock is effectively fixed, the highest-payoff lever is reducing the mutant **count**. Diff-scoped runs do this, opt-in and default off (`run --changed-only` / `--diff <ref>` / `--scope-files`): they restrict mutation to a resolved set of project-relative files. Git derivation lives only in the CLI adapter; the deterministic core applies it as a candidate filter alongside operator/mutant filters, leaving the discovered file set (and thus `projectHash`, same-file selection, and the source index) complete. Scoping omits out-of-scope mutants and never changes a retained mutant's verdict, so a full-scope run is byte-for-byte identical to an unscoped run (proven in `test/diff_scope_test.zig`).

Result-cache *reuse* (skipping unchanged mutants across runs) is wired. With `cache.enabled = true` (the default) and without `--no-cache`, a single-mode run serves a mutant from `<cache.directory>/results/` when its whole key matches, including the project hash over every workspace input above, and runs only the rest. Multi-mode runs compute keys but do not reuse results.

The report's `diagnostics.cache` counts the mutants served from the store as `hits` and every mutant run fresh as `misses`, whatever its verdict (a timeout or a crash is run, and is never stored). Its `mode` is `read_write` whenever the store is read and written (a single-mode run with the cache enabled), also in a report whose baseline failed, where both counts are zero.

Only a `killed`, `survived` or `compile_error` verdict is stored, with every command result behind it. An entry is served only if it is one zentinel could have stored for that mutant: the current entry schema, the run's mode, the mutant's own id, mutant-phase command results with a non-empty argv and consistent status, failure kind, timeout flag and skip reason, and a verdict equal to the one those command results classify to (the verdict is recomputed, never taken from the entry). Any other entry, including an unparseable or truncated one, is a miss: the mutant runs, and the entry is deleted (or replaced by the fresh verdict).

The store is bounded. At the end of each run it keeps every entry that run read or wrote, and of the other entries the 4096 most recently used; it deletes the rest. Serving an entry counts as a use (it updates the entry's modification time), so a project whose mutants outnumber the bound keeps all of its current entries and is fully served on the next unchanged run; only entries no recent run has touched age out. The bound is fixed (not configurable); removing `<cache.directory>/results` clears the store.

## Parallel Worker Architecture

```text
candidate list (stable order)
  -> scheduler assigns work
  -> worker applies one mutant in sandbox
  -> worker runs selected tests
  -> worker emits result
  -> collector sorts by canonical order
  -> reporter writes deterministic output
```

Worker count must not affect:

- mutant IDs
- final report order
- summary counts
- cache keys

Concurrent workers must not write to the same local workspace, local `.zig-cache`, or `zig-out` directory. Each worker or mutant gets a dedicated writable workspace and output directory. Sharing is allowed only for read-only inputs or content-addressed compiler cache entries that cannot be corrupted by concurrent writes.

## Mutation Scheduling

Scheduling may optimize for:

- expected runtime
- cached results first
- file locality
- operator priority
- fail-fast configuration

Scheduling decisions must be internal. Reports remain sorted by canonical mutant order.

## Fail-Fast Behavior

Supported fail-fast levels:

| Level | Behavior |
| --- | --- |
| `off` | Run all selected commands. |
| `per_mutant` | Stop commands for a mutant once killed. |
| `run_on_baseline_failure` | Stop entire run when baseline fails. |
| `run_on_invalid` | Stop entire run on internal invalid mutant. |

Default:

```text
per_mutant + run_on_baseline_failure
```

Fail-fast must record skipped commands in result evidence.

## Test Impact Analysis

Impact analysis should start conservative:

1. same-file tests
2. package/build target tests
3. dependency graph tests
4. historical signal

AI must not decide impact. AI may later explain why selected tests missed behavior.

## Benchmark Strategy

Benchmarks should measure:

- mutant generation time
- baseline test time
- per-mutant execution overhead
- cold versus warm Zig build-cache behavior
- cache hit rate
- report serialization time
- worker scaling efficiency

Benchmark fixtures:

- tiny project for overhead
- medium project for realistic source traversal
- allocator/error-heavy project for semantic mutators
- dogfood subset for real zentinel behavior

Benchmark output must be machine-readable and stable enough for trend comparison.

## Budget Authority

The numeric CI smoke budgets below are the established budgets; `scripts/check_perf_budgets.py` verifies this document still records them.

Concrete initial budgets exist for:

- fixture dogfood runtime
- selected production dogfood runtime
- doctest runtime
- benchmark smoke runtime

Initial CI smoke budgets (wall-clock ceilings for a single smoke run; conservative and revisable by a later performance-budget task):

| CI smoke job | Initial budget |
| --- | --- |
| fixture dogfood runtime | 30 seconds |
| selected production dogfood runtime | 180 seconds |
| doctest runtime | 60 seconds |
| benchmark smoke runtime | 120 seconds |

These are ceilings, not targets: a job that finishes faster is fine; a job that exceeds its budget fails the smoke check. The budgets bound wall-clock time only; the machine-readable benchmark output (`zentinel.benchmark.v1`) records normalized summary counts and the equivalence verdicts, never durations, so trend comparison stays deterministic.

Later dogfood and CI tasks must use those documented budgets or create a prerequisite performance-budget task before claiming completion.

## Performance Invariants

- Correctness and determinism outrank speed.
- Cached and uncached runs must produce equivalent reports except for `diagnostics.cache` and durations.
- Parallel and serial runs must produce equivalent reports except for durations.
- A timeout is a deterministic result with recorded command evidence.
- No performance optimization may skip baseline verification in report v1. A future schema or ADR must define fresh-cache proof before baseline skipping is allowed.
