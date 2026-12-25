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
- **`doctest --mutate` `mutated_diff` shows whole lines**, so every `dm_`
  mutation id and `ds_` survivor ref changes (both hash the diff). The diff
  was the operator token alone (`["- >", "+ >="]`), so two mutants of one
  line looked the same; it is now the snippet line before and after the
  mutation (`["- return x > lo and hi > x;", "+ return x >= lo and hi > x;"]`),
  without the snippet's indentation, as `docs/DOCTEST_SPEC.md` documents.
  Re-run `doctest --mutate` before `doctest explain-survivor`.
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

- **`logical_and_or` swaps one operator, not a chain.** Exchanging `and` and
  `or` as text regrouped their neighbours: `a and b and c` became
  `a or b and c`, which Zig reads as `a or (b and c)`. The replacement now
  adds parentheses where the swapped operator would bind differently
  (`(a or b) and c`, `a or (b or c)`), so those mutants' span, `original`,
  `replacement` and durable id change. Mutants of an operator that needs no
  parentheses are unchanged.
- **A fallback or handler glued to `orelse`/`catch` is replaced by
  `(unreachable)`.** In code that never went through `zig fmt`,
  `(x)orelse(0)` became `(x)orelseunreachable`, one identifier, and the
  mutant was a parse error reported as `compile_error`; `(x)catch|e| ...` was
  dropped by the AstGen filter. These mutants now read
  `(x)orelse(unreachable)` and `(x)catch(unreachable)`, with a new
  replacement and id.
- **`boolean_literal` no longer swaps a prong of a bool `switch` or an asm
  clobber flag.** In a `switch` listing both `true` and `false`, the swap
  repeated the other prong and always failed with "duplicate switch value";
  a clobber flag (`::: .{ .memory = true }`) is a compiler hint no test can
  observe. Neither is generated any more; the ids of the remaining mutants do
  not change.

### Fixed

- **Doctest reports are valid UTF-8, and the `--mutate` report is written
  atomically.** A documentation file name, command, diagnostic or captured
  output holding a byte that is not UTF-8 made `zentinel doctest --format
  json` and `doctest --mutate` write that string as an array of numbers,
  which the doctest report schema rejects. Every string is now written with
  U+FFFD in place of such a byte, as in the mutation report. The `--mutate`
  report file is replaced through a temporary file and a rename, so
  `doctest explain-survivor` never reads a half-written report.
- **A doctest command that cannot be started is `invalid`.** When a doctest's
  workspace could not be entered or its command could not be spawned, the
  case was reported as a crash: `failed` for a CLI or `zig test` example and
  `compile_error` for a `zig` example, blaming documentation that never ran.
  A documentation mutant in the same situation was `compiler_crash`, or
  `killed` when the runner reported the spawn failure. Both are now
  `invalid` with `ZNTL_DOCTEST_WORKSPACE_FAILED`, naming the program and the
  error, as `run` treats a mutant whose command cannot be started.
- **A command ends when its direct process exits.** A descendant that kept
  writing to the inherited output (a helper loop left running by a test
  script) held the command open until its timeout, so a command that had
  passed was reported as `timeout`. Its output is now read for at most 200 ms
  after the direct process exits, and the group is torn down.
- **Teardown is graceful, and zentinel handles SIGTERM like Ctrl-C.** A
  timed-out command's process group, and zentinel's running commands on
  SIGINT, SIGTERM or SIGHUP, now get SIGTERM first and SIGKILL only after a
  grace period. A nested zentinel (a CLI doctest running `zentinel run`) that
  is torn down therefore ends its own commands' process trees instead of
  leaving them running. zentinel then ends by the same signal, so a shell sees
  `130`, `143` or `129`. From the signal on it starts no further command and
  reports no result: a run with several jobs went on for the grace period and
  printed the mutants whose commands the signal had ended as `killed`.
