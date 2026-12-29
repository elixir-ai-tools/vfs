defmodule VFS.Test.Scripted do
  @moduledoc false
  # Wraps a backend and answers `stat/2` and `readdir/2` from a script
  # where it has one, verbatim, and from `:inner` where it does not.
  #
  #   * `:stat`    — `%{path => result}`. The result is returned as is,
  #     so it may be an error naming another path, an error of any
  #     kind, or a reason that is not a `%VFS.Error{}` at all.
  #   * `:readdir` — the same for `readdir/2`, plus `{:names, names}`
  #     for a listing that succeeds with those names.
  #   * `:spy`     — a pid that is sent `{:called, :stat | :readdir, path}`
  #     for every call, scripted or not.
  #
  # It stands in for backends that disagree with themselves (a flat-key
  # store whose `stat/2` of a prefix is `:enoent` while its `readdir/2`
  # lists it) and for ones that break the error contract.

  @type t :: %__MODULE__{
          inner: VFS.Mountable.t(),
          stat: %{VFS.Path.t() => term},
          readdir: %{VFS.Path.t() => term},
          spy: pid | nil
        }
  @enforce_keys [:inner]
  defstruct [:inner, stat: %{}, readdir: %{}, spy: nil]

  @spec new(VFS.Mountable.t(), keyword) :: t()
  def new(inner, opts \\ []), do: struct!(%__MODULE__{inner: inner}, opts)
end

defimpl VFS.Mountable, for: VFS.Test.Scripted do
  use VFS.Skeleton

  alias VFS.Error
  alias VFS.Test.Scripted

  def exists?(%Scripted{inner: inner} = s, path) do
    {exists, inner} = VFS.Mountable.exists?(inner, path)
    {exists, %{s | inner: inner}}
  end

  def stat(%Scripted{inner: inner, stat: script} = s, path) do
    called(s, :stat, path)

    case script do
      %{^path => result} ->
        result

      _ ->
        with {:ok, stat, inner} <- VFS.Mountable.stat(inner, path),
             do: {:ok, stat, %{s | inner: inner}}
    end
  end

  def readdir(%Scripted{inner: inner, readdir: script} = s, path) do
    called(s, :readdir, path)

    case script do
      %{^path => {:names, names}} ->
        {:ok, names, s}

      %{^path => result} ->
        result

      _ ->
        with {:ok, names, inner} <- VFS.Mountable.readdir(inner, path),
             do: {:ok, names, %{s | inner: inner}}
    end
  end

  def stream_read(%Scripted{inner: inner} = s, path, opts) do
    with {:ok, stream, inner} <- VFS.Mountable.stream_read(inner, path, opts),
         do: {:ok, stream, %{s | inner: inner}}
  end

  def write_file(_, path, _, _), do: {:error, Error.new(:erofs, path: path)}
  def mkdir(_, path, _), do: {:error, Error.new(:erofs, path: path)}
  def rm(_, path, _), do: {:error, Error.new(:erofs, path: path)}

  def capabilities(_), do: MapSet.new([:read])

  defp called(%Scripted{spy: nil}, _op, _path), do: :ok
  defp called(%Scripted{spy: pid}, op, path), do: send(pid, {:called, op, path})
end
