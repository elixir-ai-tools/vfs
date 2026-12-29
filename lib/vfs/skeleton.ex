defmodule VFS.Skeleton do
  @moduledoc """
  Default implementations of the optional `VFS.Mountable` ops a backend
  doesn't override.

  `use VFS.Skeleton` inside a `defimpl` block to inherit:

    * `walk/3`        — composed via `VFS.Default.walk/3`. Override for
                        native pushdown (e.g. exgit walking tree objects
                        directly). A native `walk/3` must honour
                        `strict: true` — see `VFS.Mountable.walk/3`.
    * `materialize/2` — no-op; override for lazy backends.
    * `append_file/3` — `VFS.Default.append_file/3`: a read of the whole
                        file, then a write of the old and new content.
                        Correct on any backend, at the cost of the file's
                        size per append. Override where the store can
                        append in place.

  All three are `defoverridable`, so backends shadow with native impls.

  ## Required minimum

  The skeleton provides defaults for `walk/3`, `materialize/2` and
  `append_file/3`. The backend must still implement: `stream_read/3`,
  `readdir/2`, `stat/2`, `exists?/2`, `write_file/4`, `mkdir/3`, `rm/3`,
  `capabilities/1`. Read-only backends typically refuse the mutations
  with `{:error, VFS.Error.new(:erofs, ...)}`; the default
  `append_file/3` refuses for them (see `VFS.Default.append_file/3`).

  That refusal is always `:erofs`, decided from `capabilities/1` alone.
  A backend that refuses writes with `:enotsup`, or accepts writes
  without listing `:write`, must override `append_file/3`: until it
  does, the conformance suite fails it, because an append is not
  refused as its `write_file/4` refuses.

  A `defimpl` that does not use the skeleton gets the same defaults by
  delegating, one line each:

      def walk(impl, root, opts), do: VFS.Default.walk(impl, root, opts)
      def append_file(impl, path, content), do: VFS.Default.append_file(impl, path, content)
  """

  defmacro __using__(_opts) do
    quote do
      def walk(impl, root, opts), do: VFS.Default.walk(impl, root, opts)

      def materialize(impl, _opts), do: {:ok, impl}

      def append_file(impl, path, content), do: VFS.Default.append_file(impl, path, content)

      defoverridable walk: 3, materialize: 2, append_file: 3
    end
  end
end