- **On Linux, descendants that leave their command's process group no longer
  survive it.** A descendant that called `setsid` (a daemonizing test server)
  escaped the group teardown and outlived the run. zentinel is now a child
  subreaper and ends such descendants once no command is running. A process
  zentinel did not start is never ended: when it already has a child as it
  starts (`sh -c 'server & exec zentinel run'`), it does not take that role.
  Other POSIX systems still cannot reach escaped descendants (documented in
  `docs/SANDBOX_SECURITY.md`).
- **On Windows, timeouts and teardown reach the whole command.** A command
  that closed its output and kept running was waited for without a bound, and
  teardown ended only the direct process. Each command now runs in a Job
  Object: the deadline bounds the wait, a descendant holding the output open
  no longer stretches the command, and teardown ends every process the command
  started. A process that dies of an exception (`0xC0000005` and the like) is
  reported as ending abnormally instead of as exit code `5`.
- **Evidence excerpts keep the end of a long output.** A stdout or stderr
  excerpt was the first 4096 bytes, which dropped a failing command's final
  summary and the last frames of a panic. An excerpt of a longer stream now
  keeps its beginning and its end, with one `[zentinel: N bytes omitted]` line
  for the middle, still within 4096 bytes.
- **A run's memory no longer grows with every command's output.** Each test
  command's captured output (up to 1 MiB per stream) stayed in memory until
  the run ended, so 60 mutants whose tests wrote 3 MB of stderr each peaked
  at about 260 MB. The capture is now freed once the command is classified
  and only its 4096-byte excerpts are kept; the same run peaks at about 25 MB.
- **A crash of the code under test kills the mutant.** A safety panic in a
  program run by `zig run`, or in a test binary run directly, ended the direct
  child with a signal, and every such ending was reported as
  `compiler_crash`, so a mutant the tests caught was not counted. The verdict
  now comes from evidence: only a Zig compiler that itself ended without an
  exit status is a compiler crash, and under `zig run` only when the program
  never ran (no stdout, no source-located stack frame).
- **A Zig compiler crash under `zig build test` is `compiler_crash`.** The
  build runner reports it as `error: process terminated with signal ...` for
  the compile step and exits 1, which was counted as a kill. It is now
  `compiler_crash`, while a crashing test stays a kill.
- **A test command that cannot be started is no longer a compiler crash.** A
  missing program (a typo in `test.commands`) failed the baseline as
  `compiler_crash`. The baseline command is now `failed` with
  `ZNTL_RUNNER_COMMAND_FAILED`, its evidence and stderr name the program and
  the error, and the run exits `3`. In a mutant run the mutant is `invalid`
  (`sandbox:`), never killed.
- **A multi-step command in which one step does not compile is
  `compile_error`, whatever the step order.** In a script running
  `zig test a.zig` and then `zig test b.zig`, a passing step's test summary
  hid the other step's compile error, so a mutant that did not compile was
  counted as killed when the passing step came first or the script ran every
  step. Compile evidence outside every test binary's output now decides. A
  test binary's output starts at a progress line of Zig's test runner
  (`1/2 main.test.name...`), not at any line such as `1/2 building`.
- **A long operator chain no longer crashes zentinel.** The parser,
  AstRlAnnotate and AstGen recurse once per level of an expression, so a few
  thousand `+`, `and`, `orelse` or `else if` links, all of which
  `zig ast-check` accepts, ended `run` and `list-mutants` (and the ZIR
  backend) with a segmentation fault. Parsing and lowering now run on a
  thread whose stack is sized from a token-level bound on the file's
  expression depth, and a file whose bound exceeds 32768 levels (past where
  `zig ast-check` itself overflows) is refused with `ZNTL_BACKEND_PARSE_ERROR`
  (`expression_too_deep`, exit `2`) instead of being parsed. Only nesting
  counts: a file is never refused for holding many declarations or statements.
- **The AstGen filter no longer re-lowers the whole file per candidate.**
  Generation cost (checked candidates x file size): 42 s for a 1.25 MB file
  with 2,000 `orelse` fallbacks, almost 8 minutes in a Debug build. A
  candidate is now checked by lowering only its enclosing top-level
  declaration, with the file lowered once. The filter keeps and drops
  exactly the same candidates as before (an identical `list-mutants --format
  json` over the Zig standard library), and that file takes 0.1 s.
