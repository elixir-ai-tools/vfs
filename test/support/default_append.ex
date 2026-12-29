defmodule VFS.Test.DefaultAppend do
  @moduledoc false
  # Test backend that wraps another impl the way a third-party wrapper
  # (logging, quota, overlay) typically does: it forwards `capabilities/1`
  # unchanged, forwards every op, and calls the inner `write_file/4` with
  # empty opts. It does not implement `append_file/3`, so it gets the
  # `VFS.Skeleton` default (`VFS.Default.append_file/3`: a read then a
  # write through this struct's own ops).
  #
  # Two uses: the regression for a wrapper that inherits what its inner
  # backend can do without honouring it (an append must never replace the
  # file), and running one history through the default and a native
  # `append_file/3` to show the two cannot be told apart.

  @enforce_keys [:inner]
  defstruct [:inner]

  @type t :: %__MODULE__{inner: VFS.Mountable.t()}

  @spec new(VFS.Mountable.t()) :: t()
  def new(inner), do: %__MODULE__{inner: inner}
end

defimpl VFS.Mountable, for: VFS.Test.DefaultAppend do
  use VFS.Skeleton

  alias VFS.Mountable
  alias VFS.Test.DefaultAppend

  def exists?(%DefaultAppend{inner: inner}, path) do
    {exists?, inner} = Mountable.exists?(inner, path)
    {exists?, %DefaultAppend{inner: inner}}
  end

  def stat(%DefaultAppend{inner: inner}, path), do: rewrap(Mountable.stat(inner, path))
  def readdir(%DefaultAppend{inner: inner}, path), do: rewrap(Mountable.readdir(inner, path))

  def stream_read(%DefaultAppend{inner: inner}, path, opts),
    do: rewrap(Mountable.stream_read(inner, path, opts))

  def write_file(%DefaultAppend{inner: inner}, path, content, _opts),
    do: rewrap(Mountable.write_file(inner, path, content, []))

  def mkdir(%DefaultAppend{inner: inner}, path, opts),
    do: rewrap(Mountable.mkdir(inner, path, opts))

  def rm(%DefaultAppend{inner: inner}, path, opts), do: rewrap(Mountable.rm(inner, path, opts))

  def capabilities(%DefaultAppend{inner: inner}), do: Mountable.capabilities(inner)

  defp rewrap({:ok, payload, inner}), do: {:ok, payload, %DefaultAppend{inner: inner}}
  defp rewrap({:ok, inner}), do: {:ok, %DefaultAppend{inner: inner}}
  defp rewrap({:error, %VFS.Error{}} = error), do: error
end
