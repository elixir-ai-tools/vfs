defmodule VFS.Test.LoudInspect do
  @moduledoc """
  A struct whose `Inspect` impl ignores every limit and renders ~1 MB.

  Error messages that embed `inspect/2` output are only as bounded as
  the worst `Inspect` impl reachable from the argument. Tests use this
  to prove a message bound holds regardless.
  """
  defstruct []

  @type t :: %__MODULE__{}

  defimpl Inspect do
    def inspect(_loud, _opts), do: String.duplicate("LOUD", 250_000)
  end
end
