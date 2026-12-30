defprotocol VFS.Mountable do
  @moduledoc """
  Pluggable virtual filesystem.

  Implementations are plain structs; the protocol dispatches on the struct
  type. Backend authors typically use `VFS.Skeleton` inside their `defimpl`
  block to inherit defaults for `walk/3`, `materialize/2` and
  `append_file/3`, then override whichever they want native impls for.

  The protocol has eleven callbacks: `exists?/2`, `stat/2`, `readdir/2`,
  `stream_read/3`, `walk/3`, `materialize/2`, `write_file/4`,
  `append_file/3`, `mkdir/3`, `rm/3` and `capabilities/1`.

  > #### Implementing the protocol without `VFS.Skeleton` {: .info}
  >
  > A `defimpl` that does not `use VFS.Skeleton` must define all eleven.
  > `append_file/3` was added after 0.1.0: an implementation written
  > against 0.1.0 compiles with a warning and raises
  > `UndefinedFunctionError` when an append reaches it. One line brings
  > it up to date:
  >
  >     def append_file(impl, path, content), do: VFS.Default.append_file(impl, path, content)

  ## Path contract

  All paths reaching a backend are absolute, already normalized, with a
  leading `/`. Backends behave as if rooted at `/`. Mount-prefix stripping
  happens in `VFS`'s defimpl before the call reaches a leaf backend.

  ## State threading

  *Every* operation — including reads — returns the (possibly updated)
  impl as the last element of its success tuple. Lazy backends (e.g. an
  exgit-backed mount with a partial-clone repo) cache fetched data in their
  struct on read; throwing the updated struct away destroys those caches.
  Callers thread the new state forward.

  The one exception is `walk/3`, which returns a bare `t:Enumerable.t/0`.
  Cache state populated during enumeration does not escape — call
  `materialize/2` first if you need the cache primed before iteration.

  ## Errors

  All errors are `%VFS.Error{}` exceptions. Pattern match on `:kind` for
  flow control:

      case VFS.read_file(fs, path) do
        {:ok, bin, fs} -> ...
        {:error, %VFS.Error{kind: :enoent}} -> ...
        {:error, %VFS.Error{kind: :eisdir}} -> ...
      end

  See `VFS.Error` for the full set of `:kind` values.
  """

  @typedoc "Any struct that implements `VFS.Mountable`."
  @type t :: struct()

  @typedoc "An absolute, normalized path (see `VFS.Path`)."
  @type path :: String.t()

  @typedoc """
  Capability flags reported by `capabilities/1`.

    * `:read`   — `stream_read/3`, `stat/2`, `readdir/2`, `walk/3` work.
    * `:write`  — `write_file/4`, `append_file/3` and `rm/3` work on file
                  paths. (Does NOT
                  imply `mkdir/3`; flat-keyed backends like S3 / postgres
                  support `:write` without `:mkdir`.)
    * `:mkdir`  — `mkdir/3` works (the backend models empty directories).
    * `:lazy`   — `materialize/2` does meaningful work (the backend has
                  a cache that can be pre-warmed).
    * `:native_walk`        — `walk/3` is implemented natively (faster than
                              the default composed-from-stat-and-readdir).
    * `:native_stream_read` — `stream_read/3` is implemented natively.
  """
  @type capability ::
          :read
          | :write
          | :mkdir
          | :native_walk
          | :native_stream_read
          | :lazy

  # ── queries — return state because lazy backends mutate cache on read ──

  @doc """
  Return whether `path` exists, plus the possibly cache-updated impl.

  Implementations normalize `path`, check both files and directories, and
  return the updated impl even for negative lookups so lazy backends can keep
  metadata caches warm.
  """
  @spec exists?(t, path) :: {boolean, t}
  def exists?(impl, path)

  @doc """
  Return metadata for `path`.

  Success returns `%VFS.Stat{}` and the updated impl. Failure returns a
  structured `%VFS.Error{}`; callers pattern-match on `error.kind`.
  """
  @spec stat(t, path) :: {:ok, VFS.Stat.t(), t} | {:error, VFS.Error.t()}
  def stat(impl, path)

  @doc """
  Return entries directly under directory `path` — names only, no leading
  slash, no path separators within names.

  Returns an `t:Enumerable.t/0` of strings. Backends with bounded
  directories should return a list (the simplest Enumerable; `length/1`
  and `Enum.sort/1` work natively on it). Backends with paginated or
  unbounded listings (S3 with many keys, a database-backed store, a
  virtual `/integers/N` namespace) should return a `Stream`. Consumers
  should treat the result as an Enumerable: use `Enum.to_list/1` or
  `Stream.take/2` as appropriate; do not assume `length/1` works.

  Order: bounded backends should return entries in lexicographic order
  by convention (matches POSIX, S3 ListObjects). Unbounded backends
  document their order in the impl's moduledoc.
  """
  @spec readdir(t, path) :: {:ok, Enumerable.t(String.t()), t} | {:error, VFS.Error.t()}
  def readdir(impl, path)

  @doc """
  Open `path` for streaming read. Returns an `t:Enumerable.t/0` that emits
  binary chunks. Options:

    * `:chunk_size`  — default `64 * 1024`
    * `:byte_range`  — `{start, length}` — start is 0-based, returns up to
      `length` bytes starting at `start`
    * `:line_range`  — `{first, last}` — 1-based, inclusive line numbers;
      `last` may be `:end` to read to EOF

  The returned impl reflects state needed to *open* the stream; cache state
  populated during enumeration does not escape (see `walk/3` caveat).
  """
  @spec stream_read(t, path, keyword) ::
          {:ok, Enumerable.t(binary), t} | {:error, VFS.Error.t()}
  def stream_read(impl, path, opts)

  # ── streaming tree walk ──

  @doc """
  Lazily walk the tree under `root`. Returns an `t:Enumerable.t/0` that emits
  `{path, %VFS.Stat{}}` tuples. Options:

    * `:max_depth`        — `:infinity` (default) or non-neg integer
    * `:include_dirs`     — emit directory entries themselves (default `false`)
    * `:strict`           — report what cannot be listed (default `false`)

  By default a directory whose `readdir/2` fails and an entry whose
  `stat/2` fails are skipped silently. With `strict: true` (any value
  but `false` and `nil`) the walk yields `{:error, %VFS.Error{}}` in
  their place, with `:path` naming the directory or entry, and carries
  on; it never raises for them. Every other element is what the lenient
  walk yields. Consumers match `{:error, %VFS.Error{}}` first: a loose
  `{path, _}` pattern takes `:error` for a path, and a comprehension
  over `{path, %VFS.Stat{}}` drops the errors silently.

  **An impl with its own `walk/3` must honour `:strict`**: yield an
  error element for anything under `root` it cannot list, `root` itself
  included, instead of leaving it out. `VFS.contents/2` and `VFS.diff/3`
  rely on it to return a complete answer or an error. `VFS.Default.walk/3`
  (what `use VFS.Skeleton` gives) does; `VFS.Default.strict?/1` reads
  the option. The conformance suite in this repository's tests checks it.

  Options are checked by the `VFS.walk/3` helper, which raises
  `ArgumentError` for an unknown key or a value of the wrong type. A
  direct call to this callback is not checked.

  An impl yields error elements **only when `:strict` is truthy**.
  Without it every element is a `{path, %VFS.Stat{}}` tuple: callers of
  a lenient walk match that shape alone, and an error element they did
  not ask for is counted and passed on as if it were an entry.

  Returns a bare `t:Enumerable.t/0`, not a `{:ok, _, t}` tuple. Cache state
  populated during enumeration does not escape; call `materialize/2` first
  for agent loops that re-touch files after a walk.

  Default-implementation traversal is depth-first and **fully lazy**:
  `Stream.take/2` halts the traversal as soon as the consumer has enough,
  including over backends whose `readdir/2` returns an unbounded
  `t:Enumerable.t/0` (paginated S3 listings, virtual `/integers/N`-style
  namespaces, database cursors). The default walker pulls one entry at a
  time from each directory's readdir output.

  When the mount table contains overlapping mounts, walk respects
  longest-prefix shadowing — paths reachable only through a shadowed
  prefix are not yielded, matching `read_file/2`'s point-lookup behavior.
  """
  @spec walk(t, path, keyword) :: Enumerable.t({path, VFS.Stat.t()} | {:error, VFS.Error.t()})
  def walk(impl, root, opts)

  # ── eager prefetch lever for lazy backends ──

  @doc """
  Pre-warm any internal cache. Lazy backends (e.g. partial-clone exgit
  repos) use this to avoid per-blob round-trips during a subsequent bulk
  traversal. A non-lazy backend does no I/O and usually returns the impl
  unchanged; `VFS.Memory` builds its directory index if the struct has
  none (see "Structs without an index" in `VFS.Memory`).
  """
  @spec materialize(t, keyword) :: {:ok, t} | {:error, VFS.Error.t()}
  def materialize(impl, opts)

  # ── mutations ──

  @doc """
  Write `content` to `path`.

  Success returns the updated impl. Read-only wrappers should return `:erofs`;
  backends that fundamentally cannot write should return `:enotsup`.
  Options are reserved for future use.
  """
  @spec write_file(t, path, binary, keyword) :: {:ok, t} | {:error, VFS.Error.t()}
  def write_file(impl, path, content, opts)

  @doc """
  Add `content` to the end of the regular file at `path`, creating the
  file if it is missing.

  Everything but the content is as `write_file/4` on the same backend:
  the same handling of missing parent directories, the same errors
  (`:eisdir` for a directory, `:enotdir` beneath a file, `:erofs` or
  `:enotsup` on a backend that does not write), the same updated impl on
  success. Appending an empty binary to a missing file creates it empty.

  The default keeps that promise only for a backend whose
  `capabilities/1` is accurate about `:write`: without `:write` there it
  answers `:erofs` itself and never calls the backend. A backend that
  refuses writes with `:enotsup`, accepts writes without listing
  `:write`, or wraps a mount table (whose capabilities are an
  intersection) must implement `append_file/3` itself. See
  `VFS.Default.append_file/3`.

  It is a callback, and not a `write_file/4` option, because a backend
  ignores options it does not know: an append sent as an option to a
  backend that did not implement it would replace the file. It takes no
  options of its own for the same reason: there is none to honour, and
  one added later could not be relied on.

  `VFS.Skeleton` supplies a default, `VFS.Default.append_file/3`: read
  the file with the impl's own `stream_read/3`, then write old and new
  content together with its own `write_file/4`. That default costs the
  size of the file on every append (and about twice that in memory at
  its peak) and, on a backend whose data lives
  outside its struct, is not atomic (another writer's change between the
  read and the write is lost). Implement this natively where the store
  can append (`VFS.Memory` does; an object store with an append call or
  a database with `content || $1` would).
  """
  @spec append_file(t, path, binary) :: {:ok, t} | {:error, VFS.Error.t()}
  def append_file(impl, path, content)

  @doc """
  Create a directory at `path`. Options:

    * `:parents` — create missing intermediate directories (`mkdir -p`)
  """
  @spec mkdir(t, path, keyword) :: {:ok, t} | {:error, VFS.Error.t()}
  def mkdir(impl, path, opts)

  @doc """
  Remove `path`. Options:

    * `:recursive` — remove a directory and all contents (default `false`).
      Without `:recursive`, `rm` on a directory returns
      `{:error, %VFS.Error{kind: :eisdir}}`.
  """
  @spec rm(t, path, keyword) :: {:ok, t} | {:error, VFS.Error.t()}
  def rm(impl, path, opts)

  # ── introspection ──

  @doc """
  Return the set of capabilities this impl supports.

  Capability claims should match observed behavior: for example, a backend
  without `:mkdir` should consistently return `:erofs` or `:enotsup` from
  `mkdir/3`.
  """
  @spec capabilities(t) :: MapSet.t(capability)
  def capabilities(impl)
end
