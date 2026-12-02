# Internal API Contracts

This document defines the expected internal module boundaries for zentinel. Exact Zig syntax may evolve, but agents must preserve these contracts unless a task explicitly changes them and updates this document.

## Layer Registry

All future `src/**/*.zig` files must declare `// Layer: <layer>` in the first comment block. Every future Zig source file under `src/` must declare one layer:

```zig
// Layer: deterministic_core
```

Valid layers:

| Layer | Owns | May Import |
| --- | --- | --- |
| `deterministic_core` | Pure or deterministic mutation, source mapping, command parsing, selection, classification, and data-model logic. | `std` and other `deterministic_core` modules. |
| `pipeline_orchestration` | Command-level flow that wires deterministic core modules to boundary adapters. | `deterministic_core`, `side_effect_adapter`, `presentation_adapter`, and report model modules needed for orchestration. |
| `side_effect_adapter` | Filesystem, process execution, sandbox workspace, cache storage, and concrete report writing. | `deterministic_core` models and adapter-local helpers. |
| `presentation_adapter` | CLI, CI, and editor-facing routing and user output surfaces. | `pipeline_orchestration`, `deterministic_core` command/config/report types, and presentation helpers. |
| `advisory_adapter` | AI provider, prompt, redaction, and advisory response handling. | Deterministic report/context artifacts and advisory-local helpers. |

Forbidden Import Edges:

- `deterministic_core` -> `pipeline_orchestration`
- `deterministic_core` -> `side_effect_adapter`
- `deterministic_core` -> `presentation_adapter`
- `deterministic_core` -> `advisory_adapter`
- `mutators/*` -> `runner`, `sandbox`, `report`, `cli`, or `ai/*`
- `report` -> `runner`, `sandbox`, process execution, or AI providers
- `runner` -> backend generation or mutator modules
- `ai/*` -> mutators, backend generation, runner classification, cache-key construction, or deterministic result writers

These layer names are architecture contracts, not package names. If a file's responsibility changes, update the layer declaration and dependency map in the same task.

## Module Export Hub

`src/root.zig` is the `zentinel` library module root and the deterministic-core module-export hub (ADR-0009). Tests reach code through `@import("zentinel")`, so every new deterministic-core module must be re-exported from `src/root.zig`, and the shared CLI command dispatch lives there because deterministic-core modules may not import presentation adapters.

Side-effect adapters are not re-exported from `src/root.zig`, because that would make the deterministic-core hub import an adapter. An adapter that needs direct tests is wired as its own build module instead: `src/exec.zig` (wall-bounded process execution with process-group teardown and interrupt forwarding) is the `zentinel_exec` module, imported by the CLI and by the tests.

Because nearly every source task must touch it, `src/root.zig` is a project-wide `allowed_files` scope exception, like the task-control files and the gap registries. A task need not list `src/root.zig` in its `allowed_files`; it may edit `src/root.zig` to re-export the deterministic-core modules it introduces and to wire shared dispatch. These edits are limited to module re-exports and dispatch wiring — not unrelated product logic — and the architecture-layer validator still forbids deterministic-core from importing adapter layers.

## Module Dependency Direction

Allowed dependency direction:

```text
main
  -> cli
    -> command
    -> config
    -> check_command
    -> run_command
    -> list_mutants_command
    -> report

check_command
  -> command
  -> config
  -> zig_version

run_command
  -> command
  -> config
  -> zig_version
  -> ast_backend
  -> test_selection
  -> sandbox
  -> runner
  -> mutant_runner
  -> report

ast_backend
  -> source_map
  -> mutant
  -> mutators/*

mutant_runner
  -> sandbox
  -> runner
  -> report
  -> mutant
```

Forbidden dependency direction:

- `mutant` importing CLI modules
- `report` running commands
- `runner` generating mutants
- `runner` implementing command-string parsing instead of using `command`
- mutators importing AI modules
- deterministic core importing AI provider adapters

## Shared Command Parser Contract

`src/command.zig` owns parsing configured command strings into argv.

Rules:

- parsing is pure and separately tested
- `zentinel check` validates command syntax through this module
- `runner` executes the parsed argv returned by this module
- no implementation path invokes a shell to interpret configured command strings
- shell features rejected by `docs/CONFIG_SPEC.md` stay rejected before any process is spawned

## Allocator Contract

All non-trivial functions that allocate must accept an allocator explicitly.

