defmodule VFS.Test.ReadFails do
  @moduledoc false
  # A writable backend whose reads fail: it wraps a `VFS.Memory`, lists
  # `:write`, and its `stream_read/3` returns an error of the configured
  # kind for every file that exists. Its `write_file/4` WORKS, and sends
  # `{:write_file, path}` to the calling process, so a test can see a
  # write that should never have been attempted even when the call as a
  # whole returns no impl.
  #
  # Stands in for a store whose read fails transiently (`:eio`) or is
  # denied (`:eacces`) while writes go through. An append that cannot
  # read the old content must not write: it would replace the file.

  @enforce_keys [:inner, :kind]
  defstruct [:inner, :kind]

  @type t :: %__MODULE__{inner: VFS.Memory.t(), kind: VFS.Error.kind()}

  @spec new(%{optional(String.t()) => binary}, VFS.Error.kind()) :: t()
  def new(files, kind), do: %__MODULE__{inner: VFS.Memory.new(files), kind: kind}
end

defimpl VFS.Mountable, for: VFS.Test.ReadFails do
  use VFS.Skeleton

  alias VFS.Mountable
  alias VFS.Test.ReadFails

  def exists?(%ReadFails{inner: inner} = fs, path) do
    {exists?, inner} = Mountable.exists?(inner, path)
    {exists?, %{fs | inner: inner}}
  end

  def stat(%ReadFails{inner: inner} = fs, path), do: rewrap(Mountable.stat(inner, path), fs)
  def readdir(%ReadFails{inner: inner} = fs, path), do: rewrap(Mountable.readdir(inner, path), fs)

  def stream_read(%ReadFails{inner: inner, kind: kind} = fs, path, opts) do
    case Mountable.stream_read(inner, path, opts) do
      {:ok, _stream, _inner} -> {:error, VFS.Error.new(kind, path: VFS.Path.normalize(path))}
      {:error, %VFS.Error{}} = error -> rewrap(error, fs)
    end
  end

  def write_file(%ReadFails{inner: inner} = fs, path, content, opts) do
    send(self(), {:write_file, path})
    rewrap(Mountable.write_file(inner, path, content, opts), fs)
  end

  def mkdir(%ReadFails{inner: inner} = fs, path, opts),
    do: rewrap(Mountable.mkdir(inner, path, opts), fs)

  def rm(%ReadFails{inner: inner} = fs, path, opts), do: rewrap(Mountable.rm(inner, path, opts), fs)

  def capabilities(%ReadFails{inner: inner}), do: Mountable.capabilities(inner)

  defp rewrap({:ok, payload, inner}, fs), do: {:ok, payload, %{fs | inner: inner}}
  defp rewrap({:ok, inner}, fs), do: {:ok, %{fs | inner: inner}}
  defp rewrap({:error, %VFS.Error{}} = error, _fs), do: error
end
