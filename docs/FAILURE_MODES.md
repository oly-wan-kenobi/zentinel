# Failure Modes

This document catalogs concrete failure modes zentinel must classify, report, or recover from. It defines the named failures the implementation and tests should cover.

## How This Document Works

Failure modes are numbered `F-NNN`. Numbers are stable and never reused.

Each failure mode has:

- a stable number
- a name
- the phase where it occurs
- the expected zentinel outcome
- related error code or result status
- invariants stressed
- required test surface

## Catalog

**F-001. Zig executable missing**
- *Phase.* Zig version.
- *Expected outcome.* Fatal for the commands that require the external Zig binary — `check`, `run`, and `doctest` (see `CLI_SPEC.md` § External Zig binary requirement for the authoritative grouping); `list-mutants` (embedded `std.zig.Ast` parser) and `init` do not need it. `zentinel check` exits `2` before project analysis with `ZNTL_ZIG_NOT_FOUND`; `zentinel version` records this as non-fatal environment status on stderr while still exiting `0`.
- *Code/status.* `ZNTL_ZIG_NOT_FOUND`.
- *Invariants stressed.* I-006, I-014.
- *Required test surface.* Version-policy test with stubbed missing Zig.

**F-002. Unsupported Zig version**
- *Phase.* Zig version.
- *Expected outcome.* Clear diagnostic explaining the pinned Zig `0.17.1` policy. The commands that require the external Zig binary (`check`, `run`, `doctest`) fail before project analysis; `zentinel version` reports the mismatch as non-fatal environment status.
- *Code/status.* `ZNTL_ZIG_UNSUPPORTED_VERSION`.
- *Invariants stressed.* I-006.
- *Required test surface.* Version-policy test with stubbed older version.

**F-003. Config parse error**
- *Phase.* Config.
- *Expected outcome.* Config validation fails with source location when available.
- *Code/status.* `ZNTL_CONFIG_PARSE_ERROR`.
- *Invariants stressed.* I-014.
- *Required test surface.* Config parser fixture.

**F-004. Unknown or unsupported config key**
- *Phase.* Config.
- *Expected outcome.* Config validation fails without silently ignoring the key.
- *Code/status.* `ZNTL_CONFIG_UNKNOWN_KEY`.
- *Invariants stressed.* I-005, I-014.
- *Required test surface.* Config parser fixture.

**F-005. Experimental backend requested without opt-in**
- *Phase.* Config.
- *Expected outcome.* Config validation fails and AST remains default.
- *Code/status.* `ZNTL_CONFIG_EXPERIMENTAL_BACKEND`.
- *Invariants stressed.* I-005.
- *Required test surface.* Backend config test.

**F-006. Project has no eligible sources**
- *Phase.* Project model.
- *Expected outcome.* `run` fails with exit code `2` after source discovery and before the baseline: a run with nothing to mutate is a configuration problem, not a clean result, even under `--fail-on-survivors`. `check` and `list-mutants` do not fail (`list-mutants` lists `0 mutants`). A diff scope (`--changed-only`, `--diff`, `--scope-files`) that leaves no source in a project that has some is not this failure: it is the advisory `ZNTL_DIFF_SCOPE_EMPTY` and a 0-mutant run.
- *Code/status.* `ZNTL_PROJECT_NO_SOURCES`.
- *Invariants stressed.* I-001.
- *Required test surface.* Project model fixture.

