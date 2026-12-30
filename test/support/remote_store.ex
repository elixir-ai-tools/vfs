defmodule VFS.Test.RemoteStore do
  @moduledoc false
  # A backend whose files live outside its struct (an `Agent` holding
  # `%{path => binary}`, standing in for a database or an object store)
  # and whose struct keeps a listing: the paths it knows of, read from
  # the store by `new/1` and added to by its own writes. It answers only
  # for listed paths and never asks the store whether another exists.
  # `rm/3` always fails with `:eio`, so a `VFS.rename/3` through it is a
  # write that lands and a remove that does not.

  @type t :: %__MODULE__{store: Agent.agent(), listing: MapSet.t(VFS.Path.t())}
  @enforce_keys [:store, :listing]
  defstruct [:store, :listing]

  @spec new(Agent.agent()) :: t()
  def new(store) do
    %__MODULE__{store: store, listing: store |> Agent.get(&Map.keys/1) |> MapSet.new()}
  end
end

defimpl VFS.Mountable, for: VFS.Test.RemoteStore do
  use VFS.Skeleton

  alias VFS.Error
  alias VFS.Mountable
  alias VFS.Test.RemoteStore

  def exists?(%RemoteStore{} = remote, path) do
    {exists, _view} = Mountable.exists?(view(remote), path)
    {exists, remote}
  end

  def stat(%RemoteStore{} = remote, path) do
    with {:ok, stat, _view} <- Mountable.stat(view(remote), path), do: {:ok, stat, remote}
  end

  def readdir(%RemoteStore{} = remote, path) do
    with {:ok, names, _view} <- Mountable.readdir(view(remote), path), do: {:ok, names, remote}
  end

  def stream_read(%RemoteStore{} = remote, path, opts) do
    with {:ok, stream, _view} <- Mountable.stream_read(view(remote), path, opts),
         do: {:ok, stream, remote}
  end

  def write_file(%RemoteStore{store: store, listing: listing} = remote, path, content, opts) do
    with {:ok, _view} <- Mountable.write_file(view(remote), path, content, opts) do
      Agent.update(store, &Map.put(&1, path, content))
      {:ok, %{remote | listing: MapSet.put(listing, path)}}
    end
  end

  def mkdir(_remote, path, _opts), do: {:error, Error.new(:enotsup, path: path)}
  def rm(_remote, path, _opts), do: {:error, Error.new(:eio, path: path)}

  def capabilities(_remote), do: MapSet.new([:read, :write])

  # The store as this struct sees it: the listed paths and nothing else.
  defp view(%RemoteStore{store: store, listing: listing}) do
    store |> Agent.get(&Map.take(&1, MapSet.to_list(listing))) |> VFS.Memory.new()
  end
end
