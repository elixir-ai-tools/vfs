defmodule VFS.Test.CannedWalk do
  @moduledoc false
  # A backend with its own `walk/3`: every op is forwarded to `:inner`
  # except `walk/3`, which yields the elements of `:walk` that are at or
  # under the root (and any error with no path), whatever the options.
  # Stands in for a native walk that does not honour
  # `strict: true`, or that reports an error the default walker never
  # would (one with no path).

  @type t :: %__MODULE__{inner: VFS.Mountable.t(), walk: Enumerable.t()}
  @enforce_keys [:inner, :walk]
  defstruct [:inner, :walk]

  @spec new(VFS.Mountable.t(), Enumerable.t()) :: t()
  def new(inner, walk), do: %__MODULE__{inner: inner, walk: walk}
end

defimpl VFS.Mountable, for: VFS.Test.CannedWalk do
  use VFS.Skeleton

  alias VFS.Error
  alias VFS.Test.CannedWalk

  def exists?(%CannedWalk{inner: inner} = c, path) do
    {exists, inner} = VFS.Mountable.exists?(inner, path)
    {exists, %{c | inner: inner}}
  end

  def stat(%CannedWalk{inner: inner} = c, path) do
    with {:ok, stat, inner} <- VFS.Mountable.stat(inner, path), do: {:ok, stat, %{c | inner: inner}}
  end

  def readdir(%CannedWalk{inner: inner} = c, path) do
    with {:ok, names, inner} <- VFS.Mountable.readdir(inner, path),
         do: {:ok, names, %{c | inner: inner}}
  end

  def stream_read(%CannedWalk{inner: inner} = c, path, opts) do
    with {:ok, stream, inner} <- VFS.Mountable.stream_read(inner, path, opts),
         do: {:ok, stream, %{c | inner: inner}}
  end

  def walk(%CannedWalk{walk: walk}, root, _opts) do
    Stream.filter(walk, fn
      {:error, %Error{path: nil}} -> true
      {:error, %Error{path: path}} -> under?(path, root)
      {path, _stat} -> under?(path, root)
    end)
  end

  defp under?(path, root), do: match?({:ok, _}, VFS.Path.relative_to(path, root))

  def write_file(_, path, _, _), do: {:error, Error.new(:erofs, path: path)}
  def mkdir(_, path, _), do: {:error, Error.new(:erofs, path: path)}
  def rm(_, path, _), do: {:error, Error.new(:erofs, path: path)}

  def capabilities(_), do: MapSet.new([:read, :native_walk])
end