- **A body holding only a comment is not re-mutated into itself.**
  `errdefer { // nothing }` and `orelse unreachable // why` were compared to
  the replacement with whitespace stripped but comments kept, so they yielded
  a mutant that changed nothing. Sites are now compared token by token.
- **A source file of exactly 64 MiB is read.** The documented limit is "at
  most 64 MiB", but the reader failed once it reached the limit.
- **Arithmetic mutants carry their equivalent risks.** `arithmetic_add_sub`
  and `arithmetic_mul_div` left `equivalent_risks` empty although
  docs/MUTATOR_SPEC.md lists them (`a + 0`, `a * 1`, ...); both backends now
  fill them.
- **Discovery names what it skips.** A symlinked `.zig` file or directory was
  skipped without a word; each one that would otherwise be eligible is now
  named in a stderr note (links are still not followed). A file or directory
  whose path is not valid UTF-8 broke every report naming it; it is now
  skipped with a note showing the path escaped. A directory entry whose type
  the file system does not report (XFS without `ftype`, some FUSE mounts) was
  dropped, so such a mount had no sources at all; it is now classified with
  `lstat`.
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
- **On Windows, a drive-relative path no longer passes the in-root check.**
  `report.output_dir = "C:out"`, `cache.directory`, `project.root`,
  `--output`, `--config`, `--input-report` and `doctest --file` accepted
  `C:x`, which Windows resolves against drive C's own current directory, not
  the project. Any `<letter>:` prefix and any leading `\` or `/` is now outside
  the project root, on every platform.
- **On POSIX, a backslash in `include`, `exclude` or a configured directory is
  kept.** It was rewritten to `/`, while discovery keeps it in file names, so
  `exclude = ["src/gen\\x.zig"]` did not exclude the file `src/gen\x.zig` and
  the same pattern in `include` selected nothing. A backslash is now a
  separator only on Windows, as `docs/CONFIG_SPEC.md` says.
- **Config errors found after loading name the file, line and key too.**
  `could not open project.root nope: FileNotFound`, `workspace sibling not
  found beside the project root` and `run`'s `configured test command cannot
  be parsed` named neither the config file nor the line, and `check`'s
  escaping-pattern and invalid-command errors had no line. They now use the
  one config diagnostic shape, e.g. `ci/zentinel.toml:5: invalid test command
  syntax (metacharacter): zig build test | tee log [test.commands]`; `run`
  rejects such a command before reading any source.
- **A config or `project.root` reached through an in-root symlink is read.**
  A `zentinel.toml` linking to `ci/zentinel.toml`, a `--config` through a
  symlinked directory and a `project.root` naming an in-root link were all
  refused, the first with `--config must stay within the project root` although
  `--config` was not given. Only a link that resolves outside the selected root
  (or cannot be resolved) is refused now; for the default `zentinel.toml` the
  error is `ZNTL_CONFIG_IO_FAILED` naming that file. `init` still never writes
  through a symlink, and now says so.
- **`zentinel.toml` must be UTF-8.** A Latin-1 byte in a string was copied
  into the value (a project name or a test command argument) and one in a
  comment was skipped; any invalid UTF-8 sequence is now a
  `ZNTL_CONFIG_PARSE_ERROR` at its line.
- **A comment may no longer hold control characters.** NUL, ESC (a terminal
  escape sequence), DEL and the like were accepted in `#` comments; only tab is
  now allowed, as in TOML.
- **A lone carriage return is a parse error.** A CR not followed by LF was
  treated as spacing, so `# note\r[project]` hid the table inside the comment
  for zentinel while a reader that ends lines at CR saw it. CRLF line endings
  load as before.
- `docs/CONFIG_SPEC.md` no longer tells users to write NUL or ESC in a string
  as an escape: the subset has no escape for them.