**F-007. Backend parse error**
- *Phase.* Backend.
- *Expected outcome.* Backend reports parse failure with file context and emits no mutants for that file. The diagnostic carries the file, the 1-based line and column of the offending token, and a stable label (a `std.zig.Ast` error tag such as `expected_expr`). A file whose `(`, `[` or `{` nest deeper than 256 levels is refused the same way with the label `nesting_too_deep` and the position of the first bracket past the limit, before it reaches Zig's recursive parser, which would overflow the stack on it. A file holding an expression deeper than 32768 levels (a chain of operators or `else if` links; `zig ast-check` itself overflows near 16,000) is refused with the label `expression_too_deep` and the position of the statement or element that holds it. Below these limits, parsing and lowering run on a stack sized for the file, so a deep but valid file is never a crash. `run` and `list-mutants` stop with exit code `2`; such a file can be listed under `project.exclude`.
- *Code/status.* `ZNTL_BACKEND_PARSE_ERROR`.
- *Invariants stressed.* I-001, I-014.
- *Required test surface.* AST backend fixture; real-binary test of the located message and of a file past the nesting limit.

**F-008. Source mapping failed**
- *Phase.* Backend.
- *Expected outcome.* Candidate is rejected or reported as internal backend failure; no approximate span is emitted.
- *Code/status.* `ZNTL_BACKEND_SOURCE_MAPPING_FAILED`.
- *Invariants stressed.* I-002, I-008, I-011.
- *Required test surface.* Source-map guardrail test.

**F-009. Mutator invalid candidate**
- *Phase.* Mutator.
- *Expected outcome.* Mutant is classified as invalid or generation fails with a mutator diagnostic.
- *Code/status.* `ZNTL_MUTATOR_INVALID_CANDIDATE`, `invalid`.
- *Invariants stressed.* I-011.
- *Required test surface.* Mutator contract test.

**F-010. Sandbox creation failed**
- *Phase.* Sandbox.
- *Expected outcome.* Run stops before applying mutants. This covers the run's locked workspace container (`.zig-cache/zentinel/workspaces/<run_id>` and its `.lock` file) and the unmutated workspace copy the baseline runs in: when either cannot be created nothing can be judged, and the run exits `4` before any command is executed. That includes a `.zig-cache` (or `.zig-cache/zentinel/workspaces`) that leaves the project root through a symlink: no workspace is created and nothing is deleted through it, and the message names the link. A per-mutant workspace that cannot be created classifies that one mutant `invalid`, and a run with any `invalid` mutant exits `4`.
- *Code/status.* `ZNTL_SANDBOX_CREATE_FAILED`.
- *Invariants stressed.* I-007.
- *Required test surface.* Sandbox error-path test.

**F-011. Patch original text mismatch**
- *Phase.* Sandbox.
- *Expected outcome.* Mutant is not applied and failure is reported as invalid or sandbox error.
- *Code/status.* `ZNTL_SANDBOX_PATCH_MISMATCH`.
- *Invariants stressed.* I-008, I-011.
- *Required test surface.* Patch mismatch fixture.

**F-012. Patch span out of range**
- *Phase.* Sandbox.
- *Expected outcome.* Mutant is not applied and failure is reported as invalid.
- *Code/status.* `ZNTL_SANDBOX_PATCH_OUT_OF_RANGE`, `invalid`.
- *Invariants stressed.* I-008, I-011.
- *Required test surface.* Patch bounds test.

