# Evaluates every `*.exs` file in a directory against the compiled :vfs
# application and prints one stable line per file: the value the file
# evaluates to, or the exception module and message. Run it once under the
# last release tag and once under the candidate, then diff the two outputs.
#
#     mise exec -- mix run .claude/skills/prepare-release/behavior_probe.exs PROBE_DIR > out.txt
#
# Run it in the default (:dev) environment, and do not pass --no-start: the
# telemetry helper needs the :telemetry app.
#
# A probe is a small Elixir script whose last expression is what it wants to
# observe. `Probe` (defined below) is in scope in every probe:
#
#     # mkdir_existing.exs: what does mkdir say about a directory that exists?
#     fs = Probe.fs(%{"/dir/a.txt" => "a"})
#     Probe.result(VFS.mkdir(fs, "/dir"))
#     # => {:error, :eexist, "/dir", "/", ":eexist at /dir"}
#
#   Probe.fs(seed)        a mount table with one VFS.Memory mounted at "/"
#   Probe.result(term)    an op's return value without the parts that differ
#                         between runs: the threaded-back impl is dropped, a
#                         %VFS.Error{} becomes {:error, kind, path, mount,
#                         message}, a %VFS.Stat{} loses its mtime, a stream is
#                         read to a list. Apply it to everything you return.
#   Probe.events(fun)     runs `fun` and returns {result, events}: each
#                         `[:vfs, _, _]` event it emitted, with its sorted
#                         measurement and metadata keys
#   Probe.message(fun)    runs `fun` and returns {:raised, module, message},
#                         for the ArgumentError text hosts match on
#
# Keep each probe small and deterministic: no clocks, no `inspect` of a
# backend struct (it carries mtimes), no map-order-dependent output beyond
# what `inspect` sorts. A probe that calls a function the tag does not have
# raises UndefinedFunctionError under the tag, which is the difference you
# want to see.
#
# Nothing is truncated: a line is the whole value, however long, because two
# values that differ only past a cut-off would print as the same line. Keep
# probes small so the lines stay readable.
#
# The output format is deliberately dull so that `diff` is the only tool needed.

defmodule Probe do
  @moduledoc false

  @suffixes [:start, :stop, :exception]

  def fs(seed \\ %{}), do: VFS.mount(VFS.new(), "/", VFS.Memory.new(seed))

  def result({:ok, impl}) when is_struct(impl), do: :ok
  def result({:ok, value, _impl}), do: {:ok, result(value)}
  def result({:error, %VFS.Error{} = e}), do: {:error, e.kind, e.path, e.mount, e.message}
  def result({bool, impl}) when is_boolean(bool) and is_struct(impl), do: bool
  def result(%VFS.Stat{} = stat), do: stat |> Map.from_struct() |> Map.delete(:mtime) |> result()
  def result(%MapSet{} = set), do: {:set, set |> MapSet.to_list() |> Enum.sort()}
  def result(%Stream{} = stream), do: stream |> Enum.to_list() |> result()
  def result(fun) when is_function(fun, 2), do: fun |> Enum.to_list() |> result()
  def result(list) when is_list(list), do: Enum.map(list, &result/1)

  def result(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> result() |> List.to_tuple()

  def result(map) when is_map(map) and not is_struct(map), do: Map.new(map, &result/1)
  def result(other), do: other

  def events(fun) do
    {:ok, _} = Application.ensure_all_started(:telemetry)
    id = {:behavior_probe, make_ref()}
    table = :ets.new(:behavior_probe_events, [:public, :ordered_set])
    :ok = :telemetry.attach_many(id, event_names(), &__MODULE__.record/4, table)

    try do
      value = fun.()

      {result(value),
       for({_n, event, measured, meta} <- :ets.tab2list(table), do: {event, measured, meta})}
    after
      :telemetry.detach(id)
    end
  end

  def record(event, measurements, metadata, table) do
    keys = fn map -> map |> Map.keys() |> Enum.sort() end
    :ets.insert(table, {:ets.info(table, :size), event, keys.(measurements), keys.(metadata)})
  end

  def message(fun) do
    fun.()
    :did_not_raise
  rescue
    exception -> {:raised, exception.__struct__, Exception.message(exception)}
  end

  defp event_names do
    ops = for {name, _arity} <- VFS.__info__(:functions), not internal?(name), do: name

    for(op <- Enum.uniq(ops), suffix <- @suffixes, do: [:vfs, op, suffix]) ++
      [[:vfs, :cache, :hit], [:vfs, :cache, :miss]]
  end

  defp internal?(name), do: name |> Atom.to_string() |> String.starts_with?("__")
end

defmodule BehaviorProbe do
  @moduledoc false

  def run([dir]) do
    case dir |> Path.join("*.exs") |> Path.wildcard() |> Enum.sort() do
      [] ->
        IO.puts(:stderr, "no *.exs probes in #{dir}")
        System.halt(2)

      paths ->
        Enum.each(paths, fn path ->
          IO.puts("#{Path.basename(path, ".exs")} => #{outcome(path)}")
        end)
    end
  end

  def run(_) do
    IO.puts(:stderr, "usage: behavior_probe.exs PROBE_DIR")
    System.halt(2)
  end

  defp outcome(path) do
    task = Task.async(fn -> evaluate(path) end)

    case Task.yield(task, 10_000) || Task.shutdown(task, :brutal_kill) do
      {:ok, text} -> text
      nil -> "TIMEOUT after 10s"
      {:exit, reason} -> "EXIT #{inspect(reason, limit: 5)}"
    end
  end

  defp evaluate(path) do
    {value, _binding} = Code.eval_file(path)

    "ok " <>
      inspect(value,
        limit: :infinity,
        printable_limit: :infinity,
        width: :infinity,
        custom_options: [sort_maps: true]
      )
  rescue
    exception ->
      message =
        exception
        |> Exception.message()
        |> String.replace(~r/\s*\n\s*/, " | ")

      "raise #{inspect(exception.__struct__)}: #{message}"
  catch
    kind, reason -> "#{kind} #{inspect(reason, limit: 5)}"
  end
end

BehaviorProbe.run(System.argv())
