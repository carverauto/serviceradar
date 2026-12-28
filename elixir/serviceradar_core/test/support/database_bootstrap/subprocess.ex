defmodule ServiceRadar.Cluster.DatabaseBootstrapIntegrationTest.Subprocess do
  @moduledoc false

  import ExUnit.Assertions

  alias ServiceRadar.Cluster.DatabaseBootstrapIntegrationTest.Connection

  @result_prefix "BOOTSTRAP_RESULT:"

  def run_subprocess!(admin_url, database, subprocess_ca_file, code, extra_env) do
    env = Connection.subprocess_env(admin_url, database, subprocess_ca_file, extra_env)

    # `elixir -e`, not `mix run -e`.
    #
    # Mix needs a project: under Bazel the test runs in a sandbox that has the compiled
    # application on its code path but no mix.exs, and `mix run` aborts with
    #
    #   ** (Mix) Cannot execute "mix run" without a Mix.Project
    #
    # before it evaluates anything. Handing the parent's own code path to a plain `elixir`
    # gives the child exactly the applications this test already has loaded, which is what
    # `mix run --no-start` was being used for in the first place, and works the same under
    # `mix test` and under Bazel.
    code_paths = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])

    elixir =
      System.find_executable("elixir") ||
        flunk("elixir executable not found on PATH; cannot run the bootstrap subprocess")

    {output, status} =
      System.cmd(elixir, code_paths ++ ["-e", code],
        env: env,
        stderr_to_stdout: true,
        cd: File.cwd!()
      )

    assert status == 0, output

    output
    |> String.split("\n")
    |> Enum.find_value(fn line ->
      if String.starts_with?(line, @result_prefix) do
        line
        |> String.replace_prefix(@result_prefix, "")
        |> Jason.decode!()
      end
    end) || flunk("bootstrap result marker not found in output:\n#{output}")
  end
end
