defmodule VFS.DefaultTest do
  @moduledoc """
  Direct tests for `VFS.Default.walk/3` covering edge cases and error
  paths that aren't naturally exercised through the conformance suite.
  `VFS.Default.append_file/3` is covered by its doctest here and by the
  contract properties in `contracts_test.exs`.
  """
  use ExUnit.Case, async: true

  doctest VFS.Default

  test "walk on a non-existent root yields an empty stream" do
    fs = VFS.Memory.new()
    assert VFS.Default.walk(fs, "/does/not/exist", []) |> Enum.to_list() == []
  end

  test "walk skips subtrees whose readdir fails (continues, doesn't crash)" do
    fs = VFS.Test.UnreadableDir.new()

    # Even though `/borked` reports as a directory, its readdir errors;
    # walk silently continues.
    paths = VFS.Default.walk(fs, "/", []) |> Enum.map(&elem(&1, 0))
    assert "/ok" in paths
    refute Enum.any?(paths, &String.starts_with?(&1, "/borked/"))
  end

  describe "strict: true" do
    test "yields the readdir error in place of the subtree and carries on" do
      fs = VFS.Test.UnreadableDir.new()

      assert [
               {"/", %VFS.Stat{type: :directory}},
               {"/borked", %VFS.Stat{type: :directory}},
               {:error, %VFS.Error{kind: :eacces, path: "/borked"}},
               {"/ok", %VFS.Stat{type: :regular}}
             ] = VFS.Default.walk(fs, "/", include_dirs: true, strict: true) |> Enum.to_list()
    end

    test "a root that does not exist is its stat error" do
      assert [{:error, %VFS.Error{kind: :enoent, path: "/does/not/exist"}}] =
               VFS.Default.walk(VFS.Memory.new(), "/does/not/exist", strict: true)
               |> Enum.to_list()
    end

    test "the error names the path walked, whatever path the backend put in it" do
      elsewhere = {:error, VFS.Error.new(:eacces, path: "/elsewhere")}
      mem = VFS.Memory.new(%{"/a" => "1", "/d/k" => "2"})

      assert [{:error, %VFS.Error{kind: :eacces, path: "/a", message: ":eacces at /a"}}] =
               VFS.Test.Scripted.new(mem, stat: %{"/a" => elsewhere})
               |> VFS.Default.walk("/a", strict: true)
               |> Enum.to_list()

      assert [{:error, %VFS.Error{kind: :eacces, path: "/d"}}] =
               VFS.Test.Scripted.new(mem, readdir: %{"/d" => elsewhere})
               |> VFS.Default.walk("/d", strict: true)
               |> Enum.to_list()
    end

    test "a reason that is not a %VFS.Error{} is :eio at the path walked, lenient it is skipped" do
      mem = VFS.Memory.new(%{"/a" => "1", "/d/k" => "2"})

      bad =
        VFS.Test.Scripted.new(mem,
          stat: %{"/a" => {:error, :enoent}},
          readdir: %{"/d" => {:error, "secret"}}
        )

      assert [
               {:error, %VFS.Error{kind: :eio, path: "/a"} = stat_err},
               {:error, %VFS.Error{kind: :eio, path: "/d"} = readdir_err}
             ] = bad |> VFS.Default.walk("/", strict: true) |> Enum.to_list()

      refute Exception.message(stat_err) =~ "enoent"
      refute Exception.message(readdir_err) =~ "secret"
      assert [] == bad |> VFS.Default.walk("/", []) |> Enum.to_list()
    end

    test "any value but false and nil is strict" do
      fs = VFS.Test.UnreadableDir.new()

      for strict <- [true, 1, "false", :yes] do
        assert Enum.any?(VFS.Default.walk(fs, "/", strict: strict), &match?({:error, _}, &1))
      end

      for strict <- [false, nil] do
        refute Enum.any?(VFS.Default.walk(fs, "/", strict: strict), &match?({:error, _}, &1))
      end
    end

    test "given twice, the first :strict counts, here and through a mount table" do
      bare = VFS.Test.UnreadableDir.new()

      for fs <- [bare, VFS.mount(VFS.new(), "/m", bare)],
          walk <- [&VFS.walk/3, &VFS.Mountable.walk/3] do
        assert Enum.any?(walk.(fs, "/", strict: true, strict: false), &match?({:error, _}, &1))
        refute Enum.any?(walk.(fs, "/", strict: false, strict: true), &match?({:error, _}, &1))
      end

      for opts <- [[strict: true, strict: false], [strict: false, strict: true]] do
        assert {:error, %VFS.Error{kind: :einval, path: nil}} = VFS.contents(bare, opts)
        assert {:error, %VFS.Error{kind: :einval, path: nil}} = VFS.diff(bare, bare, opts)
      end
    end

    test "a directory :max_depth keeps the walk out of is not read, so not reported" do
      fs = VFS.Test.UnreadableDir.new()

      assert [{"/ok", _}] = VFS.Default.walk(fs, "/", max_depth: 1, strict: true) |> Enum.to_list()
      assert [] = VFS.Default.walk(fs, "/borked", max_depth: 0, strict: true) |> Enum.to_list()
    end

    test "stays lazy: an error element does not force the rest of the walk" do
      fs = VFS.Test.DeniedDir.new(VFS.Test.InfiniteTree.new(), ["/"])

      assert [{:error, %VFS.Error{path: "/"}}] =
               VFS.Default.walk(fs, "/", strict: true) |> Enum.take(5)

      assert 5 ==
               VFS.Test.InfiniteTree.new()
               |> VFS.Default.walk("/", strict: true)
               |> Enum.take(5)
               |> length()
    end
  end
end