- `docs/CONFIG_SPEC.md` says what `project.name` is for: the project name in
  the advisory AI commands' context, nothing else. Reports, ids and the result
  cache do not read it, which the spec did not say.
- `docs/ERROR_CODES.md` marks `ZNTL_CLI_COMMAND_NOT_IMPLEMENTED` reserved:
  every command zentinel recognizes is implemented, so nothing returns it. The
  error-code parity test now also fails when a reserved code appears in `src/`,
  which is how this one passed as emitted.
- **An option never takes another option as its value.** `run --config
  --quiet` read a config file named `--quiet` (`check` already reported a
  missing value), and `init --name -h` printed help instead of reporting the
  missing name; `doctest --file $DOC --no-color` with an empty variable looked
  for a document named `--no-color`. A value-taking option of any command
  followed by an argument that begins with `-` now fails with
  `ZNTL_CLI_INVALID_OPTION` (`--config: missing option value`).
- **`zentinel --config ci.toml` with no command is a usage error.** It printed
  help and exited `0`, silently ignoring the option; it now exits `2` with
  `ZNTL_CLI_INVALID_OPTION` (`--config: given without a command`).
- `list-mutants` names an unknown option (`unknown list-mutants option:
  --frob`) and the option a value is missing for, as `run` does. `doctest
  frob` and `doctest -x` say `unknown doctest subcommand or option` instead of
  "doctest subcommand not implemented yet".
- **A large `zentinel.toml` no longer takes minutes to load.** Every key and
  table header was compared with every earlier one to find duplicates, so a
  file of 30,000 keys took over half a minute before being rejected. The
  checks are now hash lookups.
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
- **Zig discovery can no longer hang a command.** `check`, `version`, `run`
  and `doctest` probed `zig version` with a timeout that applied to each read
  and then waited for the exit without bound, so a `zig` (or toolchain shim)
  that printed a version and kept running held the command forever and was
  left running. The probe now runs under a 5-second wall-clock deadline, like
  every test command, and on expiry its whole process group is killed.
- **Zig version diagnostics say what happened.** A `zig version` that timed
  out, exited non-zero or was killed was reported as "Zig executable not
  found"; it is now `` `zig version` timed out after 5000 ms`` or
  `` `zig version` exited 3: <first stderr line>`` (still
  `ZNTL_ZIG_NOT_FOUND`). Output quoted in a diagnostic is its first line, with
  control bytes escaped, so a shim's banner or color codes can no longer
  break the one-line message or reach the terminal raw.
- **`zentinel version` prints the Zig on `PATH`.** Its second line was always
  the pinned `zig 0.17.1`, whatever was installed. It now prints what
  `zig version` reports, with the required version beside it when they differ
  (`zig 0.17.0 (zentinel requires 0.17.1)`), or `zig unavailable (...)`.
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
- **stdout and stderr no longer overwrite each other in one file.** Both were
  written from offset 0 of their descriptor, so `zentinel run > log 2>&1`
  lost the progress lines and `(echo header; zentinel version) > log` lost
  the header. zentinel now appends at the descriptor's offset, as a shell
  redirect expects.
- **`diff` lines of a CRLF source no longer end in `\r`.** The diff was split
  on `\n` only, so every element kept the carriage return of its line ending
  and the text report printed it raw. `original` and `replacement` still carry
  the exact source bytes.
- **Reports are valid UTF-8 whatever bytes the project holds.** A string that
  was not valid UTF-8 (a Latin-1 file name, a raw byte in a source comment or
  string literal, a configured command, captured output) was written to
  `report.json`, the JSONL report and `list-mutants --format json` as an array
  of numbers, so the report failed its schema and `explain` rejected it. Every
  string is now written with each invalid byte replaced by U+FFFD
  (`docs/REPORT_FORMAT.md`, Text Encoding).
