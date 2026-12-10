# Changelog

All notable changes to zentinel are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).
While zentinel is pre-1.0, the public surface (CLI, config, report schemas) may
change between minor versions; breaking changes are called out here.

## [Unreleased]

### Changed (breaking)

- **zentinel now requires Zig 0.17.1** (ADR-0010 supersedes ADR-0007). Zig
  0.16.0 is no longer supported. Update `[zig] version` in `zentinel.toml` to
  `"0.17.1"`.
- The AST/ZIR `backend_version` identity strings now embed `0.17.1`, so every
  durable `m_`/`dm_`/`ds_` mutant id and every result-cache key changes. Results
  cached under Zig 0.16.0 are not reused. Regenerate any baselines keyed by
  mutant id.
- `--mode`/mode-matrix runs pass Zig 0.17's canonical optimize spellings
  (`-Ofast`, `-Doptimize=safe`, ...) instead of the deprecated
  `-OReleaseFast`/`-Doptimize=ReleaseSafe` aliases. zentinel's own mode
  names in config and reports are unchanged.

### Fixed

- **The result cache no longer serves stale verdicts after a test changes.**
  The cache key covered only the mutated sources (`project.include`), so after
  strengthening a test to kill a surviving mutant, a re-run still reported
  `survived` from the cache. The key now covers every input a mutant's
  workspace can observe: tests, build files, helpers, and the contents of
  `workspace_siblings`. Existing cache entries are re-keyed automatically and
  simply miss once.
- **`timeout_ms` now bounds a test command's total wall time, and teardown
  kills its whole process tree.** `std.process.run` applies the timeout to
  each read of the command's output, so a command that kept printing (for
  example `zig build` progress from a mutant stuck in a loop) never timed out.
  On teardown it killed only the direct child, orphaning the build runner and
  test binary below it. A fork user reported a mutant that ran 100 minutes
  against a 30 s timeout and reached 42.9 GB RSS. Test, doctest and git
  commands now run through `src/exec.zig`, which uses one absolute deadline
  and kills the command's process group. Because those groups no longer get
  the terminal's Ctrl-C, zentinel forwards SIGINT/SIGTERM/SIGHUP to them
  before exiting. Ported from jaidaken's fork.
- **The same-file selection preflight now runs in every evaluated mode.**
  When selection narrows a mutant to its file's own tests
  (`zig test <file>`), zentinel first checks that this command passes on
  unmodified code. That check ran only in Debug. If the file's tests were
  red only under, for example, ReleaseFast, and the configured suite did not
  cover them, every ReleaseFast mutant in that file was reported `killed`
  whatever the mutation. The preflight now runs once per mode, stopping at
  the first failing mode, and the narrowed command is used only if it passed
  in all of them. Otherwise selection falls back to the configured suite.
  Default single-mode Debug runs are unchanged.
- **Real reports now validate against `schemas/report.v1.schema.json`.** The
  schema required `run.id` to match `^run_[A-Za-z0-9]+$`, but zentinel emits
  `run_<hex ms>_<16-hex nonce>` (a second underscore). Every report from a real
  `zentinel run` therefore failed schema validation. Tests used fixed ids that
  never went through the generator. The pattern is now `^run_[A-Za-z0-9_]+$`.
  It accepts every id previously accepted, so consumers only need the updated
  schema file.
- **The baseline now runs in every mode mutants are evaluated in.** Before,
  the baseline always ran in Debug, while `--mode`/`zig.modes` mutant
  commands received an optimize flag. A suite that was already red under,
  for example, ReleaseFast (a test relying on runtime safety checks)
  passed the Debug baseline, and then every mutant in that mode was
  reported `killed`, inflating the mutation score. Such a run now ends
  `baseline_failed` (exit 3), with the failing mode's command as evidence.
  Default single-mode Debug runs are unchanged.
- **Zig version discovery now probes the compiler the tests actually run.**
  `zig version` ran in zentinel's own working directory with the full
  developer environment, while test commands run in the project root with the
  minimal environment. With a per-directory toolchain manager (asdf, mise,
  `.zig-version` wrappers) or a `--root` other than the current directory,
  zentinel could validate and record one Zig version while the tests ran
  another. Discovery now runs in the effective project root with the minimal
  environment and bounded output. Ported from SamiSoftB's fork.
