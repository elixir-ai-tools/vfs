# Prints one sorted line per fact about the public contract of the compiled
# :vfs application, so two checkouts can be compared with plain `diff`.
#
#     mise exec -- mix run .claude/skills/prepare-release/api_surface.exs > surface.txt
#
# Run it in the default (:dev) environment. Under MIX_ENV=test the test-only
# backends in test/support are compiled in and would be listed as if shipped.
# Do not pass --no-start: the telemetry section needs the :telemetry app.
#
# "Public" means a module that mix.exs lets through `docs: [filter_modules:]`
# (the same set hexdocs publishes) and a function, macro, callback or type
# whose @doc is not `:hidden`. Set ALL_MODULES=1 to include every module with
# docs. Lines cover:
#
#   module         Mod, one line per published module (a module whose
#                  surface is only a `use` macro, like VFS.Skeleton, has no
#                  other line)
#   function       Mod.fun/arity (kind), one line per default-argument arity
#   spec           Mod.fun/arity :: <spec as written>
#   type           Mod.name/arity
#   typedef        Mod.name/arity :: <type body as written>
#                  (VFS.Error.kind/0 is the list of error kinds,
#                  VFS.Mountable.capability/0 the list of capability atoms)
#   callback       Mod.name/arity, with a `callbackdef` line for its spec
#   protocol       Proto callback name/arity: what every backend must implement
#   impl           Proto for Target: the implementations the package ships
#   struct         Mod defstruct [{field, default}, ...] (%VFS.Stat{}, %VFS.Error{}, ...)
#   skeleton       a default that `use VFS.Skeleton` defines for a backend
#   telemetry-doc  an event the `VFS` moduledoc documents
#   telemetry      an event observed while running a fixed scenario over
#                  VFS.Memory, with its measurement and metadata keys; an
#                  error outcome is a separate line (metadata gains :error)
#   telemetry-unobserved
#                  a :start or :stop event the moduledoc documents for a
#                  `VFS` helper that the scenario did not emit. Never expected:
#                  the scenario lacks a step for that helper (add one below),
#                  or the event stopped firing
#   scenario-raised
#                  a scenario step raised. The telemetry lines are then
#                  incomplete, and the script exits with status 1 after
#                  printing everything it has
#
# Run it once per tree (the tagged worktree and the candidate) after
# `mix compile`, then `diff -u old.txt new.txt`. A removed or changed line
# is a candidate breaking change; an added line is new surface that wants a
# changelog entry. An added `protocol` line breaks every backend written by
# hand. It does not see behavior or message text, only shape: use
# behavior_probe.exs for those.
#
# The telemetry scenario calls only what the tree exports, so it runs under
# an older tag. An event that only a lazy backend emits (`[:vfs, :cache, _]`)
# or that needs a raise (`:exception`) is never observed here: it shows up
# as a `telemetry-doc` line only.
#
# Not captured at all, read these by hand: option names and their defaults
# (`:parents`, `:recursive`, `:chunk_size`, ...), the bodies of the
# VFS.Skeleton defaults (only their names are printed), and message text.