Rules:

- no hidden global allocators
- tests use `std.testing.allocator` where practical
- ownership is documented in function names or comments when not obvious
- returned owned memory must be freed by the caller
- long-lived structures expose `deinit`

## Error Contract

Use a central error model once implementation reaches error-reporting tasks.

Required fields for reportable errors:

```text
code
phase
message
path
line
column
command
evidence
```

Error code format:

```text
ZNTL_<AREA>_<NAME>
```

Examples:

```text
ZNTL_CONFIG_UNKNOWN_KEY
ZNTL_ZIG_UNSUPPORTED_VERSION
ZNTL_SANDBOX_PATCH_MISMATCH
```

See `docs/ERROR_CODES.md`.

## Core Types

### `SourceSpan`

Required fields:

```text
file: project-relative path
byte_start: usize
byte_end: usize
line_start: u32
column_start: u32
line_end: u32
column_end: u32
```

Rules:

- byte offsets are authoritative
- line and column are 1-based
- `byte_start <= byte_end`
- spans must be validated against the source buffer before patching

### `Mutant`

Required fields:

```text
id
display_id
backend
backend_version
backend_stability
operator
operator_stability
span
original
replacement
expected_compile
equivalent_risks
```

Rules:

- durable `id` is derived by the deterministic `m_...` algorithm in `docs/ARCHITECTURE.md` (`m_ + first_26_chars(lowercase_unpadded_crockford_base32(sha256(canonical_mutant_bytes)))` over the fixed field order `zentinel.mutant.v1`, `backend_version`, `project_relative_file`, `operator`, `span_start`, `span_end`, `original`, `replacement`); implementations must not invent a different hash, encoding, or field order
- `display_id` is assigned after canonical sorting for report rendering and is stable only within that report
- `backend_version` is the deterministic backend contract string used for identity and cache keys, for example `ast.v1.zig-0.17.1`
- `backend_version` remains internal and is not emitted in report v1 or AI context v1
- `backend_stability` is `stable` or `experimental`; `operator_stability` is `stable`, `preview`, or `experimental`
- `replacement` is exact source text for AST-backed mutants
- one mutant contains exactly one source change

### `CommandResult`

Required fields:

```text
original_command
argv
cwd
environment_policy
shell
phase
status
exit_code
timed_out
failure_kind
stdout_excerpt
stderr_excerpt
duration_ms
skip_reason
```

Rules:

- excerpts are bounded
- durations are normalized in snapshots
- `shell` is `false` for stable configured command execution
- `argv` is produced only by `src/command.zig`
- `failure_kind` distinguishes compile errors, assertion/test failures, compiler crashes, timeouts, skips, and successful commands
- command order follows config/test selection order
- baseline command results cannot be skipped in report v1
- skipped mutant command results carry a deterministic non-empty `skip_reason`

### `MutationResult`

Required fields:

```text
mutant_id
status
mode
commands
evidence
```

Rules:

- status is derived only from command results and patch validity
- AI cannot modify status
- compile errors are distinct from invalid patch generation
- fail-fast behavior records skipped commands as command results with `status = skipped`, not as an implicit counter

## Public Function Shape

Prefer small modules with pure functions first.

Expected module entry points:

```text
config.loadAndValidate(allocator, path) -> Config
zig_version.validate(discovered, required) -> VersionStatus
ast_backend.generate(allocator, project, config) -> []Mutant
test_selection.select(allocator, mutant, project, config) -> TestPlan
sandbox.apply(allocator, project, mutant) -> Sandbox
runner.run(allocator, command, options) -> CommandResult
mutant_runner.run(allocator, mutant, test_plan, options) -> MutationResult
report.writeJson(allocator, report, writer) -> void
```

Names may vary, but responsibilities must not cross module boundaries.

`MutationResult` must include `classifier_source`, a closed enum that names the deterministic authority used for the result: runner command evidence, patch validation, sandbox validation, backend contract validation, or documented skip policy. `classifier_source` is internal evidence for report construction; it must not be populated from AI output.

## Deterministic Sorting Contract

All public APIs returning lists must document their ordering. If no domain order exists, use lexicographic project-relative paths followed by source offsets and stable names.

## Testing Contract

Every module must have:

- direct unit tests for pure logic
- fixture tests for filesystem/process behavior
- deterministic output snapshots for user-visible text or JSON
