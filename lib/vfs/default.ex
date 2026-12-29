defmodule VFS.Default do
  @moduledoc """
  Fallback implementations of `VFS.Mountable` ops, composed from the
  required primitives: `walk/3` and `append_file/3`. Used by
  `VFS.Skeleton` to fill in defaults for backends that don't override,
  and callable directly from a `defimpl` that does not use the skeleton.
  """

  @doc """
  Default `walk/3` — lazy, depth-first traversal composed from `stat/2` and
  `readdir/2`. Returns a `Stream` of `{path, %VFS.Stat{}}` tuples.

  Options:

    * `:max_depth`     — `:infinity` (default) or a non-neg integer
    * `:include_dirs`  — emit directory entries themselves (default `false`)
    * `:strict`        — report what cannot be listed instead of skipping
                         it (default `false`; see "Errors")

  ## Laziness contract

  The traversal is fully lazy: `Stream.take/2` halts as soon as the
  consumer has enough, and **the underlying `readdir/2` is consumed
  one entry at a time**. This means:

    * Unbounded directories work. A backend whose `readdir/2` returns
      a `Stream` of arbitrary length (e.g. a paginated S3 lister, a
      virtual `/integers/N` namespace) composes correctly with
      `walk |> Stream.take(N)` — only the first N entries' worth of
      directory work is performed.
    * Deep trees work. The traversal is recursive but each recursion
      produces a `Stream`, so an infinite-depth tree is bounded by
      what the consumer takes.

  ## Errors

  By default errors during traversal are silent: a directory whose
  `readdir/2` fails and an entry whose `stat/2` fails (the root
  included) are skipped, and the walk continues. What it yields is then
  what could be listed, which is not always what is there.

  With `strict: true` each of those is yielded as
  `{:error, %VFS.Error{}}`, in the place the skipped entries would have
  taken, and the walk still continues. The error is the backend's, with
  `:path` set to the path that could not be listed or stat'ed (a reason
  that is not a `%VFS.Error{}` is reported as `:eio` at that path). A
  directory that `:max_depth` keeps the walk out of is never read, so it
  is never reported. Any value other than `false` and `nil` is strict.

      iex> mem = VFS.Memory.new(%{"/a" => "1"})
      iex> [{:error, err}] = mem |> VFS.Default.walk("/nope", strict: true) |> Enum.to_list()
      iex> {err.kind, err.path}
      {:enoent, "/nope"}
      iex> mem |> VFS.Default.walk("/nope", []) |> Enum.to_list()
      []

  Cache state populated during enumeration does not escape — see the
  cache-eviction caveat in `VFS.Mountable`.
  """
  @spec walk(VFS.Mountable.t(), VFS.Mountable.path(), keyword) ::
          Enumerable.t({VFS.Mountable.path(), VFS.Stat.t()} | {:error, VFS.Error.t()})
  def walk(impl, root, opts) do
    walk_at(impl, root, 0, %{
      max_depth: Keyword.get(opts, :max_depth, :infinity),
      include_dirs: Keyword.get(opts, :include_dirs, false),
      strict: strict?(opts)
    })
  end

  @doc """
  Whether walk options ask for a strict walk: `:strict` is present and
  neither `false` nor `nil`. Read by truthiness because options arrive
  from tool calls, and guessing "lenient" for `strict: 1` would be the
  silent wrong answer. For a backend that implements `walk/3` itself.

  ## Examples

      iex> VFS.Default.strict?(strict: true)
      true
      iex> VFS.Default.strict?(max_depth: 2)
      false
  """
  @spec strict?(keyword) :: boolean
  def strict?(opts), do: Keyword.get(opts, :strict, false) not in [false, nil]

  # Recursive Stream-returning walk. Each call:
  #
  #   - For a regular file: returns a one-element list `[{path, stat}]`.
  #     Lists are Enumerables, so they compose with `Stream.flat_map`.
  #   - For a directory: returns a `Stream.concat` of (a) optional
  #     self-emission and (b) `Stream.flat_map` over the readdir output,
  #     calling `walk_at` recursively for each child.
  #   - For a depth cap: returns `[]`.
  #   - For a stat or readdir failure: `[]`, or the error when strict.
  #
  # Critically: `Stream.flat_map` is lazy. Each child is realized only
  # when the consumer demands the next item. That is what makes walk
  # compose with `Stream.take/2` over an unbounded readdir.
  defp walk_at(impl, path, depth, opts) do
    case VFS.Mountable.stat(impl, path) do
      {:ok, %VFS.Stat{type: :directory} = stat, _impl2} ->
        directory_stream(impl, path, depth, opts, stat)

      {:ok, stat, _impl2} ->
        [{path, stat}]

      {:error, reason} ->
        skipped(reason, path, opts)
    end
  end

  defp directory_stream(impl, path, depth, opts, stat) do
    self_emission = if opts.include_dirs, do: [{path, stat}], else: []

    if depth_ok?(depth, opts.max_depth) do
      case VFS.Mountable.readdir(impl, path) do
        {:ok, names, _impl} ->
          children =
            Stream.flat_map(names, fn name ->
              walk_at(impl, VFS.Path.join(path, name), depth + 1, opts)
            end)

          Stream.concat(self_emission, children)

        {:error, reason} ->
          # self_emission is at most one element; ++ is constant.
          # vfs:audit-ok
          self_emission ++ skipped(reason, path, opts)
      end
    else
      self_emission
    end
  end

  defp skipped(_reason, _path, %{strict: false}), do: []
  defp skipped(reason, path, %{strict: true}), do: [{:error, __walk_error__(reason, path)}]

  # The error a strict walk yields for `path`, from what `stat/2` or
  # `readdir/2` returned. The walker's own path replaces whatever the
  # backend put in the error: it is the path the caller can act on.
  #
  # A reason that is not a `%VFS.Error{}` breaks the protocol's
  # contract. The lenient walk has always skipped it; the strict one
  # must not turn it into a crash of a different class, so it is `:eio`.
  # The reason itself is not printed: it is a backend's term, and error
  # messages reach end users.
  #
  # Public and specced over `term` on purpose: as a `defp`, Dialyzer
  # infers from the protocol's specs that the reason is always a
  # `%VFS.Error{}` and rejects the second clause as unreachable.
  @doc false
  @spec __walk_error__(term, VFS.Mountable.path()) :: VFS.Error.t()
  def __walk_error__(%VFS.Error{} = err, path), do: VFS.Error.put_path(err, path)

  def __walk_error__(_not_an_error_struct, path) do
    VFS.Error.new(:eio,
      path: path,
      message: ":eio: the backend returned an error that is not a %VFS.Error{}"
    )
  end

  @doc """
  Default `append_file/3` — add `content` to the end of the file at
  `path`, composed from the impl's own `stream_read/3` and `write_file/4`.

  The whole file is read (a missing file counts as empty), and the old
  content followed by `content` is written back. The impl returned by the
  read is the one written to, so a lazy backend keeps what the read
  cached. The result and the errors are those of `write_file/4` at the
  same path.

  `VFS.Skeleton` uses this as the default. A `defimpl` that does not use
  the skeleton delegates to it in one line:

      def append_file(impl, path, content), do: VFS.Default.append_file(impl, path, content)

  ## Cost

  Every append reads and rewrites the whole file, so its cost is the size
  of the file, and `n` appends to one file cost on the order of `n²`
  bytes moved. The old content and the new whole exist at the same time,
  so one append needs about twice the file's size in memory at its peak
  (50 MB more for a 50 MB file). That is the price of working on any
  backend; a backend that can append in place overrides `append_file/3`.

  ## Not atomic

  The read and the write are two calls. For a backend that keeps its
  data in the struct you hold that cannot be observed. For one whose
  data lives outside it (a database, a remote store), a change another
  writer makes to the file between the two is overwritten.

  ## A backend that does not write

  A backend without `:write` in `capabilities/1` is refused with
  `:erofs` before anything is read, so that a lazy read-only backend is
  not made to fetch a file for an append that cannot succeed. The
  capability set is taken at its word: a backend that omits `:write`
  yet accepts some writes (a wrapper around a mount table with a
  read-only mount in it, whose capabilities are the intersection), or
  one that refuses writes with a kind other than `:erofs`, must
  implement `append_file/3` itself.

  ## Errors

  A read error other than `:enoent` (`:eisdir` for a directory, `:eio`)
  is returned and nothing is written. A `path` that is not absolute
  raises `ArgumentError`.

  ## Examples

      iex> fs = VFS.Memory.new(%{"/log" => "one\\n"})
      iex> {:ok, fs} = VFS.Default.append_file(fs, "/log", "two\\n")
      iex> {:ok, fs} = VFS.Default.append_file(fs, "/new", "first\\n")
      iex> {:ok, "one\\ntwo\\n", fs} = VFS.read_file(fs, "/log")
      iex> {:ok, "first\\n", _fs} = VFS.read_file(fs, "/new")
      iex> :ok
      :ok
  """
  @spec append_file(VFS.Mountable.t(), VFS.Mountable.path(), binary) ::
          {:ok, VFS.Mountable.t()} | {:error, VFS.Error.t()}
  def append_file(impl, path, content) when is_binary(content) do
    p = VFS.Path.normalize(path)

    if :write in VFS.Mountable.capabilities(impl) do
      case VFS.Mountable.stream_read(impl, p, []) do
        {:ok, stream, impl} ->
          whole = IO.iodata_to_binary([Enum.to_list(stream), content])
          VFS.Mountable.write_file(impl, p, whole, [])

        {:error, %VFS.Error{kind: :enoent}} ->
          VFS.Mountable.write_file(impl, p, content, [])

        {:error, %VFS.Error{}} = error ->
          error
      end
    else
      {:error, VFS.Error.new(:erofs, path: p)}
    end
  end

  defp depth_ok?(_depth, :infinity), do: true
  defp depth_ok?(depth, max) when is_integer(max), do: depth < max
end