- **The JUnit report is always well-formed XML.** Bytes from `0x80` up were
  copied unchecked, so a test that printed U+FFFE or U+FFFF, or a source file
  whose name is not UTF-8, made a strict CI parser reject the whole
  `report.junit.xml` (and `--report junit`). Invalid UTF-8 and every
  character XML 1.0 forbids now become U+FFFD, in attributes and in text.
  Control characters that used to become `?` become U+FFFD as well.
- **A file name can no longer forge output lines.** The text report and the
  `run` progress lines printed file names, diff lines, commands and messages
  raw, so a source file named with a newline and an escape sequence could
  print a fake `0 mutants: 0 killed, 0 survived` line and drive the terminal.
  Control characters are now written as escapes (`\n`, `\t`, `\x1b`,
  `\u{9b}`) and invalid UTF-8 as U+FFFD, the same rules the `list-mutants`
  text listing now follows (it used to pass C1 controls and invalid UTF-8
  through). The stderr messages that name a project file (parse and read
  errors, skipped symlinks, entries left out of the workspace copy) follow
  them too.
- **An unusable report destination is refused before the baseline, not after
  every mutant has run.** Only an explicit `--output` was checked up front. A
  `report.output_dir` naming a file, or an artifact path that is a directory,
  failed only when the report was written, with an uncoded `NotDir` and every
  result lost; a symlinked `zig-out` was blamed on an `--output` that was never
  passed. `run` now checks `report.output_dir` and every report file it will
  write before the baseline (`ZNTL_CONFIG_INVALID_VALUE`, naming
  `report.output_dir`), and `check` refuses the same configs. An `--output`
  below an existing file or ending in a path separator is a usage error too.
- **`--output` can no longer name a file the run also writes.** Pointing it at
  a `report.formats` artifact (`out/report.junit.xml`) or at `cache.json`
  replaced the canonical JSON report with that file, which `explain` then
  rejected. It is now a usage error (`ZNTL_CLI_INVALID_OPTION`) before the
  baseline; spellings such as `./out//report.txt` are recognised.
- **A failed report write no longer destroys the previous report.**
  `report.json`, the `report.formats` artifacts and `cache.json` were
  truncated and rewritten in place, so a full disk or a file size limit left a
  truncated `report.json` that `explain` rejected, beside the previous run's
  other artifacts. Each file is now written to a temporary file in the same
  directory and renamed over the old one; a failed write leaves the previous
  file whole.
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
- **A doctest fence on a list-item line is found.** A fence that starts a
  list item's line (`- ```zig test`, `1. ```bash cli`) was not recognized, so
  its closer opened a phantom block that swallowed the doctests after it
  without a diagnostic. Such a fence now opens a block, and the item's content
  indentation is removed from its lines, as CommonMark does. An info-less
  fence that would still hide a doctest fence (a stray closer) is reported as
  `ZNTL_DOCTEST_INVALID_BLOCK`, and parsing resumes after it so the doctests
  below still run.
- **A CLI doctest can no longer write to the real repository.** It runs in a
  copy of the project, but a path argument could point back out of the copy:
  `zentinel --root ../../../../.. run --output README.md` replaced the
  project's README with a report and the case passed. Every argument of a
  `bash cli` doctest that is absolute, drive-prefixed or has a `..` segment
  (including `--option=value` values and `--scope-files` entries) is now
  rejected with `ZNTL_DOCTEST_COMMAND_REJECTED` before anything runs.
- **The doctest recursion guard holds through `zentinel run`.** A CLI doctest
  that ran `zentinel run` started that run's test commands with the minimal
  environment, which dropped `ZENTINEL_DOCTEST_ACTIVE`. A suite that runs
  `zentinel doctest` on the same document then recursed without bound
  (hundreds of processes, no report). The minimal command environment now
  keeps the marker whenever zentinel has it, so the nested `zentinel doctest`
  refuses to start and the run's baseline fails. Outside a doctest nothing
  changes.
