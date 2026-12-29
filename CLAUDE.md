# `vfs` — Claude operating notes

This is a protocol-based virtual filesystem library for the Elixir AI tools stack. **Read `SPEC.md` for the full design and rationale** — every architectural decision (and most non-decisions) lives there. This file is the operating manual: the small set of rules that are easy to get wrong, plus the bar we hold ourselves to.

The library is foundational — `just_bash`, `pyex`, and any future agent tool will depend on it, and an FS state object will be threaded between them across a single agent loop. It needs to be diamond-quality. Optimize for correctness, narrow API surface, and test rigor over feature breadth.

---

## Naming

- The module is `VFS`. Acronym stays **uppercase everywhere**: `VFS`, `VFS.Mountable`, `VFS.Memory`, `VFS.Stat`. **Never `Vfs`.** Matches the `JustBash.FS` precedent (commit `6250b8f`, "uppercase FS acronym in new module names").
- The `mix new` skeleton currently uses `Vfs` and a `hello/0` placeholder — fix on the first real edit.
- Hex package `:vfs`, repo `ivarvong/vfs`.

## The non-negotiable invariant: state threads back through every op

**Every `VFS.Mountable` operation returns the (possibly updated) impl as the last element of its success tuple. Reads included.**

```elixir
{:ok, bin, impl}    = VFS.Mountable.read_file(impl, path)
{:ok, stream, impl} = VFS.Mountable.stream_read(impl, path, opts)
{:ok, stat, impl}   = VFS.Mountable.stat(impl, path)
{exists?, impl}     = VFS.Mountable.exists?(impl, path)
```

Lazy backends (e.g. an exgit-backed mount that fetches blobs on demand) populate caches inside their struct on read. Throwing the returned impl away destroys the cache — this was the single biggest defect in the prior `JustBash.FS.Backend` behaviour. Every caller threads state forward; the mount-table defimpl threads it back into the right mount slot. If you see code that pattern-matches a protocol op as a 2-tuple `{:ok, x}`, that is a bug.

The one exception is `walk/3`, which returns a bare `Enumerable.t()` — cache state populated *during* enumeration does not escape (see SPEC §"The cache-eviction caveat"). For agent loops that re-touch the same files after a walk, call `materialize/2` first.

## `walk/3` is lenient unless `strict: true`

By default `walk/3` skips a directory whose `readdir/2` fails and an entry whose `stat/2` fails, silently. With `strict: true` it yields `{:error, %VFS.Error{}}` in their place (path in the caller's view, mount attached by the dispatcher) and carries on — a **tagged element, never a raise**, so the mount table remaps it with a plain `Stream.flat_map` and nothing needs `try/rescue`. Code that consumes a strict walk matches both element shapes.

- `VFS.contents/2` and `VFS.diff/3` walk strictly by default: an unlistable directory fails the call. `strict: false` is the opt-out.
- A backend with its own `walk/3` **must honour `:strict`** (read it with `VFS.Default.strict?/1`). One that ignores it is silently lenient; the conformance suite is what catches it, not anything at run time (pinned as a known limitation in `contracts_test.exs`).
- The mount-table defimpl follows one rule: **a directory with a mount below it is listed by the table, with its own `readdir/2`**, whatever the covering backend's `stat/2` or `walk/3` says of that path (the backend's names; `:enoent`/`:enotdir` means none; plus the way down to each mount). Each name is then a path of its own. A path with no mount below it belongs wholly to one mount, and that backend's `walk/3` is the answer, called with the caller's options and its paths put back in the caller's view. There is no shadowing filter: a backend is never asked to walk a path another mount covers. If the listing of such a directory fails, the error is the walk's (when strict), the mounts below are still walked, and so is whatever the covering backend's own lenient walk yields outside them (a nested table's mounts). The invariant, pinned as a property over random tables, nested ones included: every error a walk through a table yields is the error `VFS.stat/2` or `VFS.readdir/2` returns for that path, and no path is yielded twice.
- What it costs, pinned with a spy: for each directory above a mount that the walk reaches, one `readdir/2` to the backend covering it, and with `include_dirs: true` one `stat/2`. Where the backend holds that directory these are calls its own walk would have made (without `:include_dirs` the table makes one `stat/2` fewer); where it does not, they are extra: one listing per such directory, from `/` or from any root. Everything else is the bare walk of each backend. A backend with a native `walk/3` and a mount inside it is walked once per entry of those directories, not once in all.
- `:max_depth` counts from each mount's root, as before: a mountpoint starts again from the caller's limit.
- A table with no mounts is an empty walk from its root, strict or not, wherever it is mounted, although `stat/2` of that root is `:enoent`.
- A backend's `stat/2` or `readdir/2` reason that is not a `%VFS.Error{}` is `:eio` at that path, in a strict walk and from the table's own `stat/2` and `readdir/2` (which used to raise `CaseClauseError`), so a walk through nested tables is total. The message names no path and never prints the reason.
- Known limitation, tagged: a lenient walk over an unbounded listing of names that cannot be `stat`'ed never yields (strict, each is an error element; the mounts below come first either way).
- "Complete" means with respect to what the backends' `stat/2`/`readdir/2` report. A file no listing leads to is a `@tag :known_limitation` test.

