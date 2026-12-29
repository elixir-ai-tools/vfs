# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

While the library is pre-1.0, breaking changes may land in minor versions; they
will always be flagged here.

## [Unreleased]

Additions requested by the `lua` package (issue #4). Nothing here changes an
existing `VFS.Mountable` callback; a backend written against 0.1.0 keeps
working unchanged.

### Added

  - **`VFS.capabilities_at/2`**: the capabilities of the mount that owns a
    path, where `capabilities/1` of a mount table gives only what all its
    mounts share. Nested mount tables are followed. A synthetic directory
    above a mountpoint has exactly `:read`; a path no mount owns has none.
    A path that is not absolute raises `ArgumentError`, like in the other
    helpers.
  - **`VFS.has_capabilities_at?/3`**: the predicate over it, for a gate:
    `VFS.has_capabilities_at?(fs, path, :write)` answers "does the mount
    that owns this path accept writes?". Takes one capability or a list
    (all must be present; an empty list is `true`), and raises
    `ArgumentError` for anything else.

### Fixed

- **Mount-table ops disagreed about synthetic directories.** A path that
  exists only because a mount sits below it (`/x` with a mount at
  `/x/y`) was a directory to `stat/2`, `exists?/2` and `readdir/2`, but
  the other ops routed it to the outer backend as if nothing were
  mounted below. `write_file(fs, "/x", _)` succeeded and left `/x` a
  regular file with `/x/y/k` still readable beneath it; `read_file(fs,
  "/x")` said `:enoent` for a path `stat` called a directory. Every op
  now agrees (property-tested in `test/vfs/contracts_test.exs`, written
  first, RED → GREEN):

  - `stream_read` / `read_file` and `write_file` → `:eisdir`.
  - `mkdir` → `:eexist`; with `parents: true` a success no-op.
  - `rm` → `:eisdir`; with `recursive: true` → `:exdev`, removing
    nothing. A removal never crosses a mount boundary: the mounts
    cannot be removed by `rm/3`, and the tree spans several backends.
  - A backend *file* at a path with a mount below it is shadowed, like
    any other path a mount covers: `stat` reports the directory,
    `readdir` lists the mount names, `walk` no longer emits the file.
  - A synthetic directory counts as an existing parent, so a plain
    `mkdir(fs, "/x/new")` succeeds instead of returning `:enoent`.

  **Behaviour changes for callers** (all on paths that have a mount
  below them; single-backend use and paths inside a mount are
  unaffected):

  - `write_file` that used to succeed now returns `:eisdir`.
  - `mkdir` that used to succeed (creating a redundant directory in the
    outer backend) now returns `:eexist`; `mkdir(parents: true)` that
    used to return `:enoent` on a table with no root mount now succeeds.
  - `rm(recursive: true)` that used to succeed — emptying the outer
    backend's part of the tree and leaving the mounts — now returns
    `:exdev` and removes nothing.
  - `read_file` / `stream_read` / `rm` return `:eisdir` where they
    returned `:enoent`.
  - `stat` reports `:directory`, and `walk` omits the entry, where the
    outer backend holds a file at such a path (previously `:regular`
    and listed).

- **`VFS.capabilities_at/2` reported no capabilities for some synthetic
  directories.** A path that is a directory only because a mount sits
  below it, but that a nested mount table with nothing there owns
  (`/n/x` with a nested table at `/n` and a mount at `/n/x/y`; `/` and
  `/a` with an empty nested table at `/` and a mount at `/a/b`), got the
  empty set although `exists?/2`, `stat/2` and `readdir/2` answer for
  it. A synthetic directory at any level of the table now reports at
  least `:read`; `:write` is never added.

## [0.1.0] - 2026-06-12

First public release.

### Release-readiness review (2026-06-10): four more contract bugs fixed

A multi-agent pre-release audit found four contract violations, each now
locked in by a property in `test/vfs/contracts_test.exs` (written first,
RED → GREEN):

  - **Mount-table `readdir` returned duplicate names.** Sibling mounts
    under a shared synthetic parent (`/a/b` and `/a/c`) each contributed
    an `"a"` entry to `readdir("/")`. Synthetic children are now deduped
    at the source.

  - **`VFS.Memory`'s `mkdir` missed `:eexist` for implicit directories
    and root**, and `parents: true` was non-idempotent (second call errored).
    Any existing directory — explicit, implicit, or root — is now
    `:eexist`, and `parents: true` is a success no-op over existing
    directories, matching `mkdir -p`.

  - **Dispatcher errors leaked backend-internal paths in messages.** The
    mount table rewrote `:path` into the user's namespace but left the
    default `:message` naming the mount-stripped path (`":enoent at /x"`
    for a failure at `/repo/x`). New `VFS.Error.put_path/2` regenerates
    the default message on rewrite; custom messages are preserved.

  - **`VFS.Memory.new/1` accepted non-binary seed keys/values**, deferring
    the crash to the first `stat`/`read`. Both now fail at construction
    with a clear `ArgumentError`.

  Also: `VFS.readdir/2`'s `@spec` claimed `[String.t()]` where the
  protocol (and the dispatcher's own unbounded branch) returns
  `Enumerable.t(String.t())`; the spec and docs now match the protocol.

### Audit (2026-05-02): four contract bugs found and fixed

A staff-level review surfaced four bugs that the existing 100%-coverage,
93%-mutation-kill-rate test suite missed because every test verified
"the code does what we wrote" rather than "the code matches the
published contract." Each is now a property in `test/vfs/contracts_test.exs`.

  - **walk leaked mount-shadowed paths.** When a longer-prefix mount
    overlaps a shorter one (e.g. `/` mount has `/a/old`, `/a` is mounted
    separately), `VFS.walk/3` emitted `/a/old` even though
    `VFS.read_file(fs, "/a/old")` returned `:enoent`. Walk now filters
    each emission against `VFS.__resolve__` to verify it routes back
    to the source mount; shadowed paths are dropped.

  - **Default walk eagerly consumed lazy `readdir`.** The protocol
    permits `readdir/2` to return an unbounded `Enumerable`. The old
    walker called `Enum.map` on the names, materializing the full
    stream before enqueuing children — making `walk |> Stream.take(N)`
    hang on backends like `LazyDir` whose readdir is infinite by design.
    Rewritten as recursive `Stream.flat_map` so the consumer's `take/2`
    bounds total work.

  - **`VFS.Memory.new/1` accepted contradictory seeds.** The constructor
    permitted seeds like `%{"/a" => "f", "/a/b" => "c"}` that produced
    state where `stat` reported `:regular` and `readdir` simultaneously
    treated the same path as a directory. Now validates: rejects `/`
    as a file key, rejects any pair of paths in a strict prefix
    relationship.

  - **`:line_range` accepted malformed `(first, last)` pairs.** `{2, 0}`,
    `{1, -1}`, `{3, 2}` slipped past validation and returned silent
    surprising slices. Critical for LLM tool boundaries that use line
    ranges to retrieve precise context windows: silent-wrong is worse
    than loud `:einval`. Now validates `last >= first AND last >= 1`
    when `last` is an integer.

### Changed

- Capabilities split: `:write` no longer implies `:mkdir`. Flat-keyed
  backends like `VFS.Test.AppService` (and future S3, postgres impls)
  declare `:write` without `:mkdir` since they don't model empty
  directories. Conformance suite gates `mkdir` tests on `:mkdir in caps`.

- Stream-option handling (`:chunk_size` / `:byte_range` / `:line_range`)
  extracted from `VFS.Memory` into the new public `VFS.StreamOptions`
  module. Every backend whose `stream_read/3` returns bytes now uses
  the same validated helper. Added because `VFS.Test.AppService`
  silently ignored those options before the audit caught it.

### Numbers after the audit

  - 331 tests / 45 properties / 36 doctests / 0 failures across all scopes
  - 100% line coverage
  - 97.7% mutation kill rate (up from 93%)
  - mix check clean: format, compile -W, credo, dialyzer, coverage
  - static perf audit (mix vfs.audit) clean: 0 high / 0 medium / 0 low findings

### Added
- `VFS.Mountable` protocol — pluggable virtual filesystem with state-threading reads.
- `VFS.Stat`, `VFS.Path`, `VFS.Error` foundation modules. Errors are
  structured `%VFS.Error{kind, path, mount, message}` exceptions; pattern
  match on `:kind` for control flow.
- `VFS.Memory` in-memory backend (read+write).
- `%VFS{}` mount table with longest-prefix routing; itself a `VFS.Mountable`.
- `VFS.Skeleton` macro for backend authors; `VFS.Default` fallback walk impl.
- `VFS.read_file/2` derived from `VFS.Mountable.stream_read/3`; use
  `VFS.stream_read/3` for `:chunk_size`, `:byte_range`, and `:line_range`
  options.
- Telemetry events under the `[:vfs, _, _]` prefix for the data-flow ops
  (`read_file`, `stream_read`, `write_file`, `mkdir`, `rm`, `walk`,
  `materialize`) plus `[:vfs, :cache, :hit | :miss]` from lazy backends.
- `VFS.assert_implemented!/1` for validating values at trust boundaries.
  `VFS.mount/3` calls it on every backend, so a struct without a
  `VFS.Mountable` impl fails fast at mount time with a helpful
  `ArgumentError` instead of a `Protocol.UndefinedError` at first use.
- Conformance test harness (`VFS.ConformanceCase`) parametrized over backend impls.
- `test/vfs/contracts_test.exs`: property tests over the published
  protocol contract — observation consistency (stat/readdir/exists?/
  read_file agreement), write/read round-trip, rm+read agreement,
  materialize idempotence, byte_range and line_range validation,
  capabilities reflect behavior, adversarial inputs to constructors,
  walk = read-reachable namespace, walk + take terminates over
  unbounded readdir.
- `lib/vfs/stream_options.ex`: shared option handler for backend
  authors, 100% covered by `test/vfs/stream_options_test.exs`.
- Conformance suite extended to `VFS.Test.AppService` (read+write,
  no mkdir) and `VFS.Test.LazyFake` (read-only).

[Unreleased]: https://github.com/ivarvong/vfs/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/ivarvong/vfs/releases/tag/v0.1.0
