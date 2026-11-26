# Runs the tests with coverage and summarises how coverage changed against a
# base commit. The summary goes to the job summary in GitHub Actions and to
# stdout anywhere else.
#
#     elixir .github/scripts/coverage.exs [base]
#
# Exits as `mix test --cover` does, so the threshold in mix.exs still gates.

defmodule Coverage do
  def main(args) do
    {output, status} = measure(File.cwd!())
    IO.write(output)

    base =
      case args do
        [ref] when ref != "" -> measure_base(ref)
        _none -> nil
      end

    output |> parse() |> render(base) |> publish()
    System.halt(status)
  end

  defp measure(dir) do
    System.cmd("mix", ["test", "--cover"],
      cd: dir,
      env: [{"MIX_ENV", "test"}],
      stderr_to_stdout: true
    )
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
      System.cmd("mix", ["deps.get"], cd: dir, env: [{"MIX_ENV", "test"}], stderr_to_stdout: true)

      {output, _status} = measure(dir)
      {sha, parse(output)}
    after
      git(["worktree", "remove", "--force", dir])
    end
  end

  defp git(args) do
    {output, 0} = System.cmd("git", args, stderr_to_stdout: true)
    String.trim(output)
  end

  # Rows of the table `mix test --cover` prints, including its Total row.
  defp parse(output) do
    for [_row, percentage, module] <-
          Regex.scan(~r/^\|\s+(\d+\.\d+)% \| (\S+)\s+\|$/m, output),
        into: %{} do
      {module, String.to_float(percentage)}
    end
  end

  defp render(%{"Total" => total} = head, {sha, %{"Total" => base_total} = base}) do
    modules = Enum.uniq(Map.keys(head) ++ Map.keys(base)) -- ["Total"]
    {unchanged, changed} = Enum.split_with(modules, &(head[&1] == base[&1]))

    if changed == [] do
      "Coverage #{percentage(total)}, unchanged from `#{sha}`.\n"
    else
      rows =
        changed
        |> Enum.map(&{&1, base[&1], head[&1]})
        |> Enum.sort_by(&order/1)
        |> Enum.map_join("\n", &row/1)

      """
      ### Coverage #{percentage(total)} (#{change(base_total, total)})

      | Module | Base | Head | Change |
      |---|---|---|---|
      #{rows}

      #{count(unchanged)} unchanged. Base is `#{sha}`.
      """
    end
  end

  defp render(%{"Total" => total}, _base), do: "### Coverage #{percentage(total)}\n"
  defp render(_head, _base), do: "### Coverage\n\nThe test output has no coverage table.\n"

  # Worst change first, then the modules only one side has.
  defp order({module, nil, _head}), do: {1, 0, module}
  defp order({module, _base, nil}), do: {1, 0, module}
  defp order({module, base, head}), do: {0, head - base, module}

  defp row({module, base, head}),
    do: "| #{module} | #{percentage(base)} | #{percentage(head)} | #{change(base, head)} |"

  defp count([_one]), do: "1 module"
  defp count(modules), do: "#{length(modules)} modules"

  defp change(base, head) when is_nil(base) or is_nil(head), do: ""
  defp change(base, head) when head < base, do: decimal(head - base)
  defp change(base, head), do: "+" <> decimal(head - base)

  defp publish(markdown) do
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
