# Zig Version Policy

zentinel pins Zig `0.17.1` for this zentinel version.

## Policy

| Rule | Requirement |
| --- | --- |
| Supported version | `0.17.1` |
| Other stable versions | Not supported for this zentinel version. |
| Nightly builds | Not supported for stable behavior. |
| Experimental backend adapters | May have separate guards, still keyed to the pinned supported Zig version. |
| CI | Must verify Zig `0.17.1` before running product tests or mutation jobs. |

## Rationale

Zig evolves quickly. Supporting multiple versions would force zentinel to preserve parser behavior, compiler diagnostics, compiler-internal adapters, and build-system differences across a moving matrix. Pinning one supported version keeps fixtures, source mapping, and report evidence reproducible for autonomous agents.

The pin is a product contract, not a lookup result. ADR-0010 supersedes ADR-0007 (which superseded ADR-0001) and fixes the supported compiler at Zig `0.17.1` until a future ADR and task update the pin deliberately.

## Installing the Pinned Zig

Any official Zig `0.17.1` distribution works. Two convenient options:

```bash
# Official tarball (https://ziglang.org/download/), or in GitHub Actions:
#   uses: mlugg/setup-zig@v2  with: version: 0.17.1

# Python: the `ziglang` PyPI package ships the official Zig binaries.
python3 -m pip install "ziglang==0.17.1"
python3 -m ziglang version          # -> 0.17.1
# Put a `zig` on PATH, e.g. a symlink to the packaged binary:
ln -s "$(python3 -c 'import ziglang, os; print(os.path.dirname(ziglang.__file__))')/zig" ~/.local/bin/zig
```

zentinel invokes the `zig` found on `PATH`, so a `python3 -m ziglang` wrapper alone is not enough. A `zig` executable must resolve on `PATH`.

## Bumping the Pin

The pinned version is declared once, as `supported_version` in `src/zig_version.zig`. The numeric version check, the `[zig] version` config default and validation, the `zentinel init` template, and the AST/ZIR `backend_version` identity strings are all derived from it at compile time. A pin bump therefore needs:

1. a superseding ADR and an update to this document;
2. a one-line change to `supported_version`;
3. a port of any `std`, language, or build-system API changes, re-verifying the `std.zig.Ast` surface (`docs/AST_BACKEND.md`) and the runner's output markers (`src/runner.zig`) against the new compiler;
4. regeneration of snapshots whose ids and cache keys derive from `backend_version`, plus updates to the CI and doc version strings.

## Version Detection

Commands that need Zig must run:

```bash
zig version
```

The version check must:

- parse the Zig version strictly: `MAJOR.MINOR.PATCH` with an optional `-pre`/`+build` suffix, each component plain ASCII digits without a leading zero. `0.1_7.1` and `00.017.001` are malformed, not spellings of the pinned release
- compare it with zentinel's compiled-in pinned supported Zig version
- fail fast when unsupported
- bound discovery by a 5-second wall-clock deadline on the whole `zig version` command, whether or not it keeps its output open, and on expiry kill its whole process group, so neither a hung `zig` nor anything it started outlives the probe
- classify a timeout or an execution failure (a non-zero exit, a signal, no output) as Zig not found (`ZNTL_ZIG_NOT_FOUND`), with a message that says what happened: `` `zig version` timed out after 5000 ms``, `` `zig version` exited 3: <first stderr line>``, not "Zig executable not found"
- bound the captured output, treating output over 4096 bytes as Zig not found
- run `zig version` the way test commands run Zig: with the effective project root (the selected root — `--root`, by default the current directory — joined with `project.root`, as `docs/CONFIG_SPEC.md` defines) as the working directory and the minimal command environment (`docs/SANDBOX_SECURITY.md`), not zentinel's own working directory and environment. Per-directory toolchain managers (asdf, mise, `.zig-version` wrappers) resolve `zig` by working directory and environment. Probing anywhere else could validate and record one compiler in the report and cache keys while the tests run another. `zentinel version`, which has no project, probes from its own working directory with the minimal environment
- include remediation text

Every version failure (missing, failed, malformed, unsupported) is one line that ends with the remediation, so it survives line-oriented log tooling and the `error[CODE]: ...` prefix:

```text
unsupported Zig version <detected-version>; zentinel requires Zig 0.17.1; install Zig 0.17.1 and put `zig` on PATH, or use a zentinel release that supports your compiler
```

Output that `zig` printed is quoted by its first line only (a malformed one is marked `(first of N output lines)`), cut at 200 bytes, with every control byte (ESC, CR, ...) and every byte that is not valid UTF-8 written as `\xNN`, so a toolchain wrapper's banner can neither break the line nor drive the terminal.

The compiled-in supported version lives in one version-policy module. Verification runs `zig version` and records the pinned supported Zig version, the local `zig version`, and the match or mismatch result. No live latest-stable lookup is required, and a different supported version must never be inferred from examples, installed toolchains, or unrelated documentation.

Verifying the version string is necessary but not sufficient for the AST backend. The `std.zig.Ast` parser API surface that the stable backend depends on is also pinned to Zig `0.17.1`. That API surface is verified and recorded against an installed Zig `0.17.1` rather than assumed; see the Parser API Surface section of `docs/AST_BACKEND.md`. This is verification of the pinned compiler's API, not inference of a different supported version.

## Config Contract

Config accepts:

```toml
[zig]
version = "0.17.1"
```

The config value must match the pinned supported version for this zentinel release. Aliases such as `latest-stable` are not accepted in v1 because they obscure which compiler version produced reports and cache keys.

## CI Contract

CI must:

- install Zig `0.17.1`
- print `zig version`
- fail before tests when the version is unsupported
- not run mutation jobs on unsupported versions

## Experimental Backends

ZIR is more tightly coupled to compiler internals than the AST backend. It must include:

- adapter version checks
- clear diagnostics for unsupported compiler internals
- no fallback to approximate source mapping

Experimental backend breakage must not affect AST backend stability.
