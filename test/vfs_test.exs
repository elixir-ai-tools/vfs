defmodule VFSTest do
  @moduledoc """
  Mount-table-specific behavior. Conformance tests for `%VFS{}` as a
  `VFS.Mountable` live in `VFS.MountTableConformanceTest`.
  """
  use ExUnit.Case, async: true

  alias VFS.Error

  doctest VFS

  describe "new/0" do
    test "returns an empty mount table" do
      assert %VFS{mounts: []} = VFS.new()
    end

    test "the canonical pattern is `VFS.new() |> VFS.mount(...)`" do
      fs = VFS.new() |> VFS.mount("/", VFS.Memory.new(%{"/foo" => "bar"}))
      assert {:ok, "bar", _fs} = VFS.read_file(fs, "/foo")
    end
  end

  describe "mount/3" do
    test "longest-prefix routing dispatches to the right backend" do
      a = VFS.Memory.new(%{"/in_a" => "from_a"})
      b = VFS.Memory.new(%{"/in_b" => "from_b"})

      fs =
        VFS.new()
        |> VFS.mount("/", a)
        |> VFS.mount("/sub", b)

      assert {:ok, "from_a", _} = VFS.read_file(fs, "/in_a")
      assert {:ok, "from_b", _} = VFS.read_file(fs, "/sub/in_b")
    end

    test "remounting the same point replaces the backend" do
      a = VFS.Memory.new(%{"/x" => "from_a"})
      b = VFS.Memory.new(%{"/x" => "from_b"})

      fs = VFS.new() |> VFS.mount("/", a) |> VFS.mount("/", b)

      assert {:ok, "from_b", _} = VFS.read_file(fs, "/x")
    end

    test "mounts are sorted longest-first" do
      fs =
        VFS.new()
        |> VFS.mount("/", VFS.Memory.new())
        |> VFS.mount("/a", VFS.Memory.new())
        |> VFS.mount("/a/b/c", VFS.Memory.new())
        |> VFS.mount("/a/b", VFS.Memory.new())

      assert ["/a/b/c", "/a/b", "/a", "/"] == Enum.map(VFS.mounts(fs), &elem(&1, 0))
    end

    test "rejects structs that do not implement VFS.Mountable" do
      assert_raise ArgumentError, ~r/does not implement the VFS\.Mountable protocol/, fn ->
        VFS.mount(VFS.new(), "/uri", %URI{})
      end
    end

    test "a plain map of files says a filesystem is expected and points to VFS.Memory.new/1" do
      error =
        assert_raise ArgumentError, fn ->
          VFS.mount(VFS.new(), "/data", %{"/a.txt" => "x"})
        end

      assert error.message ==
               "VFS.mount/3 expects a filesystem (a struct that implements VFS.Mountable) " <>
                 "as its third argument, got: a plain map of size 1 with keys \"/a.txt\". " <>
                 "To mount a map of files, build a filesystem from it with VFS.Memory.new/1."
    end

    test "a plain map shows a sample of its keys and never its values" do
      files = Map.new(1..5, &{"/file-#{&1}", "CONTENTS-#{&1}"})
      error = assert_raise ArgumentError, fn -> VFS.mount(VFS.new(), "/data", files) end

      assert error.message =~
               ~s|got: a plain map of size 5 with keys "/file-1", "/file-2", "/file-3", ...|

      refute error.message =~ "CONTENTS"

      three = %{"/a" => "1", "/b" => "2", "/c" => "3"}
      error = assert_raise ArgumentError, fn -> VFS.mount(VFS.new(), "/data", three) end
      assert error.message =~ ~s|got: a plain map of size 3 with keys "/a", "/b", "/c". To mount|

      four = Map.put(three, "/d", "4")
      error = assert_raise ArgumentError, fn -> VFS.mount(VFS.new(), "/data", four) end
      assert error.message =~ ~s|of size 4 with keys "/a", "/b", "/c", .... To mount|

      error = assert_raise ArgumentError, fn -> VFS.mount(VFS.new(), "/data", %{}) end
      assert error.message =~ "got: an empty plain map. To mount"

      error = assert_raise ArgumentError, fn -> VFS.mount(VFS.new(), "/data", %{{1, 2} => 3}) end
      assert error.message =~ "got: a plain map of size 1 with keys a tuple of size 2. To mount"
    end

    test "a map used as a key of the mounted map is not expanded" do
      # Only the top-level map is a candidate seed whose keys are paths.
      # A map nested as a key is data, and expanding it would fan out.
      nested = %{%{"inner-key" => 1, %{"deeper-key" => 1} => 2} => "x", :atom_key => "y"}
      error = assert_raise ArgumentError, fn -> VFS.mount(VFS.new(), "/data", nested) end

      assert error.message =~
               "got: a plain map of size 2 with keys :atom_key, a plain map of size 2. To mount"

      refute error.message =~ "inner-key"
      refute error.message =~ "deeper-key"
    end

    test "a list, a binary, an atom and nil say a filesystem is expected and describe the value" do
      for {value, shown} <- [
            {[{"/a.txt", "x"}],
             "a list of length 1 whose elements look like {path, contents} pairs"},
            {"/a.txt", "a binary of byte_size 6"},
            {:memory, ":memory"},
            {nil, "nil"}
          ] do
        error = assert_raise ArgumentError, fn -> VFS.mount(VFS.new(), "/data", value) end

        assert error.message ==
                 "VFS.mount/3 expects a filesystem (a struct that implements VFS.Mountable, " <>
                   "such as VFS.Memory.new/1 returns) as its third argument, got: #{shown}"
      end
    end

    test "a huge plain map does not produce a huge message" do
      huge = Map.new(1..10_000, &{"/file-#{&1}", String.duplicate("x", 10_000)})
      error = assert_raise ArgumentError, fn -> VFS.mount(VFS.new(), "/data", huge) end
      assert byte_size(error.message) < 2_000
    end

    test "a rejected backend leaves no mount behind and correct calls are unchanged" do
      fs = VFS.new()
      assert_raise ArgumentError, fn -> VFS.mount(fs, "/data", %{}) end
      assert VFS.mounts(fs) == []

      mem = VFS.Memory.new(%{"/a.txt" => "x"})
      assert [{"/data", ^mem}] = fs |> VFS.mount("/data", mem) |> VFS.mounts()
    end
  end

  describe "umount/2" do
    test "removes the named mount" do
      fs = VFS.new() |> VFS.mount("/", VFS.Memory.new(%{"/x" => "y"})) |> VFS.umount("/")
      assert %VFS{mounts: []} = fs
    end

    test "no-op for unknown mount" do
      fs = VFS.new() |> VFS.mount("/", VFS.Memory.new(%{"/x" => "y"}))
      assert VFS.mounts(fs) == VFS.mounts(VFS.umount(fs, "/nope"))
    end
  end

  describe "synthetic mountpoint directories" do
    test "stat of a strict prefix of a mountpoint returns synthetic directory" do
      fs = VFS.new() |> VFS.mount("/a/b/c", VFS.Memory.new())

      {:ok, stat, _fs} = VFS.stat(fs, "/")
      assert stat.type == :directory

      {:ok, stat, _fs} = VFS.stat(fs, "/a")
      assert stat.type == :directory

      {:ok, stat, _fs} = VFS.stat(fs, "/a/b")
      assert stat.type == :directory
    end

    test "readdir of synthetic dir lists mountpoint names" do
      fs = VFS.new() |> VFS.mount("/repo", VFS.Memory.new()) |> VFS.mount("/tmp", VFS.Memory.new())

      {:ok, names, _fs} = VFS.readdir(fs, "/")
      assert Enum.sort(names) == ["repo", "tmp"]
    end

    test "readdir merges real entries with synthetic mountpoint entries" do
      root = VFS.Memory.new(%{"/already_here" => ""})
      fs = VFS.new() |> VFS.mount("/", root) |> VFS.mount("/git", VFS.Memory.new())

      {:ok, names, _fs} = VFS.readdir(fs, "/")
      assert "already_here" in names
      assert "git" in names
    end

    test "stat falls back to synthetic directory when path is a strict mount prefix" do
      fs =
        VFS.new()
        |> VFS.mount("/", VFS.Memory.new())
        |> VFS.mount("/something/deep", VFS.Memory.new())

      {:ok, stat, _} = VFS.stat(fs, "/something")
      assert stat.type == :directory
    end

    test "readdir falls back to synthetic children when backend says :enoent" do
      fs =
        VFS.new()
        |> VFS.mount("/", VFS.Memory.new())
        |> VFS.mount("/foo/deep", VFS.Memory.new())

      {:ok, names, _} = VFS.readdir(fs, "/foo")
      assert names == ["deep"]
    end
  end

  describe "walk across mounts" do
    test "yields entries from every mount" do
      fs =
        VFS.new()
        |> VFS.mount("/a", VFS.Memory.new(%{"/x" => "1"}))
        |> VFS.mount("/b", VFS.Memory.new(%{"/y" => "2"}))

      paths = fs |> VFS.walk("/") |> Enum.map(&elem(&1, 0)) |> Enum.sort()
      assert paths == ["/a/x", "/b/y"]
    end

    test "rooted walk only yields entries under the root" do
      fs =
        VFS.new()
        |> VFS.mount("/a", VFS.Memory.new(%{"/x" => "1"}))
        |> VFS.mount("/b", VFS.Memory.new(%{"/y" => "2"}))

      paths = fs |> VFS.walk("/a") |> Enum.map(&elem(&1, 0)) |> Enum.sort()
      assert paths == ["/a/x"]
    end

    test "walking under a sub-path of a mount descends into that backend" do
      fs =
        VFS.new()
        |> VFS.mount("/", VFS.Memory.new(%{"/sub/a" => "1", "/sub/b" => "2", "/elsewhere" => "x"}))

      paths = fs |> VFS.walk("/sub") |> Enum.map(&elem(&1, 0)) |> Enum.sort()
      assert paths == ["/sub/a", "/sub/b"]
    end
  end

  describe "capabilities/1" do
    test "intersection of all mount capabilities" do
      fs =
        VFS.new()
        |> VFS.mount("/r", VFS.Test.LazyFake.new(%{"/x" => ""}))
        |> VFS.mount("/w", VFS.Memory.new())

      caps = VFS.capabilities(fs)
      assert MapSet.member?(caps, :read)
      refute MapSet.member?(caps, :write)
    end

    test "empty mount table has empty capabilities" do
      assert VFS.capabilities(VFS.new()) == MapSet.new()
    end

    test "single-mount table equals that mount's capabilities" do
      fs = VFS.new() |> VFS.mount("/", VFS.Memory.new())
      assert VFS.capabilities(fs) == VFS.capabilities(VFS.Memory.new())
    end
  end

  describe "no-mount routing" do
    test "operations on an empty mount table return :enoent" do
      fs = VFS.new()
      assert {:error, %Error{kind: :enoent}} = VFS.read_file(fs, "/x")
      assert {:error, %Error{kind: :enoent}} = VFS.write_file(fs, "/x", "")
      assert {:error, %Error{kind: :enoent}} = VFS.rm(fs, "/x")
      assert {:error, %Error{kind: :enoent}} = VFS.stream_read(fs, "/x")
    end

    test "exists?/2 on a mount-table fall-through returns synthetic-aware boolean" do
      fs = VFS.new() |> VFS.mount("/git", VFS.Memory.new())
      assert {true, _} = VFS.exists?(fs, "/")
      assert {false, _} = VFS.exists?(fs, "/nope")
    end
  end

  describe "assert_implemented!/1" do
    test "returns :ok when the value implements VFS.Mountable" do
      assert :ok = VFS.assert_implemented!(VFS.new())
      assert :ok = VFS.assert_implemented!(VFS.Memory.new())
    end

    test "raises ArgumentError with a helpful message otherwise" do
      assert_raise ArgumentError, ~r/does not implement the VFS\.Mountable protocol/, fn ->
        VFS.assert_implemented!(%URI{})
      end
    end

    test "handles non-struct values" do
      assert_raise ArgumentError, ~r/does not implement the VFS\.Mountable protocol/, fn ->
        VFS.assert_implemented!(:not_a_struct)
      end
    end
  end

  describe "error pass-through from leaf backends" do
    test "readdir error other than :enoent passes through" do
      fs = VFS.new() |> VFS.mount("/", VFS.Test.UnreadableDir.new())
      assert {:error, %Error{kind: :eacces}} = VFS.readdir(fs, "/borked")
    end

    test "stat error other than :enoent passes through with mount attached" do
      fs = VFS.new() |> VFS.mount("/", VFS.Test.UnreadableDir.new())
      assert {:error, %Error{kind: :eacces, mount: "/"}} = VFS.stat(fs, "/locked")
    end
  end

  describe "synthetic stat under a mount that has the path" do
    test "real stat from backend wins over synthetic" do
      fs =
        VFS.new()
        |> VFS.mount("/", VFS.Memory.new(%{"/foo" => "data"}))
        |> VFS.mount("/foo/sub", VFS.Memory.new())

      {:ok, stat, _} = VFS.stat(fs, "/foo")
      assert stat.type == :regular
    end
  end

  describe "materialize across mounts" do
    test "fans out to every mount and threads state back" do
      fs =
        VFS.new()
        |> VFS.mount("/r", VFS.Test.LazyFake.new(%{"/a" => "1"}))
        |> VFS.mount("/m", VFS.Memory.new())

      {:ok, fs2} = VFS.materialize(fs)
      {:ok, _, fs3} = VFS.read_file(fs2, "/r/a")

      lazy = fs3.mounts |> Enum.find(fn {p, _} -> p == "/r" end) |> elem(1)
      assert lazy.hits == 1
      assert lazy.misses == 0
    end

    test "halts and propagates the first error with mount attached" do
      fs =
        VFS.new()
        |> VFS.mount("/r", VFS.Test.MaterializeFails.new())
        |> VFS.mount("/m", VFS.Memory.new())

      assert {:error, %Error{kind: :eio, mount: "/r"}} = VFS.materialize(fs)
    end
  end
end

defmodule VFS.MountTableConformanceTest do
  @moduledoc false
  # Run the full conformance suite against `%VFS{}` itself.
  use VFS.ConformanceCase,
    backend: fn -> VFS.new() |> VFS.mount("/", VFS.Memory.new()) end,
    capabilities: [:read, :write, :mkdir]
end
