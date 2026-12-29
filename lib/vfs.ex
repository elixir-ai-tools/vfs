defmodule VFS do
  @moduledoc """
  Protocol-based virtual filesystem.

  `VFS` is both a *mount table* (a struct holding a list of
  `{mountpoint, backend}` pairs) and the *public API* for working with
  virtual filesystems. The struct itself implements `VFS.Mountable`, so
  mount tables nest naturally — you can mount a `%VFS{}` inside another
  `%VFS{}` for namespacing.

  The data-flow ops in this module — `read_file/2`, `stream_read/3`,
  `write_file/4`, `mkdir/3`, `rm/3`, `walk/3`, `materialize/2` — are
  wrapped in `:telemetry.span/3` so consumers can attach OpenTelemetry,
  log, or metric handlers. The cheap lookups (`exists?/2`, `stat/2`,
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
      iex> {:error, %VFS.Error{kind: :eexist}} = VFS.mkdir(fs, "/x")
      iex> {:ok, _} = VFS.mkdir(fs, "/x", parents: true)
      iex> {:error, %VFS.Error{kind: :eisdir}} = VFS.rm(fs, "/x")
      iex> {:error, %VFS.Error{kind: :exdev}} = VFS.rm(fs, "/x", recursive: true)
      iex> :ok
      :ok

  The mount wins over the backend above it. A *file* at `/x` in the
  outer backend is shadowed by a mount at `/x/y`, exactly as a file at
  `/x/y/old` would be: it is not listed by `walk/3`, not readable, and
  not removable through the mount table until the mount is removed. A
  real *directory* at `/x` in the outer backend merges with the
  synthetic one (`readdir/2` lists both sets of names).

  Three consequences worth knowing before relying on this:

    * **A shadowed file still occupies its backend.** With a backend
      file at `/x` and a mount at `/x/y`, `/x` stats as a directory and
      `mkdir(fs, "/x", parents: true)` succeeds — but creating `/x/new`
      is `:enotdir`, because the outer backend still holds a file at
      `/x` and nothing reachable through the table can remove it. Only
      `umount/2` of the mounts below clears it. Mount below a path the
      outer backend holds as a file only if that is what you want.
    * **The table answers before the covering mount does.** On a
      synthetic directory under a read-only mount, `write_file/4` is
      `:eisdir` and `rm/3` is `:eisdir` / `:exdev`, not `:erofs`.
    * **`rm(fs, "/", recursive: true)` is `:exdev`** on any table with a
      mount below the root. To clear a workspace, remove each mount's
      contents: `readdir/2` the root and `rm/3` what it lists, mount by
      mount.

  ## Telemetry events

  All under the `[:vfs, _, _]` prefix:

    * `[:vfs, :read_file, :start | :stop | :exception]`
    * `[:vfs, :stream_read, :start | :stop | :exception]`
    * `[:vfs, :write_file, :start | :stop | :exception]`
    * `[:vfs, :mkdir, :start | :stop | :exception]`
    * `[:vfs, :rm, :start | :stop | :exception]`
    * `[:vfs, :walk, :start | :stop]`         (terminal — emitted on enumeration end)
    * `[:vfs, :materialize, :start | :stop | :exception]`
    * `[:vfs, :cache, :hit | :miss]`          (emitted by lazy backends themselves)

  Metadata always includes `%{impl: <impl module>}`. Errors land in the
  `:stop` event metadata as `%{error: %VFS.Error{...}}`.
  """

  alias VFS.Error
  alias VFS.Mountable
  alias VFS.Path, as: VPath

  @typedoc "A `{mountpoint, backend}` pair. The backend is any `VFS.Mountable`."
  @type mount :: {VPath.t(), Mountable.t()}

  @type t :: %__MODULE__{mounts: [mount]}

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

  Raises `ArgumentError` if `backend` does not implement `VFS.Mountable`.

  ## Examples

      iex> fs = VFS.new() |> VFS.mount("/repo", VFS.Memory.new(%{"/x" => "1"}))
      iex> {:ok, "1", _fs} = VFS.read_file(fs, "/repo/x")
      iex> :ok
      :ok
  """
  @spec mount(t(), String.t(), Mountable.t()) :: t()
  def mount(%__MODULE__{} = vfs, mountpoint, backend) when is_struct(backend) do
    assert_implemented!(backend)

    mp = VPath.normalize(mountpoint)
    others = Enum.reject(vfs.mounts, fn {p, _} -> p == mp end)
    # BYTE length, not String.length/1: __synthetic_dir__/2's early exit depends on it.
    sorted = [{mp, backend} | others] |> Enum.sort_by(fn {p, _} -> -byte_size(p) end)
    %{vfs | mounts: sorted}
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

  ## Examples

      iex> mem = VFS.Memory.new()
      iex> {:ok, mem} = VFS.write_file(mem, "/note.txt", "hi")
      iex> {:ok, "hi", _mem} = VFS.read_file(mem, "/note.txt")
      iex> :ok
      :ok
  """
  @spec write_file(Mountable.t(), String.t(), binary, keyword) ::
          {:ok, Mountable.t()} | {:error, Error.t()}
  def write_file(impl, path, content, opts \\ []) when is_binary(content) do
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
  Create directory at `path`.

  Pass `parents: true` for `mkdir -p` behavior.

  An existing directory is `:eexist`, or a success no-op with
  `parents: true`. In a mount table, a path with a mount below it (see
  "Synthetic directories" in the moduledoc) is an existing directory:
  nothing is created in any backend. A synthetic directory also counts
  as an existing parent — `mkdir(fs, "/x/new")` succeeds without
  `parents: true` when `/x` exists only because of a mount at `/x/y`.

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

  ## Examples

      iex> fs = VFS.new() |> VFS.mount("/", VFS.Memory.new(%{"/a" => "1", "/b/c" => "2"}))
      iex> fs |> VFS.walk("/", []) |> Enum.map(&elem(&1, 0)) |> Enum.sort()
      ["/a", "/b/c"]
  """
  @spec walk(Mountable.t(), String.t(), keyword) :: Enumerable.t({String.t(), VFS.Stat.t()})
  def walk(impl, root, opts \\ []) do
    meta = %{root: root, impl: impl_module(impl), opts: opts}
    inner = Mountable.walk(impl, root, opts)
    instrument_terminal(inner, [:vfs, :walk], meta, :entries)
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
      fn item, {count, start_time} -> {[item], {count + 1, start_time}} end,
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

    Stream.concat(inner_streams)
  end

  def materialize(%VFS{} = vfs, opts) do
    Enum.reduce_while(vfs.mounts, {:ok, vfs}, fn {mp, backend}, {:ok, acc} ->
      case VFS.Mountable.materialize(backend, opts) do
        {:ok, new_backend} ->
          {:cont, {:ok, VFS.__put_mount__(acc, mp, new_backend)}}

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
  # then concat the stream — preserves laziness so consumers can `Stream.take`.
  defp merge_entries(real, synthetic) when is_list(real) do
    # synthetic is the small list (mountpoint names); ++ stays cheap.
    # vfs:audit-ok
    (synthetic ++ real) |> Enum.uniq() |> Enum.sort()
  end

  defp merge_entries(real, synthetic) do
    Stream.concat(Enum.sort(synthetic), real)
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
    |> Stream.flat_map(fn {sub_path, stat} ->
      full = VFS.Path.join(mp, VFS.__strip_leading__(sub_path))

      case VFS.__resolve__(vfs, full) do
        {:ok, ^mp, _resolved_sub, _backend} ->
          if shadowed_by_synthetic_dir?(vfs, full, stat), do: [], else: [{full, stat}]

        # Resolves to a different mount → shadowed; drop.
        # Resolves to :no_mount can't happen here since `mp` covers it.
        _ ->
          []
      end
    end)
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
  defp mkdir_in(backend, sub, opts, vfs, p) do
    case VFS.Mountable.mkdir(backend, sub, opts) do
      {:error, %Error{kind: :enoent}} = missing_parent ->
        if VFS.__synthetic_dir__(vfs, VFS.Path.dirname(p)),
          do: VFS.Mountable.mkdir(backend, sub, Keyword.put(opts, :parents, true)),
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

  defp rm_synthetic_error(p, mp, _truthy) do
    Error.new(:exdev,
      path: p,
      mount: mp,
      message:
        ":exdev at #{p}: a mount sits below this path; rm will not cross a mount boundary. " <>
          "Remove each mount's contents separately."
    )
  end
end
