defmodule VFS.Test.PassThrough do
  @moduledoc false
  # Test backend that holds another impl and forwards every op to it
  # unchanged. Stands in for any wrapper struct (read-only, overlay,
  # logging) so tests can show what `VFS` helpers can and cannot see
  # through a struct that is not a `%VFS{}`.

  @enforce_keys [:inner]
  defstruct [:inner]

  @type t :: %__MODULE__{inner: VFS.Mountable.t()}

  @spec new(VFS.Mountable.t()) :: t()
  def new(inner), do: %__MODULE__{inner: inner}
end

defimpl VFS.Mountable, for: VFS.Test.PassThrough do
  alias VFS.Mountable
  alias VFS.Test.PassThrough

  def exists?(%PassThrough{inner: inner}, path) do
    {exists?, inner} = Mountable.exists?(inner, path)
    {exists?, %PassThrough{inner: inner}}
  end

  def stat(%PassThrough{inner: inner}, path), do: rewrap(Mountable.stat(inner, path))
  def readdir(%PassThrough{inner: inner}, path), do: rewrap(Mountable.readdir(inner, path))

  def stream_read(%PassThrough{inner: inner}, path, opts),
    do: rewrap(Mountable.stream_read(inner, path, opts))

  def walk(%PassThrough{inner: inner}, root, opts), do: Mountable.walk(inner, root, opts)

  def write_file(%PassThrough{inner: inner}, path, content, opts),
    do: rewrap(Mountable.write_file(inner, path, content, opts))

  def append_file(%PassThrough{inner: inner}, path, content),
    do: rewrap(Mountable.append_file(inner, path, content))

  def mkdir(%PassThrough{inner: inner}, path, opts),
    do: rewrap(Mountable.mkdir(inner, path, opts))

  def rm(%PassThrough{inner: inner}, path, opts), do: rewrap(Mountable.rm(inner, path, opts))

  def materialize(%PassThrough{inner: inner}, opts),
    do: rewrap(Mountable.materialize(inner, opts))

  def capabilities(%PassThrough{inner: inner}), do: Mountable.capabilities(inner)

  defp rewrap({:ok, payload, inner}), do: {:ok, payload, %PassThrough{inner: inner}}
  defp rewrap({:ok, inner}), do: {:ok, %PassThrough{inner: inner}}
  defp rewrap({:error, %VFS.Error{}} = error), do: error
end
