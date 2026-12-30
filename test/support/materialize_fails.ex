defmodule VFS.Test.MaterializeFails do
  @moduledoc false
  # Test backend whose `materialize/2` and `walk/3` answer verbatim, so a
  # test can hand the mount table whatever a real backend might.
  #
  #   * `:error` — what `materialize/2` fails with (default: `:eio`
  #     naming no path). Returned as is, so it may be a struct literal
  #     whose `:path` breaks the path contract. `nil` makes
  #     `materialize/2` succeed.
  #   * `:walk`  — the elements `walk/3` yields, whatever the root and
  #     the options (default: none).
  #
  # Every `materialize/2` sends `{:materialize, opts}` to the calling
  # process, so a test can see the options a mount was handed even when
  # the call as a whole fails and no impl is returned.

  defstruct [:error, walk: []]
  @type t :: %__MODULE__{error: VFS.Error.t() | nil, walk: Enumerable.t()}

  @spec new(keyword) :: t()
  def new(opts \\ []) do
    %__MODULE__{
      error: Keyword.get(opts, :error, VFS.Error.new(:eio)),
      walk: Keyword.get(opts, :walk, [])
    }
  end
end

defimpl VFS.Mountable, for: VFS.Test.MaterializeFails do
  use VFS.Skeleton

  alias VFS.Error
  alias VFS.Test.MaterializeFails

  def exists?(b, _), do: {false, b}
  def stat(_, path), do: {:error, Error.new(:enoent, path: path)}
  def readdir(_, path), do: {:error, Error.new(:enoent, path: path)}
  def stream_read(_, path, _), do: {:error, Error.new(:enoent, path: path)}
  def walk(%MaterializeFails{walk: walk}, _root, _opts), do: walk
  def write_file(_, path, _, _), do: {:error, Error.new(:erofs, path: path)}
  def mkdir(_, path, _), do: {:error, Error.new(:erofs, path: path)}
  def rm(_, path, _), do: {:error, Error.new(:erofs, path: path)}

  def materialize(%MaterializeFails{error: error} = b, opts) do
    send(self(), {:materialize, opts})
    if error, do: {:error, error}, else: {:ok, b}
  end

  def capabilities(_), do: MapSet.new([:read, :lazy])
end
