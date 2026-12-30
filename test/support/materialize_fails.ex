defmodule VFS.Test.MaterializeFails do
  @moduledoc false
  # Test backend whose `materialize/2` returns `{:error, %VFS.Error{kind: :eio}}`.
  # Used to verify that `VFS`'s mount-table `materialize` halts and propagates
  # the first error. `new/1` takes the `:path` (and optionally a custom
  # `:message`) that error carries, in the backend's own namespace.

  defstruct opts: []
  @type t :: %__MODULE__{opts: keyword}

  @spec new(keyword) :: t()
  def new(opts \\ []), do: %__MODULE__{opts: opts}
end

defimpl VFS.Mountable, for: VFS.Test.MaterializeFails do
  use VFS.Skeleton

  alias VFS.Error

  def exists?(b, _), do: {false, b}
  def stat(_, path), do: {:error, Error.new(:enoent, path: path)}
  def readdir(_, path), do: {:error, Error.new(:enoent, path: path)}
  def stream_read(_, path, _), do: {:error, Error.new(:enoent, path: path)}
  def write_file(_, path, _, _), do: {:error, Error.new(:erofs, path: path)}
  def mkdir(_, path, _), do: {:error, Error.new(:erofs, path: path)}
  def rm(_, path, _), do: {:error, Error.new(:erofs, path: path)}
  def materialize(%{opts: opts}, _), do: {:error, Error.new(:eio, opts)}
  def capabilities(_), do: MapSet.new([:read, :lazy])
end
