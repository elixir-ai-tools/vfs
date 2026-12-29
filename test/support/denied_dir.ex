defmodule VFS.Test.DeniedDir do
  @moduledoc false
  # Wraps a backend and refuses `readdir/2` with `:eacces` on the listed
  # directories, while still answering `stat/2` and `stream_read/3` for
  # everything beneath them — a directory you may traverse by name but
  # not list. `:no_stat` lists paths whose `stat/2` is refused the same
  # way while `readdir/2` still names them. A lenient `walk/3` skips
  # both silently; a strict one reports them.

  @type t :: %__MODULE__{
          inner: VFS.Mountable.t(),
          denied: [VFS.Path.t()],
          no_stat: [VFS.Path.t()]
        }
  @enforce_keys [:inner, :denied]
  defstruct [:inner, :denied, no_stat: []]

  @spec new(VFS.Mountable.t(), [String.t()], keyword) :: t()
  def new(inner, denied, opts \\ []) do
    %__MODULE__{inner: inner, denied: denied, no_stat: Keyword.get(opts, :no_stat, [])}
  end
end

defimpl VFS.Mountable, for: VFS.Test.DeniedDir do
  use VFS.Skeleton

  alias VFS.Error
  alias VFS.Test.DeniedDir

  def exists?(%DeniedDir{inner: inner} = d, path) do
    {exists, inner} = VFS.Mountable.exists?(inner, path)
    {exists, %{d | inner: inner}}
  end

  def stat(%DeniedDir{inner: inner, no_stat: no_stat} = d, path) do
    if path in no_stat do
      {:error, Error.new(:eacces, path: path)}
    else
      with {:ok, stat, inner} <- VFS.Mountable.stat(inner, path),
           do: {:ok, stat, %{d | inner: inner}}
    end
  end

  def readdir(%DeniedDir{inner: inner, denied: denied} = d, path) do
    if path in denied do
      {:error, Error.new(:eacces, path: path)}
    else
      with {:ok, names, inner} <- VFS.Mountable.readdir(inner, path),
           do: {:ok, names, %{d | inner: inner}}
    end
  end

  def stream_read(%DeniedDir{inner: inner} = d, path, opts) do
    with {:ok, stream, inner} <- VFS.Mountable.stream_read(inner, path, opts),
         do: {:ok, stream, %{d | inner: inner}}
  end

  def write_file(_, path, _, _), do: {:error, Error.new(:erofs, path: path)}
  def mkdir(_, path, _), do: {:error, Error.new(:erofs, path: path)}
  def rm(_, path, _), do: {:error, Error.new(:erofs, path: path)}

  def capabilities(_), do: MapSet.new([:read])
end
