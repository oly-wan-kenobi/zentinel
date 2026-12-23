# Report Format

zentinel reports are deterministic artifacts. They must support human diagnosis, CI gating, editor integrations, and AI advisory flows without changing meaning between runs.

## Report Types

| Format | Purpose |
| --- | --- |
| text | Default terminal output for humans. |
| json | Stable machine-readable report. |
| jsonl | Streaming or large-run processing. |
| junit | CI test-report integration for killed/survived summaries. |

`zentinel run --report <type>` prints one of these to stdout. Independently, a run writes report files to `report.output_dir` (`docs/CONFIG_SPEC.md`, Report Section): the canonical `report.json` always, plus one file per format listed in `report.formats` — `report.txt`, `report.jsonl`, `report.junit.xml`. The file contents are the same renderings described below; the text file is the default (not `--verbose`, not `--quiet`) rendering.

Each file is replaced atomically: `report.json` (or the `--output` file), each `report.formats` artifact and `cache.json` are written to a new temporary file in the same directory (`<name>.<random hex>.tmp`) and then renamed over the previous file. A reader sees the previous file or the new one, never a partial one. A write that fails (a full disk, a file size limit) removes the temporary file, leaves the previous file whole and fails the run with exit `2`. `report.json` is written first and the run stops at the first file that fails, so the files after it keep the previous run's contents too. Only a process killed during the write can leave a temporary file behind.

JSON is the canonical report format.

## Text Encoding

Every report zentinel writes is valid UTF-8: `report.json`, the JSONL report, the JUnit report, the text report, the `list-mutants` listing in both formats, and the doctest reports (`zentinel doctest --format json` and the `zentinel doctest --mutate` report, `docs/DOCTEST_SPEC.md`). Strings that come from the project can hold any bytes: a file name, source text in `original`, `replacement` and `diff`, a configured command, captured output. Each byte that is not part of a valid UTF-8 sequence (a stray or truncated byte, an overlong encoding, an encoded surrogate) is written as one U+FFFD REPLACEMENT CHARACTER, and valid text is written unchanged. The replacement is deterministic and applies to every string field, so a JSON string is never written as an array of numbers. It changes only what is written: the durable mutant `id` is still derived from the original bytes.

The JUnit report is also well-formed XML 1.0 whatever the data holds. Besides the replacement above, every character XML 1.0 does not allow becomes U+FFFD: the C0 control characters other than tab, line feed and carriage return, and U+FFFE and U+FFFF. DEL (U+007F) becomes U+FFFD too. This applies to attribute values and element text alike. `&`, `<`, `>`, `"` and `'` are written as entity references, and in attribute values tab, line feed and carriage return are written as character references (`&#9;`, `&#10;`, `&#13;`) so that a parser reads them back unchanged.

## JSON Envelope

```json
{
  "schema_version": "zentinel.report.v1",
  "run": {
    "id": "run_19adc5be000_6b651e0ac1a03fc1",
    "status": "completed",
    "error": null,
    "zentinel_version": "0.1.0",
    "zig_version": "0.17.1",
    "command": "zentinel run",
    "config_hash": "sha256:4b7d8e3f0a2c9b1d6e5f708192a3b4c5d6e7f8091a2b3c4d5e6f708192a3b4c5",
    "project_root": "<project>",
    "started_at": "<normalized>",
    "duration_ms": 0
  },
  "baseline": {
    "status": "passed",
    "commands": [
      {
        "command": {
          "original": "zig build test",
          "argv": ["zig", "build", "test"],
          "cwd": "<project>",
          "environment_policy": "minimal",
          "shell": false
        },
        "phase": "baseline",
        "status": "passed",
        "exit_code": 0,
        "timed_out": false,
        "failure_kind": "none",
        "duration_ms": 0,
        "evidence": {
          "stdout_excerpt": "",
          "stderr_excerpt": "",
          "failure_summary": ""
        },
        "skip_reason": null
      }
    ]
  },
  "diagnostics": {
    "cache": {
      "enabled": false,
      "mode": "disabled",
      "hits": 0,
      "misses": 0
    }
  },
  "summary": {
    "total": 0,
    "killed": 0,
    "survived": 0,
    "compile_error": 0,
    "compiler_crash": 0,
    "timeout": 0,
    "skipped": 0,
    "invalid": 0
  },
  "mutants": []
}
```