## Path contract

All paths reaching a backend impl are:

- absolute,
- already normalized (no `.`/`..`/double slashes),
- leading `/`.

Mount-prefix stripping happens in `VFS`'s defimpl **before** the call reaches a backend. A backend impl should never see a path containing its own mountpoint. Path normalization is centralized in `VFS.Path`; do not reinvent it elsewhere.

## Errors are structured `%VFS.Error{}` exceptions

Every fallible protocol op returns `{:ok, ...} | {:error, %VFS.Error{}}`. The struct has four fields: `:kind` (a POSIX-style atom), `:path` (the path that failed, in the user's view), `:mount` (the mountpoint that handled it, attached by the dispatcher), and `:message` (human-readable, defaulted from kind+path).

Pattern-match on `:kind` for control flow. `:kind` is one of:

| Kind | When |
|---|---|
| `:enoent` | path doesn't exist |
| `:eexist` | path already exists (e.g. `mkdir` collision) |
| `:eisdir` | expected a file, got a directory |
| `:enotdir` | expected a directory, got a file |
| `:erofs` | the **mount or wrapper** is read-only |
| `:enotsup` | the **backend** doesn't implement this op |
| `:eacces` | permission denied |
| `:einval` | bad argument (e.g. malformed path or option) |
| `:exdev` | cross-mount op that can't be atomic |
| `:eio` | underlying I/O failure |
| `:eloop` | symlink loop |

`:erofs` vs `:enotsup` is a real distinction: a read-only-wrapping defimpl refuses writes with `:erofs`; a backend that simply doesn't implement an op returns `:enotsup`. Pyex's old "format Python error string in the FS layer" pattern is wrong — error formatting belongs at the consumer boundary, not in vfs. Errors are also raisable (`raise VFS.Error, kind: ..., path: ...`) for `!`-style helpers.

## `%VFS.Stat{}`, not `File.Stat`

Exactly four fields:

- `type :: :regular | :directory | :symlink | :other` — atom, mirrors stdlib `File.Stat`. **Never** add `is_file`/`is_directory` booleans.
- `mtime :: DateTime.t()` — not Erlang datetime tuples. New abstraction, no legacy burden.
- `mode :: non_neg_integer() | nil` — explicitly nullable; S3 has no meaningful mode.
- `size :: non_neg_integer()` — bytes for files; backends usually return 0 for directories.

Don't grow this struct. Backend-specific metadata (blob SHA, S3 ETag, etc.) is exposed via backend-module getters, never through the universal stat shape.

## `readdir/2` returns `Enumerable.t(String.t())`, not necessarily a list

Bounded backends (Memory, future SQLite-backed, etc.) should return a list of names — the simplest Enumerable, supports `length/1` and `Enum.sort/1` natively. Unbounded or paginated backends (S3 with millions of keys, a virtual `/integers/N` namespace, a database cursor) should return a `Stream`. Consumers must treat the result as Enumerable: use `Enum.to_list/1` only when you know it's bounded; use `Stream.take/2` when you don't.

The mount-table dispatcher detects list-vs-stream and merges synthetic mountpoint children appropriately — sorted+deduped for bounded, concat-with-synthetic-prepended for unbounded.

This is the design that lets vfs front a real S3 or git backend with realistically-sized listings without exploding memory. See `test/support/lazy_dir.ex` for a worked example.

## Read API: `stream_read/3` is primary, `read_file/2` is derived

`read_file/2` is not a protocol op at all: the public helper `VFS.read_file/2` runs `stream_read/3` into a binary via `IO.iodata_to_binary`, so every backend gets the eager read for free. New backends implement `stream_read/3` only. A backend with a measurably faster eager path (e.g. `VFS.Memory`, where the bytes are already in hand) returns a single-chunk stream from `stream_read/3`.

If you ever materialize a binary to then re-stream it, you're doing it backwards.

## Keep the protocol minimal — the bar for new ops is high

The protocol surface is **11 callbacks**: `exists?`, `stat`, `readdir`, `stream_read`, `walk`, `write_file`, `append_file`, `mkdir`, `rm`, `materialize`, `capabilities`. Ten shipped in 0.1.0; `append_file/3` was added in 0.1.1 (issue #4). It met the bar below: composed from `stream_read` + `write_file` it costs the size of the file on every append, and backends differ (`VFS.Memory` extends a binary in place; an object store or a database appends its own way). `VFS.Skeleton` supplies defaults for three of them — `walk/3`, `materialize/2`, `append_file/3` — so a `defimpl` that uses it writes eight; one that does not must define all eleven (`VFS.Default.walk/3` and `VFS.Default.append_file/3` are the one-line delegations).

A new protocol op is justified only when:

1. It cannot be expressed efficiently in terms of the existing callbacks, **and**
2. Multiple backend types could meaningfully implement it differently (i.e. pushdown matters).

Things that are explicitly **not** protocol ops:

- `read_file` — derived in `VFS.read_file/2` from `stream_read/3`. Backends that have an eager fast path can return a single-chunk stream from `stream_read`.
- `grep`, `glob`, `find`, `cp` — out of the core. Either consumer code or a future companion package. The library is a filesystem abstraction; search and composition are layers above.
- `rename` — a `VFS` helper (`VFS.rename/3`, since 0.1.1), not a protocol op: a write then a remove, within one mount, `:exdev` across mounts. There is no `:rename` capability; a native rename would need a new callback, and that bar has not been met.
- `lstat`, `readlink`, `symlink`, `link` — no v1 backend uses these. Add when there's a real consumer.
- `chmod` — no real consumer yet. Memory tracks modes internally if needed; lift to a separate `VFS.Permissioned` protocol if a future backend cares.
- An `append: true` option on `write_file/4`, or an `:append` capability — rejected (PR #9). A backend ignores options it does not know, so an append sent as an option to a backend that did not implement it replaces the file. That is why `append_file/3` is a callback and takes no options.
- `hash` — deferred to an optional secondary protocol if patterns recur.
- `contents`, `diff` — **not protocol ops, but shipped as `VFS` helpers** (`VFS.contents/2`, `VFS.diff/3`): compositions of `walk/3` + `stat` sizes + `stream_read/3`, bounded by `:max_entries` / `:max_files` / `:max_bytes`. Only `:max_entries` bounds the traversal itself (it counts directories too); `:max_files` and `:max_bytes` count what is read. Both walk with `strict: true` by default, so a directory whose `readdir` fails (or an entry whose `stat` fails) fails the call with that error; `strict: false` gives the lenient walk, where such a directory is silently absent. A backend-native diff (git tree diff, checksum pushdown) is still deferred to an optional secondary protocol if a real backend needs it.
- `%VFS.Match{}` or any op-specific result struct — plain tuples in consumer code; named types are a consumer-side concern.

Backend-specific perf optimizations (e.g. an exgit pack-internal scanner) live in the backend module, **not** the core protocol. The protocol provides correctness and portability; the backend module provides peak perf when a caller can commit to a specific backend. This is the "escape hatch" pattern; it is not a leak.

## Capabilities

`capabilities/1` returns `MapSet.t(atom)`. Documented atoms: `:read`, `:write`, `:mkdir` (write does not imply mkdir — flat-keyed backends like S3 support `:write` without it), `:native_walk`, `:native_stream_read`, `:lazy`. Don't introduce new ones without a concrete consumer that needs to branch on them. There is no `:append`: appending is the `append_file/3` callback, which every backend has (natively or by the skeleton default), so there is nothing to branch on; `:write` covers it.

`capabilities/1` of a mount table is the intersection across its mounts. To ask about one path — "does the mount that owns this accept writes?" — use `VFS.has_capabilities_at?(fs, path, :write)` (one capability or a list; all must be present), or `VFS.capabilities_at/2` to inspect the whole set. Both route like every other op (normalized path, longest mount, nested mount tables followed) and raise `ArgumentError` on a non-absolute path. A synthetic directory above a mountpoint has exactly `:read`; a path no mount owns has none. Neither is telemetry-instrumented.

## Observability — `:telemetry` events, OTel-ready

VFS is a hot-path dep in agent loops. Observability is non-optional. Every public op in the `VFS` module is wrapped in `:telemetry.span/3` so consumers can attach OpenTelemetry handlers, log handlers, metric handlers without us caring how.

**Event taxonomy** — `[:vfs, <op>, :start | :stop | :exception]` for every public op. Stable contract; treat additions like a SemVer-bumping API change.

| Event prefix | Metadata (start) | Measurements (stop) |
|---|---|---|
| `[:vfs, :read_file, _]` | `%{path, impl}` | `%{duration, bytes}` |
| `[:vfs, :stream_read, _]` | `%{path, impl, opts}` | `%{duration}` (open only; per-chunk not emitted) |
| `[:vfs, :write_file, _]` | `%{path, impl, bytes}` | `%{duration}` |
| `[:vfs, :append_file, _]` | `%{path, impl, bytes}` | `%{duration}` |
| `[:vfs, :rename, _]` | `%{from, to, impl}` | `%{duration}` |
| `[:vfs, :mkdir, _]` | `%{path, impl, opts}` | `%{duration}` |
| `[:vfs, :rm, _]` | `%{path, impl, opts}` | `%{duration}` |
| `[:vfs, :walk, _]` | `%{root, impl, opts}` | `%{duration, entries}` (terminal — emitted on enumeration end; `entries` does not count a strict walk's error elements) |
| `[:vfs, :materialize, _]` | `%{impl}` | `%{duration}` |
| `[:vfs, :contents, _]` | `%{impl, opts}` | `%{duration, files, bytes}` (counts are 0 on error) |
| `[:vfs, :diff, _]` | `%{impl, before_impl, opts}` (`impl` is the `later` side) | `%{duration, added, changed, removed, bytes}` (`bytes` = bytes read; counts are 0 on error) |
| `[:vfs, :cache, :hit]` / `[:vfs, :cache, :miss]` | `%{path, impl}` | `%{}` |

On error the `:stop` event metadata also includes `%{error: %VFS.Error{...}}`.

`append_file` emits only its own event: the helper calls the protocol callback directly, and the default implementation's read and write go through the protocol too, never through the instrumented helpers. `bytes` is the size of the appended content, not of the file.

`rename` is a composition; it emits only its own event, not those of the read, write and remove inside it.

`contents` and `diff` are compositions of `walk` + `stream_read` but emit **only their own span** — one event pair per call, not one per file. They call the protocol directly rather than the instrumented helpers.

Rules:

- Telemetry calls live in the **`VFS` public-module helpers**, not in protocol impls. Wrapping at the helper layer means every consumer gets instrumentation for free, the protocol stays clean, and impls don't have to remember to emit. The one exception is `[:vfs, :cache, :hit | :miss]` — those are emitted by lazy backends themselves, since only they know.
- `metadata.impl` carries the impl module (`impl.__struct__`), not the full struct. Cheap, sufficient for grouping in dashboards.
- Treat the event names and metadata keys as a public contract. Renaming an event is a breaking change.
- The conformance suite asserts every helper emits the right `:start`/`:stop` (or `:exception`) pair via a test handler that forwards to `self()`. Drift is caught immediately.
- We ship a `vfs_otel` companion package later if we want a turnkey OTel bridge, but the primary library stays at the `:telemetry` layer — every Elixir consumer already has telemetry handlers in their toolbox.

## Dependencies

- **Runtime deps:** `:telemetry` only. It is universally treated as effectively-stdlib in the Elixir ecosystem (Phoenix, Ecto, Broadway, Oban all depend on it) and is the seam that makes OTel integration work. **No other runtime deps without explicit discussion.** This is load-bearing: vfs is a *pure library* — no `Application`, no `start_link`, no global ETS, no init-on-load. The user-visible state is exactly what they hold in their hand. That property is *why* this can be passed across an agent loop, run inside a release, on Nerves, or in a test sandbox without ceremony.
- **Dev/test deps:** `:stream_data`, `:dialyxir`, `:credo`, `:excoveralls`, `:ex_doc`, `:benchee` (optional perf tracking).
- Backend libraries (`:exgit`, future S3 impl, etc.) take `:vfs` as an **optional** dep — never the reverse. Dependency direction is backend → vfs. Per Dave: vfs is the abstraction, exgit is the concrete thing.

## Code quality bar

- `@spec` on every public function (including all protocol callbacks and `VFS` helpers). Specs match the protocol contract exactly — no quietly-relaxed return shapes.
- `@moduledoc` on every public module. No `@moduledoc false` on a public surface.
- `@doc` plus at least one example (ideally a doctest) on every public function.
- `@type t` for every public struct, with `@enforce_keys` where missing fields would be a bug.
- Use parametric type specs everywhere (`MapSet.t(atom)`, `Enumerable.t(binary)`), never the bare unparameterized form. Set-theoretic types in 1.18+ catch real bugs from these.
- Comments are for the *why*, never the *what*. Acceptable forms: invariants, hidden constraints, references to spec sections (`# See SPEC.md §"cache-eviction caveat"`). Self-describing identifiers carry the *what*.
- No premature abstractions. Three similar lines beat a wrong abstraction. Don't build `VFS.Foo` until two callers actually need it.
- Pattern-match in function heads to express the contract — prefer `def stream_read(%VFS.Memory{} = mem, path, opts)` over `case impl.__struct__` in the body.
- Idiomatic Elixir baseline: `Stream.resource/3` for `walk`; `Task.async_stream/3` for parallel ops; `IO.iodata_to_binary/1` (canonical) for the iodata roll-up; pin operator (`^`) where it clarifies; no `String.to_atom/1` on dynamic input; no `try/rescue` for control flow.

## Testing discipline (the rules that earned us trust)

This library powers an AI agent platform that spends real money in tokens.
Bugs in retrieval / context construction propagate to downstream model
behavior with no easy backtracking. The bar is correctness-first; speed
is a downstream concern.

The audit on 2026-05-02 surfaced four bugs that **slipped past 100% line
coverage, 93% mutation kill rate, and a comprehensive conformance suite**.
Each bug was missing code (a missing filter, missing branch, missing
guard, missing composition step), not wrong code — and all our existing
tests verified "the code does what we wrote it to do," not "the code
matches the contract we publish."

The five rules below codify what we learned. They apply forever.

**1. Every published contract claim has a property test that proves it.**
A `@doc` or `@spec` claim is a promise to consumers. Each promise gets
a property in `test/vfs/contracts_test.exs`. The four bugs were all
contract claims that had no property: walk-equals-namespace, lazy-readdir,
seed-consistency, line-range-validity. Property tests are written
*before* the fix, not after. RED → GREEN.

**2. Documented limitations are tagged failing tests, not docstring prose.**
A docstring saying "X is not yet supported" is a TODO with no enforcement.
Either the limitation is real and gets a `@tag :known_limitation` failing
test that fails with a clear message about why, or it gets fixed. No
silent gaps.

**3. Public constructors get adversarial input properties.**
Anything that takes user data (`VFS.Memory.new/1`, `VFS.Path.normalize/1`,
opts to `stream_read/3`) gets property tests over arbitrary integers,
binaries, and shapes. Inputs in production come from LLM-generated tool
calls, network responses, runtime config. Surprise crashes there are
worse than `:einval`; silent wrong answers are worst of all.

**4. The conformance suite covers every shipped backend.**
A backend that ships and isn't in the conformance suite is shipping with
unverified contract behavior. AppService surfaced its own bug (didn't
honor `:byte_range` / `:line_range` / `:chunk_size`) the moment it was
added to conformance. New backends add one parametrization to the suite;
no exceptions for "this one is special."

**5. When a reviewer finds a bug, write the contract property first.**
The order is: receive bug report → write a property test that captures
the *contract* the bug violates → see it fail → write the fix → see it
pass. Reverse order risks fixes that match the bug report's exact shape
but miss the broader contract.

These rules sit alongside the existing testing bar:

## Testing bar

- **Coverage gate is 100% line, no exceptions.** ExCoveralls. Genuinely unreachable branches use a single-line `# coveralls-ignore-next-line` with a comment explaining why. CI fails the build if coverage drops below 100%. The library is small enough that the floor is achievable; "95% with handwave" is a slippery floor for a foundational dep.
- **Conformance suite as a `use`-able macro.** `VFS.ConformanceCase` parametrized on a `backend_factory`. Every backend (`VFS.Memory`, `%VFS{}` mount table, the test-only `LazyFake` in `test/support/`, downstream `defimpl`s in exgit/pyex) runs the *exact* same test set. Adding a backend = one parametrization, never duplicated tests. The harness is the contract.
- **Stateful property testing with `:stream_data`.** A small `VFS.Test.CommandDSL` generates random sequences of `{:write, path, bytes} | {:read, path} | {:rm, path} | {:walk, root}` actions; an interpreter runs them against both a reference model (`%{path => bytes}` map) and the impl under test, asserting observable behavior matches at every step. This is the technique most Elixir libs skip and pay for later — we don't skip it.
- **Plain property tests** for cross-cutting invariants:
  - path normalization is idempotent (`normalize(normalize(p)) == normalize(p)`) and always absolute,
  - `write_file` then `read_file` round-trips for any binary,
  - `walk` enumerates exactly the set produced by recursive `readdir`+`stat`,
  - state threaded back from any read sequence is itself a valid impl (re-readable),
  - capability claims match observed behavior (if `:write` ∉ caps → every mutation returns `:erofs` or `:enotsup`).
- **State threading is directly tested.** `VFS.Test.LazyFake` (in `test/support/`) is a backend whose struct counts cache hits/misses. A property test asserts: for any read sequence, threading state back yields strictly fewer misses than discarding it. This makes the central design invariant a checkable claim, not just docs.
- **Telemetry events are tested.** Every public-helper test attaches a forwarder handler and asserts the right `[:vfs, _, :start | :stop]` pair (or `:exception` for negative-path tests) was emitted with the expected metadata/measurements keys. Catches drift in the observability contract.
- **Doctests on every public function.** They are the primary usage docs and the first thing readers see on hex.pm.
- **`async: true` everywhere.** Backends are immutable structs; tests have no shared state.
- **No mocks for backends.** If you want one, you want a `VFS.Memory`. Backend conformance verifies against real impls; downstream backends run the conformance suite themselves against real fixtures.
- **Every error atom return path has a named test.** POSIX-atom drift is the most likely consumer-facing regression and the cheapest to gate on. The conformance suite walks an `errors_table/0` so adding a new error atom forces test coverage.
- **CI runs the suite twice** — once with `consolidate_protocols: true` (release-style), once off (dev-style). Catches consolidation-mode bugs that only show in releases.
- `consolidate_protocols: Mix.env() != :test` in `mix.exs`. Without it, test-only `defimpl`s aren't picked up across reloads.

## Toolchain & gates

**Versions:**

- **Elixir floor for users: `~> 1.16`** in `mix.exs` (the `elixir:` requirement), lowered from 1.18 for 0.1.0 (commit `bf985da`) — nothing in `lib/` needs anything newer, and a foundational dep should run everywhere its consumers do. The 1.18+ niceties (set-theoretic type warnings, parametric type checking) still apply to *development*, which runs on the bleeding edge.
- **Local dev + CI also run the latest pre-release** (1.20-rc as of this writing). We deliberately ride the bleeding edge of the toolchain so new compiler warnings, type-inference checks, and `mix xref` capabilities surface here first. Anything 1.20-rc flags, we fix or pragma. The `mise.toml` / `.tool-versions` pins the rc; users on 1.16 still get a working library.
- CI matrix: four legs — `1.16.3/OTP 26.2` (floor), `1.18.4/OTP 27.2` (current stable), `1.20-rc/OTP 27.2` (bleeding edge, the real gate), and `1.18.4/OTP 27.2` again with `VFS_CONSOLIDATE_PROTOCOLS=true` (release-style consolidation).

**The `mix check` aggregator is the single command that gates every commit.** Defined as an alias in `mix.exs`:

```elixir
aliases: [
  check: [
    "format --check-formatted",
    "compile --warnings-as-errors",
    "credo",
    "dialyzer",
    "coveralls --raise"   # 100% gate; drops fail the build
  ]
]
```

- **`mix check` runs every time, before every commit and in CI.** That is non-negotiable. A pre-commit hook (`.git/hooks/pre-commit` calling `mix check`, set up via a `mix setup` alias) wires this locally. CI runs the same `mix check` — same command, same gates, no divergence.
- **Credo: default config, not `--strict`.** Strict trips on legitimate patterns in protocol-heavy libraries (e.g. nested `defimpl` blocks). A small `.credo.exs` documents any disabled checks with a one-line reason.
- **Dialyzer: warnings-as-errors with the strict flag set** — `flags: [:error_handling, :unknown, :unmatched_returns, :extra_return, :missing_return]`. PLT cached in CI keyed on `mix.lock`.
- **`elixirc_options: [warnings_as_errors: true]`** in `:prod` and `:test`. Type-system warnings from 1.18+/1.20-rc are bugs to fix, not noise to ignore.
- **`mix format --migrate`** is run as part of `format` to auto-upgrade deprecated forms.

## Test tags and what each runs

Default `mix test` runs the unit + property + doctest suite only. Two
opt-in integration tag scopes:

  * `:integration` — local-only integration tests (e.g. `test/integration/exgit_test.exs`,
    which builds a fixture git repo entirely in pure Elixir and exercises
    the protocol against a real `Exgit.Repository`). No network.
  * `:integration_network` — real-network smoke tests
    (e.g. `test/integration/codesearch_smoke_test.exs`, which clones
    `anthropics/skills` over HTTPS and runs codesearch over it). Slow,
    flaky if the network drops, opt-in only.

```sh
mix test                                   # unit + property + doctest only
mix test --include integration             # + local integration (exgit fixtures)
mix test --include integration_network     # + real-network smokes
mix test --include integration --include integration_network   # everything
```

`mix check` (the gate that runs every commit) only runs default-scoped
tests for speed and reliability. Network tests live outside the gate by
design — they're a smoke check you trigger when you want to validate
the full stack against real GitHub, not on every commit.

## Useful commands

```sh
mix setup                  # deps.get + dialyzer PLT build + install pre-commit hook
mix check                  # the full gate: format, compile -W, credo, dialyzer, 100% coverage. RUN BEFORE EVERY COMMIT.
mix test                   # fast loop
mix test --cover           # local coverage check
mix test path/to/file_test.exs:42
mix coveralls.html         # detailed coverage report (open cover/excoveralls.html)
mix format                 # auto-fix + --migrate for deprecated forms
mix credo
mix dialyzer
mix docs                   # ex_doc — first sentence of @moduledoc lands on hex.pm, write it deliberately
                           # (a cosmetic beam_load error about 'Elixir.Vfs' on macOS is ex_doc camelizing
                           # the :vfs app name + case-insensitive APFS serving Elixir.VFS.beam — harmless)
mix vfs.mutate             # mutation testing — run periodically, NOT in mix check (slow)
mix vfs.mutate --file lib/vfs/memory.ex  # single file
mix vfs.audit              # static perf audit (regex-based; see dev/mix/tasks/vfs.audit.ex)
mix run bench/path.exs     # individual benchmarks; see bench/baselines.md
```

## Performance discipline

- **`mix vfs.audit`** flags known anti-patterns (`++` between unbounded
  lists, `length/1` in hot paths, `Map.size/1` instead of `map_size/1`,
  etc.). Mark intentional exceptions with a trailing `# vfs:audit-ok`
  pragma; always include a justification. Run before every commit.
- **`bench/baselines.md`** documents reference numbers on a known
  reference machine. A 2× regression from baseline on any headline
  metric (path normalization, mount dispatch, walk throughput) is a
  signal to investigate before merging.
- The mount-table tax is real (~1–2 µs/op). For tight inner loops where
  the mount is fixed, consider calling the backend's `defimpl` directly
  via `VFS.Mountable.stream_read(backend, path, [])` instead of going
  through `VFS.read_file(mount_table, path)` (there is no
  `VFS.Mountable.read_file/2` — the eager read is a `VFS`-helper
  derivation).

## Mutation testing

We ship a custom `mix vfs.mutate` task (purposefully simple — text-based,
~150 lines). It applies one mutation at a time from a curated rule set
(`>=` ↔ `>`, `<=` ↔ `<`, `==` ↔ `!=`, `&&` ↔ `||`, `and` ↔ `or`, etc.),
runs the test suite, and reports survivors. Surviving mutations indicate
test gaps — code paths that ran but weren't actually verified.

Run periodically (not on every commit — it's ~1.5 min per file). Healthy
kill rate: **>90%** with no real-bug survivors. Current rate is 93%; the
3 remaining are a string-literal false positive and two equivalent
mutations (different code, same observable behavior).

Mutation testing is the cure for "100% line coverage but bugs slip
through" — the lines run, but no assertion catches the wrong answer.

## Changelog and releases

`CHANGELOG.md` is hand-written, follows [Keep a Changelog 1.1.0](https://keepachangelog.com/en/1.1.0/), and is the source for every release's notes. Adapted from the release practice of our `lua` library.

- **A PR does not edit `CHANGELOG.md`.** Every PR adding lines at the same place gives every other open PR a conflict, and entries written one PR at a time do not add up to something a person can read. The file is assembled from PR descriptions when a release is prepared, on a release-prep branch. `[Unreleased]` is filled in at release time; it currently still holds entries written before this convention, which the next release folds in.
- **The PR description carries a `## Changelog` section** (the PR template has it). Group entries under `### Added`, `### Changed`, `### Deprecated`, `### Removed`, `### Fixed` or `### Security`, using only the ones needed. If nothing is visible to a user or a backend author, write `None`. Keep it accurate when the PR changes during review: it is the source for the release.
- **Write entries for a developer who upgrades**: what changed for them, in plain words, not how it was implemented. Internal work (CI, refactors, tests, tooling) is left out. A performance gain gets at most one line, with a measured figure. Every claim is checked against the code, not the PR title.
- **Breaking goes under Changed**, starting with **Breaking:**, and says what used to happen, what happens now, and what to do. A "fix" that makes a previously accepted input fail, or changes which `:kind` a failure returns, is Breaking, not Fixed.
- **Every change to `VFS.Mountable` is Breaking**, with what a backend implementer must do (the callback to add and a minimal implementation), because a new callback breaks every hand-written backend. The same care applies to the rest of the public contract: capability atoms, `%VFS.Error{}` kinds, `%VFS.Stat{}` fields, telemetry event names and metadata keys, and error message text.
- **Releases happen only through the `prepare-release` skill** (`.claude/skills/prepare-release/SKILL.md`), which holds the whole procedure: the assessment against the last tag, the version argument, the changelog and release PRs, and the draft GitHub release. It stops for the owner's explicit go before cutting anything.
- **Nobody tags or publishes by hand.** No `git tag`, no `mix hex.publish`. Publishing the draft GitHub release pushes the tag and triggers `.github/workflows/release.yml`, which runs the gates and publishes to Hex.

Example PR description section (the shape only; `VFS.example/2` and its behavior are placeholders, not real API):

```markdown
## Changelog

### Changed

- **Breaking:** `VFS.example/2` returns `<new result>` for `<input>`. It used
  to return `<old result>`. `<What the caller changes.>`

### Fixed

- `VFS.example/2` no longer `<wrong behavior>` when `<condition>`.
```

## When in doubt

- Default to **no** for protocol changes. The surface is small on purpose.
- Default to **no** for new runtime deps, new `%VFS.Stat{}` fields, new error atoms, new capability atoms.
- SPEC.md is the source of truth; if it disagrees with code, the code is wrong (or the spec needs an explicit amendment first).