- **`cache.directory` can no longer point outside the project.** It was not
  validated like `report.output_dir`, so `directory = "../x"` let `run` write
  result-cache entries outside the project root. The store also prunes
  (deletes) old entries there. An absolute or `..` cache directory is now
  rejected with `ZNTL_CONFIG_INVALID_VALUE`. One that leaves the project
  through a symlink gets no result cache for that run.
- **Advisory AI commands load real reports and name the real problem.** The
  report an AI command reads was capped at 1 MiB, which a few hundred mutants
  exceed, and every load failure, including a report that was merely too
  large or not JSON, was reported as `ZNTL_AI_REPORT_NOT_FOUND` or blamed on
  the provider as `ZNTL_AI_RESPONSE_INVALID`. The limit is now 256 MiB and
  each cause has its own code: `ZNTL_AI_REPORT_NOT_FOUND`,
  `ZNTL_AI_REPORT_UNREADABLE`, `ZNTL_AI_REPORT_TOO_LARGE`,
  `ZNTL_AI_REPORT_INVALID`, and `ZNTL_AI_CONTEXT_INVALID` for a context that
  fails zentinel's own gate. Failures print `error[<CODE>]: <message>`.
- **AI redaction no longer rewrites ordinary paths and code, and its bypasses
  are closed.** The default patterns masked the word wherever it appeared, so
  `src/tokenizer.zig` became `src/[REDACTED]izer.zig` (in AI output and in
  ordinary CLI diagnostics), `sk-` matched inside words, and an absolute path
  swallowed the argument after it. Absolute paths written as `//home/...`,
  `-I/abs`, `~user/...`, a single segment such as `/workspace`, or a UNC path
  were not normalized, and a PEM private key leaked when it was truncated or
  split across diff lines. A `redact_patterns` entry now redacts the value
  assigned to a matching key (`API_KEY=...`, `"token": "..."`) and keeps the
  key; built-in secret shapes need a word start; the context gate rejects any
  surviving absolute path. Redaction is linear in its input (a crafted report
  could make PEM matching quadratic). **Behavior change:** a configured
  pattern no longer masks an arbitrary word outside an assignment.
- **A broken `zentinel.toml` is a config error for AI commands.** Without
  `--config`, an invalid or unreadable `zentinel.toml` was silently ignored,
  so the command ran with the project's `redact_patterns` dropped. It now
  fails like `check` and `run` do.
- **`zentinel check` rejects `ai.redact_patterns` the AI commands cannot
  apply.** An unsupported pattern passed `check` and then failed every AI
  command with a provider error. Config validation now compiles each pattern
  and reports `ZNTL_CONFIG_INVALID_VALUE`, for every command that loads the
  config. CONFIG_SPEC documents the supported syntax instead of promising
  general regex.
- **`--ai-provider local` and `remote` no longer answer with stub output.**
  No adapter exists for them yet, and the stub answered silently in their
  place. They now fail with `ZNTL_AI_PROVIDER_UNAVAILABLE`, and every
  successful AI command names the active provider mode on stderr
  (`note: advisory AI provider: stub`). stdout is unchanged.
- **AI refs resolve to exactly one entry, and report values are validated
  rather than echoed or defaulted.** `doctest explain` ignored the label of a
  source ref and picked the first of several matching cases; mutant refs
  accepted `01`, `+1` and `1_0`. A case `status` from the report was printed
  verbatim, terminal control characters in a report reached the terminal, and
  a missing or mistyped number became `0`. Ambiguous or malformed refs now fail
  with the documented not-found code, and a report with a missing, mistyped,
  out-of-enum or control-character field is `ZNTL_AI_REPORT_INVALID`.
- **Doctest AI subcommands validate their arguments.** `doctest suggest <dir>`
  was accepted, `suggest-missing <path>` and `--file` on `suggest` / `explain`
  were silently ignored, and a missing or non-JSON `--input-report` for
  `suggest` was dropped. Each is now an error. `doctest explain` with no saved
  report says how to produce one.
