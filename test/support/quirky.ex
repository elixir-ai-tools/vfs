defmodule VFS.Test.Quirky do
  @moduledoc false
  # A flat, read-only backend (files directly under `/`) whose answers
  # are legal-but-awkward in ways a consumer must survive:
  #
  #   * `:files`   — `%{"/name" => chunks}`: `stream_read/3` emits the
  #     chunks exactly as given, so they may be iodata rather than
  #     binaries, or one very large chunk.
  #   * `:size`    — what `stat/2` reports as a file's size. `:accurate`
  #     (default) is the real byte count; anything else is reported as
  #     is (0 for "under-reports", `nil` for "unknown").
  #   * `:listing` — the names `readdir("/")` returns. Defaults to the
  #     sorted file names; set it to list a name twice.
  #   * `:ranges`  — when true, `stream_read/3` honours `:byte_range`
  #     (and the other documented options) as the conformance suite
  #     requires; when false it ignores its options.
  #
  # Every `stream_read/3` sends `{:stream_read, path, opts}` to the
  # calling process, so a test can see what was asked for even when the
  # call as a whole fails and no impl is returned.

  @type t :: %__MODULE__{
          files: %{VFS.Path.t() => [iodata]},
          size: :accurate | term,
          listing: [String.t()] | nil,
          ranges: boolean
        }
  defstruct files: %{}, size: :accurate, listing: nil, ranges: false

  @spec new(%{optional(String.t()) => [iodata]}, keyword) :: t()
  def new(files, opts \\ []) when is_map(files) do
    struct!(%__MODULE__{files: files}, opts)
  end
end

defimpl VFS.Mountable, for: VFS.Test.Quirky do
  use VFS.Skeleton

  alias VFS.Error
  alias VFS.Stat
  alias VFS.Test.Quirky

  @epoch DateTime.from_unix!(0)

  def exists?(%Quirky{files: files} = q, path), do: {path == "/" or is_map_key(files, path), q}

  def stat(%Quirky{} = q, "/"), do: {:ok, %Stat{type: :directory, size: 0, mtime: @epoch}, q}

  def stat(%Quirky{files: files, size: size} = q, path) do
    case files do
      %{^path => chunks} ->
        size = if size == :accurate, do: IO.iodata_length(chunks), else: size
        {:ok, %Stat{type: :regular, size: size, mtime: @epoch}, q}

      _ ->
        {:error, Error.new(:enoent, path: path)}
    end
  end

  def readdir(%Quirky{files: files, listing: listing} = q, "/") do
    names = listing || files |> Map.keys() |> Enum.map(&String.trim_leading(&1, "/")) |> Enum.sort()
    {:ok, names, q}
  end

  def readdir(_q, path), do: {:error, Error.new(:enotdir, path: path)}

  def stream_read(%Quirky{files: files, ranges: ranges} = q, path, opts) do
    send(self(), {:stream_read, path, opts})

    case files do
      %{^path => chunks} when ranges ->
        {:ok, stream} = VFS.StreamOptions.apply(IO.iodata_to_binary(chunks), opts)
        {:ok, stream, q}

      %{^path => chunks} ->
        {:ok, chunks, q}

      _ ->
        {:error, Error.new(:enoent, path: path)}
    end
  end

  def write_file(_, path, _, _), do: {:error, Error.new(:erofs, path: path)}
  def mkdir(_, path, _), do: {:error, Error.new(:erofs, path: path)}
  def rm(_, path, _), do: {:error, Error.new(:erofs, path: path)}

  def capabilities(_), do: MapSet.new([:read])
end
