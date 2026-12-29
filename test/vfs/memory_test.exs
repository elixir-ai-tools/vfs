defmodule VFS.MemoryTest do
  use VFS.ConformanceCase,
    backend: fn -> VFS.Memory.new() end,
    capabilities: [:read, :write, :mkdir]

  doctest VFS.Memory

  describe "VFS.Memory.new/1 (direct construction)" do
    test "without args returns an empty backend" do
      mem = VFS.Memory.new()
      assert mem.tree == %{}
      assert mem.dirs == MapSet.new()
    end

    test "seeds files with normalized paths" do
      mem = VFS.Memory.new(%{"/foo/./bar" => "x"})
      assert Map.fetch!(mem.tree, "/foo/bar") == "x"
    end
  end

  describe "VFS.Memory.new/1 argument errors" do
    @expects "VFS.Memory.new/1 expects a map of absolute paths to binary contents, " <>
               "e.g. %{\"/notes.txt\" => \"hello\"}, got: "

    test "a list of pairs says a map is expected, describes the list, and suggests Map.new/1" do
      error = assert_raise ArgumentError, fn -> VFS.Memory.new([{"/n", "x"}]) end

      assert error.message ==
               @expects <>
                 "a list of length 1 whose elements look like {path, contents} pairs. " <>
                 "Convert a list of {path, contents} pairs with Map.new/1."
    end

    test "other non-empty proper lists get the same hint without the pairs remark" do
      for {list, shown} <- [
            {[a: "x"], "a list of length 1"},
            {[{"/a", "x"}, :b, 3], "a list of length 3"}
          ] do
        error = assert_raise ArgumentError, fn -> VFS.Memory.new(list) end

        assert error.message ==
                 @expects <> shown <> ". Convert a list of {path, contents} pairs with Map.new/1."
      end
    end

    test "an empty list and an improper list get no Map.new/1 hint" do
      # Map.new/1 on an improper list raises, and the hint's "list of
      # pairs" does not describe an empty one.
      for {list, shown} <- [{[], "an empty list"}, {[{"/a", "x"} | :tail], "an improper list"}] do
        error = assert_raise ArgumentError, fn -> VFS.Memory.new(list) end
        assert error.message == @expects <> shown
      end
    end

    test "an existing backend passed as the seed is refused" do
      error = assert_raise ArgumentError, fn -> VFS.Memory.new(VFS.Memory.new()) end
      assert error.message == @expects <> "a %VFS.Memory{} struct"
    end

    test "every other kind of term is described by shape, never by content" do
      for {value, shown} <- [
            {nil, "nil"},
            {:files, ":files"},
            {true, "true"},
            {"/a.txt", "a binary of byte_size 6"},
            {<<1::3>>, "a bitstring of bit_size 3"},
            {42, "an integer"},
            {4.2, "a float"},
            {{"/a", "x"}, "a tuple of size 2"},
            {fn -> :ok end, "a function"},
            {self(), "a pid"},
            {make_ref(), "a reference"},
            {hd(Port.list()), "a port"},
            {1..3, "a %Range{} struct"},
            {MapSet.new([{"/a", "x"}]), "a %MapSet{} struct"},
            {Stream.map([{"/a", "x"}], & &1), "a %Stream{} struct"},
            {%URI{}, "a %URI{} struct"}
          ] do
        error = assert_raise ArgumentError, fn -> VFS.Memory.new(value) end
        assert error.message == @expects <> shown
      end
    end

    test "a relative seed path shows the offending path" do
      error = assert_raise ArgumentError, fn -> VFS.Memory.new(%{"notes.txt" => "x"}) end

      assert error.message ==
               "VFS.Memory.new/1 seed paths must be absolute (start with `/`), " <>
                 "got: \"notes.txt\""
    end

    test "an empty seed path is reported as a relative path" do
      error = assert_raise ArgumentError, fn -> VFS.Memory.new(%{"" => "x"}) end
      assert error.message =~ ~s|must be absolute (start with `/`), got: ""|
    end

    test "a non-binary seed path is described" do
      error = assert_raise ArgumentError, fn -> VFS.Memory.new(%{:notes => "x"}) end
      assert error.message == "VFS.Memory.new/1 seed keys must be path binaries, got: :notes"

      error = assert_raise ArgumentError, fn -> VFS.Memory.new(%{{"/a", "b"} => "x"}) end

      assert error.message ==
               "VFS.Memory.new/1 seed keys must be path binaries, got: a tuple of size 2"
    end

    test "a non-binary seed value names the path and the value's shape, not its content" do
      error = assert_raise ArgumentError, fn -> VFS.Memory.new(%{"/.env" => ["KEY=secret"]}) end

      assert error.message ==
               "VFS.Memory.new/1 seed value for \"/.env\" must be a binary, " <>
                 "got: a list of length 1"

      for {value, shown} <- [
            {%{"b" => "c"}, "a plain map of size 1"},
            {%{}, "an empty plain map"},
            {:some_atom, "an atom"},
            {nil, "nil"},
            {true, "true"},
            {{:ok, "x"}, "a tuple of size 2"},
            {%URI{}, "a %URI{} struct"}
          ] do
        error = assert_raise ArgumentError, fn -> VFS.Memory.new(%{"/a" => value}) end

        assert error.message ==
                 "VFS.Memory.new/1 seed value for \"/a\" must be a binary, got: " <> shown
      end
    end

    test "a map as a seed value or seed key never has its keys printed" do
      # A decoded JSON object passed as file contents: its keys are data.
      secret = %{"sk-live-SECRETSECRET" => 1}

      error = assert_raise ArgumentError, fn -> VFS.Memory.new(%{"/a" => secret}) end

      assert error.message ==
               "VFS.Memory.new/1 seed value for \"/a\" must be a binary, " <>
                 "got: a plain map of size 1"

      error = assert_raise ArgumentError, fn -> VFS.Memory.new(%{secret => "x"}) end

      assert error.message ==
               "VFS.Memory.new/1 seed keys must be path binaries, got: a plain map of size 1"
    end

    test "an atom as a seed value is not printed; as a seed key it is" do
      error = assert_raise ArgumentError, fn -> VFS.Memory.new(%{"/a" => :"sk-live-x"}) end
      assert error.message =~ "must be a binary, got: an atom"
      refute error.message =~ "sk-live"

      error = assert_raise ArgumentError, fn -> VFS.Memory.new(%{:notes => "x"}) end
      assert error.message =~ "got: :notes"
    end

    test "a conflict between long paths stays bounded and tells the two paths apart" do
      parent = "/" <> String.duplicate("p", 50_000)
      child = parent <> "/" <> String.duplicate("d", 50_000) <> "/leaf.txt"

      error =
        assert_raise ArgumentError, fn -> VFS.Memory.new(%{parent => "f", child => "c"}) end

      assert byte_size(error.message) < 1_000

      shown_parent = ~s|"/| <> String.duplicate("p", 99) <> ~s|" <> ...|

      assert error.message ==
               "VFS.Memory.new/1 seed has conflicting paths: #{shown_parent} " <>
                 "(#{byte_size(parent)} bytes) is a file but a path of #{byte_size(child)} bytes " <>
                 "under it, ending in \"leaf.txt\", places a child under it. " <>
                 "A path cannot be both a file and a directory."
    end

    test "a conflict whose long child ends in a long segment is still bounded" do
      parent = "/" <> String.duplicate("p", 50_000)
      child = parent <> "/" <> String.duplicate("😀", 50_000)

      error =
        assert_raise ArgumentError, fn -> VFS.Memory.new(%{parent => "f", child => "c"}) end

      assert byte_size(error.message) < 1_000
      assert String.valid?(error.message)
    end

    test "a conflict where only the child is long shows both paths as usual" do
      child = "/a/" <> String.duplicate("d", 50_000)
      error = assert_raise ArgumentError, fn -> VFS.Memory.new(%{"/a" => "f", child => "c"}) end

      assert error.message ==
               "VFS.Memory.new/1 seed has conflicting paths: \"/a\" is a file but " <>
                 ~s|"/a/| <>
                 String.duplicate("d", 97) <>
                 ~s|" <> ... places a child under it. | <>
                 "A path cannot be both a file and a directory."
    end

    test "root as a file and conflicting paths use the same prefix" do
      error = assert_raise ArgumentError, fn -> VFS.Memory.new(%{"/" => "x"}) end

      assert error.message ==
               "VFS.Memory.new/1 seed cannot contain \"/\" as a file — root is always a directory."

      error = assert_raise ArgumentError, fn -> VFS.Memory.new(%{"/a" => "f", "/a/b" => "c"}) end

      assert error.message ==
               "VFS.Memory.new/1 seed has conflicting paths: \"/a\" is a file but \"/a/b\" " <>
                 "places a child under it. A path cannot be both a file and a directory."
    end

    test "a long path is cut at a fixed size without splitting a UTF-8 character" do
      # 4-byte characters at every alignment relative to the cut.
      for pad <- 0..3 do
        path = String.duplicate("a", pad) <> String.duplicate("😀", 500)
        error = assert_raise ArgumentError, fn -> VFS.Memory.new(%{path => "x"}) end
        assert String.valid?(error.message)
        assert String.ends_with?(error.message, "...")
        assert byte_size(error.message) < 500
      end
    end

    test "a path that renders to exactly the size limit is shown whole" do
      # 100 characters (inspect's printable limit) rendering to 300 bytes
      # with the quotes: the largest path that must not be cut.
      path = String.duplicate("日", 99) <> "a"
      assert byte_size(inspect(path)) == 300

      error = assert_raise ArgumentError, fn -> VFS.Memory.new(%{path => "x"}) end
      assert String.ends_with?(error.message, "got: " <> inspect(path))

      one_byte_over = String.duplicate("日", 99) <> "é"
      error = assert_raise ArgumentError, fn -> VFS.Memory.new(%{one_byte_over => "x"}) end
      assert String.ends_with?(error.message, String.duplicate("日", 99) <> "é...")
    end

    test "the reviewer's repro: a 5 MB non-binary value gives a short message" do
      seed = %{"/a" => List.duplicate(String.duplicate("s", 100_000), 50)}
      error = assert_raise ArgumentError, fn -> VFS.Memory.new(seed) end
      assert byte_size(error.message) < 200
    end
  end

  describe "capabilities" do
    test "reports :read, :write, :mkdir and :append" do
      caps = VFS.capabilities(VFS.Memory.new())
      assert MapSet.equal?(caps, MapSet.new([:read, :write, :mkdir, :append]))
    end
  end

  describe "rm of root with :recursive" do
    test "wipes everything to a fresh empty backend" do
      {:ok, fs} = VFS.write_file(VFS.Memory.new(), "/a/b", "x")
      {:ok, fs} = VFS.rm(fs, "/", recursive: true)
      assert fs == VFS.Memory.new()
    end

    test "rm on root without :recursive returns :eisdir error" do
      assert {:error, %VFS.Error{kind: :eisdir}} = VFS.rm(VFS.Memory.new(), "/")
    end
  end

  describe "rm_recursive with explicit dirs" do
    test "removes empty mkdir'd dirs from the dirs MapSet" do
      fs = VFS.Memory.new()
      {:ok, fs} = VFS.mkdir(fs, "/d/sub", parents: true)
      assert MapSet.member?(fs.dirs, "/d/sub")
      assert MapSet.member?(fs.dirs, "/d")

      {:ok, fs} = VFS.rm(fs, "/d", recursive: true)
      refute MapSet.member?(fs.dirs, "/d/sub")
      refute MapSet.member?(fs.dirs, "/d")
    end
  end

  describe "mkdir -p hits already-existing intermediates" do
    test "no-ops on dirs that already exist on the path" do
      fs = VFS.Memory.new()
      {:ok, fs} = VFS.mkdir(fs, "/a")
      {:ok, fs} = VFS.mkdir(fs, "/a/b/c", parents: true)
      {:ok, stat, _} = VFS.stat(fs, "/a/b/c")
      assert stat.type == :directory
    end

    test "with implicit dir as intermediate" do
      fs = VFS.Memory.new()
      {:ok, fs} = VFS.write_file(fs, "/d/x", "")
      {:ok, fs} = VFS.mkdir(fs, "/d/sub/inner", parents: true)
      {:ok, stat, _} = VFS.stat(fs, "/d/sub/inner")
      assert stat.type == :directory
    end
  end

  describe "stream_read empty content" do
    test "yields an empty stream for an empty file" do
      fs = VFS.Memory.new()
      {:ok, fs} = VFS.write_file(fs, "/empty", "")
      {:ok, stream, _} = VFS.stream_read(fs, "/empty")
      assert Enum.to_list(stream) == []
    end
  end

  describe "stream_read invalid options" do
    test "negative byte_range start returns :einval error" do
      fs = VFS.Memory.new()
      {:ok, fs} = VFS.write_file(fs, "/x", "abc")
      assert {:error, %VFS.Error{kind: :einval}} = VFS.stream_read(fs, "/x", byte_range: {-1, 5})
    end

    test "chunk_size of 0 returns :einval error" do
      fs = VFS.Memory.new()
      {:ok, fs} = VFS.write_file(fs, "/x", "abc")
      assert {:error, %VFS.Error{kind: :einval}} = VFS.stream_read(fs, "/x", chunk_size: 0)
    end

    test "negative chunk_size returns :einval error" do
      fs = VFS.Memory.new()
      {:ok, fs} = VFS.write_file(fs, "/x", "abc")
      assert {:error, %VFS.Error{kind: :einval}} = VFS.stream_read(fs, "/x", chunk_size: -1)
    end

    test "byte_range start past EOF yields an empty stream" do
      fs = VFS.Memory.new()
      {:ok, fs} = VFS.write_file(fs, "/x", "abc")
      {:ok, stream, _} = VFS.stream_read(fs, "/x", byte_range: {100, 5})
      assert Enum.to_list(stream) == []
    end

    test "line_range with first < 1 returns :einval error" do
      fs = VFS.Memory.new()
      {:ok, fs} = VFS.write_file(fs, "/x", "a\nb\n")

      assert {:error, %VFS.Error{kind: :einval}} =
               VFS.stream_read(fs, "/x", line_range: {0, 1})
    end

    test "line_range with malformed last returns :einval error" do
      fs = VFS.Memory.new()
      {:ok, fs} = VFS.write_file(fs, "/x", "a\nb\n")

      assert {:error, %VFS.Error{kind: :einval}} =
               VFS.stream_read(fs, "/x", line_range: {1, :bogus})
    end
  end

  describe "directory edge cases" do
    test "readdir on a file returns :enotdir error" do
      {:ok, fs} = VFS.write_file(VFS.Memory.new(), "/file", "")
      assert {:error, %VFS.Error{kind: :enotdir}} = VFS.readdir(fs, "/file")
    end

    test "stream_read on a directory returns :eisdir error" do
      {:ok, fs} = VFS.write_file(VFS.Memory.new(), "/d/x", "")
      assert {:error, %VFS.Error{kind: :eisdir}} = VFS.stream_read(fs, "/d")
    end
  end
end