- **AI response validation is strict.** Wrongly typed fields are rejected
  instead of coerced, hidden-instruction markers are matched after whitespace
  and invisible-character normalization, control characters are rejected,
  `zentinel explain` no longer accepts doctest-only labels, and prose such as
  "the type system: ..." is no longer mistaken for a role label.
  `review-snapshot` no longer calls an empty actual output a wording change,
  the stub no longer tells you to add a test for a mutant that is already
  killed, and `privacy.redactions_applied` now records redactions made in
  `result.skip_reason`.

### Added

- **`[project] workspace_siblings`** (`["../core", ...]`): each named sibling
  of the project root is symlinked beside the per-mutant workspace copies,
  so a package whose build reads `../core` (a `build.zig.zon` path
  dependency, a `b.path("../x")`) builds inside every workspace. Before, such
  builds failed in every workspace, and a failing build reads as a killed
  mutant. `check` and `run` refuse an entry that is missing. Ported from
  jaidaken's fork.
- **`[test] env_passthrough`** (`["NAME", ...]`): named parent environment
  variables, such as a database URL, are copied into the minimal test
  environment. Names only; the values enter `environment_hash`, and
  `ZIG_LOCAL_CACHE_DIR` stays forced per workspace. Ported from jaidaken's
  fork.
- `zentinel init` now writes a **commented** config — each section and key has a
  short inline `#` comment explaining its purpose.
- A real JSON-Schema validation test wires `schemas/report.v1.schema.json` and
  `schemas/doctest.report.v1.schema.json` into the suite: rendered reports are
  validated against the published schemas, with negative cases proving the
  validator rejects malformed reports.

### Changed

- The pinned Zig version is declared once (`zig_version.supported_version`),
  and the numeric version check, config default and validation, `init`
  template, and backend identity strings are derived from it at compile time.
  Before this, the version classifier hard-coded the minor version and could
  drift from the declared pin.
- `zig build test` declares the directories its test discovery walks as
  configure inputs. Zig 0.17 caches the configure phase, and a newly added
  `test/**/*_test.zig` file would otherwise be skipped until the cache was
  cleared.
- CI now runs on a Linux/macOS/Windows matrix (Windows is advisory and
  non-blocking) instead of Linux only.


## [0.1.0] - 2026-06-24

Initial public release. zentinel performs mutation testing for Zig projects:
it applies small, targeted source mutations, runs your test suite against each,
and reports which mutants survived — the gaps your tests don't catch.

### Added

- **Mutation pipeline** with a stable AST backend and an experimental ZIR
  cross-check backend.
- **Mutation operators**: `arithmetic_add_sub`, `arithmetic_mul_div`,
  `equality_swap`, `comparison_boundary`, `logical_and_or`, `boolean_literal`,
  selected per project in `zentinel.toml`. See `docs/MUTATOR_SPEC.md`.
- **CLI commands**: `init`, `check`, `list-mutants`, `run`, `doctest`,
  `version`, and the opt-in advisory AI commands `explain`, `suggest`, and
  `review-tests`. See `docs/CLI_SPEC.md`.
- **Diff-scoped runs**: `--changed-only`, `--diff <ref>`, and
  `--scope-files` narrow which files are mutated without changing any verdict.
- **Reports** in `text`, `json`, `jsonl`, and `junit` formats, with versioned
  JSON schemas under `schemas/`. See `docs/REPORT_FORMAT.md`.
- **Doctest verification** (`zentinel doctest`): compiles and runs the code
  examples in your docs, with an optional `--mutate` mode. See
  `docs/DOCTEST_SPEC.md`.
- **Sandboxing**: per-worker isolated mutant workspaces, a minimal environment
  allowlist, and report/cache writes confined to the project root with
  symlink-escape rejection. See `docs/SANDBOX_SECURITY.md`.
- **Opt-in AI features**, disabled by default, with a redaction layer on
  outbound context and an audit trail. The deterministic core never requires a
  network.
- MIT license and a CI workflow gating formatting, build, tests, and a
  self-dogfood run.

### Notes

- Requires **Zig 0.16.0** exactly; see `docs/ZIG_VERSION_POLICY.md`.
- Result-cache reuse across runs (skipping unchanged mutants) is not yet wired;
  see `docs/PERFORMANCE_STRATEGY.md` and `docs/ROADMAP.md`.

[Unreleased]: https://github.com/oly-wan-kenobi/zentinel/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/oly-wan-kenobi/zentinel/releases/tag/v0.1.0
