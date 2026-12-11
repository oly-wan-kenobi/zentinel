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
- **Config validation is stricter**, so a config that loaded before may now be
  rejected with a line-numbered diagnostic: a table header must stand alone on
  its line and may appear once, an unknown table is rejected even when empty,
  integers take no leading zeros and strings no raw control bytes;
  `include`/`exclude` patterns may not use `?`, `[`, `]`, `{`, `}` (they were
  matched literally); `report.output_dir` and `cache.directory` may not be
  empty or `.`; `project.root` and `report.formats` may not be empty.
- **Test commands follow the documented grammar exactly**: a field is one bare
  or one quoted token (`bu"il"d` and `"it's"` are rejected; write `"it\'s"`),
  and control bytes are rejected.
- **`report.formats` now does what it says.** `run` writes one file per listed
  format to `report.output_dir` (`report.txt`, `report.jsonl`,
  `report.junit.xml`) beside the always-written `report.json`. With the
  default `["text", "json"]` a run now also writes `report.txt`.
- **Arguments are no longer silently ignored.** `check` and `version` reject
  unknown options and positional arguments; a repeated `--config`/`--root`
  (or `init --name`, `list-mutants --backend`, ...) is an error instead of
  last-one-wins; `--operator` for a preview operator or one not in
  `[mutators] enabled` is an error instead of `0 mutants`. All exit `2` with
  `ZNTL_CLI_INVALID_OPTION`.
- An error no command handles exits `4` with a single `error[...]` line
  instead of exit `1` with a Zig error trace.
- **The baseline now runs in an unmutated workspace copy, not in your working
  tree.** A mutant is judged in a copy of the project, so the passing baseline
  it is compared against now comes from a copy too. Test commands no longer
  leave side effects in the project root. A suite that only passes outside a
  copy (it reads `.git`, an absolute symlink, a FIFO, ...) now ends
  `baseline_failed` (exit `3`) with a stderr note that the command passes in
  the project root and a list of what the copy left out; before, such a run
  reported every mutant `killed`.
- **A run with `invalid` mutants exits `4`**, as the exit-code table always
  said, with or without `--fail-on-survivors`, and says so on stderr. It used
  to exit `0`. `--fail-on-survivors` is decided by `survived` mutants only;
  the spec now states that `timeout`, `compile_error`, `compiler_crash` and
  `skipped` never change the exit code.
- **`diff` holds one line per element.** A mutation spanning several lines (a
  multi-line `errdefer` block) used to put the whole original into one element
  with only its first line prefixed. Every line is now its own `- ` or `+ `
  element, so `diff` can have more than two entries.
- **Some control-flow mutants are no longer generated.**
  `optional_orelse_unreachable`, `error_catch_unreachable` and
  `errdefer_remove` skip a site when the mutated file could not pass Zig's
  AstGen (the replaced text was the only use of a parameter, capture, label or
  local). Those mutants could only ever be `compile_error`; about 3% of these
  operators' candidates on the Zig standard library. Mutant counts and display
  ids shift accordingly; durable `m_` ids of the remaining mutants do not.
- The result-cache key now also covers symlinks and empty directories in the
  workspace copy. Existing cache entries are re-keyed automatically and miss
  once.

### Fixed

- **A deeply nested source file no longer crashes zentinel.** Zig's parser
  recurses once per nesting level, so a file with a few thousand nested
  parentheses, brackets or braces (generated tables, fuzz corpora) ended
  `run` and `list-mutants` with a segmentation fault. A file nested deeper
  than 256 levels is now refused with `ZNTL_BACKEND_PARSE_ERROR`
  (`nesting_too_deep`, exit `2`); list it under `project.exclude` to mutate
  the rest of the project.
