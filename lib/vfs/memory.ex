defmodule VFS.Memory do
  @moduledoc """
  In-memory `VFS.Mountable` backend.

  Files live in a `tree` map (`%{path => binary}`); explicitly-created
  empty directories live in a `dirs` `MapSet`; `mtimes` tracks
  modification times.

  Directories are recognized in two ways:

    1. **Explicit** — created via `mkdir/3`, recorded in `dirs`.
    2. **Implicit** — at least one file or explicit dir under them.

  Both kinds satisfy `stat/2` and `readdir/2`. Removing the last child of an
  implicit directory makes it disappear; an explicit directory persists
  until removed via `rm/3` with `recursive: true`.

  ## The directory index

  `children` maps every directory that has entries to the names directly
  under it (as the keys of an inner map). It is derived from `tree` and
  `dirs` and kept current by every write, remove and mkdir, so `exists?/2`,
  `stat/2` and `readdir/2` cost the same however many files the backend
  holds.

  Build values with `new/1` and change them through the protocol. A struct
  written by hand without `:children` (`%VFS.Memory{tree: ...}`) is indexed
  by the first operation on it, which returns the indexed struct like any
  other threaded state. Editing `tree` or `dirs` of a struct that already
  has an index is not supported: the index would no longer match.

  ## Construction

      iex> mem = VFS.Memory.new(%{"/foo/bar" => "hello"})
      iex> {:ok, "hello", _mem} = VFS.read_file(mem, "/foo/bar")
      iex> :ok
      :ok

  Use the helpers in `VFS` (e.g. `VFS.read_file/2`, `VFS.walk/3`) for
  telemetry-instrumented access. Direct protocol calls bypass instrumentation.
  """

  @type t :: %__MODULE__{
          tree: %{VFS.Path.t() => binary},
          dirs: MapSet.t(VFS.Path.t()),
          mtimes: %{VFS.Path.t() => DateTime.t()},
          children: index() | nil
        }

  # Names are the keys of the inner map (the values are unused): a plain
  # map keeps the index free of opaque terms and makes "is it empty" a
  # guard-safe `map_size/1`.
  @typep index :: %{VFS.Path.t() => %{String.t() => []}}

  # `children: nil` means "not indexed yet": that is what a hand-built
  # struct gets, and the impl's `indexed/1` builds the index from `tree` and
  # `dirs`.
  defstruct tree: %{}, dirs: MapSet.new(), mtimes: %{}, children: nil

  @doc """
  Build a fresh in-memory FS, optionally seeded with files.

  Raises `ArgumentError` if the seed is malformed:

    * Every key must be a path binary and every value a binary —
      anything else fails here, at construction, instead of deferring
      the crash to the first `stat`/`read`.
    * The literal `"/"` cannot be a file (root is always a directory).
    * No two paths can be in a strict path-segment-prefix relationship
      (e.g. `%{"/a" => "...", "/a/b" => "..."}` is rejected — `/a`
      cannot simultaneously be a regular file and a directory).

  Validation runs at construction so the resulting backend is internally
  consistent: `stat`, `readdir`, and `read_file` agree on every path.
  Without validation, externally-provided seeds (config files, DB dumps,
  LLM-generated inputs) could put the FS into a state that no sequence
  of writes could ever produce.

  ## Examples

      iex> mem = VFS.Memory.new()
      iex> mem.tree
      %{}

      iex> mem = VFS.Memory.new(%{"/a.txt" => "hi"})
      iex> Map.fetch!(mem.tree, "/a.txt")
      "hi"

      iex> VFS.Memory.new(%{"/a" => "f", "/a/b" => "c"})
      ** (ArgumentError) VFS.Memory seed has conflicting paths: "/a" is a file but "/a/b" places a child under it. A path cannot be both a file and a directory.
  """
  @spec new(%{optional(String.t()) => binary}) :: t()
  def new(initial \\ %{}) when is_map(initial) do
    normalized =
      for {path, content} <- initial, into: %{} do
        validate_entry!(path, content)
        {VFS.Path.normalize(path), content}
      end

    :ok = validate_seed!(normalized)

    now = DateTime.utc_now()

    Enum.reduce(normalized, %__MODULE__{children: %{}}, fn {path, content}, mem ->
      %{
        mem
        | tree: Map.put(mem.tree, path, content),
          mtimes: Map.put(mem.mtimes, path, now),
          children: __link__(mem.children, path)
      }
    end)
  end

  # ── directory index ──
  #
  # Invariant: `children` has a key for a directory iff it has entries,
  # and every file, explicit directory and key other than "/" is named in
  # its parent's set. `__link__/2` and the impl's `unlink/3` both rely on it
  # to stop climbing at the first ancestor that needs no change, which
  # keeps them O(depth) instead of O(files).

  @doc false
  @spec __link__(index(), VFS.Path.t()) :: index()
  def __link__(children, "/"), do: children

  def __link__(children, path) do
    parent = VFS.Path.dirname(path)
    name = VFS.Path.basename(path)

    case children do
      %{^parent => names} ->
        %{children | parent => Map.put(names, name, [])}

      _ ->
        children |> Map.put(parent, %{name => []}) |> __link__(parent)
    end
  end

  # Seeds come from external sources (config files, DB dumps,
  # LLM-generated tool calls); a non-binary key or value must fail here
  # with a clear message, not as a FunctionClauseError at first read.
  defp validate_entry!(path, _content) when not is_binary(path) do
    raise ArgumentError,
          "VFS.Memory seed keys must be path binaries, got: #{inspect(path)}"
  end

  defp validate_entry!(path, content) when not is_binary(content) do
    raise ArgumentError,
          "VFS.Memory seed value for #{inspect(path)} must be a binary, " <>
            "got: #{inspect(content)}"
  end

  defp validate_entry!(_path, _content), do: :ok

  # Reject seeds that would produce contradictory state.
  #
  # 1. Root key as a file: `/` is always a directory.
  # 2. File / descendant collision: if path A is a file and path B is
  #    under A (i.e. starts with `A/`), A is simultaneously a file and
  #    a directory, which `stat` and `readdir` cannot agree on.
  defp validate_seed!(normalized) do
    if Map.has_key?(normalized, "/") do
      raise ArgumentError,
            "VFS.Memory seed cannot contain \"/\" as a file — root is always a directory."
    end

    # Climbing each path's ancestors is O(paths * depth); comparing every
    # pair of paths was quadratic in the seed size.
    Enum.each(normalized, fn {child, _} ->
      if parent = file_above(normalized, VFS.Path.dirname(child)) do
        raise ArgumentError,
              "VFS.Memory seed has conflicting paths: #{inspect(parent)} is a file but " <>
                "#{inspect(child)} places a child under it. A path cannot be both a file " <>
                "and a directory."
      end
    end)

    :ok
  end

  defp file_above(_files, "/"), do: nil

  defp file_above(files, path) do
    if Map.has_key?(files, path), do: path, else: file_above(files, VFS.Path.dirname(path))
  end
