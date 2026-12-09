defmodule GenAgentServer.LauncherTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir
  @script Path.expand("../plugin/bin/gen-agent-server", __DIR__)
  @project Path.expand("..", __DIR__)

  # Copy only plugin/bin, as a marketplace install does.
  defp installed_launcher(dir) do
    bin = Path.join([dir, "cache", "plugin", "bin"])
    File.mkdir_p!(bin)
    target = Path.join(bin, "gen-agent-server")
    File.cp!(@script, target)
    File.chmod!(target, 0o755)
    target
  end

  # A `mix` that records its arguments and working directory.
  defp stub_mix(dir) do
    bin = Path.join(dir, "stubbin")
    log = Path.join(dir, "mix.log")
    File.mkdir_p!(bin)
    mix = Path.join(bin, "mix")
    File.write!(mix, "#!/bin/sh\necho \"$PWD :: $*\" >> \"#{log}\"\n")
    File.chmod!(mix, 0o755)
    {bin, log}
  end

  defp run(script, dir, env) do
    {bin, _log} = stub_mix(dir)
    path = bin <> ":" <> System.get_env("PATH")

    System.cmd("sh", [script, "--flag"],
      env: [{"PATH", path}, {"GEN_AGENT_SERVER_HOME", nil}] ++ env,
      stderr_to_stdout: true
    )
  end

  test "an installed copy without the project explains GEN_AGENT_SERVER_HOME", %{tmp_dir: dir} do
    {out, status} = run(installed_launcher(dir), dir, [])
    assert status == 1
    assert out =~ "GEN_AGENT_SERVER_HOME"
    assert out =~ "marketplace"
  end

  test "GEN_AGENT_SERVER_HOME must point at the project", %{tmp_dir: dir} do
    {out, status} = run(installed_launcher(dir), dir, [{"GEN_AGENT_SERVER_HOME", dir}])
    assert status == 1
    assert out =~ "is not a gen_agent_server checkout"
  end

  test "GEN_AGENT_SERVER_HOME launches the project from an installed copy", %{tmp_dir: dir} do
    {_out, 0} = run(installed_launcher(dir), dir, [{"GEN_AGENT_SERVER_HOME", @project}])
    log = File.read!(Path.join(dir, "mix.log"))
    assert log =~ "#{@project} :: gen_agent_server.serve --flag"
  end

  test "a checkout finds its own project without configuration", %{tmp_dir: dir} do
    {_out, 0} = run(@script, dir, [])
    assert File.read!(Path.join(dir, "mix.log")) =~ "#{@project} :: gen_agent_server.serve --flag"
  end

  test "missing deps run mix deps.get first", %{tmp_dir: dir} do
    project = Path.join(dir, "project")
    File.mkdir_p!(Path.join(project, "lib"))
    File.write!(Path.join(project, "mix.exs"), "defmodule X do\n  app: :gen_agent_server\nend\n")

    {_out, 0} = run(installed_launcher(dir), dir, [{"GEN_AGENT_SERVER_HOME", project}])
    log = dir |> Path.join("mix.log") |> File.read!() |> String.split("\n", trim: true)

    assert Enum.map(log, &(&1 |> String.split(" :: ") |> List.last())) ==
             ["deps.get", "compile", "gen_agent_server.serve --flag"]
  end
end
