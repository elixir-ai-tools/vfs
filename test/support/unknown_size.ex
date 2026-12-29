defmodule VFS.Test.UnknownSize do
  @moduledoc false
  # A read-only backend whose `stat/2` cannot report a file's size (it
  # always says 0) and whose `stream_read/3` emits one chunk per byte.
  # Stands in for stores that only learn a size by reading (a chunked
  # HTTP body, a generated file). A consumer that enforces a byte bound
  # from `stat.size` alone is defeated by it, so it proves the bound is
  # also enforced on the bytes actually read.

  @type t :: %__MODULE__{files: %{VFS.Path.t() => binary}}
  defstruct files: %{}

  @spec new(%{optional(String.t()) => binary}) :: t()
  def new(files \\ %{}) when is_map(files) do
    %__MODULE__{files: Map.new(files, fn {k, v} -> {VFS.Path.normalize(k), v} end)}
  end
end

defimpl VFS.Mountable, for: VFS.Test.UnknownSize do
  use VFS.Skeleton

  alias VFS.Error
  alias VFS.Stat
  alias VFS.Test.UnknownSize

  @epoch DateTime.from_unix!(0)

  def exists?(%UnknownSize{files: files} = b, path) do
    {Map.has_key?(files, path) or dir?(files, path), b}
  end

  def stat(%UnknownSize{files: files} = b, path) do
    cond do
      Map.has_key?(files, path) -> {:ok, %Stat{type: :regular, size: 0, mtime: @epoch}, b}
      dir?(files, path) -> {:ok, %Stat{type: :directory, size: 0, mtime: @epoch}, b}
      true -> {:error, Error.new(:enoent, path: path)}
    end
  end

  def readdir(%UnknownSize{files: files} = b, path) do
    cond do
      Map.has_key?(files, path) ->
        {:error, Error.new(:enotdir, path: path)}

      dir?(files, path) ->
        prefix = VFS.__ensure_trailing_slash__(path)

        names =
          for key <- Map.keys(files), String.starts_with?(key, prefix), uniq: true do
            key |> String.replace_prefix(prefix, "") |> String.split("/", parts: 2) |> hd()
          end

        {:ok, Enum.sort(names), b}

      true ->
        {:error, Error.new(:enoent, path: path)}
    end
  end

  def stream_read(%UnknownSize{files: files} = b, path, _opts) do
    case Map.fetch(files, path) do
      {:ok, content} -> {:ok, for(<<byte <- content>>, do: <<byte>>), b}
      :error when path == "/" -> {:error, Error.new(:eisdir, path: path)}
      :error -> {:error, Error.new(:enoent, path: path)}
    end
  end

  def write_file(_, path, _, _), do: {:error, Error.new(:erofs, path: path)}
  def mkdir(_, path, _), do: {:error, Error.new(:erofs, path: path)}
  def rm(_, path, _), do: {:error, Error.new(:erofs, path: path)}

  def capabilities(_), do: MapSet.new([:read])

  defp dir?(_files, "/"), do: true

  defp dir?(files, path) do
    prefix = path <> "/"
    Enum.any?(Map.keys(files), &String.starts_with?(&1, prefix))
  end
end