defmodule ApiSurface do
  @moduledoc false

  def run do
    _ = Application.load(:vfs)
    {:ok, modules} = :application.get_key(:vfs, :modules)
    public = modules |> Enum.sort() |> Enum.filter(&public_module?/1)
    {observed, raised} = observe()

    lines =
      Enum.flat_map(public, &facts/1) ++
        Enum.flat_map(modules, &impl_facts/1) ++
        skeleton_facts() ++
        documented_lines() ++ observed_lines(observed) ++ unobserved_lines(observed)

    lines |> Enum.uniq() |> Enum.sort() |> Enum.each(&IO.puts/1)

    # A step that raised means the telemetry lines above are incomplete. Say
    # which step, in the output and on stderr, and fail the run.
    if raised != [] do
      Enum.each(raised, fn line ->
        IO.puts(line)
        IO.puts(:stderr, line)
      end)

      System.halt(1)
    end
  end

  defp public_module?(module) do
    filter = Mix.Project.config()[:docs][:filter_modules]

    cond do
      System.get_env("ALL_MODULES") == "1" -> true
      is_function(filter, 2) -> filter.(module, %{})
      is_struct(filter, Regex) -> Regex.match?(filter, Atom.to_string(module))
      true -> true
    end
  end

  defp facts(module) do
    case Code.fetch_docs(module) do
      {:docs_v1, _anno, _lang, _fmt, :hidden, _meta, _docs} -> []
      {:docs_v1, _anno, _lang, _fmt, _moduledoc, _meta, docs} -> module_facts(module, docs)
      _ -> []
    end
  end

  defp module_facts(module, docs) do
    visible =
      for {{kind, name, arity}, _anno, _sig, doc, meta} <- docs, doc != :hidden do
        {kind, name, arity, Map.get(meta, :defaults, 0)}
      end

    shown? = fn kind, name, arity ->
      Enum.any?(visible, &match?({^kind, ^name, ^arity, _}, &1))
    end

    # A function with default arguments is documented once, at its full
    # arity; every shorter arity it exports is part of the public surface too.
    functions =
      for {kind, name, arity, defaults} <- visible,
          kind in [:function, :macro],
          shown <- (arity - defaults)..arity do
        "function       #{inspect(module)}.#{name}/#{shown} (#{kind})"
      end

    callbacks =
      for {:callback, name, arity, _} <- visible do
        "callback       #{inspect(module)}.#{name}/#{arity}"
      end

    types =
      for {:type, name, arity, _} <- visible do
        "type           #{inspect(module)}.#{name}/#{arity}"
      end

    type_defs =
      case Code.Typespec.fetch_types(module) do
        {:ok, defs} ->
          for {kind, {name, _body, args} = type} <- defs,
              kind in [:type, :opaque],
              shown?.(:type, name, length(args)) do
            text = type |> Code.Typespec.type_to_quoted() |> Macro.to_string()
            "typedef        #{inspect(module)}.#{name}/#{length(args)} :: #{squash(text)}"
          end

        :error ->
          []
      end

    callback_defs =
      case Code.Typespec.fetch_callbacks(module) do
        {:ok, defs} ->
          for {{name, arity}, spec_list} <- defs,
              shown?.(:callback, name, arity) or protocol_function?(module, name, arity),
              spec <- spec_list do
            text = name |> Code.Typespec.spec_to_quoted(spec) |> Macro.to_string()
            "callbackdef    #{inspect(module)}.#{name}/#{arity} :: #{squash(text)}"
          end

        :error ->
          []
      end

    specs =
      case Code.Typespec.fetch_specs(module) do
        {:ok, specs} ->
          for {{name, arity}, spec_list} <- specs,
              shown?.(:function, name, arity),
              spec <- spec_list do
            text = name |> Code.Typespec.spec_to_quoted(spec) |> Macro.to_string()
            "spec           #{inspect(module)}.#{name}/#{arity} :: #{squash(text)}"
          end

        :error ->
          []
      end

    struct_facts =
      if Code.ensure_loaded?(module) and function_exported?(module, :__struct__, 0) do
        fields = module.__struct__() |> Map.from_struct() |> Enum.sort()
        ["struct         #{inspect(module)} defstruct #{inspect(fields, limit: :infinity)}"]
      else
        []
      end

    ["module         #{inspect(module)}"] ++
      functions ++
      callbacks ++
      callback_defs ++ types ++ type_defs ++ specs ++ struct_facts ++ protocol_facts(module)
  end

  # The callback set is the contract with every backend author, so it gets
  # its own lines whatever the docs say about each function.
  defp protocol_facts(module) do
    for {name, arity} <- protocol_functions(module) do
      "protocol       #{inspect(module)} callback #{name}/#{arity}"
    end
  end

  defp protocol_function?(module, name, arity), do: {name, arity} in protocol_functions(module)

  defp protocol_functions(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :__protocol__, 1) do
      Enum.sort(module.__protocol__(:functions))
    else
      []
    end
  end

  defp impl_facts(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :__impl__, 1) do
      [
        "impl           #{inspect(module.__impl__(:protocol))} for #{inspect(module.__impl__(:for))}"
      ]
    else
      []
    end
  end

  # ── what `use VFS.Skeleton` gives a backend ───────────────────────────────

  # The defaults are injected by a macro, so no doc or spec lists them. Use
  # the macro in a throwaway module and read back what it defined.
  defp skeleton_facts do
    if Code.ensure_loaded?(VFS.Skeleton) and macro_exported?(VFS.Skeleton, :__using__, 1) do
      name = Module.concat(__MODULE__, SkeletonUser)
      body = quote(do: use(VFS.Skeleton))
      {:module, ^name, _bin, _} = Module.create(name, body, Macro.Env.location(__ENV__))

      for {fun, arity} <- Enum.sort(name.__info__(:functions)) do
        "skeleton       VFS.Skeleton default #{fun}/#{arity}"
      end
    else
      []
    end
  end

  # ── telemetry: what the docs promise ──────────────────────────────────────

  # `[op, suffix]` atom pairs for every `[:vfs, :op, :a | :b]` the `VFS`
  # moduledoc mentions.
  defp documented_events do
    for [op, suffixes] <- event_mentions(),
        suffix <- String.split(suffixes, "|"),
        suffix = String.trim(suffix),
        suffix =~ ~r/^:\w+$/,
        uniq: true do
      [:vfs, String.to_atom(op), suffix |> String.trim_leading(":") |> String.to_atom()]
    end
  end

  defp documented_lines do
    for event <- documented_events(), do: "telemetry-doc  #{inspect(event)}"
  end

  defp event_mentions do
    case Code.fetch_docs(VFS) do
      {:docs_v1, _, _, _, %{"en" => moduledoc}, _, _} ->
        Regex.scan(~r/\[:vfs, :(\w+), ([^\]]+)\]/, moduledoc, capture: :all_but_first)

      _ ->
        []
    end
  end

  # ── telemetry: what a fixed scenario emits ────────────────────────────────

  defp observe do
    {:ok, _} = Application.ensure_all_started(:telemetry)
    table = :ets.new(:api_surface_events, [:public, :duplicate_bag])
    :ok = :telemetry.attach_many("api-surface", candidate_events(), &__MODULE__.record/4, table)
    raised = scenario()
    :telemetry.detach("api-surface")
    {:ets.tab2list(table), raised}
  end

  defp observed_lines(observed) do
    for {event, measurements, metadata} <- observed do
      "telemetry      #{inspect(event)} measurements: #{inspect(measurements)} " <>
        "metadata: #{inspect(metadata)}"
    end
  end

  # The self-check. Every `:start` and `:stop` event the moduledoc documents
  # for a `VFS` helper must have been emitted by the scenario. One that was
  # not gets a line of its own, so a helper added without a scenario step
  # (or an event that stopped firing) is never silence. `[:vfs, :cache, _]`
  # comes from lazy backends, not helpers, and `:exception` needs a raise:
  # neither is expected here.
  defp unobserved_lines(observed) do
    seen = MapSet.new(observed, fn {event, _measurements, _metadata} -> event end)

    for [:vfs, op, suffix] = event <- documented_events(),
        op != :cache,
        suffix in [:start, :stop],
        not MapSet.member?(seen, event) do
      "telemetry-unobserved #{inspect(event)} is documented but the scenario did not emit it: " <>
        "add a step for it to api_surface.exs, or the event no longer fires"
    end
  end

  def record(event, measurements, metadata, table) do
    keys = fn map -> map |> Map.keys() |> Enum.sort() end
    :ets.insert(table, {event, keys.(measurements), keys.(metadata)})
  end

  # Every documented event, plus one per public `VFS` function name, so an
  # event that was added without being documented is still seen.
  defp candidate_events do
    by_function =
      for {name, _arity} <- VFS.__info__(:functions),
          not String.starts_with?(Atom.to_string(name), "__"),
          suffix <- [:start, :stop, :exception] do
        [:vfs, name, suffix]
      end

    Enum.uniq(documented_events() ++ by_function)
  end

  # Each step is `{function, arguments after the filesystem}`; a step whose
  # function this tree does not export is skipped, so the script runs under
  # an older tag. Every instrumented helper appears once succeeding and,
  # where it can fail, once failing. A new instrumented helper needs a step
  # here; until it has one, `unobserved_lines/1` says so.
  #
  # Returns one line per step that raised. The other steps still run.
  defp scenario do
    seed = %{"/a.txt" => "hello\n", "/dir/b.txt" => "b\n"}
    fs = VFS.mount(VFS.new(), "/", VFS.Memory.new(seed))
    other = VFS.mount(VFS.new(), "/", VFS.Memory.new(%{"/a.txt" => "changed\n"}))

    steps = [
      {:read_file, ["/a.txt"]},
      {:read_file, ["/missing"]},
      {:stream_read, ["/a.txt", []]},
      {:stream_read, ["/missing", []]},
      {:write_file, ["/new.txt", "x", []]},
      {:write_file, ["/dir", "x", []]},
      {:append_file, ["/a.txt", "more\n"]},
      {:append_file, ["/dir", "x"]},
      {:rename, ["/a.txt", "/renamed.txt"]},
      {:rename, ["/missing", "/elsewhere"]},
      {:mkdir, ["/made", []]},
      {:mkdir, ["/dir", []]},
      {:rm, ["/dir/b.txt", []]},
      {:rm, ["/missing", []]},
      {:walk, ["/", []]},
      {:materialize, [[]]},
      {:contents, [[]]},
      {:diff, [other, []]}
    ]

    steps
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {{fun, args}, number} ->
      arity = length(args) + 1

      if function_exported?(VFS, fun, arity) do
        step(fn -> drain(apply(VFS, fun, [fs | args])) end, "step #{number}, VFS.#{fun}/#{arity}")
      else
        []
      end
    end)
  end

  defp step(fun, label) do
    fun.()
    []
  rescue
    exception ->
      message = exception |> Exception.message() |> squash() |> String.slice(0, 300)
      ["scenario-raised #{label}: #{inspect(exception.__struct__)}: #{message}"]
  catch
    kind, reason ->
      ["scenario-raised #{label}: #{kind} #{inspect(reason, limit: 5)}"]
  end

  # `stream_read/3` and `walk/3` are lazy: nothing is emitted until the
  # stream is consumed.
  defp drain({:ok, value, _impl}), do: drain(value)
  defp drain(value) when is_function(value) or is_struct(value, Stream), do: Enum.each(value, & &1)
  defp drain(_other), do: :ok

  defp squash(text), do: String.replace(text, ~r/\s+/, " ")
end

ApiSurface.run()
