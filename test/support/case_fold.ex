defmodule VFS.Test.CaseFold do
  @moduledoc false
  # A case-insensitive store: every path is downcased before it reaches
  # the `VFS.Memory` inside, so `/Log` and `/log` are the same file.
  # Stands in for any backend that treats two different path strings as
  # one file (a case-insensitive object store or database collation), to
  # pin what `VFS.rename/3` does between two such paths.

  @enforce_keys [:inner]
  defstruct [:inner]

  @type t :: %__MODULE__{inner: VFS.Memory.t()}

  @spec new(%{optional(String.t()) => binary}) :: t()
  def new(files \\ %{}) do
    %__MODULE__{inner: VFS.Memory.new(Map.new(files, fn {k, v} -> {String.downcase(k), v} end))}
  end
end

defimpl VFS.Mountable, for: VFS.Test.CaseFold do
  use VFS.Skeleton

  alias VFS.Mountable
  alias VFS.Test.CaseFold

  def exists?(%CaseFold{inner: inner}, path) do
    {exists?, inner} = Mountable.exists?(inner, String.downcase(path))
    {exists?, %CaseFold{inner: inner}}
  end

  def stat(%CaseFold{inner: inner}, path),
    do: rewrap(Mountable.stat(inner, String.downcase(path)))

  def readdir(%CaseFold{inner: inner}, path),
    do: rewrap(Mountable.readdir(inner, String.downcase(path)))

  def stream_read(%CaseFold{inner: inner}, path, opts),
    do: rewrap(Mountable.stream_read(inner, String.downcase(path), opts))

  def write_file(%CaseFold{inner: inner}, path, content, opts),
    do: rewrap(Mountable.write_file(inner, String.downcase(path), content, opts))

  def mkdir(%CaseFold{inner: inner}, path, opts),
    do: rewrap(Mountable.mkdir(inner, String.downcase(path), opts))

  def rm(%CaseFold{inner: inner}, path, opts),
    do: rewrap(Mountable.rm(inner, String.downcase(path), opts))

  def capabilities(%CaseFold{inner: inner}), do: Mountable.capabilities(inner)

  defp rewrap({:ok, payload, inner}), do: {:ok, payload, %CaseFold{inner: inner}}
  defp rewrap({:ok, inner}), do: {:ok, %CaseFold{inner: inner}}
  defp rewrap({:error, %VFS.Error{}} = error), do: error
end
