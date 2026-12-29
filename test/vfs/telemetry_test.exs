defmodule VFS.TelemetryTest do
  @moduledoc """
  Asserts the documented telemetry event taxonomy. Each public op in `VFS`
  emits a `[:vfs, op, :start]` and `[:vfs, op, :stop]` pair with the
  expected metadata and measurement keys. `[:vfs, :cache, :hit | :miss]`
  events are emitted by lazy backends themselves.
  """
  use ExUnit.Case, async: false

  alias VFS.Test.{LazyFake, TelemetryHelper}

  setup do
    {:ok,
     handler:
       TelemetryHelper.attach!([
         [:vfs, :read_file],
         [:vfs, :write_file],
         [:vfs, :stream_read],
         [:vfs, :walk],
         [:vfs, :materialize],
         [:vfs, :mkdir],
         [:vfs, :rm],
         [:vfs, :rename],
         [:vfs, :contents],
         [:vfs, :diff],
         [:vfs, :append_file]
       ])}
  end

  test "read_file emits :start then :stop with bytes" do
    fs = VFS.new() |> VFS.mount("/", VFS.Memory.new(%{"/a" => "hello"}))
    {:ok, "hello", _} = VFS.read_file(fs, "/a")

    assert_received {:telemetry, [:vfs, :read_file, :start], %{system_time: _},
                     %{path: "/a", impl: VFS}}

    assert_received {:telemetry, [:vfs, :read_file, :stop], %{duration: _, bytes: 5},
                     %{path: "/a", impl: VFS}}
  end

  test "read_file emits :stop with bytes: 0 and :error on failure" do
    fs = VFS.new()
    {:error, %VFS.Error{kind: :enoent}} = VFS.read_file(fs, "/missing")

    assert_received {:telemetry, [:vfs, :read_file, :start], _, _}

    assert_received {:telemetry, [:vfs, :read_file, :stop], %{bytes: 0},
                     %{error: %VFS.Error{kind: :enoent}}}
  end

  test "write_file emits :start with bytes, :stop with duration" do
    fs = VFS.new() |> VFS.mount("/", VFS.Memory.new(%{}))
    {:ok, _} = VFS.write_file(fs, "/a", "abc")

    assert_received {:telemetry, [:vfs, :write_file, :start], _, %{path: "/a", bytes: 3}}

    assert_received {:telemetry, [:vfs, :write_file, :stop], %{duration: _}, _}
  end

  test "walk emits terminal :start/:stop with entries count" do
    fs = VFS.new() |> VFS.mount("/", VFS.Memory.new(%{"/a" => "1", "/b/c" => "2"}))

    fs |> VFS.walk("/") |> Enum.to_list()

    assert_received {:telemetry, [:vfs, :walk, :start], %{system_time: _}, %{root: "/", impl: VFS}}

    assert_received {:telemetry, [:vfs, :walk, :stop], %{duration: _, entries: 2}, _}
  end

  test "materialize emits :start/:stop" do
    fs = VFS.new()
    {:ok, _} = VFS.materialize(fs)

    assert_received {:telemetry, [:vfs, :materialize, :start], _, _}
    assert_received {:telemetry, [:vfs, :materialize, :stop], %{duration: _}, _}
  end

  test "mkdir emits :start/:stop" do
    fs = VFS.new() |> VFS.mount("/", VFS.Memory.new(%{}))
    {:ok, _} = VFS.mkdir(fs, "/d")

    assert_received {:telemetry, [:vfs, :mkdir, :start], _, _}
    assert_received {:telemetry, [:vfs, :mkdir, :stop], _, _}
  end

  test "rm emits :start/:stop" do
    fs = VFS.new() |> VFS.mount("/", VFS.Memory.new(%{"/a" => ""}))
    {:ok, _} = VFS.rm(fs, "/a")

    assert_received {:telemetry, [:vfs, :rm, :start], _, _}
    assert_received {:telemetry, [:vfs, :rm, :stop], _, _}
  end

  # AppService takes the default append (a read then a write), Memory the
  # native one, the mount table routes: one span whichever runs.
  test "append_file emits one :start with bytes and one :stop, and no inner events" do
    for backend <- [VFS.Test.AppService.new(%{"/a" => "x"}), VFS.Memory.new(%{"/a" => "x"})],
        fs <- [backend, VFS.new() |> VFS.mount("/", backend)] do
      impl = fs.__struct__
      {:ok, _} = VFS.append_file(fs, "/a", "abc")

      assert_received {:telemetry, [:vfs, :append_file, :start], %{system_time: _},
                       %{path: "/a", impl: ^impl, bytes: 3}}

      assert_received {:telemetry, [:vfs, :append_file, :stop], %{duration: _},
                       %{path: "/a", impl: ^impl, bytes: 3} = meta}

      refute is_map_key(meta, :error)
      refute_received {:telemetry, [:vfs, :append_file, _], _, _}
      refute_received {:telemetry, [:vfs, :read_file, _], _, _}
      refute_received {:telemetry, [:vfs, :stream_read, _], _, _}
      refute_received {:telemetry, [:vfs, :write_file, _], _, _}
    end
  end

  test "append_file puts the error in :stop metadata, with no inner events" do
    ro = VFS.new() |> VFS.mount("/ro/sub", LazyFake.new(%{"/a" => "x"}))
    cases = [{VFS.new(), "/a", :enoent}, {ro, "/ro/sub/a", :erofs}, {ro, "/ro", :eisdir}]

    for {fs, path, kind} <- cases do
      {:error, _} = VFS.append_file(fs, path, "abc")

      assert_received {:telemetry, [:vfs, :append_file, :start], _, %{path: ^path, bytes: 3}}

      assert_received {:telemetry, [:vfs, :append_file, :stop], %{duration: _},
                       %{path: ^path, bytes: 3, error: %VFS.Error{kind: ^kind}}}

      refute_received {:telemetry, [:vfs, :append_file, _], _, _}
      refute_received {:telemetry, [:vfs, :read_file, _], _, _}
      refute_received {:telemetry, [:vfs, :stream_read, _], _, _}
      refute_received {:telemetry, [:vfs, :write_file, _], _, _}
    end
  end

  test "append_file emits :exception for a path that is not absolute" do
    assert_raise ArgumentError, fn -> VFS.append_file(VFS.Memory.new(), "relative", "abc") end

    assert_received {:telemetry, [:vfs, :append_file, :start], _, %{path: "relative", bytes: 3}}

    assert_received {:telemetry, [:vfs, :append_file, :exception], %{duration: _},
                     %{path: "relative", kind: :error, reason: %ArgumentError{}}}

    refute_received {:telemetry, [:vfs, :append_file, :stop], _, _}
  end

  test "rename emits :start/:stop with from and to" do
    fs = VFS.new() |> VFS.mount("/", VFS.Memory.new(%{"/a" => "x"}))
    {:ok, _} = VFS.rename(fs, "/a", "/b")

    assert_received {:telemetry, [:vfs, :rename, :start], %{system_time: _},
                     %{from: "/a", to: "/b", impl: VFS}}

    assert_received {:telemetry, [:vfs, :rename, :stop], %{duration: _}, %{from: "/a", to: "/b"}}
    # The source is read through the protocol, not the instrumented helpers.
    refute_received {:telemetry, [:vfs, :read_file, _], _, _}
    refute_received {:telemetry, [:vfs, :stream_read, _], _, _}
    refute_received {:telemetry, [:vfs, :write_file, _], _, _}
    refute_received {:telemetry, [:vfs, :rm, _], _, _}
  end

  test "rename puts the error in :stop metadata" do
    {:error, _} = VFS.rename(VFS.new(), "/a", "/b")

    assert_received {:telemetry, [:vfs, :rename, :stop], %{duration: _},
                     %{error: %VFS.Error{kind: :enoent}}}
  end

  test "a strict walk counts entries, not the errors it reports" do
    fs = VFS.Test.DeniedDir.new(VFS.Memory.new(%{"/a" => "1", "/d/b" => "2"}), ["/d"])
    assert [{"/a", _}, {:error, _}] = fs |> VFS.walk("/", strict: true) |> Enum.to_list()

    assert_received {:telemetry, [:vfs, :walk, :start], _,
                     %{root: "/", impl: VFS.Test.DeniedDir, opts: [strict: true]}}

    assert_received {:telemetry, [:vfs, :walk, :stop], %{duration: _, entries: 1}, _}
  end

  test "contents and diff put a strict walk's error in :stop metadata, counts zero" do
    mem = VFS.Memory.new(%{"/a" => "1", "/d/b" => "2"})
    fs = VFS.Test.DeniedDir.new(mem, ["/d"])

    {:error, %VFS.Error{kind: :eacces}} = VFS.contents(fs)

    assert_received {:telemetry, [:vfs, :contents, :stop], %{duration: _, files: 0, bytes: 0},
                     %{error: %VFS.Error{kind: :eacces, path: "/d"}}}

    {:error, %VFS.Error{kind: :eacces}} = VFS.diff(mem, fs)

    assert_received {:telemetry, [:vfs, :diff, :stop],
                     %{duration: _, added: 0, changed: 0, removed: 0, bytes: 0},
                     %{error: %VFS.Error{kind: :eacces, path: "/d"}}}

    refute_received {:telemetry, [:vfs, :walk, _], _, _}
  end

  test "contents emits :start then :stop with files and bytes, and no other helper's events" do
    fs = VFS.new() |> VFS.mount("/", VFS.Memory.new(%{"/a" => "1", "/b/c" => "22"}))
    {:ok, _, _} = VFS.contents(fs, max_files: 10)

    assert_received {:telemetry, [:vfs, :contents, :start], %{system_time: _},
                     %{impl: VFS, opts: [max_files: 10]}}

    assert_received {:telemetry, [:vfs, :contents, :stop], %{duration: _, files: 2, bytes: 3},
                     %{impl: VFS, opts: [max_files: 10]}}

    refute_received {:telemetry, [:vfs, :walk, _], _, _}
    refute_received {:telemetry, [:vfs, :read_file, _], _, _}
    refute_received {:telemetry, [:vfs, :stream_read, _], _, _}
  end

  test "contents emits :stop with zero counts and :error on failure" do
    fs = VFS.new() |> VFS.mount("/", VFS.Memory.new(%{"/a" => "1", "/b" => "22"}))

    {:error, %VFS.Error{kind: :einval}} = VFS.contents(fs, max_bytes: 2)
    assert_received {:telemetry, [:vfs, :contents, :start], _, %{impl: VFS}}

    assert_received {:telemetry, [:vfs, :contents, :stop], %{duration: _, files: 0, bytes: 0},
                     %{impl: VFS, error: %VFS.Error{kind: :einval, path: "/b"}}}

    {:error, %VFS.Error{kind: :einval}} = VFS.contents(fs, :not_options)
    assert_received {:telemetry, [:vfs, :contents, :start], _, %{opts: :not_options}}

    assert_received {:telemetry, [:vfs, :contents, :stop], %{files: 0, bytes: 0},
                     %{error: %VFS.Error{kind: :einval, path: nil}}}
  end

  test "diff emits :start then :stop with counts and bytes read, and no other helper's events" do
    before = VFS.Memory.new(%{"/same" => "s", "/edit" => "a", "/grow" => "a", "/old" => "x"})

    later =
      VFS.new()
      |> VFS.mount(
        "/",
        VFS.Memory.new(%{"/same" => "s", "/edit" => "b", "/grow" => "aa", "/new" => "nnn"})
      )

    {:ok, _, _} = VFS.diff(before, later)

    assert_received {:telemetry, [:vfs, :diff, :start], %{system_time: _},
                     %{impl: VFS, before_impl: VFS.Memory, opts: []}}

    # later: 1 + 1 + 2 + 3 bytes; before: /same and /edit (equal sizes), 2 bytes.
    assert_received {:telemetry, [:vfs, :diff, :stop],
                     %{duration: _, added: 1, changed: 2, removed: 1, bytes: 9},
                     %{impl: VFS, before_impl: VFS.Memory}}

    refute_received {:telemetry, [:vfs, :walk, _], _, _}
    refute_received {:telemetry, [:vfs, :read_file, _], _, _}
    refute_received {:telemetry, [:vfs, :stream_read, _], _, _}
  end

  test "diff emits :stop with zero counts and :error on failure" do
    fs = VFS.Memory.new(%{"/a" => "1"})
    {:error, %VFS.Error{kind: :einval}} = VFS.diff(VFS.new(), fs, max_files: 0)

    assert_received {:telemetry, [:vfs, :diff, :start], _, %{impl: VFS.Memory, before_impl: VFS}}

    assert_received {:telemetry, [:vfs, :diff, :stop],
                     %{duration: _, added: 0, changed: 0, removed: 0, bytes: 0},
                     %{error: %VFS.Error{kind: :einval, path: "/a"}}}
  end

  test "contents refuses an over-limit file from stat.size, before reading it" do
    TelemetryHelper.attach!([[:vfs, :cache, :hit], [:vfs, :cache, :miss]])

    # LazyFake announces every read as a cache event.
    lf = LazyFake.new(%{"/big" => String.duplicate("x", 100)})

    assert {:error, %VFS.Error{kind: :einval, path: "/big"} = err} =
             VFS.contents(lf, max_bytes: 99)

    assert Exception.message(err) =~ "max_bytes"
    refute_received {:telemetry, [:vfs, :cache, _], _, _}

    assert {:ok, _, _} = VFS.contents(lf, max_bytes: 100)
    assert_received {:telemetry, [:vfs, :cache, :miss], _, %{path: "/big"}}
  end

  test "lazy backend emits :cache, :miss on first read and :cache, :hit on second" do
    TelemetryHelper.attach!([[:vfs, :cache, :hit], [:vfs, :cache, :miss]])

    lf = LazyFake.new(%{"/a" => "x"})

    {:ok, _, lf} = VFS.Mountable.stream_read(lf, "/a", [])
    assert_received {:telemetry, [:vfs, :cache, :miss], %{}, %{path: "/a"}}

    {:ok, _, _} = VFS.Mountable.stream_read(lf, "/a", [])
    assert_received {:telemetry, [:vfs, :cache, :hit], %{}, %{path: "/a"}}
  end
end
