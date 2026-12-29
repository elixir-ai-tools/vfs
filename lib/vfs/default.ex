defmodule VFS.Default do
  @moduledoc """
  Fallback implementations of `VFS.Mountable` ops, composed from the
  required primitives. Used by `VFS.Skeleton` to fill in defaults for
  backends that don't override.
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
  `:path` set to the path that could not be listed or stat'ed. A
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

  # The walker's own path replaces whatever the backend put in the
  # error: it is the path the caller can act on.
  defp skipped(%VFS.Error{} = err, path, %{strict: true}) do
    [{:error, VFS.Error.put_path(err, path)}]
  end

  defp skipped(_reason, _path, %{strict: false}), do: []

  defp depth_ok?(_depth, :infinity), do: true
  defp depth_ok?(depth, max) when is_integer(max), do: depth < max
end
