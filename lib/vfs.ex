defmodule VFS do
  @moduledoc """
  Protocol-based virtual filesystem.

  `VFS` is both a *mount table* (a struct holding a list of
  `{mountpoint, backend}` pairs) and the *public API* for working with
  virtual filesystems. The struct itself implements `VFS.Mountable`, so
  mount tables nest naturally — you can mount a `%VFS{}` inside another
  `%VFS{}` for namespacing.

  The data-flow ops in this module — `read_file/2`, `stream_read/3`,
  `write_file/4`, `append_file/3`, `rename/3`, `mkdir/3`, `rm/3`,
  `walk/3`, `materialize/2`, `contents/2`, `diff/3` — are wrapped in
  `:telemetry.span/3` so consumers can attach OpenTelemetry, log, or
  metric handlers. The cheap lookups (`exists?/2`, `stat/2`,
  `readdir/2`, `capabilities/1`, `capabilities_at/2`,
  `has_capabilities_at?/3`) are not instrumented. The "Telemetry events"
  section below is the full, exact contract.

  ## Quick tour

      iex> fs = VFS.new() |> VFS.mount("/", VFS.Memory.new(%{"/repo/README.md" => "hello\\n", "/tmp/scratch" => ""}))
      iex> {:ok, "hello\\n", fs} = VFS.read_file(fs, "/repo/README.md")
      iex> {:ok, fs} = VFS.write_file(fs, "/tmp/scratch", "world\\n")
      iex> {:ok, "world\\n", _fs} = VFS.read_file(fs, "/tmp/scratch")
      iex> :ok
      :ok

  ## State threading

  Every op returns the (possibly updated) `%VFS{}` as the last element of
  its success tuple. Threading it forward preserves lazy backend caches.
  See `VFS.Mountable` for the full contract.

  ## Synthetic directories

  A path that has a mount below it is a directory, whether or not any
  backend has an entry there: with a mount at `/x/y`, `/x` is a
  directory containing `y`. Every op agrees on that:

      iex> fs = VFS.new() |> VFS.mount("/", VFS.Memory.new()) |> VFS.mount("/x/y", VFS.Memory.new(%{"/k" => "K"}))
      iex> {:ok, %VFS.Stat{type: :directory}, _} = VFS.stat(fs, "/x")
      iex> {:ok, ["y"], _} = VFS.readdir(fs, "/x")
      iex> {:error, %VFS.Error{kind: :eisdir}} = VFS.read_file(fs, "/x")
      iex> {:error, %VFS.Error{kind: :eisdir}} = VFS.write_file(fs, "/x", "boom")
      iex> {:error, %VFS.Error{kind: :eisdir}} = VFS.append_file(fs, "/x", "boom")
      iex> {:error, %VFS.Error{kind: :eexist}} = VFS.mkdir(fs, "/x")
      iex> {:ok, _} = VFS.mkdir(fs, "/x", parents: true)
      iex> {:error, %VFS.Error{kind: :eisdir}} = VFS.rm(fs, "/x")
      iex> {:error, %VFS.Error{kind: :exdev}} = VFS.rm(fs, "/x", recursive: true)
      iex> {:error, %VFS.Error{kind: :eisdir}} = VFS.rename(fs, "/x", "/z")
      iex> :ok
      :ok

  The mount wins over the backend above it. A *file* at `/x` in the
  outer backend is shadowed by a mount at `/x/y`, exactly as a file at
  `/x/y/old` would be: it is not listed by `walk/3`, not readable, and
  not removable through the mount table until the mount is removed. A
  real *directory* at `/x` in the outer backend merges with the
  synthetic one (`readdir/2` lists both sets of names).

  Four consequences worth knowing before relying on this:

    * **A shadowed file still occupies its backend.** With a backend
      file at `/x` and a mount at `/x/y`, `/x` stats as a directory and
      `mkdir(fs, "/x", parents: true)` succeeds — but creating `/x/new`
      is `:enotdir`, because the outer backend still holds a file at
      `/x` and nothing reachable through the table can remove it. Only
      `umount/2` of the mounts below clears it. Mount below a path the
      outer backend holds as a file only if that is what you want.
    * **A synthetic directory no mount covers cannot hold anything
      else.** With a mount at `/x/y` and none at `/` or `/x`, `/x` is a
      directory, but `write_file/4` and `mkdir/3` of `/x/new` are
      `:enoent`, with or without `parents: true`: there is no backend
      to put it in. Mount one at `/` or `/x` first.
    * **The table answers before the covering mount does.** On a
      synthetic directory under a read-only mount, `write_file/4` and
      `append_file/3` are `:eisdir` and `rm/3` is `:eisdir` / `:exdev`,
      not `:erofs`.
    * **`rm(fs, "/", recursive: true)` is `:exdev`** on any table with a
      mount below the root. To clear a workspace, remove each mount's
      contents: `readdir/2` the root and `rm/3` what it lists, mount by
      mount.

  ## Telemetry events

  All under the `[:vfs, _, _]` prefix:

    * `[:vfs, :read_file, :start | :stop | :exception]`
    * `[:vfs, :stream_read, :start | :stop | :exception]`
    * `[:vfs, :write_file, :start | :stop | :exception]`
    * `[:vfs, :append_file, :start | :stop | :exception]`
    * `[:vfs, :rename, :start | :stop | :exception]`
    * `[:vfs, :mkdir, :start | :stop | :exception]`
    * `[:vfs, :rm, :start | :stop | :exception]`
    * `[:vfs, :walk, :start | :stop]`         (terminal — emitted on enumeration end)
    * `[:vfs, :materialize, :start | :stop | :exception]`
    * `[:vfs, :contents, :start | :stop | :exception]`
    * `[:vfs, :diff, :start | :stop | :exception]`
    * `[:vfs, :cache, :hit | :miss]`          (emitted by lazy backends themselves)

  Metadata always includes `%{impl: <impl module>}`. Errors land in the
  `:stop` event metadata as `%{error: %VFS.Error{...}}`.

  `append_file/3` emits its own event only, also when the backend's
  append is the default read-then-write (`VFS.Default.append_file/3`).

  `rename/3` is a composition of protocol ops; it emits its own event
  only, not the events of the read, write and remove it is made of.

  `contents/2` and `diff/3` are compositions of `walk/3` and
  `stream_read/3`, but emit only their own event — one span per call,
  not one per file. `[:vfs, :contents, :stop]` measures
  `%{duration, files, bytes}`; `[:vfs, :diff, :stop]` measures
  `%{duration, added, changed, removed, bytes}`, where `bytes` is the
  bytes read. `diff/3` metadata carries `:impl` (the `later` side) and
  `:before_impl`.
  On error their counts are `0`.
  """

  alias VFS.Error
  alias VFS.Mountable
  alias VFS.Path, as: VPath

  @typedoc "A `{mountpoint, backend}` pair. The backend is any `VFS.Mountable`."
  @type mount :: {VPath.t(), Mountable.t()}

  @type t :: %__MODULE__{mounts: [mount]}

  @typedoc "A limit for `contents/2` and `diff/3`: a count, or `:infinity` for none."
  @type bound :: non_neg_integer() | :infinity

  @typedoc """
  What `diff/3` reports, by absolute path. `:added` and `:changed` carry
  the *new* contents; `:removed` is sorted. Directories never appear.
  """
  @type diff :: %{
          added: %{String.t() => binary},
          changed: %{String.t() => binary},
          removed: [String.t()]
        }

  defstruct mounts: []

  # ── construction ──────────────────────────────────────────────────────────

  @doc """
  Build an empty mount table. Use `mount/3` to attach backends.

  ## Examples

      iex> %VFS{mounts: []} = VFS.new()

      iex> fs = VFS.new() |> VFS.mount("/", VFS.Memory.new(%{"/foo" => "bar"}))
      iex> {:ok, "bar", _fs} = VFS.read_file(fs, "/foo")
      iex> :ok
      :ok
  """
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  Mount `backend` at `mountpoint`. If a mount already exists at the same
  point, it is replaced. Mounts are kept sorted by mountpoint length
  (longest first) so longest-prefix routing is a linear scan.

  Raises `ArgumentError` if `backend` is not a filesystem — a struct
  that implements `VFS.Mountable`. A plain map of files is not one;
  build a filesystem from it with `VFS.Memory.new/1` first.

  The message describes the rejected argument's shape. For a plain map
  it prints up to three of the map's own keys (they are the paths of a
  would-be seed; each at most 300 bytes) and nothing else: no values,
  and nothing from inside a key that is itself a map, list or tuple.

  ## Examples

      iex> fs = VFS.new() |> VFS.mount("/repo", VFS.Memory.new(%{"/x" => "1"}))
      iex> {:ok, "1", _fs} = VFS.read_file(fs, "/repo/x")
      iex> :ok
      :ok

      iex> VFS.mount(VFS.new(), "/data", %{"/a.txt" => "x"})
      ** (ArgumentError) VFS.mount/3 expects a filesystem (a struct that implements VFS.Mountable) as its third argument, got: a plain map of size 1 with keys "/a.txt". To mount a map of files, build a filesystem from it with VFS.Memory.new/1.
  """
  @spec mount(t(), String.t(), Mountable.t()) :: t()
  def mount(%__MODULE__{} = vfs, mountpoint, backend) do
    assert_filesystem!(backend)

    mp = VPath.normalize(mountpoint)
    others = Enum.reject(vfs.mounts, fn {p, _} -> p == mp end)
    # BYTE length, not String.length/1: __synthetic_dir__/2's early exit depends on it.
    sorted = [{mp, backend} | others] |> Enum.sort_by(fn {p, _} -> -byte_size(p) end)
    %{vfs | mounts: sorted}
  end

  defp assert_filesystem!(backend) when is_struct(backend), do: assert_implemented!(backend)

  # A map of files is the natural thing to try, so it gets its own hint.
  defp assert_filesystem!(backend) when is_map(backend) do
    raise ArgumentError,
          "VFS.mount/3 expects a filesystem (a struct that implements VFS.Mountable) " <>
            "as its third argument, got: #{__describe__(backend, :argument)}. " <>
            "To mount a map of files, build a filesystem from it with VFS.Memory.new/1."
  end

  defp assert_filesystem!(backend) do
    raise ArgumentError,
          "VFS.mount/3 expects a filesystem (a struct that implements VFS.Mountable, " <>
            "such as VFS.Memory.new/1 returns) as its third argument, " <>
            "got: #{__describe__(backend, :argument)}"
  end

  @doc """
  Remove the mount at `mountpoint`. No-op if no such mount.

  ## Examples

      iex> fs = VFS.new() |> VFS.mount("/", VFS.Memory.new(%{"/a" => "b"})) |> VFS.umount("/")
      iex> %VFS{mounts: []} = fs
  """
  @spec umount(t(), String.t()) :: t()
  def umount(%__MODULE__{} = vfs, mountpoint) do
    mp = VPath.normalize(mountpoint)
    %{vfs | mounts: Enum.reject(vfs.mounts, fn {p, _} -> p == mp end)}
  end

  @doc """
  Return the list of `{mountpoint, backend}` pairs in longest-first order.

  ## Examples

      iex> fs = VFS.new() |> VFS.mount("/repo", VFS.Memory.new()) |> VFS.mount("/", VFS.Memory.new())
      iex> fs |> VFS.mounts() |> Enum.map(&elem(&1, 0))
      ["/repo", "/"]
  """
  @spec mounts(t()) :: [mount]
  def mounts(%__MODULE__{mounts: ms}), do: ms

  # ── public API helpers (telemetry-wrapped) ────────────────────────────────

  @doc """
  Read the entire content of `path`.

  Derived from `stream_read/3` — runs the chunk stream into a binary. Use
  `stream_read/3` directly when you need `:chunk_size`, `:byte_range`, or
  `:line_range` options.

  A directory is `:eisdir`. In a mount table that includes any path
  with a mount below it (a synthetic directory — see the moduledoc),
  even where the backend above holds a file at that path.

  ## Examples

      iex> mem = VFS.Memory.new(%{"/hello.txt" => "hello"})
      iex> {:ok, "hello", _mem} = VFS.read_file(mem, "/hello.txt")
      iex> :ok
      :ok
  """
  @spec read_file(Mountable.t(), String.t()) ::
          {:ok, binary, Mountable.t()} | {:error, Error.t()}
  def read_file(impl, path) do
    span(:read_file, %{path: path, impl: impl_module(impl)}, fn ->
      case Mountable.stream_read(impl, path, []) do
        {:ok, stream, impl2} ->
          bin = stream |> Enum.to_list() |> IO.iodata_to_binary()
          {{:ok, bin, impl2}, %{bytes: byte_size(bin)}, %{}}

        {:error, %Error{} = err} ->
          {{:error, err}, %{bytes: 0}, %{error: err}}
      end
    end)
  end

  @doc """
  Open `path` for streaming read. See `VFS.Mountable.stream_read/3`.

  A directory is `:eisdir` — in a mount table, including a synthetic
  directory (a path with a mount below it; see the moduledoc), which
  the table refuses without consulting any backend.

  ## Examples

      iex> mem = VFS.Memory.new(%{"/hello.txt" => "hello\\nworld\\n"})
      iex> {:ok, stream, _mem} = VFS.stream_read(mem, "/hello.txt", line_range: {2, 2})
      iex> Enum.to_list(stream)
      ["world"]
  """
  @spec stream_read(Mountable.t(), String.t(), keyword) ::
          {:ok, Enumerable.t(binary), Mountable.t()} | {:error, Error.t()}
  def stream_read(impl, path, opts \\ []) do
    span(:stream_read, %{path: path, impl: impl_module(impl), opts: opts}, fn ->
      case Mountable.stream_read(impl, path, opts) do
        {:ok, _, _} = ok -> {ok, %{}, %{}}
        {:error, %Error{} = err} -> {{:error, err}, %{}, %{error: err}}
      end
    end)
  end

  @doc """
  Write `content` to `path`.

  Returns the updated filesystem state; thread it into subsequent calls.

  Writing onto a directory is `:eisdir`. In a mount table, a path with
  a mount below it is a directory too (see "Synthetic directories" in
  the moduledoc), whatever the backend above holds there.

  A `content` that is not a binary raises `ArgumentError`; iodata and
  charlists are not accepted, so convert them first
  (`IO.iodata_to_binary/1`). The message describes the rejected value's
  shape, not its data: `["h", "i"]` is reported as "a list of length 2".
  Three kinds of value do appear in it: `nil`, `true` and `false` are
  shown as they are, and a struct is shown by its module name (none of
  its fields). Nothing is written and no telemetry event is emitted.

  ## Examples

      iex> mem = VFS.Memory.new()
      iex> {:ok, mem} = VFS.write_file(mem, "/note.txt", "hi")
      iex> {:ok, "hi", _mem} = VFS.read_file(mem, "/note.txt")
      iex> :ok
      :ok
  """
  @spec write_file(Mountable.t(), String.t(), binary, keyword) ::
          {:ok, Mountable.t()} | {:error, Error.t()}
  def write_file(impl, path, content, opts \\ []) do
    # Checked before the span: its metadata carries the content's size.
    # Not a guard: a FunctionClauseError's stack trace holds the call's
    # arguments, the content among them. The message gives the shape only.
    if not is_binary(content) do
      raise ArgumentError,
            "VFS.write_file/4 expects a binary as its third argument (the content to write), " <>
              "got: #{__describe__(content, :contents)}"
    end

    span(
      :write_file,
      %{path: path, impl: impl_module(impl), bytes: byte_size(content)},
      fn ->
        case Mountable.write_file(impl, path, content, opts) do
          {:ok, _} = ok -> {ok, %{}, %{}}
          {:error, %Error{} = err} -> {{:error, err}, %{}, %{error: err}}
        end
      end
    )
  end

  @doc """
  Add `content` to the end of the file at `path`, creating the file if it
  is missing.

  Everything but the content is as `write_file/4` at the same path: the
  same handling of missing parent directories and the same errors.
  Appending onto a directory is `:eisdir` (in a mount table that includes
  a path with a mount below it, see "Synthetic directories" in the
  moduledoc), a path beneath a file is `:enotdir`, a read-only mount is
  `:erofs`, a path no mount owns is `:enoent`. On an error nothing is
  written. Appending an empty binary to a missing file creates it empty.

  One exception to "the same errors": a backend that takes the default
  append and has no `:write` in its capabilities is refused with
  `:erofs` without being called, whatever its `write_file/4` would
  answer. See `VFS.Default.append_file/3`.

  A `content` that is not a binary, or a `path` that is not an absolute
  path, raises `ArgumentError`. That covers those two arguments only: a
  first argument that is not a struct raises `FunctionClauseError`, as
  in the other helpers.

  ## Cost

  What an append costs is up to the backend that owns `path`
  (`VFS.Mountable.append_file/3`):

    * `VFS.Memory` appends in place: a run of appends to one file costs
      work in proportion to the bytes appended, not to the size of the
      file. **That holds only while nothing reads the whole file between
      the appends.** Reading the file (`read_file/2`, `contents/2`) makes
      the next append copy all of it once: about 370 µs per append for a
      6 MB file. A loop that appends a line and then reads the log back
      is still quadratic. See "Appending" in `VFS.Memory`.
    * A backend without an append of its own gets the default,
      `VFS.Default.append_file/3`: it reads the whole file and writes it
      back, so every append costs the size of the file, and holds the
      old and the new content at once (about twice the file's size in
      memory at its peak). On a backend
      whose data lives outside its struct that pair is not atomic: a
      change another writer makes between the read and the write is
      lost.

  ## Telemetry

  `[:vfs, :append_file, :start | :stop | :exception]` with
  `%{path, impl, bytes}`, where `bytes` is the size of `content`, not of
  the file. One span per call: the read and write a default append is
  made of emit nothing.

  ## Examples

      iex> mem = VFS.Memory.new(%{"/log" => "one\\n"})
      iex> {:ok, mem} = VFS.append_file(mem, "/log", "two\\n")
      iex> {:ok, mem} = VFS.append_file(mem, "/new/log", "first\\n")
      iex> {:ok, "one\\ntwo\\n", mem} = VFS.read_file(mem, "/log")
      iex> {:ok, "first\\n", _mem} = VFS.read_file(mem, "/new/log")
      iex> :ok
      :ok

      iex> fs = VFS.new() |> VFS.mount("/", VFS.Memory.new(%{"/dir/f" => "x"}))
      iex> {:error, %VFS.Error{kind: :eisdir, path: "/dir"}} = VFS.append_file(fs, "/dir", "x")
      iex> {:error, %VFS.Error{kind: :enotdir}} = VFS.append_file(fs, "/dir/f/below", "x")
      iex> :ok
      :ok
  """
  @spec append_file(Mountable.t(), String.t(), binary) ::
          {:ok, Mountable.t()} | {:error, Error.t()}
  def append_file(impl, path, content) do
    # Checked before the span: its metadata carries the content's size.
    # The message gives the shape only; the content may be a secret.
    if not is_binary(content) do
      raise ArgumentError,
            "VFS.append_file/3 expects a binary as its third argument (the content to append), " <>
              "got: #{__describe__(content, :contents)}"
    end

    span(
      :append_file,
      %{path: path, impl: impl_module(impl), bytes: byte_size(content)},
      fn ->
        # Normalized here, like `rename/3`, so that a malformed path is
        # the same `ArgumentError` whatever the backend does with paths.
        case Mountable.append_file(impl, VPath.normalize(path), content) do
          {:ok, _} = ok -> {ok, %{}, %{}}
          {:error, %Error{} = err} -> {{:error, err}, %{}, %{error: err}}
        end
      end
    )
  end

  @doc """
  Move the regular file at `from` to `to`, replacing a file already there.

    * Both paths must be owned by the same mount. Across mounts the
      result is `{:error, %VFS.Error{kind: :exdev}}` and nothing changes:
      copy and remove yourself if a move that is not atomic is acceptable.
      A target that no mount owns is `:exdev` too. The error's `:mount` is
      the outermost mountpoint that owns `to`, or `nil` when none does.
    * Renaming a file onto itself leaves it in place. "Itself" means
      that `from` and `to` normalize to the same path string; nothing
      else is compared. On a backend that treats two different paths as
      the same file (a case-insensitive store, where `/Log` and `/log`
      are one file), a rename between them writes `to` and then removes
      `from`, which **removes the file**. Compare such paths yourself
      before renaming on such a backend.
    * Directories are not moved: a directory at `from` is `:eisdir`, and
      so is a directory at `to`, with one exception given below (a
      rename within a read-only mount). That includes a mountpoint and, in a mount table, a path
      with a mount below it (see "Synthetic directories" in the
      moduledoc): with a mount at `/x/y`, `/x` is a directory to
      `rename/3` whether or not a root mount exists, and a backend file
      shadowed at `/x` can be renamed only after `umount/2`.
    * `:eisdir` wins over `:exdev`. A rename that is across mounts *and*
      has a directory at either end is `:eisdir`, not `:exdev`.
    * A directory at `to` is not `:eisdir` in every layout. Within one
      mount it is that backend's `write_file/4` that answers, and a
      read-only mount refuses the write before it looks at the target:
      a rename within a read-only mount onto a directory there is
      `:erofs`. From any other mount the same target is `:eisdir`.
    * The source is looked at first: a missing `from` is `:enoent` and a
      directory at `from` is `:eisdir`, whatever `to` is.
    * A *child* of a synthetic directory is an ordinary path, owned by
      whichever mount routes it. With mounts at `/` and `/x/y`,
      `rename(fs, "/a", "/x/new")` is a move within the root mount, and
      from `/x/y/k` it is `:exdev`. With no root mount, no mount owns
      `/x/new`, so it is `:exdev` as a target and `:enoent` as a source.
    * The moved file's `mtime` is the time of the move.

  ## What "the same mount" can see

  The check follows mount tables: a `%VFS{}`, and a `%VFS{}` mounted
  directly inside another. It cannot see inside any other struct. If a
  mount table is held by a wrapper (a read-only or overlay struct of your
  own, say), the wrapper counts as a single mount, and a rename between
  two mounts of the table inside it does not return `:exdev`: it is
  carried out as a write and a remove, like any other rename.

  ## Atomicity

  A rename is a write of `to` followed by a remove of `from`. What an
  error leaves behind depends on where the backend keeps its data:

    * In the value you hold (`VFS.Memory`, a mount table of such
      backends). An error returns no new value, and the value you passed
      in is untouched: it still has the file at `from`, and whatever was
      at `to` before. The move is all or nothing.
    * Outside its struct (a database, a remote store). If the write
      succeeds and the remove then fails, the write is not undone: the
      file is at both `from` and `to`, and a file that was at `to` before
      has already been replaced, its old content gone.

  An error never returns a filesystem value, so after one you hold only
  the value you passed in: the one the write returned is discarded. If
  the backend keeps its data outside its struct and a cache or a listing
  inside it, that value no longer matches the store once the write has
  succeeded and the remove has failed: the file is at `to` in the store,
  and `exists?/2`, `stat/2`, `readdir/2`, `read_file/2` and `walk/3` on
  the value you hold can all say it is not. After a failed rename on such
  a backend, rebuild or refresh the backend value from its store before
  you trust what it lists.

  Telemetry: `[:vfs, :rename, :start | :stop | :exception]` with
  `%{from, to, impl}`.

  ## Examples

      iex> mem = VFS.Memory.new(%{"/draft.txt" => "hi"})
      iex> {:ok, mem} = VFS.rename(mem, "/draft.txt", "/final/note.txt")
      iex> {:ok, "hi", mem} = VFS.read_file(mem, "/final/note.txt")
      iex> {false, _mem} = VFS.exists?(mem, "/draft.txt")
      iex> :ok
      :ok

      iex> fs = VFS.new() |> VFS.mount("/", VFS.Memory.new(%{"/a" => "x"})) |> VFS.mount("/tmp", VFS.Memory.new())
      iex> {:error, %VFS.Error{kind: :exdev}} = VFS.rename(fs, "/a", "/tmp/a")
      iex> {:error, %VFS.Error{kind: :eisdir}} = VFS.rename(fs, "/a", "/tmp")
      iex> :ok
      :ok

      iex> fs = VFS.new() |> VFS.mount("/x/y", VFS.Memory.new(%{"/k" => "K"}))
      iex> {:error, %VFS.Error{kind: :eisdir}} = VFS.rename(fs, "/x/y/k", "/x")
      iex> {:error, %VFS.Error{kind: :eisdir}} = VFS.rename(fs, "/x", "/x/y/k")
      iex> {:error, %VFS.Error{kind: :exdev}} = VFS.rename(fs, "/x/y/k", "/x/new")
      iex> :ok
      :ok
  """
  @spec rename(Mountable.t(), String.t(), String.t()) ::
          {:ok, Mountable.t()} | {:error, Error.t()}
  def rename(impl, from, to) do
    span(:rename, %{from: from, to: to, impl: impl_module(impl)}, fn ->
      case move(impl, VPath.normalize(from), VPath.normalize(to)) do
        {:ok, _} = ok -> {ok, %{}, %{}}
        {:error, %Error{} = err} -> {{:error, err}, %{}, %{error: err}}
      end
    end)
  end

  # The read comes first so a missing or directory source is reported as
  # such, whatever `to` is.
  defp move(impl, from, to) do
    with {:ok, stream, impl} <- Mountable.stream_read(impl, from, []) do
      cond do
        from == to ->
          {:ok, impl}

        mount_chain(impl, from) != mount_chain(impl, to) ->
          {:error, cross_mount_error(impl, to)}

        true ->
          content = stream |> Enum.to_list() |> IO.iodata_to_binary()

          with {:ok, impl} <- Mountable.write_file(impl, to, content, []) do
            Mountable.rm(impl, from, [])
          end
      end
    end
  end

  # A directory at `to` is `:eisdir` whether or not the rename is also
  # across mounts. Within one mount the write reports it; across mounts
  # no write is attempted, so it is asked for here. Without this, a
  # synthetic directory (owned by another mount, or by none) would be
  # `:exdev` from below it and `:eisdir` from beside it.
  defp cross_mount_error(impl, to) do
    kind =
      case Mountable.stat(impl, to) do
        {:ok, %VFS.Stat{type: :directory}, _impl} -> :eisdir
        _not_a_directory -> :exdev
      end

    Error.new(kind, path: to, mount: owning_mount(impl, to))
  end

  # The mountpoints that route `path`, outermost first: one per mount
  # table, for tables nested directly in one another. Equal chains mean
  # the same backend only as far as this can see: it stops at the first
  # struct that is not a `%VFS{}`, so a mount table held inside a wrapper
  # struct counts as one mount (the protocol has no op to ask a wrapper
  # what it holds). `rename/3` documents this limit; a test in
  # contracts_test.exs pins it.
  defp mount_chain(%__MODULE__{} = vfs, path) do
    case __resolve__(vfs, path) do
      {:ok, mp, sub, backend} -> [mp | mount_chain(backend, sub)]
      :no_mount -> [:no_mount]
    end
  end

  defp mount_chain(_backend, _path), do: []

  # The outermost mountpoint that owns `path`, as the mount table attaches
  # to every other error. Only reached with a `%VFS{}`: the chains of a
  # bare backend are both `[]` and never differ.
  defp owning_mount(%__MODULE__{} = vfs, path) do
    case __resolve__(vfs, path) do
      {:ok, mp, _sub, _backend} -> mp
      :no_mount -> nil
    end
  end

  @doc """
  Create directory at `path`.

  Pass `parents: true` for `mkdir -p` behavior.

  An existing directory is `:eexist`, or a success no-op with
  `parents: true`. In a mount table, a path with a mount below it (see
  "Synthetic directories" in the moduledoc) is an existing directory:
  nothing is created in any backend.

  A synthetic directory also counts as an existing parent: when `/x`
  exists only because of a mount at `/x/y`, `mkdir(fs, "/x/new")`
  succeeds without `parents: true` — provided a writable mount covers
  `/x` to hold the new directory. Otherwise it fails as that mount, or
  the lack of one, dictates: `:enoent` when no mount covers `/x`,
  `:erofs` under a read-only one, and `:enotdir` when the covering
  backend holds a *file* at `/x` (shadowed by the mount below it).

  ## Examples

      iex> mem = VFS.Memory.new()
      iex> {:ok, mem} = VFS.mkdir(mem, "/a/b", parents: true)
      iex> {true, _mem} = VFS.exists?(mem, "/a/b")
      iex> :ok
      :ok
  """
  @spec mkdir(Mountable.t(), String.t(), keyword) ::
          {:ok, Mountable.t()} | {:error, Error.t()}
  def mkdir(impl, path, opts \\ []) do
    span(:mkdir, %{path: path, impl: impl_module(impl), opts: opts}, fn ->
      case Mountable.mkdir(impl, path, opts) do
        {:ok, _} = ok -> {ok, %{}, %{}}
        {:error, %Error{} = err} -> {{:error, err}, %{}, %{error: err}}
      end
    end)
  end

  @doc """
  Remove `path`.

  Pass `recursive: true` to remove a directory tree. Without it, a
  directory is `:eisdir`.

  ## Mount tables

  A removal never crosses a mount boundary. When a mount sits below
  `path` (a synthetic directory — see the moduledoc), `recursive: true`
  returns `:exdev` and **removes nothing**: the tree spans several
  backends, the removal cannot be atomic, and the mounts themselves
  cannot be removed by `rm/3` at all — reporting success would claim a
  directory is gone while `stat/2` still finds it. Remove the contents
  of each mount separately (and `umount/2` what should disappear).

  `rm(fs, mountpoint, recursive: true)` on a mountpoint with no mount
  below it is handed to that backend as a removal of its root: the
  backend's contents go, the mountpoint itself remains a directory.

  ## Examples

      iex> mem = VFS.Memory.new(%{"/note.txt" => "hi"})
      iex> {:ok, mem} = VFS.rm(mem, "/note.txt")
      iex> {false, _mem} = VFS.exists?(mem, "/note.txt")
      iex> :ok
      :ok
  """
  @spec rm(Mountable.t(), String.t(), keyword) ::
          {:ok, Mountable.t()} | {:error, Error.t()}
  def rm(impl, path, opts \\ []) do
    span(:rm, %{path: path, impl: impl_module(impl), opts: opts}, fn ->
      case Mountable.rm(impl, path, opts) do
        {:ok, _} = ok -> {ok, %{}, %{}}
        {:error, %Error{} = err} -> {{:error, err}, %{}, %{error: err}}
      end
    end)
  end

  @doc """
  Return whether `path` exists, plus the possibly cache-updated state.

  In a mount table, a path with a mount below it (a synthetic directory
  — see the moduledoc) exists, whether or not any backend has an entry
  there.

  ## Examples

      iex> mem = VFS.Memory.new(%{"/note.txt" => "hi"})
      iex> {true, _mem} = VFS.exists?(mem, "/note.txt")
      iex> :ok
      :ok
  """
  @spec exists?(Mountable.t(), String.t()) :: {boolean, Mountable.t()}
  def exists?(impl, path), do: Mountable.exists?(impl, path)

  @doc """
  Return metadata for `path`.

  ## Mount tables

  A path with a mount below it (a synthetic directory — see the
  moduledoc) is always `{:ok, %VFS.Stat{type: :directory}, fs}`. If the
  backend above also holds a directory there, its stat is returned.
  Anything else the backend says is **replaced** by a synthetic stat
  (`size: 0`, `mode: nil`, `mtime` the Unix epoch): a file there is
  shadowed, and a backend *error* — `:eacces`, `:eio`, not only
  `:enoent` — is not reported, because the directory exists regardless
  of that backend. `readdir/2` does still surface such errors.

  ## Examples

      iex> mem = VFS.Memory.new(%{"/note.txt" => "hi"})
      iex> {:ok, %VFS.Stat{type: :regular, size: 2}, _mem} = VFS.stat(mem, "/note.txt")
      iex> :ok
      :ok
  """
  @spec stat(Mountable.t(), String.t()) ::
          {:ok, VFS.Stat.t(), Mountable.t()} | {:error, Error.t()}
  def stat(impl, path), do: Mountable.stat(impl, path)

  @doc """
  List entries directly under directory `path`.

  Returns an `t:Enumerable.t/0` of names: a list for bounded backends,
  a `Stream` for paginated or unbounded ones. Treat it as an Enumerable
  — `Enum.to_list/1` only when you know the listing is bounded,
  `Stream.take/2` when you don't. See `VFS.Mountable.readdir/2`.

  In a mount table, a path with a mount below it (a synthetic directory
  — see the moduledoc) lists the mount names beneath it, merged with the
  backend's own entries when the backend above holds a directory there.
  A mount name is listed once, also when the backend lists it too. A
  list from the backend comes back as a sorted list; a `Stream` stays a
  lazy `Stream`, with the mount names first (sorted) and then the
  backend's other names in its order.
  A backend that holds nothing there, or a file (`:enoent` / `:enotdir`),
  contributes nothing; any other backend error (`:eacces`, `:eio`) is
  returned, since answering with the mount names alone would silently
  drop real entries.
  """
  @spec readdir(Mountable.t(), String.t()) ::
          {:ok, Enumerable.t(String.t()), Mountable.t()} | {:error, Error.t()}
  def readdir(impl, path), do: Mountable.readdir(impl, path)

  @doc """
  Pre-warm any internal cache. See `VFS.Mountable.materialize/2`.

  Non-lazy backends usually return unchanged state.

  A `%VFS{}` mount table materializes each mount in turn, passing `opts`
  to every one unchanged, and stops at the first that fails. That error
  comes back with `:mount` set. When the backend's `:path` is an
  absolute path, it is rewritten into the caller's view: the backend's
  path, normalized, with the mountpoint joined on, so it is always
  under that mountpoint. It is the path that failed inside that mount;
  when mounts overlap, another mount may be the one that answers a
  lookup of it. Any other `:path` (`nil`, or not an absolute binary)
  comes back as the backend reported it, with `:mount` set.

  ## Examples

      iex> mem = VFS.Memory.new(%{"/note.txt" => "hi"})
      iex> {:ok, ^mem} = VFS.materialize(mem)
      iex> :ok
      :ok
  """
  @spec materialize(Mountable.t(), keyword) ::
          {:ok, Mountable.t()} | {:error, Error.t()}
  def materialize(impl, opts \\ []) do
    span(:materialize, %{impl: impl_module(impl)}, fn ->
      case Mountable.materialize(impl, opts) do
        {:ok, _} = ok -> {ok, %{}, %{}}
        {:error, %Error{} = err} -> {{:error, err}, %{}, %{error: err}}
      end
    end)
  end

  @doc """
  Return the capability set supported by `impl`.

  ## Examples

      iex> caps = VFS.capabilities(VFS.Memory.new())
      iex> MapSet.subset?(MapSet.new([:read, :write, :mkdir]), caps)
      true
  """
  @spec capabilities(Mountable.t()) :: MapSet.t(Mountable.capability())
  def capabilities(impl), do: Mountable.capabilities(impl)

  @doc """
  Return the capability set of the backend that owns `path`.

  For a mount table this is the mount `path` routes to (followed through
  nested mount tables), where `capabilities/1` gives only what every mount
  shares. For any other impl it is `capabilities/1`.

  A path no mount owns is answered by what the mount table itself does
  there:

    * a synthetic directory (an ancestor of a mountpoint, which
      `exists?/2`, `stat/2` and `readdir/2` answer for) has exactly
      `:read`;
    * any other path has no capabilities at all.

  A path that a mount owns is answered by that mount, also when it is an
  ancestor of a deeper mountpoint. Such a path is a directory the mount
  table answers for at any level of nesting, so its answer always
  includes `:read`, even when the owning mount (a nested mount table
  with nothing there) has none; `:write` is never added.

  This is the form for inspecting the whole set. To gate one operation,
  `has_capabilities_at?/3` is the usual call:
  `VFS.has_capabilities_at?(fs, path, :write)`.

  The answer says whether the mount accepts the operation, not that it
  will succeed (the path may be a directory). It holds for the exact
  filesystem value checked, not for one re-mounted afterwards.

  `path` is normalized like in every other helper; one that is not an
  absolute path raises `ArgumentError`, whatever the impl.

  ## Examples

      iex> fs = VFS.new() |> VFS.mount("/data/tmp", VFS.Memory.new())
      iex> :write in VFS.capabilities_at(fs, "/data/tmp/scratch")
      true
      iex> VFS.capabilities_at(fs, "/data")
      MapSet.new([:read])
      iex> VFS.capabilities_at(fs, "/elsewhere")
      MapSet.new([])
      iex> VFS.capabilities_at(VFS.Memory.new(), "/f") == VFS.capabilities(VFS.Memory.new())
      true
  """
  @spec capabilities_at(Mountable.t(), String.t()) :: MapSet.t(Mountable.capability())
  def capabilities_at(impl, path), do: owner_capabilities(impl, VPath.normalize(path))

  defp owner_capabilities(%__MODULE__{} = vfs, path) do
    owned =
      case __resolve__(vfs, path) do
        {:ok, _mp, sub, backend} -> owner_capabilities(backend, sub)
        :no_mount -> MapSet.new()
      end

    # The table itself lists and stats a synthetic directory, whatever
    # the owning mount has there (a nested table may have nothing). It
    # is never written, so only `:read` is added. `Enum.into/2` and not
    # `MapSet.put/2`: Dialyzer reports `MapSet.put(owned, :read)` here
    # as `call_without_opaque`.
    if __synthetic_dir__(vfs, path), do: Enum.into([:read], owned), else: owned
  end

  defp owner_capabilities(impl, _path), do: Mountable.capabilities(impl)

  @doc """
  Return whether the backend that owns `path` has every capability asked
  for: one capability, or a list of them.

  It is `capabilities_at/2` asked a question, so the two never disagree:
  the same routing through mounts and nested mount tables, only `:read`
  for a synthetic directory, nothing for a path no mount owns. An empty
  list is `true`.

  Like `capabilities_at/2`, the answer says the mount accepts the
  operation, not that it will succeed, and it holds for the exact
  filesystem value checked.

  Raises `ArgumentError` if `path` is not an absolute path, or if the
  third argument is not a capability atom or a proper list of them (`nil`
  and booleans are not capabilities), so a malformed gate fails loudly
  where a `false` would read as "not allowed".

  ## Examples

      iex> fs = VFS.new() |> VFS.mount("/data/tmp", VFS.Memory.new())
      iex> VFS.has_capabilities_at?(fs, "/data/tmp/scratch", :write)
      true
      iex> VFS.has_capabilities_at?(fs, "/data/tmp/scratch", [:read, :write, :mkdir])
      true
      iex> VFS.has_capabilities_at?(fs, "/data/tmp/scratch", [:write, :lazy])
      false

  A read-only mount answers `false` for `:write`, as does a synthetic
  directory, which is all the mount table has at `/data` here; a path no
  mount owns has nothing, not even `:read`:

      iex> fs = VFS.new() |> VFS.mount("/data/tmp", VFS.Memory.new())
      iex> VFS.has_capabilities_at?(fs, "/data", :read)
      true
      iex> VFS.has_capabilities_at?(fs, "/data", :write)
      false
      iex> VFS.has_capabilities_at?(fs, "/elsewhere", :read)
      false
      iex> VFS.has_capabilities_at?(fs, "/elsewhere", [])
      true

      iex> VFS.has_capabilities_at?(VFS.Memory.new(), "/f", "write")
      ** (ArgumentError) expected a capability atom or a list of capability atoms, got: "write"
  """
  @spec has_capabilities_at?(
          Mountable.t(),
          String.t(),
          Mountable.capability() | [Mountable.capability()]
        ) :: boolean
  def has_capabilities_at?(impl, path, capabilities) do
    wanted = capability_list!(capabilities)
    owned = capabilities_at(impl, path)
    Enum.all?(wanted, &(&1 in owned))
  end

  defp capability_list!(capabilities) when is_list(capabilities) do
    if List.improper?(capabilities) or not Enum.all?(capabilities, &capability_atom?/1) do
      raise_bad_capabilities!(capabilities)
    end

    capabilities
  end

  defp capability_list!(capability) do
    if capability_atom?(capability), do: [capability], else: raise_bad_capabilities!(capability)
  end

  defp capability_atom?(term), do: is_atom(term) and term not in [nil, true, false]

  @spec raise_bad_capabilities!(term) :: no_return
  defp raise_bad_capabilities!(got) do
    raise ArgumentError,
          "expected a capability atom or a list of capability atoms, got: #{inspect(got)}"
  end

  @doc """
  Lazily walk the tree under `root`. Emits `{path, %VFS.Stat{}}` tuples.
  Telemetry: `[:vfs, :walk, :start | :stop]` (terminal — emitted on
  enumeration completion).

  A mount table walks every mount at or below `root` and emits exactly
  the paths `read_file/2` can reach: an entry another mount covers is
  dropped, and so is a backend file at a path with a mount below it (a
  synthetic directory — see the moduledoc), which `stat/2` calls a
  directory. Synthetic directories themselves are not emitted, even
  with `include_dirs: true`.

  ## Options

    * `:max_depth` — `:infinity` (default) or a non-negative integer.
    * `:include_dirs` — also emit directories (default `false`). A
      boolean.
    * `:strict` — report what cannot be listed (default `false`). A
      boolean.

  The options are checked when `walk/3` is called, before anything is
  walked. It raises `ArgumentError` if they are not a keyword list, if
  a key is not one of the three above (a misspelled `:strict` would
  otherwise be a lenient walk), or if a value is not what its option
  takes (`strict: nil`, `strict: 1`, `max_depth: 1.0`). The message
  names `VFS.walk/3` and the option, and gives the shape of a bad value,
  not the value. A walk has no error tuple to return, which is why this
  raises where `contents/2` and `diff/3` answer `:einval`.

  If a key is given twice, every pair is checked and the first one
  counts, as for any keyword option (`contents/2` and `diff/3` reject a
  repeated key).

  This is the check of the `VFS.walk/3` helper. A direct call to
  `VFS.Mountable.walk/3` or `VFS.Default.walk/3` does not check: there
  an unknown key is ignored, `:strict` is read by truthiness, and a bad
  `:max_depth` raises `FunctionClauseError` if the walk gets as far as
  reading it (not when the root is a file or does not exist).

  ## What cannot be listed

  By default the walk is lenient: a directory whose `readdir/2` fails,
  and an entry whose `stat/2` fails (the root included), is skipped
  without a word. The walk yields what could be listed, which is not
  always what is there.

  With `strict: true` the walk yields `{:error, %VFS.Error{}}` for each
  of those, where the skipped entries would have been, and carries on.
  Nothing is raised, so a consumer that wants all or nothing stops at
  the first error, and one that wants a best-effort listing plus the
  list of holes collects them.

  The error is the one the backend's `stat/2` or `readdir/2` returned
  for that path: same `:kind`, `:path` in the caller's view (the path
  walked, whatever path the backend put in the error), `:mount` set by
  a mount table. A backend that returns `{:error, reason}` with a
  reason that is not a `%VFS.Error{}` breaks the protocol; the walk
  reports `:eio` at that path and does not print the reason.

  When several things cannot be listed, their errors come in walk
  order: a mount table walks its mounts longest mountpoint first, and
  each backend goes depth-first in `readdir/2` order. Rely on the set,
  not the order.

  ### Matching a strict walk

  The elements are of two shapes. Every element that is not an error is
  exactly what the lenient walk yields, in the same order. Put the
  error clause first:

      Enum.reduce_while(VFS.walk(fs, "/", strict: true), {:ok, []}, fn
        {:error, %VFS.Error{} = err}, _acc -> {:halt, {:error, err}}
        {path, %VFS.Stat{}}, {:ok, paths} -> {:cont, {:ok, [path | paths]}}
      end)

  > #### A loose pattern does not fail on an error element {: .warning}
  >
  > `{:error, %VFS.Error{}}` is a two-element tuple like `{path, stat}`.
  > `fn {path, _} -> path end` and `elem(entry, 0)` return the atom
  > `:error` as if it were a path, `Map.new/1` gains an `:error` key,
  > and a comprehension filters instead of failing:
  > `for {path, %VFS.Stat{}} <- walk` **silently drops every error**,
  > which is the lenient walk again. Match the error explicitly.

  ### Mount tables

  A mount table passes the option to the walk of every mount, nested
  tables included, puts each error's `:path` in the caller's view and
  sets its `:mount`. An error element whose path is not an absolute
  binary is yielded as reported, with only `:mount` set. An error at a
  path another mount covers is dropped
  along with the entries that mount hides. Without the option the walk
  through a table is what it was: same elements, same order, same calls
  to the backends.

  A table with no mounts is an empty walk from its root, strict or not,
  wherever it is itself mounted: `stat/2` says that root does not
  exist, and it is the one root a strict walk does not report, because
  nothing under it went unlisted. Any other root that no mount is at,
  above or below is reported as `:enoent`.

  > #### Under a directory with a mount below it, strict is not complete {: .warning}
  >
  > A table walks each mount with that backend's own walk. At a path
  > with a mount below it (`/x`, with a mount at `/x/y`), `stat/2` and
  > `readdir/2` through the table answer for the table: `/x` is a
  > directory, and its listing is the backend's names plus `y`. The
  > backend's walk goes by the backend's own `stat/2`, so files that
  > `readdir/2` lists and `read_file/2` reads can be **missing from a
  > strict walk with no error**:
  >
  >   * the backend's `stat/2` of `/x` is `:enoent` or `:enotdir` (an
  >     object store with keys under `x/` and no entry for `x`): the
  >     walk root is dropped as "nothing there" and `/x/f` is not walked;
  >   * the backend's `stat/2` of `/x` says it is not a directory (a
  >     regular file, a symlink, anything else): that entry is hidden by
  >     the mount below, and nothing under it is walked;
  >   * the listing of the directory above leaves `x` out.
  >
  > If the backend's `stat/2` of `/x` fails with any other kind
  > (`:eacces`, `:eio`), the strict walk reports that error, although
  > `stat/2` through the table calls `/x` a directory.

  ### A backend with its own `walk/3`

  It has to honour `:strict` itself. One that ignores it stays lenient,
  and nothing at run time says so. The conformance suite in this
  repository's tests fails such a backend.

  ## Telemetry

  `[:vfs, :walk, :start | :stop]`. `:stop` is emitted when enumeration
  ends and measures `%{duration, entries}`; `entries` counts the
  `{path, stat}` elements, not the errors of a strict walk. A call that
  raises for its options emits nothing, like `append_file/3` for
  content that is not a binary: the check comes before the span.

  ## Examples

      iex> fs = VFS.new() |> VFS.mount("/", VFS.Memory.new(%{"/a" => "1", "/b/c" => "2"}))
      iex> fs |> VFS.walk("/", []) |> Enum.map(&elem(&1, 0)) |> Enum.sort()
      ["/a", "/b/c"]

  A strict walk of a path that is not there:

      iex> fs = VFS.new() |> VFS.mount("/", VFS.Memory.new(%{"/a" => "1"}))
      iex> [{:error, err}] = fs |> VFS.walk("/nope", strict: true) |> Enum.to_list()
      iex> {err.kind, err.path, err.mount}
      {:enoent, "/nope", "/"}
      iex> fs |> VFS.walk("/nope") |> Enum.to_list()
      []

  A misspelled option is an error, not a lenient walk:

      iex> VFS.walk(VFS.Memory.new(), "/", stric: true)
      ** (ArgumentError) VFS.walk/3 does not take the option :stric; its options are :max_depth, :include_dirs and :strict
  """
  @spec walk(Mountable.t(), String.t(), keyword) ::
          Enumerable.t({String.t(), VFS.Stat.t()} | {:error, Error.t()})
  def walk(impl, root, opts \\ []) do
    # Checked here, before the span and before any backend is called: an
    # option nobody reads is a walk the caller did not ask for (a
    # misspelled `:strict` is a lenient walk), and a bad `:max_depth`
    # is otherwise a `FunctionClauseError` from `VFS.Default`, or goes
    # unnoticed when the root is not a directory.
    :ok = check_walk_opts!(opts)
    meta = %{root: root, impl: impl_module(impl), opts: opts}
    inner = Mountable.walk(impl, root, opts)
    instrument_terminal(inner, [:vfs, :walk], meta, :entries)
  end

  @walk_flags [:include_dirs, :strict]

  # The messages give the shape of a bad value and never the value:
  # options come from tool calls and config, and may hold anything.
  defp check_walk_opts!(opts) do
    if Keyword.keyword?(opts) do
      Enum.each(opts, &check_walk_opt!/1)
    else
      raise ArgumentError,
            "VFS.walk/3 expects a keyword list of options as its third argument, " <>
              "got: #{describe_walk_opts(opts)}"
    end
  end

  defp check_walk_opt!({:max_depth, :infinity}), do: :ok
  defp check_walk_opt!({:max_depth, depth}) when is_integer(depth) and depth >= 0, do: :ok
  defp check_walk_opt!({flag, value}) when flag in @walk_flags and is_boolean(value), do: :ok

  defp check_walk_opt!({:max_depth, value}) do
    raise ArgumentError,
          "VFS.walk/3 option :max_depth expects :infinity or a non-negative integer, " <>
            "got: #{__describe__(value, :contents)}"
  end

  defp check_walk_opt!({flag, value}) when flag in @walk_flags do
    raise ArgumentError,
          "VFS.walk/3 option #{inspect(flag)} expects a boolean, " <>
            "got: #{__describe__(value, :contents)}"
  end

  defp check_walk_opt!({key, _value}) do
    raise ArgumentError,
          "VFS.walk/3 does not take the option #{__show__(key)}; " <>
            "its options are :max_depth, :include_dirs and :strict"
  end

  # `__describe__/2` reads a list as a seed of `{path, contents}` pairs.
  defp describe_walk_opts(opts) when is_list(opts), do: "a list that is not a keyword list"
  defp describe_walk_opts(opts), do: __describe__(opts, :contents)

  @doc """
  Read the regular files a walk yields into a map of absolute path to
  contents.

  The namespace is the one `walk/3` yields from `/`: across mounts, with
  a path shadowed by a longer mount left out. Every path in the map is
  one `read_file/2` reads; see "Complete, or an error" for the files
  `read_file/2` reads that a walk does not yield.
  Directories are not listed, so an empty directory does not appear, and
  neither do symlinks or other non-regular entries.

  The state is threaded back like every other read: the returned impl
  carries whatever caches the reads filled.

  ## Complete, or an error

  The tree is walked with `walk/3`'s `strict: true`. A directory whose
  `readdir/2` fails, or an entry whose `stat/2` fails, fails the call
  with that error, `:path` naming the directory or entry. When several
  fail, the error is the first the walk meets; which one that is
  follows walk order and is not specified.

  A map that comes back is complete with respect to what each
  backend's own walk reports: it holds the regular files that the
  backend's `stat/2` and `readdir/2` lead to from the root of its
  mount, each directory being named by the listing of the one above it.
  It can lack a file that `read_file/2` reads by name:

    * a file the backend's listings never lead to (a `readdir/2` that
      says `:enoent` or leaves a name out while reads under it work);
    * in a mount table, files of a backend under a directory with a
      mount below it, when that backend's `stat/2` of the directory is
      `:enoent` or `:enotdir`, or says it is not a directory, or the listing
      above leaves the directory out, **even though `readdir/2` through
      the table lists them**. See "Mount tables" in `walk/3`.

  > #### `strict: false` {: .warning}
  >
  > With `strict: false` the walk is lenient: what cannot be listed is
  > skipped, the files under it are **absent from the result, and the
  > call still succeeds**. A complete-looking map is then not proof that
  > every directory was listable.

  > #### A backend with its own `walk/3` {: .info}
  >
  > Strictness is the walk's. A backend that implements `walk/3` itself
  > and ignores `:strict` is lenient whatever is asked here, and the
  > call cannot tell. `VFS.Skeleton`'s default walk, `VFS.Memory` and
  > mount tables of them are strict.

  ## Options

  It reads everything into memory, so bound it when the backend may be
  large (a database, an object store) or unbounded. `:strict` is a
  boolean (default `true`, see above). Each bound is a non-negative
  integer or `:infinity` (the default):

    * `:max_entries` — the most entries `walk/3` may yield, files and
      directories alike. It counts what the walk yields: a backend with
      its own `walk/3` that does not honour `include_dirs: true` has
      only its files counted, and a mount table whose root is not itself
      mounted does not yield the synthetic directories above its mounts
      (`/` included).
    * `:max_files` — the most regular files in the result.
    * `:max_bytes` — the most bytes to read in total.

  A name that `readdir/2` repeats counts once against `:max_files` and
  `:max_bytes` but every time against `:max_entries`, so a listing that
  repeats one name forever is stopped only by `:max_entries`.

  Anything else — a negative or non-integer bound, a `:strict` that is
  not a boolean, an unknown key, a key given twice, options that are not
  a keyword list — is `{:error, %VFS.Error{kind: :einval, path: nil}}`.

  ### Which bound guarantees termination

  Against a backend you do not control, set `:max_entries` **and**
  `:max_bytes` together. Neither is enough alone:

    * `:max_entries` stops any walk that keeps yielding entries. It does
      not stop a single file whose stream never ends.
    * `:max_files` stops the call only if regular files keep appearing.
      An endless tree of directories never reaches it.
    * `:max_bytes` bounds the bytes read, so it stops a file whose
      stream keeps producing bytes. By itself it does not bound the
      traversal: directories and zero-byte files never add to it.

  No bound can stop a backend that never produces anything to count.
  The known causes are an unbounded listing whose entries are all
  dropped before they are yielded (shadowed by another mount, or, with
  `strict: false`, with a `stat/2` that fails), and a file stream that
  yields empty chunks forever. `walk/3 |> Enum.take/2` hangs on the
  first of these too.

  ## Errors

  All or nothing: there are no partial results.

    * A directory that cannot be listed, or an entry whose `stat/2`
      fails, fails the call with that error (unless `strict: false`).
    * A bound that is passed fails the call with
      `%VFS.Error{kind: :einval}` whose `:path` is the entry that crossed
      it and whose message names the option. A malformed option is also
      `:einval`; the two are told apart by `:path`, which is `nil` for a
      malformed option and set for a bound.
    * An error reading any one file fails the call with that error.

  How `:max_bytes` is enforced: a file whose `stat` size already passes
  the budget is refused before any of it is read. Otherwise it is read
  with a `:byte_range` of the remaining budget plus one byte, so a
  backend that honours `:byte_range` never produces more than one byte
  over, even when its `stat` under-reports or cannot report a size. The
  bytes that arrive are counted as well, for a backend that ignores the
  range — that one can still materialize an oversized chunk before the
  error.

  ## Telemetry

  `[:vfs, :contents, :start | :stop | :exception]`. `:stop` measures
  `%{duration, files, bytes}`; on error both counts are `0`, whatever
  was read before the failure, and the metadata carries `:error`.

  ## Examples

      iex> fs = VFS.new() |> VFS.mount("/", VFS.Memory.new(%{"/a.txt" => "1", "/dir/b.txt" => "2"}))
      iex> {:ok, contents, _fs} = VFS.contents(fs)
      iex> contents
      %{"/a.txt" => "1", "/dir/b.txt" => "2"}

      iex> mem = VFS.Memory.new(%{"/a.txt" => "12345"})
      iex> {:error, err} = VFS.contents(mem, max_bytes: 4)
      iex> {err.kind, err.path}
      {:einval, "/a.txt"}

  The root, `/dir` and the two files are four entries:

      iex> mem = VFS.Memory.new(%{"/a.txt" => "1", "/dir/b.txt" => "2"})
      iex> {:ok, _contents, _mem} = VFS.contents(mem, max_entries: 4)
      iex> {:error, err} = VFS.contents(mem, max_entries: 3)
      iex> err.kind
      :einval
  """
  @spec contents(Mountable.t(), keyword) ::
          {:ok, %{String.t() => binary}, Mountable.t()} | {:error, Error.t()}
  def contents(impl, opts \\ []) do
    span(:contents, %{impl: impl_module(impl), opts: opts}, fn ->
      with {:ok, bounds} <- bounds(opts),
           {:ok, files, bytes, _entries, impl2} <- read_all(impl, bounds) do
        {{:ok, files, impl2}, %{files: map_size(files), bytes: bytes}, %{}}
      else
        {:error, %Error{} = err} -> {{:error, err}, %{files: 0, bytes: 0}, %{error: err}}
      end
    end)
  end

  @doc """
  Say what changed from filesystem `before` to filesystem `later`, by path.

  Returns `{:ok, diff, {before, later}}`. `diff.added` and `diff.changed`
  map each path to its contents in `later` (the old contents are not
  carried); `diff.removed` is a sorted list of paths. Applying it to
  `contents(before)` — drop `removed`, merge `added` and `changed` —
  gives `contents(later)`. Only regular files are compared, over the
  same namespace as `contents/2`: a new or removed empty directory is
  not reported.

  Both impls are threaded back, as a pair in the usual last position,
  carrying whatever caches the reads filled.

  ## Complete, or an error

  Both sides are walked with `walk/3`'s `strict: true`, as in
  `contents/2`. A directory whose `readdir/2` fails, or an entry whose
  `stat/2` fails, on either side, fails the call with that error,
  `:path` naming the directory or entry. `before` is listed first, so
  its error wins over one in `later`; within a side it is the first the
  walk meets, which is not specified. The error does not say which side
  it came from.

  A diff that comes back compares the regular files of both sides that
  each backend's own walk reports, and an empty one means none of those
  changed. See `contents/2` for the files that can be left out with no
  error, in particular under a directory with a mount below it.

  > #### `strict: false` {: .warning}
  >
  > With `strict: false` both walks are lenient, and a directory that
  > cannot be listed is **absent from that side**: if it is unlistable
  > only in `later`, its files are reported as `removed`; only in
  > `before`, as `added`; in both, changes under it are **not reported
  > at all**. A file whose `stat/2` fails in `later` is reported as
  > `removed`. An empty diff is then not proof that nothing changed
  > under a directory you cannot list.

  As in `contents/2`, a backend with its own `walk/3` that ignores
  `:strict` is lenient whatever is asked here.

  ## Bounds

  `diff/3` lists both sides completely before it reads a byte. Against
  a backend you do not control, set `:max_entries` **and** `:max_bytes`
  together. `:max_entries` stops a listing that keeps yielding entries;
  `:max_bytes` alone never does, because no bytes are read until both
  listings end, and `:max_files` does only if regular files keep
  appearing. `:max_entries` alone does not stop a single file whose
  stream never ends; `:max_bytes` does, once the file produces bytes.

  As in `contents/2`, no bound can stop a backend that never produces
  anything to count: an unbounded listing whose entries are all dropped
  before they are yielded (shadowed by another mount, or, with
  `strict: false`, with a `stat/2` that fails), or a file stream that
  yields empty chunks forever.

  The options are those of `contents/2`, validated the same way:
  `:strict`, a boolean (default `true`), and the bounds, each a
  non-negative integer or `:infinity` (the default):

    * `:max_entries` — the most entries `walk/3` may yield on *either*
      side, files and directories alike. It counts what the walk yields:
      a backend with its own `walk/3` that does not honour
      `include_dirs: true` has only its files counted, and a mount table
      whose root is not itself mounted does not yield the synthetic
      directories above its mounts (`/` included).
    * `:max_files` — the most regular files on *either* side.
    * `:max_bytes` — the most bytes to read in total, both sides
      together.

  A name that `readdir/2` repeats counts once against `:max_files` and
  `:max_bytes` but every time against `:max_entries`, so a listing that
  repeats one name forever is stopped only by `:max_entries`.

  ## What is read

  Sizes are compared before contents. A path in both whose two `stat`
  sizes differ is `changed` without reading `before`; equal sizes need
  both files read. Every file of `later` is read, since its contents are
  either reported or compared. A removed file is never read. So
  `diff(fs, fs)` reads every file twice, and both reads count against
  `:max_bytes`.

  The size shortcut never misses a change. It can over-report: when the
  two sides give different `stat` sizes for the same contents (a backend
  whose `stat` cannot report a size, next to one that can), the
  unchanged file is reported as `changed`. Applying the diff is still
  correct.

  ## Errors

  As `contents/2`: a directory that cannot be listed or an entry whose
  `stat/2` fails, on either side, fails the call with that error (unless
  `strict: false`); a bound that is passed is `:einval` with the `:path`
  that crossed it (a malformed option is `:einval` with `path: nil`); an
  error reading any file on either side fails the call; and there are no
  partial results.

  ## Telemetry

  `[:vfs, :diff, :start | :stop | :exception]`, with `:impl` (the
  `later` side) and `:before_impl` in the metadata. `:stop` measures
  `%{duration, added, changed, removed, bytes}`, `bytes` being the bytes
  read; on error every count is `0`, whatever was read before the
  failure, and the metadata carries `:error`.

  ## Examples

      iex> before = VFS.Memory.new(%{"/a.txt" => "1", "/old.txt" => "x"})
      iex> later = VFS.Memory.new(%{"/a.txt" => "2", "/report.txt" => "ok"})
      iex> {:ok, diff, {_before, _later}} = VFS.diff(before, later)
      iex> diff
      %{added: %{"/report.txt" => "ok"}, changed: %{"/a.txt" => "2"}, removed: ["/old.txt"]}

      iex> fs = VFS.Memory.new(%{"/a.txt" => "1"})
      iex> {:ok, diff, _} = VFS.diff(fs, fs, max_entries: 2, max_bytes: 2)
      iex> diff
      %{added: %{}, changed: %{}, removed: []}
  """
  @spec diff(Mountable.t(), Mountable.t(), keyword) ::
          {:ok, diff(), {Mountable.t(), Mountable.t()}} | {:error, Error.t()}
  def diff(before, later, opts \\ []) do
    meta = %{impl: impl_module(later), before_impl: impl_module(before), opts: opts}

    span(:diff, meta, fn ->
      with {:ok, bounds} <- bounds(opts),
           {:ok, old, _entries} <- list_files(before, bounds),
           {:ok, new, _entries} <- list_files(later, bounds),
           {:ok, diff, bytes, impls} <- compare(old, new, {before, later}, bounds.max_bytes) do
        counts = %{
          added: map_size(diff.added),
          changed: map_size(diff.changed),
          removed: length(diff.removed),
          bytes: bytes
        }

        {{:ok, diff, impls}, counts, %{}}
      else
        {:error, %Error{} = err} ->
          {{:error, err}, %{added: 0, changed: 0, removed: 0, bytes: 0}, %{error: err}}
      end
    end)
  end

  @doc """
  Raise a helpful error if `value` does not implement `VFS.Mountable`.

  Useful at trust boundaries (constructor arguments, public API entry
  points) where catching a missing `defimpl` early beats a
  `Protocol.UndefinedError` deep in a downstream call.

  ## Examples

      iex> VFS.assert_implemented!(VFS.Memory.new())
      :ok

      iex> VFS.assert_implemented!(%URI{})
      ** (ArgumentError) %URI{} does not implement the VFS.Mountable protocol. Add `defimpl VFS.Mountable, for: URI do ... end` or pass a struct that has one.
  """
  @spec assert_implemented!(term) :: :ok
  def assert_implemented!(value) do
    if Mountable.impl_for(value) == nil do
      raise ArgumentError,
            "#{inspect_struct(value)} does not implement the VFS.Mountable protocol. " <>
              "Add `defimpl VFS.Mountable, for: #{module_name(value)} do ... end` " <>
              "or pass a struct that has one."
    end

    :ok
  end

  defp inspect_struct(%mod{}), do: "%#{inspect(mod)}{}"
  defp inspect_struct(other), do: inspect(other)

  defp module_name(%mod{}), do: inspect(mod)
  defp module_name(_), do: "<term>"

  # ── internal: mount routing ───────────────────────────────────────────────

  @doc false
  @spec __resolve__(t(), VPath.t()) ::
          {:ok, VPath.t(), VPath.t(), Mountable.t()} | :no_mount
  def __resolve__(%__MODULE__{mounts: mounts}, path) do
    Enum.find_value(mounts, :no_mount, fn {mp, backend} ->
      case VPath.relative_to(path, mp) do
        {:ok, sub} -> {:ok, mp, sub, backend}
        :error -> nil
      end
    end)
  end

  @doc false
  @spec __put_mount__(t(), VPath.t(), Mountable.t()) :: t()
  def __put_mount__(%__MODULE__{mounts: mounts} = vfs, mp, new_backend) do
    %{vfs | mounts: Enum.map(mounts, &if(elem(&1, 0) == mp, do: {mp, new_backend}, else: &1))}
  end

  # A path is a synthetic directory when a mount sits strictly below it.
  #
  # This runs on every dispatched read and mutation, so it leans on the
  # `mount/3` invariant that mounts are sorted longest-first: a mount
  # below `path` is strictly longer than `path`, so the scan stops at
  # the first mount that is not. For the common case — a path at least
  # as long as every mountpoint — that is one `byte_size/1` comparison
  # and no allocation.
  @doc false
  @spec __synthetic_dir__(t(), VPath.t()) :: boolean
  def __synthetic_dir__(%__MODULE__{mounts: mounts}, path) do
    mount_below?(mounts, path, byte_size(path))
  end

  defp mount_below?([{mp, _} | rest], path, size) when byte_size(mp) > size do
    below?(mp, path, size) or mount_below?(rest, path, size)
  end

  defp mount_below?(_mounts, _path, _size), do: false

  # Every other mountpoint is below the root.
  defp below?(_mp, "/", _size), do: true

  # The byte after the shared prefix must be a separator: `/xy/z` is
  # not below `/x`.
  defp below?(mp, path, size) do
    :binary.at(mp, size) == ?/ and String.starts_with?(mp, path)
  end

  @doc false
  @spec __synthetic_children__(t(), VPath.t()) :: [String.t()]
  def __synthetic_children__(%__MODULE__{mounts: mounts}, path) do
    prefix = if path == "/", do: "/", else: path <> "/"

    mounts
    |> Enum.flat_map(fn {mp, _} ->
      if mp != path and String.starts_with?(mp, prefix) do
        rest = String.replace_prefix(mp, prefix, "")
        [rest |> String.split("/", parts: 2) |> hd()]
      else
        []
      end
    end)
    # Sibling mounts under a shared parent (/a/b and /a/c) each
    # contribute "a" — emit it once or readdir lists duplicates.
    |> Enum.uniq()
  end

  # ── contents / diff ───────────────────────────────────────────────────────

  @bound_keys [:max_entries, :max_files, :max_bytes]

  @spec bounds(term) ::
          {:ok, %{max_entries: bound(), max_files: bound(), max_bytes: bound(), strict: boolean}}
          | {:error, Error.t()}
  defp bounds(opts) do
    # Every pair is checked and no key may repeat: an unknown key is most
    # likely a typo'd bound, and a repeated one has two answers. Reading
    # either as "the caller meant unbounded" is the silent wrong answer.
    # `:strict` is a boolean and nothing else for the same reason:
    # `strict: nil` read as "lenient" turns the errors off unasked.
    if Keyword.keyword?(opts) and Enum.all?(opts, &bound?/1) and unique_keys?(opts) do
      bounds = Map.new(@bound_keys, &{&1, Keyword.get(opts, &1, :infinity)})
      {:ok, Map.put(bounds, :strict, Keyword.get(opts, :strict, true))}
    else
      message =
        "options must be a keyword list of :max_entries, :max_files, :max_bytes (each a " <>
          "non-negative integer, or :infinity for no limit) and :strict (a boolean), each " <>
          "given once; got: #{inspect(opts)}"

      {:error, Error.new(:einval, message: message)}
    end
  end

  defp bound?({key, :infinity}) when key in @bound_keys, do: true
  defp bound?({key, n}) when key in @bound_keys, do: is_integer(n) and n >= 0
  defp bound?({:strict, strict?}), do: is_boolean(strict?)
  defp bound?(_), do: false

  defp unique_keys?(opts) do
    keys = Keyword.keys(opts)
    keys == Enum.uniq(keys)
  end

  defp within(_count, :infinity, _option, _path), do: :ok
  defp within(count, max, _option, _path) when count <= max, do: :ok

  defp within(_count, max, option, path) do
    {:error,
     Error.new(:einval, path: path, message: "#{inspect(option)} #{max} exceeded at #{path}")}
  end

  # Directories are asked for so that `:max_entries` can count them: a
  # walk that only ever meets directories yields nothing otherwise, and
  # no bound would see it. Calls the protocol, not `walk/3`, so the
  # composition emits only its own telemetry span.
  #
  # A strict walk yields `{:error, %VFS.Error{}}` for what it could not
  # list; the first one fails the whole call.
  defp entries(impl, true), do: Mountable.walk(impl, "/", include_dirs: true, strict: true)

  # A backend's own walk must not yield an error element unasked; one
  # that does is not allowed to fail the lenient call.
  defp entries(impl, false) do
    impl
    |> Mountable.walk("/", include_dirs: true, strict: false)
    |> Stream.reject(&match?({:error, %Error{}}, &1))
  end

  # Reads are interleaved with the walk, not run after it, so
  # `:max_bytes` fires on the first file that crosses it instead of
  # after the whole tree is listed.
  defp read_all(impl, bounds) do
    impl
    |> entries(bounds.strict)
    |> Enum.reduce_while({:ok, %{}, 0, 0, impl}, fn
      {:error, %Error{}} = unlisted, _acc ->
        {:halt, unlisted}

      {path, stat}, {:ok, files, bytes, seen, acc} ->
        with :ok <- within(seen + 1, bounds.max_entries, :max_entries, path),
             {:ok, files, bytes, acc} <- read_entry(stat, path, files, bytes, acc, bounds) do
          {:cont, {:ok, files, bytes, seen + 1, acc}}
        else
          {:error, %Error{}} = error -> {:halt, error}
        end
    end)
  end

  defp read_entry(%VFS.Stat{type: :regular} = stat, path, files, bytes, impl, bounds)
       when not is_map_key(files, path) do
    with :ok <- within(map_size(files) + 1, bounds.max_files, :max_files, path),
         {:ok, bin, impl} <- read_bounded(impl, path, stat, bytes, bounds.max_bytes) do
      {:ok, Map.put(files, path, bin), bytes + byte_size(bin), impl}
    end
  end

  # A directory, a non-regular entry, or a path the backend listed twice
  # (reading it again would count its bytes twice).
  defp read_entry(_stat, _path, files, bytes, impl, _bounds), do: {:ok, files, bytes, impl}

  defp list_files(impl, bounds) do
    impl
    |> entries(bounds.strict)
    |> Enum.reduce_while({:ok, %{}, 0}, fn
      {:error, %Error{}} = unlisted, _acc ->
        {:halt, unlisted}

      {path, stat}, {:ok, stats, seen} ->
        with :ok <- within(seen + 1, bounds.max_entries, :max_entries, path),
             {:ok, stats} <- list_entry(stat, path, stats, bounds.max_files) do
          {:cont, {:ok, stats, seen + 1}}
        else
          {:error, %Error{}} = error -> {:halt, error}
        end
    end)
  end

  defp list_entry(%VFS.Stat{type: :regular} = stat, path, stats, max_files)
       when not is_map_key(stats, path) do
    with :ok <- within(map_size(stats) + 1, max_files, :max_files, path) do
      {:ok, Map.put(stats, path, stat)}
    end
  end

  defp list_entry(_stat, _path, stats, _max_files), do: {:ok, stats}

  # `used` is the bytes already read against `max_bytes`. Three guards,
  # cheapest first: stat.size refuses an over-limit file before any read;
  # `:byte_range` stops a backend whose stat under-reports from producing
  # more than one byte past the budget; and the bytes that arrive are
  # counted, for a backend that ignores the range.
  defp read_bounded(impl, path, %VFS.Stat{size: size}, used, max_bytes) do
    with :ok <- within(used + known_size(size), max_bytes, :max_bytes, path),
         {:ok, stream, impl2} <- Mountable.stream_read(impl, path, read_opts(used, max_bytes)),
         {:ok, bin} <- drain(stream, path, used, max_bytes) do
      {:ok, bin, impl2}
    end
  end

  # A size that is not a non-negative integer (S3-style `nil`) is
  # unknown, not zero: it only means the pre-check has nothing to say.
  defp known_size(size) when is_integer(size) and size >= 0, do: size
  defp known_size(_unknown), do: 0

  # One byte more than the budget, so "exactly fits" and "over" differ.
  defp read_opts(_used, :infinity), do: []
  defp read_opts(used, max_bytes), do: [byte_range: {0, max_bytes - used + 1}]

  defp drain(stream, path, used, max_bytes) do
    stream
    |> Enum.reduce_while({:ok, [], used}, fn chunk, {:ok, chunks, total} ->
      # iodata_length, not byte_size: `read_file/2` accepts iodata chunks.
      total = total + IO.iodata_length(chunk)

      case within(total, max_bytes, :max_bytes, path) do
        :ok -> {:cont, {:ok, [chunks, chunk], total}}
        {:error, %Error{}} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, chunks, _total} -> {:ok, IO.iodata_to_binary(chunks)}
      {:error, %Error{}} = error -> error
    end
  end

  # Sorted so that which file crosses `:max_bytes` does not depend on
  # map order.
  defp compare(old, new, impls, max_bytes) do
    init = {:ok, %{added: %{}, changed: %{}}, 0, impls}

    result =
      new
      |> Enum.sort()
      |> Enum.reduce_while(init, fn {path, stat}, {:ok, acc, bytes, {before, later}} ->
        with {:ok, bin, later} <- read_bounded(later, path, stat, bytes, max_bytes),
             bytes = bytes + byte_size(bin),
             {:ok, verdict, bytes, before} <-
               verdict(Map.get(old, path), stat, bin, {before, path}, bytes, max_bytes) do
          {:cont, {:ok, record(acc, verdict, path, bin), bytes, {before, later}}}
        else
          {:error, %Error{}} = error -> {:halt, error}
        end
      end)

    with {:ok, acc, bytes, impls} <- result do
      removed = old |> Map.drop(Map.keys(new)) |> Map.keys() |> Enum.sort()
      {:ok, Map.put(acc, :removed, removed), bytes, impls}
    end
  end

  defp verdict(nil, _new_stat, _new_bin, {before, _path}, bytes, _max_bytes) do
    {:ok, :added, bytes, before}
  end

  defp verdict(%VFS.Stat{size: old}, %VFS.Stat{size: new}, _new_bin, {before, _path}, bytes, _max)
       when old != new do
    {:ok, :changed, bytes, before}
  end

  # The bytes already read from `later` are carried in: the two sides
  # share one `:max_bytes` budget.
  defp verdict(old_stat, _new_stat, new_bin, {before, path}, bytes, max_bytes) do
    with {:ok, old_bin, before} <- read_bounded(before, path, old_stat, bytes, max_bytes) do
      verdict = if old_bin == new_bin, do: :unchanged, else: :changed
      {:ok, verdict, bytes + byte_size(old_bin), before}
    end
  end

  defp record(acc, :unchanged, _path, _bin), do: acc
  defp record(acc, key, path, bin), do: Map.update!(acc, key, &Map.put(&1, path, bin))

  # ── telemetry helpers ─────────────────────────────────────────────────────

  defp impl_module(impl) when is_struct(impl), do: impl.__struct__

  defp span(op, start_meta, fun) do
    :telemetry.span([:vfs, op], start_meta, fn ->
      {result, extras, stop_meta} = fun.()
      {result, extras, Map.merge(start_meta, stop_meta)}
    end)
  end

  defp instrument_terminal(inner, event_prefix, meta, count_key) do
    Stream.transform(
      inner,
      fn ->
        # event_prefix is always 2 atoms; ++ cost is constant.
        # vfs:audit-ok
        start_event = event_prefix ++ [:start]
        :telemetry.execute(start_event, %{system_time: System.system_time()}, meta)

        {0, System.monotonic_time()}
      end,
      # What a strict walk could not list is not an entry.
      fn
        {:error, %Error{}} = unlisted, state -> {[unlisted], state}
        item, {count, start_time} -> {[item], {count + 1, start_time}}
      end,
      fn {count, start_time} ->
        duration = System.monotonic_time() - start_time

        # vfs:audit-ok — 2 atoms
        stop_event = event_prefix ++ [:stop]

        :telemetry.execute(
          stop_event,
          Map.put(%{duration: duration}, count_key, count),
          meta
        )
      end
    )
  end

  # ── internal: rendering rejected arguments in error messages ─────────────
  #
  # Argument-error messages reach end users of downstream packages (and
  # their logs), and the rejected argument is typically a seed: a map or
  # list of file CONTENTS. Two rules follow, shared with `VFS.Memory`:
  #
  #   * `__describe__/2` reports a term's shape, never its content. What
  #     it may render depends on the term's role (see `t:role/0`).
  #   * `__show__/1` renders a path (or atom) in at most
  #     `@max_shown_bytes` (+ an ellipsis), so the bound does not rest
  #     on `inspect/2` limits being honoured.

  @max_shown_bytes 300
  @sampled_keys 3

  # Where the described term sits, which decides what is safe to print:
  #
  #   * `:argument` — the whole rejected argument. An atom is printed.
  #     A plain map is a candidate seed (only `VFS.mount/3` gets here
  #     with one), so its keys are paths: up to three are printed.
  #   * `:key` — a key of a seed map. An atom is printed; a map is not
  #     expanded.
  #   * `:contents` — a seed value. File contents: nothing of it is
  #     printed, not an atom and not a map's keys (a decoded JSON object
  #     passed as contents has data for keys).
  @typep role :: :argument | :key | :contents

  @doc false
  @spec __show__(binary | atom) :: String.t()
  def __show__(term) when is_binary(term) or is_atom(term) do
    term |> inspect(limit: 100, printable_limit: 100) |> cap()
  end

  defp cap(text) when byte_size(text) <= @max_shown_bytes, do: text

  defp cap(text) do
    # A byte-offset cut can land inside a multi-byte character; keep
    # only the valid prefix so the message is always valid UTF-8.
    case :unicode.characters_to_binary(binary_part(text, 0, @max_shown_bytes)) do
      {_incomplete_or_error, valid, _rest} -> valid <> "..."
      whole -> whole <> "..."
    end
  end

  @doc false
  @spec __describe__(term, role) :: String.t()
  def __describe__(term, _role) when is_boolean(term) or is_nil(term), do: inspect(term)
  def __describe__(term, :contents) when is_atom(term), do: "an atom"
  def __describe__(term, _role) when is_atom(term), do: __show__(term)
  def __describe__(term, _role) when is_binary(term), do: "a binary of byte_size #{byte_size(term)}"

  def __describe__(term, _role) when is_bitstring(term),
    do: "a bitstring of bit_size #{bit_size(term)}"

  def __describe__(term, _role) when is_integer(term), do: "an integer"
  def __describe__(term, _role) when is_float(term), do: "a float"
  def __describe__(term, _role) when is_tuple(term), do: "a tuple of size #{tuple_size(term)}"
  def __describe__(term, _role) when is_function(term), do: "a function"
  def __describe__(term, _role) when is_pid(term), do: "a pid"
  def __describe__(term, _role) when is_reference(term), do: "a reference"
  def __describe__(term, _role) when is_port(term), do: "a port"
  def __describe__(%mod{}, _role), do: "a %#{__show__(mod)}{} struct"
  def __describe__(map, _role) when map_size(map) == 0, do: "an empty plain map"

  def __describe__(map, :argument) when is_map(map) do
    keys = map |> :maps.iterator() |> sample_keys(@sampled_keys) |> Enum.map_join(", ", &key/1)
    more = if map_size(map) > @sampled_keys, do: ", ...", else: ""
    "a plain map of size #{map_size(map)} with keys #{keys}#{more}"
  end

  def __describe__(map, _role) when is_map(map), do: "a plain map of size #{map_size(map)}"
  def __describe__(list, _role), do: list_shape(list, 0, true)

  # An iterator, not `Map.keys/1`: the map can hold millions of entries
  # and only the first few are shown.
  defp sample_keys(_iterator, 0), do: []

  defp sample_keys(iterator, n) do
    case :maps.next(iterator) do
      {key, _value, next} -> [key | sample_keys(next, n - 1)]
      :none -> []
    end
  end

  # Described as a `:key`, never as an `:argument`: a map used as a key
  # is data, not a seed, and expanding it would fan out without bound.
  defp key(key) when is_binary(key), do: __show__(key)
  defp key(key), do: __describe__(key, :key)

  # One pass, and safe on improper lists (`length/1` raises on those).
  defp list_shape([{path, _contents} | rest], n, pairs?) when is_binary(path),
    do: list_shape(rest, n + 1, pairs?)

  defp list_shape([_ | rest], n, _pairs?), do: list_shape(rest, n + 1, false)
  defp list_shape([], 0, _pairs?), do: "an empty list"

  defp list_shape([], n, true),
    do: "a list of length #{n} whose elements look like {path, contents} pairs"

  defp list_shape([], n, false), do: "a list of length #{n}"
  defp list_shape(_improper_tail, _n, _pairs?), do: "an improper list"

  # ── helpers used by the defimpl below ────────────────────────────────────

  @doc false
  @spec __strip_leading__(VPath.t()) :: String.t()
  def __strip_leading__("/" <> rest), do: rest

  @doc false
  @spec __ensure_trailing_slash__(VPath.t()) :: String.t()
  def __ensure_trailing_slash__("/"), do: "/"
  def __ensure_trailing_slash__(p), do: p <> "/"

  @doc false
  @spec __relate_mount__(VPath.t(), VPath.t()) ::
          :include | :unrelated | {:descend, VPath.t()}
  def __relate_mount__(root, mp) do
    cond do
      root == mp -> :include
      String.starts_with?(mp, __ensure_trailing_slash__(root)) -> :include
      String.starts_with?(root, __ensure_trailing_slash__(mp)) -> __descend__(root, mp)
      true -> :unrelated
    end
  end

  @spec __descend__(VPath.t(), VPath.t()) :: {:descend, VPath.t()}
  defp __descend__(root, mp) do
    {:ok, sub} = VPath.relative_to(root, mp)
    {:descend, sub}
  end
end

defimpl VFS.Mountable, for: VFS do
  use VFS.Skeleton

  alias VFS.Error
  alias VFS.Stat

  @epoch DateTime.from_unix!(0)

  def exists?(%VFS{} = vfs, path) do
    p = VFS.Path.normalize(path)

    case VFS.__resolve__(vfs, p) do
      {:ok, mp, sub, backend} ->
        case VFS.Mountable.exists?(backend, sub) do
          {true, new_backend} ->
            {true, VFS.__put_mount__(vfs, mp, new_backend)}

          {false, new_backend} ->
            {VFS.__synthetic_dir__(vfs, p), VFS.__put_mount__(vfs, mp, new_backend)}
        end

      :no_mount ->
        {VFS.__synthetic_dir__(vfs, p), vfs}
    end
  end

  # A synthetic directory is a directory whatever the backend above it
  # holds at that path: a backend *directory* there is the same
  # directory (its stat is the more informative one, so it wins), but a
  # backend file — or a backend error — must not turn a path with
  # mounts below it into a non-directory. See "Synthetic directories"
  # in the VFS moduledoc.

  def stat(%VFS{} = vfs, path) do
    p = VFS.Path.normalize(path)

    case VFS.__resolve__(vfs, p) do
      {:ok, mp, sub, backend} ->
        case VFS.Mountable.stat(backend, sub) do
          {:ok, %Stat{type: :directory} = stat, new_backend} ->
            {:ok, stat, VFS.__put_mount__(vfs, mp, new_backend)}

          {:ok, stat, new_backend} ->
            stat = if VFS.__synthetic_dir__(vfs, p), do: synthetic_dir_stat(), else: stat
            {:ok, stat, VFS.__put_mount__(vfs, mp, new_backend)}

          {:error, %Error{} = err} ->
            if VFS.__synthetic_dir__(vfs, p) do
              {:ok, synthetic_dir_stat(), vfs}
            else
              {:error, err |> Error.put_path(p) |> Error.put_mount(mp)}
            end
        end

      :no_mount ->
        if VFS.__synthetic_dir__(vfs, p) do
          {:ok, synthetic_dir_stat(), vfs}
        else
          {:error, Error.new(:enoent, path: p)}
        end
    end
  end

  def readdir(%VFS{} = vfs, path) do
    p = VFS.Path.normalize(path)
    synthetic = VFS.__synthetic_children__(vfs, p)

    case VFS.__resolve__(vfs, p) do
      {:ok, mp, sub, backend} ->
        case VFS.Mountable.readdir(backend, sub) do
          {:ok, names, new_backend} ->
            {:ok, merge_entries(names, synthetic), VFS.__put_mount__(vfs, mp, new_backend)}

          # :enotdir is the backend holding a file here. It is shadowed
          # by the mounts below, like any other path a mount covers.
          {:error, %Error{kind: kind}} when kind in [:enoent, :enotdir] and synthetic != [] ->
            {:ok, Enum.sort(synthetic), vfs}

          {:error, %Error{} = err} ->
            {:error, err |> Error.put_path(p) |> Error.put_mount(mp)}
        end

      :no_mount ->
        if synthetic == [],
          do: {:error, Error.new(:enoent, path: p)},
          else: {:ok, Enum.sort(synthetic), vfs}
    end
  end

  def stream_read(%VFS{} = vfs, path, opts) do
    p = VFS.Path.normalize(path)

    case route(vfs, p) do
      {:ok, mp, sub, backend} ->
        case VFS.Mountable.stream_read(backend, sub, opts) do
          {:ok, stream, new_backend} ->
            {:ok, stream, VFS.__put_mount__(vfs, mp, new_backend)}

          {:error, %Error{} = err} ->
            {:error, err |> Error.put_path(p) |> Error.put_mount(mp)}
        end

      {:synthetic, mp} ->
        {:error, Error.new(:eisdir, path: p, mount: mp)}

      :no_mount ->
        {:error, Error.new(:enoent, path: p)}
    end
  end

  def walk(%VFS{} = vfs, root, opts) do
    p = VFS.Path.normalize(root)

    inner_streams =
      Enum.flat_map(vfs.mounts, fn {mp, backend} ->
        case VFS.__relate_mount__(p, mp) do
          :include -> [walk_and_prefix(vfs, backend, "/", mp, opts)]
          {:descend, sub} -> [walk_and_prefix(vfs, backend, sub, mp, opts)]
          :unrelated -> []
        end
      end)

    case inner_streams do
      [] -> nothing_mounted(p, opts)
      _ -> Stream.concat(inner_streams)
    end
  end

  def materialize(%VFS{} = vfs, opts) do
    Enum.reduce_while(vfs.mounts, {:ok, vfs}, fn {mp, backend}, {:ok, acc} ->
      case VFS.Mountable.materialize(backend, opts) do
        {:ok, new_backend} ->
          {:cont, {:ok, VFS.__put_mount__(acc, mp, new_backend)}}

        {:error, %Error{path: "/" <> _ = sub_path} = err} ->
          full = under_mount(mp, sub_path)
          {:halt, {:error, err |> Error.put_path(full) |> Error.put_mount(mp)}}

        # A backend's own materialize may fail without naming a path, or
        # name one that is not an absolute binary. There is nothing to
        # join; the error is still the caller's to see.
        {:error, %Error{} = err} ->
          {:halt, {:error, Error.put_mount(err, mp)}}
      end
    end)
  end

  def write_file(%VFS{} = vfs, path, content, opts) do
    p = VFS.Path.normalize(path)

    case route(vfs, p) do
      {:ok, mp, sub, backend} ->
        backend |> VFS.Mountable.write_file(sub, content, opts) |> mutated(vfs, p, mp)

      {:synthetic, mp} ->
        {:error, Error.new(:eisdir, path: p, mount: mp)}

      :no_mount ->
        {:error, Error.new(:enoent, path: p)}
    end
  end

  # Routed exactly like `write_file/4`; the owning backend appends its
  # own way (natively, or by `VFS.Default.append_file/3`).
  def append_file(%VFS{} = vfs, path, content) do
    p = VFS.Path.normalize(path)

    case route(vfs, p) do
      {:ok, mp, sub, backend} ->
        backend |> VFS.Mountable.append_file(sub, content) |> mutated(vfs, p, mp)

      {:synthetic, mp} ->
        {:error, Error.new(:eisdir, path: p, mount: mp)}

      :no_mount ->
        {:error, Error.new(:enoent, path: p)}
    end
  end

  def mkdir(%VFS{} = vfs, path, opts) do
    p = VFS.Path.normalize(path)

    case route(vfs, p) do
      {:ok, mp, sub, backend} ->
        backend |> mkdir_in(sub, opts, vfs, p) |> mutated(vfs, p, mp)

      # The directory already exists; there is nothing to create and no
      # backend to create it in.
      {:synthetic, mp} ->
        if Keyword.get(opts, :parents, false),
          do: {:ok, vfs},
          else: {:error, Error.new(:eexist, path: p, mount: mp)}

      :no_mount ->
        {:error, Error.new(:enoent, path: p)}
    end
  end

  def rm(%VFS{} = vfs, path, opts) do
    p = VFS.Path.normalize(path)

    case route(vfs, p) do
      {:ok, mp, sub, backend} ->
        backend |> VFS.Mountable.rm(sub, opts) |> mutated(vfs, p, mp)

      {:synthetic, mp} ->
        {:error, rm_synthetic_error(p, mp, Keyword.get(opts, :recursive, false))}

      :no_mount ->
        {:error, Error.new(:enoent, path: p)}
    end
  end

  def capabilities(%VFS{mounts: []}), do: MapSet.new()

  def capabilities(%VFS{mounts: mounts}) do
    mounts
    |> Enum.map(fn {_, backend} -> VFS.Mountable.capabilities(backend) end)
    |> Enum.reduce(&MapSet.intersection/2)
  end

  # ── helpers ──

  defp synthetic_dir_stat do
    %Stat{type: :directory, size: 0, mtime: @epoch}
  end

  # When the backend's listing is a bounded list, merge with synthetic
  # children, dedup, and sort — matches the bounded-readdir convention.
  # When it's a Stream (paginated, unbounded), prepend synthetic children
  # then concat the stream without the names already given — preserves
  # laziness so consumers can `Stream.take`, and a name that is both a
  # backend entry and a mountpoint is still one entry. Names the backend
  # itself repeats pass through: deduping them would mean remembering
  # every name of a listing that may never end.
  defp merge_entries(real, synthetic) when is_list(real) do
    # synthetic is the small list (mountpoint names); ++ stays cheap.
    # vfs:audit-ok
    (synthetic ++ real) |> Enum.uniq() |> Enum.sort()
  end

  defp merge_entries(real, synthetic) do
    # Built once, outside the stream: a directory can have many
    # mountpoint children and the listing many names. A plain map and
    # not a `MapSet`: Dialyzer reports `MapSet.member?/2` on a set built
    # here as `call_without_opaque` (as for `capabilities_at/2`).
    mounted = Map.new(synthetic, &{&1, []})
    Stream.concat(Enum.sort(synthetic), Stream.reject(real, &is_map_key(mounted, &1)))
  end

  # No mount is at, above or below the root, so `stat/2` of it is
  # `:enoent` and a strict walk says so. The root of a table with no
  # mounts is the exception: an empty table is an empty namespace, and
  # walking all of it leaves nothing unlisted. That holds wherever the
  # empty table is itself mounted, since the table above it walks it
  # from this root.
  #
  # No backend is called on this path, so nothing has checked `opts`,
  # and a walk here has never read them: anything that is not a list
  # asking for strictness is the lenient, empty walk.
  defp nothing_mounted("/", _opts), do: []

  defp nothing_mounted(p, opts) do
    if is_list(opts) and not List.improper?(opts) and VFS.Default.strict?(opts),
      do: [{:error, Error.new(:enoent, path: p)}],
      else: []
  end

  # Walk a single mount and prefix its emissions with the mountpoint,
  # then drop any emission that the mount-table's longest-prefix routing
  # would route to a *different* mount. This is the shadowing filter:
  # if `/` is mounted with `/a/old` and `/a` is mounted separately,
  # `/a/old` is emitted by the root mount but unreachable via point
  # lookup (read_file routes to the `/a` mount, which doesn't have
  # "old"). Walk must respect that — the namespace seen by walk has to
  # equal the namespace seen by read_file.
  defp walk_and_prefix(vfs, backend, sub, mp, opts) do
    backend
    |> VFS.Mountable.walk(sub, opts)
    |> Stream.flat_map(fn
      # Only a strict walk yields these.
      {:error, %Error{path: "/" <> _ = sub_path} = err} ->
        full = under_mount(mp, sub_path)

        if owned?(vfs, full, mp) and not answered_by_synthetic_dir?(vfs, full, err),
          do: [{:error, err |> Error.put_path(full) |> Error.put_mount(mp)}],
          else: []

      # A backend's own walk may report an error that names no path, or
      # one that is not an absolute binary; there is nothing to route it
      # by.
      {:error, %Error{} = err} ->
        [{:error, Error.put_mount(err, mp)}]

      {sub_path, stat} ->
        full = VFS.Path.join(mp, VFS.__strip_leading__(sub_path))

        if owned?(vfs, full, mp) and not shadowed_by_synthetic_dir?(vfs, full, stat),
          do: [{full, stat}],
          else: []
    end)
  end

  # A path a backend reported in an error, in the caller's view. The
  # backend's path is normalized first (which clamps `..` at the root)
  # so that the result is under the mountpoint whatever it reported.
  defp under_mount(mp, "/" <> _ = sub_path) do
    VFS.Path.join(mp, VFS.__strip_leading__(VFS.Path.normalize(sub_path)))
  end

  # False when `full` resolves to a different mount: the path is
  # shadowed, and so is whatever the backend says about it, entry or
  # error. (`:no_mount` can't happen here since `mp` covers it.)
  defp owned?(vfs, full, mp), do: match?({:ok, ^mp, _sub, _backend}, VFS.__resolve__(vfs, full))

  # A backend walk rooted at a path with mounts below it reports
  # `:enoent` when the backend holds nothing there. The path is a
  # directory all the same (`stat/2` through the table says so) and the
  # mounts below are walked, so that is not an error of this walk. Any
  # other kind is passed on. What this leaves unlisted is in the
  # "Mount tables" section of `VFS.walk/3`.
  defp answered_by_synthetic_dir?(vfs, full, %Error{kind: kind}) do
    kind in [:enoent, :enotdir] and VFS.__synthetic_dir__(vfs, full)
  end

  # A non-directory entry at a path with mounts below it (a backend file
  # at `/x` under a mount at `/x/y`) is the other shadowing case: stat
  # and stream_read call `/x` a directory, so walk must not list a file.
  defp shadowed_by_synthetic_dir?(_vfs, _full, %Stat{type: :directory}), do: false
  defp shadowed_by_synthetic_dir?(vfs, full, _stat), do: VFS.__synthetic_dir__(vfs, full)

  # Routing for the ops that treat a path as a file or mutate it. A
  # synthetic directory is answered by the mount table itself and never
  # reaches a backend: the backend that longest-prefix routing picks
  # knows nothing about the mounts below the path, and would read,
  # overwrite or remove whatever it happens to hold there.
  #
  # `{:synthetic, mp}` carries the mount that would have handled the
  # path (nil when none covers it), for the error's `:mount`.
  defp route(%VFS{} = vfs, p) do
    resolved = VFS.__resolve__(vfs, p)

    if VFS.__synthetic_dir__(vfs, p),
      do: {:synthetic, resolved_mount(resolved)},
      else: resolved
  end

  defp resolved_mount({:ok, mp, _sub, _backend}), do: mp
  defp resolved_mount(:no_mount), do: nil

  defp mutated({:ok, new_backend}, vfs, _p, mp), do: {:ok, VFS.__put_mount__(vfs, mp, new_backend)}

  defp mutated({:error, %Error{} = err}, _vfs, p, mp),
    do: {:error, err |> Error.put_path(p) |> Error.put_mount(mp)}

  # A backend answers :enoent when the parent directory is missing *in
  # that backend*. If the parent is a synthetic directory it exists in
  # the user's namespace, so the plain mkdir must succeed: realize the
  # parent chain in the backend. Checked only on the failure path, so a
  # successful mkdir pays nothing for it.
  #
  # `:parents` is prepended, not `Keyword.put`: the first entry wins for
  # `Keyword.get/3`, and `opts` the backend has just accepted may be a
  # list that is not a keyword list, which `Keyword.put/3` raises on.
  defp mkdir_in(backend, sub, opts, vfs, p) do
    case VFS.Mountable.mkdir(backend, sub, opts) do
      {:error, %Error{kind: :enoent}} = missing_parent ->
        if VFS.__synthetic_dir__(vfs, VFS.Path.dirname(p)),
          do: VFS.Mountable.mkdir(backend, sub, [{:parents, true} | opts]),
          else: missing_parent

      result ->
        result
    end
  end

  # The mounts below `p` cannot be removed by rm, and emptying several
  # backends is not atomic. Refuse outright rather than report success
  # for a directory that would still exist. See `VFS.rm/3`.
  #
  # `recursive?` is whatever the caller put under `:recursive`, read by
  # truthiness as `VFS.Memory` reads it — opts come from tool calls.
  defp rm_synthetic_error(p, mp, recursive?) when recursive? in [false, nil],
    do: Error.new(:eisdir, path: p, mount: mp)

  # The message names no path: `:path` is rewritten when this table is
  # itself mounted in another, and a custom message is not.
  defp rm_synthetic_error(p, mp, _truthy) do
    Error.new(:exdev,
      path: p,
      mount: mp,
      message:
        ":exdev: a mount sits below this path; rm will not cross a mount boundary. " <>
          "Remove each mount's contents separately."
    )
  end
end
