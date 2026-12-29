defmodule VFS.Test.DirsOnly do
  @moduledoc false
  # An infinitely deep tree with no files at all: every path is a
  # directory whose only child is the directory `d`. A walk over it
  # visits `/`, `/d`, `/d/d`, ... forever and never meets a regular
  # file, so a bound that counts files or bytes never fires. Used to
  # prove that `:max_entries` bounds the traversal itself.

  defstruct []
  @type t :: %__MODULE__{}

  @spec new() :: t()
  def new, do: %__MODULE__{}
end

defimpl VFS.Mountable, for: VFS.Test.DirsOnly do
  use VFS.Skeleton

  alias VFS.Error
  alias VFS.Stat

  @epoch DateTime.from_unix!(0)

  def exists?(b, _path), do: {true, b}
  def stat(b, _path), do: {:ok, %Stat{type: :directory, size: 0, mtime: @epoch}, b}
  def readdir(b, _path), do: {:ok, ["d"], b}
  def stream_read(_b, path, _opts), do: {:error, Error.new(:eisdir, path: path)}

  def write_file(_, path, _, _), do: {:error, Error.new(:erofs, path: path)}
  def mkdir(_, path, _), do: {:error, Error.new(:erofs, path: path)}
  def rm(_, path, _), do: {:error, Error.new(:erofs, path: path)}

  def capabilities(_), do: MapSet.new([:read])
end