`run.id` has the form `run_<start time in ms since the Unix epoch, lowercase hex>_<16 lowercase hex chars of random nonce>`, for example `run_19adc5be000_6b651e0ac1a03fc1`. The nonce keeps two runs started in the same millisecond apart. The schema pattern is `^run_[A-Za-z0-9_]+$`, so consumers should treat the id as an opaque token rather than parse it.

`run.id`, `started_at`, and `duration_ms` are observation metadata. They may be real in normal reports, but snapshots, cache comparisons, dogfood repeated-run checks, and release acceptance checks must normalize them before comparing reports.

All deterministic fields outside observation metadata must match for the same repository content, config, Zig version, backend, safety mode, command, and selected tests.

`diagnostics.cache` is the only cache-related field in report v1. It is optional until cache behavior exists, but any report that records cache behavior must use this object instead of adding ad hoc top-level fields. Cached/uncached report comparisons may ignore only `diagnostics.cache` and observation metadata.

`run.status` is the run-level outcome:

| Status | Meaning |
| --- | --- |
| `completed` | Baseline completed and mutant execution/reporting reached a deterministic terminal state. |
| `baseline_failed` | Baseline tests failed before any mutant execution. |
| `internal_error` | zentinel could not produce normal mutant results because it violated an internal contract or hit an unrecoverable implementation error; this is a tool failure, not a mutant result. |

`summary` counts only entries in `mutants`. For `run.status = baseline_failed`, `baseline.status` is `failed`, `mutants` is empty unless a future schema explicitly supports partial execution, and all summary counts are zero.

