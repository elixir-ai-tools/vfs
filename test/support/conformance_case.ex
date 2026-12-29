defmodule VFS.ConformanceCase do
  @moduledoc false
  # Shared `VFS.Mountable` conformance test set.
  #
  # Usage in a backend's test file:
  #
  #     defmodule VFS.MemoryTest do
  #       use VFS.ConformanceCase,
  #         backend: fn -> VFS.Memory.new() end,
  #         capabilities: [:read, :write]
  #     end
  #
  # Backends with reduced capabilities (e.g. read-only) pass a different
  # `:capabilities` list and the macro skips tests that don't apply.

  defmacro __using__(opts) do
    factory = Keyword.fetch!(opts, :backend)
    capabilities = Keyword.get(opts, :capabilities, [:read, :write])

    quote location: :keep do
      use ExUnit.Case, async: true
      use ExUnitProperties

      alias VFS.Error

      @__backend_caps__ unquote(capabilities)

      defp fresh, do: unquote(factory).()

      defp writable?, do: :write in @__backend_caps__

      describe "stat/2" do
        test "regular file returns :regular type with correct size" do
          if writable?() do
            fs = fresh()
            {:ok, fs} = VFS.write_file(fs, "/a", "hello")
            {:ok, stat, _fs} = VFS.stat(fs, "/a")
            assert stat.type == :regular
            assert stat.size == 5
            assert match?(%DateTime{}, stat.mtime)
          end
        end

        test "non-existent path returns :enoent error struct" do
          assert {:error, %Error{kind: :enoent}} = VFS.stat(fresh(), "/does/not/exist")
        end

        test "implicit directory returns :directory" do
          if writable?() do
            fs = fresh()
            {:ok, fs} = VFS.write_file(fs, "/a/b/c", "x")
            {:ok, stat, _fs} = VFS.stat(fs, "/a")
            assert stat.type == :directory
            {:ok, stat, _fs} = VFS.stat(fs, "/a/b")
            assert stat.type == :directory
          end
        end

        test "root is a directory" do
          {:ok, stat, _fs} = VFS.stat(fresh(), "/")
          assert stat.type == :directory
        end
      end

      describe "exists?/2" do
        test "true for an existing path, false otherwise" do
          fs = fresh()
          {false, _fs} = VFS.exists?(fs, "/x")

          if writable?() do
            {:ok, fs} = VFS.write_file(fs, "/x", "")
            {true, _fs} = VFS.exists?(fs, "/x")
            {false, _fs} = VFS.exists?(fs, "/y")
          end
        end
      end

      describe "readdir/2" do
        test "lists immediate children sorted" do
          if writable?() do
            fs = fresh()
            {:ok, fs} = VFS.write_file(fs, "/b", "1")
            {:ok, fs} = VFS.write_file(fs, "/a", "2")
            {:ok, fs} = VFS.write_file(fs, "/c", "3")
            {:ok, names, _fs} = VFS.readdir(fs, "/")
            # readdir returns Enumerable (a list for bounded backends, a Stream
            # for paginated/unbounded ones). Treat it as Enumerable in tests.
            assert Enum.to_list(names) == ["a", "b", "c"]
          end
        end

        test "subdirectory listing only includes immediate children" do
          if writable?() do
            fs = fresh()
            {:ok, fs} = VFS.write_file(fs, "/dir/a", "1")
            {:ok, fs} = VFS.write_file(fs, "/dir/sub/b", "2")
            {:ok, names, _fs} = VFS.readdir(fs, "/dir")
            assert Enum.to_list(names) == ["a", "sub"]
          end
        end

        test "non-existent dir returns :enoent error" do
          assert {:error, %Error{kind: :enoent}} = VFS.readdir(fresh(), "/nope")
        end

        test "regular file returns :enotdir error" do
          if writable?() do
            fs = fresh()
            {:ok, fs} = VFS.write_file(fs, "/file", "")
            assert {:error, %Error{kind: :enotdir}} = VFS.readdir(fs, "/file")
          end
        end
      end

      describe "read_file/2 (derived) + write_file/3" do
        test "round-trips arbitrary bytes" do
          if writable?() do
            fs = fresh()
            payload = :crypto.strong_rand_bytes(123)
            {:ok, fs} = VFS.write_file(fs, "/blob", payload)
            {:ok, ^payload, _fs} = VFS.read_file(fs, "/blob")
          end
        end

        test "overwrites existing content" do
          if writable?() do
            fs = fresh()
            {:ok, fs} = VFS.write_file(fs, "/a", "first")
            {:ok, fs} = VFS.write_file(fs, "/a", "second")
            {:ok, "second", _fs} = VFS.read_file(fs, "/a")
          end
        end

        test "non-existent path returns :enoent error" do
          assert {:error, %Error{kind: :enoent}} = VFS.read_file(fresh(), "/missing")
        end

        test "directory returns :eisdir error" do
          if writable?() do
            fs = fresh()
            {:ok, fs} = VFS.write_file(fs, "/d/x", "")
            assert {:error, %Error{kind: :eisdir}} = VFS.read_file(fs, "/d")
          end
        end
      end

      describe "stream_read/3" do
        test "chunks concatenate to the full content" do
          if writable?() do
            fs = fresh()
            payload = String.duplicate("abc", 1000)
            {:ok, fs} = VFS.write_file(fs, "/x", payload)
            {:ok, stream, _fs} = VFS.stream_read(fs, "/x")
            assert stream |> Enum.to_list() |> IO.iodata_to_binary() == payload
          end
        end

        test "respects :chunk_size" do
          if writable?() do
            fs = fresh()
            {:ok, fs} = VFS.write_file(fs, "/x", String.duplicate("a", 100))
            {:ok, stream, _fs} = VFS.stream_read(fs, "/x", chunk_size: 16)
            chunks = Enum.to_list(stream)
            assert Enum.all?(Enum.drop(chunks, -1), &(byte_size(&1) == 16))
            assert chunks |> IO.iodata_to_binary() |> byte_size() == 100
          end
        end

        test ":byte_range option returns only the requested slice" do
          if writable?() do
            fs = fresh()
            {:ok, fs} = VFS.write_file(fs, "/x", "abcdefghij")
            {:ok, stream, _fs} = VFS.stream_read(fs, "/x", byte_range: {2, 4})
            assert stream |> Enum.to_list() |> IO.iodata_to_binary() == "cdef"
          end
        end

        test ":byte_range with start: 0 reads from the beginning" do
          if writable?() do
            fs = fresh()
            {:ok, fs} = VFS.write_file(fs, "/x", "abcdef")
            {:ok, stream, _fs} = VFS.stream_read(fs, "/x", byte_range: {0, 3})
            assert stream |> Enum.to_list() |> IO.iodata_to_binary() == "abc"
          end
        end

        test ":byte_range past EOF clamps to available bytes" do
          if writable?() do
            fs = fresh()
            {:ok, fs} = VFS.write_file(fs, "/x", "abc")
            {:ok, stream, _fs} = VFS.stream_read(fs, "/x", byte_range: {1, 100})
            assert stream |> Enum.to_list() |> IO.iodata_to_binary() == "bc"
          end
        end

        test ":byte_range with start at exactly EOF yields empty" do
          if writable?() do
            fs = fresh()
            {:ok, fs} = VFS.write_file(fs, "/x", "abc")
            {:ok, stream, _fs} = VFS.stream_read(fs, "/x", byte_range: {3, 5})
            assert Enum.to_list(stream) == []
          end
        end

        test ":line_range returns the requested 1-based inclusive line slice" do
          if writable?() do
            fs = fresh()
            {:ok, fs} = VFS.write_file(fs, "/x", "one\ntwo\nthree\nfour\n")
            {:ok, stream, _fs} = VFS.stream_read(fs, "/x", line_range: {2, 3})
            assert stream |> Enum.to_list() |> IO.iodata_to_binary() == "two\nthree"
          end
        end

        test ":line_range with first: 1 reads from the beginning" do
          if writable?() do
            fs = fresh()
            {:ok, fs} = VFS.write_file(fs, "/x", "one\ntwo\nthree\n")
            {:ok, stream, _fs} = VFS.stream_read(fs, "/x", line_range: {1, 1})
            assert stream |> Enum.to_list() |> IO.iodata_to_binary() == "one"
          end
        end

        test ":line_range with :end reads to EOF" do
          if writable?() do
            fs = fresh()
            {:ok, fs} = VFS.write_file(fs, "/x", "a\nb\nc\n")
            {:ok, stream, _fs} = VFS.stream_read(fs, "/x", line_range: {2, :end})
            assert stream |> Enum.to_list() |> IO.iodata_to_binary() == "b\nc\n"
          end
        end

        test "non-existent returns :enoent error" do
          assert {:error, %Error{kind: :enoent}} = VFS.stream_read(fresh(), "/missing")
        end
      end

      if :write in @__backend_caps__ do
        describe "write_file/3" do
          test "writes to nested existing dir" do
            fs = fresh()

            # mkdir is a separate capability — flat-keyed backends like
            # AppService support :write but not :mkdir, so they auto-
            # create implicit parents on write_file.
            fs =
              if :mkdir in @__backend_caps__ do
                {:ok, fs} = VFS.mkdir(fs, "/dir", parents: true)
                fs
              else
                fs
              end

            {:ok, fs} = VFS.write_file(fs, "/dir/x", "ok")
            {:ok, "ok", _fs} = VFS.read_file(fs, "/dir/x")
          end

          test "writing onto a directory returns :eisdir error" do
            fs = fresh()
            {:ok, fs} = VFS.write_file(fs, "/dir/x", "y")
            assert {:error, %Error{kind: :eisdir}} = VFS.write_file(fs, "/dir", "no")
          end
        end

        # Every writable backend passes these, whether its `append_file/3`
        # is native or the `VFS.Skeleton` default (a read then a write):
        # the observable result is the same.
        describe "append_file/3" do
          test "creates a missing file" do
            {:ok, fs} = VFS.append_file(fresh(), "/log", "one\n")
            assert {:ok, "one\n", _fs} = VFS.read_file(fs, "/log")
          end

          test "creates a missing file from empty content" do
            {:ok, fs} = VFS.append_file(fresh(), "/empty", "")
            assert {:ok, "", fs} = VFS.read_file(fs, "/empty")
            assert {:ok, %VFS.Stat{type: :regular, size: 0}, _fs} = VFS.stat(fs, "/empty")
          end

          test "adds to the end of an existing file" do
            {:ok, fs} = VFS.write_file(fresh(), "/log", "one\n")
            {:ok, fs} = VFS.append_file(fs, "/log", "two\n")
            {:ok, fs} = VFS.append_file(fs, "/log", "")
            assert {:ok, "one\ntwo\n", fs} = VFS.read_file(fs, "/log")
            assert {:ok, %VFS.Stat{type: :regular, size: 8}, _fs} = VFS.stat(fs, "/log")
          end

          test "leaves every other file alone" do
            {:ok, fs} = VFS.write_file(fresh(), "/dir/other", "other")
            {:ok, fs} = VFS.append_file(fs, "/dir/log", "one")
            {:ok, fs} = VFS.append_file(fs, "/dir/log", "two")
            assert {:ok, "other", fs} = VFS.read_file(fs, "/dir/other")
            assert {:ok, "onetwo", fs} = VFS.read_file(fs, "/dir/log")
            assert {:ok, names, _fs} = VFS.readdir(fs, "/dir")
            assert Enum.to_list(names) == ["log", "other"]
          end

          test "a file made by appends is one write_file can replace and rm can remove" do
            {:ok, fs} = VFS.append_file(fresh(), "/log", "one")
            {:ok, fs} = VFS.write_file(fs, "/log", "new")
            {:ok, fs} = VFS.append_file(fs, "/log", "!")
            assert {:ok, "new!", fs} = VFS.read_file(fs, "/log")
            {:ok, fs} = VFS.rm(fs, "/log")
            {:ok, fs} = VFS.append_file(fs, "/log", "again")
            assert {:ok, "again", _fs} = VFS.read_file(fs, "/log")
          end

          test "onto a directory returns :eisdir error and changes nothing" do
            {:ok, fs} = VFS.write_file(fresh(), "/dir/x", "y")
            assert {:error, %Error{kind: :eisdir}} = VFS.append_file(fs, "/dir", "no")
            assert {:error, %Error{kind: :eisdir}} = VFS.append_file(fs, "/", "no")
            assert {:ok, "y", _fs} = VFS.read_file(fs, "/dir/x")
          end

          test "refuses exactly where write_file refuses, with the same kind" do
            {:ok, fs} = VFS.write_file(fresh(), "/dir/x", "y")

            for path <- ["/dir", "/dir/x", "/dir/x/below", "/new", "/deep/er/new", "/"] do
              written = VFS.write_file(fs, path, "z")
              appended = VFS.append_file(fs, path, "z")

              case written do
                {:ok, _fs} -> assert {:ok, _fs} = appended
                {:error, %Error{kind: kind}} -> assert {:error, %Error{kind: ^kind}} = appended
              end
            end
          end
        end

        describe "rename/3" do
          test "moves a file to a new path" do
            {:ok, fs} = VFS.write_file(fresh(), "/a", "body")
            {:ok, fs} = VFS.rename(fs, "/a", "/dir/b")
            assert {:ok, "body", fs} = VFS.read_file(fs, "/dir/b")
            assert {false, _fs} = VFS.exists?(fs, "/a")
          end

          test "replaces a file already at the target" do
            {:ok, fs} = VFS.write_file(fresh(), "/a", "new")
            {:ok, fs} = VFS.write_file(fs, "/b", "old")
            {:ok, fs} = VFS.rename(fs, "/a", "/b")
            assert {:ok, "new", _fs} = VFS.read_file(fs, "/b")
          end

          test "onto itself leaves the file in place" do
            {:ok, fs} = VFS.write_file(fresh(), "/a", "body")
            {:ok, fs} = VFS.rename(fs, "/a", "/x/../a")
            assert {:ok, "body", _fs} = VFS.read_file(fs, "/a")
          end

          test "missing source returns :enoent error, onto itself included" do
            assert {:error, %Error{kind: :enoent}} = VFS.rename(fresh(), "/missing", "/b")
            assert {:error, %Error{kind: :enoent}} = VFS.rename(fresh(), "/missing", "/missing")
          end

          test "directory source returns :eisdir error" do
            {:ok, fs} = VFS.write_file(fresh(), "/dir/x", "y")
            assert {:error, %Error{kind: :eisdir}} = VFS.rename(fs, "/dir", "/other")
          end

          test "directory target returns :eisdir error and keeps the source" do
            {:ok, fs} = VFS.write_file(fresh(), "/dir/x", "y")
            {:ok, fs} = VFS.write_file(fs, "/a", "body")
            assert {:error, %Error{kind: :eisdir}} = VFS.rename(fs, "/a", "/dir")
            assert {:ok, "body", _fs} = VFS.read_file(fs, "/a")
          end
        end
      end

      if :mkdir in @__backend_caps__ do
        describe "mkdir/3" do
          test "creates an empty directory" do
            fs = fresh()
            {:ok, fs} = VFS.mkdir(fs, "/d")
            {:ok, stat, _fs} = VFS.stat(fs, "/d")
            assert stat.type == :directory
          end

          test "existing directory returns :eexist error" do
            fs = fresh()
            {:ok, fs} = VFS.mkdir(fs, "/d")
            assert {:error, %Error{kind: :eexist}} = VFS.mkdir(fs, "/d")
          end

          test "missing parent without :parents returns :enoent error" do
            fs = fresh()
            assert {:error, %Error{kind: :enoent}} = VFS.mkdir(fs, "/a/b")
          end

          test ":parents creates intermediates" do
            fs = fresh()
            {:ok, fs} = VFS.mkdir(fs, "/a/b/c", parents: true)
            {:ok, stat, _fs} = VFS.stat(fs, "/a/b")
            assert stat.type == :directory
          end
        end

        describe "rm/3" do
          test "removes a file" do
            fs = fresh()
            {:ok, fs} = VFS.write_file(fs, "/a", "")
            {:ok, fs} = VFS.rm(fs, "/a")
            assert {:error, %Error{kind: :enoent}} = VFS.read_file(fs, "/a")
          end

          test "non-existent returns :enoent error" do
            assert {:error, %Error{kind: :enoent}} = VFS.rm(fresh(), "/no")
          end

          test "directory without :recursive returns :eisdir error" do
            fs = fresh()
            {:ok, fs} = VFS.write_file(fs, "/d/x", "")
            assert {:error, %Error{kind: :eisdir}} = VFS.rm(fs, "/d")
          end

          test "directory with :recursive removes contents" do
            fs = fresh()
            {:ok, fs} = VFS.write_file(fs, "/d/x", "")
            {:ok, fs} = VFS.write_file(fs, "/d/sub/y", "")
            {:ok, fs} = VFS.rm(fs, "/d", recursive: true)
            assert {:error, %Error{kind: :enoent}} = VFS.read_file(fs, "/d/x")
            assert {:error, %Error{kind: :enoent}} = VFS.read_file(fs, "/d/sub/y")
          end
        end
      end

      describe "walk/3" do
        test "empty FS yields nothing" do
          assert fresh() |> VFS.walk("/") |> Enum.to_list() == []
        end

        test "yields all regular files (paths only)" do
          if writable?() do
            fs = fresh()
            {:ok, fs} = VFS.write_file(fs, "/a", "")
            {:ok, fs} = VFS.write_file(fs, "/b/c", "")
            {:ok, fs} = VFS.write_file(fs, "/b/sub/d", "")

            paths =
              fs
              |> VFS.walk("/")
              |> Enum.map(&elem(&1, 0))
              |> Enum.sort()

            assert paths == ["/a", "/b/c", "/b/sub/d"]
          end
        end

        test "include_dirs: true emits directory entries" do
          if writable?() do
            fs = fresh()
            {:ok, fs} = VFS.write_file(fs, "/d/x", "")

            paths =
              fs
              |> VFS.walk("/", include_dirs: true)
              |> Enum.map(&elem(&1, 0))
              |> Enum.sort()

            assert "/d" in paths or "/" in paths
          end
        end

        test "max_depth caps traversal" do
          if writable?() do
            fs = fresh()
            {:ok, fs} = VFS.write_file(fs, "/a", "")
            {:ok, fs} = VFS.write_file(fs, "/d/b", "")
            {:ok, fs} = VFS.write_file(fs, "/d/sub/c", "")

            paths =
              fs
              |> VFS.walk("/", max_depth: 1)
              |> Enum.map(&elem(&1, 0))
              |> Enum.sort()

            # max_depth=1 means: descend exactly 1 level into the tree.
            # We yield depth-1 entries (immediate children of /) but not
            # deeper. /a is depth 1; /d/b is depth 2; /d/sub/c is depth 3.
            assert paths == ["/a"]
          end
        end

        test "strict: true reports a root that does not exist; lenient yields nothing" do
          # A backend with its own walk/3 that ignores :strict fails
          # here: it yields nothing either way.
          assert [{:error, %Error{kind: :enoent, path: "/does/not/exist"}}] =
                   fresh() |> VFS.walk("/does/not/exist", strict: true) |> Enum.to_list()

          assert fresh() |> VFS.walk("/does/not/exist") |> Enum.to_list() == []
        end

        test "strict: true over a tree with nothing unlistable is the same walk" do
          if writable?() do
            fs = fresh()
            {:ok, fs} = VFS.write_file(fs, "/a", "")
            {:ok, fs} = VFS.write_file(fs, "/b/sub/d", "")

            for opts <- [[], [include_dirs: true], [max_depth: 1]] do
              assert fs |> VFS.walk("/", [strict: true] ++ opts) |> Enum.sort() ==
                       fs |> VFS.walk("/", opts) |> Enum.sort()
            end
          end
        end

        test "max_depth: 0 yields no files" do
          if writable?() do
            fs = fresh()
            {:ok, fs} = VFS.write_file(fs, "/a", "")
            {:ok, fs} = VFS.write_file(fs, "/b/c", "")

            assert fs |> VFS.walk("/", max_depth: 0) |> Enum.to_list() == []
          end
        end
      end

      describe "state threading" do
        test "read returns an impl whose subsequent reads still succeed" do
          if writable?() do
            fs = fresh()
            {:ok, fs} = VFS.write_file(fs, "/a", "x")
            {:ok, _bin, fs2} = VFS.read_file(fs, "/a")
            {:ok, "x", _fs3} = VFS.read_file(fs2, "/a")
          end
        end

        test "write returns an impl that reflects the write" do
          if writable?() do
            fs = fresh()
            {:ok, fs2} = VFS.write_file(fs, "/a", "v")
            {:ok, "v", _fs3} = VFS.read_file(fs2, "/a")
          end
        end
      end

      describe "contents/2 and diff/3" do
        test "an empty backend has no contents and no diff against itself" do
          fs = fresh()
          assert {:ok, contents, _fs} = VFS.contents(fs)
          assert contents == %{}
          assert {:ok, %{added: %{}, changed: %{}, removed: []}, {_, _}} = VFS.diff(fs, fs)
        end

        test "contents is every written file; diff reports the writes" do
          if writable?() do
            base = fresh()
            {:ok, base} = VFS.write_file(base, "/keep", "k")
            {:ok, base} = VFS.write_file(base, "/edit", "old")
            {:ok, base} = VFS.write_file(base, "/dir/gone", "g")

            {:ok, fs} = VFS.write_file(base, "/edit", "new")
            {:ok, fs} = VFS.write_file(fs, "/dir/sub/added", "a")
            {:ok, fs} = VFS.rm(fs, "/dir/gone")

            assert {:ok, contents, fs} = VFS.contents(fs)
            assert contents == %{"/keep" => "k", "/edit" => "new", "/dir/sub/added" => "a"}

            assert {:ok, diff, {_base, _fs}} = VFS.diff(base, fs)

            assert diff == %{
                     added: %{"/dir/sub/added" => "a"},
                     changed: %{"/edit" => "new"},
                     removed: ["/dir/gone"]
                   }
          end
        end

        test "a bound that is passed is :einval; one that is met is not" do
          if writable?() do
            {:ok, fs} = VFS.write_file(fresh(), "/a", "12345")
            assert {:error, %Error{kind: :einval, path: "/a"}} = VFS.contents(fs, max_bytes: 4)
            assert {:error, %Error{kind: :einval, path: "/a"}} = VFS.contents(fs, max_files: 0)
            # "/" and "/a" are two entries.
            assert {:error, %Error{kind: :einval, path: "/a"}} = VFS.contents(fs, max_entries: 1)
            assert {:ok, _, _} = VFS.contents(fs, max_bytes: 5, max_files: 1, max_entries: 2)
          end
        end
      end

      # The read-only rows: an append is refused like a write, and the
      # file a successful append would have grown is untouched.
      if :write not in @__backend_caps__ do
        describe "append_file/3 on a backend without :write" do
          test "is refused with write_file's kind, for a missing path and the root" do
            fs = fresh()

            for path <- ["/conformance-missing", "/conformance/missing/deep", "/"] do
              assert {:error, %Error{kind: kind}} = VFS.write_file(fs, path, "x")
              assert kind in [:erofs, :enotsup]
              assert {:error, %Error{kind: ^kind}} = VFS.append_file(fs, path, "x")
              assert {:error, %Error{kind: ^kind}} = VFS.Mountable.append_file(fs, path, "x")
            end

            assert {false, _fs} = VFS.exists?(fs, "/conformance-missing")
          end

          test "is refused for a file that exists, which keeps its content" do
            fs = fresh()

            for {path, %VFS.Stat{type: :regular}} <- fs |> VFS.walk("/") |> Enum.take(3) do
              {:ok, before, fs} = VFS.read_file(fs, path)
              assert {:error, %Error{kind: kind}} = VFS.write_file(fs, path, "x")
              assert {:error, %Error{kind: ^kind}} = VFS.append_file(fs, path, "x")
              assert {:ok, ^before, _fs} = VFS.read_file(fs, path)
            end
          end
        end
      end

      describe "capabilities/1" do
        test "includes :read" do
          assert MapSet.member?(VFS.capabilities(fresh()), :read)
        end

        test "never lists an :append capability: append_file/3 is a callback, not a flag" do
          refute :append in VFS.capabilities(fresh())
        end

        test "if :write is absent, mutations return :erofs or :enotsup" do
          fs = fresh()

          unless :write in @__backend_caps__ do
            for {result, _} <- [
                  {VFS.write_file(fs, "/x", ""), :write_file},
                  {VFS.append_file(fs, "/x", ""), :append_file},
                  {VFS.mkdir(fs, "/d"), :mkdir},
                  {VFS.rm(fs, "/x"), :rm}
                ] do
              assert match?({:error, %Error{kind: k}} when k in [:erofs, :enotsup], result)
            end
          end
        end
      end

      describe "properties" do
        property "write/read round-trip preserves arbitrary bytes" do
          if writable?() do
            check all bytes <- binary(),
                      max_runs: 50 do
              fs = fresh()
              {:ok, fs} = VFS.write_file(fs, "/blob", bytes)
              {:ok, ^bytes, _fs} = VFS.read_file(fs, "/blob")
            end
          end
        end

        property "appended chunks read back as their concatenation" do
          if writable?() do
            check all chunks <- StreamData.list_of(binary(max_length: 12), max_length: 8),
                      max_runs: 50 do
              fs =
                Enum.reduce(chunks, fresh(), fn chunk, fs ->
                  {:ok, fs} = VFS.append_file(fs, "/log", chunk)
                  fs
                end)

              expected = IO.iodata_to_binary(chunks)

              case chunks do
                [] -> assert {false, _fs} = VFS.exists?(fs, "/log")
                _ -> assert {:ok, ^expected, _fs} = VFS.read_file(fs, "/log")
              end
            end
          end
        end

        property "walk yields exactly the set of written file paths" do
          if writable?() do
            check all paths <- distinct_path_list(),
                      max_runs: 30 do
              fs =
                Enum.reduce(paths, fresh(), fn p, fs ->
                  {:ok, fs} = VFS.write_file(fs, p, "x")
                  fs
                end)

              walked = fs |> VFS.walk("/") |> Enum.map(&elem(&1, 0)) |> Enum.sort()
              assert walked == Enum.sort(paths)
            end
          end
        end

        property "path normalization is idempotent" do
          check all p <- absolute_path_string(), max_runs: 100 do
            once = VFS.Path.normalize(p)
            twice = VFS.Path.normalize(once)
            assert once == twice
          end
        end
      end

      defp distinct_path_list do
        StreamData.list_of(
          StreamData.member_of([
            "/a",
            "/b",
            "/c",
            "/d/x",
            "/d/y",
            "/d/sub/z",
            "/e/f/g",
            "/e/f/h"
          ]),
          min_length: 1,
          max_length: 6
        )
        |> StreamData.map(&Enum.uniq/1)
      end

      defp absolute_path_string do
        segs =
          StreamData.list_of(
            StreamData.member_of(["foo", "bar", "baz", ".", ".."]),
            min_length: 0,
            max_length: 5
          )

        StreamData.map(segs, fn parts -> "/" <> Enum.join(parts, "/") end)
      end
    end
  end
end