- **Ordinary doctest reports are deterministic.** A failing or panicking
  example's raw excerpts kept the absolute workspace path, run id included,
  and every excerpt kept the panic's thread id and the Zig test runner's
  random `--seed`, so two runs of one document never gave the same report.
  Raw excerpts (`stdout_excerpt`, `stderr_excerpt`, `snapshot.actual_excerpt`)
  are now masked as mutation evidence is (`<path>`, `0x<addr>`, `<tid>`),
  and doctest normalization also rewrites `thread <tid> panic:`,
  `--seed=<seed>` and stack-frame addresses (`: 0x<addr> in`). Every excerpt
  is cut from the full output after masking, so its length no longer depends
  on the project's path.
- **`doctest --mutate` checks a mutant against the example's expected
  output.** A mutant whose `zig test` passed was reported `survived` even
  when its output no longer matched the example's `text output`,
  `json expected` or `diagnostic expected` block. A passing mutant is now
  matched against every expectation block with the same matcher an ordinary
  run uses, and a mismatch kills it; the evidence names the block
  (`ZNTL_DOCTEST_SNAPSHOT_MISMATCH: output does not match the expectation
  block at <ref>`). The unmutated snippet must also match its expectations
  under the mutation runner, or the case is skipped.
- **`doctest --mutate` generates the mutants `run` generates.** It skipped
  the AstGen filter, so `x orelse d` with `d` used nowhere else yielded an
  `x orelse unreachable` mutant that could only be a `compile_error`, and a
  `zig before`/`zig after` pair documenting it passed. Snippet mutants and
  pair validation now go through the same filter as `run` and
  `list-mutants`.
- **A malformed `json expected` block is reported as `invalid`.** It was
  only parsed when matched, so the command ran and the case was `failed`
  with no diagnostic, as if the output were wrong. The block is now parsed
  during planning; one that is not JSON makes the case `invalid` with
  `ZNTL_DOCTEST_INVALID_BLOCK`, and its producer is not run.
- **A duplicate doctest label is found when the other holder is invalid.**
  Only valid cases were compared, so a label shared with an invalid producer
  (an unsupported tag, a `zig` block given an expectation) went unnoticed
  and the valid holder ran. It is now reported as a duplicate label too.
- **Doctest label diagnostics name the actual problem.** Two identical cases
  with one label were told to "add explicit case labels" and are now a
  duplicate label. An expectation whose producer was rejected was told that
  its label matches no producer; it now says that the producer is invalid.
- **`doctest --case` finds a case whose label is a number.** The ref a report
  prints for `case:34` (`docs/x.md:3:34`) was read as line 34 of a file named
  `docs/x.md:3` and not found.
- **`doctest --mutate` mutates examples that check with `std.debug.assert`
  or `return error.X`.** Only `try` and `expect*` calls counted as
  behavioral assertions, so such examples were skipped as
  `no_behavioral_assertion`. An `assert` call, `return error`, `@panic`,
  `unreachable`, and an expectation block on the case now count too.
- **The doctest normalizer rewrote values the spec does not list.** It
  replaced any number followed by `s` with `<duration>`, so `1990s` and the
  tail of `0.17.1s` changed, and it replaced ISO timestamps with
  `<timestamp>`, a rule DOCTEST_BLOCK_FORMATS.md never listed. It now
  rewrites exactly the listed duration forms (an integer or decimal count of
  `ns`, `us` or `ms`, or a decimal count of seconds, as a whole word) and
  leaves timestamps, whole seconds and versions alone.
- **`doctest --case ./docs/x.md:3` did not find the case.** The file part of
  a `file:line[:label]` selector was compared byte for byte with the
  normalized document path, so a ref spelled the way `--file` accepts it
  (`./docs/x.md`, `docs//x.md`) was "case not found". It is now normalized
  the same way first.
- **`doctest --mutate --file a.md --file b.md` silently ran only `b.md`.**
  The second `--file` replaced the first. A repeated `--file` is now a
  usage error (`ZNTL_CLI_INVALID_OPTION`, exit `2`).
- **`doctest --mutate --no-color` was rejected as an unsupported option.**
  CLI_SPEC accepts `--no-color` after every command; `--mutate` now accepts
  it too (a no-op, as everywhere).
