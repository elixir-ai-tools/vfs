defmodule VFS.ContractsTest do
  @moduledoc """
  Property tests that prove the **published contract** of `:vfs` — what
  consumers can rely on, written as assertions over arbitrary inputs.

  These tests differ from the rest of the suite in shape:

    * They check the contract documented in `@doc` / `@spec` strings,
      not the behavior of the code as written.
    * They generate inputs adversarially, not in the shape we'd
      typically construct.
    * They fail loudly when an invariant is violated, regardless of
      whether the broken behavior is "documented as a limitation."

  The discipline this enforces: when a reviewer finds a contract
  violation, the **first** commit is the property test that fails;
  the **second** commit is the fix that turns it green. That order
  guarantees the fix matches the contract, not just the code we
  thought we wrote.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  # Backends whose `stat.size` is the file's byte size, as `%VFS.Stat{}`
  # documents. `:unknown_size` deliberately is not one of them.
  @honest_backends [:memory, :lazy_fake, :git_fake, :app_service]

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: walk yields exactly the read-reachable namespace
  # ─────────────────────────────────────────────────────────────────────
  #
  # Stated in `VFS.Mountable.walk/3`'s docstring and implied by every
  # consumer that uses walk for retrieval ("give me every file"). If
  # `read_file(fs, p)` returns `:enoent`, walk must not yield `p`.
  # If walk yields `p`, `read_file(fs, p)` must succeed.
  #
  # Catches Issue 1 (mount-shadowed paths leak through walk) and any
  # future divergence between walk's view and read_file's view of the
  # namespace.
  describe "walk = read-reachable namespace" do
    property "every walk-emitted regular-file path is read_file-reachable" do
      check all spec <- mount_table_spec(), max_runs: 100 do
        fs = build_mount_table(spec)

        walked_files =
          fs
          |> VFS.walk("/")
          |> Stream.filter(fn {_, %VFS.Stat{type: t}} -> t == :regular end)
          |> Enum.map(&elem(&1, 0))

        for path <- walked_files do
          case VFS.read_file(fs, path) do
            {:ok, _, _} ->
              :ok

            other ->
              flunk("""
              walk yielded #{inspect(path)} but read_file returned #{inspect(other)}.
              walk's output and read_file's reachability must agree.
              Mount table:
              #{inspect(spec, pretty: true)}
              """)
          end
        end
      end
    end

    property "no walk emission is hidden from read_file by mount-table shadowing" do
      # Specifically the Issue 1 shape: a root mount with /a/old, plus
      # an /a mount with /new. read_file("/a/old") is :enoent (longest-
      # prefix routes to the /a mount). walk must respect that.
      check all leaf_in_root <- member_of(["/a/x", "/a/y", "/b/z"]),
                inner_in_a <- member_of(["/p", "/q"]),
                max_runs: 30 do
        fs =
          VFS.new()
          |> VFS.mount("/", VFS.Memory.new(%{leaf_in_root => "shadowed"}))
          |> VFS.mount("/a", VFS.Memory.new(%{inner_in_a => "live"}))

        walked = fs |> VFS.walk("/") |> Enum.map(&elem(&1, 0)) |> MapSet.new()

        # Anything walk emits must be readable.
        for path <- walked do
          assert {:ok, _, _} = VFS.read_file(fs, path),
                 "walk emitted #{path} but read_file fails — this is the shadowed-path leak"
        end
      end
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: walk + Stream.take(N) terminates over unbounded readdir
  # ─────────────────────────────────────────────────────────────────────
  #
  # `readdir/2` returns `Enumerable.t(String.t())`, which the protocol
  # explicitly permits to be unbounded. `walk/3` returns an
  # `Enumerable.t/0` that's lazy. The composition `walk |> Stream.take(N)`
  # therefore must terminate even when readdir returns an infinite stream
  # — the consumer asked for N items, and the work needed to produce N
  # items is bounded.
  #
  # Catches Issue 2 (default walker eagerly Enum.maps the readdir stream).
  describe "walk + Stream.take(N) terminates over unbounded readdir" do
    test "VFS.Test.LazyDir + walk + Stream.take(1) returns within bounded time" do
      fs = VFS.Test.LazyDir.new()

      task =
        Task.async(fn ->
          fs |> VFS.Mountable.walk("/integers", []) |> Enum.take(1)
        end)

      result = Task.yield(task, 1_000) || Task.shutdown(task, :brutal_kill)

      assert match?({:ok, [_]}, result), """
      walk hung when consuming the first item from an unbounded readdir.
      Got: #{inspect(result)}.
      Expected {:ok, [{path, %VFS.Stat{}}]} within 1s.
      """
    end

    test "Stream.take(50) over LazyDir's infinite range terminates promptly" do
      fs = VFS.Test.LazyDir.new()

      task =
        Task.async(fn ->
          fs |> VFS.Mountable.walk("/integers", []) |> Enum.take(50)
        end)

      result = Task.yield(task, 2_000) || Task.shutdown(task, :brutal_kill)

      assert match?({:ok, list} when is_list(list), result), inspect(result)
      {:ok, list} = result
      assert length(list) == 50
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: VFS.Memory.new/1 produces consistent state, or rejects
  # ─────────────────────────────────────────────────────────────────────
  #
  # The constructor takes a user-provided seed. Whatever it accepts, the
  # resulting backend must satisfy the protocol's invariants — most
  # importantly, every path in the backend must have a single, stable
  # answer to "what type is this?" stat and readdir cannot disagree.
  #
  # Catches Issue 3 (file/descendant collision in seed silently produces
  # contradictory state).
  describe "VFS.Memory.new/1: consistent state or hard rejection" do
    test "seed where one path strictly contains another is rejected" do
      assert_raise ArgumentError, fn ->
        VFS.Memory.new(%{"/a" => "file", "/a/b" => "child"})
      end

      assert_raise ArgumentError, fn ->
        VFS.Memory.new(%{"/a/b/c" => "deep", "/a" => "shallow"})
      end
    end

    test "literal '/' as a file key is rejected" do
      assert_raise ArgumentError, fn ->
        VFS.Memory.new(%{"/" => "anything"})
      end
    end

    property "any accepted seed produces stat/readdir agreement on every path" do
      check all seed <- well_formed_memory_seed(), max_runs: 50 do
        # If the constructor permits the seed, every path in the
        # resulting backend must answer one consistent question:
        # is this a regular file or a directory? stat and readdir
        # must concur.
        mem = VFS.Memory.new(seed)

        for path <- Map.keys(seed) do
          {:ok, %VFS.Stat{type: stat_type}, _} = VFS.Mountable.stat(mem, path)

          case stat_type do
            :regular ->
              # readdir on a regular file must error :enotdir, not list
              # children.
              assert {:error, %VFS.Error{kind: :enotdir}} = VFS.Mountable.readdir(mem, path),
                     "stat says #{path} is :regular but readdir treats it as a directory"

            :directory ->
              # readdir on a directory must succeed.
              assert {:ok, _, _} = VFS.Mountable.readdir(mem, path),
                     "stat says #{path} is :directory but readdir errored"

            other ->
              flunk("unexpected stat type #{inspect(other)} for #{path}")
          end
        end
      end
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: VFS.Memory.new/1 gives every seed key its own file, or rejects
  # ─────────────────────────────────────────────────────────────────────
  #
  # Seed keys are normalized, so `"/a"` and `"/a/"` name the same file. A
  # map has no order, so keeping either one would make the contents of
  # `/a` depend on how the map happens to iterate. The seed is rejected
  # instead, whether or not the two values are equal.
  #
  # Catches issue #26 (two keys that normalize to the same path silently
  # became one file).
  describe "VFS.Memory.new/1: two seed keys for one path are rejected" do
    test "a key and its trailing-slash alias" do
      error =
        assert_raise ArgumentError, fn -> VFS.Memory.new(%{"/a" => "1", "/a/" => "2"}) end

      assert error.message ==
               ~s(VFS.Memory.new/1 seed has colliding paths: "/a" and "/a/" both ) <>
                 ~s(normalize to "/a". Each file needs exactly one seed key.)
    end

    test "two aliases, neither of them the normalized path" do
      error =
        assert_raise ArgumentError, fn -> VFS.Memory.new(%{"//a" => "1", "/a/." => "2"}) end

      assert error.message =~ ~s("//a" and "/a/." both normalize to "/a")
    end

    test "paths too long to print in full are told apart by length, in a bounded message" do
      long = "/" <> String.duplicate("a", 5_000)

      error =
        assert_raise ArgumentError, fn -> VFS.Memory.new(%{long => "1", (long <> "/") => "2"}) end

      assert error.message =~ "(5001 bytes) and "
      assert error.message =~ "(5002 bytes), which differ from byte offset 5001, both normalize to "
      assert byte_size(error.message) < 2_000
      assert String.valid?(error.message)
    end

    # Same printed prefix AND same length: only the place where they
    # part tells the caller which two keys these are.
    test "long paths of equal length are told apart by where they first differ" do
      long = "/" <> String.duplicate("a", 5_000)
      seed = %{(long <> "//./b") => "sk-live-1", (long <> "/.//b") => "sk-live-2"}

      error = assert_raise ArgumentError, fn -> VFS.Memory.new(seed) end

      assert error.message =~ "(5006 bytes) and "
      assert error.message =~ "(5006 bytes), which differ from byte offset 5002, both normalize to "
      assert byte_size(error.message) < 2_000
      assert String.valid?(error.message)
      refute error.message =~ "sk-live-"
    end

    # "Each file needs exactly one seed key" is wrong advice for the
    # root: no key may name it, so removing one of the two still fails.
    test "a seed that names the root twice gets the root error, not the collision error" do
      for seed <- [%{"/" => "1", "//" => "2"}, %{"/.." => "1", "/." => "2"}] do
        error = assert_raise ArgumentError, fn -> VFS.Memory.new(seed) end

        assert error.message ==
                 ~s(VFS.Memory.new/1 seed cannot contain "/" as a file — root is always a directory.)
      end
    end

    test "three keys for one path: the two that sort first are shown" do
      error =
        assert_raise ArgumentError, fn ->
          VFS.Memory.new(%{"/a/" => "1", "/a" => "2", "//a" => "3"})
        end

      assert error.message =~ ~s("//a" and "/a" both normalize to "/a")
    end

    # A map of more than 32 keys iterates in hash order, not key order,
    # so only a seed that large can show a message that depends on it.
    property "with several collisions, the one whose shared path sorts first is reported" do
      check all numbers <- uniq_list_of(integer(0..999), min_length: 40, max_length: 80),
                colliding <- integer(2..5),
                spellings <- list_of(path_alias(), length: colliding),
                max_runs: 100 do
        files = Enum.map(numbers, &"/f#{&1}")
        aliases = files |> Enum.take(colliding) |> Enum.zip_with(spellings, &{&2.(&1), "x"})
        seed = Map.merge(Map.new(files, &{&1, "x"}), Map.new(aliases))
        first = files |> Enum.take(colliding) |> Enum.min()

        error = assert_raise ArgumentError, fn -> VFS.Memory.new(seed) end

        assert error.message =~ "both normalize to #{inspect(first)}. "
      end
    end

    property "a seed plus an alias of one of its keys raises, naming both keys and no contents" do
      check all paths <- wide_seed_paths(),
                values <- list_of(secret(), length: length(paths)),
                key <- member_of(paths),
                alias_of <- one_or_two_path_aliases(),
                same_value? <- boolean(),
                alias_secret <- secret(),
                max_runs: 200 do
        seed = paths |> Enum.zip(values) |> Map.new()
        alias_key = alias_of.(key)
        alias_value = if same_value?, do: Map.fetch!(seed, key), else: alias_secret

        assert alias_key != key
        assert VFS.Path.normalize(alias_key) == key

        error =
          assert_raise ArgumentError, fn ->
            VFS.Memory.new(Map.put(seed, alias_key, alias_value))
          end

        assert String.starts_with?(error.message, "VFS.Memory.new/1 seed has colliding paths: ")
        assert error.message =~ inspect(key)
        assert error.message =~ inspect(alias_key)
        refute error.message =~ "sk-live-"
      end
    end

    property "a seed whose keys are distinct after normalization is accepted, however they are spelled" do
      check all paths <- wide_seed_paths(),
                spellings <-
                  list_of(one_of([constant(& &1), one_or_two_path_aliases()]),
                    length: length(paths)
                  ),
                values <- list_of(binary(max_length: 8), length: length(paths)),
                max_runs: 200 do
        files = Enum.zip(paths, values)

        seed =
          for {{path, value}, spell} <- Enum.zip(files, spellings), into: %{} do
            {spell.(path), value}
          end

        assert VFS.Memory.new(seed).tree == Map.new(files)
      end
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: line_range with last < first or last < 1 is :einval
  # ─────────────────────────────────────────────────────────────────────
  #
  # The `:line_range` option is documented as 1-based inclusive
  # `{first, last}`. Any (first, last) pair where last is an integer
  # less than max(first, 1) is malformed — the contract says it must
  # return `{:error, %VFS.Error{kind: :einval}}`, never an empty or
  # surprising slice.
  #
  # The motivation: agent tools use `:line_range` to retrieve precise
  # context windows from source files. A malformed range must fail
  # loudly so the tool / agent / model can pivot. Silently returning
  # incorrect data is worst-case behavior for an LLM tool boundary.
  #
  # Catches Issue 4 (last < first slips through validation).
  describe "line_range: malformed pairs are :einval" do
    setup do
      mem = VFS.Memory.new(%{"/x" => "line1\nline2\nline3\nline4\nline5\n"})
      {:ok, mem: mem}
    end

    property "any (first, last) with last < max(first, 1) returns :einval", %{mem: mem} do
      # Construct malformed pairs directly: pick first >= 1, then pick
      # last as either negative or strictly less than first. No filter
      # — every generated pair is guaranteed-malformed.
      check all first <- integer(1..20),
                last <- one_of([integer(-50..0), integer(1..20) |> map(&min(&1, first - 1))]),
                last < max(first, 1),
                max_runs: 100 do
        result = VFS.Mountable.stream_read(mem, "/x", line_range: {first, last})

        assert match?({:error, %VFS.Error{kind: :einval}}, result), """
        line_range: {#{first}, #{last}} should be :einval but returned:
        #{inspect(result)}
        """
      end
    end

    property "valid ranges (1 <= first <= last <= line_count) succeed", %{mem: mem} do
      # Generate well-formed pairs by construction rather than
      # filtering — `last = first + offset` guarantees `last >= first`
      # without throwing away any generated value (which would trigger
      # StreamData.FilterTooNarrowError on tight ranges).
      check all first <- integer(1..5),
                offset <- integer(0..5),
                max_runs: 30 do
        last = first + offset
        assert {:ok, stream, _} = VFS.Mountable.stream_read(mem, "/x", line_range: {first, last})
        result = stream |> Enum.to_list() |> IO.iodata_to_binary()
        assert is_binary(result)
      end
    end

    property "valid range with last == :end always succeeds", %{mem: mem} do
      check all first <- integer(1..6), max_runs: 10 do
        assert {:ok, _, _} = VFS.Mountable.stream_read(mem, "/x", line_range: {first, :end})
      end
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: stat / readdir / exists? / read_file all agree on a path
  # ─────────────────────────────────────────────────────────────────────
  #
  # The four observation primitives all answer aspects of "what is at
  # this path?" If `stat` says `:regular`, `readdir` must say
  # `:enotdir` (and `read_file` must succeed); if `stat` says
  # `:directory`, `readdir` must succeed (and `read_file` must error
  # with `:eisdir`); if `stat` says `:enoent`, all of `exists?`,
  # `readdir`, and `read_file` must report path-doesn't-exist too.
  #
  # No backend should leak a contradictory view of the same path
  # across these four operations.
  describe "observation consistency: stat / readdir / exists? / read_file agree" do
    property "any path in a freshly-built backend has a coherent type" do
      check all paths <- well_formed_seed_paths(), max_runs: 50 do
        seed = Map.new(paths, fn p -> {p, "x"} end)
        mem = VFS.Memory.new(seed)

        all_paths = paths ++ ["/", "/missing", "/foo/bar/baz"]

        for p <- all_paths do
          stat = VFS.Mountable.stat(mem, p)
          {exists, _} = VFS.Mountable.exists?(mem, p)
          readdir = VFS.Mountable.readdir(mem, p)
          read = VFS.Mountable.stream_read(mem, p, [])

          case stat do
            {:ok, %VFS.Stat{type: :regular}, _} ->
              assert exists, "stat says regular but exists? false for #{p}"

              assert match?({:error, %VFS.Error{kind: :enotdir}}, readdir),
                     "stat says regular but readdir is #{inspect(readdir)} for #{p}"

              assert match?({:ok, _, _}, read), "stat says regular but read failed for #{p}"

            {:ok, %VFS.Stat{type: :directory}, _} ->
              assert exists, "stat says directory but exists? false for #{p}"

              assert match?({:ok, _, _}, readdir),
                     "stat says directory but readdir is #{inspect(readdir)} for #{p}"

              assert match?({:error, %VFS.Error{kind: :eisdir}}, read),
                     "stat says directory but read is #{inspect(read)} for #{p}"

            {:error, %VFS.Error{kind: :enoent}} ->
              refute exists, "stat says enoent but exists? true for #{p}"

              assert match?({:error, %VFS.Error{kind: :enoent}}, readdir),
                     "stat says enoent but readdir is #{inspect(readdir)} for #{p}"

              assert match?({:error, %VFS.Error{kind: :enoent}}, read),
                     "stat says enoent but read is #{inspect(read)} for #{p}"

            other ->
              flunk("unexpected stat for #{p}: #{inspect(other)}")
          end
        end
      end
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: write_file / read_file round-trip
  # ─────────────────────────────────────────────────────────────────────
  describe "write/read round-trip" do
    property "for any binary content, write then read returns the same bytes" do
      check all path <- member_of(["/a", "/dir/b", "/x/y/z"]),
                content <- binary(min_length: 0, max_length: 200),
                max_runs: 50 do
        mem = VFS.Memory.new()
        {:ok, mem} = VFS.Mountable.write_file(mem, path, content, [])
        {:ok, stream, _} = VFS.Mountable.stream_read(mem, path, [])
        assert stream |> Enum.to_list() |> IO.iodata_to_binary() == content
      end
    end

    property "post-write, stat reports :regular and the correct size" do
      check all content <- binary(max_length: 100), max_runs: 30 do
        mem = VFS.Memory.new()
        {:ok, mem} = VFS.Mountable.write_file(mem, "/a", content, [])
        {:ok, stat, _} = VFS.Mountable.stat(mem, "/a")
        assert stat.type == :regular
        assert stat.size == byte_size(content)
      end
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: write_file/4 content — a binary, or ArgumentError
  # ─────────────────────────────────────────────────────────────────────
  #
  # Issue #18: content that is not a binary used to fail the function
  # head, and a FunctionClauseError's stack trace carries the arguments
  # of the call: a host that logs exceptions logged the whole file body.
  describe "adversarial inputs: write_file/4 content" do
    @write_file_prefix "VFS.write_file/4 expects a binary as its third argument " <>
                         "(the content to write), got: "

    property "any content that is not a binary raises ArgumentError that describes it by shape" do
      seed = %{"/a" => "x", "/d/e" => "y"}

      backends = [
        VFS.Memory.new(seed),
        VFS.Test.AppService.new(seed),
        VFS.Test.LazyFake.new(seed),
        VFS.new() |> VFS.mount("/", VFS.Memory.new(seed)),
        VFS.new()
      ]

      content =
        one_of([
          member_of([nil, :atom, 1, 1.5, ~c"chars", ["io", "data"], [<<1>> | "tail"]]),
          non_binary_term(),
          non_plain_map_term(),
          term()
        ])
        |> filter(&(not is_binary(&1)))

      # A bad path does not change the answer: the content is checked first.
      path = one_of([member_of(["/a", "/d", "/new", "relative", ""]), term()])

      check all content <- content,
                path <- path,
                fs <- member_of(backends),
                opts <- member_of([:default, []]),
                max_runs: 400 do
        error =
          assert_raise ArgumentError, fn ->
            case opts do
              :default -> VFS.write_file(fs, path, content)
              opts -> VFS.write_file(fs, path, content, opts)
            end
          end

        assert @write_file_prefix <> shape = error.message
        assert byte_size(shape) < 200

        # nil and booleans are printed as they are: they hold no data.
        if not (is_nil(content) or is_boolean(content)) do
          refute shape =~ inspect(content)
        end
      end
    end

    # The property above only notices the whole term echoed. Here the
    # content carries a marker somewhere inside it (a string, an atom or
    # a charlist; as a list element, a tuple element, a map key or a map
    # value), and the message must not contain the marker.
    #
    # No generated map has a `:__struct__` key. `__describe__/2` takes a
    # map with an atom under `:__struct__` for a struct and prints that
    # atom as the module name, so `%{__struct__: marker_atom}` would
    # show the marker. That is issue #38, shared with `append_file/3`
    # and `VFS.Memory.new/1`, and is not changed here. The keys below
    # are only ever the marker itself or a container, never `:__struct__`.
    property "a marker anywhere inside the content never reaches the message" do
      marker = "sk-live-MARKER"

      leaf =
        member_of([marker, String.to_atom(marker), String.to_charlist(marker), "pad", 7, nil])

      nested =
        tree(leaf, fn inner ->
          one_of([
            list_of(inner, max_length: 3),
            map({inner, inner}, fn {a, b} -> {a, b} end),
            map({inner, inner, inner}, fn {a, b, c} -> {a, b, c} end),
            map_of(inner, inner, max_length: 3)
          ])
        end)

      content =
        one_of([
          constant(String.to_atom(marker)),
          constant(String.to_charlist(marker)),
          map(nested, &[marker, &1]),
          map(nested, &[&1 | marker]),
          map(nested, &{&1, marker}),
          map(nested, &%{marker => &1}),
          map(nested, &%{&1 => marker}),
          map(nested, &%{String.to_atom(marker) => &1}),
          map(nested, &%{"key" => String.to_atom(marker), "more" => &1})
        ])

      check all content <- content, max_runs: 400 do
        error =
          assert_raise ArgumentError, fn -> VFS.write_file(VFS.Memory.new(), "/a", content) end

        assert @write_file_prefix <> _shape = error.message
        refute error.message =~ marker
        refute String.downcase(error.message) =~ "sk-live"
      end
    end

    test "the error never echoes the content" do
      for secret <- [:"sk-live-atom", ["sk-live-list"], %{"sk-live-key" => "sk-live-value"}, 4242] do
        error =
          assert_raise ArgumentError, fn -> VFS.write_file(VFS.Memory.new(), "/a", secret) end

        refute error.message =~ "sk-live"
        refute error.message =~ "4242"
      end
    end

    test "no telemetry span is opened" do
      ref = make_ref()
      test_pid = self()

      :telemetry.attach_many(
        {__MODULE__, ref},
        [[:vfs, :write_file, :start], [:vfs, :write_file, :exception]],
        fn event, _measurements, _meta, _config -> send(test_pid, {ref, event}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach({__MODULE__, ref}) end)

      for content <- [["io", "data"], ~c"chars", nil] do
        assert_raise ArgumentError, fn -> VFS.write_file(VFS.Memory.new(), "/a", content) end
      end

      refute_received {^ref, _event}
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: rm / read agree
  # ─────────────────────────────────────────────────────────────────────
  describe "rm + read agreement" do
    property "after rm of a file, stat / read / exists? all report enoent / false" do
      check all content <- binary(max_length: 50), max_runs: 30 do
        mem = VFS.Memory.new()
        {:ok, mem} = VFS.Mountable.write_file(mem, "/x", content, [])
        {:ok, mem} = VFS.Mountable.rm(mem, "/x", [])

        {exists, _} = VFS.Mountable.exists?(mem, "/x")
        refute exists
        assert match?({:error, %VFS.Error{kind: :enoent}}, VFS.Mountable.stat(mem, "/x"))
        assert match?({:error, %VFS.Error{kind: :enoent}}, VFS.Mountable.stream_read(mem, "/x", []))
      end
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: materialize is idempotent
  # ─────────────────────────────────────────────────────────────────────
  #
  # `VFS.Mountable.materialize/2` claims to "pre-warm any internal
  # cache", and that a non-lazy backend does no I/O (`VFS.Memory` only
  # builds a missing directory index). Two calls must produce equivalent state —
  # neither tighter nor looser than one. Any consumer that calls
  # materialize twice (e.g. in retry logic, or as a defensive measure)
  # gets the same result.
  describe "materialize idempotence" do
    test "two materialize calls produce the same observable state — Memory" do
      mem = VFS.Memory.new(%{"/a" => "x", "/b/c" => "y"})
      {:ok, once} = VFS.Mountable.materialize(mem, [])
      {:ok, twice} = VFS.Mountable.materialize(once, [])
      assert once == twice
    end

    test "two materialize calls produce the same cache — GitFake (lazy backend)" do
      repo = VFS.Test.GitFake.commit(%{"/a" => "1", "/b" => "2"})
      {:ok, primed1} = VFS.Mountable.materialize(repo, [])
      {:ok, primed2} = VFS.Mountable.materialize(primed1, [])
      assert primed1.cache == primed2.cache
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: a materialize error names the path in the caller's view
  # ─────────────────────────────────────────────────────────────────────
  #
  # `%VFS.Error{}` documents `:path` as "the path that failed, in the
  # user's view". A backend reports paths in its own namespace; the mount
  # table joins the mountpoint on, at every nesting depth. Whatever the
  # backend reports, the result is under the mountpoint — a `..` or a
  # doubled slash in a backend's path does not name a place outside the
  # mount — and a path the table cannot route by (not an absolute
  # binary) is handed back as it came, never a raise.
  describe "materialize errors: :path is in the caller's view" do
    property "the path is the mountpoint chain joined with the backend's normalized path" do
      check all chain <- mountpoint_chain_gen(),
                segments <- backend_path_segments_gen(),
                opts <- materialize_opts_gen(),
                max_runs: 300 do
        backend_path = "/" <> Enum.join(segments, "/")
        error = VFS.Error.new(:eio, path: backend_path)
        fs = nest_in_tables(VFS.Test.MaterializeFails.new(error: error), chain)

        expected = Enum.reduce(chain, model_normalize(segments), &join_under/2)
        outermost = List.last(chain)

        assert {:error, %VFS.Error{kind: :eio} = err} = VFS.materialize(fs, opts)
        assert err.path == expected
        assert err.mount == outermost
        assert err.message == ":eio at #{expected}"

        # Nothing else is mounted in these tables, so the reported path
        # must route back to the backend that failed: a point lookup of
        # it reaches that backend (whose `stat/2` always fails) and the
        # table reports the same path and mount. This shows the path is
        # one the table resolves to that mount, not that every op in
        # every table agrees — a sibling mount can own the path instead.
        assert {:error, %VFS.Error{path: ^expected, mount: ^outermost}} = VFS.stat(fs, expected)
      end
    end

    property "a path that is not an absolute binary comes back as it is, with the mount set" do
      check all chain <- mountpoint_chain_gen(),
                path <- unroutable_path_gen() do
        error = %VFS.Error{kind: :eio, path: path, message: "as reported"}
        fs = nest_in_tables(VFS.Test.MaterializeFails.new(error: error), chain)

        assert {:error, %VFS.Error{kind: :eio} = err} = VFS.materialize(fs)
        assert err.path == path
        assert err.mount == List.last(chain)
        assert err.message == "as reported"
      end
    end

    test "an error that names no path keeps its default message" do
      fs = VFS.mount(VFS.new(), "/repo", VFS.Test.MaterializeFails.new())

      assert {:error, %VFS.Error{kind: :eio, path: nil, mount: "/repo", message: ":eio"}} =
               VFS.materialize(fs)
    end

    test "a backend's custom message survives the path rewrite" do
      error = VFS.Error.new(:eio, path: "/blobs/abc", message: "disk on fire")
      fs = nest_in_tables(VFS.Test.MaterializeFails.new(error: error), ["/repo", "/out"])

      assert {:error, %VFS.Error{path: "/out/repo/blobs/abc", mount: "/out"} = err} =
               VFS.materialize(fs)

      assert err.message == "disk on fire"
    end

    test "mounts before the failing one do not change the path" do
      error = VFS.Error.new(:eio, path: "/blobs/abc")

      fs =
        VFS.new()
        |> VFS.mount("/a", VFS.Memory.new(%{"/blobs/abc" => "x"}))
        |> VFS.mount("/repo", VFS.Test.MaterializeFails.new(error: error))

      assert {:error, %VFS.Error{path: "/repo/blobs/abc", mount: "/repo"}} = VFS.materialize(fs)
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: a mount table hands materialize's opts to every mount
  # ─────────────────────────────────────────────────────────────────────
  #
  # `VFS.materialize/2` says a table passes `opts` to each mount
  # unchanged. The test backend reports the options it was handed.
  # `VFS.materialize/2` says a table "stops at the first that fails".
  # Mounts are materialized longest mountpoint first, so the failing one
  # here runs before the other; the other must never be called.
  describe "materialize: a mount table stops at the first mount that fails" do
    test "a mount after the failing one is not materialized" do
      fs =
        VFS.new()
        |> VFS.mount("/z", VFS.Test.MaterializeFails.new(error: nil))
        |> VFS.mount("/fails/first", VFS.Test.MaterializeFails.new())

      assert [{"/fails/first", _}, {"/z", _}] = fs.mounts

      assert {:error, %VFS.Error{kind: :eio, mount: "/fails/first"}} = VFS.materialize(fs)
      assert_received {:materialize, _}
      refute_received {:materialize, _}
    end
  end

  describe "materialize: a mount table passes opts to every mount unchanged" do
    property "each mount, at every nesting depth, receives the caller's opts" do
      check all chain <- mountpoint_chain_gen(),
                opts <- materialize_opts_gen() do
        succeeds = VFS.Test.MaterializeFails.new(error: nil)

        fs =
          VFS.new()
          |> VFS.mount("/first", succeeds)
          |> VFS.mount("/second", nest_in_tables(succeeds, chain))

        assert {:ok, _fs} = VFS.materialize(fs, opts)
        assert_received {:materialize, ^opts}
        assert_received {:materialize, ^opts}
        refute_received {:materialize, _}
      end
    end

    property "the mount that fails received them too" do
      check all chain <- mountpoint_chain_gen(),
                opts <- materialize_opts_gen() do
        fs = nest_in_tables(VFS.Test.MaterializeFails.new(), chain)

        assert {:error, %VFS.Error{kind: :eio}} = VFS.materialize(fs, opts)
        assert_received {:materialize, ^opts}
        refute_received {:materialize, _}
      end
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: a strict walk's error elements name the caller's path too
  # ─────────────────────────────────────────────────────────────────────
  #
  # The same rewrite, for the `{:error, %VFS.Error{}}` elements a
  # backend's strict walk yields through a mount table: under the
  # mountpoint whatever the backend reports, and never a raise for a
  # path the table cannot route by.
  describe "strict walk errors through a mount table: :path is in the caller's view" do
    property "the path is the mountpoint chain joined with the backend's normalized path" do
      check all chain <- mountpoint_chain_gen(),
                segments <- backend_path_segments_gen() do
        error = VFS.Error.new(:eio, path: "/" <> Enum.join(segments, "/"))
        fs = nest_in_tables(VFS.Test.MaterializeFails.new(walk: [{:error, error}]), chain)

        expected = Enum.reduce(chain, model_normalize(segments), &join_under/2)

        assert [{:error, %VFS.Error{kind: :eio} = err}] =
                 fs |> VFS.walk("/", strict: true) |> Enum.to_list()

        assert err.path == expected
        assert err.mount == List.last(chain)
        assert err.message == ":eio at #{expected}"
      end
    end

    property "a path that is not an absolute binary comes back as it is, with the mount set" do
      check all chain <- mountpoint_chain_gen(),
                path <- unroutable_path_gen() do
        error = %VFS.Error{kind: :eio, path: path, message: "as reported"}
        fs = nest_in_tables(VFS.Test.MaterializeFails.new(walk: [{:error, error}]), chain)

        assert [{:error, %VFS.Error{kind: :eio} = err}] =
                 fs |> VFS.walk("/", strict: true) |> Enum.to_list()

        assert err.path == path
        assert err.mount == List.last(chain)
        assert err.message == "as reported"
      end
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: byte_range validates malformed pairs
  # ─────────────────────────────────────────────────────────────────────
  #
  # `:byte_range` is `{start, length}`. start must be a non-negative
  # integer; length must be a non-negative integer. Anything else is
  # `:einval` — same loud-failure principle as `:line_range`.
  describe "byte_range: malformed pairs are :einval" do
    setup do
      mem = VFS.Memory.new(%{"/x" => "abcdefgh"})
      {:ok, mem: mem}
    end

    property "negative start always fails :einval", %{mem: mem} do
      check all start <- integer(-1000..-1),
                length <- integer(0..100),
                max_runs: 30 do
        result = VFS.Mountable.stream_read(mem, "/x", byte_range: {start, length})
        assert match?({:error, %VFS.Error{kind: :einval}}, result)
      end
    end

    property "negative length always fails :einval", %{mem: mem} do
      check all start <- integer(0..100),
                length <- integer(-1000..-1),
                max_runs: 30 do
        result = VFS.Mountable.stream_read(mem, "/x", byte_range: {start, length})
        assert match?({:error, %VFS.Error{kind: :einval}}, result)
      end
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: capabilities reflect actual behavior
  # ─────────────────────────────────────────────────────────────────────
  describe "capabilities/1 — declared capabilities match observed behavior" do
    test "Memory: declares :read+:write; both work" do
      caps = VFS.Mountable.capabilities(VFS.Memory.new())
      assert :read in caps
      assert :write in caps
    end

    test "GitFake: declares :read but not :write; mutations are :erofs" do
      repo = VFS.Test.GitFake.commit(%{"/a" => "x"})
      caps = VFS.Mountable.capabilities(repo)
      assert :read in caps
      refute :write in caps
      assert {:error, %VFS.Error{kind: :erofs}} = VFS.Mountable.write_file(repo, "/x", "y", [])
      assert {:error, %VFS.Error{kind: :erofs}} = VFS.Mountable.mkdir(repo, "/d", [])
      assert {:error, %VFS.Error{kind: :erofs}} = VFS.Mountable.rm(repo, "/a", [])
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: rename/3 moves one file within one mount
  # ─────────────────────────────────────────────────────────────────────
  describe "rename/3 — moves within a mount, :exdev across mounts" do
    # Paths where one can be a prefix of another, so a rename can meet a
    # directory (:eisdir) or a file where a directory is needed (:enotdir).
    # Run on a bare backend, through a mount table (one mount at "/m"), and
    # through tables where "/x" is a synthetic directory: a directory only
    # because of the mount at "/x/y", with and without a root mount.
    @rename_cases [
      {"a bare VFS.Memory", :bare, ["/a", "/a/b", "/a/b/c", "/b", "/d/c"]},
      {"a mount table", ["/m"], ["/m/a", "/m/a/b", "/m/a/b/c", "/m/b", "/m/d/c"]},
      {"a mount table with a synthetic directory", ["/", "/x/y"],
       ["/a", "/a/b", "/x", "/x/new", "/x/y", "/x/y/f", "/x/y/f/g", "/b"]},
      {"a rootless mount table with a synthetic directory", ["/x/y"],
       ["/a", "/x", "/x/new", "/x/y", "/x/y/f", "/x/y/f/g", "/x/y/h"]}
    ]

    for {label, mounts, paths} <- @rename_cases do
      property "any sequence of writes and renames on #{label} matches a plain map of binaries" do
        mounts = unquote(mounts)
        paths = unquote(paths)

        start = rename_start(mounts)

        op =
          one_of([
            tuple({constant(:write), member_of(paths), binary(max_length: 6)}),
            tuple({constant(:rename), member_of(paths), member_of(paths)})
          ])

        check all ops <- list_of(op, max_length: 20), max_runs: 200 do
          {fs, model} =
            Enum.reduce(ops, {start, %{}}, fn op, {fs, model} ->
              {result, expected} =
                case op do
                  {:write, path, bytes} ->
                    {VFS.write_file(fs, path, bytes), model_write(model, mounts, path, bytes)}

                  {:rename, from, to} ->
                    {VFS.rename(fs, from, to), model_rename(model, mounts, from, to)}
                end

              case {result, expected} do
                {{:ok, fs}, {:ok, model}} ->
                  {fs, model}

                {{:error, %VFS.Error{kind: kind}}, {:error, kind}} ->
                  {fs, model}

                {got, _} ->
                  flunk(
                    "#{inspect(op)} on #{inspect(model)}: got #{inspect(got)}, " <>
                      "the model predicts #{inspect(expected)}"
                  )
              end
            end)

          walked = fs |> VFS.walk("/") |> Enum.map(&elem(&1, 0)) |> Enum.sort()
          assert walked == model |> Map.keys() |> Enum.sort()

          for {path, expected} <- model do
            assert {:ok, ^expected, _} = VFS.read_file(fs, path)
          end
        end
      end
    end

    # A synthetic directory is a path that is a directory only because a
    # mount sits beneath it: "/x" with a mount at "/x/y". rename/3 promises
    # :eisdir for a directory at either end; these pin that the promise
    # covers this kind of directory, with and without a root mount.
    for {label, root?} <- [{"with a root mount", true}, {"with no root mount", false}] do
      test "to a synthetic directory is :eisdir and keeps the source, #{label}" do
        fs = synthetic_mounts(unquote(root?))
        # A source the table can hold in either shape, and one in each mount.
        sources = if unquote(root?), do: ["/a.txt", "/x/y/k"], else: ["/x/y/k"]

        for from <- sources do
          {:ok, fs} = VFS.write_file(fs, from, "body")

          assert {:error, %VFS.Error{kind: :eisdir, path: "/x"}} = VFS.rename(fs, from, "/x")
          assert {:ok, "body", _} = VFS.read_file(fs, from)
          assert {:ok, %VFS.Stat{type: :directory}, _} = VFS.stat(fs, "/x")
          assert {:ok, ["y"], _} = VFS.readdir(fs, "/x")
        end
      end

      test "from a synthetic directory is :eisdir and creates nothing, #{label}" do
        fs = synthetic_mounts(unquote(root?))
        before = fs |> VFS.walk("/", include_dirs: true) |> Enum.sort()

        for to <- ["/b.txt", "/x/y/b.txt", "/x", "/elsewhere/b"] do
          assert {:error, %VFS.Error{kind: :eisdir, path: "/x"}} = VFS.rename(fs, "/x", to)
        end

        assert before == fs |> VFS.walk("/", include_dirs: true) |> Enum.sort()
        assert {false, _} = VFS.exists?(fs, "/b.txt")
        assert {false, _} = VFS.exists?(fs, "/x/y/b.txt")
      end
    end

    test "a backend file shadowed by a mount beneath it is a directory to rename, until umount" do
      fs =
        VFS.new()
        |> VFS.mount("/", VFS.Memory.new(%{"/x" => "shadowed", "/a.txt" => "body"}))
        |> VFS.mount("/x/y", VFS.Memory.new(%{"/k" => "K"}))

      assert {:error, %VFS.Error{kind: :eisdir, path: "/x"}} = VFS.rename(fs, "/x", "/b.txt")
      assert {:error, %VFS.Error{kind: :eisdir, path: "/x"}} = VFS.rename(fs, "/a.txt", "/x")
      assert {:error, %VFS.Error{kind: :eisdir, path: "/x"}} = VFS.rename(fs, "/x/y/k", "/x")
      assert {:ok, "body", _} = VFS.read_file(fs, "/a.txt")
      assert {false, _} = VFS.exists?(fs, "/b.txt")

      # As for a write: the root backend still holds a file at "/x", so
      # nothing can be put below it there (moduledoc, "Synthetic directories").
      assert {:error, %VFS.Error{kind: :enotdir}} = VFS.rename(fs, "/a.txt", "/x/new")
      assert {:ok, "body", _} = VFS.read_file(fs, "/a.txt")

      # The file is still in the root backend, byte for byte.
      assert [{"/x/y", _}, {"/", root}] = VFS.mounts(fs)
      assert {:ok, "shadowed", _} = VFS.read_file(root, "/x")

      fs = VFS.umount(fs, "/x/y")
      assert {:ok, %VFS.Stat{type: :regular}, _} = VFS.stat(fs, "/x")
      assert {:ok, fs} = VFS.rename(fs, "/x", "/b.txt")
      assert {:ok, "shadowed", fs} = VFS.read_file(fs, "/b.txt")
      assert {:ok, fs} = VFS.rename(fs, "/a.txt", "/x")
      assert {:ok, "body", _} = VFS.read_file(fs, "/x")
    end

    # A child of a synthetic directory belongs to whichever mount routes
    # it, which is never the mount that made the directory synthetic.
    test "to a child of a synthetic directory: the mount that owns the child decides" do
      fs = synthetic_mounts(true)
      {:ok, fs} = VFS.write_file(fs, "/a.txt", "body")
      {:ok, fs} = VFS.write_file(fs, "/x/y/k", "K")

      # "/x/new" is routed to the root mount, as "/a.txt" is: a plain move.
      assert {:ok, moved} = VFS.rename(fs, "/a.txt", "/x/new")
      assert {:ok, "body", moved} = VFS.read_file(moved, "/x/new")
      assert {false, moved} = VFS.exists?(moved, "/a.txt")
      # The synthetic directory now has a real entry beside the mount.
      assert {:ok, ["new", "y"], moved} = VFS.readdir(moved, "/x")
      assert {:ok, back} = VFS.rename(moved, "/x/new", "/a.txt")
      assert {:ok, "body", _} = VFS.read_file(back, "/a.txt")

      # From the mount beneath, "/x/new" is another mount.
      assert {:error, %VFS.Error{kind: :exdev, path: "/x/new", mount: "/"}} =
               VFS.rename(fs, "/x/y/k", "/x/new")

      assert {:ok, "K", _} = VFS.read_file(fs, "/x/y/k")
      assert {false, _} = VFS.exists?(fs, "/x/new")
    end

    test "to a child of a synthetic directory no mount owns is :exdev; a missing source is :enoent" do
      fs = synthetic_mounts(false)
      {:ok, fs} = VFS.write_file(fs, "/x/y/k", "K")

      # A plain write there has nowhere to go; a rename says why it cannot.
      assert {:error, %VFS.Error{kind: :enoent}} = VFS.write_file(fs, "/x/new", "body")

      assert {:error, %VFS.Error{kind: :exdev, path: "/x/new", mount: nil}} =
               VFS.rename(fs, "/x/y/k", "/x/new")

      assert {:ok, "K", _} = VFS.read_file(fs, "/x/y/k")
      assert {:ok, ["y"], _} = VFS.readdir(fs, "/x")

      # The source is looked at first: nothing is at "/x/new" to move.
      assert {:error, %VFS.Error{kind: :enoent, path: "/x/new"}} =
               VFS.rename(fs, "/x/new", "/x/y/k")
    end

    # Both a directory target and a cross-mount rename: :eisdir wins, for a
    # directory a backend holds as for a synthetic one, so the answer for a
    # directory does not depend on how the mounts are laid out.
    test "a directory at either end is :eisdir even when the rename is also across mounts" do
      {:ok, fs} = VFS.write_file(mixed_mounts(), "/a", "body")
      {:ok, fs} = VFS.write_file(fs, "/dir/f", "f")
      {:ok, fs} = VFS.write_file(fs, "/svc/d/f", "s")

      assert {:error, %VFS.Error{kind: :eisdir, path: "/svc/d", mount: "/svc"}} =
               VFS.rename(fs, "/a", "/svc/d")

      # A mountpoint is a directory.
      assert {:error, %VFS.Error{kind: :eisdir, path: "/svc"}} = VFS.rename(fs, "/a", "/svc")
      assert {:error, %VFS.Error{kind: :eisdir, path: "/dir"}} = VFS.rename(fs, "/dir", "/svc/x")
      assert {:error, %VFS.Error{kind: :eisdir, path: "/svc/d"}} = VFS.rename(fs, "/svc/d", "/x")

      # A file, or nothing, at a target in another mount is still :exdev.
      assert {:error, %VFS.Error{kind: :exdev}} = VFS.rename(fs, "/a", "/svc/d/f")
      assert {:error, %VFS.Error{kind: :exdev}} = VFS.rename(fs, "/a", "/svc/d/new")
      assert {:ok, "body", _} = VFS.read_file(fs, "/a")
      assert {:ok, "s", _} = VFS.read_file(fs, "/svc/d/f")
    end

    test "a target whose ancestor is a file returns :enotdir and keeps the source" do
      fs = VFS.Memory.new(%{"/a" => "body", "/f" => "file"})

      assert {:error, %VFS.Error{kind: :enotdir, path: "/f/x"}} = VFS.rename(fs, "/a", "/f/x")
      assert {:ok, "body", _} = VFS.read_file(fs, "/a")
    end

    test "a file moved under itself (/a to /a/b) returns :enotdir and keeps the source" do
      fs = VFS.Memory.new(%{"/a" => "body"})

      assert {:error, %VFS.Error{kind: :enotdir, path: "/a/b"}} = VFS.rename(fs, "/a", "/a/b")
      assert {:ok, "body", _} = VFS.read_file(fs, "/a")
    end

    test "across mounts returns :exdev and changes nothing" do
      {:ok, fs} = VFS.write_file(mixed_mounts(), "/a", "body")
      {:ok, fs} = VFS.write_file(fs, "/svc/b", "other")

      assert {:error, %VFS.Error{kind: :exdev, path: "/svc/b"}} = VFS.rename(fs, "/a", "/svc/b")
      assert {:error, %VFS.Error{kind: :exdev}} = VFS.rename(fs, "/svc/b", "/new")
      assert {:ok, "body", _} = VFS.read_file(fs, "/a")
      assert {:ok, "other", _} = VFS.read_file(fs, "/svc/b")
    end

    test "to a path no mount owns returns :exdev" do
      fs = VFS.new() |> VFS.mount("/repo", VFS.Memory.new(%{"/a" => "x"}))
      assert {:error, %VFS.Error{kind: :exdev}} = VFS.rename(fs, "/repo/a", "/elsewhere/a")
    end

    test ":exdev carries the outermost mountpoint that owns the target, nil when none does" do
      inner =
        VFS.new()
        |> VFS.mount("/svc", VFS.Test.AppService.new(%{"/a" => "s"}))
        |> VFS.mount("/mem", VFS.Memory.new())

      fs = mixed_mounts() |> VFS.mount("/n", inner)
      {:ok, fs} = VFS.write_file(fs, "/a", "body")

      assert {:error, %VFS.Error{kind: :exdev, path: "/svc/b", mount: "/svc"}} =
               VFS.rename(fs, "/a", "/svc/b")

      assert {:error, %VFS.Error{kind: :exdev, path: "/b", mount: "/"}} =
               VFS.rename(fs, "/n/svc/a", "/b")

      # Between two mounts of the nested table: the outer mountpoint, as
      # for every other error that table reports.
      assert {:error, %VFS.Error{kind: :exdev, path: "/n/mem/b", mount: "/n"}} =
               VFS.rename(fs, "/n/svc/a", "/n/mem/b")

      # The nested table has no mount for "/other", the outer one still owns it.
      assert {:error, %VFS.Error{kind: :exdev, path: "/n/other/b", mount: "/n"}} =
               VFS.rename(fs, "/n/svc/a", "/n/other/b")

      rootless = VFS.new() |> VFS.mount("/repo", VFS.Memory.new(%{"/a" => "x"}))

      assert {:error, %VFS.Error{kind: :exdev, path: "/elsewhere/a", mount: nil}} =
               VFS.rename(rootless, "/repo/a", "/elsewhere/a")
    end

    # LIMIT, pinned so it cannot change silently: the same-mount check
    # follows `%VFS{}` mount tables only. A mount table held inside any
    # other struct is opaque to it (seeing inside would take a protocol
    # change), so a rename between that table's mounts is carried out as a
    # write and a remove instead of returning :exdev.
    test "a mount table inside a wrapper struct is treated as one mount: no :exdev" do
      table =
        VFS.new()
        |> VFS.mount("/", VFS.Memory.new(%{"/a" => "body"}))
        |> VFS.mount("/svc", VFS.Test.AppService.new())

      assert {:error, %VFS.Error{kind: :exdev}} = VFS.rename(table, "/a", "/svc/a")

      wrapped = VFS.Test.PassThrough.new(table)
      assert {:ok, wrapped} = VFS.rename(wrapped, "/a", "/svc/a")
      assert {:ok, "body", wrapped} = VFS.read_file(wrapped, "/svc/a")
      assert {false, _} = VFS.exists?(wrapped, "/a")

      # Mounting the wrapper changes nothing: the outer table sees one mount.
      outer = VFS.new() |> VFS.mount("/w", VFS.Test.PassThrough.new(table))
      assert {:ok, outer} = VFS.rename(outer, "/w/a", "/w/svc/a")
      assert {:ok, "body", _} = VFS.read_file(outer, "/w/svc/a")
    end

    property "adversarial inputs: any from/to gives a result tuple or the malformed-path ArgumentError" do
      seed = %{"/a" => "x", "/d/e" => "y"}
      table = VFS.new() |> VFS.mount("/", VFS.Memory.new(seed)) |> VFS.mount("/m", VFS.Memory.new())

      path =
        one_of([
          member_of(["/a", "/d", "/d/e", "/m/x", "/", "a", ""]),
          normalized_path_gen(),
          string(:printable),
          map(binary(), &("/" <> &1)),
          binary(),
          term()
        ])

      check all from <- path,
                to <- path,
                fs <- member_of([VFS.Memory.new(seed), table]),
                max_runs: 150 do
        if absolute?(from) and absolute?(to) do
          case VFS.rename(fs, from, to) do
            {:ok, fs} -> assert is_struct(fs)
            {:error, %VFS.Error{kind: kind}} -> assert kind in [:enoent, :eisdir, :enotdir, :exdev]
          end
        else
          # The same error the other helpers raise for the same path.
          bad = if absolute?(from), do: to, else: from
          expected = assert_raise ArgumentError, fn -> VFS.read_file(fs, bad) end
          raised = assert_raise ArgumentError, fn -> VFS.rename(fs, from, to) end
          assert raised.message == expected.message
        end
      end
    end

    test "within one mount of a mount table, nested tables included" do
      inner =
        VFS.new()
        |> VFS.mount("/svc", VFS.Test.AppService.new(%{"/a" => "s"}))
        |> VFS.mount("/", VFS.Memory.new())

      fs = VFS.new() |> VFS.mount("/n", inner)

      {:ok, fs} = VFS.rename(fs, "/n/svc/a", "/n/svc/b")
      assert {:ok, "s", fs} = VFS.read_file(fs, "/n/svc/b")
      assert {:error, %VFS.Error{kind: :exdev}} = VFS.rename(fs, "/n/svc/b", "/n/b")
    end

    test "on a read-only mount returns :erofs and keeps the source" do
      fs = mixed_mounts()
      assert {:error, %VFS.Error{kind: :erofs}} = VFS.rename(fs, "/ro/a", "/ro/b")
      assert {:ok, "ro", _} = VFS.read_file(fs, "/ro/a")
    end

    # Documented on `rename/3`: a directory target is `:eisdir` except
    # within a read-only mount, whose write refusal is reported first.
    test "a directory target inside a read-only mount: :erofs from within, :eisdir from outside" do
      ro = VFS.Test.GitFake.commit(%{"/a" => "ro", "/dir/f" => "x"})
      fs = VFS.new() |> VFS.mount("/", VFS.Memory.new(%{"/a" => "rw"})) |> VFS.mount("/ro", ro)

      assert {:error, %VFS.Error{kind: :erofs}} = VFS.rename(fs, "/ro/a", "/ro/dir")
      assert {:error, %VFS.Error{kind: :erofs}} = VFS.rename(ro, "/a", "/dir")
      assert {:error, %VFS.Error{kind: :eisdir}} = VFS.rename(fs, "/a", "/ro/dir")
    end

    # Documented on `rename/3`: "onto itself" compares normalized path
    # strings and nothing else. A backend for which two different strings
    # are one file gets a write and then a remove of that one file.
    test "known limitation: between two spellings of one file on a case-insensitive store, the file is removed" do
      fs = VFS.Test.CaseFold.new(%{"/log" => "body"})
      assert {:ok, "body", fs} = VFS.read_file(fs, "/LOG")

      assert {:ok, same} = VFS.rename(fs, "/log", "/x/../log")
      assert {:ok, "body", _} = VFS.read_file(same, "/log")

      assert {:ok, gone} = VFS.rename(fs, "/Log", "/log")
      assert {false, _} = VFS.exists?(gone, "/log")
      assert {false, _} = VFS.exists?(gone, "/Log")
    end
  end

  # rename/3 is a write then a remove, and an error returns no impl: the
  # one the write returned is discarded. A backend with its files outside
  # its struct and a listing inside it is then out of step with its own
  # store: the store has the file at both paths, and the value the caller
  # still holds does not know the target exists. Stated under "Atomicity"
  # on `rename/3`. Closing it means returning an impl with an error, a
  # new return shape for every caller. See issue #28.
  describe "known limitation: after a rename whose remove fails, the held value can deny a file its store has" do
    setup do
      store = start_supervised!({Agent, fn -> %{"/a" => "A"} end})
      %{store: store, held: VFS.Test.RemoteStore.new(store)}
    end

    @tag :known_limitation
    test "the store has both paths; the value passed in does not see the target", ctx do
      %{store: store, held: held} = ctx

      assert {:error, %VFS.Error{kind: :eio, path: "/a"}} = VFS.rename(held, "/a", "/dir/b")
      assert Agent.get(store, & &1) == %{"/a" => "A", "/dir/b" => "A"}

      assert {false, _} = VFS.exists?(held, "/dir/b")
      assert {:error, %VFS.Error{kind: :enoent}} = VFS.stat(held, "/dir/b")
      assert {:error, %VFS.Error{kind: :enoent}} = VFS.read_file(held, "/dir/b")
      assert {:ok, ["a"], _} = VFS.readdir(held, "/")
      assert ["/a"] == held |> VFS.walk("/") |> Enum.map(&elem(&1, 0))
      assert {:ok, %{"/a" => "A"}, _} = VFS.contents(held)

      # What the docs tell the caller to do: build the value again.
      rebuilt = VFS.Test.RemoteStore.new(store)
      assert {:ok, %{"/a" => "A", "/dir/b" => "A"}, _} = VFS.contents(rebuilt)
    end

    @tag :known_limitation
    test "the same through a mount table, which holds the backend value", ctx do
      fs = VFS.new() |> VFS.mount("/m", ctx.held)

      assert {:error, %VFS.Error{kind: :eio, path: "/m/a", mount: "/m"}} =
               VFS.rename(fs, "/m/a", "/m/b")

      assert Agent.get(ctx.store, & &1) == %{"/a" => "A", "/b" => "A"}
      assert {false, _} = VFS.exists?(fs, "/m/b")
      assert {:ok, ["a"], _} = VFS.readdir(fs, "/m")
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: capabilities_at/2 answers for the mount that owns the path
  # ─────────────────────────────────────────────────────────────────────
  #
  # `capabilities/1` of a mount table is what every mount shares, which
  # cannot say whether one path is writable. `capabilities_at/2` is the
  # per-path answer a caller uses to refuse a write before starting it.
  # See issue #4.
  describe "capabilities_at/2 — the owning mount's capabilities" do
    test "a mount table answers per mount, a bare backend for itself" do
      fs = mixed_mounts()

      assert VFS.capabilities_at(fs, "/any/file") == VFS.capabilities(VFS.Memory.new())
      assert VFS.capabilities_at(fs, "/svc/f") == VFS.capabilities(VFS.Test.AppService.new())

      assert VFS.capabilities_at(fs, "/ro/../ro/a") ==
               VFS.capabilities(VFS.Test.GitFake.commit(%{}))

      assert VFS.capabilities_at(VFS.Memory.new(), "/x") == VFS.capabilities(VFS.Memory.new())
    end

    test "a path equal to a mountpoint is answered by that mount" do
      fs = mixed_mounts()
      ro = VFS.capabilities(VFS.Test.GitFake.commit(%{}))

      assert VFS.capabilities_at(fs, "/ro") == ro
      assert VFS.capabilities_at(fs, "/ro/") == ro
      assert VFS.capabilities_at(fs, "/") == VFS.capabilities(VFS.Memory.new())
      assert VFS.capabilities_at(fs, "/svc") == VFS.capabilities(VFS.Test.AppService.new())
    end

    test "a name that only extends a mountpoint belongs to the mount around it" do
      fs = mixed_mounts()

      assert :write in VFS.capabilities_at(fs, "/rox")
      assert :write in VFS.capabilities_at(fs, "/ro2/f")
      assert :write in VFS.capabilities_at(fs, "/ro/../f")
      refute :write in VFS.capabilities_at(fs, "/x/../ro/f")
      refute :write in VFS.capabilities_at(fs, "//ro//f/")
    end

    test "a path that neither a mount nor a synthetic directory covers has no capabilities" do
      fs = VFS.new() |> VFS.mount("/repo", VFS.Memory.new())
      assert VFS.capabilities_at(fs, "/elsewhere") == MapSet.new()
      assert VFS.capabilities_at(fs, "/repox") == MapSet.new()
      assert VFS.capabilities_at(VFS.new(), "/") == MapSet.new()
    end

    test "a synthetic directory above a mount is readable and nothing more" do
      fs = VFS.new() |> VFS.mount("/a/b", VFS.Memory.new())

      for dir <- ["/", "/a", "/a/", "/x/../a"] do
        assert VFS.capabilities_at(fs, dir) == MapSet.new([:read])
        assert {true, _} = VFS.exists?(fs, dir)
        assert {:ok, _names, _} = VFS.readdir(fs, dir)
      end

      assert VFS.capabilities_at(fs, "/a/c") == MapSet.new()
      assert VFS.capabilities_at(fs, "/ab") == MapSet.new()
    end

    test "a synthetic directory inside a nested mount table is readable too" do
      inner = VFS.new() |> VFS.mount("/a/b", VFS.Memory.new())
      fs = VFS.new() |> VFS.mount("/n", inner)

      assert VFS.capabilities_at(fs, "/") == MapSet.new([:read])
      assert VFS.capabilities_at(fs, "/n") == MapSet.new([:read])
      assert VFS.capabilities_at(fs, "/n/a") == MapSet.new([:read])
      assert VFS.capabilities_at(fs, "/n/c") == MapSet.new()
      assert :write in VFS.capabilities_at(fs, "/n/a/b/f")
    end

    test "a synthetic directory of the outer table is readable when a nested table owns the path" do
      inner = VFS.new() |> VFS.mount("/a/b", VFS.Memory.new())
      fs = VFS.new() |> VFS.mount("/n", inner) |> VFS.mount("/n/x/y", VFS.Memory.new())

      assert {true, _} = VFS.exists?(fs, "/n/x")
      assert {:ok, ["y"], _} = VFS.readdir(fs, "/n/x")
      assert VFS.capabilities_at(fs, "/n/x") == MapSet.new([:read])
      assert VFS.capabilities_at(fs, "/n/z") == MapSet.new()
    end

    test "a synthetic directory is readable when an empty nested table owns the root" do
      fs = VFS.new() |> VFS.mount("/", VFS.new()) |> VFS.mount("/a/b", VFS.Memory.new())

      assert VFS.capabilities_at(fs, "/") == MapSet.new([:read])
      assert VFS.capabilities_at(fs, "/a") == MapSet.new([:read])
      assert VFS.capabilities_at(fs, "/c") == MapSet.new()
      assert :write in VFS.capabilities_at(fs, "/a/b")
    end

    test "a path a mount owns is answered by that mount even above a deeper mount" do
      fs =
        VFS.new()
        |> VFS.mount("/", VFS.Test.GitFake.commit(%{}))
        |> VFS.mount("/a/b", VFS.Memory.new())

      ro = VFS.capabilities(VFS.Test.GitFake.commit(%{}))
      assert VFS.capabilities_at(fs, "/") == ro
      assert VFS.capabilities_at(fs, "/a") == ro
      assert VFS.capabilities_at(fs, "/a/b") == VFS.capabilities(VFS.Memory.new())
    end

    test "a writable mount under a read-only one wins for its own subtree only" do
      fs =
        VFS.new()
        |> VFS.mount("/ro", VFS.Test.GitFake.commit(%{}))
        |> VFS.mount("/ro/tmp", VFS.Memory.new())

      assert :write in VFS.capabilities_at(fs, "/ro/tmp/f")
      assert :write in VFS.capabilities_at(fs, "/ro/tmp")
      refute :write in VFS.capabilities_at(fs, "/ro/tmpx")
      refute :write in VFS.capabilities_at(fs, "/ro/tmp/../f")
    end

    test "a nested mount table is followed to the backend that owns the path" do
      inner =
        VFS.new()
        |> VFS.mount("/ro", VFS.Test.GitFake.commit(%{}))
        |> VFS.mount("/", VFS.Memory.new())

      fs = VFS.new() |> VFS.mount("/n", inner)

      assert :write in VFS.capabilities_at(fs, "/n/file")
      refute :write in VFS.capabilities_at(fs, "/n/ro/file")
      # What the nested table as a whole shares is narrower than either.
      refute :write in VFS.capabilities(fs)
    end

    test "a relative path raises like the other helpers, whatever the impl" do
      populated = mixed_mounts()

      for impl <- [VFS.new(), populated, VFS.Memory.new()], path <- ["rel", "", nil, 123] do
        assert_raise ArgumentError, ~r/must be absolute/, fn ->
          VFS.capabilities_at(impl, path)
        end

        assert_raise ArgumentError, ~r/must be absolute/, fn -> VFS.exists?(impl, path) end
      end
    end

    property ":write at a path is exactly whether the owning mount accepts a write there" do
      check all spec <- routing_spec(),
                path <- routing_path(),
                max_runs: 500 do
        fs = build_routing_table(spec)
        caps = VFS.capabilities_at(fs, path)

        # The whole set, against a model of routing that shares no code
        # with the implementation.
        assert caps == model_capabilities(spec, model_segments(path)),
               "capabilities_at(#{inspect(spec)}, #{inspect(path)}) = #{inspect(caps)}"

        # And the claim callers act on, against what a write really does.
        assert :write in caps == write_accepted?(fs, path),
               "write gate disagrees with write_file for #{inspect(spec)} at #{inspect(path)}"

        # A directory the table answers for can at least be read.
        if directory?(fs, path) do
          assert :read in caps,
                 "a directory without :read for #{inspect(spec)} at #{inspect(path)}"
        end
      end
    end

    property "adversarial path: a MapSet, or the ArgumentError the other helpers raise" do
      populated = mixed_mounts()

      check all path <- one_of([term(), string(:printable), binary(), routing_path()]),
                impl <- member_of([VFS.Memory.new(), VFS.new(), populated]),
                max_runs: 300 do
        expected = outcome(fn -> VFS.exists?(impl, path) end)

        case outcome(fn -> VFS.capabilities_at(impl, path) end) do
          {:ok, caps} ->
            assert %MapSet{} = caps
            assert {:ok, _} = expected

            assert {:ok, :write in caps} ==
                     outcome(fn -> VFS.has_capabilities_at?(impl, path, :write) end)

          {:raised, _} = raised ->
            assert raised == expected
            assert raised == outcome(fn -> VFS.has_capabilities_at?(impl, path, :write) end)
            assert raised == outcome(fn -> VFS.has_capabilities_at?(impl, path, []) end)
        end
      end
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: has_capabilities_at?/3 is capabilities_at/2 asked a question
  # ─────────────────────────────────────────────────────────────────────
  #
  # The predicate is the form a caller writes at a gate. It must never
  # disagree with the set it is derived from, and a malformed third
  # argument must raise rather than read as "no".
  describe "has_capabilities_at?/3 — all of the owning mount's capabilities" do
    test "a single capability, a list, and the empty list" do
      fs = mixed_mounts()

      assert VFS.has_capabilities_at?(fs, "/f", :write)
      assert VFS.has_capabilities_at?(fs, "/f", [:read, :write, :mkdir])
      refute VFS.has_capabilities_at?(fs, "/ro/f", :write)
      refute VFS.has_capabilities_at?(fs, "/ro/f", [:read, :write])
      assert VFS.has_capabilities_at?(fs, "/ro/f", [:read, :lazy])
      assert VFS.has_capabilities_at?(fs, "/ro/f", [])
      assert VFS.has_capabilities_at?(VFS.Memory.new(), "/f", :write)
    end

    test "a path no mount owns has none, a synthetic directory only :read" do
      fs = VFS.new() |> VFS.mount("/a/b", VFS.Memory.new())

      assert VFS.has_capabilities_at?(fs, "/a", :read)
      refute VFS.has_capabilities_at?(fs, "/a", :write)
      refute VFS.has_capabilities_at?(fs, "/elsewhere", :read)
      assert VFS.has_capabilities_at?(fs, "/elsewhere", [])
    end

    test "a third argument that is not a capability or a list of them raises" do
      fs = mixed_mounts()

      for bad <- [
            "write",
            1,
            nil,
            true,
            false,
            %{},
            {:write},
            [:write, "read"],
            [nil],
            [:read | :write]
          ] do
        assert_raise ArgumentError, ~r/capability/, fn ->
          VFS.has_capabilities_at?(fs, "/f", bad)
        end
      end
    end

    test "the path is validated even when no capability is asked for" do
      assert_raise ArgumentError, ~r/must be absolute/, fn ->
        VFS.has_capabilities_at?(VFS.Memory.new(), "rel", [])
      end
    end

    property "equals asking capabilities_at/2 for every listed capability" do
      check all spec <- routing_spec(),
                path <- routing_path(),
                wanted <- list_of(capability_gen(), max_length: 4),
                one <- capability_gen(),
                max_runs: 300 do
        fs = build_routing_table(spec)
        caps = VFS.capabilities_at(fs, path)

        assert VFS.has_capabilities_at?(fs, path, wanted) == Enum.all?(wanted, &(&1 in caps))
        assert VFS.has_capabilities_at?(fs, path, one) == one in caps
        assert VFS.has_capabilities_at?(fs, path, [one]) == one in caps
      end
    end

    property "adversarial third argument: a boolean or ArgumentError, never a crash" do
      fs = mixed_mounts()

      check all wanted <- term(), max_runs: 300 do
        case outcome(fn -> VFS.has_capabilities_at?(fs, "/f", wanted) end) do
          {:ok, answer} ->
            assert is_boolean(answer)
            assert capability_shape?(wanted)

          {:raised, {ArgumentError, _message}} ->
            refute capability_shape?(wanted)
        end
      end
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: append_file/3 adds to the end, on every backend
  # ─────────────────────────────────────────────────────────────────────
  #
  # `append_file/3` is a `VFS.Mountable` callback. `VFS.Memory` implements
  # it natively; AppService, the read-only fakes and DefaultAppend take the
  # `VFS.Skeleton` default (a read then a write); a mount table routes it.
  # A caller must not be able to tell which ran.
  describe "append_file/3 — content read back is the concatenation" do
    property "any history of appends and writes matches a plain map, errors match write_file" do
      check all {name, paths} <- member_of(append_fixtures()),
                ops <-
                  list_of(
                    tuple({member_of([:append, :write]), member_of(paths), binary(max_length: 8)}),
                    max_length: 25
                  ),
                max_runs: 300 do
        {fs, model} =
          Enum.reduce(ops, {append_fixture(name), %{}}, fn {op, path, bytes}, {fs, model} ->
            written = VFS.write_file(fs, path, bytes)

            {result, expected} =
              case op do
                :write -> {written, bytes}
                :append -> {VFS.append_file(fs, path, bytes), Map.get(model, path, "") <> bytes}
              end

            # Same answer as a write to the same path: accepted or not,
            # and refused with the same kind, path and mount.
            assert error_of(result) == error_of(written),
                   "#{name}: #{op} at #{path} gave #{inspect(error_of(result))}, " <>
                     "write_file gives #{inspect(error_of(written))}"

            case result do
              {:ok, fs} ->
                assert {:ok, ^expected, fs} = VFS.read_file(fs, path)
                {fs, Map.put(model, path, expected)}

              {:error, %VFS.Error{}} ->
                {fs, model}
            end
          end)

        # Nothing else moved: every file is still what the model says.
        for {path, expected} <- model do
          assert {:ok, ^expected, _} = VFS.read_file(fs, path)
        end
      end
    end

    property "the native append and the default are observably identical" do
      paths = ["/a", "/d/b", "/d", "/a/x", "/"]

      check all ops <-
                  list_of(
                    tuple(
                      {member_of([:append, :write, :rm]), member_of(paths), binary(max_length: 8)}
                    ),
                    max_length: 25
                  ),
                max_runs: 200 do
        apply_op = fn
          fs, {:append, path, bytes} -> VFS.append_file(fs, path, bytes)
          fs, {:write, path, bytes} -> VFS.write_file(fs, path, bytes)
          fs, {:rm, path, _bytes} -> VFS.rm(fs, path)
        end

        {native, default} =
          Enum.reduce(ops, {VFS.Memory.new(), VFS.Test.DefaultAppend.new(VFS.Memory.new())}, fn
            op, {native, default} ->
              a = apply_op.(native, op)
              b = apply_op.(default, op)
              assert error_of(a) == error_of(b), "#{inspect(op)}: #{inspect({a, b})}"
              {threaded(a, native), threaded(b, default)}
          end)

        assert {:ok, contents, _} = VFS.contents(native)
        assert {:ok, ^contents, _} = VFS.contents(default)

        assert native |> VFS.walk("/", include_dirs: true) |> Enum.map(&shape/1) ==
                 default |> VFS.walk("/", include_dirs: true) |> Enum.map(&shape/1)
      end
    end

    # The regression that moved append into the protocol. Before, the
    # helper sent `append: true` to `write_file/4` when the backend listed
    # an `:append` capability. A wrapper that forwards its inner backend's
    # `capabilities/1` but calls the inner `write_file/4` with its own
    # opts inherited the capability without honouring it, and the append
    # silently REPLACED the file. An append may fail; it may never replace.
    test "a wrapper that forwards capabilities and drops write opts appends, bare and mounted" do
      wrapper = VFS.Test.DefaultAppend.new(VFS.Memory.new(%{"/log" => "one\n"}))
      assert VFS.capabilities(wrapper) == VFS.capabilities(VFS.Memory.new())

      {:ok, bare} = VFS.append_file(wrapper, "/log", "two\n")
      assert {:ok, "one\ntwo\n", _} = VFS.read_file(bare, "/log")

      mounted = VFS.new() |> VFS.mount("/w", wrapper)
      {:ok, mounted} = VFS.append_file(mounted, "/w/log", "two\n")
      assert {:ok, "one\ntwo\n", _} = VFS.read_file(mounted, "/w/log")

      nested = VFS.new() |> VFS.mount("/n", VFS.new() |> VFS.mount("/w", wrapper))
      {:ok, nested} = VFS.append_file(nested, "/n/w/log", "two\n")
      assert {:ok, "one\ntwo\n", _} = VFS.read_file(nested, "/n/w/log")
    end

    test "there is no :append capability and no append option on write_file" do
      refute :append in VFS.capabilities(VFS.Memory.new())

      # An option the protocol does not define is ignored: a write replaces.
      {:ok, mem} = VFS.write_file(VFS.Memory.new(%{"/f" => "old"}), "/f", "new", append: true)
      assert {:ok, "new", _} = VFS.read_file(mem, "/f")

      {:ok, fs} = VFS.write_file(mixed_mounts(), "/svc/f", "old")
      {:ok, fs} = VFS.write_file(fs, "/svc/f", "new", append: true)
      assert {:ok, "new", _} = VFS.read_file(fs, "/svc/f")
    end

    test "every protocol implementation in the suite exports append_file/3" do
      for backend <- [
            VFS.new(),
            VFS.Memory.new(),
            VFS.Test.AppService.new(),
            VFS.Test.LazyFake.new(),
            VFS.Test.GitFake.commit(%{}),
            VFS.Test.PassThrough.new(VFS.Memory.new()),
            VFS.Test.DefaultAppend.new(VFS.Memory.new())
          ] do
        impl = VFS.Mountable.impl_for!(backend)
        assert Code.ensure_loaded?(impl)
        assert function_exported?(impl, :append_file, 3), inspect(impl)
      end
    end

    test "a wrapper with a native append_file forwards it to the inner backend" do
      wrapped = VFS.Test.PassThrough.new(VFS.Memory.new(%{"/log" => "one\n"}))
      {:ok, wrapped} = VFS.append_file(wrapped, "/log", "two\n")
      assert {:ok, "one\ntwo\n", _} = VFS.read_file(wrapped, "/log")
    end

    test "a read-only mount refuses with :erofs, for a present and a missing file" do
      fs = mixed_mounts()

      assert {:error, %VFS.Error{kind: :erofs, path: "/ro/a", mount: "/ro"}} =
               VFS.append_file(fs, "/ro/a", "x")

      assert {:error, %VFS.Error{kind: :erofs, path: "/ro/new", mount: "/ro"}} =
               VFS.append_file(fs, "/ro/new", "x")

      assert {:ok, "ro", _} = VFS.read_file(fs, "/ro/a")
    end

    test "a path no mount owns returns :enoent" do
      assert {:error, %VFS.Error{kind: :enoent, path: "/x", mount: nil}} =
               VFS.append_file(VFS.new(), "/x", "y")
    end

    test "a synthetic directory is :eisdir, whatever the backend above holds there" do
      # The root backend holds a FILE at /x; the mount below shadows it.
      fs =
        VFS.new()
        |> VFS.mount("/", VFS.Memory.new(%{"/x" => "shadowed"}))
        |> VFS.mount("/x/y", VFS.Memory.new())
        |> VFS.mount("/ro", VFS.Test.GitFake.commit(%{}))
        |> VFS.mount("/ro/sub/m", VFS.Memory.new())

      assert {:error, %VFS.Error{kind: :eisdir, path: "/x", mount: "/"}} =
               VFS.append_file(fs, "/x", "boom")

      # The table answers before a read-only mount does, as for write_file.
      assert {:error, %VFS.Error{kind: :eisdir, path: "/ro/sub", mount: "/ro"}} =
               VFS.append_file(fs, "/ro/sub", "boom")

      rootless = VFS.new() |> VFS.mount("/x/y", VFS.Memory.new())

      assert {:error, %VFS.Error{kind: :eisdir, path: "/x", mount: nil}} =
               VFS.append_file(rootless, "/x", "boom")

      # The shadowed file in the root backend was not appended to.
      assert {"/", %VFS.Memory{tree: %{"/x" => "shadowed"}}} = List.last(VFS.mounts(fs))
    end

    test "errors carry the user's path and the mountpoint, through nested tables" do
      inner = VFS.new() |> VFS.mount("/m", VFS.Memory.new(%{"/dir/f" => "x"}))
      fs = VFS.new() |> VFS.mount("/n", inner)

      assert {:error, %VFS.Error{kind: :eisdir, path: "/n/m/dir", mount: "/n"} = err} =
               VFS.append_file(fs, "/n/m/../m/dir", "x")

      assert Exception.message(err) =~ "/n/m/dir"

      assert {:error, %VFS.Error{kind: :enotdir, path: "/n/m/dir/f/g", mount: "/n"}} =
               VFS.append_file(fs, "/n/m/dir/f/g", "x")
    end

    test "state is threaded back into the right mount slot" do
      fs =
        VFS.new()
        |> VFS.mount("/", VFS.Memory.new(%{"/keep" => "k"}))
        |> VFS.mount("/svc", VFS.Test.AppService.new(%{"/log" => "one\n"}))

      {:ok, fs} = VFS.append_file(fs, "/svc/log", "two\n")
      {:ok, fs} = VFS.append_file(fs, "/log", "root\n")

      assert [{"/svc", %VFS.Test.AppService{} = svc}, {"/", %VFS.Memory{} = mem}] = VFS.mounts(fs)
      assert svc.storage == %{"/log" => "one\ntwo\n"}
      assert mem.tree == %{"/keep" => "k", "/log" => "root\n"}
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: the default append_file/3 (VFS.Default.append_file/3)
  # ─────────────────────────────────────────────────────────────────────
  describe "VFS.Default.append_file/3 — a read then a write through the impl's own ops" do
    # AppService counts cache hits and misses in its struct. The default
    # reads the file (a miss, which fills the cache) and must hand the
    # impl that read returned to the write. Writing with the impl it was
    # given instead loses the counted miss.
    test "the impl returned by the read is the one written to" do
      svc = VFS.Test.AppService.new(%{"/log" => "one\n"})

      {:ok, svc} = VFS.Mountable.append_file(svc, "/log", "two\n")
      assert %{misses: 1, hits: 0} = svc

      {:ok, svc} = VFS.Mountable.append_file(svc, "/log", "three\n")
      assert %{misses: 1, hits: 1} = svc
      assert {:ok, "one\ntwo\nthree\n", %{misses: 1, hits: 2}} = VFS.read_file(svc, "/log")
    end

    test "the same holds through the helper and a mount table" do
      fs = VFS.new() |> VFS.mount("/svc", VFS.Test.AppService.new(%{"/log" => "one\n"}))
      {:ok, fs} = VFS.append_file(fs, "/svc/log", "two\n")
      {:ok, fs} = VFS.append_file(fs, "/svc/log", "three\n")
      assert [{"/svc", %{misses: 1, hits: 1}}] = VFS.mounts(fs)
    end

    property "for any appends: one cache miss in total, and a hit for every later append" do
      check all chunks <- list_of(binary(max_length: 6), min_length: 1, max_length: 10) do
        seeded = VFS.Test.AppService.new(%{"/log" => "seed"})

        threaded =
          Enum.reduce(chunks, seeded, fn chunk, svc ->
            {:ok, svc} = VFS.append_file(svc, "/log", chunk)
            svc
          end)

        assert threaded.misses == 1
        assert threaded.hits == length(chunks) - 1
        assert {:ok, read, _} = VFS.read_file(threaded, "/log")
        assert read == "seed" <> IO.iodata_to_binary(chunks)
      end
    end

    test "a missing file is created without a read miss" do
      {:ok, svc} = VFS.Mountable.append_file(VFS.Test.AppService.new(), "/new", "first\n")
      assert %{misses: 0, hits: 0, storage: %{"/new" => "first\n"}} = svc
    end

    # A refused append must not make a lazy backend fetch the blob it
    # would have appended to.
    test "a read-only lazy backend refuses without a cache miss, bare and mounted" do
      VFS.Test.TelemetryHelper.attach!([[:vfs, :cache, :hit], [:vfs, :cache, :miss]])
      lazy = VFS.Test.LazyFake.new(%{"/blob" => "big"})

      assert {:error, %VFS.Error{kind: :erofs, path: "/blob"}} =
               VFS.Mountable.append_file(lazy, "/blob", "x")

      assert {:error, %VFS.Error{kind: :erofs, path: "/blob"}} =
               VFS.append_file(lazy, "/blob", "x")

      assert {:error, %VFS.Error{kind: :erofs, path: "/new"}} =
               VFS.append_file(lazy, "/new", "x")

      fs = VFS.new() |> VFS.mount("/git", lazy)

      assert {:error, %VFS.Error{kind: :erofs, path: "/git/blob", mount: "/git"}} =
               VFS.append_file(fs, "/git/blob", "x")

      refute_received {:telemetry, [:vfs, :cache, _], _, _}

      # The fixture does count: a read is a miss.
      {:ok, "big", _} = VFS.read_file(lazy, "/blob")
      assert_received {:telemetry, [:vfs, :cache, :miss], _, %{path: "/blob"}}
    end

    test "a read-only backend's refusal is its write_file's, for every read-only fake" do
      for backend <- [
            VFS.Test.LazyFake.new(%{"/a" => "x", "/d/e" => "y"}),
            VFS.Test.GitFake.commit(%{"/a" => "x", "/d/e" => "y"}),
            VFS.Test.LazyDir.new(),
            VFS.Test.UnknownSize.new(%{"/a" => "x", "/d/e" => "y"})
          ],
          path <- ["/a", "/d", "/d/e", "/a/b", "/missing", "/"] do
        assert error_of(VFS.append_file(backend, path, "z")) ==
                 error_of(VFS.write_file(backend, path, "z"))
      end
    end

    test "a read error other than a missing file is returned and nothing is written" do
      {:ok, svc} = VFS.write_file(VFS.Test.AppService.new(), "/dir/x", "y")

      assert {:error, %VFS.Error{kind: :eisdir, path: "/dir"}} =
               VFS.Default.append_file(svc, "/dir", "no")
    end

    # The data-safety half of the default: when the old content cannot be
    # read, writing the new content alone would REPLACE the file. ReadFails
    # lists `:write`, fails every read of an existing file, and its
    # `write_file/4` works and reports each call to this process.
    property "a failed read of an existing file never becomes a write: the error is returned, the file kept" do
      kinds = [:eio, :eacces, :eloop, :einval, :eisdir, :enotdir, :enotsup, :exdev, :eexist, :erofs]

      check all kind <- member_of(kinds),
                content <- binary(max_length: 8),
                max_runs: 60 do
        backend = VFS.Test.ReadFails.new(%{"/log" => "precious"}, kind)
        assert :write in VFS.capabilities(backend)
        table = VFS.new() |> VFS.mount("/m", backend)
        nested = VFS.new() |> VFS.mount("/n", table)

        results = [
          {VFS.Default.append_file(backend, "/log", content), "/log"},
          {VFS.Mountable.append_file(backend, "/log", content), "/log"},
          {VFS.append_file(backend, "/log", content), "/log"},
          {VFS.Mountable.append_file(table, "/m/log", content), "/m/log"},
          {VFS.append_file(table, "/m/log", content), "/m/log"},
          {VFS.append_file(nested, "/n/m/log", content), "/n/m/log"}
        ]

        for {result, path} <- results do
          assert {:error, %VFS.Error{kind: ^kind, path: ^path}} = result
        end

        refute_received {:write_file, _path}

        for {_mp, %VFS.Test.ReadFails{inner: inner}} <- [{"/", backend} | VFS.mounts(table)] do
          assert {:ok, "precious", _} = VFS.read_file(inner, "/log")
        end
      end
    end

    test "the read-failing fixture does write: a missing file is created, and the write is seen" do
      backend = VFS.Test.ReadFails.new(%{"/log" => "precious"}, :eio)
      assert {:ok, backend} = VFS.append_file(backend, "/new", "first")
      assert_received {:write_file, "/new"}
      assert {:ok, "first", _} = VFS.read_file(backend.inner, "/new")
      assert {:error, %VFS.Error{kind: :eio}} = VFS.read_file(backend, "/new")
    end

    test "normalizes the path and raises ArgumentError for one that is not absolute" do
      {:ok, svc} = VFS.Default.append_file(VFS.Test.AppService.new(), "/a/../log", "x")
      assert svc.storage == %{"/log" => "x"}

      lazy = VFS.Test.LazyFake.new()

      assert {:error, %VFS.Error{kind: :erofs, path: "/log"}} =
               VFS.Default.append_file(lazy, "/a/../log", "x")

      assert_raise ArgumentError, ~r/must be absolute/, fn ->
        VFS.Default.append_file(lazy, "log", "x")
      end
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: append_file/3 arguments — ArgumentError or a tagged result
  # ─────────────────────────────────────────────────────────────────────
  describe "adversarial inputs: append_file/3" do
    property "any path and content: a result tuple or ArgumentError, never another exception" do
      seed = %{"/a" => "x", "/d/e" => "y"}

      backends = [
        VFS.Memory.new(seed),
        VFS.Test.AppService.new(seed),
        VFS.Test.DefaultAppend.new(VFS.Memory.new(seed)),
        VFS.Test.PassThrough.new(VFS.Memory.new(seed)),
        VFS.Test.LazyFake.new(seed),
        VFS.new() |> VFS.mount("/", VFS.Memory.new(seed)) |> VFS.mount("/m/n", VFS.Memory.new()),
        VFS.new()
      ]

      path =
        one_of([
          member_of(["/a", "/d", "/d/e", "/m", "/m/n/x", "/", "a", "", "./a", "../a"]),
          normalized_path_gen(),
          string(:printable),
          map(binary(), &("/" <> &1)),
          binary(),
          term()
        ])

      content =
        one_of([binary(), member_of([nil, :atom, 1, 1.5, ~c"chars", ["io", "data"]]), term()])

      check all path <- path,
                content <- content,
                fs <- member_of(backends),
                max_runs: 400 do
        result =
          try do
            VFS.append_file(fs, path, content)
          rescue
            e -> {:raised, e}
          end

        cond do
          not is_binary(content) ->
            assert {:raised, %ArgumentError{message: message}} = result
            assert message =~ "VFS.append_file/3"

          not absolute?(path) ->
            # The same error the other helpers raise for the same path.
            expected = assert_raise ArgumentError, fn -> VFS.read_file(fs, path) end
            assert {:raised, %ArgumentError{message: message}} = result
            assert message == expected.message

          true ->
            case result do
              {:ok, fs} ->
                assert is_struct(fs)

              {:error, %VFS.Error{kind: kind}} ->
                assert kind in [:enoent, :eisdir, :enotdir, :erofs]
            end
        end
      end
    end

    test "the content error names the function and never echoes the content" do
      for secret <- [:"sk-live-atom", ["sk-live-list"], %{"sk-live-key" => "sk-live-value"}, 4242] do
        error =
          assert_raise ArgumentError, fn -> VFS.append_file(VFS.Memory.new(), "/a", secret) end

        assert error.message =~ "VFS.append_file/3 expects a binary"
        refute error.message =~ "sk-live"
        refute error.message =~ "4242"
      end
    end

    test "a bad path and bad content together still raise ArgumentError" do
      for {path, content} <- [{"relative", nil}, {nil, nil}, {"", ["x"]}] do
        assert_raise ArgumentError, fn -> VFS.append_file(VFS.Memory.new(), path, content) end
      end
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: VFS.Memory appends in place
  # ─────────────────────────────────────────────────────────────────────
  #
  # Issue #4: a script that logs line by line must not pay the size of
  # the log for every line.
  describe "VFS.Memory: N appends to one file cost work linear in N" do
    # Reductions, not wall-clock (see "writing N files" above). Linear
    # work gives a ratio near 4 when N quadruples; a read-then-write per
    # append gives about 14 with these 1,000-byte chunks (the VM charges
    # reductions for the bytes `IO.iodata_to_binary/1` copies).
    test "through the protocol" do
      chunk = String.duplicate("x", 1_000)
      small = reductions(fn -> append_n(VFS.Memory.new(), "/log", chunk, 1_000) end)
      large = reductions(fn -> append_n(VFS.Memory.new(), "/log", chunk, 4_000) end)

      assert large < small * 8,
             "4x the appends cost #{Float.round(large / small, 1)}x the work"
    end

    test "through the helper and a mount table" do
      chunk = String.duplicate("x", 1_000)
      fs = VFS.new() |> VFS.mount("/", VFS.Memory.new())

      run = fn n ->
        reductions(fn ->
          Enum.reduce(1..n, fs, fn _, fs ->
            {:ok, fs} = VFS.append_file(fs, "/log", chunk)
            fs
          end)
        end)
      end

      small = run.(1_000)
      large = run.(4_000)

      assert large < small * 8,
             "4x the appends cost #{Float.round(large / small, 1)}x the work"
    end

    # The measurement has teeth: the default over the same backend, which
    # reads and rewrites the whole file, is caught by the same bound.
    test "the default's read-then-write is visibly not linear" do
      chunk = String.duplicate("x", 1_000)
      default = VFS.Test.DefaultAppend.new(VFS.Memory.new())
      small = reductions(fn -> append_n(default, "/log", chunk, 1_000) end)
      large = reductions(fn -> append_n(default, "/log", chunk, 4_000) end)

      assert large > small * 8
    end

    test "appended content, mtime and the directory index are those of a write" do
      {:ok, appended} = VFS.Mountable.append_file(VFS.Memory.new(), "/d/e/log", "one\n")
      {:ok, written} = VFS.Mountable.write_file(VFS.Memory.new(), "/d/e/log", "one\n", [])

      assert appended.tree == written.tree
      assert appended.children == written.children
      assert appended.dirs == written.dirs
      assert {:ok, ["e"], _} = VFS.readdir(appended, "/d")

      {:ok, %VFS.Stat{mtime: before, size: 4}, _} = VFS.stat(appended, "/d/e/log")
      {:ok, appended} = VFS.Mountable.append_file(appended, "/d/e/log", "two\n")
      {:ok, %VFS.Stat{mtime: later, size: 8}, _} = VFS.stat(appended, "/d/e/log")
      assert DateTime.compare(later, before) in [:gt, :eq]
    end

    test "a hand-built, unindexed struct is indexed by an append" do
      by_hand = %VFS.Memory{tree: %{"/d/a" => "x"}, mtimes: %{"/d/a" => DateTime.utc_now()}}
      {:ok, mem} = VFS.Mountable.append_file(by_hand, "/d/b", "y")
      assert {:ok, ["a", "b"], _} = VFS.readdir(mem, "/d")
      assert {:error, %VFS.Error{kind: :eisdir}} = VFS.Mountable.append_file(by_hand, "/d", "y")
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: readdir listings never contain duplicate names
  # ─────────────────────────────────────────────────────────────────────
  #
  # A directory entry appearing twice is a silent wrong answer: a
  # consumer deduping by name hides the bug; one iterating visits a
  # child twice. The dangerous case is sibling mounts sharing a
  # synthetic parent — mounts at /a/b and /a/c both imply an "a" entry
  # under /, and the mount-table dispatcher must emit it once.
  describe "readdir: listings never contain duplicate names" do
    test "sibling mounts under a shared synthetic parent dedupe to one name" do
      fs =
        VFS.new()
        |> VFS.mount("/a/b", VFS.Memory.new())
        |> VFS.mount("/a/c", VFS.Memory.new())

      assert {:ok, names, _} = VFS.readdir(fs, "/")
      assert Enum.to_list(names) == ["a"]
    end

    property "any mount table yields duplicate-free readdir at every level" do
      check all spec <- mount_table_spec(), max_runs: 100 do
        fs = build_mount_table(spec)

        dirs =
          spec
          |> Enum.flat_map(fn {mp, _} -> ancestors_of(mp) end)
          |> Enum.uniq()

        for dir <- ["/" | dirs] do
          case VFS.readdir(fs, dir) do
            {:ok, names, _} ->
              names = Enum.to_list(names)

              assert names == Enum.uniq(names), """
              readdir(#{inspect(dir)}) returned duplicates: #{inspect(names)}
              Mount table: #{inspect(spec, pretty: true)}
              """

            {:error, _} ->
              :ok
          end
        end
      end
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: a streamed listing names a mountpoint child once
  # ─────────────────────────────────────────────────────────────────────
  #
  # `readdir/2` through a mount table merges the covering backend's
  # names with the mountpoint names below the directory. A backend that
  # lists with a `Stream` (paginated, unbounded) gets the same answer as
  # one that lists with a list: a name that is both a backend entry and
  # a mountpoint is one entry. The merge stays lazy, so an endless
  # listing still answers under `Stream.take/2`.
  describe "readdir: a streamed listing names a mountpoint child once" do
    property "a stream-listing backend lists the names a list-listing one does, each once" do
      # Few names, so that a backend entry and a mountpoint often share one.
      some = fn min, max ->
        ~w(a b c d e f)
        |> member_of()
        |> list_of(min_length: min, max_length: max)
        |> map(&Enum.uniq/1)
      end

      check all backend_names <- some.(0, 6),
                inner_mounts <- some.(1, 4),
                outer_mounts <- some.(0, 3),
                deep <- boolean(),
                max_runs: 200 do
        mem = VFS.Memory.new(Map.new(backend_names, &{"/d/#{&1}", &1}))
        listing = Stream.map(backend_names, & &1)
        streamed = VFS.Test.Scripted.new(mem, readdir: %{"/d" => {:names, listing}})

        # A mountpoint child is a mount at the name, or one further below it.
        below = if deep, do: "/deep", else: ""

        table = fn backend ->
          inner =
            Enum.reduce(inner_mounts, VFS.mount(VFS.new(), "/", backend), fn name, fs ->
              VFS.mount(fs, "/d/#{name}#{below}", VFS.Memory.new())
            end)

          # The inner table's own streamed answer is merged again by
          # the table it is mounted in.
          Enum.reduce(outer_mounts, VFS.mount(VFS.new(), "/o", inner), fn name, fs ->
            VFS.mount(fs, "/o/d/#{name}", VFS.Memory.new())
          end)
        end

        for {fs, dir} <- [
              {table.(streamed), "/o/d"},
              {VFS.mount(table.(streamed), "/n", table.(streamed)), "/n/o/d"}
            ] do
          assert {:ok, got, _} = VFS.readdir(fs, dir)
          refute is_list(got), "the listing of a stream backend was materialized"
          got = Enum.take(got, 100)

          assert got == Enum.uniq(got), """
          readdir(#{inspect(dir)}) over a stream-listing backend returned duplicates: #{inspect(got)}
          backend names: #{inspect(backend_names)}
          mounts below the directory: #{inspect(inner_mounts)} (inner), #{inspect(outer_mounts)} (outer)
          """

          assert {:ok, expected, _} = VFS.readdir(table.(mem), "/o/d")
          assert Enum.sort(got) == expected
        end
      end
    end

    property "an endless listing with mountpoints among its names answers under Stream.take/2" do
      check all mounted <- uniq_list_of(integer(0..30), min_length: 1, max_length: 5),
                n <- integer(1..40),
                max_runs: 50 do
        fs =
          Enum.reduce(mounted, VFS.mount(VFS.new(), "/", VFS.Test.LazyDir.new()), fn i, fs ->
            VFS.mount(fs, "/integers/#{i}", VFS.Memory.new())
          end)

        task =
          Task.async(fn ->
            {:ok, names, _} = VFS.readdir(fs, "/integers")
            Enum.take(names, n)
          end)

        result = Task.yield(task, 2_000) || Task.shutdown(task, :brutal_kill)

        assert {:ok, got} = result,
               "readdir of an endless listing did not answer: #{inspect(result)}"

        assert length(got) == n
        assert got == Enum.uniq(got), "the first #{n} names repeat one: #{inspect(got)}"

        # The mountpoint names lead; the backend's follow in its order.
        lead = mounted |> Enum.map(&Integer.to_string/1) |> Enum.sort()
        rest = Stream.iterate(0, &(&1 + 1)) |> Stream.reject(&(&1 in mounted))
        assert got == Enum.take(Stream.concat(lead, Stream.map(rest, &Integer.to_string/1)), n)
      end
    end

    # Only mountpoint names are filtered. Deduping the whole listing
    # would have to remember every name of a stream that may not end.
    test "names the backend's own stream repeats pass through" do
      listing = Stream.map(["x", "y", "y"], & &1)
      streamed = VFS.Test.Scripted.new(VFS.Memory.new(), readdir: %{"/d" => {:names, listing}})

      fs = VFS.new() |> VFS.mount("/", streamed) |> VFS.mount("/d/x", VFS.Memory.new())

      assert {:ok, names, _} = VFS.readdir(fs, "/d")
      assert Enum.to_list(names) == ["x", "y", "y"]
    end

    test "a default walk over a wrapper of such a table yields the mounted file once" do
      mem = VFS.Memory.new(%{"/d/x" => "covered", "/d/y" => "y"})
      listing = Stream.map(["x", "y"], & &1)
      streamed = VFS.Test.Scripted.new(mem, readdir: %{"/d" => {:names, listing}})

      table =
        VFS.new()
        |> VFS.mount("/", streamed)
        |> VFS.mount("/d/x", VFS.Memory.new(%{"/f" => "mounted"}))

      assert {:ok, names, _} = VFS.readdir(table, "/d")
      assert Enum.to_list(names) == ["x", "y"]

      paths =
        VFS.Test.PassThrough.new(table)
        |> VFS.Default.walk("/", [])
        |> Enum.map(&elem(&1, 0))

      assert Enum.sort(paths) == ["/d/x/f", "/d/y"]
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: mkdir is :eexist on any existing path; parents: true is
  # a success no-op over existing directories (mkdir -p semantics)
  # ─────────────────────────────────────────────────────────────────────
  #
  # The :eexist kind is documented as "path already exists" — that
  # includes implicit directories (an ancestor of an existing file) and
  # root, not just directories recorded by a prior mkdir. With
  # `parents: true`, an existing directory is success, never an error,
  # and repeated calls converge to the same state.
  describe "mkdir: :eexist on existing paths, idempotent with parents: true" do
    test "mkdir of an implicit directory is :eexist" do
      mem = VFS.Memory.new(%{"/a/b" => "x"})
      assert {:error, %VFS.Error{kind: :eexist}} = VFS.Mountable.mkdir(mem, "/a", [])
    end

    test "mkdir of root is :eexist" do
      assert {:error, %VFS.Error{kind: :eexist}} = VFS.Mountable.mkdir(VFS.Memory.new(), "/", [])
    end

    test "mkdir parents: true is a success no-op on any existing directory" do
      mem = VFS.Memory.new(%{"/a/b" => "x"})
      assert {:ok, ^mem} = VFS.Mountable.mkdir(mem, "/a", parents: true)
      assert {:ok, ^mem} = VFS.Mountable.mkdir(mem, "/", parents: true)
    end

    property "mkdir with parents: true is idempotent" do
      check all segs <- list_of(member_of(["a", "b", "c"]), min_length: 1, max_length: 3),
                max_runs: 30 do
        path = "/" <> Enum.join(segs, "/")
        {:ok, once} = VFS.Mountable.mkdir(VFS.Memory.new(), path, parents: true)
        assert {:ok, twice} = VFS.Mountable.mkdir(once, path, parents: true)
        assert twice == once
      end
    end

    property "mkdir without parents on any existing directory is :eexist" do
      check all seed <- well_formed_memory_seed(), max_runs: 50 do
        mem = VFS.Memory.new(seed)

        existing_dirs =
          seed |> Map.keys() |> Enum.flat_map(&ancestors_of/1) |> Enum.uniq()

        for dir <- ["/" | existing_dirs] do
          assert match?(
                   {:error, %VFS.Error{kind: :eexist}},
                   VFS.Mountable.mkdir(mem, dir, [])
                 ),
                 "mkdir of existing directory #{dir} did not return :eexist"
        end
      end
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: mount-table errors speak the user's namespace
  # ─────────────────────────────────────────────────────────────────────
  #
  # %VFS.Error{} documents :path as "the path that failed, as the *user*
  # expressed it". The human-readable message must agree: an error whose
  # message names a mount-stripped backend-internal path (":enoent at
  # /x" for a failure at "/repo/x") leaks a path that does not exist in
  # the user's namespace into logs and exception output.
  describe "mount-table errors: message reflects the user's path" do
    property "errors bubbled through a non-root mount mention the full user path" do
      check all mp <- member_of(["/repo", "/a/b"]),
                file <- member_of(["/nope", "/missing/deep"]),
                max_runs: 30 do
        fs = VFS.new() |> VFS.mount(mp, VFS.Memory.new())
        user_path = mp <> file

        {:error, err} = VFS.read_file(fs, user_path)
        assert err.path == user_path
        assert Exception.message(err) =~ user_path
      end
    end

    test "readdir / write_file / rm errors also carry the user path in the message" do
      fs = VFS.new() |> VFS.mount("/repo", VFS.Memory.new(%{"/file" => "x"}))

      {:error, err} = VFS.readdir(fs, "/repo/file")
      assert err.kind == :enotdir
      assert Exception.message(err) =~ "/repo/file"

      {:error, err} = VFS.write_file(fs, "/repo/file/child", "x")
      assert err.kind == :enotdir
      assert Exception.message(err) =~ "/repo/file/child"

      {:error, err} = VFS.rm(fs, "/repo/gone")
      assert err.kind == :enoent
      assert Exception.message(err) =~ "/repo/gone"
    end

    test "a backend's custom message survives the path rewrite" do
      err = VFS.Error.new(:eio, path: "/x", message: "disk on fire")
      rewritten = VFS.Error.put_path(err, "/repo/x")
      assert rewritten.path == "/repo/x"
      assert Exception.message(rewritten) == "disk on fire"
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: at any nesting depth, the message names no path but :path
  # ─────────────────────────────────────────────────────────────────────
  #
  # A mount table mounted inside another has its errors' `:path`
  # rewritten once per level, and `VFS.Error.put_path/2` regenerates
  # only a default message. So a message the mount table writes itself
  # must not embed the path: `:path` "/in/x" under a message that says
  # "at /x" names a path that is not in the caller's namespace. A
  # message may name no path at all; the path is in `:path`.
  #
  # The bug this pins: `rm(fs, "/in/x", recursive: true)` over a mount
  # below `/x` of the inner table returned `:exdev` with `:path`
  # "/in/x" and a message that began ":exdev at /x: ".
  describe "nested mount tables: any path in an error's message is its :path" do
    # Every failing op below is written against the innermost table,
    # which has a file `/f`, a synthetic directory `/x` and a mount at
    # `/x/y`.
    defp nested_failures do
      [
        {:exdev, ["/x"], &VFS.rm(&1, &2 <> "/x", recursive: true)},
        {:eisdir, ["/x"], &VFS.rm(&1, &2 <> "/x")},
        {:eisdir, ["/x"], &VFS.write_file(&1, &2 <> "/x", "v")},
        {:eexist, ["/x"], &VFS.mkdir(&1, &2 <> "/x")},
        {:enoent, ["/nope"], &VFS.read_file(&1, &2 <> "/nope")},
        {:enotdir, ["/f"], &VFS.readdir(&1, &2 <> "/f")},
        {:exdev, ["/x/y/g"], &VFS.rename(&1, &2 <> "/f", &2 <> "/x/y/g")},
        # The bound is met at the first file the walk reaches.
        {:einval, ["/f", "/x/y/k"], fn fs, _prefix -> VFS.contents(fs, max_files: 0) end}
      ]
    end

    defp nested_table(mountpoints) do
      inner =
        VFS.new()
        |> VFS.mount("/", VFS.Memory.new(%{"/f" => "v"}))
        |> VFS.mount("/x/y", VFS.Memory.new(%{"/k" => "v"}))

      Enum.reduce(mountpoints, inner, &VFS.mount(VFS.new(), &1, &2))
    end

    # The mountpoints are over [a-z/] and the fixed text of every
    # message has no "/", so a "/" in a message starts a path.
    defp paths_in(message), do: ~r{/[a-z/]*} |> Regex.scan(message) |> List.flatten()

    property "for any depth and any failing op, the message names no path other than :path" do
      check all mountpoints <- list_of(member_of(["/in", "/a/b", "/x", "/x/y"]), max_length: 4),
                {kind, subs, op} <- member_of(nested_failures()) do
        fs = nested_table(mountpoints)
        prefix = mountpoints |> Enum.reverse() |> Enum.join()

        assert {:error, %VFS.Error{kind: ^kind, path: path} = err} = op.(fs, prefix)
        assert path in Enum.map(subs, &(prefix <> &1))
        assert Enum.uniq(paths_in(Exception.message(err))) -- [path] == []
      end
    end

    test "the reported shape: :exdev from rm reads the same through any nesting" do
      message =
        ":exdev: a mount sits below this path; rm will not cross a mount boundary. " <>
          "Remove each mount's contents separately."

      assert {:error, %VFS.Error{kind: :exdev, path: "/x", mount: "/"} = err} =
               VFS.rm(nested_table([]), "/x", recursive: true)

      assert Exception.message(err) == message

      assert {:error, %VFS.Error{kind: :exdev, path: "/in/x", mount: "/in"} = err} =
               VFS.rm(nested_table(["/in"]), "/in/x", recursive: true)

      assert Exception.message(err) == message
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: every op agrees about what a path is — including the
  # synthetic directories a mount table implies
  # ─────────────────────────────────────────────────────────────────────
  #
  # A path that exists only because a deeper mount sits under it
  # (`/x` with a mount at `/x/y`) is a directory: `stat`, `exists?` and
  # `readdir` have always said so. The contract is that *every* op
  # agrees with `stat`: a directory cannot be read or overwritten as a
  # file, cannot be removed without `:recursive`, and `mkdir` on it is
  # `:eexist`. And no sequence of ops may produce a path that is a
  # regular file and, at the same time, an ancestor of a readable path.
  #
  # The bug this pins: `write_file(fs, "/x", _)` succeeded on a
  # synthetic directory, leaving `/x` a regular file while `/x/y/k`
  # still read — and `read_file(fs, "/x")` said `:enoent` for a path
  # `stat` called a directory.
  describe "op agreement: stat's answer binds every other op" do
    test "the reported shape: write_file onto a synthetic directory is :eisdir" do
      fs =
        VFS.new()
        |> VFS.mount("/", VFS.Memory.new(%{"/a" => "A"}))
        |> VFS.mount("/x/y", VFS.Memory.new(%{"/k" => "K"}))

      assert {:ok, %VFS.Stat{type: :directory}, _} = VFS.stat(fs, "/x")
      assert {:error, %VFS.Error{kind: :eisdir}} = VFS.write_file(fs, "/x", "boom")
      assert {:error, %VFS.Error{kind: :eisdir}} = VFS.read_file(fs, "/x")
    end

    property "a path stat calls a directory is a directory to every op" do
      check all spec <- colliding_mount_table_spec(), max_runs: 300 do
        fs = build_colliding_table(spec)
        walked = walked_files(fs)

        for path <- candidate_paths(spec) do
          assert_ops_agree(fs, path, walked, spec, [])
        end
      end
    end

    property "no op sequence makes a path both a regular file and an ancestor of a readable path" do
      check all spec <- colliding_mount_table_spec(),
                ops <- list_of(namespace_op(candidate_paths(spec)), max_length: 8),
                max_runs: 300 do
        fs = build_colliding_table(spec)
        assert_namespace_is_a_tree(fs, spec, [])

        Enum.reduce(ops, {fs, []}, fn op, {fs, done} ->
          fs2 =
            case apply_namespace_op(fs, op) do
              {:ok, %VFS{} = fs2} -> fs2
              {:error, %VFS.Error{}} -> fs
            end

          done = [op | done]
          assert_namespace_is_a_tree(fs2, spec, done)

          for path <- candidate_paths(spec) do
            assert_ops_agree(fs2, path, walked_files(fs2), spec, Enum.reverse(done))
          end

          {fs2, done}
        end)
      end
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: the synthetic-directory scan sees every mount below a path
  # ─────────────────────────────────────────────────────────────────────
  #
  # `VFS.__synthetic_dir__/2` stops at the first mount that is not
  # longer than the path, which is only sound while `mount/3` sorts by
  # BYTE length. Sorted by character count, a multi-byte mountpoint
  # (`/日日/a`: 5 characters, 9 bytes) lands behind a shorter-in-bytes
  # ASCII one (`/abcde`: 6 characters, 6 bytes), the scan for `/日日`
  # (7 bytes) stops at `/abcde`, and the original bug returns.
  describe "synthetic directories above multi-byte mountpoints" do
    test "a mount with fewer characters but more bytes than a sibling is still found" do
      fs =
        VFS.new()
        |> VFS.mount("/", VFS.Memory.new())
        |> VFS.mount("/日日/a", VFS.Memory.new(%{"/k" => "K"}))
        |> VFS.mount("/abcde", VFS.Memory.new())

      assert {true, _} = VFS.exists?(fs, "/日日")
      assert {:ok, %VFS.Stat{type: :directory}, _} = VFS.stat(fs, "/日日")
      assert {:error, %VFS.Error{kind: :eisdir}} = VFS.write_file(fs, "/日日", "boom")
      assert {:error, %VFS.Error{kind: :eisdir}} = VFS.read_file(fs, "/日日")
      assert {:ok, "K", _} = VFS.read_file(fs, "/日日/a/k")
    end

    test "mounts/1 is ordered by byte length, longest first" do
      fs =
        VFS.new()
        |> VFS.mount("/abcde", VFS.Memory.new())
        |> VFS.mount("/", VFS.Memory.new())
        |> VFS.mount("/日日/a", VFS.Memory.new())

      assert fs |> VFS.mounts() |> Enum.map(&elem(&1, 0)) == ["/日日/a", "/abcde", "/"]
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: opts that a backend tolerates never crash the mount table
  # ─────────────────────────────────────────────────────────────────────
  #
  # `opts` arrive from LLM-generated tool calls. The mount table answers
  # for synthetic directories itself, so it reads `:recursive` and
  # `:parents` itself — and must be exactly as tolerant as the backend
  # it stands in for: wherever the same call on a real directory of a
  # `VFS.Memory` mount returns a tagged result, the call on a synthetic
  # directory returns one too. Option values are read by truthiness,
  # as `VFS.Memory` reads them.
  describe "adversarial opts on synthetic directories" do
    setup do
      fs =
        VFS.new()
        |> VFS.mount("/", VFS.Memory.new(%{"/real/f" => "F"}))
        |> VFS.mount("/x/y", VFS.Memory.new(%{"/k" => "K"}))

      %{fs: fs}
    end

    test "rm reads :recursive by truthiness", %{fs: fs} do
      for truthy <- [true, 1, "true", :yes, []] do
        assert {:error, %VFS.Error{kind: :exdev}} = VFS.rm(fs, "/x", recursive: truthy)
      end

      for falsy <- [false, nil] do
        assert {:error, %VFS.Error{kind: :eisdir}} = VFS.rm(fs, "/x", recursive: falsy)
      end
    end

    test "mkdir reads :parents by truthiness", %{fs: fs} do
      for truthy <- [true, 1, "true", :yes, []] do
        assert {:ok, ^fs} = VFS.mkdir(fs, "/x", parents: truthy)
      end

      for falsy <- [false, nil] do
        assert {:error, %VFS.Error{kind: :eexist}} = VFS.mkdir(fs, "/x", parents: falsy)
      end
    end

    property "any :recursive / :parents value gives the result a real directory gives",
             %{fs: fs} do
      check all value <- term(), max_runs: 200 do
        assert tagged_kind(fn -> VFS.rm(fs, "/x", recursive: value) end) ==
                 if(value, do: :exdev, else: :eisdir)

        assert tagged_kind(fn -> VFS.mkdir(fs, "/x", parents: value) end) ==
                 tagged_kind(fn -> VFS.mkdir(fs, "/real", parents: value) end)
      end
    end

    property "any opts shape a real directory tolerates, a synthetic directory tolerates",
             %{fs: fs} do
      check all opts <- odd_opts(), max_runs: 300 do
        for op <- [
              &VFS.rm(fs, &1, opts),
              &VFS.mkdir(fs, &1, opts),
              &VFS.write_file(fs, &1, "boom", opts),
              &VFS.stream_read(fs, &1, opts)
            ] do
          case tagged_kind(fn -> op.("/real") end) do
            {:raised, _} ->
              :ok

            _tagged ->
              on_synthetic = tagged_kind(fn -> op.("/x") end)

              refute match?({:raised, _}, on_synthetic), """
              opts #{inspect(opts)} are tolerated on a real directory but raised on a
              synthetic one: #{inspect(on_synthetic)}
              """
          end
        end
      end
    end

    test "mkdir of a child with a malformed opts list does what a real parent does", %{fs: fs} do
      for opts <- [
            [{:parents, false}, 7],
            [7, {:parents, false}],
            [{:parents, nil}, 1],
            [{:parents, false} | :x],
            [{:parents, false}, {:a}]
          ] do
        assert tagged_kind(fn -> VFS.mkdir(fs, "/real/new", opts) end) == :ok
        assert tagged_kind(fn -> VFS.mkdir(fs, "/x/new", opts) end) == :ok, inspect(opts)
      end
    end

    # A synthetic directory is an existing parent, so below it the mount
    # table must be indistinguishable from a real directory — same
    # result, and no raise the backend would not have raised.
    property "any opts shape gives the same result under a synthetic directory as under a real one",
             %{fs: fs} do
      check all opts <- odd_opts(), max_runs: 300 do
        for {name, op} <- [
              rm: &VFS.rm(fs, &1, opts),
              mkdir: &VFS.mkdir(fs, &1, opts),
              write_file: &VFS.write_file(fs, &1, "boom", opts),
              stream_read: &VFS.stream_read(fs, &1, opts)
            ],
            below <- ["/new", "/g/new"] do
          case tagged_kind(fn -> op.("/real" <> below) end) do
            {:raised, _} ->
              :ok

            under_real ->
              under_synthetic = tagged_kind(fn -> op.("/x" <> below) end)

              assert under_synthetic == under_real, """
              #{name} at #{below} with opts #{inspect(opts)}:
              under a real directory:      #{inspect(under_real)}
              under a synthetic directory: #{inspect(under_synthetic)}
              """
          end
        end
      end
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: adversarial inputs to public API don't crash; either
  # succeed deterministically or fail deterministically with :einval
  # (or ArgumentError for constructors).
  # ─────────────────────────────────────────────────────────────────────
  #
  # The library boundary will see hostile inputs in production: paths
  # from LLM-generated tool calls, content from network responses, opt
  # values from runtime config. Every public surface must respond
  # deterministically — no surprise crashes, no silent wrong answers.
  describe "adversarial inputs: VFS.Path operations never crash" do
    property "normalize on hostile UTF-8 always returns an absolute path or raises" do
      check all rest <- string(:utf8, max_length: 200), max_runs: 200 do
        try do
          result = VFS.Path.normalize("/" <> rest)
          assert is_binary(result)
          assert String.starts_with?(result, "/")
        rescue
          ArgumentError -> :ok
        end
      end
    end

    property "normalize on non-absolute input always raises ArgumentError" do
      check all bad <- one_of([constant(""), string(:printable, max_length: 50)]),
                not String.starts_with?(bad, "/"),
                max_runs: 100 do
        assert_raise ArgumentError, fn -> VFS.Path.normalize(bad) end
      end
    end

    property "join never produces a path with empty segments or raw .. or ." do
      check all base <- normalized_path_gen(),
                rel <- string(:printable, max_length: 30),
                max_runs: 100 do
        try do
          result = VFS.Path.join(base, rel)
          # Result is normalized — no doubled slashes, no . or .. left over.
          refute String.contains?(result, "//")
          segs = result |> String.split("/", trim: true)
          refute Enum.any?(segs, &(&1 in [".", ".."]))
        rescue
          ArgumentError -> :ok
        end
      end
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: VFS.Memory's directory index always equals a full scan
  # ─────────────────────────────────────────────────────────────────────
  #
  # `VFS.Memory` documents that `children` is derived from `tree` and
  # `dirs`. A stale index is a silent wrong answer from `exists?`, `stat`
  # or `readdir`, so the index is compared with a from-scratch scan after
  # every step of a random history, not only at the end. See issue #4.
  describe "VFS.Memory: directory index = full scan" do
    @index_paths for a <- ~w(a b c), b <- ["", "/x", "/y", "/x/1", "/x/2/3"], do: "/" <> a <> b

    property "after every write/rm/mkdir the index equals a scan of tree and dirs" do
      check all seed <- index_seed(),
                ops <- list_of(index_op(), min_length: 1, max_length: 60),
                max_runs: 200 do
        Enum.reduce(ops, VFS.Memory.new(seed), fn op, mem ->
          mem =
            case apply_index_op(mem, op) do
              {:ok, mem} -> mem
              {:error, %VFS.Error{}} -> mem
            end

          assert mem.children == scan_index(mem),
                 "index diverged from a full scan after #{inspect(op)}"

          mem
        end)
      end
    end

    property "a struct built by hand, without an index, behaves like one built by new/1" do
      check all seed <- index_seed(),
                dirs <- list_of(member_of(@index_paths), max_length: 4),
                max_runs: 100 do
        built =
          Enum.reduce(dirs, VFS.Memory.new(seed), fn dir, mem ->
            case VFS.Mountable.mkdir(mem, dir, parents: true) do
              {:ok, mem} -> mem
              {:error, %VFS.Error{}} -> mem
            end
          end)

        by_hand = %VFS.Memory{tree: built.tree, dirs: built.dirs, mtimes: built.mtimes}

        for path <- ["/" | @index_paths] do
          assert observe(by_hand, path) == observe(built, path)
          assert walked(by_hand, path) == walked(built, path)
        end

        assert walked(VFS.mount(VFS.new(), "/m", by_hand), "/") ==
                 walked(VFS.mount(VFS.new(), "/m", built), "/")

        # The index is built on the first op and threaded back, reads included.
        {_, threaded} = VFS.Mountable.exists?(by_hand, "/")
        assert threaded.children == scan_index(built)
      end
    end

    # Reductions, not wall-clock: deterministic per process, so this
    # cannot flake under a loaded CI runner. Linear work gives a ratio
    # near 4 when N quadruples; the old key scan gave about 16.
    test "writing N files costs work roughly linear in N" do
      small = reductions(fn -> write_files(VFS.Memory.new(), 1_000) end)
      large = reductions(fn -> write_files(VFS.Memory.new(), 4_000) end)

      assert large < small * 8,
             "writing 4x the files cost #{Float.round(large / small, 1)}x the work"
    end

    test "new/1 costs work roughly linear in the seed size" do
      small_seed = file_seed(1_000)
      large_seed = file_seed(4_000)
      small = reductions(fn -> VFS.Memory.new(small_seed) end)
      large = reductions(fn -> VFS.Memory.new(large_seed) end)

      assert large < small * 8,
             "a 4x seed cost #{Float.round(large / small, 1)}x the work"
    end

    test "a miss costs the same however many files exist" do
      small_mem = VFS.Memory.new(file_seed(1_000))
      large_mem = VFS.Memory.new(file_seed(8_000))

      miss = fn mem ->
        reductions(fn ->
          {false, _} = VFS.Mountable.exists?(mem, "/d3/missing")
          {:error, %VFS.Error{kind: :enoent}} = VFS.Mountable.stream_read(mem, "/nope/missing", [])
        end)
      end

      assert miss.(large_mem) < miss.(small_mem) * 2
    end

    # `VFS.Default.walk/3` does not thread the impl between steps, so a
    # hand-built struct must be indexed once for the whole walk, not once
    # per `stat`/`readdir`. One index build is linear, so the hand-built
    # walk may cost a small multiple of the indexed one; re-indexing per
    # step cost about 1,000x at this size.
    test "walk over a hand-built struct costs about the same as over one from new/1" do
      built = VFS.Memory.new(file_seed(2_000))
      by_hand = %VFS.Memory{tree: built.tree, mtimes: built.mtimes}
      count = fn fs -> reductions(fn -> fs |> VFS.Mountable.walk("/", []) |> Enum.count() end) end

      assert count.(by_hand) < count.(built) * 3

      mounted = &VFS.mount(VFS.new(), "/m", &1)
      assert count.(mounted.(by_hand)) < count.(mounted.(built)) * 3
    end

    # A `%VFS.Memory{}` created by 0.1.0 (persisted with
    # `:erlang.term_to_binary/1`, or held across a hot code upgrade) has no
    # `:children` key at all. Every op must treat it like an unindexed
    # struct, and hand back one that has the key.
    test "a struct with no :children key (a 0.1.0 value) works with every op" do
      built = VFS.Memory.new(%{"/a/b" => "x", "/a/c/d" => "y"})
      old = Map.delete(built, :children)
      refute is_map_key(old, :children)

      assert {true, mem} = VFS.Mountable.exists?(old, "/a")
      assert mem == built
      assert {:ok, %VFS.Stat{type: :directory}, ^built} = VFS.Mountable.stat(old, "/a")
      assert {:ok, ["b", "c"], ^built} = VFS.Mountable.readdir(old, "/a")

      assert {:ok, stream, ^built} = VFS.Mountable.stream_read(old, "/a/b", [])
      assert IO.iodata_to_binary(Enum.to_list(stream)) == "x"

      assert walked(old, "/") == walked(built, "/")

      assert walked(VFS.mount(VFS.new(), "/m", old), "/") ==
               walked(VFS.mount(VFS.new(), "/m", built), "/")

      assert {:ok, written} = VFS.Mountable.write_file(old, "/a/e", "z", [])
      assert written.children == scan_index(written)
      assert {:ok, ["b", "c", "e"], _} = VFS.Mountable.readdir(written, "/a")

      assert {:ok, made} = VFS.Mountable.mkdir(old, "/a/new", [])
      assert made.children == scan_index(made)

      assert {:ok, removed} = VFS.Mountable.rm(old, "/a/b", [])
      assert removed.children == scan_index(removed)
      assert {:ok, emptied} = VFS.Mountable.rm(old, "/a", recursive: true)
      assert emptied.children == %{}

      assert {:error, %VFS.Error{kind: :enoent}} = VFS.Mountable.stat(old, "/nope")
    end

    property "any non-map :children is rebuilt like nil" do
      check all junk <- non_binary_term(), not is_map(junk), max_runs: 25 do
        built = VFS.Memory.new(%{"/a/b" => "x"})
        assert {true, ^built} = VFS.Mountable.exists?(%{built | children: junk}, "/a")
      end
    end

    # A hand-built struct whose keys are not normalized absolute paths is
    # a state `new/1` rejects, and what the ops return for it is undefined.
    # But they must return: a trailing-slash or relative key used to put an
    # empty name into the index, which the default walk joined back onto
    # the same directory and followed forever. Only termination and
    # no-raise are asserted here.
    property "every op terminates and does not raise on a hand-built struct with arbitrary keys" do
      check all tree_keys <- list_of(hostile_key(), max_length: 5),
                dir_keys <- list_of(hostile_key(), max_length: 3),
                max_runs: 150,
                max_shrinking_steps: 5 do
        by_hand = %VFS.Memory{tree: Map.new(tree_keys, &{&1, "x"}), dirs: MapSet.new(dir_keys)}
        probes = ["/", "/a", "/a/b", "/b" | for("/" <> _ = key <- tree_keys ++ dir_keys, do: key)]

        task =
          Task.async(fn ->
            for fs <- [by_hand, VFS.mount(VFS.new(), "/m", by_hand)], path <- probes do
              {_, _} = VFS.Mountable.exists?(fs, path)
              _ = VFS.Mountable.stat(fs, path)
              _ = VFS.Mountable.readdir(fs, path)
              _ = VFS.Mountable.stream_read(fs, path, [])
              _ = VFS.Mountable.write_file(fs, path <> "/new", "y", [])
              _ = VFS.Mountable.mkdir(fs, path <> "/dir", parents: true)
              _ = VFS.Mountable.rm(fs, path, recursive: true)
              fs |> VFS.Mountable.walk(path, include_dirs: true) |> Enum.count()
            end
          end)

        result = Task.yield(task, 5_000) || Task.shutdown(task, :brutal_kill)

        assert {:ok, counts} = result,
               "an op hung or raised on keys #{inspect(tree_keys)} / #{inspect(dir_keys)}"

        assert Enum.all?(counts, &is_integer/1)
      end
    end

    test "readdir lists files, explicit dirs and implicit dirs once each, sorted" do
      mem = VFS.Memory.new(%{"/d/b" => "", "/d/sub/f" => "", "/d/a" => ""})
      {:ok, mem} = VFS.Mountable.mkdir(mem, "/d/empty", [])
      {:ok, mem} = VFS.Mountable.mkdir(mem, "/d/sub", parents: true)

      assert {:ok, ["a", "b", "empty", "sub"], _} = VFS.Mountable.readdir(mem, "/d")
      assert {:ok, [], _} = VFS.Mountable.readdir(mem, "/d/empty")
    end

    test "removing the last child drops implicit parents but keeps explicit ones" do
      {:ok, mem} = VFS.Mountable.mkdir(VFS.Memory.new(), "/keep", [])
      {:ok, mem} = VFS.Mountable.write_file(mem, "/keep/gone/deep/f", "x", [])
      {:ok, mem} = VFS.Mountable.rm(mem, "/keep/gone/deep/f", [])

      assert {false, _} = VFS.Mountable.exists?(mem, "/keep/gone")
      assert {:ok, [], _} = VFS.Mountable.readdir(mem, "/keep")
      assert {:ok, ["keep"], _} = VFS.Mountable.readdir(mem, "/")
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: materialize/2 indexes a VFS.Memory that has no index
  # ─────────────────────────────────────────────────────────────────────
  #
  # A failing op returns an error tuple, which carries no struct, so the
  # index it built on an unindexed struct is lost and the next failing op
  # builds it again. `materialize/2` is the op a caller reaches for to
  # warm state, so it is the one call that turns a hand-built or
  # 0.1.0-saved struct into what `new/1` would have given. See issue #28.
  describe "VFS.Memory: materialize/2 indexes a struct that has no index" do
    property "materialize of a hand-built or 0.1.0 struct = new/1 for the same files" do
      check all seed <- index_seed(),
                dirs <- list_of(member_of(@index_paths), max_length: 4),
                max_runs: 100 do
        built =
          Enum.reduce(dirs, VFS.Memory.new(seed), fn dir, mem ->
            case VFS.Mountable.mkdir(mem, dir, parents: true) do
              {:ok, mem} -> mem
              {:error, %VFS.Error{}} -> mem
            end
          end)

        by_hand = %VFS.Memory{tree: built.tree, dirs: built.dirs, mtimes: built.mtimes}
        from_0_1_0 = Map.delete(built, :children)
        refute is_map_key(from_0_1_0, :children)

        for unindexed <- [by_hand, from_0_1_0] do
          assert {:ok, warmed} = VFS.materialize(unindexed)
          assert warmed == built
          assert warmed.children == scan_index(built)

          for path <- ["/" | @index_paths] do
            assert observe(warmed, path) == observe(built, path)
            assert read(warmed, path) == read(built, path)
            assert walked(warmed, path) == walked(built, path)
          end

          # An error tuple carries no struct, so a failing op can only be
          # cheap if the struct it was given already has its index.
          assert {:error, %VFS.Error{kind: :enoent}} = VFS.read_file(warmed, "/missing/file")
          assert {:error, %VFS.Error{kind: :enoent}} = VFS.rm(warmed, "/missing/file")
          assert is_map(warmed.children)

          assert {:ok, ^warmed} = VFS.materialize(warmed)

          # The mount table threads the returned impl back into its slot.
          assert {:ok, table} = VFS.materialize(VFS.mount(VFS.new(), "/m", unindexed))
          assert table == VFS.mount(VFS.new(), "/m", built)

          # Also a table inside a table, and a root mount with a sibling.
          nested = &VFS.mount(VFS.new(), "/outer", VFS.mount(VFS.new(), "/m", &1))
          assert {:ok, table} = VFS.materialize(nested.(unindexed))
          assert table == nested.(built)

          rooted = &(VFS.new() |> VFS.mount("/", &1) |> VFS.mount("/sibling", &1))
          assert {:ok, table} = VFS.materialize(rooted.(unindexed))
          assert table == rooted.(built)
        end
      end
    end

    # Only the index is built: a struct given without `mtimes` keeps none.
    test "materialize changes nothing but the index" do
      built = VFS.Memory.new(%{"/a/b" => "x"})
      assert {:ok, warmed} = VFS.materialize(%VFS.Memory{tree: built.tree})
      assert warmed == %{built | mtimes: %{}}
    end

    # `VFS.Memory` documents that an index that is present is trusted.
    test "materialize returns a struct with a present but wrong index as it is" do
      built = VFS.Memory.new(%{"/a/b" => "x"})
      wrong = %{built | children: %{}}
      assert {:ok, ^wrong} = VFS.materialize(wrong)
    end

    # Reductions, not wall-clock (see `reductions/1`). Rebuilding the
    # index of an already indexed struct would cost 8x here.
    test "materialize of an indexed struct costs the same however many files exist" do
      small_mem = VFS.Memory.new(file_seed(1_000))
      large_mem = VFS.Memory.new(file_seed(8_000))
      warm = fn mem -> reductions(fn -> {:ok, ^mem} = VFS.Mountable.materialize(mem, []) end) end

      assert warm.(large_mem) < warm.(small_mem) * 2
    end

    # The cost this contract removes: without an index every failing op
    # rebuilds it, with one a failing op is a map lookup.
    test "after materialize a failing op on a hand-built struct does not pay for the files" do
      built = VFS.Memory.new(file_seed(2_000))
      by_hand = %VFS.Memory{tree: built.tree, mtimes: built.mtimes}
      {:ok, warmed} = VFS.materialize(by_hand)

      miss = fn mem ->
        reductions(fn ->
          {:error, %VFS.Error{kind: :enoent}} = VFS.Mountable.stat(mem, "/nope/missing")
        end)
      end

      assert miss.(warmed) < miss.(built) * 2
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: VFS.Memory's cost for one path does not grow with the
  # square of its depth
  # ─────────────────────────────────────────────────────────────────────
  #
  # Paths come from LLM tool calls and sandboxed scripts and nothing caps
  # their length. Every index operation climbs a path's ancestors; taking
  # each parent with `VFS.Path.dirname/1` (split and re-join the whole
  # path) made one path of depth D cost O(D^2) work and store O(D^2)
  # bytes of freshly copied ancestor keys.
  describe "VFS.Memory: one deep path costs work linear in its depth" do
    property "__split__/1 = {VFS.Path.dirname/1, VFS.Path.basename/1} on normalized paths" do
      check all segments <-
                  list_of(string(:printable, min_length: 1, max_length: 80), max_length: 12),
                path = VFS.Path.normalize("/" <> Enum.join(segments, "/")),
                max_runs: 500 do
        assert VFS.Memory.__split__(path) == {VFS.Path.dirname(path), VFS.Path.basename(path)}
      end
    end

    test "__split__/1 on the root, one segment, and multi-byte names" do
      assert VFS.Memory.__split__("/") == {"/", ""}
      assert VFS.Memory.__split__("/a") == {"/", "a"}
      assert VFS.Memory.__split__("/日本/語") == {"/日本", "語"}
    end

    # Reductions, like the scaling tests above. Linear work gives a ratio
    # near 4 when the depth quadruples; split-and-re-join gave about 16.
    # What reductions do not see: every ancestor is a map key, and the VM
    # hashes a key's bytes without charging reductions for them. That
    # O(depth x length) hashing remains (see the `VFS.Memory` moduledoc);
    # these tests pin the work done in Elixir code, which was ~60x larger.
    for {name, op} <- [
          {"new/1", quote(do: fn path -> VFS.Memory.new(%{path => "x"}) end)},
          {"write_file",
           quote(do: fn path -> VFS.Mountable.write_file(VFS.Memory.new(), path, "x", []) end)},
          {"mkdir parents: true",
           quote(do: fn path -> VFS.Mountable.mkdir(VFS.Memory.new(), path, parents: true) end)}
        ] do
      test "#{name} on a path 4x as deep costs about 4x the work" do
        op = unquote(op)
        shallow = deep_path(250)
        deep = deep_path(1_000)
        small = reductions(fn -> op.(shallow) end)
        large = reductions(fn -> op.(deep) end)

        assert large < small * 8,
               "a path 4x as deep cost #{Float.round(large / small, 1)}x the work"
      end
    end

    test "rm on a path 4x as deep costs about 4x the work" do
      [small, large] =
        for depth <- [250, 1_000] do
          path = deep_path(depth)
          mem = VFS.Memory.new(%{path => "x"})

          reductions(fn ->
            {:ok, %VFS.Memory{children: children}} = VFS.Mountable.rm(mem, path, [])
            assert children == %{}
          end)
        end

      assert large < small * 8,
             "a path 4x as deep cost #{Float.round(large / small, 1)}x the work"
    end

    # Ancestor keys must share the path's bytes, not copy them. The measure
    # has to see sharing: `:erlang.external_size/1` counts every
    # sub-binary in full (it reports quadratic bytes even when they are
    # shared), and `:erts_debug.flat_size/1` counts no off-heap bytes at
    # all (it reports linear even when they are copied). So: build the
    # struct in a fresh process, collect garbage, and add the heap words
    # the struct occupies (`:erts_debug.size/1`, which counts a shared
    # subterm once) to the off-heap binaries the process still references
    # (`Process.info(pid, :binary)`, one entry per distinct binary).
    test "the struct for one deep path retains bytes linear in its depth" do
      small = retained_bytes(fn -> VFS.Memory.new(%{deep_path(500) => "x"}) end)
      large = retained_bytes(fn -> VFS.Memory.new(%{deep_path(2_000) => "x"}) end)

      assert large < small * 8,
             "a path 4x as deep retained #{Float.round(large / small, 1)}x the bytes"

      {:ok, made} = VFS.Mountable.mkdir(VFS.Memory.new(), deep_path(500), parents: true)
      assert retained_bytes(fn -> made end) < small * 8
    end
  end

  describe "adversarial inputs: VFS.Memory.new/1 never produces inconsistent state" do
    property "any seed accepted produces stat/readdir agreement on every accepted path" do
      check all paths <- list_of(member_of(["/a", "/b/c", "/d/e/f"]), min_length: 1, max_length: 5),
                contents <- list_of(binary(max_length: 30), length: 5),
                max_runs: 50 do
        seed =
          paths
          |> Enum.uniq()
          |> Enum.zip(contents)
          |> drop_path_pair_conflicts()
          |> Map.new()

        try do
          mem = VFS.Memory.new(seed)

          for path <- Map.keys(seed) do
            {:ok, stat, _} = VFS.Mountable.stat(mem, path)
            assert stat.type == :regular, "seeded file #{path} not reported as :regular"
          end
        rescue
          ArgumentError -> :ok
        end
      end
    end
  end

  describe "adversarial inputs: VFS.Memory.new/1 rejects non-binary seeds" do
    # The constructor's docs promise an internally consistent backend or
    # an ArgumentError at construction. A non-binary value (or key)
    # accepted here would defer the crash to the first stat/read — the
    # worst place for it, deep in a consumer's agent loop.
    property "any seed with a non-binary value raises ArgumentError at construction" do
      check all value <- non_binary_term(), max_runs: 50 do
        assert_raise ArgumentError, fn -> VFS.Memory.new(%{"/a" => value}) end
      end
    end

    property "any seed with a non-binary key raises ArgumentError at construction" do
      check all key <- non_binary_term(), max_runs: 50 do
        assert_raise ArgumentError, fn -> VFS.Memory.new(%{key => "content"}) end
      end
    end
  end

  describe "adversarial inputs: VFS.Memory.new/1 rejects anything that is not a plain map" do
    # `new/1`'s @spec takes a map. Hosts hand it lists of pairs, keyword
    # lists, nil, structs — each must be an ArgumentError that names the
    # function, never a FunctionClauseError (says nothing useful) and
    # never a silently empty backend (a Range used to yield one,
    # because the seed comprehension skipped non-pair elements).
    property "any non-map term raises ArgumentError naming VFS.Memory.new/1" do
      check all term <- non_plain_map_term(), max_runs: 300 do
        error = assert_raise ArgumentError, fn -> VFS.Memory.new(term) end
        assert error.message =~ "VFS.Memory.new/1 expects a map"
      end
    end

    property "the message stays bounded however large the argument is" do
      check all n <- integer(1_000..5_000), max_runs: 10 do
        huge = for i <- 1..n, do: {"/file-#{i}", String.duplicate("x", 1_000)}
        error = assert_raise ArgumentError, fn -> VFS.Memory.new(huge) end
        assert byte_size(error.message) < 2_000
      end
    end
  end

  describe "adversarial inputs: VFS.Memory.new/1 shows the offending relative path" do
    property "any relative seed path raises ArgumentError whose message contains that path" do
      check all path <- relative_path(), max_runs: 200 do
        error = assert_raise ArgumentError, fn -> VFS.Memory.new(%{path => "x"}) end
        assert error.message =~ "VFS.Memory.new/1"
        assert error.message =~ "absolute"
        assert error.message =~ inspect(path)
      end
    end

    property "VFS.Path.normalize/1 on any relative path names that path" do
      check all path <- relative_path(), max_runs: 200 do
        error = assert_raise ArgumentError, fn -> VFS.Path.normalize(path) end
        assert error.message =~ inspect(path)
      end
    end
  end

  describe "adversarial inputs: VFS.mount/3 rejects anything that is not a filesystem" do
    # Documented on `VFS.mount/3`: "Raises `ArgumentError` if `backend`
    # is not a filesystem — a struct that implements `VFS.Mountable`."
    # That has to hold for every term, at the call — not as a
    # FunctionClauseError here or a protocol error at first use.
    property "any term that does not implement VFS.Mountable raises ArgumentError" do
      check all term <- one_of([non_plain_map_term(), term()]), max_runs: 300 do
        error = assert_raise ArgumentError, fn -> VFS.mount(VFS.new(), "/data", term) end
        assert error.message =~ "VFS.Mountable"
      end
    end

    property "any plain map is pointed at VFS.Memory.new/1" do
      check all files <- map_of(string(:printable, max_length: 10), binary(max_length: 10)),
                max_runs: 100 do
        error = assert_raise ArgumentError, fn -> VFS.mount(VFS.new(), "/data", files) end
        assert error.message =~ "VFS.mount/3 expects a filesystem"
        assert error.message =~ "VFS.Memory.new/1"
      end
    end
  end

  describe "adversarial inputs: argument errors never echo file contents" do
    # Seeds carry file CONTENTS (a `.env`, a token file). Downstream
    # packages forward `Exception.message/1` to their own users and
    # logs, so a message may show paths and shapes but never a value.
    property "VFS.Memory.new/1 messages never contain a seed value" do
      check all secret <- secret(),
                path <- member_of(["/.env", ".env", "", "/a/../.env"]),
                bad <- bad_seed(path, secret),
                max_runs: 300 do
        error = assert_raise ArgumentError, fn -> VFS.Memory.new(bad) end
        refute error.message =~ "sk-live-"
      end
    end

    # The keys of the map given to `mount/3` itself ARE printed: it is a
    # candidate seed, so they are paths. Nothing below that level is.
    property "VFS.mount/3 messages never contain a value from a map or list of files" do
      check all secret <- secret(),
                path <- member_of(["/.env", ".env", ""]),
                bad <-
                  one_of([
                    member_of([
                      %{path => secret},
                      %{path => String.to_atom(secret)},
                      [{path, secret}],
                      {path, secret},
                      secret,
                      [secret]
                    ]),
                    map(secret_container(secret), &%{path => &1}),
                    map(secret_container(secret), &%{&1 => "x"}),
                    map(secret_container(secret), &[{path, &1}]),
                    map(secret_container(secret), &[&1]),
                    map(secret_container(secret), &{:ok, &1})
                  ]),
                max_runs: 300 do
        error = assert_raise ArgumentError, fn -> VFS.mount(VFS.new(), "/data", bad) end
        refute error.message =~ "sk-live-"
      end
    end
  end

  describe "adversarial inputs: argument error messages have a hard size bound" do
    # `inspect/2` limits are advisory: a custom `Inspect` impl can
    # ignore them (VFS.Test.LoudInspect renders 1 MB). The bound must
    # hold anyway, and the message must stay valid UTF-8 after any
    # truncation.
    @max_message_bytes 2_000

    property "VFS.Memory.new/1: any argument built around a loud or huge term stays bounded" do
      check all bad <- oversized_argument(), max_runs: 100 do
        error = assert_raise ArgumentError, fn -> VFS.Memory.new(bad) end
        assert byte_size(error.message) < @max_message_bytes
        assert String.valid?(error.message)
      end
    end

    property "VFS.mount/3: any argument built around a loud or huge term stays bounded" do
      check all bad <- oversized_argument(), max_runs: 100 do
        error = assert_raise ArgumentError, fn -> VFS.mount(VFS.new(), "/data", bad) end
        assert byte_size(error.message) < @max_message_bytes
        assert String.valid?(error.message)
      end
    end

    property "VFS.Memory.new/1: any relative path, however long, gives a bounded valid message" do
      check all char <- member_of(["a", "é", "日", "😀", <<0>>, <<255>>]),
                n <- integer(1..2_000),
                max_runs: 100 do
        path = String.duplicate(char, n)
        error = assert_raise ArgumentError, fn -> VFS.Memory.new(%{path => "x"}) end
        assert byte_size(error.message) < @max_message_bytes
        assert String.valid?(error.message)
      end
    end
  end

  describe "adversarial inputs: stream_read opts never crash" do
    setup do
      mem = VFS.Memory.new(%{"/x" => "a\nb\nc\nd\n"})
      {:ok, mem: mem}
    end

    property "any combination of byte_range and line_range either succeeds or returns :einval",
             %{mem: mem} do
      check all br <- maybe_byte_range(),
                lr <- maybe_line_range(),
                cs <- maybe_chunk_size(),
                max_runs: 100 do
        opts =
          []
          |> maybe_put(:byte_range, br)
          |> maybe_put(:line_range, lr)
          |> maybe_put(:chunk_size, cs)

        # Either succeeds and returns a stream, or fails cleanly with :einval.
        # Never any other error, never a crash.
        case VFS.Mountable.stream_read(mem, "/x", opts) do
          {:ok, stream, _} ->
            # The stream must be consumable to completion without crashing.
            assert is_binary(stream |> Enum.to_list() |> IO.iodata_to_binary())

          {:error, %VFS.Error{kind: :einval}} ->
            :ok

          other ->
            flunk("unexpected return for opts #{inspect(opts)}: #{inspect(other)}")
        end
      end
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: contents/2 is exactly walk's regular files, each with its
  # read_file result
  # ─────────────────────────────────────────────────────────────────────
  #
  # `VFS.contents/2` documents itself as "every regular file reachable
  # through `read_file/2`". That is the same namespace `walk/3` yields,
  # so a shadowed path must not appear and no reachable file may be
  # missing — over every backend shape, not only `VFS.Memory`.
  describe "contents/2 = walk's regular files with their read_file results" do
    property "equals {path => read_file(path)} over walk, for any mount table and backend" do
      check all spec <- any_backend_mount_table_spec(), max_runs: 150 do
        fs = build_any_backend_mount_table(spec)

        expected =
          for {path, %VFS.Stat{type: :regular}} <- VFS.walk(fs, "/"), into: %{} do
            {:ok, bin, _} = VFS.read_file(fs, path)
            {path, bin}
          end

        assert {:ok, contents, _fs} = VFS.contents(fs)

        assert contents == expected, """
        contents/2 disagrees with walk + read_file.
        Mount table: #{inspect(spec, pretty: true)}
        """

        # Independent of walk: the model built from the spec by
        # longest-prefix ownership.
        assert contents == model_contents(spec)
      end
    end

    test "a path shadowed by a longer mount does not appear" do
      fs =
        VFS.new()
        |> VFS.mount("/", VFS.Memory.new(%{"/a/old" => "shadowed", "/top" => "t"}))
        |> VFS.mount("/a", VFS.Test.GitFake.commit(%{"/new" => "live"}))

      assert {:ok, %{"/top" => "t", "/a/new" => "live"}, _} = VFS.contents(fs)
    end

    test "directories are not listed: an empty directory does not appear" do
      {:ok, mem} = VFS.mkdir(VFS.Memory.new(%{"/a" => "1"}), "/empty/nested", parents: true)
      assert {:ok, %{"/a" => "1"}, _} = VFS.contents(mem)
      assert {:ok, %{}, _} = VFS.contents(VFS.new())
    end

    test "an error reading any one file fails the whole call with that error" do
      # UnreadableDir lists `/ok` as a regular file but cannot read it.
      # It also has a directory it cannot list, which a strict walk
      # reports first; `strict: false` leaves the read error to see.
      assert {:error, %VFS.Error{kind: :enotsup, path: "/ok"}} =
               VFS.contents(VFS.Test.UnreadableDir.new(), strict: false)

      assert {:error, %VFS.Error{kind: :eacces, path: "/borked"}} =
               VFS.contents(VFS.Test.UnreadableDir.new())

      fs =
        VFS.new()
        |> VFS.mount("/", VFS.Memory.new(%{"/fine" => "x"}))
        |> VFS.mount("/m", VFS.Test.UnreadableDir.new())

      assert {:error, %VFS.Error{kind: :enotsup, path: "/m/ok", mount: "/m"}} =
               VFS.contents(fs, strict: false)
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: contents/2 bounds — :max_files and :max_bytes
  # ─────────────────────────────────────────────────────────────────────
  #
  # A bound that is exceeded fails the whole call with `:einval` carrying
  # the path that crossed it; a bound that is not exceeded changes
  # nothing. Both directions matter: a bound that is silently ignored
  # lets an object store be read into memory, and one that fires early
  # loses data the caller asked for.
  describe "contents/2 bounds" do
    property "succeeds iff entries <= :max_entries, files <= :max_files and bytes <= :max_bytes" do
      check all spec <- any_backend_mount_table_spec(),
                max_entries <- one_of([constant(:infinity), integer(0..25)]),
                max_files <- one_of([constant(:infinity), integer(0..12)]),
                max_bytes <- one_of([constant(:infinity), integer(0..40)]),
                max_runs: 300 do
        fs = build_any_backend_mount_table(spec)
        all = model_contents(spec)
        opts = [max_entries: max_entries, max_files: max_files, max_bytes: max_bytes]

        fits? =
          within?(entry_count(fs), max_entries) and within?(map_size(all), max_files) and
            within?(total_bytes(all), max_bytes)

        case VFS.contents(fs, opts) do
          {:ok, contents, _fs} ->
            assert fits?, "bounds #{inspect(opts)} were ignored for #{inspect(all)}"
            assert contents == all

          {:error, %VFS.Error{kind: :einval, path: path}} ->
            refute fits?, "bounds #{inspect(opts)} fired early for #{inspect(all)}"
            assert is_binary(path), "a bound error must name the path that crossed it"
        end
      end
    end

    test ":max_entries counts every entry the walk visits, directories and the root included" do
      # "/", "/a", "/a/b" — one file, three entries.
      mem = VFS.Memory.new(%{"/a/b" => "x"})

      assert {:ok, %{"/a/b" => "x"}, _} = VFS.contents(mem, max_entries: 3, max_files: 1)

      assert {:error, %VFS.Error{kind: :einval, path: "/a/b"} = err} =
               VFS.contents(mem, max_entries: 2)

      assert Exception.message(err) =~ "max_entries"
      assert {:error, %VFS.Error{kind: :einval, path: "/"}} = VFS.contents(mem, max_entries: 0)
    end

    test "a file whose stat under-reports is never asked for more than the budget plus one byte" do
      # One 1000-byte chunk behind a stat that says 0. Without a
      # :byte_range the whole chunk would exist before the bound fired.
      big = String.duplicate("x", 1000)
      q = VFS.Test.Quirky.new(%{"/a" => ["1234"], "/big" => [big]}, size: 0, ranges: true)

      assert {:error, %VFS.Error{kind: :einval, path: "/big"}} = VFS.contents(q, max_bytes: 10)
      assert_received {:stream_read, "/a", [byte_range: {0, 11}]}
      # 4 bytes used, 6 left: 7 asked for, to tell "exactly fits" from "over".
      assert_received {:stream_read, "/big", [byte_range: {0, 7}]}

      assert {:ok, %{"/big" => ^big}, _} = VFS.contents(q, max_bytes: 1004)
      assert {:error, %VFS.Error{kind: :einval}} = VFS.contents(q, max_bytes: 1003)

      # Unbounded: no range is imposed on the backend.
      assert {:ok, _, _} = VFS.contents(q)
      assert_received {:stream_read, "/big", []}
    end

    test "a backend that ignores :byte_range is still bounded by the bytes it returns" do
      q = VFS.Test.Quirky.new(%{"/big" => [String.duplicate("x", 50)]}, size: 0)
      assert {:error, %VFS.Error{kind: :einval, path: "/big"}} = VFS.contents(q, max_bytes: 49)
      assert {:ok, _, _} = VFS.contents(q, max_bytes: 50)
    end

    test "iodata chunks are read and counted, as read_file/2 accepts them" do
      q = VFS.Test.Quirky.new(%{"/f" => [["a", "b"], "c", [?d, [<<"e">>]]]})

      assert {:ok, contents, _} = VFS.contents(q)
      assert contents == walk_and_read(q)
      assert contents == %{"/f" => "abcde"}

      assert {:ok, ^contents, _} = VFS.contents(q, max_bytes: 5)
      assert {:error, %VFS.Error{kind: :einval, path: "/f"}} = VFS.contents(q, max_bytes: 4)
      assert {:ok, %{added: ^contents}, _} = VFS.diff(VFS.new(), q)
    end

    test "a stat whose size is not an integer means unknown: no crash, bytes still counted" do
      for size <- [nil, :unknown, -1] do
        q = VFS.Test.Quirky.new(%{"/f" => ["abc"], "/g" => ["de"]}, size: size)

        assert {:ok, contents, _} = VFS.contents(q)
        assert contents == walk_and_read(q)
        assert {:ok, ^contents, _} = VFS.contents(q, max_bytes: 5)
        assert {:error, %VFS.Error{kind: :einval, path: "/g"}} = VFS.contents(q, max_bytes: 4)
        assert {:ok, %{added: %{}, changed: %{}, removed: []}, _} = VFS.diff(q, q, max_bytes: 10)
        assert {:error, %VFS.Error{kind: :einval}} = VFS.diff(q, q, max_bytes: 9)
      end
    end

    test "a name a backend lists twice is read once and counted once" do
      q = VFS.Test.Quirky.new(%{"/f" => ["abc"]}, listing: ["f", "f"])

      assert {:ok, %{"/f" => "abc"}, _} = VFS.contents(q, max_bytes: 3, max_files: 1)
      assert_received {:stream_read, "/f", _}
      refute_received {:stream_read, "/f", _}

      assert {:ok, %{added: %{"/f" => "abc"}}, _} = VFS.diff(VFS.new(), q, max_files: 1)
      assert {:ok, %{removed: ["/f"]}, _} = VFS.diff(q, VFS.new(), max_files: 1)
      # ...but each listing is an entry the walk visited: "/", "/f", "/f".
      assert {:error, %VFS.Error{kind: :einval}} = VFS.contents(q, max_entries: 2)
    end

    test "a backend whose stat under-reports size is still bounded by the bytes read" do
      fs = VFS.Test.UnknownSize.new(%{"/a" => "12345", "/b" => "678"})

      assert {:error, %VFS.Error{kind: :einval}} = VFS.contents(fs, max_bytes: 7)
      assert {:ok, %{"/a" => "12345", "/b" => "678"}, _} = VFS.contents(fs, max_bytes: 8)
    end

    test "an endless supply of non-empty files is stopped by :max_files or by :max_bytes" do
      for fs <- [
            VFS.Test.InfiniteTree.new(),
            VFS.new() |> VFS.mount("/inf", VFS.Test.InfiniteTree.new())
          ],
          opts <- [[max_files: 5], [max_bytes: 500], [max_files: 0], [max_bytes: 0]] do
        assert {:ok, {:error, %VFS.Error{kind: :einval}}} =
                 within_one_second(fn -> VFS.contents(fs, opts) end),
               "contents/2 with #{inspect(opts)} did not terminate over an infinite tree"
      end
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: :max_entries bounds the traversal itself
  # ─────────────────────────────────────────────────────────────────────
  #
  # `:max_files` counts regular files and `:max_bytes` counts bytes
  # read, so neither sees a walk that only ever visits directories, and
  # `:max_bytes` never sees zero-byte files. `:max_entries` counts every
  # entry the walk yields; it is the one bound that stops any walk that
  # keeps yielding.
  describe ":max_entries bounds the traversal" do
    test "contents/2 returns :einval over every unbounded backend" do
      for fs <- unbounded_backends() do
        assert {:ok, {:error, %VFS.Error{kind: :einval, path: "/" <> _}}} =
                 within_one_second(fn -> VFS.contents(fs, max_entries: 30) end),
               "contents/2 did not terminate over #{inspect(fs)}"
      end
    end

    test "a tree of directories with no files is stopped only by :max_entries" do
      dirs = VFS.Test.DirsOnly.new()

      assert {:ok, {:error, %VFS.Error{kind: :einval, path: "/" <> _}}} =
               within_one_second(fn ->
                 VFS.contents(dirs, max_files: 1, max_bytes: 1, max_entries: 50)
               end)

      # Pinned, not desired: without :max_entries the other two bounds
      # never fire, because nothing they count ever appears.
      assert nil ==
               within(100, fn -> VFS.contents(dirs, max_files: 1, max_bytes: 1) end)
    end

    test "endless zero-byte files are stopped by :max_entries or :max_files, not :max_bytes" do
      empties = VFS.Test.EndlessEmptyFiles.new()

      for opts <- [[max_entries: 20], [max_files: 20]] do
        assert {:ok, {:error, %VFS.Error{kind: :einval, path: "/" <> _}}} =
                 within_one_second(fn -> VFS.contents(empties, opts) end)
      end

      assert nil == within(100, fn -> VFS.contents(empties, max_bytes: 10) end)
    end

    test "diff/3 returns :einval with an unbounded backend on either side" do
      mem = VFS.Memory.new(%{"/file" => "x"})

      for fs <- unbounded_backends(), {before, later} <- [{fs, mem}, {mem, fs}, {fs, fs}] do
        assert {:ok, {:error, %VFS.Error{kind: :einval, path: "/" <> _}}} =
                 within_one_second(fn -> VFS.diff(before, later, max_entries: 30) end),
               "diff/3 did not terminate over #{inspect(fs)}"
      end
    end

    test "known limitation: a walk that never yields is not stopped by any bound" do
      # The infinite subtree under /subdir is shadowed by the Memory
      # mount, so the mount table discards its entries one by one and
      # the walk runs on without yielding anything to count.
      # `VFS.walk(fs, "/") |> Enum.take(3)` hangs on the same input;
      # that is `walk/3`'s behaviour, documented on `contents/2`.
      fs =
        VFS.new()
        |> VFS.mount("/", VFS.Test.InfiniteTree.new())
        |> VFS.mount("/subdir", VFS.Memory.new())

      # "/subdir", "/" and "/file" are yielded; a fourth entry never is.
      assert {:ok, {:error, %VFS.Error{kind: :einval, path: "/file"}}} =
               within_one_second(fn -> VFS.contents(fs, max_entries: 2) end)

      assert nil ==
               within(100, fn -> VFS.contents(fs, max_entries: 3, max_files: 5, max_bytes: 100) end)

      assert nil == within(100, fn -> fs |> VFS.walk("/") |> Enum.take(3) end)
    end

    test "diff/3 lists both sides before reading, so :max_bytes alone does not stop it" do
      inf = VFS.Test.InfiniteTree.new()
      assert nil == within(100, fn -> VFS.diff(VFS.Memory.new(), inf, max_bytes: 10) end)

      assert {:ok, {:error, %VFS.Error{kind: :einval, path: "/" <> _}}} =
               within_one_second(fn ->
                 VFS.diff(VFS.Memory.new(), inf, max_bytes: 10, max_entries: 100)
               end)
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: diff/3 describes exactly the change from `before` to `later`
  # ─────────────────────────────────────────────────────────────────────
  #
  # `added` and `changed` carry the new contents, `removed` is a sorted
  # list. The defining law: applying a diff to `contents(before)` gives
  # `contents(later)`. The model diff pins the rest (nothing unchanged
  # is reported, nothing is reported under the wrong key).
  describe "diff/3" do
    property "diff(a, a) is empty" do
      check all spec <- any_backend_mount_table_spec(), max_runs: 100 do
        fs = build_any_backend_mount_table(spec)
        assert {:ok, %{added: %{}, changed: %{}, removed: []}, {_, _}} = VFS.diff(fs, fs)
      end
    end

    property "applying diff(a, b) to contents(a) yields contents(b), for any backend" do
      # Holds even when a backend's stat mis-reports sizes: `changed`
      # carries the new contents, so a spurious entry is still correct
      # to apply.
      check all spec_a <- any_backend_mount_table_spec(),
                spec_b <- any_backend_mount_table_spec(),
                max_runs: 200 do
        a = build_any_backend_mount_table(spec_a)
        b = build_any_backend_mount_table(spec_b)
        {:ok, before, _} = VFS.contents(a)
        {:ok, later, _} = VFS.contents(b)

        assert {:ok, diff, {_a, _b}} = VFS.diff(a, b)

        applied =
          before |> Map.drop(diff.removed) |> Map.merge(diff.added) |> Map.merge(diff.changed)

        assert applied == later
        assert diff.removed == Enum.sort(diff.removed)
        assert Enum.all?(diff.removed, &(is_map_key(before, &1) and not is_map_key(later, &1)))
        assert Map.keys(diff.added) -- Map.keys(before) == Map.keys(diff.added)
        assert Map.keys(diff.changed) -- Map.keys(before) == []
      end
    end

    property "diff(a, b) is exactly the model diff when stat sizes are accurate" do
      check all spec_a <- any_backend_mount_table_spec(@honest_backends),
                spec_b <- any_backend_mount_table_spec(@honest_backends),
                max_runs: 200 do
        a = build_any_backend_mount_table(spec_a)
        b = build_any_backend_mount_table(spec_b)

        assert {:ok, diff, _} = VFS.diff(a, b)
        assert diff == model_diff(model_contents(spec_a), model_contents(spec_b))
      end
    end

    test "sizes are trusted: a stat that mis-reports size makes an unchanged file `changed`" do
      # The documented price of not reading both sides. UnknownSize says
      # 0 bytes; Memory says 2. Same contents, different stat sizes.
      before = VFS.Test.UnknownSize.new(%{"/f" => "ab"})
      later = VFS.Memory.new(%{"/f" => "ab"})

      assert {:ok, %{added: %{}, changed: %{"/f" => "ab"}, removed: []}, _} =
               VFS.diff(before, later)
    end

    test "reports added, changed (new contents only) and removed; directories are not reported" do
      before = VFS.Memory.new(%{"/a.txt" => "1", "/old.txt" => "x", "/same" => "s", "/len" => "ab"})
      {:ok, before} = VFS.mkdir(before, "/gone-dir")

      later =
        VFS.Memory.new(%{"/a.txt" => "2", "/report.txt" => "ok", "/same" => "s", "/len" => "abc"})

      {:ok, later} = VFS.mkdir(later, "/new-dir")

      assert {:ok, diff, {^before, ^later}} = VFS.diff(before, later)

      assert diff == %{
               added: %{"/report.txt" => "ok"},
               changed: %{"/a.txt" => "2", "/len" => "abc"},
               removed: ["/old.txt"]
             }
    end

    test "different stat sizes mean changed without reading the old side" do
      # `before` cannot be read at all, so a read of it would fail the call.
      # (`strict: false` here and below: UnreadableDir also has a
      # directory it cannot list, and these tests are about reads.)
      before = VFS.Test.UnreadableDir.new()
      later = VFS.Memory.new(%{"/ok" => "now longer"})

      assert {:ok, %{changed: %{"/ok" => "now longer"}}, _} =
               VFS.diff(before, later, strict: false)
    end

    test "a removed file is never read" do
      before = VFS.Test.UnreadableDir.new()

      assert {:ok, %{added: %{}, changed: %{}, removed: ["/ok"]}, _} =
               VFS.diff(before, VFS.new(), strict: false)
    end

    test "an error reading either side fails the whole call with that error" do
      unreadable = VFS.Test.UnreadableDir.new()
      same_size = VFS.Memory.new(%{"/ok" => ""})

      # later side: every file of `later` is read
      assert {:error, %VFS.Error{kind: :enotsup, path: "/ok"}} =
               VFS.diff(VFS.new(), unreadable, strict: false)

      # before side: equal sizes force a read of the old file
      assert {:error, %VFS.Error{kind: :enotsup, path: "/ok"}} =
               VFS.diff(unreadable, same_size, strict: false)
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: a strict walk reports what it cannot list
  # ─────────────────────────────────────────────────────────────────────
  #
  # `walk/3` with `strict: true` yields `{:error, %VFS.Error{}}` in place
  # of each directory whose `readdir/2` fails and each entry whose
  # `stat/2` fails, and is otherwise the walk it would have been.
  # `contents/2` and `diff/3` walk strictly unless told `strict: false`,
  # so an unlistable directory fails the call instead of leaving a hole
  # in an answer that looks complete.
  describe "strict walk: a failed readdir or stat is reported, not skipped" do
    property "walk(strict: true) = the lenient walk plus one error per unlistable directory" do
      check all {files, denied} <- seed_with_denied_dirs(),
                placement <- placement(),
                max_runs: 200 do
        {fs, prefix} = place(VFS.Test.DeniedDir.new(VFS.Memory.new(files), denied), placement)

        {errors, entries} =
          fs
          |> VFS.walk("/", include_dirs: true, strict: true)
          |> Enum.split_with(&match?({:error, _}, &1))

        assert entries == fs |> VFS.walk("/", include_dirs: true) |> Enum.to_list()

        assert errors |> Enum.map(fn {:error, err} -> err.path end) |> Enum.sort() ==
                 denied |> reachable() |> Enum.map(&at(prefix, &1)) |> Enum.sort()

        # The error is the one `readdir/2` gives for that path: same
        # kind, same user-view path, same mount.
        for {:error, %VFS.Error{kind: :eacces} = err} <- errors do
          assert {:error, ^err} = VFS.readdir(fs, err.path)
        end
      end
    end

    property "contents/2 and diff/3 fail with the error of an unlistable directory, on either side" do
      check all {files, denied} <- seed_with_denied_dirs(),
                placement <- placement(),
                max_runs: 200 do
        clean = VFS.Memory.new(files)
        {fs, prefix} = place(VFS.Test.DeniedDir.new(clean, denied), placement)
        expected = denied |> reachable() |> Enum.map(&at(prefix, &1))

        for result <- [
              VFS.contents(fs),
              VFS.diff(fs, clean),
              VFS.diff(clean, fs),
              VFS.diff(fs, fs),
              VFS.contents(fs, strict: true)
            ] do
          assert {:error, %VFS.Error{kind: :eacces, path: path} = err} = result
          assert path in expected
          assert {:error, ^err} = VFS.readdir(fs, path)
        end
      end
    end

    property "a tree with nothing unlistable walks and reads the same, strict or not" do
      check all spec_a <- any_backend_mount_table_spec(),
                spec_b <- any_backend_mount_table_spec(),
                max_runs: 200 do
        a = build_any_backend_mount_table(spec_a)
        b = build_any_backend_mount_table(spec_b)

        assert a |> VFS.walk("/", include_dirs: true, strict: true) |> Enum.to_list() ==
                 a |> VFS.walk("/", include_dirs: true) |> Enum.to_list()

        assert {:ok, contents, _} = VFS.contents(a)
        assert {:ok, ^contents, _} = VFS.contents(a, strict: false)
        assert {:ok, diff, _} = VFS.diff(a, b)
        assert {:ok, ^diff, _} = VFS.diff(a, b, strict: false)
      end
    end

    property "a strict walk reports its root exactly when stat/2 of the root fails" do
      roots = ["/", "/a", "/a/sub", "/a/sub/q", "/a/nope", "/nope", "/x", "/x/y", "/x/y/z/q", "/p"]

      check all spec <- any_backend_mount_table_spec(),
                root <- member_of(roots),
                max_runs: 300 do
        fs = build_any_backend_mount_table(spec)
        walked = fs |> VFS.walk(root, include_dirs: true, strict: true) |> Enum.to_list()

        case VFS.stat(fs, root) do
          {:error, %VFS.Error{} = err} -> assert walked == [{:error, err}]
          {:ok, _stat, _fs} -> refute Enum.any?(walked, &match?({:error, _}, &1))
        end
      end
    end

    test "the root of a table with no mounts is an empty walk, not an error" do
      assert [] == VFS.new() |> VFS.walk("/", strict: true) |> Enum.to_list()
      assert {:ok, %{}, _} = VFS.contents(VFS.new())

      assert [{:error, %VFS.Error{kind: :enoent, path: "/nope", mount: nil}}] =
               VFS.new() |> VFS.walk("/nope", strict: true) |> Enum.to_list()
    end

    test "an entry whose stat/2 fails is reported, file or directory, bare and mounted" do
      mem = VFS.Memory.new(%{"/pub" => "p", "/secret/k" => "old"})

      for no_stat <- ["/secret/k", "/secret"],
          {fs, prefix} <- [
            place(VFS.Test.DeniedDir.new(mem, [], no_stat: [no_stat]), :bare),
            place(VFS.Test.DeniedDir.new(mem, [], no_stat: [no_stat]), {:mount, "/m"}),
            place(VFS.Test.DeniedDir.new(mem, [], no_stat: [no_stat]), :nested)
          ] do
        path = at(prefix, no_stat)
        assert {:error, %VFS.Error{kind: :eacces, path: ^path} = err} = VFS.stat(fs, path)

        assert {:error, ^err} = VFS.contents(fs)
        assert {:error, ^err} = VFS.diff(fs, mem)
        assert {:error, ^err} = VFS.diff(mem, fs)

        assert [{:error, ^err}] =
                 fs |> VFS.walk("/", strict: true) |> Enum.filter(&match?({:error, _}, &1))

        # Lenient, the entry is skipped as before.
        refute fs |> VFS.walk("/") |> Enum.any?(&(elem(&1, 0) == path))
      end
    end

    test "an error under a path another mount covers is dropped with the entries it hides" do
      root = VFS.Test.DeniedDir.new(VFS.Memory.new(%{"/pub" => "p", "/a/old" => "x"}), ["/a"])
      fs = VFS.new() |> VFS.mount("/", root) |> VFS.mount("/a", VFS.Memory.new(%{"/new" => "n"}))

      assert {:ok, %{"/pub" => "p", "/a/new" => "n"}, _} = VFS.contents(fs)
    end

    test "an unlistable backend directory above a mount is still reported" do
      root = VFS.Test.DeniedDir.new(VFS.Memory.new(%{"/x/f" => "1"}), ["/x"])
      fs = VFS.new() |> VFS.mount("/", root) |> VFS.mount("/x/y", VFS.Memory.new(%{"/g" => "2"}))

      assert {:error, %VFS.Error{kind: :eacces, path: "/x", mount: "/"} = err} =
               VFS.readdir(fs, "/x")

      assert {:error, ^err} = VFS.contents(fs)
    end

    test "an error with no path from a backend's own walk keeps its kind and gains the mount" do
      canned = VFS.Test.CannedWalk.new(VFS.Memory.new(), [{:error, VFS.Error.new(:eio)}])

      assert {:error, %VFS.Error{kind: :eio, path: nil, mount: nil}} = VFS.contents(canned)

      assert {:error, %VFS.Error{kind: :eio, path: nil, mount: "/m"}} =
               VFS.contents(VFS.mount(VFS.new(), "/m", canned))
    end
  end

  describe "a backend that breaks the error contract" do
    test "a reason that is not a %VFS.Error{} is :eio at the path, not another exception" do
      mem = VFS.Memory.new(%{"/pub" => "p", "/d/k" => "v"})

      for {script, path} <- [
            {[stat: %{"/pub" => {:error, :enoent}}], "/pub"},
            {[readdir: %{"/d" => {:error, "secret backend detail"}}], "/d"},
            {[stat: %{"/" => {:error, {:some, "secret backend detail"}}}], "/"}
          ] do
        bad = VFS.Test.Scripted.new(mem, script)

        assert {:error, %VFS.Error{kind: :eio, path: ^path} = err} = VFS.contents(bad)
        refute Exception.message(err) =~ "secret"
        assert {:error, ^err} = VFS.diff(mem, bad)
        assert {:ok, _, _} = VFS.contents(bad, strict: false)

        fs = VFS.mount(VFS.new(), "/m", bad)
        at = VFS.Path.join("/m", String.trim_leading(path, "/"))
        assert {:error, %VFS.Error{kind: :eio, path: ^at, mount: "/m"}} = VFS.contents(fs)
      end
    end

    test "the same through nested tables: nothing raises, and the backend's term is not printed" do
      boom = {:error, {:boom, "SECRET"}}
      mem = VFS.Memory.new(%{"/x/f" => "1", "/pub" => "p"})
      sub = VFS.Memory.new(%{"/g" => "2"})

      for script <- [[readdir: %{"/x" => boom}], [stat: %{"/pub" => boom}]] do
        inner =
          VFS.new() |> VFS.mount("/", VFS.Test.Scripted.new(mem, script)) |> VFS.mount("/x/y", sub)

        outer = VFS.new() |> VFS.mount("/o", inner) |> VFS.mount("/o/x/q", sub)

        lenient = outer |> VFS.walk("/") |> Enum.map(&elem(&1, 0))
        assert "/o/x/y/g" in lenient and "/o/x/q/g" in lenient

        assert [{:error, %VFS.Error{kind: :eio, mount: "/o"} = err}] =
                 outer |> VFS.walk("/", strict: true) |> Enum.filter(&match?({:error, _}, &1))

        assert err.path in ["/o/x", "/o/pub"]
        refute inspect(err) =~ "SECRET"
        assert {:error, ^err} = VFS.contents(outer)
        assert {:ok, _, _} = VFS.contents(outer, strict: false)
      end
    end
  end

  describe "an empty mount table, wherever it is mounted, is an empty walk" do
    test "strict or not, at its own root and from above" do
      nested = VFS.mount(VFS.new(), "/m", VFS.new())
      twice = VFS.mount(VFS.new(), "/a", nested)

      for {fs, roots} <- [{VFS.new(), ["/"]}, {nested, ["/", "/m"]}, {twice, ["/", "/a", "/a/m"]}],
          root <- roots,
          opts <- [[], [strict: true], [strict: true, include_dirs: true]] do
        assert [] == fs |> VFS.walk(root, opts) |> Enum.to_list()
      end

      assert {:ok, %{}, _} = VFS.contents(nested)
      assert {:ok, %{added: %{}, changed: %{}, removed: []}, _} = VFS.diff(nested, twice)

      # stat/2 says the root of an empty table does not exist; the walk
      # does not report it. This is the one root it does not.
      assert {:error, %VFS.Error{kind: :enoent}} = VFS.stat(nested, "/m")

      # A path that is not the empty table's root is reported as usual.
      assert [{:error, %VFS.Error{kind: :enoent, path: "/m/nope"}}] =
               nested |> VFS.walk("/m/nope", strict: true) |> Enum.to_list()
    end
  end

  # The strict option must not change what a walk without it does. The
  # reference below is the mount table's walk as it was before the
  # option existed, written out again from stat/2 and readdir/2: every
  # mount at or below the root in table order, each walked depth-first,
  # an entry dropped when another mount owns its path or when it is a
  # non-directory at a path with a mount below it.
  describe "without strict: true a walk is what it was before the option" do
    property "same elements, same order, same backend calls in the same order, healthy or failing" do
      check all {fs, _faults, _mountpoints} <- spied_table(),
                root <-
                  member_of(["/", "/o", "/x", "/a", "/a/sub", "/x/y", "/o/x", "/t/u", "/nope"]),
                opts <- walk_shape_opts(),
                max_runs: 300 do
        _ = drain_calls()
        expected = before_strict_walk(fs, root, opts)
        expected_calls = drain_calls()

        assert expected == fs |> VFS.walk(root, opts) |> Enum.to_list()
        calls = drain_calls()
        # The same calls, each the same number of times. (Their order
        # differs from the eager reference only in that a walk opens
        # every mount's root before it enumerates the first.)
        assert Enum.sort(expected_calls) == Enum.sort(calls)

        assert expected == fs |> VFS.walk(root, [{:strict, false} | opts]) |> Enum.to_list()
        assert calls == drain_calls()

        # `strict: nil` is lenient for the protocol; the helper rejects it.
        assert expected == fs |> VFS.Mountable.walk(root, opts ++ [strict: nil]) |> Enum.to_list()
        assert calls == drain_calls()

        # Strict adds error elements and nothing else: the entries, their
        # order and the calls, in order, are still the same.
        strict = fs |> VFS.walk(root, [{:strict, true} | opts]) |> Enum.to_list()
        assert expected == Enum.reject(strict, &match?({:error, %VFS.Error{}}, &1))
        assert calls == drain_calls()

        # Laziness: taking the first entry makes a prefix of those calls.
        _ = fs |> VFS.walk(root, opts) |> Enum.take(1)
        assert List.starts_with?(calls, drain_calls())
      end
    end

    property "contents/2 and diff/3 with strict: false are that walk, read" do
      check all {fs, _faults, _mountpoints} <- spied_table(), max_runs: 200 do
        files =
          for {path, %VFS.Stat{type: :regular}} <- before_strict_walk(fs, "/", []), do: path

        reads = Map.new(files, &{&1, VFS.read_file(fs, &1)})

        if Enum.all?(reads, &match?({_, {:ok, _, _}}, &1)) do
          expected = Map.new(reads, fn {path, {:ok, bin, _}} -> {path, bin} end)
          assert {:ok, ^expected, _} = VFS.contents(fs, strict: false)

          assert {:ok, %{added: %{}, changed: %{}, removed: []}, _} =
                   VFS.diff(fs, fs, strict: false)

          assert {:ok, %{added: ^expected, changed: %{}, removed: []}, _} =
                   VFS.diff(VFS.Memory.new(), fs, strict: false)
        else
          assert {:error, %VFS.Error{} = err} = VFS.contents(fs, strict: false)
          assert {:error, err} in Map.values(reads)
        end

        _ = drain_calls()
      end
    end

    property "where no mount is related to the root, opts are not read: any term is an empty walk" do
      nested = VFS.mount(VFS.new(), "/m", VFS.new())
      elsewhere = VFS.mount(VFS.new(), "/a", VFS.Memory.new(%{"/f" => "1"}))

      check all opts <-
                  one_of([
                    term(),
                    member_of([
                      %{},
                      nil,
                      :strict,
                      "x",
                      [{:max_depth, 1} | :tail],
                      [:strict],
                      [1, 2]
                    ]),
                    member_of([[strict: false], [strict: true], [max_depth: 1, strict: 1]])
                  ]),
                {fs, root} <-
                  member_of([{VFS.new(), "/"}, {nested, "/"}, {nested, "/m"}, {elsewhere, "/b"}]) do
        strict? =
          is_list(opts) and not List.improper?(opts) and
            match?({:strict, v} when v not in [false, nil], List.keyfind(opts, :strict, 0))

        if strict? and root == "/b" do
          assert [{:error, %VFS.Error{kind: :enoent, path: "/b"}}] =
                   fs |> VFS.Mountable.walk(root, opts) |> Enum.to_list()
        else
          assert [] == fs |> VFS.Mountable.walk(root, opts) |> Enum.to_list()
        end
      end
    end

    test "contents/2 and diff/3 with strict: false skip an error element a backend's own walk yields unasked" do
      mem = VFS.Memory.new(%{"/pub" => "p"})
      {:ok, stat, _} = VFS.stat(mem, "/pub")

      unasked =
        VFS.Test.CannedWalk.new(mem, [{:error, VFS.Error.new(:eio, path: "/gone")}, {"/pub", stat}])

      for fs <- [unasked, VFS.mount(VFS.new(), "/", unasked)] do
        assert {:ok, %{"/pub" => "p"}, _} = VFS.contents(fs, strict: false)
        assert {:ok, %{added: %{}, changed: %{}, removed: []}, _} = VFS.diff(fs, fs, strict: false)
        assert {:error, %VFS.Error{kind: :eio, path: "/gone"}} = VFS.contents(fs)
      end
    end

    test "the walk's telemetry is unchanged: entries are the elements, opts are the caller's" do
      fs =
        VFS.new()
        |> VFS.mount(
          "/",
          VFS.Test.DeniedDir.new(VFS.Memory.new(%{"/a" => "1", "/s/k" => "2"}), ["/s"])
        )
        |> VFS.mount("/m", VFS.Memory.new(%{"/b" => "3"}))

      ref = make_ref()
      me = self()

      :telemetry.attach_many(
        {__MODULE__, ref},
        [[:vfs, :walk, :start], [:vfs, :walk, :stop]],
        fn event, measurements, metadata, _ -> send(me, {ref, event, measurements, metadata}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach({__MODULE__, ref}) end)

      assert [{"/m/b", _}, {"/a", _}] = fs |> VFS.walk("/", max_depth: 3) |> Enum.to_list()

      assert_received {^ref, [:vfs, :walk, :start], _,
                       %{root: "/", impl: VFS, opts: [max_depth: 3]} = start}

      assert_received {^ref, [:vfs, :walk, :stop], %{entries: 2, duration: _}, stop}
      refute is_map_key(start, :error) or is_map_key(stop, :error)
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: walk/3 checks its options when it is called (issue #24)
  # ─────────────────────────────────────────────────────────────────────
  #
  # `VFS.walk/3` documents three options. Options come from tool calls
  # and config, and a walk that ignores what it does not recognise turns
  # `stric: true` into a lenient walk: the caller asked for errors and
  # silently gets none. A walk has no error tuple to return, so a bad
  # option is an `ArgumentError`, raised by the call, not by the
  # enumeration some time later.
  describe "walk/3 checks its options when it is called" do
    property "any term as options: ArgumentError from the call, or a walk that enumerates" do
      plain = VFS.Memory.new(%{"/a" => "1", "/d/b" => "2", "/d/e/c" => "3"})
      table = VFS.mount(VFS.new(), "/m", plain)

      check all opts <- one_of([term(), malformed_walk_opts(), well_formed_walk_opts()]),
                fs <- member_of([plain, table, VFS.new()]),
                root <- member_of(["/", "/d", "/m", "/nope"]),
                max_runs: 500 do
        if valid_walk_opts?(opts) do
          assert is_list(fs |> VFS.walk(root, opts) |> Enum.to_list())
        else
          error = assert_raise ArgumentError, fn -> VFS.walk(fs, root, opts) end
          assert error.message =~ "VFS.walk/3"
        end
      end
    end

    property "a well-formed option list never raises, and is the walk the options ask for" do
      fs = VFS.Test.DeniedDir.new(VFS.Memory.new(%{"/a" => "1", "/d/b" => "2"}), ["/d"])

      check all opts <- well_formed_walk_opts() do
        walked = fs |> VFS.walk("/", opts) |> Enum.to_list()
        assert walked == fs |> VFS.Mountable.walk("/", opts) |> Enum.to_list()

        assert Enum.any?(walked, &match?({:error, %VFS.Error{}}, &1)) ==
                 (Keyword.get(opts, :strict, false) and
                    Keyword.get(opts, :max_depth, :infinity) not in [0, 1])
      end
    end

    property "an option it does not take is named, never ignored: a typo'd :strict is not a lenient walk" do
      fs = VFS.Test.DeniedDir.new(VFS.Memory.new(%{"/a" => "1", "/d/b" => "2"}), ["/d"])

      check all key <-
                  one_of([
                    member_of([:stric, :strict?, :Strict, :max_dept, :include_dir, :recursive]),
                    atom(:alphanumeric)
                  ]),
                key not in [:max_depth, :include_dirs, :strict],
                good <- well_formed_walk_opts(),
                opts <- member_of([[{key, true} | good], good ++ [{key, true}]]) do
        error = assert_raise ArgumentError, fn -> VFS.walk(fs, "/", opts) end
        assert error.message =~ "VFS.walk/3"
        assert error.message =~ inspect(key)
      end
    end

    property "a known option with a value of the wrong type names the option and does not print the value" do
      fs = VFS.Memory.new(%{"/a" => "1"})

      bad_value = fn
        :max_depth ->
          one_of([
            integer(-100..-1),
            float(),
            binary(min_length: 1),
            boolean(),
            constant(nil),
            constant(:inifinity),
            constant([1])
          ])

        _boolean_option ->
          one_of([
            integer(),
            binary(min_length: 1),
            constant(nil),
            member_of([:yes, :no, :infinity]),
            constant([]),
            constant(%{})
          ])
      end

      check all key <- member_of([:max_depth, :include_dirs, :strict]),
                value <- bad_value.(key),
                good <- well_formed_walk_opts(),
                # After a valid pair for the same key too: the first one
                # counts, and the bad one must not hide behind it.
                opts <- member_of([[{key, value} | good], good ++ [{key, value}]]) do
        error = assert_raise ArgumentError, fn -> VFS.walk(fs, "/", opts) end
        assert error.message =~ "VFS.walk/3"
        assert error.message =~ inspect(key)

        if is_binary(value) and byte_size(value) > 3 do
          refute error.message =~ value
        end
      end
    end

    # The message gives the shape of what was passed. Options come from
    # tool calls and config, and a value may be a credential in any
    # shape: nothing of it is printed, whatever its type. (An unknown
    # *key* is printed, capped, so that a typo is named.)
    property "no part of a bad value or of options that are not a keyword list is printed" do
      fs = VFS.Memory.new(%{"/a" => "1"})

      secrets = [
        :tok_SECRET_8841,
        "tok_SECRET_8841",
        ~c"tok_SECRET_8841",
        %{tok_SECRET_8841: 1},
        %{"tok_SECRET_8841" => "tok_SECRET_8841"},
        %{1 => :tok_SECRET_8841},
        [tok_SECRET_8841: 1],
        [:tok_SECRET_8841],
        {:tok_SECRET_8841, "tok_SECRET_8841"},
        8_841_884_188_418_841,
        -8_841_884_188_418_841,
        8841.8841
      ]

      not_keyword = [
        [{"strict", :tok_SECRET_8841}],
        [{:strict, true} | :tok_SECRET_8841],
        [{:strict, true}, "tok_SECRET_8841"],
        [{:strict, true, :tok_SECRET_8841}]
      ]

      check all key <- member_of([:max_depth, :include_dirs, :strict]),
                secret <- member_of(secrets),
                # A large non-negative integer is a valid depth.
                not (key == :max_depth and is_integer(secret) and secret >= 0),
                good <- well_formed_walk_opts(),
                opts <-
                  member_of(
                    [[{key, secret} | good], good ++ [{key, secret}]] ++
                      not_keyword ++ (secrets -- [[tok_SECRET_8841: 1]])
                  ) do
        error = assert_raise ArgumentError, fn -> VFS.walk(fs, "/", opts) end
        assert error.message =~ "VFS.walk/3"
        refute error.message =~ "SECRET"
        refute error.message =~ "8841"
      end
    end

    test "the three reports of issue #24" do
      fs = VFS.Test.DeniedDir.new(VFS.Memory.new(%{"/a" => "1", "/d/b" => "2"}), ["/d"])

      for {opts, said} <- [
            {[stric: true], ":stric"},
            {[{"strict", true}], "keyword list"},
            {%{strict: true}, "keyword list"},
            {[max_depth: 1.0], ":max_depth"},
            {[strict: 1], ":strict"},
            {[strict: nil], ":strict"},
            {[include_dirs: "true"], ":include_dirs"},
            {[{:strict, true} | :tail], "keyword list"},
            {nil, "keyword list"}
          ] do
        error = assert_raise ArgumentError, fn -> VFS.walk(fs, "/", opts) end
        assert error.message =~ "VFS.walk/3"
        assert error.message =~ said
      end

      assert %ArgumentError{message: message} =
               catch_error(VFS.walk(fs, "/", strict: "a secret token"))

      assert message ==
               "VFS.walk/3 option :strict expects a boolean, got: a binary of byte_size 14"
    end

    test "a key given twice: every pair is checked, and the first one counts" do
      fs = VFS.Test.DeniedDir.new(VFS.Memory.new(%{"/a" => "1", "/d/b" => "2"}), ["/d"])

      assert [{"/a", _}, {:error, %VFS.Error{kind: :eacces}}] =
               fs |> VFS.walk("/", strict: true, strict: false) |> Enum.to_list()

      assert [{"/a", _}] = fs |> VFS.walk("/", strict: false, strict: true) |> Enum.to_list()
    end

    test "nothing is walked and no telemetry is emitted for a call that raises" do
      fs = VFS.Test.Scripted.new(VFS.Memory.new(%{"/a" => "1"}), spy: self())
      ref = make_ref()
      me = self()

      :telemetry.attach_many(
        {__MODULE__, ref},
        [[:vfs, :walk, :start], [:vfs, :walk, :stop], [:vfs, :walk, :exception]],
        fn event, _measurements, _metadata, _ -> send(me, {ref, event}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach({__MODULE__, ref}) end)

      for opts <- [[stric: true], %{strict: true}, [max_depth: 1.0]] do
        assert_raise ArgumentError, fn -> VFS.walk(fs, "/", opts) end
      end

      refute_received {^ref, _event}
      refute_received {:called, _op, _path}
    end

    test "contents/2 and diff/3 still answer :einval for their own bad options" do
      fs = VFS.Memory.new(%{"/a" => "1"})

      for opts <- [[stric: true], %{strict: true}, [strict: 1], [max_depth: 1]] do
        assert {:error, %VFS.Error{kind: :einval, path: nil}} = VFS.contents(fs, opts)
        assert {:error, %VFS.Error{kind: :einval, path: nil}} = VFS.diff(fs, fs, opts)
      end
    end
  end

  describe "strict contents/2 is complete where no backend fault sits at a directory with a mount below it" do
    property "it is every file recursive readdir/2 + stat/2 reach, or an error" do
      check all {fs, faults, mountpoints} <- spied_table(),
                Enum.all?(faults, &(not above_a_mount?(&1, mountpoints))),
                max_runs: 400 do
        {files, errors} = reference_walk(fs, "/")

        walked = fs |> VFS.walk("/", strict: true, include_dirs: true) |> Enum.to_list()
        walk_errors = for {:error, err} <- walked, do: err
        walk_files = for {path, %VFS.Stat{type: type}} <- walked, type != :directory, do: path

        paths = for {path, %VFS.Stat{}} <- walked, do: path
        assert paths == Enum.uniq(paths)

        # Every error is the one stat/2 or readdir/2 gives for its path.
        for err <- walk_errors do
          assert {:error, err} in [reference_stat(fs, err.path), reference_readdir(fs, err.path)]
        end

        assert errors -- walk_errors == []
        assert Enum.sort(walk_files) == Enum.sort(files) or walk_errors != []

        reads = Enum.map(files, &{&1, VFS.read_file(fs, &1)})
        # A stat/2 that calls a directory a regular file makes a "file"
        # that cannot be read; contents/2 may meet it before the walk
        # meets what it cannot list.
        unreadable = for {_, {:error, err}} <- reads, do: err

        case VFS.contents(fs) do
          {:ok, contents, _} ->
            assert walk_errors == [] and unreadable == []
            assert contents == Map.new(reads, fn {path, {:ok, bin, _}} -> {path, bin} end)
            assert {:ok, %{added: %{}, changed: %{}, removed: []}, _} = VFS.diff(fs, fs)

          {:error, %VFS.Error{} = err} ->
            assert err in walk_errors or err in unreadable
            assert {:error, %VFS.Error{} = err} = VFS.diff(fs, fs)
            assert err in walk_errors or err in unreadable
        end

        _ = drain_calls()
      end
    end

    test "the generator reaches the complete branch, failing tables and nested tables often" do
      sample = spied_table() |> Enum.take(400)

      kept =
        Enum.reject(sample, fn {_, faults, mps} -> Enum.any?(faults, &above_a_mount?(&1, mps)) end)

      clean = Enum.count(kept, fn {fs, _, _} -> match?({_, []}, reference_walk(fs, "/")) end)
      failing = length(kept) - clean

      nested =
        Enum.count(kept, fn {%VFS{mounts: m}, _, _} -> Enum.any?(m, &match?({_, %VFS{}}, &1)) end)

      _ = drain_calls()

      assert length(kept) >= 300
      assert clean >= 120, "only #{clean} of #{length(kept)} tables had nothing unlisted"
      assert failing >= 40, "only #{failing} of #{length(kept)} tables had something unlisted"
      assert nested >= 60, "only #{nested} of #{length(kept)} tables were nested"
    end

    test "a bare backend: the same, with no table in the way" do
      mem = VFS.Memory.new(%{"/pub" => "p", "/d/k" => "v", "/d/e/f" => "w"})
      assert {:ok, %{"/pub" => "p", "/d/k" => "v", "/d/e/f" => "w"}, _} = VFS.contents(mem)

      for {script, kind, path} <- [
            {[stat: %{"/d/e" => {:error, VFS.Error.new(:eacces, path: "/d/e")}}], :eacces, "/d/e"},
            {[readdir: %{"/d" => {:error, VFS.Error.new(:eio, path: "/d")}}], :eio, "/d"},
            {[stat: %{"/" => {:error, VFS.Error.new(:enoent, path: "/")}}], :enoent, "/"}
          ] do
        assert {:error, %VFS.Error{kind: ^kind, path: ^path}} =
                 VFS.contents(VFS.Test.Scripted.new(mem, script))
      end
    end
  end

  # A mount table walks each mount with the backend's own walk, which
  # goes by the backend's stat/2. At a path with a mount below it the
  # table's stat/2 and readdir/2 answer for the table instead, so the
  # two can disagree, and files that readdir/2 lists and read_file/2
  # reads are absent from a strict walk with no error. Stated on
  # walk/3, contents/2 and diff/3. Closing these means changing how a
  # table walks, which is a separate piece of work.
  describe "known limitation: under a directory with a mount below it, strict is not complete" do
    setup do
      %{mem: VFS.Memory.new(%{"/x/f" => "1", "/pub" => "p"}), sub: VFS.Memory.new(%{"/g" => "2"})}
    end

    for kind <- [:enoent, :enotdir] do
      @tag :known_limitation
      test "the backend's stat of it is #{inspect(kind)}: its files are missing, no error", ctx do
        gone = {:error, VFS.Error.new(unquote(kind), path: "/x")}
        root = VFS.Test.Scripted.new(ctx.mem, stat: %{"/x" => gone})
        fs = VFS.new() |> VFS.mount("/", root) |> VFS.mount("/x/y", ctx.sub)

        assert {:ok, %VFS.Stat{type: :directory}, _} = VFS.stat(fs, "/x")
        assert {:ok, ["f", "y"], _} = VFS.readdir(fs, "/x")
        assert {:ok, "1", _} = VFS.read_file(fs, "/x/f")

        assert {:ok, contents, _} = VFS.contents(fs)
        assert contents == %{"/pub" => "p", "/x/y/g" => "2"}
        assert [] == fs |> VFS.walk("/", strict: true) |> Enum.filter(&match?({:error, _}, &1))
      end
    end

    @tag :known_limitation
    test "the backend's stat of it says regular file: its files are missing, no error", ctx do
      root = VFS.Test.Scripted.new(ctx.mem, stat: %{"/x" => :regular})
      fs = VFS.new() |> VFS.mount("/", root) |> VFS.mount("/x/y", ctx.sub)

      assert {:ok, %VFS.Stat{type: :directory}, _} = VFS.stat(fs, "/x")
      assert {:ok, ["f", "y"], _} = VFS.readdir(fs, "/x")
      assert {:ok, "1", _} = VFS.read_file(fs, "/x/f")

      assert {:ok, contents, _} = VFS.contents(fs)
      assert contents == %{"/pub" => "p", "/x/y/g" => "2"}

      changed =
        VFS.Test.Scripted.new(VFS.Memory.new(%{"/x/f" => "9", "/pub" => "p"}),
          stat: %{"/x" => :regular}
        )

      later = VFS.new() |> VFS.mount("/", changed) |> VFS.mount("/x/y", ctx.sub)
      assert {:ok, %{added: %{}, changed: %{}, removed: []}, _} = VFS.diff(fs, later)
    end

    @tag :known_limitation
    test "the listing above leaves it out: its files are missing, no error", ctx do
      root = VFS.Test.Scripted.new(ctx.mem, readdir: %{"/" => {:names, ["pub"]}})
      fs = VFS.new() |> VFS.mount("/", root) |> VFS.mount("/x/y", ctx.sub)

      assert {:ok, ["pub", "x"], _} = VFS.readdir(fs, "/")
      assert {:ok, ["f", "y"], _} = VFS.readdir(fs, "/x")
      assert {:ok, "1", _} = VFS.read_file(fs, "/x/f")

      assert {:ok, contents, _} = VFS.contents(fs)
      assert contents == %{"/pub" => "p", "/x/y/g" => "2"}
    end

    @tag :known_limitation
    test "the backend's stat of it fails another way: an error, although stat/2 through the table succeeds",
         ctx do
      denied = {:error, VFS.Error.new(:eacces, path: "/x")}
      root = VFS.Test.Scripted.new(ctx.mem, stat: %{"/x" => denied})
      fs = VFS.new() |> VFS.mount("/", root) |> VFS.mount("/x/y", ctx.sub)

      assert {:ok, %VFS.Stat{type: :directory}, _} = VFS.stat(fs, "/x")
      assert {:ok, ["f", "y"], _} = VFS.readdir(fs, "/x")

      # Not a silent gap: the call fails. But the error is not one that
      # stat/2 or readdir/2 through the table returns for /x.
      assert {:error, %VFS.Error{kind: :eacces, path: "/x", mount: "/"}} = VFS.contents(fs)
      assert {:ok, %{"/pub" => "p", "/x/y/g" => "2"}, _} = VFS.contents(fs, strict: false)
    end

    @tag :known_limitation
    test "a backend that hides a file from its own listings hides it unmounted too", ctx do
      gone = {:error, VFS.Error.new(:enoent, path: "/x")}
      hidden = VFS.Test.Scripted.new(ctx.mem, stat: %{"/x" => gone}, readdir: %{"/x" => gone})

      assert {:ok, "1", _} = VFS.read_file(hidden, "/x/f")
      assert {:error, %VFS.Error{kind: :enoent, path: "/x"}} = VFS.contents(hidden)

      unnamed = VFS.Test.Scripted.new(ctx.mem, readdir: %{"/" => {:names, ["pub"]}})
      assert {:ok, "1", _} = VFS.read_file(unnamed, "/x/f")
      assert {:ok, contents, _} = VFS.contents(unnamed)
      assert contents == %{"/pub" => "p"}
    end
  end

  # `strict: false` is the walk `contents/2` and `diff/3` did before
  # they were strict: the answers below are wrong, and the caller asked
  # for them.
  describe "strict: false — an unlistable directory is skipped, not reported" do
    setup do
      before = VFS.Memory.new(%{"/pub" => "p", "/secret/k" => "old"})
      later = VFS.Memory.new(%{"/pub" => "p", "/secret/k" => "new", "/secret/planted" => "!"})
      {:ok, before: before, later: later}
    end

    test "contents/2 omits the files under it and still succeeds", %{later: later} do
      denied = VFS.Test.DeniedDir.new(later, ["/secret"])
      assert {:ok, %{"/pub" => "p"} = contents, _} = VFS.contents(denied, strict: false)
      assert map_size(contents) == 1
      # The files are there and readable by name.
      assert {:ok, "new", _} = VFS.read_file(denied, "/secret/k")

      assert {:error, %VFS.Error{kind: :eacces, path: "/secret"}} = VFS.contents(denied)
    end

    test "diff/3: denied on the later side, its files read as removed", %{
      before: before,
      later: later
    } do
      denied = VFS.Test.DeniedDir.new(later, ["/secret"])

      assert {:ok, %{added: %{}, changed: %{}, removed: ["/secret/k"]}, _} =
               VFS.diff(before, denied, strict: false)

      assert {:error, %VFS.Error{kind: :eacces, path: "/secret"}} = VFS.diff(before, denied)
    end

    test "diff/3: denied on both sides, a change and an addition are not seen at all", %{
      before: before,
      later: later
    } do
      sides = {
        VFS.Test.DeniedDir.new(before, ["/secret"]),
        VFS.Test.DeniedDir.new(later, ["/secret"])
      }

      assert {:ok, %{added: %{}, changed: %{}, removed: []}, _} =
               VFS.diff(elem(sides, 0), elem(sides, 1), strict: false)

      assert {:error, %VFS.Error{kind: :eacces, path: "/secret"}} =
               VFS.diff(elem(sides, 0), elem(sides, 1))
    end

    test "walk/3 is lenient unless asked: no error elements by default", %{later: later} do
      denied = VFS.Test.DeniedDir.new(later, ["/secret"])

      for opts <- [[], [strict: false]] do
        assert [{"/pub", %VFS.Stat{}}] = denied |> VFS.walk("/", opts) |> Enum.to_list()
      end
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # KNOWN LIMITATION (pinned): a native walk that ignores `strict: true`
  # ─────────────────────────────────────────────────────────────────────
  #
  # `strict: true` is an option to `walk/3`, and a backend with its own
  # `walk/3` has to honour it. One that does not is lenient, and nothing
  # at run time says so: `contents/2` succeeds with a hole in it. The
  # conformance suite is where such a backend is caught (see "strict:
  # true reports a root that does not exist").
  describe "known limitation: a native walk/3 that ignores strict: true is not detected" do
    @tag :known_limitation
    test "contents/2 succeeds without the files the native walk left out" do
      denied =
        VFS.Test.DeniedDir.new(VFS.Memory.new(%{"/pub" => "p", "/secret/k" => "v"}), ["/secret"])

      lenient = denied |> VFS.Mountable.walk("/", include_dirs: true) |> Enum.to_list()
      native = VFS.Test.CannedWalk.new(denied, lenient)

      assert {:ok, %{"/pub" => "p"} = contents, _} = VFS.contents(native)
      assert map_size(contents) == 1
    end
  end

  describe "diff/3 bounds" do
    test "diff(fs, fs) reads every file twice, and both reads count against :max_bytes" do
      m = VFS.Memory.new(%{"/p" => "x"})
      assert {:error, %VFS.Error{kind: :einval, path: "/p"}} = VFS.diff(m, m, max_bytes: 1)
      assert {:ok, %{added: %{}, changed: %{}, removed: []}, _} = VFS.diff(m, m, max_bytes: 2)
    end

    property ":max_bytes is exact across both sides: one under fails, the total and one over pass" do
      check all files <- shadowable_file_seed(),
                edits <- list_of(member_of([:keep, :same_size, :grow, :remove]), length: 8),
                added <- member_of([%{}, %{"/new" => "nn"}]),
                backend_a <- member_of(@honest_backends),
                backend_b <- member_of(@honest_backends),
                max_runs: 200 do
        later_files =
          files
          |> Enum.zip(edits)
          |> Enum.flat_map(fn
            {{path, bin}, :keep} -> [{path, bin}]
            {{path, bin}, :same_size} -> [{path, String.duplicate("z", byte_size(bin))}]
            {{path, bin}, :grow} -> [{path, bin <> "+"}]
            {_, :remove} -> []
          end)
          |> Map.new()
          |> Map.merge(added)

        before = build_backend(backend_a, files)
        later = build_backend(backend_b, later_files)

        # Every byte of `later`, plus `before`'s copy of each file that
        # kept its size (kept or edited in place).
        total =
          total_bytes(later_files) +
            total_bytes(
              Map.filter(files, fn {path, bin} ->
                is_map_key(later_files, path) and byte_size(later_files[path]) == byte_size(bin)
              end)
            )

        expected = model_diff(files, later_files)

        assert {:ok, ^expected, _} = VFS.diff(before, later, max_bytes: total)
        assert {:ok, ^expected, _} = VFS.diff(before, later, max_bytes: total + 1)

        if total > 0 do
          assert {:error, %VFS.Error{kind: :einval}} =
                   VFS.diff(before, later, max_bytes: total - 1)
        end
      end
    end

    property "succeeds iff both sides fit :max_entries and :max_files, and the bytes read fit :max_bytes" do
      check all spec_a <- any_backend_mount_table_spec(@honest_backends),
                spec_b <- any_backend_mount_table_spec(@honest_backends),
                max_entries <- one_of([constant(:infinity), integer(0..25)]),
                max_files <- one_of([constant(:infinity), integer(0..12)]),
                max_bytes <- one_of([constant(:infinity), integer(0..60)]),
                max_runs: 300 do
        a = build_any_backend_mount_table(spec_a)
        b = build_any_backend_mount_table(spec_b)
        before = model_contents(spec_a)
        later = model_contents(spec_b)

        # Every file of `later` is read; a file of `before` is read only
        # when `later` has the same path at the same stat size.
        bytes_read =
          total_bytes(later) +
            (before
             |> Map.take(Map.keys(later))
             |> Enum.filter(fn {path, _} -> stat_size(a, path) == stat_size(b, path) end)
             |> Map.new()
             |> total_bytes())

        opts = [max_entries: max_entries, max_files: max_files, max_bytes: max_bytes]

        fits? =
          within?(entry_count(a), max_entries) and within?(entry_count(b), max_entries) and
            within?(map_size(before), max_files) and within?(map_size(later), max_files) and
            within?(bytes_read, max_bytes)

        case VFS.diff(a, b, opts) do
          {:ok, diff, _} ->
            assert fits?, "bounds #{inspect(opts)} were ignored"
            assert diff == model_diff(before, later)

          {:error, %VFS.Error{kind: :einval, path: path}} ->
            refute fits?, "bounds #{inspect(opts)} fired early"
            assert is_binary(path)
        end
      end
    end

    test "an unbounded backend on either side terminates under :max_files" do
      inf = VFS.Test.InfiniteTree.new()
      mem = VFS.Memory.new(%{"/file" => "x"})

      for {before, later} <- [{inf, inf}, {inf, mem}, {mem, inf}] do
        assert {:ok, {:error, %VFS.Error{kind: :einval}}} =
                 within_one_second(fn -> VFS.diff(before, later, max_files: 4) end)
      end
    end
  end

  # ─────────────────────────────────────────────────────────────────────
  # CONTRACT: contents/2 and diff/3 options are validated, never crash
  # ─────────────────────────────────────────────────────────────────────
  #
  # Bounds arrive from runtime config and LLM tool calls. A malformed
  # bound must be `:einval` — a typo'd key or a negative limit that is
  # quietly treated as "unbounded" is the silent wrong answer.
  describe "adversarial inputs: contents/2 and diff/3 options" do
    setup do
      {:ok, fs: VFS.new() |> VFS.mount("/", VFS.Memory.new(%{"/a" => "1", "/b/c" => "22"}))}
    end

    property "any malformed options value is :einval with no path", %{fs: fs} do
      check all opts <- malformed_bound_opts(), max_runs: 300 do
        assert {:error, %VFS.Error{kind: :einval, path: nil}} = VFS.contents(fs, opts)
        assert {:error, %VFS.Error{kind: :einval, path: nil}} = VFS.diff(fs, fs, opts)
      end
    end

    test "a repeated key is :einval, whichever value comes first", %{fs: fs} do
      for opts <- [
            [max_files: 100, max_files: 0],
            [max_files: 0, max_files: 100],
            [max_bytes: 5, max_entries: 5, max_bytes: 5]
          ] do
        assert {:error, %VFS.Error{kind: :einval, path: nil}} = VFS.contents(fs, opts)
        assert {:error, %VFS.Error{kind: :einval, path: nil}} = VFS.diff(fs, fs, opts)
      end
    end

    property "any well-formed bounds either succeed or fail :einval", %{fs: fs} do
      check all opts <- well_formed_bound_opts(), max_runs: 200 do
        assert match?({:ok, %{}, _}, VFS.contents(fs, opts)) or
                 match?({:error, %VFS.Error{kind: :einval}}, VFS.contents(fs, opts))

        assert match?({:ok, %{}, {_, _}}, VFS.diff(fs, fs, opts)) or
                 match?({:error, %VFS.Error{kind: :einval}}, VFS.diff(fs, fs, opts))
      end
    end
  end

  defp malformed_bound_opts do
    bad_value =
      one_of([
        integer(-1000..-1),
        float(),
        binary(max_length: 4),
        constant(nil),
        constant(:unbounded),
        list_of(integer(), max_length: 2),
        tuple({integer(), integer()})
      ])

    key = member_of([:max_files, :max_bytes, :max_entries])
    good_pair = tuple({key, one_of([integer(0..100), constant(:infinity)])})

    one_of([
      # not a keyword list at all
      one_of([
        integer(),
        binary(),
        atom(:alphanumeric),
        map_of(key, integer(0..9), max_length: 2),
        constant(nil)
      ]),
      list_of(one_of([integer(), binary(), tuple({binary(), integer()})]), min_length: 1),
      # a known key with a bad value, anywhere among good pairs (a later
      # duplicate key must not hide behind an earlier valid one)
      bind(tuple({list_of(good_pair, max_length: 2), key, bad_value}), fn {good, k, v} ->
        member_of([[{k, v} | good], good ++ [{k, v}]])
      end),
      # a key given twice, both values valid
      bind(tuple({good_pair, list_of(good_pair, max_length: 2)}), fn {{k, _} = pair, rest} ->
        member_of([[pair, {k, 1} | rest], [pair | rest] ++ [{k, :infinity}]])
      end),
      # :strict that is not a boolean (truthiness would guess)
      bind(list_of(good_pair, max_length: 2), fn good ->
        map(member_of([nil, 1, 0, "true", :yes, []]), &[{:strict, &1} | good])
      end),
      # an unknown key (a typo must not read as "unbounded")
      bind(list_of(good_pair, max_length: 2), fn good ->
        map(member_of([:max_byte, :maxbytes, :limit, :max_depth]), &[{&1, 1} | good])
      end)
    ])
  end

  defp well_formed_walk_opts do
    list_of(
      one_of([
        tuple({constant(:max_depth), one_of([integer(0..3), constant(:infinity)])}),
        tuple({member_of([:include_dirs, :strict]), boolean()})
      ]),
      max_length: 4
    )
  end

  # Shapes an option list takes when it comes from a tool call or a
  # decoded config: a map, string keys, a bare flag, a typo'd key, a
  # value of the wrong type, an improper list.
  defp malformed_walk_opts do
    one_of([
      member_of([
        %{strict: true},
        %{},
        nil,
        :strict,
        "strict",
        1,
        {:strict, true},
        [:strict],
        [{"strict", true}],
        [{:strict, true} | :tail],
        [{:strict, true, true}],
        [stric: true],
        [strict: 1],
        [strict: nil],
        [strict: "true"],
        [include_dirs: :yes],
        [max_depth: 1.0],
        [max_depth: -1],
        [max_depth: nil],
        [max_depth: "1"],
        [strict: true, max_depth: 1.0],
        [max_depth: 1, max_depth: 1.0]
      ]),
      map_of(member_of([:strict, :max_depth, :include_dirs]), boolean(), max_length: 2),
      list_of(tuple({atom(:alphanumeric), term()}), max_length: 3)
    ])
  end

  # The documented options of `VFS.walk/3`, restated here and not read
  # from the code under test.
  defp valid_walk_opts?(opts) do
    is_list(opts) and not List.improper?(opts) and
      Enum.all?(opts, fn
        {:max_depth, depth} -> depth == :infinity or (is_integer(depth) and depth >= 0)
        {key, value} when key in [:include_dirs, :strict] -> is_boolean(value)
        _ -> false
      end)
  end

  defp well_formed_bound_opts do
    list_of(
      one_of([
        tuple({
          member_of([:max_files, :max_bytes, :max_entries]),
          one_of([integer(0..10), constant(:infinity)])
        }),
        tuple({constant(:strict), boolean()})
      ]),
      max_length: 4
    )
    |> map(&Enum.uniq_by(&1, fn {key, _} -> key end))
  end

  # Every backend in test/support whose walk never ends: endless files
  # with bytes, an endless listing, directories only, endless empty files.
  defp unbounded_backends do
    [
      VFS.Test.InfiniteTree.new(),
      VFS.Test.LazyDir.new(),
      VFS.Test.DirsOnly.new(),
      VFS.Test.EndlessEmptyFiles.new(),
      VFS.new() |> VFS.mount("/deep", VFS.Test.DirsOnly.new())
    ]
  end

  # A mount table of spied, scripted Memory backends, a third of them
  # nested in a second table with mounts of its own around and below
  # them. Most backends are scripted nothing. A fault is a stat/2 or
  # readdir/2 error at a path the backend holds, or a stat/2 that calls
  # a directory a regular file. Returns the table, the faults' paths in
  # the table's view and every mountpoint in the table's view.
  defp spied_table do
    inner = spied_mounts(["/", "/a", "/a/sub", "/x/y", "/x/y/z"])

    nested =
      bind(inner, fn mounts ->
        outer = spied_mounts(["/", "/o/x/q", "/o/a/sub/deep", "/o/x/y/z/w", "/elsewhere"])
        map(outer, &(Enum.reject(&1, fn {mp, _, _} -> mp == "/o" end) ++ [{"/o", mounts, :nested}]))
      end)

    map(frequency([{2, inner}, {1, nested}]), fn mounts ->
      {build_spied(mounts), fault_paths(mounts, "/"), mountpoints(mounts, "/")}
    end)
  end

  defp spied_mounts(mountpoints) do
    kinds = [:enoent, :enotdir, :eacces, :eio, :regular]
    files = ["/p", "/a/p", "/a/sub/q", "/r/s", "/x/k", "/x/y/k", "/sub/q", "/t/u/v"]

    mount =
      bind(list_of(member_of(files), max_length: 5), fn files ->
        held = Enum.uniq(["/" | files] ++ Enum.flat_map(files, &ancestors_of/1))
        fault = tuple({member_of(held), member_of(kinds)})

        faults =
          frequency([{6, constant(%{})}, {1, map(list_of(fault, max_length: 2), &Map.new/1)}])

        tuple({member_of(mountpoints), constant(files), tuple({faults, faults})})
      end)

    list_of(mount, min_length: 1, max_length: 3) |> map(&Enum.uniq_by(&1, fn {mp, _, _} -> mp end))
  end

  defp build_spied(mounts) do
    Enum.reduce(mounts, VFS.new(), fn
      {mp, inner, :nested}, vfs ->
        VFS.mount(vfs, mp, build_spied(inner))

      {mp, files, {stat, readdir}}, vfs ->
        script = fn faults, regular ->
          Map.new(faults, fn
            {p, :regular} -> {p, regular.(p)}
            {p, kind} -> {p, {:error, VFS.Error.new(kind, path: p)}}
          end)
        end

        # readdir has no "regular file" answer; :enotdir is its way to say so.
        not_a_dir = fn p -> {:error, VFS.Error.new(:enotdir, path: p)} end

        VFS.mount(
          vfs,
          mp,
          VFS.Test.Scripted.new(VFS.Memory.new(Map.new(files, &{&1, "v"})),
            stat: script.(stat, fn _ -> :regular end),
            readdir: script.(readdir, not_a_dir),
            spy: self()
          )
        )
    end)
  end

  defp fault_paths(mounts, prefix) do
    Enum.flat_map(mounts, fn
      {mp, inner, :nested} ->
        fault_paths(inner, at(prefix, mp))

      {mp, _files, {stat, readdir}} ->
        Enum.map(Map.keys(stat) ++ Map.keys(readdir), &at(at(prefix, mp), &1))
    end)
  end

  defp mountpoints(mounts, prefix) do
    Enum.flat_map(mounts, fn
      {mp, inner, :nested} -> [at(prefix, mp) | mountpoints(inner, at(prefix, mp))]
      {mp, _files, _faults} -> [at(prefix, mp)]
    end)
  end

  defp above_a_mount?(path, mountpoints),
    do: Enum.any?(mountpoints, &(&1 != path and under?(&1, path)))

  defp walk_shape_opts do
    bind(member_of([:infinity, 0, 1, 2, 3]), fn depth ->
      bind(member_of([:unset, false, true]), fn dirs ->
        constant(
          []
          |> maybe_put(:max_depth, if(depth == :infinity, do: :none, else: depth))
          |> maybe_put(:include_dirs, if(dirs == :unset, do: :none, else: dirs))
        )
      end)
    end)
  end

  # The mount table's walk before `:strict` existed (see the describe
  # that uses it), eager, from stat/2 and readdir/2 alone.
  defp before_strict_walk(%VFS{mounts: mounts}, root, opts) do
    mps = Enum.map(mounts, &elem(&1, 0))

    Enum.flat_map(mounts, fn {mp, backend} ->
      for {path, stat} <- walk_of_mount(backend, mp, root, opts),
          full = at(mp, path),
          mp == owning_mountpoint(mps, full),
          stat.type == :directory or not above_a_mount?(full, mps) do
        {full, stat}
      end
    end)
  end

  defp before_strict_walk(backend, root, opts) do
    max = Keyword.get(opts, :max_depth, :infinity)
    backend_walk(backend, root, 0, max, Keyword.get(opts, :include_dirs, false))
  end

  # A mount at or below the root is walked whole; one above it, from
  # the root; any other, not at all.
  defp walk_of_mount(backend, mp, root, opts) do
    cond do
      mp == root or (mp != "/" and under?(mp, root)) -> before_strict_walk(backend, "/", opts)
      under?(root, mp) -> before_strict_walk(backend, strip_mount(root, mp), opts)
      true -> []
    end
  end

  defp owning_mountpoint(mps, full) do
    mps |> Enum.filter(&(&1 == full or under?(full, &1))) |> Enum.max_by(&byte_size/1)
  end

  defp backend_walk(backend, path, depth, max, dirs?) do
    case VFS.Mountable.stat(backend, path) do
      {:ok, %VFS.Stat{type: :directory} = stat, _} ->
        self = if dirs?, do: [{path, stat}], else: []

        with true <- max == :infinity or depth < max,
             {:ok, names, _} <- VFS.Mountable.readdir(backend, path) do
          self ++
            Enum.flat_map(
              names,
              &backend_walk(backend, VFS.Path.join(path, &1), depth + 1, max, dirs?)
            )
        else
          _ -> self
        end

      {:ok, stat, _} ->
        [{path, stat}]

      {:error, _} ->
        []
    end
  end

  defp reference_walk(fs, path) do
    case reference_stat(fs, path) do
      {:error, err} ->
        {[], [err]}

      {:ok, %VFS.Stat{type: :directory}} ->
        case reference_readdir(fs, path) do
          {:error, err} ->
            {[], [err]}

          {:ok, names} ->
            names
            |> Enum.map(&reference_walk(fs, VFS.Path.join(path, &1)))
            |> Enum.reduce({[], []}, fn {f, e}, {files, errors} -> {f ++ files, e ++ errors} end)
        end

      {:ok, %VFS.Stat{}} ->
        {[path], []}
    end
  end

  defp reference_stat(fs, path) do
    with {:ok, stat, _fs} <- VFS.Mountable.stat(fs, path), do: {:ok, stat}
  end

  defp reference_readdir(fs, path) do
    with {:ok, names, _fs} <- VFS.Mountable.readdir(fs, path), do: {:ok, names}
  end

  defp drain_calls do
    receive do
      {:called, op, path} -> [{op, path} | drain_calls()]
    after
      0 -> []
    end
  end

  # A Memory seed with directories, and a non-empty choice of them (the
  # root included) whose `readdir/2` will be refused.
  defp seed_with_denied_dirs do
    pool = ["/pub", "/secret/deep/x", "/other/y", "/other/in/z", "/top/a/b"]

    bind(list_of(member_of(pool), max_length: 5), fn paths ->
      files = Map.new(["/secret/k" | paths], &{&1, "v"})
      dirs = files |> Map.keys() |> Enum.flat_map(&ancestors_of/1) |> Enum.uniq()

      map(list_of(member_of(["/" | dirs]), min_length: 1, max_length: 3), &{files, Enum.uniq(&1)})
    end)
  end

  # A walk never reaches a directory below one it could not list.
  defp reachable(denied) do
    Enum.reject(denied, fn dir ->
      Enum.any?(denied, &(&1 != dir and match?({:ok, _}, VFS.Path.relative_to(dir, &1))))
    end)
  end

  defp placement, do: member_of([:bare, {:mount, "/"}, {:mount, "/m"}, {:mount, "/x/y"}, :nested])

  # `{fs, prefix}`: the backend as given, under one mount, or under a
  # mount table that is itself mounted.
  defp place(backend, :bare), do: {backend, "/"}
  defp place(backend, {:mount, mp}), do: {VFS.mount(VFS.new(), mp, backend), mp}

  defp place(backend, :nested) do
    {VFS.mount(VFS.new(), "/outer", VFS.mount(VFS.new(), "/in", backend)), "/outer/in"}
  end

  defp at(prefix, path), do: VFS.Path.join(prefix, String.trim_leading(path, "/"))

  defp entry_count(fs), do: fs |> VFS.walk("/", include_dirs: true) |> Enum.count()

  defp walk_and_read(fs) do
    for {path, %VFS.Stat{type: :regular}} <- VFS.walk(fs, "/"), into: %{} do
      {:ok, bin, _} = VFS.read_file(fs, path)
      {path, bin}
    end
  end

  # `nil` when `fun` is still running after `ms`.
  defp within(ms, fun) do
    task = Task.async(fun)
    Task.yield(task, ms) || Task.shutdown(task, :brutal_kill)
  end

  defp within_one_second(fun), do: within(1_000, fun)

  defp within?(_n, :infinity), do: true
  defp within?(n, max), do: n <= max

  defp total_bytes(contents) do
    contents |> Map.values() |> Enum.map(&byte_size/1) |> Enum.sum()
  end

  defp stat_size(fs, path) do
    {:ok, %VFS.Stat{size: size}, _} = VFS.stat(fs, path)
    size
  end

  defp model_diff(before, later) do
    %{
      added: Map.drop(later, Map.keys(before)),
      changed:
        Map.filter(later, fn {path, bin} -> is_map_key(before, path) and before[path] != bin end),
      removed: before |> Map.drop(Map.keys(later)) |> Map.keys() |> Enum.sort()
    }
  end

  # The read-reachable files of a mount-table spec, computed without the
  # library's walk: a file belongs to the namespace iff the longest
  # mountpoint that prefixes its full path is the mount that holds it.
  defp model_contents(spec) do
    mountpoints = Enum.map(spec, &elem(&1, 0))

    for {mp, files, _backend} <- spec,
        {sub, bin} <- files,
        full = VFS.Path.join(mp, String.trim_leading(sub, "/")),
        owner(mountpoints, full) == mp,
        into: %{},
        do: {full, bin}
  end

  defp owner(mountpoints, path) do
    mountpoints
    |> Enum.filter(&match?({:ok, _}, VFS.Path.relative_to(path, &1)))
    |> Enum.max_by(&byte_size/1)
  end

  defp any_backend_mount_table_spec(backends \\ [:unknown_size | @honest_backends]) do
    list_of(
      tuple({
        member_of(["/", "/a", "/b", "/a/sub", "/x/y/z"]),
        shadowable_file_seed(),
        member_of(backends)
      }),
      min_length: 1,
      max_length: 4
    )
    |> map(&Enum.uniq_by(&1, fn {mp, _, _} -> mp end))
  end

  # Includes paths under `/a` and `/sub` so a `/` or `/a` mount really
  # does hold files that a longer mount shadows, and a small content
  # alphabet so two independent seeds often agree, differ at equal
  # size, and differ in size.
  defp shadowable_file_seed do
    list_of(
      tuple({
        member_of(["/p", "/q", "/r/s", "/t/u/v", "/a/p", "/a/sub/q", "/sub/q", "/b"]),
        member_of(["", "x", "y", "xx", "yy", "xyz", <<0, 255>>])
      }),
      max_length: 5
    )
    |> map(&Enum.uniq_by(&1, fn {p, _} -> p end))
    |> map(&Map.new/1)
    |> map(&drop_conflicts/1)
  end

  defp build_any_backend_mount_table(spec) do
    Enum.reduce(spec, VFS.new(), fn {mp, files, backend}, vfs ->
      VFS.mount(vfs, mp, build_backend(backend, files))
    end)
  end

  defp build_backend(:memory, files), do: VFS.Memory.new(files)
  defp build_backend(:lazy_fake, files), do: VFS.Test.LazyFake.new(files)
  defp build_backend(:git_fake, files), do: VFS.Test.GitFake.commit(files)
  defp build_backend(:app_service, files), do: VFS.Test.AppService.new(files)
  defp build_backend(:unknown_size, files), do: VFS.Test.UnknownSize.new(files)

  defp maybe_byte_range do
    one_of([
      constant(:none),
      tuple({integer(-50..200), integer(-50..200)}),
      constant({:not_a_tuple})
    ])
  end

  defp maybe_line_range do
    one_of([
      constant(:none),
      tuple({integer(-10..20), integer(-10..20)}),
      tuple({integer(1..10), constant(:end)}),
      constant({:bogus})
    ])
  end

  defp maybe_chunk_size do
    one_of([constant(:none), integer(-100..100), constant(:not_an_integer)])
  end

  defp maybe_put(opts, _key, :none), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)

  defp drop_path_pair_conflicts(pairs) do
    paths = Enum.map(pairs, &elem(&1, 0))

    bad =
      for a <- paths,
          b <- paths,
          a != b,
          String.starts_with?(b, a <> "/"),
          do: b

    Enum.reject(pairs, fn {p, _} -> p in bad end)
  end

  # Innermost first: the backend is mounted at the head, that table at
  # the next mountpoint, and so on outwards.
  defp mountpoint_chain_gen do
    mountpoint =
      gen all segments <- list_of(member_of(["repo", "out", "m", "data"]), max_length: 2) do
        "/" <> Enum.join(segments, "/")
      end

    list_of(mountpoint, min_length: 1, max_length: 4)
  end

  # Joined with "/" behind a leading "/": an empty segment is a doubled
  # (or leading double, or trailing) slash.
  defp backend_path_segments_gen do
    list_of(member_of(["blobs", "abc", "a", "x.txt", "..", ".", ""]), max_length: 5)
  end

  # What a backend that breaks the path contract might put in `:path`.
  defp unroutable_path_gen do
    one_of([
      constant(nil),
      constant(""),
      member_of(["blobs/abc", "../x", "./x", " /x", "x"]),
      atom(:alphanumeric),
      integer(),
      constant(~c"/x"),
      constant({"/x"})
    ])
  end

  # `materialize/2` documents no options of its own, so any keyword list
  # stands for what a caller might pass on to its backends.
  defp materialize_opts_gen do
    list_of(tuple({member_of([:ref, :depth, :timeout]), integer()}), max_length: 2)
  end

  defp nest_in_tables(backend, chain) do
    Enum.reduce(chain, backend, fn mp, inner -> VFS.mount(VFS.new(), mp, inner) end)
  end

  # Models of normalization and of the join, written without VFS.Path.
  # `..` at the root stays at the root.
  defp model_normalize(segments) do
    kept =
      Enum.reduce(segments, [], fn
        seg, acc when seg in ["", "."] -> acc
        "..", acc -> Enum.drop(acc, 1)
        seg, acc -> [seg | acc]
      end)

    "/" <> (kept |> Enum.reverse() |> Enum.join("/"))
  end

  defp join_under("/", path), do: path
  defp join_under(mp, "/"), do: mp
  defp join_under(mp, path), do: mp <> path

  defp normalized_path_gen do
    list_of(member_of(["foo", "bar", "baz"]), max_length: 4)
    |> map(fn parts -> "/" <> Enum.join(parts, "/") end)
    |> map(&VFS.Path.normalize/1)
  end

  # ─────────────────────────────────────────────────────────────────────
  # generators
  # ─────────────────────────────────────────────────────────────────────

  defp non_binary_term do
    one_of([
      integer(),
      float(),
      atom(:alphanumeric),
      list_of(integer(), max_length: 3),
      constant(nil),
      constant(~c"charlist"),
      map_of(atom(:alphanumeric), integer(), max_length: 2)
    ])
  end

  # Everything `VFS.Memory.new/1` must refuse: every term that is not a
  # plain map — structs included (maps underneath, but never a seed).
  # None of these implements VFS.Mountable.
  defp non_plain_map_term do
    one_of([
      filter(term(), &(not is_map(&1))),
      constant(nil),
      constant([]),
      list_of({string(:printable, max_length: 10), binary(max_length: 10)}, max_length: 3),
      keyword_of(binary(max_length: 10)),
      tuple({string(:printable, max_length: 10), binary(max_length: 10)}),
      bitstring(max_length: 40),
      list_of(one_of([term(), map_of(term(), term(), max_length: 2)]), max_length: 3),
      member_of([
        self(),
        make_ref(),
        hd(Port.list()),
        fn -> :ok end,
        &VFS.Memory.new/1,
        <<1::3>>,
        [1 | 2],
        [{"/a", "x"} | :tail],
        {%{"/a" => "x"}, [%{}]},
        Stream.map([{"/a", "x"}], & &1),
        MapSet.new(),
        MapSet.new([{"/a", "x"}]),
        1..3,
        %URI{},
        ~D[2026-01-01],
        %VFS.Test.LoudInspect{}
      ])
    ])
  end

  # Printable strings, plus raw bytes: non-UTF-8 sequences and NULs are
  # what a path from a network response or a tool call can contain.
  defp relative_path do
    one_of([
      string(:printable, max_length: 40),
      binary(max_length: 40),
      map(binary(max_length: 20), &("a" <> <<0>> <> &1)),
      map(binary(max_length: 20), &(<<255, 254>> <> &1))
    ])
    |> filter(&(not String.starts_with?(&1, "/")))
  end

  defp secret do
    map(string(:alphanumeric, min_length: 8, max_length: 40), &("sk-live-" <> &1))
  end

  # Every way a secret-bearing value can sit in an argument that
  # `VFS.Memory.new/1` rejects: wrong container, wrong value type,
  # relative path, file/directory conflict, root as a file — and, for a
  # seed value or a non-path seed key, the secret buried at any depth
  # (a decoded JSON object passed as file contents is the realistic one).
  defp bad_seed(path, secret) do
    one_of([
      member_of([
        [{path, secret}],
        [{path, secret} | secret],
        [secret],
        [{String.to_atom(secret), secret}],
        {path, secret},
        secret,
        MapSet.new([{path, secret}]),
        %{path => String.to_charlist(secret)},
        %{path => String.to_atom(secret)},
        %{:env => secret},
        %{".env" => secret},
        %{"" => secret},
        %{"/" => secret},
        %{"/a" => secret, "/a/b" => secret}
      ]),
      map(secret_container(secret), &%{path => &1}),
      map(secret_container(secret), &%{&1 => "x"}),
      map(secret_container(secret), &%{&1 => secret}),
      map(secret_container(secret), &[{path, &1}])
    ])
  end

  # A non-binary, non-atom term holding the secret as a map KEY, an atom
  # (as key or value), or a binary, wrapped in 0..3 more containers.
  defp secret_container(secret) do
    atom = String.to_atom(secret)

    leaf =
      member_of([
        %{secret => 1},
        %{atom => 1},
        %{1 => secret},
        %{1 => atom},
        %{%{secret => 1} => 2},
        [secret],
        [atom],
        {secret, atom}
      ])

    bind(integer(0..3), &wrapped(leaf, &1))
  end

  defp wrapped(gen, 0), do: gen

  defp wrapped(gen, depth) do
    gen
    |> bind(&member_of([%{"k" => &1}, %{&1 => "v"}, %{&1 => &1}, [&1], {:ok, &1}]))
    |> wrapped(depth - 1)
  end

  # Arguments whose naive `inspect/1` is enormous, in every position a
  # message might render: top level, map key, map value, list element.
  defp oversized_argument do
    loud = %VFS.Test.LoudInspect{}
    big = String.duplicate("s", 100_000)

    member_of([
      loud,
      [loud],
      [{"/a", loud}],
      {loud, loud},
      %{loud => "x"},
      %{"/a" => loud},
      %{"/a" => List.duplicate(big, 50)},
      %{{loud, big} => "x"},
      %{"/a" => %{loud => big}},
      %{big => "x"},
      %{String.to_atom(String.duplicate("a", 255)) => "x"},
      List.duplicate({big, big}, 100),
      Map.new(1..100, &{String.duplicate("k", 10_000) <> "#{&1}", &1}),
      Map.new(1..100, &{"rel/" <> String.duplicate("k", 10_000) <> "#{&1}", "x"}),
      big,
      String.to_atom(String.duplicate("a", 255))
    ])
  end

  defp ancestors_of("/"), do: []

  defp ancestors_of(path) do
    case VFS.Path.dirname(path) do
      "/" -> []
      parent -> [parent | ancestors_of(parent)]
    end
  end

  # ── op-agreement helpers ──

  # Mountpoints and seed paths chosen to collide: seed files land on
  # paths that deeper mounts turn into synthetic directories (`/x` as a
  # file in the root backend under a mount at `/x/y`), sibling names
  # share a string prefix without being path-prefixes (`/xy` vs `/x`),
  # multi-byte names put character count and byte length at odds
  # (`/日日/a` vs `/abcde`), and tables with and without a root mount
  # both occur.
  #
  # A mount's backend is a writable `VFS.Memory`, a read-only
  # `VFS.Test.GitFake`, or a nested mount table — so a synthetic
  # directory can sit in the outer table (above a nested one), in the
  # inner table, or under a covering mount that refuses every write.
  @colliding_mountpoints ["/", "/a", "/a/sub", "/x/y", "/x/y/z", "/xy/z", "/日日/a", "/abcde"]

  defp colliding_mount_table_spec do
    colliding_mounts(
      frequency([
        {5, colliding_seed()},
        {2, map(colliding_seed(), &{:read_only, &1})},
        {2, map(colliding_mounts(colliding_leaf(), 3), &{:nested, &1})}
      ]),
      4
    )
  end

  defp colliding_leaf do
    frequency([{3, colliding_seed()}, {1, map(colliding_seed(), &{:read_only, &1})}])
  end

  defp colliding_mounts(backend_gen, max_length) do
    list_of(tuple({member_of(@colliding_mountpoints), backend_gen}),
      min_length: 1,
      max_length: max_length
    )
    |> map(&Enum.uniq_by(&1, fn {mp, _} -> mp end))
  end

  defp colliding_seed do
    list_of(
      tuple({
        member_of(
          ["/a", "/x", "/x/y", "/x/f", "/xy", "/sub", "/y", "/y/k", "/z/k", "/p"] ++
            ["/日日", "/日/k", "/abcde"]
        ),
        binary(max_length: 4)
      }),
      max_length: 4
    )
    |> map(&Enum.uniq_by(&1, fn {p, _} -> p end))
    |> map(&Map.new/1)
    |> map(&drop_conflicts/1)
  end

  defp build_colliding_table(spec) do
    Enum.reduce(spec, VFS.new(), fn {mp, backend}, vfs ->
      VFS.mount(vfs, mp, colliding_backend(backend))
    end)
  end

  defp colliding_backend({:nested, spec}), do: build_colliding_table(spec)
  defp colliding_backend({:read_only, seed}), do: VFS.Test.GitFake.commit(seed)
  defp colliding_backend(seed) when is_map(seed), do: VFS.Memory.new(seed)

  # Every path the table could have an opinion about: mountpoints (at
  # every nesting level), every seeded file in the user's namespace, all
  # their ancestors, the root, and one name that exists nowhere.
  defp candidate_paths(spec) do
    seeded = backend_paths(spec)

    (["/", "/nope"] ++ seeded ++ Enum.flat_map(seeded, &ancestors_of/1))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp backend_paths({:read_only, seed}), do: backend_paths(seed)
  defp backend_paths({:nested, spec}), do: backend_paths(spec)
  defp backend_paths(seed) when is_map(seed), do: ["/" | Map.keys(seed)]

  defp backend_paths(spec) when is_list(spec) do
    for {mp, backend} <- spec, sub <- backend_paths(backend), do: VFS.Path.normalize(mp <> sub)
  end

  # Model of who answers a mutation at a directory `path`, written
  # against the spec rather than the mount table: `:table` when a mount
  # sits below the path at the level routing reaches (a synthetic
  # directory — the mount table itself refuses), otherwise the kind of
  # backend longest-prefix routing lands on.
  defp directory_owner(spec, path) do
    below? = Enum.any?(spec, fn {mp, _} -> mp != path and under?(mp, path) end)

    covering =
      spec
      |> Enum.filter(fn {mp, _} -> mp == path or under?(path, mp) end)
      |> Enum.max_by(fn {mp, _} -> byte_size(mp) end, fn -> nil end)

    case {below?, covering} do
      {true, _} -> :table
      {false, {mp, {:nested, inner}}} -> directory_owner(inner, strip_mount(path, mp))
      {false, {_mp, {:read_only, _}}} -> :read_only
      {false, {_mp, seed}} when is_map(seed) -> :writable
    end
  end

  defp under?(_path, "/"), do: true
  defp under?(path, ancestor), do: String.starts_with?(path, ancestor <> "/")

  defp strip_mount(path, "/"), do: path
  defp strip_mount(path, mp) when path == mp, do: "/"
  defp strip_mount(path, mp), do: String.replace_prefix(path, mp, "")

  defp namespace_op(paths) do
    one_of([
      tuple({constant(:write_file), member_of(paths), constant([])}),
      tuple({constant(:mkdir), member_of(paths), member_of([[], [parents: true]])}),
      tuple({constant(:rm), member_of(paths), member_of([[], [recursive: true]])})
    ])
  end

  defp apply_namespace_op(fs, {:write_file, path, _opts}), do: VFS.write_file(fs, path, "w")
  defp apply_namespace_op(fs, {:mkdir, path, opts}), do: VFS.mkdir(fs, path, opts)
  defp apply_namespace_op(fs, {:rm, path, opts}), do: VFS.rm(fs, path, opts)

  # The kind of a tagged result, or `{:raised, exception module}`.
  defp tagged_kind(fun) do
    kind_of(fun.())
  rescue
    e -> {:raised, e.__struct__}
  end

  defp odd_flag, do: frequency([{2, member_of([false, nil, true])}, {1, term()}])

  # Things that turn up where a keyword list was expected.
  defp odd_opts do
    one_of([
      term(),
      list_of(term(), max_length: 3),
      list_of(tuple({member_of([:recursive, :parents, :other]), term()}), max_length: 3),
      member_of([nil, %{}, %{recursive: true}, "recursive", :recursive, [[]], [:recursive]]),
      constant([{:recursive, true} | :improper]),
      # An option the op reads, in a list that is not a keyword list.
      bind(
        tuple({member_of([:parents, :recursive]), odd_flag(), list_of(term(), max_length: 2)}),
        fn
          {key, value, junk} ->
            member_of([[{key, value} | junk], junk ++ [{key, value}], [{key, value} | :improper]])
        end
      )
    ])
  end

  defp walked_files(fs) do
    fs |> VFS.walk("/") |> Enum.map(&elem(&1, 0)) |> MapSet.new()
  end

  defp kind_of({:error, %VFS.Error{kind: kind}}), do: kind
  defp kind_of(ok) when elem(ok, 0) == :ok, do: :ok

  defp assert_ops_agree(fs, path, walked, spec, ops) do
    context = %{mount_table: spec, ops_so_far: ops}

    observed = %{
      exists?: fs |> VFS.exists?(path) |> elem(0),
      readdir: kind_of(VFS.readdir(fs, path)),
      stream_read: kind_of(VFS.stream_read(fs, path)),
      read_file: kind_of(VFS.read_file(fs, path)),
      walked?: MapSet.member?(walked, path)
    }

    {type, expected} =
      case VFS.stat(fs, path) do
        {:ok, %VFS.Stat{type: :directory}, _} ->
          {:directory,
           %{exists?: true, readdir: :ok, stream_read: :eisdir, read_file: :eisdir, walked?: false}}

        {:ok, %VFS.Stat{type: :regular}, _} ->
          {:regular,
           %{exists?: true, readdir: :enotdir, stream_read: :ok, read_file: :ok, walked?: true}}

        {:error, %VFS.Error{kind: :enoent}} ->
          {:enoent,
           %{
             exists?: false,
             readdir: :enoent,
             stream_read: :enoent,
             read_file: :enoent,
             walked?: false
           }}
      end

    assert observed == expected, """
    stat(#{inspect(path)}) says #{inspect(type)} but the other ops disagree.
    expected: #{inspect(expected)}
    observed: #{inspect(observed)}
    context: #{inspect(context, pretty: true)}
    """

    # Mutations must refuse a directory the same way a backend would —
    # and a synthetic directory is the mount table's to refuse, even
    # where the covering mount is read-only and would have said :erofs.
    if type == :directory do
      mutations = %{
        write_file: kind_of(VFS.write_file(fs, path, "boom")),
        mkdir: kind_of(VFS.mkdir(fs, path)),
        mkdir_p: kind_of(VFS.mkdir(fs, path, parents: true)),
        rm: kind_of(VFS.rm(fs, path))
      }

      owner = directory_owner(spec, path)

      expected =
        case owner do
          :read_only -> %{write_file: :erofs, mkdir: :erofs, mkdir_p: :erofs, rm: :erofs}
          _ -> %{write_file: :eisdir, mkdir: :eexist, mkdir_p: :ok, rm: :eisdir}
        end

      assert mutations == expected, """
      #{inspect(path)} is a directory answered by #{inspect(owner)}, but mutations said:
      #{inspect(mutations)}
      context: #{inspect(context, pretty: true)}
      """

      if owner == :table do
        assert kind_of(VFS.rm(fs, path, recursive: true)) == :exdev,
               "rm recursive: true crossed a mount boundary at #{inspect(path)}: #{inspect(context)}"
      end
    end
  end

  # The namespace is a tree: every ancestor of a readable file is a
  # directory, so no path is a file and a directory at once.
  defp assert_namespace_is_a_tree(fs, spec, ops) do
    for file <- walked_files(fs), ancestor <- ["/" | ancestors_of(file)] do
      assert {:ok, %VFS.Stat{type: :directory}, _} = VFS.stat(fs, ancestor),
             """
             #{inspect(file)} is readable, but its ancestor #{inspect(ancestor)} is not a directory.
             mount table: #{inspect(spec, pretty: true)}
             ops so far:  #{inspect(Enum.reverse(ops), pretty: true)}
             """
    end
  end

  defp mount_table_spec do
    list_of(mount_spec(), min_length: 1, max_length: 4)
    |> map(&Enum.uniq_by(&1, fn {mp, _} -> mp end))
  end

  defp mount_spec do
    tuple({
      member_of(["/", "/a", "/b", "/a/sub", "/x/y/z"]),
      file_seed()
    })
  end

  defp file_seed do
    list_of(
      tuple({member_of(["/p", "/q", "/r/s", "/t/u/v"]), binary(min_length: 0, max_length: 8)}),
      min_length: 0,
      max_length: 4
    )
    |> map(&Enum.uniq_by(&1, fn {p, _} -> p end))
    |> map(&Map.new/1)
    # The current Memory.new/1 may accept conflicting seeds; we ensure
    # the seed is well-formed here so this generator is independent of
    # whether Memory's validation has been fixed yet.
    |> map(&drop_conflicts/1)
  end

  defp well_formed_memory_seed do
    list_of(
      tuple({member_of(["/a", "/b/c", "/b/d", "/e/f/g", "/h"]), binary(max_length: 8)}),
      min_length: 1,
      max_length: 5
    )
    |> map(&Enum.uniq_by(&1, fn {p, _} -> p end))
    |> map(&Map.new/1)
    |> map(&drop_conflicts/1)
    |> filter(&(map_size(&1) > 0))
  end

  # Ways to spell a normalized, non-root path differently: each result
  # is a different binary that `VFS.Path.normalize/1` maps back to it.
  defp path_alias do
    member_of([
      &(&1 <> "/"),
      &("/" <> &1),
      &("/." <> &1),
      &(&1 <> "/."),
      &("/x/.." <> &1),
      &(&1 <> "/x/.."),
      &("/.." <> &1)
    ])
  end

  # One alias, or one applied on top of another (`"//a/."`).
  defp one_or_two_path_aliases do
    one_of([
      path_alias(),
      map({path_alias(), path_alias()}, fn {inner, outer} -> &outer.(inner.(&1)) end)
    ])
  end

  # `well_formed_seed_paths/0`, sometimes with keys that are not valid
  # UTF-8, and sometimes padded past 32 keys, where a map stops
  # iterating in key order.
  defp wide_seed_paths do
    gen all paths <- well_formed_seed_paths(),
            raw <- member_of([[], [<<"/", 255, 254>>], [<<"/raw/", 200>>, <<"/raw/", 0xC3>>]]),
            filler <- one_of([constant(0), integer(33..60)]) do
      paths ++ raw ++ for(i <- 1..filler//1, do: "/fill/#{i}")
    end
  end

  defp well_formed_seed_paths do
    list_of(
      member_of(["/a", "/b/c", "/b/d", "/e/f/g", "/h"]),
      min_length: 1,
      max_length: 4
    )
    |> map(&Enum.uniq/1)
    |> map(&drop_path_conflicts/1)
    |> filter(&(&1 != []))
  end

  defp drop_path_conflicts(paths) do
    bad =
      for a <- paths,
          b <- paths,
          a != b,
          String.starts_with?(b, a <> "/"),
          do: b

    paths -- bad
  end

  defp absolute?(path), do: is_binary(path) and String.starts_with?(path, "/")

  # "/x" is a directory in both only because of the mount at "/x/y".
  defp synthetic_mounts(root?) do
    fs = if root?, do: VFS.mount(VFS.new(), "/", VFS.Memory.new()), else: VFS.new()
    VFS.mount(fs, "/x/y", VFS.Memory.new())
  end

  defp rename_start(:bare), do: VFS.Memory.new()

  defp rename_start(mounts),
    do: Enum.reduce(mounts, VFS.new(), &VFS.mount(&2, &1, VFS.Memory.new()))

  # What a write does, on a plain map of path => bytes. `mounts` is the
  # list of mountpoints, each a VFS.Memory, or :bare for a VFS.Memory used
  # directly. Written from the published contract, sharing no code with
  # the dispatcher: a mountpoint and every path above one is a directory.
  defp model_write(model, mounts, path, bytes) do
    cond do
      model_directory?(model, mounts, path) -> {:error, :eisdir}
      model_owner(mounts, path) == nil -> {:error, :enoent}
      model_ancestor_file?(model, path) -> {:error, :enotdir}
      true -> {:ok, Map.put(model, path, bytes)}
    end
  end

  # rename/3's contract on the same map: the source is checked first, a
  # rename onto itself changes nothing, a directory at the target is
  # :eisdir whatever the mounts, then the two paths must share a mount,
  # then the target is checked as a write would check it.
  defp model_rename(model, mounts, from, to) do
    case Map.fetch(model, from) do
      {:ok, _} when from == to ->
        {:ok, model}

      {:ok, bytes} ->
        cond do
          model_directory?(model, mounts, to) ->
            {:error, :eisdir}

          model_owner(mounts, from) != model_owner(mounts, to) ->
            {:error, :exdev}

          true ->
            with {:ok, model} <- model_write(model, mounts, to, bytes),
                 do: {:ok, Map.delete(model, from)}
        end

      :error ->
        if model_directory?(model, mounts, from), do: {:error, :eisdir}, else: {:error, :enoent}
    end
  end

  # The longest mountpoint at or above `path`; nil when no mount owns it.
  defp model_owner(:bare, _path), do: :bare

  defp model_owner(mounts, path) do
    mounts
    |> Enum.filter(&model_at_or_under?(path, &1))
    |> Enum.max_by(&byte_size/1, fn -> nil end)
  end

  defp model_at_or_under?(_path, "/"), do: true
  defp model_at_or_under?(path, dir), do: path == dir or String.starts_with?(path, dir <> "/")

  # A directory because files lie below it, or because a mount is at it
  # or below it (the synthetic case).
  defp model_directory?(model, mounts, path) do
    model_dir?(model, path) or
      (mounts != :bare and Enum.any?(mounts, &model_at_or_under?(&1, path)))
  end

  defp model_dir?(model, path) do
    Enum.any?(Map.keys(model), &String.starts_with?(&1, path <> "/"))
  end

  defp model_ancestor_file?(model, path) do
    Enum.any?(Map.keys(model), &String.starts_with?(path, &1 <> "/"))
  end

  # ── directory-index helpers ──

  defp index_seed do
    list_of(tuple({member_of(@index_paths), binary(max_length: 4)}), max_length: 6)
    |> map(&Enum.uniq_by(&1, fn {p, _} -> p end))
    |> map(&Map.new/1)
    |> map(&drop_conflicts/1)
  end

  defp index_op do
    one_of([
      tuple({constant(:write), member_of(@index_paths)}),
      tuple({constant(:rm), member_of(["/" | @index_paths]), boolean()}),
      tuple({constant(:mkdir), member_of(@index_paths), boolean()})
    ])
  end

  defp apply_index_op(mem, {:write, path}), do: VFS.Mountable.write_file(mem, path, "x", [])
  defp apply_index_op(mem, {:rm, path, rec?}), do: VFS.Mountable.rm(mem, path, recursive: rec?)
  defp apply_index_op(mem, {:mkdir, path, p?}), do: VFS.Mountable.mkdir(mem, path, parents: p?)

  # The index a full scan would give: every file and explicit directory
  # names itself in its parent, and so does each ancestor.
  defp scan_index(%VFS.Memory{tree: tree, dirs: dirs}) do
    for path <- Map.keys(tree) ++ MapSet.to_list(dirs),
        {parent, name} <- parent_links(path),
        reduce: %{} do
      acc -> Map.update(acc, parent, %{name => []}, &Map.put(&1, name, []))
    end
  end

  defp parent_links("/"), do: []

  defp parent_links(path) do
    parent = VFS.Path.dirname(path)
    [{parent, VFS.Path.basename(path)} | parent_links(parent)]
  end

  defp observe(mem, path) do
    {exists?, _} = VFS.Mountable.exists?(mem, path)

    stat =
      case VFS.Mountable.stat(mem, path) do
        {:ok, stat, _} -> {:ok, stat}
        {:error, %VFS.Error{kind: kind}} -> {:error, kind}
      end

    names =
      case VFS.Mountable.readdir(mem, path) do
        {:ok, names, _} -> {:ok, names}
        {:error, %VFS.Error{kind: kind}} -> {:error, kind}
      end

    {exists?, stat, names}
  end

  defp read(mem, path) do
    case VFS.read_file(mem, path) do
      {:ok, content, _} -> {:ok, content}
      {:error, %VFS.Error{kind: kind}} -> {:error, kind}
    end
  end

  defp hostile_key do
    one_of([
      member_of([
        "",
        "/",
        "//",
        "a",
        "a/b",
        "a/",
        "/a/",
        "/a//b",
        "/a/./b",
        "/a/../b",
        "/a/b/",
        "///"
      ]),
      member_of(["/a", "/a/b", "/b", "/a/b/c"]),
      binary(max_length: 6),
      map(binary(max_length: 6), &("/" <> &1))
    ])
  end

  defp walked(fs, root) do
    fs |> VFS.Mountable.walk(root, include_dirs: true) |> Enum.sort()
  end

  # Segments are 40 bytes so every ancestor is longer than the 64 bytes
  # below which the VM stores a binary on the heap: a copied ancestor key
  # is then its own off-heap binary and shows up in `retained_bytes/1`.
  defp deep_path(depth), do: String.duplicate("/" <> String.duplicate("s", 39), depth) <> "/f"

  defp retained_bytes(build) do
    Task.await(
      Task.async(fn ->
        term = build.()
        :erlang.garbage_collect()
        {:binary, binaries} = Process.info(self(), :binary)
        off_heap = binaries |> Enum.uniq_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1)) |> Enum.sum()
        :erts_debug.size(term) * :erlang.system_info(:wordsize) + off_heap
      end)
    )
  end

  defp file_seed(n), do: Map.new(1..n, &{"/d#{rem(&1, 50)}/s#{rem(&1, 7)}/f#{&1}", "x"})

  defp write_files(mem, n) do
    Enum.reduce(file_seed(n), mem, fn {path, content}, mem ->
      {:ok, mem} = VFS.Mountable.write_file(mem, path, content, [])
      mem
    end)
  end

  # The first call of a code path pays one-time costs (module loading,
  # unconsolidated protocol dispatch) that dwarf a cheap op, so a test run
  # on its own measured those instead of the work. Run `fun` once
  # unmeasured, then take the least of three: one-time costs can only add.
  defp reductions(fun) do
    fun.()

    Enum.min(
      for _ <- 1..3 do
        {:reductions, before} = Process.info(self(), :reductions)
        fun.()
        {:reductions, later} = Process.info(self(), :reductions)
        later - before
      end
    )
  end

  # ── capabilities_at/2 routing: generators and an independent model ──

  # `/n/x/y` puts an outer mount under `/n`, so that when `/n` is a nested
  # table the outer table's synthetic `/n/x` lies inside it.
  @routing_mountpoints ["/", "/ro", "/ro/tmp", "/svc", "/a/b", "/n", "/n/x/y"]

  # Segments chosen to collide: `..`, `.`, empty segments (a doubled
  # slash), mountpoint names, and names that merely extend one.
  @routing_segments ["ro", "rox", "ro2", "tmp", "tmpx", "svc", "a", "b", "ab", "n", "x", "y", "f"] ++
                      ["..", ".", ""]

  defp leaf_kind, do: member_of([:memory, :read_only, :app_service])

  defp routing_mounts(kind_gen) do
    list_of(tuple({member_of(@routing_mountpoints), kind_gen}), max_length: 5)
    |> map(fn mounts -> Enum.uniq_by(mounts, &elem(&1, 0)) end)
  end

  defp routing_spec do
    routing_mounts(
      frequency([{4, leaf_kind()}, {1, map(routing_mounts(leaf_kind()), &{:nested, &1})}])
    )
  end

  defp routing_path do
    gen all segments <- list_of(member_of(@routing_segments), max_length: 6),
            trailing <- member_of(["", "/"]) do
      "/" <> Enum.join(segments, "/") <> trailing
    end
  end

  defp capability_gen do
    member_of([:read, :write, :mkdir, :lazy, :native_walk, :native_stream_read, :made_up])
  end

  defp build_routing_table(spec) do
    Enum.reduce(spec, VFS.new(), fn {mp, kind}, fs -> VFS.mount(fs, mp, routing_backend(kind)) end)
  end

  defp routing_backend(:memory), do: VFS.Memory.new()
  defp routing_backend(:read_only), do: VFS.Test.GitFake.commit(%{})
  defp routing_backend(:app_service), do: VFS.Test.AppService.new()
  defp routing_backend({:nested, spec}), do: build_routing_table(spec)

  # Model of path resolution on segment lists, written without VFS.Path.
  defp model_segments(path) do
    path
    |> String.split("/")
    |> Enum.reduce([], fn
      seg, acc when seg in ["", "."] -> acc
      "..", acc -> Enum.drop(acc, 1)
      seg, acc -> [seg | acc]
    end)
    |> Enum.reverse()
  end

  # The owner's answer, plus `:read` wherever this table itself answers
  # for the path as a directory above one of its mounts.
  defp model_capabilities(spec, segments) do
    owners =
      for {mp, kind} <- spec,
          mp_segments = model_segments(mp),
          List.starts_with?(segments, mp_segments),
          do: {length(mp_segments), mp_segments, kind}

    owned =
      case Enum.max_by(owners, &elem(&1, 0), fn -> nil end) do
        {_, mp_segments, {:nested, inner}} ->
          model_capabilities(inner, Enum.drop(segments, length(mp_segments)))

        {_, _, kind} ->
          VFS.capabilities(routing_backend(kind))

        nil ->
          MapSet.new()
      end

    strictly_above_a_mount? =
      Enum.any?(spec, fn {mp, _} ->
        mp_segments = model_segments(mp)
        mp_segments != segments and List.starts_with?(mp_segments, segments)
      end)

    if strictly_above_a_mount?, do: MapSet.put(owned, :read), else: owned
  end

  defp directory?(fs, path) do
    match?({true, _}, VFS.exists?(fs, path)) and
      match?({:ok, %VFS.Stat{type: :directory}, _}, VFS.stat(fs, path))
  end

  # Whether the mount that owns `path` takes a write. A refusal by the
  # mount is `:erofs`/`:enotsup`, or `:enoent` when no mount is there.
  # Any other failure (`:eisdir` at a mount's root, say) is about this
  # one path, not the mount, so ask again one level down: `zz_probe` is
  # no mountpoint segment, so it is owned by whatever owns `path`.
  defp write_accepted?(fs, path, probe? \\ true) do
    case VFS.write_file(fs, path, "x") do
      {:ok, _fs} ->
        true

      {:error, %VFS.Error{kind: kind}} when kind in [:erofs, :enotsup, :enoent] ->
        false

      {:error, %VFS.Error{} = err} ->
        if probe? do
          write_accepted?(fs, path <> "/zz_probe", false)
        else
          flunk("cannot classify the write at #{inspect(path)}: #{Exception.message(err)}")
        end
    end
  end

  defp outcome(fun) do
    {:ok, fun.()}
  rescue
    e in ArgumentError -> {:raised, {ArgumentError, e.message}}
  end

  defp capability_shape?(term) when is_list(term) do
    List.improper?(term) == false and Enum.all?(term, &capability_atom?/1)
  end

  defp capability_shape?(term), do: capability_atom?(term)

  defp capability_atom?(term), do: is_atom(term) and term not in [nil, true, false]

  # ── append_file/3 fixtures ──

  # Each fixture with the paths its histories draw from: files, a
  # directory once a file is written beneath it, a path beneath a file,
  # read-only mounts, synthetic directories and paths no mount owns.
  defp append_fixtures do
    bare = ["/a", "/d/b", "/d", "/a/x", "/"]

    [
      {:memory, bare},
      {:app_service, bare},
      {:default_over_memory, bare},
      {:default_over_app_service, bare},
      {:pass_through, bare},
      {:read_only, ["/a", "/d", "/d/e", "/new", "/"]},
      {:table,
       ["/a", "/d/b", "/d", "/svc/a", "/svc/d/b", "/svc", "/w/a", "/ro/a", "/ro/new", "/ro"] ++
         ["/x", "/x/new", "/x/y", "/x/y/k", "/n", "/n/f", "/n/svc/g", "/n/q", "/n/q/r/s", "/n/ro/a"]},
      {:rootless, ["/x", "/x/new", "/x/y", "/x/y/k", "/z", "/"]}
    ]
  end

  defp append_fixture(:memory), do: VFS.Memory.new()
  defp append_fixture(:app_service), do: VFS.Test.AppService.new()
  defp append_fixture(:default_over_memory), do: VFS.Test.DefaultAppend.new(VFS.Memory.new())

  defp append_fixture(:default_over_app_service),
    do: VFS.Test.DefaultAppend.new(VFS.Test.AppService.new())

  defp append_fixture(:pass_through), do: VFS.Test.PassThrough.new(VFS.Memory.new())
  defp append_fixture(:read_only), do: VFS.Test.LazyFake.new(%{"/a" => "ro", "/d/e" => "ro"})

  defp append_fixture(:table) do
    nested =
      VFS.new()
      |> VFS.mount("/", VFS.Memory.new())
      |> VFS.mount("/svc", VFS.Test.AppService.new())
      |> VFS.mount("/q/r", VFS.Memory.new())
      |> VFS.mount("/ro", VFS.Test.LazyFake.new(%{"/a" => "ro"}))

    mixed_mounts()
    |> VFS.mount("/w", VFS.Test.DefaultAppend.new(VFS.Memory.new()))
    |> VFS.mount("/x/y", VFS.Memory.new())
    |> VFS.mount("/n", nested)
  end

  defp append_fixture(:rootless), do: VFS.new() |> VFS.mount("/x/y", VFS.Memory.new())

  # What a caller can match on in a refusal; `:ok` for a success.
  defp error_of({:error, %VFS.Error{kind: kind, path: path, mount: mount}}), do: {kind, path, mount}
  defp error_of(ok) when elem(ok, 0) == :ok, do: :ok

  defp threaded({:ok, fs}, _previous), do: fs
  defp threaded({:error, %VFS.Error{}}, previous), do: previous

  defp shape({path, %VFS.Stat{type: type, size: size}}), do: {path, type, size}

  defp append_n(fs, path, chunk, n) do
    Enum.reduce(1..n, fs, fn _, fs ->
      {:ok, fs} = VFS.Mountable.append_file(fs, path, chunk)
      fs
    end)
  end

  # A backend with a native append, one that takes the default, and a
  # read-only one.
  defp mixed_mounts do
    VFS.new()
    |> VFS.mount("/", VFS.Memory.new())
    |> VFS.mount("/svc", VFS.Test.AppService.new())
    |> VFS.mount("/ro", VFS.Test.GitFake.commit(%{"/a" => "ro"}))
  end

  defp build_mount_table(spec) do
    Enum.reduce(spec, VFS.new(), fn {mp, files}, vfs ->
      VFS.mount(vfs, mp, VFS.Memory.new(files))
    end)
  end

  # Drop any pair of paths where one is a strict path-segment prefix of
  # the other. Used by the seed generators so we test the consistency
  # property on inputs that an honest constructor would accept, not on
  # the ones we know are malformed.
  defp drop_conflicts(map) do
    paths = Map.keys(map)

    bad =
      for a <- paths,
          b <- paths,
          a != b,
          String.starts_with?(b, a <> "/"),
          do: b

    Map.drop(map, bad)
  end
end
