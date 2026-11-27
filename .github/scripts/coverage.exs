# Runs the tests with coverage and summarises it. A run without a base lists
# every module. A run given a base commit lists the modules whose coverage
# changed. The summary goes to the job summary in GitHub Actions and to stdout
# anywhere else, and always to cover/summary.md.
#
#     elixir .github/scripts/coverage.exs [base]
#
# Exits with the status of the tests, or of the threshold in mix.exs.

defmodule Coverage do
  @export "coverage"

  def main(args) do
    {output, status} = measure(File.cwd!())
    IO.write(output)

    base =
      case args do
        [ref] when ref != "" -> measure_base(ref)
        _none -> nil
      end

    head = {parse(output), lines(File.cwd!())}
    head |> render(base) |> publish()
    System.halt(status)
  end

  # Exporting keeps the line counts, which the printed table leaves out. Mix
  # only prints that table, and applies the threshold, in a second step.
  defp measure(dir) do
    File.rm_rf!(Path.join(dir, "cover"))

    with {tests, 0} <- mix(dir, ["test", "--cover", "--export-coverage", @export]) do
      {report, status} = mix(dir, ["test.coverage"])
      {tests <> report, status}
    end
  end

  defp measure_base(ref) do
    sha = git(["rev-parse", "--short", ref])
    dir = Path.join(System.tmp_dir!(), "julep-coverage-#{sha}")
    git(["worktree", "add", "--force", "--detach", dir, ref])

    try do
      # Start from this checkout's dependencies so they are not fetched and
      # compiled a second time. The project itself is built fresh.
      for path <- ["deps", "_build"], File.dir?(path) do
        File.cp_r!(path, Path.join(dir, path))
      end

      File.rm_rf!(Path.join(dir, "_build/test/lib/julep"))
      mix(dir, ["deps.get"])

      {output, _status} = measure(dir)
      {sha, parse(output)}
    after
      git(["worktree", "remove", "--force", dir])
    end
  end

  defp mix(dir, args),
    do: System.cmd("mix", args, cd: dir, env: [{"MIX_ENV", "test"}], stderr_to_stdout: true)

  defp git(args) do
    {output, 0} = System.cmd("git", args, stderr_to_stdout: true)
    String.trim(output)
  end

  # Rows of the table Mix prints, including its Total row.
  defp parse(output) do
    for [_row, percentage, module] <-
          Regex.scan(~r/^\|\s+(\d+\.\d+)% \| (\S+)\s+\|$/m, output),
        into: %{} do
      {module, String.to_float(percentage)}
    end
  end

  # Covered and executable lines per module, from the exported data. There is
  # none when the tests did not get as far as running. Line 0 holds what the
  # compiler generated, which Mix leaves out as well.
  defp lines(dir) do
    path = Path.join(dir, "cover/#{@export}.coverdata")
    if File.exists?(path), do: count_lines(path), else: %{}
  end

  defp count_lines(path) do
    {:ok, quiet} = StringIO.open("")

    task =
      Task.async(fn ->
        # The cover server reports each analysis to its group leader.
        Process.group_leader(self(), quiet)
        {:ok, _pid} = :cover.start()
        :ok = :cover.import(to_charlist(path))
        {:result, lines, _failed} = :cover.analyse(:cover.imported_modules(), :coverage, :line)
        :cover.stop()
        lines
      end)

    for {{module, line}, {covered, _missed}} <- Task.await(task, :infinity),
        line != 0,
        reduce: %{} do
      counts ->
        Map.update(counts, inspect(module), {covered, 1}, fn {hit, all} ->
          {hit + covered, all + 1}
        end)
    end
  end

  defp render({%{"Total" => total} = head, lines}, {sha, %{"Total" => base_total} = base}) do
    modules = Enum.uniq(Map.keys(head) ++ Map.keys(base)) -- ["Total"]
    {unchanged, changed} = Enum.split_with(modules, &(head[&1] == base[&1]))

    if changed == [] do
      "Coverage #{percentage(total)}, unchanged from `#{sha}`.\n"
    else
      rows =
        changed
        |> Enum.map(&{&1, base[&1], head[&1]})
        |> Enum.sort_by(&order/1)
        |> Enum.map_join("\n", fn {module, was, now} ->
          "| #{module} | #{percentage(was)} | #{percentage(now)} | #{change(was, now)} | #{count(lines[module])} |"
        end)

      """
      ### Coverage #{percentage(total)} (#{change(base_total, total)})

      | Module | Base | Head | Change | Lines |
      |---|---|---|---|---|
      #{rows}

      #{plural(unchanged)} unchanged. Base is `#{sha}`.
      """
    end
  end

  defp render({%{"Total" => total} = head, lines}, _base) do
    rows =
      head
      |> Map.delete("Total")
      |> Enum.sort_by(fn {module, covered} -> {covered, module} end)
      |> Enum.map_join("\n", fn {module, covered} ->
        "| #{module} | #{percentage(covered)} | #{count(lines[module])} |"
      end)

    """
    ### Coverage #{percentage(total)}

    | Module | Coverage | Lines |
    |---|---|---|
    #{rows}
    | **Total** | **#{percentage(total)}** | **#{count(total(head, lines))}** |
    """
  end

  defp render(_head, _base), do: "### Coverage\n\nThe test output has no coverage table.\n"

  # Worst change first, then the modules only one side has.
  defp order({module, nil, _head}), do: {1, 0, module}
  defp order({module, _base, nil}), do: {1, 0, module}
  defp order({module, base, head}), do: {0, head - base, module}

  defp total(head, lines) do
    lines
    |> Map.take(Map.keys(head))
    |> Enum.reduce({0, 0}, fn {_module, {hit, all}}, {hits, alls} -> {hits + hit, alls + all} end)
  end

  # A module with nothing to execute, such as a struct, has no entry.
  defp count({hit, all}), do: "#{hit} / #{all}"
  defp count(nil), do: "-"

  defp plural([_one]), do: "1 module"
  defp plural(modules), do: "#{length(modules)} modules"

  defp change(base, head) when is_nil(base) or is_nil(head), do: ""
  defp change(base, head) when head < base, do: decimal(head - base)
  defp change(base, head), do: "+" <> decimal(head - base)

  defp publish(markdown) do
    File.mkdir_p!("cover")
    File.write!("cover/summary.md", markdown)

    case System.get_env("GITHUB_STEP_SUMMARY") do
      nil -> IO.puts(["\n", markdown])
      path -> File.write!(path, markdown, [:append])
    end
  end

  defp percentage(nil), do: "-"
  defp percentage(value), do: decimal(value) <> "%"

  defp decimal(value), do: :erlang.float_to_binary(value, decimals: 2)
end

Coverage.main(System.argv())
