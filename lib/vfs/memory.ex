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

  Build values with `new/1` and change them through the protocol. Editing
  `tree` or `dirs` of a struct that already has an index is undefined: the
  stale `children` no longer matches them, so `exists?/2`, `stat/2`,
  `readdir/2` and `walk/3` give answers that contradict each other.

  The index has one entry per directory, so a single path of depth D adds
  up to D entries. Their keys are sub-binaries of the path itself, so the
  bytes are shared, not copied once per ancestor. The other side of that
  sharing: a directory's key can keep the path binary of the file that
  created it referenced (the path, not the file's content) until that
  directory itself is removed, even after the file is gone. Each key is
  still a directory's full path, and a map lookup hashes the whole key, so
  writing or removing one path of depth D and length L hashes O(D × L)
  bytes: about
  15 ms for an 8 KB path 4,000 levels deep, and 16 times that for a path
  four times as deep. Nothing here limits path length; a consumer that
  accepts paths from untrusted input should.

  ## Appending

  `append_file/3` is implemented natively: the stored binary is extended
  with `<>`, and the VM appends in place when the binary has spare
  capacity at its end, which a binary built by appending does. A run of
  appends to one file therefore costs work in proportion to the bytes
  appended, whatever the size of the file: about 1 µs per 100-byte
  append, measured from 100 KB up to 6 MB.

  **That is true only while nothing reads the whole file between the
  appends.** A read that goes through the file's bytes takes away the
  VM's permission to extend the binary in place, and the next append
  copies the whole file once before it is cheap again. Measured per
  append when every append is preceded by `VFS.read_file/2`: about 60 µs
  for a 1 MB file, 370 µs at 6 MB, 1.7 ms at 24 MB. `VFS.contents/2`
  and a `stream_read/3` with `:line_range` measured the same or worse;
  `stat/2` and a `stream_read/3` with only `:byte_range` did not have
  this effect. So "append a line, then read the log back" still costs the
  size of the log on every round, and is quadratic over a run; the
  append itself is no longer what makes it so. To follow a growing file
  cheaply, read the new part with `:byte_range` from the last size seen
  (`stat/2` gives it).

  The same applies to the first append after `write_file/4` or `new/1`
  stored a binary that was not built by appending: it is copied once.

  ### Structs without an index

  A struct written by hand (`%VFS.Memory{tree: ...}`, where `children` is
  `nil`) has no index yet. Neither does a value created by 0.1.0 — one
  persisted with `:erlang.term_to_binary/1`, or held across a hot code
  upgrade — which has no `:children` key at all. Both are safe to use:
  the first operation builds the index from `tree` and `dirs`, which costs
  work proportional to everything the struct holds, and returns the indexed
  struct like any other threaded state (reads included). `walk/3` builds it
  once for the whole walk. An operation that fails returns no struct, so
  the index it built is lost. With a struct written by hand or loaded from
  storage, call `VFS.materialize/2` once and keep the result: it returns
  the struct with the same directory index `new/1` builds for those
  files, also for a mount inside a mount table. Nothing else in the
  struct changes. On a struct that has an index it returns the struct as
  it is: it does not repair an index that is present but wrong
  (`children: %{}` over a non-empty `tree`, or a stale one).

  **Keep the returned struct.** A caller who discards it and keeps calling
  with the unindexed one pays the full rebuild on every call: 200 reads on
  a hand-built struct of 50,000 files take seconds, not microseconds. Use
  `new/1` or `VFS.materialize/2`, or thread the state back as every
  `VFS.Mountable` op expects.

  Only `tree`, `dirs` and `mtimes` as `new/1` and the protocol would have
  produced them are supported. Behaviour is undefined for a hand-built
  struct in a state `new/1` rejects: a key in `tree` or `dirs` that is not
  a normalized absolute path (empty, relative, with a trailing slash, with
  `//`, `.` or `..`), or a path that is both a file and an ancestor of
  another. Operations on such a struct still return (keys that are not
  normalized absolute paths are left out of the index), but what they
  return is not specified.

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
  # `dirs`. A value created by 0.1.0 has no `:children` key at all, so
  # nothing may assume the key is present before `indexed/1` has run.
  defstruct tree: %{}, dirs: MapSet.new(), mtimes: %{}, children: nil

  @doc """
  Build a fresh in-memory FS, optionally seeded with files.

  Raises `ArgumentError` if the seed is malformed:

    * The seed must be a plain map. A list of `{path, contents}` pairs,
      a keyword list, `nil`, or a struct is rejected — convert a list of
      pairs with `Map.new/1` first. An existing backend is a struct, so
      `VFS.Memory.new(VFS.Memory.new())` raises too.
    * Every key must be a path binary and every value a binary —
      anything else fails here, at construction, instead of deferring
      the crash to the first `stat`/`read`.
    * Every path must be absolute (start with `/`). The message shows
      the offending path.
    * The literal `"/"` cannot be a file (root is always a directory).
    * No two paths can be in a strict path-segment-prefix relationship
      (e.g. `%{"/a" => "...", "/a/b" => "..."}` is rejected — `/a`
      cannot simultaneously be a regular file and a directory).
    * No two keys can normalize to the same path (e.g.
      `%{"/a" => "...", "/a/" => "..."}` is rejected, as are `"//a"`,
      `"/./a"` and `"/x/../a"` next to `"/a"`). A map has no order, so
      there is no first or last key to prefer; the seed is rejected
      even when the two values are equal. The message shows two keys
      and the path they share.

  When a seed has several bad entries or several conflicts, which one
  is reported is unspecified, with two exceptions:

    * A seed in which any key normalizes to `"/"` and every key and
      value is otherwise well-formed gets the root message, even when
      two of its keys collide (on the root or elsewhere).
    * Among colliding keys the choice does not depend on map order: the
      path reported is the smallest (in term order) that more than one
      key normalizes to, and the two keys shown are the two smallest
      for that path. Two keys too long to print in full are followed by
      their byte sizes and the byte offset at which they first differ.

  The messages never include file contents: nothing of a seed value is
  printed, only its shape (`a list of length 3`, `a plain map of size
  2`, `an atom`, `a binary of byte_size 12`). What is printed:

    * seed paths, each in at most 300 bytes (an ASCII path is cut at
      100 characters);
    * an atom used as a seed key, or given as the whole argument;
    * the module name of a struct.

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
      ** (ArgumentError) VFS.Memory.new/1 seed has conflicting paths: "/a" is a file but "/a/b" places a child under it. A path cannot be both a file and a directory.

      iex> VFS.Memory.new(%{"/a" => "1", "/a/" => "2"})
      ** (ArgumentError) VFS.Memory.new/1 seed has colliding paths: "/a" and "/a/" both normalize to "/a". Each file needs exactly one seed key.

      iex> VFS.Memory.new([{"/a.txt", "hi"}])
      ** (ArgumentError) VFS.Memory.new/1 expects a map of absolute paths to binary contents, e.g. %{"/notes.txt" => "hello"}, got: a list of length 1 whose elements look like {path, contents} pairs. Convert a list of {path, contents} pairs with Map.new/1.

      iex> VFS.Memory.new(%{"notes.txt" => "hi"})
      ** (ArgumentError) VFS.Memory.new/1 seed paths must be absolute (start with `/`), got: "notes.txt"
  """
  @spec new(%{optional(String.t()) => binary}) :: t()
  def new(initial \\ %{})

  # A struct is a map underneath but never a seed: a Range would
  # enumerate to zero `{path, contents}` pairs and silently build an
  # empty backend.
  def new(initial) when is_map(initial) and not is_struct(initial) do
    normalized =
      for {path, content} <- initial, into: %{} do
        validate_entry!(path, content)
        {VFS.Path.normalize(path), content}
      end

    # Before the collision check: two keys for the root are told that
    # the root cannot be a file, not to keep one of them.
    if is_map_key(normalized, "/") do
      raise ArgumentError,
            "VFS.Memory.new/1 seed cannot contain \"/\" as a file — root is always a directory."
    end

    # `into: %{}` kept one of any two keys for the same path, whichever
    # the map yielded last. A smaller map is the only trace that leaves,
    # and comparing sizes costs an accepted seed nothing per file.
    if map_size(normalized) != map_size(initial) do
      raise ArgumentError, collision_message(initial)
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

  # No hint for an improper list (Map.new/1 could not convert it
  # either) or an empty one (it has no pairs to convert).
  def new([_ | _] = other) do
    hint =
      if List.improper?(other),
        do: "",
        else: ". Convert a list of {path, contents} pairs with Map.new/1."

    raise ArgumentError, expected_map_message(other) <> hint
  end

  def new(other), do: raise(ArgumentError, expected_map_message(other))

  # Every message below goes through `VFS.__describe__/2` (shape only)
  # or `VFS.__show__/1` (paths, hard-capped): seed values are file
  # contents and must never be echoed into an error message.
  defp expected_map_message(given) do
    "VFS.Memory.new/1 expects a map of absolute paths to binary contents, " <>
      "e.g. %{\"/notes.txt\" => \"hello\"}, got: #{VFS.__describe__(given, :argument)}"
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
    {parent, name} = __split__(path)

    case children do
      %{^parent => names} ->
        %{children | parent => Map.put(names, name, [])}

      _ ->
        children |> Map.put(parent, %{name => []}) |> __link__(parent)
    end
  end

  # `{VFS.Path.dirname(path), VFS.Path.basename(path)}` for a normalized
  # path, without splitting and re-joining it. Climbing a path's ancestors
  # with `dirname/1` costs O(depth) per step, so O(depth^2) for one path,
  # and allocates a fresh binary per ancestor. This scans back to the last
  # "/" (never part of a multi-byte UTF-8 sequence) and returns
  # sub-binaries that share the path's bytes.
  @doc false
  @spec __split__(VFS.Path.t()) :: {VFS.Path.t(), String.t()}
  def __split__(path), do: split_at(path, byte_size(path) - 1)

  defp split_at(path, 0), do: {"/", binary_part(path, 1, byte_size(path) - 1)}

  defp split_at(path, at) do
    case :binary.at(path, at) do
      ?/ -> {binary_part(path, 0, at), binary_part(path, at + 1, byte_size(path) - at - 1)}
      _ -> split_at(path, at - 1)
    end
  end

  # Seeds come from external sources (config files, DB dumps,
  # LLM-generated tool calls); a non-binary key or value must fail here
  # with a clear message, not as a FunctionClauseError at first read.
  defp validate_entry!(path, _content) when not is_binary(path) do
    raise ArgumentError,
          "VFS.Memory.new/1 seed keys must be path binaries, got: #{VFS.__describe__(path, :key)}"
  end

  defp validate_entry!(path, content) when not is_binary(content) do
    raise ArgumentError,
          "VFS.Memory.new/1 seed value for #{VFS.__show__(path)} must be a binary, " <>
            "got: #{VFS.__describe__(content, :contents)}"
  end

  defp validate_entry!("/" <> _, _content), do: :ok

  defp validate_entry!(path, _content) do
    raise ArgumentError,
          "VFS.Memory.new/1 seed paths must be absolute (start with `/`), got: #{VFS.__show__(path)}"
  end

  # Runs only for a rejected seed, whose keys have all been validated.
  # A map of more than 32 keys iterates in hash order, so the group is
  # chosen by its path and its keys are sorted: the message is a
  # function of the seed's keys alone. Only that one group is sorted.
  defp collision_message(seed) do
    groups = seed |> Map.keys() |> Enum.group_by(&VFS.Path.normalize/1)
    file = Enum.min(for {file, [_, _ | _]} <- groups, do: file)
    [first, second | _] = groups |> Map.fetch!(file) |> Enum.sort()

    "VFS.Memory.new/1 seed has colliding paths: #{collision(first, second)} both " <>
      "normalize to #{VFS.__show__(file)}. Each file needs exactly one seed key."
  end

  # Two long keys truncate to the same text, and can be the same length
  # too. When they would print identically, add their lengths and the
  # offset where they part: bounded, and still no byte of either key
  # beyond what `__show__/1` prints.
  defp collision(first, second) do
    shown_first = VFS.__show__(first)

    case VFS.__show__(second) do
      ^shown_first ->
        "#{shown_first} (#{byte_size(first)} bytes) and " <>
          "#{shown_first} (#{byte_size(second)} bytes), which differ from byte offset " <>
          "#{:binary.longest_common_prefix([first, second])},"

      shown_second ->
        "#{shown_first} and #{shown_second}"
    end
  end

  # Reject seeds that would produce contradictory state: if path A is a
  # file and path B is under A (i.e. starts with `A/`), A is
  # simultaneously a file and a directory, which `stat` and `readdir`
  # cannot agree on. (Root as a file is refused in `new/1`, ahead of
  # the collision check.)
  defp validate_seed!(normalized) do
    # Climbing each path's ancestors is O(paths * depth); comparing every
    # pair of paths was quadratic in the seed size.
    Enum.each(normalized, fn {child, _} ->
      if parent = file_above(normalized, parent(child)) do
        raise ArgumentError,
              "VFS.Memory.new/1 seed has conflicting paths: #{conflict(parent, child)} " <>
                "places a child under it. A path cannot be both a file and a directory."
      end
    end)

    :ok
  end

  # A child starts with its parent, so two long paths truncate to the
  # same text. When they would print identically, tell them apart by
  # length and by the child's last segment instead.
  defp conflict(parent, child) do
    shown_parent = VFS.__show__(parent)

    case VFS.__show__(child) do
      ^shown_parent ->
        {_dir, name} = __split__(child)

        "#{shown_parent} (#{byte_size(parent)} bytes) is a file but a path of " <>
          "#{byte_size(child)} bytes under it, ending in #{VFS.__show__(name)},"

      shown_child ->
        "#{shown_parent} is a file but #{shown_child}"
    end
  end

  defp file_above(_files, "/"), do: nil

  defp file_above(files, path) do
    if Map.has_key?(files, path), do: path, else: file_above(files, parent(path))
  end

  defp parent(path), do: path |> __split__() |> elem(0)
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
    store(mem, path, fn _old -> content end)
  end

  # Native: the old content is extended, not read out and written back.
  # `old <> content` reuses the spare capacity the VM leaves at the end of
  # a binary built by appending, so a run of appends copies each byte a
  # bounded number of times. See "Appending" in the moduledoc for when
  # the VM has to copy the whole file instead.
  def append_file(%Memory{} = mem, path, content) when is_binary(content) do
    store(mem, path, fn old -> old <> content end)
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

      not directory?(mem, parent(p)) ->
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

  # `VFS.Default.walk/3` does not thread the impl between steps (see the
  # cache-eviction caveat in `VFS.Mountable`), so an unindexed struct would
  # rebuild its index at every `stat` and `readdir`. Index once up front.
  def walk(%Memory{} = mem, root, opts), do: VFS.Default.walk(indexed(mem), root, opts)

  # Nothing to warm but the index: an error tuple carries no struct, so a
  # failing op cannot hand back the index it built, and this is the one
  # call that upgrades an unindexed struct whatever comes after it.
  def materialize(%Memory{} = mem, _opts), do: {:ok, indexed(mem)}

  def capabilities(_), do: MapSet.new([:read, :write, :mkdir])

  # ── helpers ──

  # The one place a file's content is set, for a write and an append
  # alike: `content` maps the old content ("" for a missing file) to the
  # new, and the parents, the mtime and the directory index follow.
  defp store(%Memory{} = mem, path, content) do
    mem = indexed(mem)
    p = VFS.Path.normalize(path)

    cond do
      directory?(mem, p) ->
        {:error, Error.new(:eisdir, path: p)}

      ancestor_is_file?(mem, p) ->
        {:error, Error.new(:enotdir, path: p)}

      true ->
        {:ok,
         %{
           mem
           | tree: Map.put(mem.tree, p, content.(Map.get(mem.tree, p, ""))),
             mtimes: Map.put(mem.mtimes, p, DateTime.utc_now()),
             children: Memory.__link__(mem.children, p)
         }}
    end
  end

  defp directory?(_mem, "/"), do: true

  # Implicit directories are exactly the keys of the index; an explicit
  # one may be empty, and then only `dirs` knows it.
  defp directory?(%Memory{dirs: dirs, children: children}, path) do
    is_map_key(children, path) or MapSet.member?(dirs, path)
  end

  # "Has an index" is the specific clause and the rebuild is the fallback:
  # a struct written by hand has `children: nil`, and one created by 0.1.0
  # has no `:children` key at all. Either way, build the index once here
  # and thread it back like any other state.
  defp indexed(%Memory{children: children} = mem) when is_map(children), do: mem

  defp indexed(%Memory{tree: tree, dirs: dirs} = mem) do
    from_files = Enum.reduce(tree, %{}, fn {path, _}, acc -> link_normalized(path, acc) end)
    # `Map.put/3`, not `%{mem | ...}`: the key may be absent.
    Map.put(mem, :children, Enum.reduce(dirs, from_files, &link_normalized(&1, &2)))
  end

  # Hand-built keys are unchecked. One that is not a normalized absolute
  # path ("", "a", "/a/", "/a//b") would put an empty name into the index
  # (or raise in `__split__/1`), and the default walk joins an empty name
  # back onto its own directory and never ends. Such keys are left out of
  # the index. Only this rebuild pays for the check; `new/1` and the
  # protocol ops only ever link normalized paths.
  defp link_normalized("/" <> _ = path, children) do
    if VFS.Path.normalize(path) == path, do: Memory.__link__(children, path), else: children
  end

  defp link_normalized(_relative, children), do: children

  # Takes `path` out of the index, with every implicit ancestor it leaves
  # empty. Relies on the invariant documented in `VFS.Memory`.
  defp unlink(children, _dirs, "/"), do: children

  defp unlink(children, dirs, path) do
    {parent, name} = Memory.__split__(path)
    names = children |> Map.get(parent, %{}) |> Map.delete(name)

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
    parent = parent(path)
    [parent | ancestors(parent)]
  end

  defp parent(path), do: path |> Memory.__split__() |> elem(0)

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
    mem = mkdir_p(mem, parent(path))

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