end

defimpl VFS.Mountable, for: VFS.Memory do
  use VFS.Skeleton

  alias VFS.Error
  alias VFS.Memory
  alias VFS.Stat

  @epoch DateTime.from_unix!(0)

  def exists?(%Memory{} = mem, path) do
    mem = indexed(mem)
    p = VFS.Path.normalize(path)
    {Map.has_key?(mem.tree, p) or directory?(mem, p), mem}
  end

  def stat(%Memory{} = mem, path) do
    mem = indexed(mem)
    p = VFS.Path.normalize(path)

    cond do
      Map.has_key?(mem.tree, p) ->
        content = Map.fetch!(mem.tree, p)

        {:ok,
         %Stat{
           type: :regular,
           size: byte_size(content),
           mtime: Map.get(mem.mtimes, p, @epoch)
         }, mem}

      directory?(mem, p) ->
        {:ok, %Stat{type: :directory, size: 0, mtime: Map.get(mem.mtimes, p, @epoch)}, mem}

      true ->
        {:error, Error.new(:enoent, path: p)}
    end
  end

  def readdir(%Memory{} = mem, path) do
    mem = indexed(mem)
    p = VFS.Path.normalize(path)

    cond do
      directory?(mem, p) ->
        {:ok, mem.children |> Map.get(p, %{}) |> Map.keys() |> Enum.sort(), mem}

      Map.has_key?(mem.tree, p) ->
        {:error, Error.new(:enotdir, path: p)}

      true ->
        {:error, Error.new(:enoent, path: p)}
    end
  end

  def stream_read(%Memory{} = mem, path, opts) do
    mem = indexed(mem)
    p = VFS.Path.normalize(path)

    case Map.fetch(mem.tree, p) do
      {:ok, content} ->
        case VFS.StreamOptions.apply(content, opts) do
          {:ok, stream} -> {:ok, stream, mem}
          {:error, reason} -> {:error, Error.new(reason, path: p)}
        end

      :error ->
        if directory?(mem, p),
          do: {:error, Error.new(:eisdir, path: p)},
          else: {:error, Error.new(:enoent, path: p)}
    end
  end

  def write_file(%Memory{} = mem, path, content, _opts) when is_binary(content) do
    mem = indexed(mem)
    p = VFS.Path.normalize(path)

    cond do
      directory?(mem, p) ->
        {:error, Error.new(:eisdir, path: p)}

      ancestor_is_file?(mem, p) ->
        {:error, Error.new(:enotdir, path: p)}

      true ->
        now = DateTime.utc_now()

        {:ok,
         %{
           mem
           | tree: Map.put(mem.tree, p, content),
             mtimes: Map.put(mem.mtimes, p, now),
             children: Memory.__link__(mem.children, p)
         }}
    end
  end

  def mkdir(%Memory{} = mem, path, opts) do
    mem = indexed(mem)
    p = VFS.Path.normalize(path)
    parents? = Keyword.get(opts, :parents, false)

    cond do
      Map.has_key?(mem.tree, p) ->
        {:error, Error.new(:eexist, path: p)}

      # Covers root, explicit dirs, AND implicit dirs (ancestors of
      # existing files) — :eexist means "exists", however it came to be.
      # With parents: true an existing directory is mkdir -p's success
      # no-op, so repeated calls converge.
      directory?(mem, p) ->
        if parents?,
          do: {:ok, mem},
          else: {:error, Error.new(:eexist, path: p)}

      ancestor_is_file?(mem, p) ->
        {:error, Error.new(:enotdir, path: p)}

      parents? ->
        {:ok, mkdir_p(mem, p)}

      not directory?(mem, VFS.Path.dirname(p)) ->
        {:error, Error.new(:enoent, path: p)}

      true ->
        {:ok, put_dir(mem, p)}
    end
  end

  def rm(%Memory{} = mem, path, opts) do
    mem = indexed(mem)
    p = VFS.Path.normalize(path)
    recursive? = Keyword.get(opts, :recursive, false)

    cond do
      Map.has_key?(mem.tree, p) ->
        {:ok,
         %{
           mem
           | tree: Map.delete(mem.tree, p),
             mtimes: Map.delete(mem.mtimes, p),
             children: unlink(mem.children, mem.dirs, p)
         }}

      directory?(mem, p) and p != "/" ->
        if recursive?,
          do: {:ok, rm_recursive(mem, p)},
          else: {:error, Error.new(:eisdir, path: p)}

      p == "/" ->
        if recursive?,
          do: {:ok, %Memory{children: %{}}},
          else: {:error, Error.new(:eisdir, path: p)}

      true ->
        {:error, Error.new(:enoent, path: p)}
    end
  end

  def capabilities(_), do: MapSet.new([:read, :write, :mkdir])

  # ── helpers ──

  defp directory?(_mem, "/"), do: true

  # Implicit directories are exactly the keys of the index; an explicit
  # one may be empty, and then only `dirs` knows it.
  defp directory?(%Memory{dirs: dirs, children: children}, path) do
    is_map_key(children, path) or MapSet.member?(dirs, path)
  end

  # A struct written by hand has no index yet (`children: nil`); build it
  # once here and thread it back like any other state.
  defp indexed(%Memory{children: nil} = mem) do
    from_files = Enum.reduce(mem.tree, %{}, fn {path, _}, acc -> Memory.__link__(acc, path) end)
    %{mem | children: Enum.reduce(mem.dirs, from_files, &Memory.__link__(&2, &1))}
  end

  defp indexed(%Memory{} = mem), do: mem

  # Takes `path` out of the index, with every implicit ancestor it leaves
  # empty. Relies on the invariant documented in `VFS.Memory`.
  defp unlink(children, _dirs, "/"), do: children

  defp unlink(children, dirs, path) do
    parent = VFS.Path.dirname(path)
    names = children |> Map.get(parent, %{}) |> Map.delete(VFS.Path.basename(path))

    cond do
      map_size(names) > 0 -> Map.put(children, parent, names)
      # An explicit directory outlives its last entry, so its own link stays.
      MapSet.member?(dirs, parent) -> Map.delete(children, parent)
      true -> children |> Map.delete(parent) |> unlink(dirs, parent)
    end
  end

  defp ancestor_is_file?(%Memory{tree: tree}, path) do
    path |> ancestors() |> Enum.any?(&Map.has_key?(tree, &1))
  end

  defp ancestors("/"), do: []

  defp ancestors(path) do
    parent = VFS.Path.dirname(path)
    [parent | ancestors(parent)]
  end

  defp put_dir(mem, path) do
    now = DateTime.utc_now()

    %{
      mem
      | dirs: MapSet.put(mem.dirs, path),
        mtimes: Map.put(mem.mtimes, path, now),
        children: Memory.__link__(mem.children, path)
    }
  end

  defp mkdir_p(mem, "/"), do: mem

  defp mkdir_p(mem, path) do
    parent = VFS.Path.dirname(path)
    mem = mkdir_p(mem, parent)

    # `directory?/2` already covers MapSet membership; the redundant
    # check was kept earlier for "obvious correctness" — removing it
    # to keep the test suite tight (mutation testing flagged the OR).
    if directory?(mem, path), do: mem, else: put_dir(mem, path)
  end

  defp rm_recursive(%Memory{} = mem, path) do
    prefix = path <> "/"
    dirs = drop_prefixed_set(mem.dirs, path, prefix)

    %{
      mem
      | tree: drop_prefixed(mem.tree, path, prefix),
        dirs: dirs,
        mtimes: drop_prefixed(mem.mtimes, path, prefix),
        children: mem.children |> drop_prefixed(path, prefix) |> unlink(dirs, path)
    }
  end

  defp drop_prefixed(map, exact, prefix) do
    Map.reject(map, fn {k, _} -> k == exact or String.starts_with?(k, prefix) end)
  end

  defp drop_prefixed_set(set, exact, prefix) do
    set
    |> MapSet.to_list()
    |> Enum.reject(fn k -> k == exact or String.starts_with?(k, prefix) end)
    |> MapSet.new()
  end

  # Stream-option handling (chunk_size, byte_range, line_range) lives
  # in `VFS.StreamOptions`. Every backend whose stream_read returns
  # bytes uses the same helper.
end