The baseline runs in every mode the run evaluates mutants in (the `--mode` override, else the configured `zig.modes`). A mutant can only be `killed` in a mode where the unmutated tests pass in that mode. Each configured command runs once per mode, mode-major in canonical order (`Debug`, `ReleaseSafe`, `ReleaseFast`, `ReleaseSmall`), with the same optimize flag the mutant commands receive (`-O<mode>` for `zig test`, `-Doptimize=<mode>` for `zig build`, using the pinned compiler's spelling: `debug`, `safe`, `fast`, `small`). `Debug` adds no flag, so a default single-mode run records exactly the configured commands. A failing baseline command in any mode makes the run `baseline_failed`. The executed prefix, ending at the failing command, is kept in `baseline.commands`, and the command's `argv` shows the mode it ran in.

Baseline command timeout is a baseline failure. If any baseline command records `status = "timeout"`, the report must use `run.status = "baseline_failed"`, `baseline.status = "failed"`, preserve the timed-out command evidence with `timed_out = true` and `exit_code = null`, omit mutant execution, and keep every summary count at zero. The CLI exit code remains `3` because mutation execution is blocked by the baseline.

`run.error` is required in every report. For `run.status = completed` and `run.status = baseline_failed`, it is `null`. For `run.status = internal_error`, it is a closed object with required `code`, `message`, and `phase` fields plus an optional bounded `details` array of strings. The `code` must be a stable documented error code such as `ZNTL_INTERNAL_INVARIANT`; generic internal-error text without a stable code violates D-302. `run.error` must be derived from deterministic tool evidence and must not contain AI-generated explanation.

For `run.status = internal_error`, `mutants` may be empty or may contain a deterministic partial prefix that still validates as ordinary mutant entries. `summary` counts only the `mutants` entries present in the report. If the internal error occurs before baseline command evidence exists, `baseline.status` is `not_run` and `baseline.commands` is empty. Otherwise, `baseline.status` remains the observed deterministic baseline state.

Report v1 does not support skipping the baseline. `baseline.status = "not_run"` is allowed only for `run.status = internal_error` before baseline command evidence exists; it is not a cache-backed baseline skip. Any future cache-backed baseline skip requires a new documented proof contract before a writer may emit it.

## Report Validation

JSON Schema validation checks report shape, required fields, closed objects, enums, and supported conditional state shapes. It is not the only report oracle: deterministic semantic validation must also verify derived invariants, including that `summary.total` equals the number of `mutants`, per-status summary counts match the `mutants` entries, report-local `display_id` values follow canonical ordering, baseline-failed reports keep `mutants` empty with zero counts, semantic validator must reject `baseline.status = "not_run"` with non-empty `mutants`, and repeated-run normalization ignores only documented observation metadata.

## Mutant Entry

`id` is the durable mutant reference. `display_id` is a report-local compact index assigned after canonical sorting; it is valid as a short selector only with the report that produced it.

```json
{
  "id": "m_01hr7p6h0v2fj3drdzt9k2a0xe",
  "display_id": 42,
  "backend": "ast",
  "backend_stability": "stable",
  "operator": "comparison_boundary",
  "operator_stability": "stable",
  "file": "src/range.zig",
  "span": {
    "byte_start": 310,
    "byte_end": 312,
    "line_start": 12,
    "column_start": 13,
    "line_end": 12,
    "column_end": 15
  },
  "original": ">=",
  "replacement": ">",
  "diff": [
    "- if (idx >= items.len) return error.OutOfBounds;",
    "+ if (idx > items.len) return error.OutOfBounds;"
  ],
  "expected_compile": "compiles",
  "result": {
    "status": "survived",
    "mode": "Debug",
    "commands": [
      {
        "command": {
          "original": "zig test src/range.zig",
          "argv": ["zig", "test", "src/range.zig"],
          "cwd": "<project>",
          "environment_policy": "minimal",
          "shell": false
        },
        "phase": "mutant",
        "status": "passed",
        "exit_code": 0,
        "timed_out": false,
        "failure_kind": "none",
        "duration_ms": 15,
        "evidence": {
          "stdout_excerpt": "",
          "stderr_excerpt": "",
          "failure_summary": ""
        },
        "skip_reason": null
      }
    ],
    "phase": "mutant",
    "duration_ms": 15,
    "evidence": {
      "stdout_excerpt": "",
      "stderr_excerpt": "",
      "failure_summary": ""
    },
    "skip_reason": null
  },
  "test_selection": {
    "strategy": "same_file",
    "selected": [
      {
        "file": "src/range.zig",
        "name": "get returns element",
        "line": 18
      }
    ],
    "commands": [
      "zig test src/range.zig"
    ],
    "preflight_commands": [],
    "fallback_used": false
  },
  "advisory": {
    "equivalent_risks": [
      "tests do not exercise equality case"
    ],
    "ai": null
  }
}
```

`diff` is an array of lines: every source line the mutated span touches, each prefixed `- `, followed by the same lines with the replacement applied, each prefixed `+ `. One element is exactly one line and never contains a newline, so a span or replacement that crosses lines (for example a multi-line `errdefer` block) produces several `- ` or `+ ` elements. The line ending is not part of an element: a source with CRLF line endings gives the same elements as one with LF. `original` and `replacement` carry the exact, possibly multi-line, text, line endings included.

## Result Status

| Status | Meaning |
| --- | --- |
| `killed` | Selected tests failed for the mutant after baseline passed. |
| `survived` | Selected tests passed for the mutant. |
| `compile_error` | Mutated project failed to compile. |
| `compiler_crash` | Zig compiler process crashed, panicked, or terminated abnormally while compiling a syntactically valid mutant. |
| `timeout` | Test command exceeded configured timeout. |
| `skipped` | Mutant was not executed for a deterministic documented reason. |
| `invalid` | zentinel generated an invalid patch or violated a backend contract. |

Each mutant result must name the deterministic classifier source in existing evidence fields. Runner-owned statuses use structured command evidence; `invalid` uses patch, sandbox, or backend contract evidence; `skipped` uses a deterministic skip reason. For `invalid`, `failure_summary` starts with one of `patch:`, `sandbox:`, or `backend:`. `result.skip_reason` is required and non-null when `result.status = "skipped"`; all other result statuses set `result.skip_reason = null`. Report v1 must not add an open classifier field or use AI text to classify correctness.

Baseline failure is a run-level state (`run.status = baseline_failed`), not a mutant result status.

`compiler_crash` is distinct from `compile_error` and `invalid`. A normal Zig diagnostic for a mutated project is `compile_error`; a zentinel-generated malformed patch or backend contract violation is `invalid`; an abnormal Zig compiler panic/crash while compiling an otherwise syntactically valid mutant is `compiler_crash` with command evidence and bounded compiler output.

## Command Evidence

Every command recorded in `baseline.commands` or a mutant `result.commands` must use the same structured command object:

```json
{
  "original": "zig test src/range.zig",
  "argv": ["zig", "test", "src/range.zig"],
  "cwd": "<project>",
  "environment_policy": "minimal",
  "shell": false
}
```

`original` is the configured or selected command text for diagnosis. `argv` is the parsed execution shape from `src/command.zig`; `argv[0]` must be non-empty. Stable Phase 1 execution must set `environment_policy` to `minimal` and `shell` to `false`.

Each command result records `phase`, `status`, `exit_code`, `timed_out`, `failure_kind`, `duration_ms`, bounded evidence, and `skip_reason`. Entries under `baseline.commands` must use `phase = "baseline"` and cannot be skipped in report v1. Entries under mutant `result.commands` must use `phase = "mutant"`. Mutant fail-fast records commands that were not executed with `status = "skipped"` and a non-empty deterministic `skip_reason`; executed commands use `skip_reason = null`.

`failure_kind` distinguishes `compile_error` from test assertion failure when a command exits non-zero. It is `none` for passed commands, `compile_error` for normal Zig compile diagnostics, `test_failure` for failed tests/assertions after compilation succeeds, `compiler_crash` for abnormal compiler termination, `timeout` for timed-out commands, and `skipped` for deterministic fail-fast skips. Verdicts come from evidence: how the command ended, which program ran (`argv[0]` names the Zig compiler when its last path component is `zig`, or `zig.exe` in any letter case), and whole lines of its captured output that start in column 0, never substrings, as printed by the pinned Zig 0.17.1.

A command that could not be run at all (its program could not be started, for example because it does not exist) produced no evidence about the code. It is `status = "failed"`, `failure_kind = "test_failure"`, `exit_code = null`, and its `stderr_excerpt` is zentinel's one-line account, ``zentinel: could not run `<argv[0]>`: <error name>``. It is never `passed` and never `compiler_crash`. In the baseline it fails the run with `ZNTL_RUNNER_COMMAND_FAILED`; for a mutant it makes the result `invalid` with a `sandbox:` summary, because the environment failed, not the mutant (`docs/FAILURE_MODES.md`, F-042).

A command whose process ended without an exit status (killed by a signal, stopped, or an unknown termination) has `exit_code = null`. How it ended does not say which program crashed, so:

- If `argv[0]` is not the Zig compiler (a test binary run directly, a script, any other program), the code under test crashed: `status = "failed"`, `failure_kind = "test_failure"`.
- `zig test`, `zig build` and the other compiling subcommands run the compiled code in a child process and report its crash themselves, exiting normally (`error: the following test command terminated with signal ABRT:`), so a Zig process that itself ended without an exit status is the compiler crashing: `compiler_crash`.
- `zig run` replaces itself with the compiled program, so a panic in the program ends the command exactly as a compiler crash would. The program ran when the command wrote anything to stdout (the compiler never does) or printed a source-located stack-trace frame, a line `<path>:<line>:<col>: 0x<hex> in <function> (<module>)` (the pinned compiler is a stripped release build and cannot); that is `test_failure`. Without either, it is `compiler_crash`.

A command that exits non-zero is classified from its output:

- Compile evidence (a compiler diagnostic `<path>:<line>:<col>: error: ...` or `error: N compilation errors`) that belongs to a different Zig invocation than one whose tests ran makes the command `compile_error`, in whatever order the invocations ran. This covers a multi-step command, such as a script that runs `zig test a.zig` and then `zig test b.zig`, where one step does not compile and another still runs its tests. Within one stream, a test binary's output runs from the test runner's first progress line (`N/M <test name>...`, printed when its stderr is not a terminal, which zentinel guarantees; the name is a fully qualified one, such as `main.test.adds`, `main.test_0` or `main.decltest.add`, so a script's own `1/2 building the tests` is no such line) to its summary (`N passed; M skipped; K failed.` or `All N tests passed.`) or to the driver's `error: the following test command ...` line; compile evidence outside every such region, in a stream that also holds such a summary or driver line, is a separate invocation's. Compile evidence after a stream's last `Build Summary: ...` line is a later invocation's too. What a test prints inside its own binary's output never counts, nor does a diagnostic-shaped line on the other stream.
- Under the build runner (`zig build test`, recognized by its `failed command: ...` or `Build Summary: ...` line), the command is otherwise `compile_error` exactly when the runner printed `error: N compilation errors`. This holds even when another test artifact still built and passed, so that the Build Summary also carries a `tests passed` clause: a mutant that does not compile in one artifact is not a kill. Without that line, the command is `compiler_crash` (with its non-zero `exit_code` kept) when a step that ran the Zig compiler ended abnormally: the runner's `error: process terminated with signal <NAME>`, `error: process stopped with signal <NAME>` or `error: process terminated unexpectedly` line for the step, followed by its `failed command: ` line whose first word is the Zig compiler. A crashing test (`error: '<test name>' terminated with signal ABRT with stderr:`) and a crashing step that runs the project's own program are the code under test and stay `test_failure`, as does every other failure after compilation, whatever a failing test printed (the runner indents a failing test's own output, so text a test quotes cannot form these lines).
- For a direct `zig test`, evidence that the test binary ran is otherwise decisive and gives `test_failure`: the driver's `error: the following test command ...` line, or the runner's completion summary. A panicking test prints no summary, only the driver line. Without such evidence, a compiler diagnostic line gives `compile_error`.
- With none of these lines (for example a custom non-Zig command), a non-zero exit stays `test_failure`.

The source line the compiler echoes under a diagnostic is free to contain `passed;` or `tests passed`; because only whole lines count, it cannot change the classification. The detection is deterministic and derived only from captured command output. AI output must not populate or override this field.

A baseline compiler crash uses `status = "compiler_crash"`, `failure_kind = "compiler_crash"`, and `run.status = "baseline_failed"`. zentinel treats abnormal Zig termination during baseline as deterministic baseline failure evidence, not as an internal zentinel error.

Command output excerpts are bounded by `docs/SANDBOX_SECURITY.md`: stdout and stderr excerpts are each limited to 4096 bytes after normalization. An excerpt of a longer stream keeps the stream's beginning and its end (a failing command's first diagnostics and its final summary or last stack frames), and the middle is replaced by one line that reads exactly `[zentinel: N bytes omitted]`, where `N` is the decimal number of normalized bytes left out, with a newline before and after it; the excerpt, that line included, is at most 4096 bytes. Each kept part is cut on a line boundary when that keeps at least half of the part's share, otherwise on a UTF-8 character boundary. When the kept beginning does not end with a newline, the newline before the marker is zentinel's, so the text right before the marker is a cut point, not necessarily the end of a line the command wrote. A timed-out command's excerpts hold the output it produced before the deadline. A command that writes more than the capture bound is not failed for it: its status comes from its exit status, and the captured stream carries one `[zentinel: <n> bytes of output omitted]` line where the middle was dropped. Normalization (hex pointer addresses and absolute paths replaced with stable placeholders) is applied at capture so excerpts are deterministic across runs and machines, with one exception that Zig's build runner causes; see [Repeated-Run Comparison](#repeated-run-comparison).

## Selection Preflight Evidence

`test_selection.preflight_commands` is the canonical report location for generated selected-command preflight evidence. It is required and may be an empty array when every selected command came from the configured baseline command set.

Generated same-file commands that were not part of `baseline.commands` must appear in `test_selection.preflight_commands` before they can classify a mutant. Each preflight entry uses the shared structured command object with `phase = "selection_preflight"` and records deterministic status, exit code, timeout flag, failure kind, duration, bounded evidence, and skip reason. A generated selected command may classify a mutant only when its corresponding preflight entry has `status = "passed"`, `failure_kind = "none"`, and `skip_reason = null`; generated command construction/parsing failures are recorded as skipped preflight evidence with a deterministic non-null `skip_reason`.

Like the baseline, the preflight runs in every mode the run evaluates mutants in. The generated command runs once per mode on the unmodified project, in canonical mode order, with the same optimize flag the mutant commands receive. It stops at the first mode whose preflight does not pass, and each executed run becomes one `preflight_commands` entry whose `argv` shows its mode. `Debug` adds no flag, so a default single-mode run records exactly one entry. Selection is shared by every mode, so the generated command may classify a mutant only when its preflight passed in every evaluated mode; otherwise the fallback below applies to all modes. A generated command that is already one of the configured baseline commands needs no preflight, because the baseline already ran it in every mode.

If generated-command preflight fails, times out, or crashes the compiler, the generated command cannot classify the mutant. zentinel must fall back to the configured command set, record `fallback_used = true`, and keep the failed preflight evidence in `test_selection.preflight_commands`. The mutant result is classified from the configured commands, not marked `skipped` solely because the generated-command preflight failed.

## Stability Fields

`backend_stability` describes the backend that produced the mutant. Valid values are `stable` and `experimental`; the AST backend is stable, while ZIR is experimental until promoted by a future ADR and release criteria.

`backend_version` is intentionally omitted from report v1 public mutant entries. It remains internal identity/cache evidence and must not be added to report v1 without a schema-versioned report change.

report v1 has no backend-specific diagnostics namespace. Experimental ZIR inventories, source-mapping notes, and compiler-internal diagnostics must remain out-of-report artifacts until a future schema task adds a closed namespaced field.

The `result.mode` field is single-valued; mode-matrix reporting adds optional `result.mode_matrix` fields only as an additive `zentinel.report.v1` extension and preserves existing `result.mode` semantics. If those semantics must change, the work requires a new report schema version.

`operator_stability` describes the mutator operator. Valid values are `stable`, `preview`, and `experimental` as defined by `docs/MUTATOR_SPEC.md`. Preview operators may appear only when explicitly enabled by config or task scope; they are never part of the default stable minimum product.

## Text Output Style

Default text output should prioritize actionable survivors:

```text
survived 42 comparison_boundary src/range.zig:12
  - if (idx >= items.len) return error.OutOfBounds;
  + if (idx > items.len) return error.OutOfBounds;
  selected tests: zig test src/range.zig
  equivalent risk: tests do not exercise equality case
```

Summary should be compact:

```text
1 mutant: 0 killed, 1 survived
```

The summary line always states `killed` and `survived`, then names every other status that decided at least one mutant, in the fixed order `compile_error`, `compiler_crash`, `timeout`, `skipped`, `invalid`, so the parts add up to the total:

```text
18 mutants: 8 killed, 7 survived, 3 compile_error
```

Avoid making percentage score the headline.

Values from the report data are written so that each stays on its line and none can drive a terminal: a file name, an operator, a `diff` line, a selected command, an equivalent risk, a baseline command, a run error code and message. In each:

- line feed, carriage return and tab are written as `\n`, `\r` and `\t`;
- every other C0 control character and DEL is written as `\xNN` (two lowercase hex digits, `\x1b` for ESC);
- a C1 control character (U+0080 to U+009F) is written as `\u{NN}` (`\u{9b}`);
- each byte that is not part of a valid UTF-8 sequence is written as U+FFFD (Text Encoding);
- everything else is written unchanged.

So a file named `src/x.zig:1<LF>0 mutants: 0 killed, 0 survived` is shown as `src/x.zig:1\n0 mutants: 0 killed, 0 survived` and cannot forge a summary line. The `run` progress lines, the `list-mutants` text listing and every stderr message that names a project file found by discovery or by the workspace copy use the same escaping (`docs/CLI_SPEC.md`). The JSON and JUnit reports keep these characters, encoded only as their formats require (Text Encoding).

## JUnit Output

JUnit output is a CI integration format derived from the same canonical report data. It is not the canonical mutation report.

The default JUnit mode is diagnostic:

- emit one `<testsuite name="zentinel.mutation">`
- emit one `<testcase>` per mutant in canonical report order
- set each testcase `classname` to `zentinel.mutant`
- set each testcase `name` to `<display_id> <operator> <file>:<line_start>`
- set the `classname` of run-level testcases (`baseline`, `internal_error`) to `zentinel.run`
- add testcase `<properties>` for `mutant_id`, `backend`, `backend_stability`, `operator`, `operator_stability`, `status`, `expected_compile`, `phase`, command count, and each command's original text, argv, cwd, environment policy, shell flag, command status, command phase, and skip reason
- write bounded deterministic evidence to `<system-out>` or `<system-err>` with normalized durations in snapshots: for a mutant, the stdout and stderr excerpts of the command that decided its result, i.e. the first executed command that did not pass (a survivor, whose commands all passed, has none); for a failed baseline, each non-passed command's status and original text followed by its stderr excerpt in `<system-err>`, and its stdout excerpt in `<system-out>`

Status mapping in diagnostic mode:

| Status | JUnit representation |
| --- | --- |
| Mutant `killed` | Passing testcase with `status=killed` property. |
| Mutant `compile_error` | Passing testcase with `status=compile_error` property. |
| Mutant `compiler_crash` | Testcase with `<error type="zentinel.compiler_crash">`. |
| Mutant `survived` | Passing testcase with `status=survived` property. |
| Mutant `skipped` | Testcase with `<skipped message="deterministically skipped"/>`. |
| Mutant `timeout` | Testcase with `<error type="zentinel.timeout">`. |
| Mutant `invalid` | Testcase with `<error type="zentinel.invalid">`. |
| Run `baseline_failed` | A single testcase named `baseline` (classname `zentinel.run`) with `<error type="zentinel.baseline_failed">`; mutant testcases are omitted when no mutants ran. |
| Run `internal_error` | A single testcase named `internal_error` (classname `zentinel.run`) with `<error type="zentinel.internal_error">` carrying the run error message; mutant testcases are omitted. |

When the strict CI option `--fail-on-survivors` is enabled, survived mutants additionally emit `<failure type="zentinel.survived">`. This is the only mode where survivors are represented as JUnit failures. The diagnostic default must not claim that the project unit tests failed when the mutation report only shows surviving mutants.

Suite counts are derived from emitted testcases:

- `tests`: testcase count
- `failures`: survived testcase count only in strict survivor-failing mode
- `errors`: timeout, compiler_crash, invalid, baseline_failed, and internal_error testcase count
- `skipped`: skipped testcase count
- `time`: normalized in snapshots and never used for deterministic comparisons

## Ordering

Reports must sort mutants by canonical candidate ordering:

1. file
2. byte start
3. byte end
4. operator
5. replacement
6. backend

Summary counts are derived from the sorted entries.

## Repeated-Run Comparison

Repeated-run comparisons use the canonical JSON report after normalizing:

- `run.id`
- `run.started_at`
- `run.duration_ms`
- `baseline.commands[*].duration_ms`
- per-command and per-mutant duration fields

No other deterministic result, candidate, ordering, schema, or evidence field may differ without an explicit documented reason. The one documented reason today is the build-runner exception under [Evidence excerpt normalization](#evidence-excerpt-normalization): the `stderr_excerpt` of a `zig build` command that reports a failing test can differ between runs.

### Evidence excerpt normalization

Captured `stdout_excerpt` and `stderr_excerpt` values are normalized **at capture**, before they enter the report, so two real runs over the same project — including runs where a mutant is killed via a panic or assertion stack trace — produce byte-identical excerpts. The comparison therefore treats excerpts as stable deterministic fields rather than ignoring them. The normalization replaces exactly three classes of run- and machine-specific content with fixed placeholders:

- the OS thread id in a panic header (`thread 10558 panic: ...`) becomes `thread <tid> panic: ...`
- hex pointer addresses (`0x` followed by hex digits, e.g. ASLR stack-trace addresses) become `0x<addr>`
- absolute path tokens (a `/`-rooted run at the start of the excerpt or after whitespace, e.g. a stack-trace `…/file.zig:line:col` entry) become `<path>`

Surrounding prose is preserved; excerpts are normalized, never dropped. Because normalization happens before the 4096-byte bound, the cut points and the omitted byte count are themselves deterministic (a wider address in one run cannot shift a cut). The runner applies this via `report.normalizeExcerpt`, so `normalizeForComparison` and `equivalentIgnoringTiming`/`evidenceEqual` all observe the same deterministic excerpt bytes.

**Exception: a failing test under Zig's build runner.** On the pinned Zig 0.17.1, `zig build` runs a test binary in its server mode and reads the binary's stderr and its test-result messages from two pipes at once. When a test fails, the build runner attaches to that test the stderr it has read *so far* and prints it in the test's indented `error: '<test>' failed:` block (likewise for the `leaked N allocations:` and `logged N errors:` blocks). Bytes of that stderr that are still in transit when the result message is handled are printed later, unindented and above the step's `error:` lines, together with the stderr the build runner attributes to no test (the output of tests that ran after the last failing one). Where the split falls depends on scheduling: it can fall in the middle of a line, and it differs between runs; on a loaded machine, or with `--jobs` above 1, it happens more often (when measured, 2 of 24 plain `zig build test` runs split it, with four running at once). The same bytes are reported, but in a different place. zentinel cannot restore the original order. The build runner trims the newlines at the split, so whether the split fell between lines or inside one is lost, and the late bytes cannot be told apart from the unattributed stderr they are printed with. For such a command, the `stderr_excerpt` can therefore differ between two runs over the same project. When the output is longer than the bound, so can the excerpt's omitted byte count and cut points. Everything else stays repeatable: `status`, `failure_kind`, `exit_code` and the mutant's result come from the build runner's own lines and exit status, which the split does not move. Not affected: a passing `zig build` command, a build step that fails to compile, and a direct `zig test` command, whose test binary writes to a single inherited stderr.

## Schema Compatibility

Breaking report changes require:

- new `schema_version`
- migration note in docs
- contract tests for both old reader behavior, if supported, and new writer behavior

Advisory AI fields may grow under `advisory.ai` without changing deterministic result semantics.

## Executable Example

This contract is executable documentation (`docs/DOCTEST_POLICY.md`). `zentinel doctest` runs the command and validates the documented JSON report fields as a supported subset (`json expected subset`), so the canonical report envelope cannot silently drift from this document. The command mutates the small committed sample project under `test/fixtures/integration/sample`, in the copy of the repository every CLI doctest runs in.

The example is skipped on Windows (`skip:windows`). There the nested run's workspaces sit inside the doctest's own copy of the repository, which puts the test binary Zig builds for the sample past the 260-character path limit of Windows process creation, so the baseline cannot start.

```bash cli skip:windows
zentinel --root test/fixtures/integration/sample run --report json
```

```json expected subset
{
  "schema_version": "zentinel.report.v1",
  "run": {
    "status": "completed"
  }
}
```
