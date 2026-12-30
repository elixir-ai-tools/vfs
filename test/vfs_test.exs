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

  # A path with a mount below it is a directory to every op — see
  # "Synthetic directories" in the VFS moduledoc. The contract property
  # lives in test/vfs/contracts_test.exs; these name each return path.
  describe "synthetic directories: ops that treat the path as a file" do
    setup do
      fs =
        VFS.new()
        |> VFS.mount("/", VFS.Memory.new(%{"/a" => "A"}))
        |> VFS.mount("/x/y", VFS.Memory.new(%{"/k" => "K"}))

      %{fs: fs, unrooted: VFS.umount(fs, "/")}
    end

    test "read_file / stream_read are :eisdir, in the user's path, with the covering mount",
         %{fs: fs} do
      assert {:error, %Error{kind: :eisdir, path: "/x", mount: "/"} = err} =
               VFS.read_file(fs, "/x")

      assert Exception.message(err) == ":eisdir at /x"
      assert {:error, %Error{kind: :eisdir, path: "/x", mount: "/"}} = VFS.stream_read(fs, "/x")
    end

    test "read_file is :eisdir with no mount attached when nothing covers the path",
         %{unrooted: fs} do
      assert {:error, %Error{kind: :eisdir, path: "/x", mount: nil}} = VFS.read_file(fs, "/x")
      assert {:error, %Error{kind: :eisdir, path: "/", mount: nil}} = VFS.read_file(fs, "/")
    end

    test "write_file is :eisdir and leaves every backend untouched", %{fs: fs, unrooted: unrooted} do
      assert {:error, %Error{kind: :eisdir, path: "/x", mount: "/"}} =
               VFS.write_file(fs, "/x", "boom")

      assert {:error, %Error{kind: :eisdir, path: "/x", mount: nil}} =
               VFS.write_file(unrooted, "/x", "boom")

      assert {:ok, "K", _} = VFS.read_file(fs, "/x/y/k")
      assert fs |> VFS.walk("/") |> Enum.map(&elem(&1, 0)) |> Enum.sort() == ["/a", "/x/y/k"]
    end

    test "paths that merely share a string prefix with a mountpoint are not synthetic" do
      fs =
        VFS.new()
        |> VFS.mount("/", VFS.Memory.new())
        |> VFS.mount("/xy/z", VFS.Memory.new())
        |> VFS.mount("/ab/c", VFS.Memory.new())

      # "/xy/z" starts with "/x", and "/ab/c" has a "/" right where
      # "/zz" ends — neither makes the shorter path a directory.
      for path <- ["/x", "/zz", "/xy/zz", "/xy/z"] do
        refute VFS.__synthetic_dir__(fs, path), "#{path} is not above any mount"
      end

      assert VFS.__synthetic_dir__(fs, "/xy")
      assert VFS.__synthetic_dir__(fs, "/")

      assert {:error, %Error{kind: :enoent}} = VFS.stat(fs, "/x")
      assert {:ok, fs} = VFS.write_file(fs, "/x", "a file")
      assert {:ok, "a file", fs} = VFS.read_file(fs, "/x")
      assert {:ok, _fs} = VFS.write_file(fs, "/zz", "a file")
    end

    test "a nested mount table answers for its own synthetic directories" do
      inner = VFS.new() |> VFS.mount("/deep/er", VFS.Memory.new(%{"/k" => "K"}))
      fs = VFS.new() |> VFS.mount("/in", inner)

      for path <- ["/in", "/in/deep"] do
        assert {:ok, %VFS.Stat{type: :directory}, _} = VFS.stat(fs, path)

        assert {:error, %Error{kind: :eisdir, path: ^path, mount: "/in"}} =
                 VFS.write_file(fs, path, "boom")

        assert {:error, %Error{kind: :eisdir, path: ^path, mount: "/in"}} =
                 VFS.read_file(fs, path)
      end
    end
  end

  describe "synthetic directories: mkdir" do
    setup do
      fs =
        VFS.new()
        |> VFS.mount("/", VFS.Memory.new(%{"/a" => "A"}))
        |> VFS.mount("/x/y", VFS.Memory.new(%{"/k" => "K"}))

      %{fs: fs, unrooted: VFS.umount(fs, "/")}
    end

    test "mkdir is :eexist", %{fs: fs, unrooted: unrooted} do
      assert {:error, %Error{kind: :eexist, path: "/x", mount: "/"}} = VFS.mkdir(fs, "/x")
      assert {:error, %Error{kind: :eexist, path: "/x", mount: nil}} = VFS.mkdir(unrooted, "/x")
    end

    test "mkdir parents: true is a success no-op that creates nothing in any backend",
         %{fs: fs, unrooted: unrooted} do
      assert {:ok, ^fs} = VFS.mkdir(fs, "/x", parents: true)
      assert {:ok, ^unrooted} = VFS.mkdir(unrooted, "/x", parents: true)
    end

    test "a synthetic directory is an existing parent: plain mkdir of a child succeeds",
         %{fs: fs} do
      assert {:ok, fs} = VFS.mkdir(fs, "/x/new")
      assert {:ok, %VFS.Stat{type: :directory}, fs} = VFS.stat(fs, "/x/new")
      assert {:ok, ["new", "y"], fs} = VFS.readdir(fs, "/x")
      assert {:error, %Error{kind: :eexist}} = VFS.mkdir(fs, "/x/new")
    end

    test "plain mkdir under a parent that exists nowhere is still :enoent", %{fs: fs} do
      assert {:error, %Error{kind: :enoent, path: "/nope/new", mount: "/"}} =
               VFS.mkdir(fs, "/nope/new")

      # One level too deep: "/x" is synthetic, "/x/gone" is not.
      assert {:error, %Error{kind: :enoent, path: "/x/gone/new", mount: "/"}} =
               VFS.mkdir(fs, "/x/gone/new")
    end
  end

  describe "synthetic directories: rm" do
    setup do
      fs =
        VFS.new()
        |> VFS.mount("/", VFS.Memory.new(%{"/x/f" => "F"}))
        |> VFS.mount("/x/y", VFS.Memory.new(%{"/k" => "K"}))

      %{fs: fs, unrooted: VFS.umount(fs, "/")}
    end

    test "rm without :recursive is :eisdir", %{fs: fs, unrooted: unrooted} do
      assert {:error, %Error{kind: :eisdir, path: "/x", mount: "/"}} = VFS.rm(fs, "/x")
      assert {:error, %Error{kind: :eisdir, path: "/x", mount: nil}} = VFS.rm(unrooted, "/x")
    end

    test "rm recursive: true is :exdev and removes nothing, in any backend",
         %{fs: fs, unrooted: unrooted} do
      assert {:error, %Error{kind: :exdev, path: "/x", mount: "/"} = err} =
               VFS.rm(fs, "/x", recursive: true)

      assert Exception.message(err) =~ "a mount sits below this path"
      assert Exception.message(err) =~ "mount boundary"

      assert {:error, %Error{kind: :exdev, path: "/x", mount: nil}} =
               VFS.rm(unrooted, "/x", recursive: true)

      assert {:error, %Error{kind: :exdev, path: "/"}} = VFS.rm(fs, "/", recursive: true)

      # The outer backend's own content under /x survives too — the
      # refusal is total, not "remove what the outer mount holds".
      assert {:ok, "F", _} = VFS.read_file(fs, "/x/f")
      assert {:ok, "K", _} = VFS.read_file(fs, "/x/y/k")
    end

    test "each mount's contents remain individually removable", %{fs: fs} do
      assert {:ok, fs} = VFS.rm(fs, "/x/f")
      assert {:ok, fs} = VFS.rm(fs, "/x/y", recursive: true)
      assert Enum.to_list(VFS.walk(fs, "/")) == []
      # ...but the directories the mount implies are still there.
      assert {:ok, %VFS.Stat{type: :directory}, _} = VFS.stat(fs, "/x")
    end
  end

  describe "synthetic directories: a backend entry at the same path" do
    test "a backend FILE is shadowed by the mounts below it — every op says directory" do
      fs =
        VFS.new()
        |> VFS.mount("/", VFS.Memory.new(%{"/foo" => "data"}))
        |> VFS.mount("/foo/sub", VFS.Memory.new(%{"/k" => "K"}))

      assert {true, _} = VFS.exists?(fs, "/foo")
      assert {:ok, %VFS.Stat{type: :directory, size: 0}, _} = VFS.stat(fs, "/foo")
      assert {:ok, ["sub"], _} = VFS.readdir(fs, "/foo")
      assert {:error, %Error{kind: :eisdir}} = VFS.read_file(fs, "/foo")
      assert fs |> VFS.walk("/") |> Enum.map(&elem(&1, 0)) == ["/foo/sub/k"]
      assert fs |> VFS.walk("/foo") |> Enum.map(&elem(&1, 0)) == ["/foo/sub/k"]
      assert {:error, %Error{kind: :eisdir}} = VFS.rm(fs, "/foo")

      # Shadowed, not destroyed: removing the mount reveals it again.
      assert {:ok, "data", _} = fs |> VFS.umount("/foo/sub") |> VFS.read_file("/foo")
    end

    test "a backend file above a deeper synthetic directory does not hide it" do
      fs =
        VFS.new()
        |> VFS.mount("/", VFS.Memory.new(%{"/foo" => "data"}))
        |> VFS.mount("/foo/sub/deep", VFS.Memory.new())

      assert {:ok, %VFS.Stat{type: :directory}, _} = VFS.stat(fs, "/foo/sub")
      assert {:ok, ["deep"], _} = VFS.readdir(fs, "/foo/sub")
    end

    test "a backend DIRECTORY merges: its own stat wins, listings combine" do
      {:ok, root} = VFS.Mountable.mkdir(VFS.Memory.new(), "/foo", [])
      {:ok, real_stat, _} = VFS.Mountable.stat(root, "/foo")

      fs = VFS.new() |> VFS.mount("/", root) |> VFS.mount("/foo/sub", VFS.Memory.new())
      {:ok, fs} = VFS.write_file(fs, "/foo/file", "x")

      assert {:ok, ^real_stat, _} = VFS.stat(fs, "/foo")
      assert real_stat.mtime != DateTime.from_unix!(0)
      assert {:ok, ["file", "sub"], _} = VFS.readdir(fs, "/foo")

      # walk keeps the backend's directory entry when asked for directories.
      dirs =
        for {path, %VFS.Stat{type: :directory}} <- VFS.walk(fs, "/", include_dirs: true), do: path

      assert "/foo" in dirs
    end

    test "a regular file with no mount below it is still a regular file" do
      fs =
        VFS.new()
        |> VFS.mount("/", VFS.Memory.new(%{"/foo" => "data"}))
        |> VFS.mount("/other/sub", VFS.Memory.new())

      assert {:ok, %VFS.Stat{type: :regular, size: 4}, _} = VFS.stat(fs, "/foo")
    end

    test "a backend stat error does not un-make a synthetic directory" do
      fs =
        VFS.new()
        |> VFS.mount("/", VFS.Test.UnreadableDir.new())
        |> VFS.mount("/locked/sub", VFS.Memory.new())

      assert {:ok, %VFS.Stat{type: :directory}, _} = VFS.stat(fs, "/locked")
      assert {:ok, ["sub"], _} = VFS.readdir(fs, "/locked")
    end

    test "a backend readdir error other than :enoent / :enotdir still surfaces" do
      # /borked is a real directory in the backend whose listing fails:
      # answering with only the synthetic names would silently drop its
      # real entries.
      fs =
        VFS.new()
        |> VFS.mount("/", VFS.Test.UnreadableDir.new())
        |> VFS.mount("/borked/sub", VFS.Memory.new())

      assert {:error, %Error{kind: :eacces, path: "/borked", mount: "/"}} =
               VFS.readdir(fs, "/borked")
    end
  end

  describe "synthetic directories: under a read-only covering mount" do
    test "the mount table answers before the covering mount: :eisdir / :eexist / :exdev, not :erofs" do
      fs =
        VFS.new()
        |> VFS.mount("/", VFS.Test.GitFake.commit(%{"/a" => "A"}))
        |> VFS.mount("/x/y", VFS.Memory.new())

      assert {:error, %Error{kind: :eisdir, mount: "/"}} = VFS.write_file(fs, "/x", "boom")
      assert {:error, %Error{kind: :eexist, mount: "/"}} = VFS.mkdir(fs, "/x")
      assert {:ok, ^fs} = VFS.mkdir(fs, "/x", parents: true)
      assert {:error, %Error{kind: :eisdir, mount: "/"}} = VFS.rm(fs, "/x")
      assert {:error, %Error{kind: :exdev, mount: "/"}} = VFS.rm(fs, "/x", recursive: true)

      # Paths the read-only mount itself owns still say :erofs.
      assert {:error, %Error{kind: :erofs}} = VFS.write_file(fs, "/a", "boom")
      assert {:error, %Error{kind: :erofs}} = VFS.mkdir(fs, "/x/new")
    end
  end

  # contents/2 and diff/3 are compositions of walk + stream_read, so they
  # see the namespace the mount table presents: a backend file shadowed
  # by a mount below it is not part of it.
  describe "synthetic directories: contents/2 and diff/3 over a shadowed file" do
    setup do
      unmounted = VFS.new() |> VFS.mount("/", VFS.Memory.new(%{"/x" => "shadowed", "/a" => "A"}))
      mounted = VFS.mount(unmounted, "/x/y", VFS.Memory.new(%{"/k" => "K"}))
      %{unmounted: unmounted, mounted: mounted}
    end

    test "contents/2 omits the shadowed file, and has it again after umount",
         %{unmounted: unmounted, mounted: mounted} do
      assert {:ok, contents, _} = VFS.contents(mounted)
      assert contents == %{"/a" => "A", "/x/y/k" => "K"}

      assert {:ok, contents, _} = mounted |> VFS.umount("/x/y") |> VFS.contents()
      assert contents == %{"/a" => "A", "/x" => "shadowed"}
      assert {:ok, ^contents, _} = VFS.contents(unmounted)
    end

    test "diff/3 reports the shadowed file removed and the mount's files added, and the mirror",
         %{unmounted: unmounted, mounted: mounted} do
      assert {:ok, diff, _} = VFS.diff(unmounted, mounted)
      assert diff == %{added: %{"/x/y/k" => "K"}, changed: %{}, removed: ["/x"]}

      assert {:ok, diff, _} = VFS.diff(mounted, unmounted)
      assert diff == %{added: %{"/x" => "shadowed"}, changed: %{}, removed: ["/x/y/k"]}
    end

    test "the shadowed file counts against no bound", %{unmounted: unmounted, mounted: mounted} do
      # Two files, two bytes: "/a" and "/x/y/k". The 8-byte "/x" is not read.
      assert {:ok, _, _} = VFS.contents(mounted, max_files: 2, max_bytes: 2)
      assert {:error, %Error{kind: :einval}} = VFS.contents(mounted, max_files: 1)
      assert {:error, %Error{kind: :einval}} = VFS.contents(mounted, max_bytes: 1)

      # Unmounted, the same bytes bound is passed by "/x" alone.
      assert {:error, %Error{kind: :einval, path: "/x"}} = VFS.contents(unmounted, max_bytes: 2)

      # :max_entries counts what walk yields; the tightest bound that
      # passes is the same whether or not the outer backend holds a
      # file at /x beneath the mount.
      clean =
        VFS.new()
        |> VFS.mount("/", VFS.Memory.new(%{"/a" => "A"}))
        |> VFS.mount("/x/y", VFS.Memory.new(%{"/k" => "K"}))

      tightest = fn fs ->
        Enum.find(1..20, &match?({:ok, _, _}, VFS.contents(fs, max_entries: &1)))
      end

      assert tightest.(mounted) == tightest.(clean)
      assert is_integer(tightest.(mounted))
    end
  end

  # Behaviour the mount table cannot make consistent on its own. Pinned
  # so a change is a decision, not an accident.
  describe "synthetic directories: pinned limitations" do
    test "LIMITATION: with no mount covering a synthetic directory, children cannot be created in it" do
      # /x is a directory, but no backend exists to hold /x/new. The
      # dispatcher reports the routing failure (:enoent), as it does for
      # any path no mount covers.
      fs = VFS.new() |> VFS.mount("/x/y", VFS.Memory.new())

      assert {:ok, %VFS.Stat{type: :directory}, _} = VFS.stat(fs, "/x")
      assert {:error, %Error{kind: :enoent, mount: nil}} = VFS.write_file(fs, "/x/new", "n")
      assert {:error, %Error{kind: :enoent, mount: nil}} = VFS.mkdir(fs, "/x/new")
      assert {:error, %Error{kind: :enoent, mount: nil}} = VFS.mkdir(fs, "/x/new", parents: true)
    end

    test "LIMITATION: a shadowed backend file still blocks its backend from holding children" do
      # /x is a directory to the mount table, but the root backend holds
      # a file there and refuses to put anything under it.
      fs =
        VFS.new()
        |> VFS.mount("/", VFS.Memory.new(%{"/x" => "file"}))
        |> VFS.mount("/x/y", VFS.Memory.new())

      assert {:ok, %VFS.Stat{type: :directory}, _} = VFS.stat(fs, "/x")
      assert {:ok, ^fs} = VFS.mkdir(fs, "/x", parents: true)
      assert {:error, %Error{kind: :enotdir, mount: "/"}} = VFS.write_file(fs, "/x/new", "n")
      assert {:error, %Error{kind: :enotdir, mount: "/"}} = VFS.mkdir(fs, "/x/new")
      assert {:error, %Error{kind: :enotdir}} = VFS.mkdir(fs, "/x/new", parents: true)

      # Nothing reachable through the table removes the file...
      assert {:error, %Error{kind: :eisdir}} = VFS.rm(fs, "/x")
      assert {:error, %Error{kind: :exdev}} = VFS.rm(fs, "/x", recursive: true)

      # ...only umount of the mount below clears it.
      fs = VFS.umount(fs, "/x/y")
      assert {:ok, fs} = VFS.rm(fs, "/x")
      assert {:ok, _fs} = VFS.write_file(fs, "/x/new", "n")
    end

    test "LIMITATION: an EMPTY nested table at a mountpoint is listed by its parent but does not exist" do
      # Pre-existing, and not a synthetic-directory question: /a is
      # synthetic and lists the mountpoint `b`, but the table mounted at
      # /a/b has no mounts, so it answers :enoent for its own root — a
      # nested table has no root directory until something is mounted
      # in it. The parent's listing and the child's stat disagree.
      fs = VFS.new() |> VFS.mount("/a/b", VFS.new())

      assert {:ok, %VFS.Stat{type: :directory}, _} = VFS.stat(fs, "/a")
      assert {:ok, ["b"], _} = VFS.readdir(fs, "/a")
      assert {false, _} = VFS.exists?(fs, "/a/b")
      assert {:error, %Error{kind: :enoent}} = VFS.stat(fs, "/a/b")
    end

    test "LIMITATION: rm recursive: true of a mountpoint empties the backend; the mountpoint remains" do
      # Not a synthetic directory (no mount below it), so the backend
      # decides. Memory resets itself; the mountpoint is still a directory.
      fs =
        VFS.new()
        |> VFS.mount("/", VFS.Memory.new())
        |> VFS.mount("/x/y", VFS.Memory.new(%{"/k" => "K"}))

      assert {:ok, fs} = VFS.rm(fs, "/x/y", recursive: true)
      assert {:ok, %VFS.Stat{type: :directory}, _} = VFS.stat(fs, "/x/y")
      assert {:ok, [], _} = VFS.readdir(fs, "/x/y")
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
