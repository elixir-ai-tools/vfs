defmodule VFS.Test.EndlessEmptyFiles do
  @moduledoc false
  # A root directory whose `readdir/2` is an infinite stream of names,
  # each a zero-byte regular file. Reading them never adds a byte, so
  # `:max_bytes` alone never fires while the result map grows without
  # limit. `:max_files` and `:max_entries` both stop it.

  defstruct []
  @type t :: %__MODULE__{}

  @spec new() :: t()
  def new, do: %__MODULE__{}
end

defimpl VFS.Mountable, for: VFS.Test.EndlessEmptyFiles do
  use VFS.Skeleton

  alias VFS.Error
  alias VFS.Stat

  @epoch DateTime.from_unix!(0)

  def exists?(b, _path), do: {true, b}

  def stat(b, "/"), do: {:ok, %Stat{type: :directory, size: 0, mtime: @epoch}, b}
  def stat(b, _path), do: {:ok, %Stat{type: :regular, size: 0, mtime: @epoch}, b}

  def readdir(b, "/") do
    {:ok, Stream.iterate(0, &(&1 + 1)) |> Stream.map(&Integer.to_string/1), b}
  end

  def readdir(_b, path), do: {:error, Error.new(:enotdir, path: path)}

  def stream_read(_b, "/", _opts), do: {:error, Error.new(:eisdir, path: "/")}
  def stream_read(b, _path, _opts), do: {:ok, [], b}

  def write_file(_, path, _, _), do: {:error, Error.new(:erofs, path: path)}
  def mkdir(_, path, _), do: {:error, Error.new(:erofs, path: path)}
  def rm(_, path, _), do: {:error, Error.new(:erofs, path: path)}

  def capabilities(_), do: MapSet.new([:read])
end