**F-013. Baseline failed**
- *Phase.* Runner.
- *Expected outcome.* Mutation execution stops and report records baseline failure. The baseline runs in an unmutated workspace copy, so this includes a suite that passes in the project root but not in a copy of it (it depends on something a copy leaves out, see `docs/SANDBOX_SECURITY.md` Workspace Policy); stderr then states that the command passes in the project root, lists what was not copied (zentinel's own root `.zig-cache` aside), and points at `project.workspace_siblings` for inputs beside the root, because otherwise every mutant would fail for that reason and be counted as killed.
- *Code/status.* `ZNTL_RUNNER_BASELINE_FAILED`, run-level `baseline_failed`.
- *Invariants stressed.* I-001.
- *Required test surface.* Runner baseline-failure fixture; real-binary test of a suite that passes only outside a workspace copy.

**F-014. Mutant killed**
- *Phase.* Runner.
- *Expected outcome.* Mutant result is `killed`. A crash of the code under test (a safety panic, a segmentation fault) is a test failure and kills the mutant, whether the command is `zig test`, `zig build test`, `zig run`, or a test binary run directly; how the direct child process ended does not make it a compiler crash (`docs/REPORT_FORMAT.md`, Command Evidence).
- *Code/status.* `killed`.
- *Invariants stressed.* I-001, I-003.
- *Required test surface.* Fixture where selected tests fail only after mutation; classification tests for a crash under each command form; real-binary test of a mutant that panics under `zig run`.

**F-015. Mutant survived**
- *Phase.* Runner.
- *Expected outcome.* Mutant result is `survived`.
- *Code/status.* `survived`.
- *Invariants stressed.* I-001, I-012.
- *Required test surface.* Fixture with an intentional missing assertion.

**F-016. Mutant compile error**
- *Phase.* Runner.
- *Expected outcome.* Mutant result is `compile_error`.
- *Code/status.* `compile_error`.
- *Invariants stressed.* I-010, I-011.
- *Required test surface.* Fixture where replacement creates a Zig compile failure.

**F-017. Mutant timeout**
- *Phase.* Runner.
- *Expected outcome.* Mutant result is `timeout` with command and timeout evidence, including the output captured before the deadline. The deadline bounds the command's total wall time even when it has closed its output pipes. A command whose direct process exited in time is not a timeout because a descendant kept its output open or kept writing to it. At the deadline the command's process group gets SIGTERM, then SIGKILL after a grace period (`docs/SANDBOX_SECURITY.md`, Process Teardown).
- *Code/status.* `ZNTL_RUNNER_TIMEOUT`, `timeout`.
- *Invariants stressed.* I-001, I-014.
- *Required test surface.* Runner timeout test with controlled command; executor tests for a command that keeps writing, one that closes its pipes, one whose descendant outlives it, one whose descendant keeps writing after it exited, one that cleans up on SIGTERM and one that ignores SIGTERM.

**F-018. Report schema violation**
- *Phase.* Report.
- *Expected outcome.* Report writing fails before emitting a public artifact or emits a clearly invalid internal diagnostic in tests.
- *Code/status.* `ZNTL_REPORT_SCHEMA_ERROR`.
- *Invariants stressed.* I-014.
- *Required test surface.* Report schema contract test.

**F-019. Cache key mismatch**
- *Phase.* Cache.
- *Expected outcome.* Cache entry is ignored or invalidated; stale result is not reused.
- *Code/status.* `ZNTL_CACHE_KEY_MISMATCH`.
- *Invariants stressed.* I-013.
- *Required test surface.* Cache key property test.

**F-020. AI disabled**
- *Phase.* AI.
- *Expected outcome.* AI command fails clearly without affecting deterministic reports.
- *Code/status.* `ZNTL_AI_DISABLED`.
- *Invariants stressed.* I-004.
- *Required test surface.* AI CLI/config test.

**F-021. AI response invalid**
- *Phase.* AI.
- *Expected outcome.* Advisory output is rejected; deterministic evidence remains unchanged. A response field of the wrong JSON type, a label outside the command's label family, control characters, and hidden-instruction text (matched after whitespace and invisible-character normalization) are all rejected. The code is used only for provider output: a context that fails zentinel's own validation gate (for example an absolute path that survived redaction) fails with `ZNTL_AI_CONTEXT_INVALID` before any provider is called, and a malformed report is F-027 / F-029.
- *Code/status.* `ZNTL_AI_RESPONSE_INVALID`; `ZNTL_AI_CONTEXT_INVALID` for a rejected context.
- *Invariants stressed.* I-004, I-014.
- *Required test surface.* Stub provider malformed response test; context-gate rejection test.

**F-022. Doctest block invalid**
- *Phase.* Doctest.
- *Expected outcome.* Doctest reports invalid block with line number and no AI interpretation.
- *Code/status.* `ZNTL_DOCTEST_INVALID_BLOCK`.
- *Invariants stressed.* I-016.
- *Required test surface.* Doctest block parser test.

**F-023. Doctest output mismatch**
- *Phase.* Doctest.
- *Expected outcome.* Doctest case fails with normalized expected/actual evidence.
- *Code/status.* `ZNTL_DOCTEST_SNAPSHOT_MISMATCH`.
- *Invariants stressed.* I-015, I-016.
- *Required test surface.* Doctest snapshot test.

**F-025. Nondeterministic repeated report**
- *Phase.* Verification.
- *Expected outcome.* Verification fails and task returns to implementation or property-test author.
- *Code/status.* Verification failure.
- *Invariants stressed.* I-002, I-003, I-015.
- *Required test surface.* Repeat-run comparison fixture.

**F-026. AI provider not allowed or not available**
- *Phase.* AI.
- *Expected outcome.* Advisory command fails before prompt construction and does not call the provider. A mode that policy allows but that has no adapter in this version (`local`, `remote`) also fails, before the report is read; it is never answered with stub output.
- *Code/status.* `ZNTL_AI_PROVIDER_NOT_ALLOWED`; `ZNTL_AI_PROVIDER_UNAVAILABLE` for a mode without an adapter.
- *Invariants stressed.* I-004.
- *Required test surface.* AI CLI provider override test; binary-level test that `--ai-provider local` fails and prints nothing on stdout.

**F-027. Mutation AI report missing, unreadable, too large, or malformed**
- *Phase.* AI.
- *Expected outcome.* Mutation advisory command that requires a deterministic report fails as a usage error, with a distinct code for each cause: the path does not exist; it exists but cannot be read; it exceeds the 256 MiB advisory read limit (a report of realistic size, well past 1 MiB, loads); or it is not a well-formed report (not JSON, no `mutants` list, or a field the command reads is missing, mistyped, outside its enum, a non-conforming ID, or carries control characters). Report values are validated, never defaulted.
- *Code/status.* `ZNTL_AI_REPORT_NOT_FOUND`, `ZNTL_AI_REPORT_UNREADABLE`, `ZNTL_AI_REPORT_TOO_LARGE`, `ZNTL_AI_REPORT_INVALID`.
- *Invariants stressed.* I-004, I-014.
- *Required test surface.* AI CLI report-path test covering each cause, including a report larger than 1 MiB.

**F-028. Mutation AI target missing**
- *Phase.* AI.
- *Expected outcome.* Mutation advisory command fails when the requested durable mutant ID or report-local display ID does not resolve to exactly one mutant in the selected report. A display ID is plain decimal digits (no sign, leading zero, or separator); a ref matched by two mutants is ambiguous and fails rather than selecting the first.
- *Code/status.* `ZNTL_AI_TARGET_NOT_FOUND`.
- *Invariants stressed.* I-003, I-004.
- *Required test surface.* AI CLI mutant-ref resolution test.

**F-029. Doctest AI report missing, unreadable, too large, or malformed**
- *Phase.* Doctest AI.
- *Expected outcome.* `zentinel doctest explain` fails as a usage error when its selected deterministic doctest report is missing; when nothing is at the default path the error is followed by a hint naming how to save a report. The unreadable, too-large, and malformed causes use the same distinct codes as F-027, for every doctest AI command, including a report named with `--input-report` for `doctest suggest` / `suggest-missing`. A case whose `status` or `kind` is missing or outside the report enum makes the report malformed; the value is never echoed.
- *Code/status.* `ZNTL_AI_REPORT_NOT_FOUND`, `ZNTL_AI_REPORT_UNREADABLE`, `ZNTL_AI_REPORT_TOO_LARGE`, `ZNTL_AI_REPORT_INVALID`.
- *Invariants stressed.* I-004, I-014, I-016.
- *Required test surface.* Doctest AI CLI report-path test covering each cause.

**F-030. Doctest case ref missing or ambiguous**
- *Phase.* Doctest AI.
- *Expected outcome.* Doctest command fails when a durable `dt_...` ID or anchor-line source ref does not resolve to exactly one case. A source ref with a label must match the case's label; a ref matched by more than one case is ambiguous and fails rather than selecting the first.
- *Code/status.* `ZNTL_DOCTEST_CASE_NOT_FOUND`.
- *Invariants stressed.* I-016.
- *Required test surface.* Doctest CLI and doctest AI case-ref resolution tests.

**F-031. Doctest suggestion doc path missing**
- *Phase.* Doctest AI.
- *Expected outcome.* `zentinel doctest suggest` and `zentinel doctest suggest-missing --file` fail before provider invocation when the target docs path is not an existing project-relative documentation file; a directory is not a documentation file.
- *Code/status.* `ZNTL_DOCTEST_DOC_NOT_FOUND`.
- *Invariants stressed.* I-004.
- *Required test surface.* Doctest AI CLI docs-path test.

**F-032. Mutant compiler crash**
- *Phase.* Runner.
- *Expected outcome.* Mutant result is `compiler_crash` with command evidence and bounded compiler output. Only evidence that the Zig compiler itself crashed counts: a Zig process that ended without an exit status while compiling, or the build runner reporting that a step running the Zig compiler ended abnormally. A crash of the code under test is a kill (F-014), and a command that could not be started is not a crash (F-042).
- *Code/status.* `ZNTL_RUNNER_COMPILER_CRASH`, `compiler_crash`.
- *Invariants stressed.* I-001, I-021.
- *Required test surface.* Mutant runner fixture that simulates abnormal Zig compiler termination distinct from compile diagnostics; classification tests built from captured Zig 0.17.1 output of a compiler crash under `zig test`, `zig run` and `zig build test`.

**F-033. Allocator mutator escapes target allocator boundary**
- *Phase.* Mutator.
- *Expected outcome.* Candidate is rejected as invalid or blocked by fixture requirements before it can mutate the zentinel runner or harness allocator path.
- *Code/status.* `ZNTL_MUTATOR_INVALID_CANDIDATE`, `invalid`.
- *Invariants stressed.* I-007, I-011.
- *Required test surface.* Allocator mutator fixture proving only injected target allocator wrappers are mutated.

**F-034. Doctest survivor ref missing**
- *Phase.* Doctest AI.
- *Expected outcome.* `zentinel doctest explain-survivor` fails when the survivor ref does not resolve to exactly one survived entry in the selected mutation-aware doctest report.
- *Code/status.* `ZNTL_DOCTEST_SURVIVOR_NOT_FOUND`.
- *Invariants stressed.* I-004, I-016.
- *Required test surface.* Doctest survivor AI CLI survivor-ref resolution test.

**F-035. Internal reportable tool error**
- *Phase.* Internal.
- *Expected outcome.* Report v1 emits `run.status = "internal_error"` only with closed deterministic `run.error` evidence, or fails before emitting a public report when that evidence cannot be constructed.
- *Code/status.* `ZNTL_INTERNAL_INVARIANT`, `internal_error`.
- *Invariants stressed.* I-001, I-014.
- *Required test surface.* Report schema contract test for internal-error reports.

**F-036. Unknown CLI command**
- *Phase.* CLI.
- *Expected outcome.* Command dispatch fails as a usage error without running mutation, doctest, config, runner, or AI behavior.
- *Code/status.* `ZNTL_CLI_UNKNOWN_COMMAND`.
- *Invariants stressed.* I-014.
- *Required test surface.* CLI shell dispatch test.

**F-037. Known CLI command not implemented**
- *Phase.* CLI.
- *Expected outcome.* A recognized roadmap command that is not implemented in the current phase fails as a usage error and names that it is not yet available.
- *Code/status.* `ZNTL_CLI_COMMAND_NOT_IMPLEMENTED` (reserved: every command zentinel recognizes is implemented, so no current path reaches this mode; see docs/ERROR_CODES.md).
- *Invariants stressed.* I-014.
- *Required test surface.* CLI shell dispatch test for a known future command, once one exists; until then `test/error_code_parity_test.zig` pins that the code stays reserved and unused.

**F-038. Invalid CLI option**
- *Phase.* CLI.
- *Expected outcome.* Unknown, duplicated, misplaced, or missing-value options fail before command execution.
- *Code/status.* `ZNTL_CLI_INVALID_OPTION`.
- *Invariants stressed.* I-014.
- *Required test surface.* CLI option parser tests for global and command-owned options.

**F-039. Config path not found**
- *Phase.* Config.
- *Expected outcome.* Config loading fails before defaults or command validation are applied.
- *Code/status.* `ZNTL_CONFIG_NOT_FOUND`.
- *Invariants stressed.* I-014.
- *Required test surface.* Check-command config path fixture.

**F-040. Config invalid value**
- *Phase.* Config.
- *Expected outcome.* Config validation rejects the value with section/key context and does not silently normalize unsupported data.
- *Code/status.* `ZNTL_CONFIG_INVALID_VALUE`.
- *Invariants stressed.* I-005, I-014.
- *Required test surface.* Config parser validation fixture.

**F-041. Config command syntax rejected**
- *Phase.* Config.
- *Expected outcome.* Configured command strings that require shell semantics are rejected before execution.
- *Code/status.* `ZNTL_CONFIG_INVALID_COMMAND`.
- *Invariants stressed.* I-001, I-014.
- *Required test surface.* Shared command parser and `zentinel check` integration tests.

**F-042. Runner command failed in baseline context**
- *Phase.* Runner.
- *Expected outcome.* A non-mutant baseline command failure is recorded as deterministic baseline failure evidence and does not start mutant execution. This includes a command that could not be started at all (for example, its program does not exist): the baseline records it as a `failed` command with `exit_code = null` and zentinel's ``zentinel: could not run `<program>`: <error>`` note as its stderr evidence, stderr names the command, the program and the error, and the run exits `3`. It is never recorded as a compiler crash. A mutant command that cannot be started makes that mutant `invalid` with a `sandbox:` summary, and a selection preflight command that cannot be started fails its preflight, so the configured commands are used (`docs/TEST_SELECTION.md`).
- *Code/status.* `ZNTL_RUNNER_COMMAND_FAILED`.
- *Invariants stressed.* I-001, I-014.
- *Required test surface.* Baseline runner failing-command fixture; classification and mutant-runner tests for a command that cannot be started; real-binary test of a missing test program.

**F-043. Doctest unsupported executable tag**
- *Phase.* Doctest.
- *Expected outcome.* Executable doctest fences with unsupported tags produce deterministic parser diagnostics; ordinary documentation fences remain documentation-only.
- *Code/status.* `ZNTL_DOCTEST_UNSUPPORTED_TAG`.
- *Invariants stressed.* I-016.
- *Required test surface.* Doctest parser fixture.

**F-044. Doctest CLI command rejected**
- *Phase.* Doctest.
- *Expected outcome.* CLI doctest examples that invoke commands outside the doctest allowlist are rejected before execution.
- *Code/status.* `ZNTL_DOCTEST_COMMAND_REJECTED`.
- *Invariants stressed.* I-001, I-016.
- *Required test surface.* Doctest runner CLI allowlist fixture.

**F-045. Read path symlink escape**
- *Phase.* CLI / Adapter.
- *Expected outcome.* Config, source, doctest `--file`, doctest AI `--input-report`, mutation AI `--input-report`, generated workspace, scratch, and report paths are rejected before filesystem access when lexical containment passes but a symlinked component would leave the project root.
- *Code/status.* `ZNTL_CLI_INVALID_OPTION` for user-supplied read paths; source/report/workspace adapters fail with their documented deterministic error or warning surface.
- *Invariants stressed.* I-001, I-014, I-016.
- *Required test surface.* Shared symlink-containment unit test plus CLI adapter regression tests for read-side paths.