- **Two runs in one project no longer delete each other's workspaces.** A
  starting `run` removed every other `run_*` workspace container, including
  one whose commands were still running, so the earlier run's baseline failed
  or its mutants were reported (and cached) as `killed`. Each run now holds an
  OS file lock on its container for its whole life, and a run removes only
  containers whose lock it can take or that have no lock file. `doctest` does
  the same with its own containers, so what an interrupted `doctest` leaves in
  `.zig-cache/zentinel/doctest` is removed by the next one.
- **Editing the project during a run no longer leaks into it or into the
  cache.** Each mutant workspace was copied from the live project when it was
  created, while the cache key was computed once at the start: a file saved
  mid-run changed the remaining verdicts, which were then cached as if they
  belonged to the original tree. A run now copies the project once, at its
  start, builds every workspace from that snapshot, and computes the key from
  the same snapshot.
- **The cache key and the workspace copy agree on which files count.**
  `cache.directory` and `report.output_dir` were copied into every workspace
  but left out of the key, so a test reading data there was served a stale
  verdict after the data changed. An `--output` file inside the project was
  copied and hashed, so every run changed the key and the cache never hit
  (`--output ci.json`, the CLI spec's own example). zentinel's own outputs are
  now neither copied nor hashed, and the key is computed in the same walk as
  the copy. It also covers each file's executable bit, which the copy keeps.
  Beside an `--output` file only its temporary files
  (`<output>.<hex digits>.tmp`) are left out, so `--output report` keeps
  `report.txt`.
- **An unreadable file or directory no longer stops a run.** One entry the
  process may not read anywhere in the project stopped `run` with exit `4` and
  a bare `AccessDenied`. Outside the sources it is now left out of every
  workspace copy, with a stderr warning naming it; an unreadable source still
  stops the run, with `ZNTL_SOURCE_READ_FAILED` naming it.
- **Workspace copies keep entries whose kind the filesystem does not report.**
  On filesystems that return every directory entry as of unknown type (XFS
  without `ftype`, some FUSE and network filesystems) the copy dropped every
  file; such an entry is now statted and copied as what it is.
- **The workspace-only baseline note names `project.workspace_siblings`.** The
  hint for inputs beside the project root was printed only when the copy left
  nothing out, which never happened: zentinel's own root `.zig-cache` was
  always listed. That directory is no longer listed, and the hint is always
  printed.
- **A read-only source file is mutated like any other.** Workspace copies
  keep each file's permissions, and the patched bytes were written by opening
  the copy for writing, so every mutant of a read-only (`0444`) source was
  `invalid` and the run exited `4`. The patched file is now written beside the
  copy with its permissions, executable bit included, and renamed over it.
- **Same-file test selection no longer reports untested code killed when the
  configured command leaves files behind.** The narrowed `zig test <file>`
  command's preflight ran in the baseline workspace, after the configured
  command (a `zig build test` whose build step installs a fixture, say) had
  left its outputs there. It passed only because of them, then failed in every
  fresh mutant workspace, killing every mutant of the file. Each preflight now
  runs in a fresh unmutated workspace copied from the run's snapshot; a
  preflight whose workspace cannot be created is recorded skipped and the
  selection falls back to the configured commands.
- **A run that can only be empty fails instead of passing.** When
  `project.include`/`project.exclude` selected no source file, and when
  `run --mutant` named an ID no mutant has (a typo, or a report's display
  number), the baseline ran and the run reported `0 mutants` with exit code
  `0`, even under `--fail-on-survivors`. The first now fails with
  `ZNTL_PROJECT_NO_SOURCES` (no longer reserved), the second with
  `ZNTL_CLI_INVALID_OPTION` naming the ID, both with exit code `2` before the
  baseline. An empty diff scope, or an enabled operator with no site, still
  completes with `0 mutants` and exit code `0`.
- **`--changed-only` and `--diff` no longer fail on a large untracked
  `.zig-cache`.** Without a `.gitignore`, `git ls-files --others` listed every
  untracked file, and past 1 MiB of listing the scope failed with a bare
  `GitFailed` and the question "is this a git repository?". git is now asked
  only about `.zig` files outside `.zig-cache` and `zig-out`, a listing may
  reach 64 MiB, and `ZNTL_DIFF_SCOPE_FAILED` names the git command and its
  reason (exit code and git's first line, a timeout, or the size limit).
- **`diagnostics.cache` counts every mutant run fresh as a miss.** `misses`
  counted only the stored-verdict keys that were not served, so a timeout or
  a crash, which is run but never stored, was counted nowhere. A report whose
  baseline failed also gave the cache mode as `metadata_only` when the store
  was in use; it now says `read_write`.
- **A project with more than 4096 mutants is no longer partly cold forever.**
  The result store deleted its oldest entries by modification time beyond
  4096, but serving an entry did not update it, so every run evicted entries
  it had just served (4500 mutants: 404 misses on every unchanged run). A hit
  now marks its entry used, and pruning keeps every entry the run read or
  wrote. The bound is documented.
- **A result-cache entry is checked before it is served.** Only the schema
  tag, the mode and a cacheable status were checked, so a parseable but wrong
  entry was served run after run: a `survived` entry edited to `killed` showed
  a killed mutant whose only command passed, and an entry with a `baseline`
  phase or an empty argv made `report.json` fail its schema. An entry must now
  belong to the mutant, carry well-formed mutant command results, and hold
  exactly the verdict those results classify to; anything else is a miss, and
  the entry is deleted.
- **The cache key covers everything a test reads through a
  `project.workspace_siblings` link.** Siblings are linked, not copied, but
  were hashed like a workspace copy, skipping their `zig-out` and anything
  reached through a symlink: a test reading `../shared/zig-out/...` was served
  a stale verdict after that file changed. The key now covers the whole
  sibling tree except `.git` and `.zig-cache` directories, including what its
  symlinks resolve to, and a run during which a sibling changes stores no
  results.
- **AI redaction and response screening are linear.** A report made of runs
  that the `sk-`, `sk-ant-` or JWT matchers reject (`sk-sk-sk-...`,
  `eyJ-eyJ-...`) rescanned the run at every word start, and a mutant file
  name holding a long run of zero-width spaces made the response screen
  rescan the run at every byte: a 120 KB excerpt took 37 s, a 60 KB file name
  over two minutes. Each run is now scanned once. The screen also looks past
  bidirectional control characters, which render as nothing like a zero-width
  space.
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
  is redacted whatever its scheme (`ApiKey`, `Digest`, `AWS4-HMAC-SHA256`, ...)
  and whatever patterns are configured, and a context is built in two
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
  still holds the reported span (`policy` `minimal`, else `none`), redacted
  with the whole file in view and with U+FFFD for a byte that is not UTF-8;
  and, for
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

- An `integer_literal_boundary` mutant that, for integer operands, is the
  `comparison_boundary` swap of the same comparison (`j < 10 -> j < 11`
  versus `j < 10 -> j <= 10`) carries the `equivalent_risks` entry
  `same as the comparison_boundary swap of this comparison for integer
  operands`. Both mutants stay: the AST backend cannot tell an integer
  operand from a float, where they differ.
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

- docs/MUTATOR_SPEC.md now describes `integer_literal_boundary` as it
  behaves: it mutates plain decimal literals that are operands of a
  comparison. The spec also listed slice bounds, ranges and lengths, which
  were never mutated; changing those by one mostly fails in semantic
  analysis, where the AstGen filter cannot see it, and `for` range ends are
  covered by `loop_boundary`.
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
- `docs/REPORT_FORMAT.md` documents the one case where an evidence excerpt is
  not repeatable: Zig 0.17.1's build runner splits a failing test's stderr at
  a point that varies between runs, so the `stderr_excerpt` of a `zig build`
  command that reports a failing test can differ between two runs. The
  command's status, failure kind and the mutant's result do not.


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
