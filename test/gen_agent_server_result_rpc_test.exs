defmodule GenAgentServer.ResultRPCTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  alias GenAgentServer.Ops

  defmodule DualTimeout do
    @behaviour GenAgentServer.Extension

    @impl true
    def operations do
      wait = Ops.opt("wait_ms", :integer, "Result wait in milliseconds")
      integer = Ops.opt("timeout_ms", :integer, "Operation timeout in milliseconds")
      text = Ops.opt("timeout_ms", :string, "Extension timeout option")

      for {name, params} <- [
            {"dual_timeout", [wait, integer]},
            {"text_timeout", [wait, text]},
            {"text_timeout_only", [text]}
          ] do
        Ops.op(name, "Exercise both RPC timeout flags", false, params, fn _ -> {:ok, %{}} end)
      end
    end
  end

  setup do
    release = Path.join(System.tmp_dir!(), "result-rpc-#{System.unique_integer([:positive])}")

    File.write!(
      release,
      "#!/bin/sh\nprintf '{\"ok\":true,\"data\":{\"status\":\"pending\"}}\\n'\n"
    )

    File.chmod!(release, 0o755)
    old = System.get_env("GEN_AGENT_SERVER_RELEASE_BIN")
    System.put_env("GEN_AGENT_SERVER_RELEASE_BIN", release)

    Code.ensure_loaded!(Ops.Remote)
    :erlang.trace_pattern({Ops.Remote, :call, 4}, true, [])

    on_exit(fn ->
      :erlang.trace_pattern({Ops.Remote, :call, 4}, false, [])
      File.rm!(release)

      if old,
        do: System.put_env("GEN_AGENT_SERVER_RELEASE_BIN", old),
        else: System.delete_env("GEN_AGENT_SERVER_RELEASE_BIN")
    end)

    %{release: release}
  end

  test "remote ops forwards a wait plus the RPC margin", %{release: release} do
    for {flags, wait_args, expected} <- [
          {[], %{}, 30_000},
          {["--wait_ms", "600000"], %{"wait_ms" => 600_000}, 630_000},
          {["--wait-ms", "10"], %{"wait_ms" => 10}, 30_010},
          {["--wait-ms", "600001"], %{"wait_ms" => 600_001}, 30_000}
        ] do
      assert assert_rpc_timeout(release, "result", ["--id", "id" | flags], expected) ==
               Map.put(wait_args, "id", "id")
    end
  end

  test "remote ask forwards the explicit or default timeout plus the RPC margin", %{
    release: release
  } do
    flags = ["--agent", "echo", "--prompt", "test"]
    args = %{"agent" => "echo", "prompt" => "test"}
    assert assert_rpc_timeout(release, "ask", flags, 3_630_000) == args

    assert assert_rpc_timeout(release, "ask", flags ++ ["--timeout_ms", "120000"], 150_000) ==
             Map.put(args, "timeout_ms", 120_000)
  end

  test "remote extension ops use the longer of wait_ms and timeout_ms", %{release: release} do
    extensions = Application.get_env(:gen_agent_server, :extensions, [])
    Application.put_env(:gen_agent_server, :extensions, [DualTimeout | extensions])
    on_exit(fn -> Application.put_env(:gen_agent_server, :extensions, extensions) end)

    for {flags, expected} <- [
          {[], 30_000},
          {["--wait_ms", "1000"], 31_000},
          {["--timeout_ms", "120000"], 150_000},
          {["--wait_ms", "1000", "--timeout_ms", "120000"], 150_000},
          {["--wait_ms", "600000", "--timeout_ms", "1000"], 630_000}
        ] do
      assert_rpc_timeout(release, "dual_timeout", flags, expected)
    end

    assert %{"timeout_ms" => -30_000} =
             assert_rpc_timeout(release, "dual_timeout", ["--timeout_ms=-30000"], 30_000)

    assert %{"timeout_ms" => "infinity"} =
             assert_rpc_timeout(
               release,
               "text_timeout",
               ["--wait_ms=1000", "--timeout_ms=infinity"],
               31_000
             )

    assert assert_rpc_timeout(release, "text_timeout", ["--wait_ms=1000"], 31_000) == %{
             "wait_ms" => 1000
           }

    assert assert_rpc_timeout(release, "text_timeout_only", [], 3_630_000) == %{}
  end

  defp assert_rpc_timeout(release, name, flags, expected) do
    task =
      Task.async(fn ->
        receive do
          :go ->
            capture_io(fn -> Mix.Tasks.GenAgentServer.Ops.run([name, "--remote" | flags]) end)
        end
      end)

    pid = task.pid
    :erlang.trace(pid, true, [:call, {:tracer, self()}])
    send(pid, :go)

    assert_receive {:trace, ^pid, :call,
                    {Ops.Remote, :call, [^release, ^name, args, [timeout_ms: timeout]]}},
                   1_000

    assert timeout == expected
    assert Task.await(task) =~ "pending"
    args
  end
end