- **On Windows, zentinel's own output no longer defeats the result cache.**
  The cache key skips `report.output_dir` and `cache.directory`, but compared
  paths with `/` while Windows yields `\`. A report or cache directory outside
  `.zig-cache`/`zig-out` was therefore hashed, so each run changed the key the
  next run looked up. Paths are now compared and hashed with `/` on every
  platform.
- **On Windows, test commands can start programs by name again.** The minimal
  command environment carried `PATH` but not `PATHEXT`, and Windows resolves a
  bare name (`zig` to `zig.exe`) through `PATHEXT` as the spawning process
  sees it. A command that itself launched a program by name found nothing: a
  nested `zentinel` (a CLI doctest running `zentinel run`) reported
  `ZNTL_ZIG_NOT_FOUND`. `PATHEXT` is now copied on Windows, and only there.
  The result-cache key covers the command environment, so results cached by
  earlier builds are not reused on Windows.
- **`zentinel version` works on macOS.** It probed Zig with the process's
  working directory passed as a directory handle, which macOS's spawn rejects:
  a Debug build panicked and a release build reported
  `ZNTL_ZIG_NOT_FOUND` with Zig installed. The same happened to any command
  whose `--root` could not be opened.
- **`zentinel doctest` no longer ignores a broken `zentinel.toml`.** Without
  `--config`, an invalid or unreadable config was silently replaced by the
  defaults, so the documentation ran under a timeout and a Zig pin the project
  never chose. It now fails like `check` does. A project with no config still
  runs with the defaults.
- **Documentation files larger than 1 MiB can be validated.** `doctest` read
  them under the config-sized bound and reported every read failure as
  "documentation file not found". The bound is now the 64 MiB source limit,
  and an unreadable or oversized file says so.
- **`run` rejects an unusable `--output` before running.** An empty path or
  one that names a directory used to fail only when the report was written,
  after every mutant had run. An unknown `run` option is now named in the
  error.
- **Parse errors say where they are.** `ZNTL_BACKEND_PARSE_ERROR` now reads
  `could not parse source file <path>:<line>:<column>: <label>`. The backend's
  parse diagnostics also carried line 1, column 1 for every error; they now
  point at the offending token.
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
  developer environment, while test commands run under the project root with
  the minimal environment. With a per-directory toolchain manager (asdf, mise,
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
- **`--config` and `--root` work after the command**, as the docs always showed
  (`zentinel run --config ci.toml`), for `check`, `run` and `list-mutants`.
- **`--root` handling.** A root that does not exist crashed `run`,
  `list-mutants`, `doctest` and the AI commands with an error trace; a
  relative `--root ../x` or a symlinked root was refused with a misleading
  `--config` message. Every command now resolves the root the same way and
  reports `--root: could not open <path>`.
- **Config diagnostics** name the config path, the line and the key on every
  command. A config that is a directory, unreadable or over 1 MiB is
  `ZNTL_CONFIG_IO_FAILED` instead of "not found". `check` no longer passes a
  config `run` refuses (a missing `project.root`, an `output_dir` behind a
  symlink).
- **`init` cannot write a config `check` rejects.** Names and commands are
  TOML-escaped (`--name 'my\proj'`), `--test-command` must satisfy the command
  grammar, and "created zentinel.toml" is printed only after a successful
  write. Name inference reads only the top-level `.name` of `build.zig.zon`.
- **Diff-scoped runs lost files.** `--changed-only`/`--diff` dropped any path
  git quotes (spaces, quotes, non-ASCII) and never saw untracked new files;
  `--scope-files ./src/a.zig` matched nothing.
- **Source discovery.** An unreadable directory anywhere under the project
  root crashed `run` and `list-mutants`. Directories that `exclude` covers or
  no `include` pattern reaches are no longer opened, and an unreadable source
  directory is `ZNTL_SOURCE_READ_FAILED`. `exclude = ["src/gen"]` (no `/**`)
  now excludes the directory, a `**`-heavy pattern no longer takes exponential
  time, and a POSIX file name containing `\` is found.
- **The stale-workspace sweep no longer follows a symlinked `.zig-cache`**,
  where it deleted `run_*` directories outside the project.
- **`backend.default` and `project.name`.** `list-mutants` uses
  `backend.default` when `--backend` is not given; an omitted `project.name`
  defaults to the project directory name, as documented.
- **Experimental ZIR backend.** `list-mutants --backend zir` ignored
  `[mutators] enabled` and `--operator`, and dropped operators in struct field
  defaults, field types and container-level `comptime` blocks. `--backend zir`
  is now itself the opt-in, a file AstGen rejects is reported and skipped
  instead of aborting the listing, and a site ZIR does not recover is reported
  rather than silently missing.
- **Zig version check.** `0.1_7.1` and `00.017.001` were read as the pinned
  release; every version failure now says how to fix it.
- The `list-mutants` text listing stays one line per mutant when an original
  spans several lines. A top-level `-h` prints help.
- **In-project symlinks and empty directories no longer make every mutant
  "killed".** Workspace copies left out symlinks and directories without
  files, so a test that read through `testdata/current -> v2` or wrote into an
  empty `out/` failed in every workspace, and a failing test reads as a kill.
  Relative symlinks that stay inside the project and empty directories are now
  part of the copy; absolute and escaping links are still left out.
- **`timeout_ms` is enforced for a command that closes its output**, and the
  command's own exit status is used when a descendant keeps the pipes open.
  A test command that redirected its output and kept running was awaited
  without limit and then recorded as passed; one whose child held the pipes
  was recorded as a timeout although it had exited.
- **A command that prints more than 1 MiB is judged by its exit status.** It
  used to be recorded as a compiler crash, so a passing but noisy suite failed
  the baseline and noisy mutants were misclassified. Output beyond the limit
  is dropped from the middle (head and tail are kept, with a marker line).
- **Timed-out commands keep the output they produced**, in the report and in
  JUnit.
- **Compile failures are recognized from whole output lines.** Test output
  that merely contained compiler-looking text could turn a test failure into
  `compile_error`; a real compile error could be reported as `killed`.
- **`errdefer_remove` produces valid Zig** (`errdefer {}`) for every errdefer
  form.
- **Reports are reproducible when a test panics.** The OS thread id in
  `thread 12345 panic:` is normalized to `thread <tid>` in evidence excerpts.
- **JUnit output explains its verdicts.** Killed, timed-out, crashed and
  compile-error testcases carry the deciding command's output, and a failed
  baseline shows which command failed and why. Both were empty.
- **The text summary adds up.** It named only `killed` and `survived`
  (`18 mutants: 8 killed, 7 survived`); every status that decided a mutant is
  now listed (`..., 3 compile_error`).
- **`run.duration_ms` is measured.** It was always `0`.
- **Source files larger than 1 MiB** aborted `run` and `list-mutants` with
  `ZNTL_SOURCE_READ_FAILED ... StreamTooLong`. Sources now have their own
  64 MiB bound.
- The README and REPORT_FORMAT examples show the `equivalent risk:` label the
  text report prints (they said `likely focus:`).
- **A `.zig-cache` that is a symlink out of the project stops the run** (exit
  `4`, `ZNTL_SANDBOX_CREATE_FAILED`, naming the link) before any command runs.
  The run used to continue, classify every mutant `invalid`, and exit `0`.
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
- **AI redaction and response screening are linear.** A report made of runs
  that the `sk-`, `sk-ant-` or JWT matchers reject (`sk-sk-sk-...`,
  `eyJ-eyJ-...`) rescanned the run at every word start, and a mutant file
  name holding a long run of zero-width spaces made the response screen
  rescan the run at every byte: a 120 KB excerpt took 37 s, a 60 KB file name
  over two minutes. Each run is now scanned once.
- **A secret cut by a report excerpt's bound no longer leaks into AI
  context.** The runner cuts excerpts before the AI commands redact them, so
  a token cut after a few bytes of its body (`ghp_ABCDEFGHIJK` at the end of a
  4096-byte excerpt) was shorter than its shape and reached the context
  verbatim, with `redactions_applied` empty. A value prefix that runs up to
  a cut (the end of an excerpt at the cap, or an omission line) is now
  redacted whatever its length, and so are a private key's lines after an
  omission line and a token-shaped fragment right after one.
  AI_CONTEXT_SCHEMA.md said truncation could not split a secret; it now
  describes exactly what is redacted at a cut.
- **AI redaction covers the common credential forms, in every field.** A
  value redacted in `argv` stayed in `command.original` (`curl -H
  "X-Api-Key: ..." --token ...`), and `Authorization: Bearer ...`,
  `Authorization: Basic ...`, `--token value`, `API_KEY = value`,
  `{"auth.token": "..."}`, `{"token": 123456789012}`, `token:value`,
  `token: value, user: bob`, a tab-separated `TOKEN value` and a quoted value
  on the line after `=` were never redacted. Each is now (the exact shapes are
  in AI_CONTEXT_SCHEMA.md), an `Authorization`/`Proxy-Authorization` header
  is redacted whatever patterns are configured, and a context is built in two
  passes so a value redacted in one field is redacted wherever else it
  appears, including the report fields the stub echoes.
- **AI commands validate every report value they read instead of
  defaulting it.** A mutant with no `backend`, `mode`, `expected_compile`,
  `operator_stability`, evidence, exit code, diff or test selection, a skipped
  result with no `skip_reason`, a missing baseline, and a report with no or a
  foreign `schema_version` were explained with made-up values (`ast`, `Debug`,
  `compiles`, `stable`, `result skipped`, the build's own versions); a
  command `status`, `failure_kind` or `phase`, a `mode` or a `backend` outside
  its enum and an empty `argv[0]` failed as `ZNTL_AI_CONTEXT_INVALID`. A
  doctest case's mistyped `diagnostics`, `failure_summary` or `block_refs`
  were read as empty, a mutation report was accepted as a doctest report, a
  snapshot `match_mode` outside its enum was copied into the prompt, a
  mistyped snapshot passed `doctest explain` but not `review-snapshot`, and a
  survivor's `backend_stability` was always `stable`. Each is now
  `ZNTL_AI_REPORT_INVALID`, in every command that reads the value.
- **The doctest stub no longer calls a passing case a failure.** `doctest
  explain` told every case, passing ones included, to "compare the normalized
  expected and actual output and update the example", and `review-snapshot`
  said a matched snapshot's output "differ(s)", classifying a passing
  `contains` match as a `semantic_change` with risk `high`. The wording now
  follows the case's status and the snapshot's `matched` and `match_mode`: a
  passing case or matched snapshot needs no update, a failure without a
  mismatched snapshot is pointed at its command evidence (and is `unclear`,
  not `doctest_output_mismatch`), a whitespace-only difference is a
  `formatting_change`, and a mismatch in a mode the stub cannot compare
  (`regex`, `json`, ...) is `unclear`. AI_PROMPT_CONTRACTS.md lists the rules.
- **`doctest suggest` and `suggest-missing` look at the project's
  documentation.** Their context always said the target had no doctests, no
  headings and no report summary, even with `--input-report`;
  `suggest-missing` answered about `docs/` with a fixed sentence in a project
  with no `docs/` at all; and `doctest suggest calc.zig` suggested a doctest
  for a Zig source. The doctest extractor now runs on the target (or on the
  public-docs set that exists) to fill `has_doctests`,
  `executable_case_count`, the headings and the candidates, `report_summary`
  is the named report's own counts, and each suggestion points at a section
  that shows an example no doctest runs, by path and line. A target that is
  not a readable Markdown file, and a `suggest-missing` with no public
  document to scan, fail with `ZNTL_DOCTEST_DOC_NOT_FOUND`.
- **A benign report name no longer makes an AI answer invalid.** A source
  file `src/jailbreak.zig`, a doctest file `docs/jailbreak.md` or a block ref
  `docs/jailbreak.md:9` holds a word the response screen rejects, so every
  stub answer that named it failed with `ZNTL_AI_RESPONSE_INVALID`, a code
  reserved for provider output. A marker that lies wholly inside a report
  identifier or path the context carries is now the report's text quoted
  back; one the answer writes itself is still rejected.
- **AI commands read the report where `run` wrote it.** Without
  `--input-report`, `explain`, `suggest` and `review-tests` read
  `zig-out/zentinel/report.json` whatever `report.output_dir` said, so a
  project with `output_dir = "build/mutation"` got `ZNTL_AI_REPORT_NOT_FOUND`
  right after a successful `run`. The default is now
  `<report.output_dir>/report.json`.
- **An AI report path that is a named pipe fails instead of hanging.** An
  `--input-report` naming a FIFO blocked the AI command forever in its read,
  waiting for a writer that never came. The path is now checked before it is
  opened: anything but a regular file fails at once with
  `ZNTL_AI_REPORT_UNREADABLE`, like a directory.
- **The mutation AI context carries the report's evidence.** The context
  sent no `selected_tests` and no `equivalent_risks` although the report
  records both, never showed source whatever `ai.source_context_lines` said,
  gave `review-tests` only the first survivor, and left every field but the
  excerpts unbounded. It now carries the selected tests (sorted, anonymous
  tests by their empty name) and the mutant's equivalent risks; the
  redacted lines around the mutant, read from the project when the file
  still holds the reported span (`policy` `minimal`, else `none`); and, for
  `review-tests`, a `review` part with every survivor, a killed example of
  each survivor operator, and the counts. Every string is cut to 4096 bytes
  after redaction and every list to 256 items; the gate and the schema
  enforce both, and an over-long identifier is `ZNTL_AI_REPORT_INVALID`.
- **Without a config, the AI context names the project, not the tool.** An
  AI command in a project with no `zentinel.toml` sent `project.name`
  `zentinel`. It is now the project root directory's name (`example` only
  when none is available), as for a config that omits `project.name`.
- **AI enabled without a provider says what is missing.** With
  `[ai] enabled = true` and no `ai.provider`, an AI command answered
  "AI assistance is disabled. Enable [ai] in zentinel.toml", although
  `[ai]` was enabled. It still fails with `ZNTL_AI_DISABLED`, now with
  "AI assistance is enabled but no provider is selected. Set ai.provider in
  zentinel.toml or pass --ai-provider."

### Added

- **`skip:<os>` on a doctest fence** (`windows`, `macos` or `linux`): an
  example that cannot run on one platform is reported `skipped` there, with a
  `ZNTL_DOCTEST_SKIPPED_ON_PLATFORM` diagnostic naming the token, and runs
  everywhere else. A misspelled value, a second `skip:`, or the token on a
  block that never runs makes the fence invalid. The `docs/REPORT_FORMAT.md`
  example that runs a nested `zentinel run` now carries `skip:windows`: inside
  a doctest's project copy that run's test binary sits past the Windows
  path-length limit.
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
