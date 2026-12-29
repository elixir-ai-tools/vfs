defmodule VFS do
  @moduledoc """
  Protocol-based virtual filesystem.

  `VFS` is both a *mount table* (a struct holding a list of
  `{mountpoint, backend}` pairs) and the *public API* for working with
  virtual filesystems. The struct itself implements `VFS.Mountable`, so
  mount tables nest naturally — you can mount a `%VFS{}` inside another
  `%VFS{}` for namespacing.

  The data-flow ops in this module — `read_file/2`, `stream_read/3`,
  `write_file/4`, `mkdir/3`, `rm/3`, `walk/3`, `materialize/2`,
  `contents/2`, `diff/3` — are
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

  ## Telemetry events

  All under the `[:vfs, _, _]` prefix:

    * `[:vfs, :read_file, :start | :stop | :exception]`
    * `[:vfs, :stream_read, :start | :stop | :exception]`
    * `[:vfs, :write_file, :start | :stop | :exception]`
    * `[:vfs, :mkdir, :start | :stop | :exception]`
    * `[:vfs, :rm, :start | :stop | :exception]`
    * `[:vfs, :walk, :start | :stop]`         (terminal — emitted on enumeration end)
    * `[:vfs, :materialize, :start | :stop | :exception]`
    * `[:vfs, :contents, :start | :stop | :exception]`
    * `[:vfs, :diff, :start | :stop | :exception]`
    * `[:vfs, :cache, :hit | :miss]`          (emitted by lazy backends themselves)

  Metadata always includes `%{impl: <impl module>}`. Errors land in the
  `:stop` event metadata as `%{error: %VFS.Error{...}}`.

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

  Pass `recursive: true` to remove a directory tree.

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
  ancestor of a deeper mountpoint.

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
    case __resolve__(vfs, path) do
      {:ok, _mp, sub, backend} -> owner_capabilities(backend, sub)
      :no_mount -> unowned_capabilities(__synthetic_dir__(vfs, path))
    end
  end

  defp owner_capabilities(impl, _path), do: Mountable.capabilities(impl)

  # A synthetic directory can be listed and stat'ed but never written.
  defp unowned_capabilities(true), do: MapSet.new([:read])
  defp unowned_capabilities(false), do: MapSet.new()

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
  Read every regular file into a map of absolute path to contents.

  The namespace is exactly the one `walk/3` yields and `read_file/2` can
  reach: across mounts, with a path shadowed by a longer mount left out.
  Directories are not listed, so an empty directory does not appear, and
  neither do symlinks or other non-regular entries.

  The state is threaded back like every other read: the returned impl
  carries whatever caches the reads filled.

  > #### Only what `walk/3` can list {: .warning}
  >
  > The result covers the files `walk/3` yields, and the default `walk/3`
  > skips a directory whose `readdir/2` fails, without an error. The
  > files under such a directory are **absent from the result and the
  > call still succeeds**. A failing `stat/2` is swallowed the same way:
  > a file whose `stat/2` fails is absent too. A complete-looking map is
  > not proof that every directory was listable.

  ## Options

  It reads everything into memory, so bound it when the backend may be
  large (a database, an object store) or unbounded. Each option is a
  non-negative integer or `:infinity` (the default):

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

  Anything else — a negative or non-integer value, an unknown key, a key
  given twice, options that are not a keyword list — is
  `{:error, %VFS.Error{kind: :einval, path: nil}}`.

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
  dropped before they are yielded (shadowed by another mount, or with a
  `stat/2` that fails), and a file stream that yields empty chunks
  forever. `walk/3 |> Enum.take/2` hangs on the first of these too.

  ## Errors

  All or nothing: there are no partial results.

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

  > #### Only what `walk/3` can list {: .warning}
  >
  > Each side is the set of files `walk/3` yields, and the default
  > `walk/3` skips a directory whose `readdir/2` fails, without an
  > error. A directory that cannot be listed is **absent from that
  > side**: if it is unlistable only in `later`, its files are reported
  > as `removed`; only in `before`, as `added`; in both, changes under
  > it are **not reported at all**. A failing `stat/2` is swallowed the
  > same way, so a file whose `stat/2` fails in `later` is reported as
  > `removed`. An empty diff is not proof that nothing changed under a
  > directory you cannot list.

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
  before they are yielded (shadowed by another mount, or with a `stat/2`
  that fails), or a file stream that yields empty chunks forever.

  The options are those of `contents/2`, validated the same way, each a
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

  As `contents/2`: a bound that is passed is `:einval` with the `:path`
  that crossed it (a malformed option is `:einval` with `path: nil`), an
  error reading any file on either side fails the call, and there are no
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

  @doc false
  @spec __synthetic_dir__(t(), VPath.t()) :: boolean
  def __synthetic_dir__(%__MODULE__{mounts: mounts}, path) do
    prefix = if path == "/", do: "/", else: path <> "/"
    Enum.any?(mounts, fn {mp, _} -> mp != path and String.starts_with?(mp, prefix) end)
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

  @spec bounds(term) :: {:ok, %{required(atom) => bound()}} | {:error, Error.t()}
  defp bounds(opts) do
    # Every pair is checked and no key may repeat: an unknown key is most
    # likely a typo'd bound, and a repeated one has two answers. Reading
    # either as "the caller meant unbounded" is the silent wrong answer.
    if Keyword.keyword?(opts) and Enum.all?(opts, &bound?/1) and unique_keys?(opts) do
      {:ok, Map.new(@bound_keys, &{&1, Keyword.get(opts, &1, :infinity)})}
    else
      message =
        "options must be a keyword list of :max_entries, :max_files, :max_bytes, each given " <>
          "once as a non-negative integer (:infinity for no limit); got: #{inspect(opts)}"

      {:error, Error.new(:einval, message: message)}
    end
  end

  defp bound?({key, :infinity}) when key in @bound_keys, do: true
  defp bound?({key, n}) when key in @bound_keys, do: is_integer(n) and n >= 0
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
  defp entries(impl), do: Mountable.walk(impl, "/", include_dirs: true)

  # Reads are interleaved with the walk, not run after it, so
  # `:max_bytes` fires on the first file that crosses it instead of
  # after the whole tree is listed.
  defp read_all(impl, bounds) do
    impl
    |> entries()
    |> Enum.reduce_while({:ok, %{}, 0, 0, impl}, fn {path, stat}, {:ok, files, bytes, seen, acc} ->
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
    |> entries()
    |> Enum.reduce_while({:ok, %{}, 0}, fn {path, stat}, {:ok, stats, seen} ->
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

  def stat(%VFS{} = vfs, path) do
    p = VFS.Path.normalize(path)

    case VFS.__resolve__(vfs, p) do
      {:ok, mp, sub, backend} ->
        case VFS.Mountable.stat(backend, sub) do
          {:ok, stat, new_backend} ->
            {:ok, stat, VFS.__put_mount__(vfs, mp, new_backend)}

          {:error, %Error{kind: :enoent}} ->
            if VFS.__synthetic_dir__(vfs, p) do
              {:ok, synthetic_dir_stat(), vfs}
            else
              {:error, Error.new(:enoent, path: p, mount: mp)}
            end

          {:error, %Error{} = err} ->
            {:error, err |> Error.put_path(p) |> Error.put_mount(mp)}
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

          {:error, %Error{kind: :enoent}} when synthetic != [] ->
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
    delegate_resolve(vfs, path, :stream_read, [opts])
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
    delegate_mutation(vfs, path, :write_file, [content, opts])
  end

  def mkdir(%VFS{} = vfs, path, opts) do
    delegate_mutation(vfs, path, :mkdir, [opts])
  end

  def rm(%VFS{} = vfs, path, opts) do
    delegate_mutation(vfs, path, :rm, [opts])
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
        {:ok, ^mp, _resolved_sub, _backend} -> [{full, stat}]
        # Resolves to a different mount → shadowed; drop.
        # Resolves to :no_mount can't happen here since `mp` covers it.
        _ -> []
      end
    end)
  end

  defp delegate_resolve(%VFS{} = vfs, path, op, extra_args) do
    p = VFS.Path.normalize(path)

    case VFS.__resolve__(vfs, p) do
      {:ok, mp, sub, backend} ->
        case apply(VFS.Mountable, op, [backend, sub | extra_args]) do
          {:ok, payload, new_backend} ->
            {:ok, payload, VFS.__put_mount__(vfs, mp, new_backend)}

          {:error, %Error{} = err} ->
            {:error, err |> Error.put_path(p) |> Error.put_mount(mp)}
        end

      :no_mount ->
        {:error, Error.new(:enoent, path: p)}
    end
  end

  defp delegate_mutation(%VFS{} = vfs, path, op, extra_args) do
    p = VFS.Path.normalize(path)

    case VFS.__resolve__(vfs, p) do
      {:ok, mp, sub, backend} ->
        case apply(VFS.Mountable, op, [backend, sub | extra_args]) do
          {:ok, new_backend} ->
            {:ok, VFS.__put_mount__(vfs, mp, new_backend)}

          {:error, %Error{} = err} ->
            {:error, err |> Error.put_path(p) |> Error.put_mount(mp)}
        end

      :no_mount ->
        {:error, Error.new(:enoent, path: p)}
    end
  end
end
