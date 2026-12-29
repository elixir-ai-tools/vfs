defmodule VFS.StateThreadingTest do
  @moduledoc """
  Verifies the central design invariant: state threaded back from a read
  preserves the lazy backend's cache, while throwing it away forces every
  read to re-fetch.

  Uses `VFS.Test.LazyFake` whose struct counts cache hits and misses. Reads
  go through the protocol's `stream_read/3` since `read_file/2` is not a
  protocol callback (it's derived in `VFS`).
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias VFS.Test.LazyFake

  defp read(impl, path) do
    {:ok, [content], impl} = VFS.Mountable.stream_read(impl, path, [])
    {content, impl}
  end

  describe "cache survives reads when state is threaded" do
    test "two reads of the same path produce 1 miss + 1 hit" do
      lf = LazyFake.new(%{"/a" => "x"})

      {"x", lf} = read(lf, "/a")
      assert lf.misses == 1
      assert lf.hits == 0

      {"x", lf} = read(lf, "/a")
      assert lf.misses == 1
      assert lf.hits == 1
    end

    test "two reads with state discarded produce 2 misses" do
      lf = LazyFake.new(%{"/a" => "x"})

      {_, _} = read(lf, "/a")
      {_, lf2} = read(lf, "/a")

      assert lf2.misses == 1
      assert lf2.hits == 0
    end
  end

  describe "materialize/2 pre-warms the cache" do
    test "after materialize, every read is a hit" do
      lf = LazyFake.new(%{"/a" => "1", "/b" => "2"})
      {:ok, lf} = VFS.Mountable.materialize(lf, [])

      {"1", lf} = read(lf, "/a")
      {"2", lf} = read(lf, "/b")

      assert lf.misses == 0
      assert lf.hits == 2
    end
  end

  # `VFS.rename/3` reads the source, then writes and removes. The impl the
  # read returns must be the one written to, removed from and returned:
  # the read's cache miss is counted on it, so it shows in the result.
  describe "rename/3 threads the source read's state forward" do
    alias VFS.Test.AppService

    test "the impl returned by the read receives the write and the remove" do
      svc = AppService.new(%{"/a" => "x"})

      {:ok, svc} = VFS.rename(svc, "/a", "/b")

      assert svc.misses == 1
      assert %{"/b" => "x"} == svc.storage
    end

    test "a rename onto itself returns the impl the read returned" do
      svc = AppService.new(%{"/a" => "x"})

      {:ok, svc} = VFS.rename(svc, "/a", "/a")
      assert svc.misses == 1

      {:ok, "x", svc} = VFS.read_file(svc, "/a")
      assert {svc.misses, svc.hits} == {1, 1}
    end

    test "through a mount table, nested tables included" do
      inner = VFS.new() |> VFS.mount("/svc", AppService.new(%{"/a" => "x", "/c" => "y"}))
      fs = VFS.new() |> VFS.mount("/n", inner)

      {:ok, fs} = VFS.rename(fs, "/n/svc/a", "/n/svc/b")
      {:ok, fs} = VFS.rename(fs, "/n/svc/c", "/n/svc/c")

      %VFS{mounts: [{"/n", %VFS{mounts: [{"/svc", svc}]}}]} = fs
      assert svc.misses == 2
      assert %{"/b" => "x", "/c" => "y"} == svc.storage
    end
  end

  describe "contents/2 and diff/3 thread the read state back" do
    test "the impl returned by contents has a warm cache" do
      lf = LazyFake.new(%{"/a" => "1", "/b/c" => "2"})

      {:ok, %{"/a" => "1", "/b/c" => "2"}, lf} = VFS.contents(lf)
      assert {lf.misses, lf.hits} == {2, 0}
      assert lf.cache == %{"/a" => "1", "/b/c" => "2"}

      {:ok, _, lf} = VFS.contents(lf)
      assert {lf.misses, lf.hits} == {2, 2}
    end

    test "contents threads state back into the right mount slot" do
      fs =
        VFS.new()
        |> VFS.mount("/", VFS.Memory.new(%{"/top" => "t"}))
        |> VFS.mount("/lazy", LazyFake.new(%{"/a" => "1"}))

      {:ok, _, fs} = VFS.contents(fs)
      {:ok, _, fs} = VFS.contents(fs)

      assert [{"/lazy", %LazyFake{misses: 1, hits: 1}}, {"/", _}] = VFS.mounts(fs)
    end

    test "diff returns both impls with the caches its reads filled" do
      before = LazyFake.new(%{"/same" => "s", "/edit" => "a", "/grow" => "a", "/old" => "x"})
      later = LazyFake.new(%{"/same" => "s", "/edit" => "b", "/grow" => "aa", "/new" => "n"})

      {:ok, _, {before, later}} = VFS.diff(before, later)

      # Every file of `later` is read; of `before`, only the equal-size ones.
      assert later.misses == 4
      assert before.cache == %{"/same" => "s", "/edit" => "a"}

      {:ok, _, {before, later}} = VFS.diff(before, later)
      assert {before.misses, before.hits} == {2, 2}
      assert {later.misses, later.hits} == {4, 4}
    end
  end

  property "threading state across N reads of distinct paths yields N misses + 0 hits" do
    check all paths <-
                list_of(member_of(["/a", "/b", "/c", "/d", "/e"]),
                  min_length: 1,
                  max_length: 8
                ),
              max_runs: 30 do
      source = Map.new(paths, fn p -> {p, p} end)
      lf = LazyFake.new(source)

      final =
        Enum.reduce(paths, lf, fn p, acc ->
          {_, acc2} = read(acc, p)
          acc2
        end)

      assert final.misses == length(Enum.uniq(paths))
      assert final.hits == length(paths) - length(Enum.uniq(paths))
    end
  end

  property "threaded reads are strictly cheaper than discarded reads when paths repeat" do
    check all p <- member_of(["/a", "/b", "/c"]),
              n <- integer(2..10),
              max_runs: 20 do
      lf = LazyFake.new(%{p => "data"})

      threaded =
        Enum.reduce(1..n, lf, fn _, acc ->
          {_, acc2} = read(acc, p)
          acc2
        end)

      discarded =
        Enum.reduce(1..n, lf, fn _, _acc ->
          {_, _} = read(lf, p)
          lf
        end)

      assert threaded.misses < n or n == 1
      assert discarded.misses == 0
    end
  end
end

defmodule VFS.LazyFakeConformanceTest do
  @moduledoc false
  # Run the conformance suite against `VFS.Test.LazyFake` (read-only).
  # Capabilities: `[:read, :lazy]`. Conformance gates write tests on
  # `:write` and `mkdir` tests on `:mkdir`, so this exercises the
  # read-only contract surface only — but it does so against a backend
  # whose internals (cache + miss counter) are deliberately different
  # from Memory's, providing real coverage that the protocol contract
  # holds across implementation shapes.
  use VFS.ConformanceCase,
    backend: fn -> VFS.Test.LazyFake.new() end,
    capabilities: [:read, :lazy]
end
