defmodule GenAgentServer.RemoteTest do
  use ExUnit.Case, async: false

  alias GenAgentServer.Remote

  setup do
    dir = Path.join(System.tmp_dir!(), "gen-agent-rpc-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  test "cancel envelopes tolerate preceding release logs without changing acknowledgements or errors" do
    for status <- ["cancelled", "cancelled_unconfirmed"] do
      data = %{"instance" => "review", "id" => "inv-test", "status" => status}
      envelope = Jason.encode!(%{"ok" => true, "data" => data})

      for prefix <- ["", "release log\nsecond log\n"] do
        assert {:ok, json} = Remote.decode_response(prefix <> envelope <> "\n")
        assert Jason.decode!(json) == data
      end
    end

    for code <- ["not_found", "already_finished"] do
      envelope = Jason.encode!(%{"ok" => false, "error" => %{"code" => code, "message" => code}})
      expected = "#{code}: #{code}"
      assert {:error, ^expected} = Remote.decode_response(envelope)
      assert {:error, ^expected} = Remote.decode_response("release log\n" <> envelope <> "\n")
    end
  end

  test "legacy remote text, errors and invalid responses keep their shapes" do
    for pretty <- [false, true] do
      assert {:ok, "echo: first\nsecond"} =
               Remote.decode_response(
                 Jason.encode!(%{"ok" => "echo: first\nsecond"}, pretty: pretty)
               )

      assert {:error, "invocation missing"} =
               Remote.decode_response(
                 Jason.encode!(%{"error" => "invocation missing"}, pretty: pretty)
               )
    end

    for output <- ["", "release log\nnot JSON\n", ~s({"ok":false})] do
      assert {:error, :invalid_response} = Remote.decode_response(output)
    end
  end

  test "a slow RPC within its configured bound succeeds", %{dir: dir} do
    release = script(dir, "slow", "sleep 0.1\nprintf 'ready\\n'")
    assert {"ready\n", 0} = Remote.run(release, ["status"], timeout_ms: 1_000)
  end

  test "an RPC budget above the BEAM receive limit still allows a reply", %{dir: dir} do
    release = script(dir, "slow", "sleep 0.1\nprintf 'ready\\n'")
    assert {"ready\n", 0} = Remote.run(release, ["status"], timeout_ms: 5_000_000_000)
  end

  test "control and ask commands use separate wait limits", %{dir: dir} do
    release = script(dir, "slow", "sleep 0.1\nprintf 'ready\\n'")
    old_control = System.get_env("GEN_AGENT_SERVER_RPC_TIMEOUT_MS")
    old_ask = System.get_env("GEN_AGENT_SERVER_ASK_RPC_TIMEOUT_MS")
    System.put_env("GEN_AGENT_SERVER_RPC_TIMEOUT_MS", "30")
    System.put_env("GEN_AGENT_SERVER_ASK_RPC_TIMEOUT_MS", "1000")

    try do
      assert {:error, :timeout} = Remote.run(release, ["status"])
      assert {"ready\n", 0} = Remote.run(release, ["ask", "codex", "prompt"])

      assert {"ready\n", 0} =
               Remote.run(release, ["--instance", "work", "ask", "codex", "prompt"])
    after
      restore_env("GEN_AGENT_SERVER_RPC_TIMEOUT_MS", old_control)
      restore_env("GEN_AGENT_SERVER_ASK_RPC_TIMEOUT_MS", old_ask)
    end
  end

  test "result wait extends the remote CLI control timeout", %{dir: dir} do
    release = script(dir, "waiting-result", "sleep 0.1\nprintf 'ready\\n'")
    old = System.get_env("GEN_AGENT_SERVER_RPC_TIMEOUT_MS")
    System.put_env("GEN_AGENT_SERVER_RPC_TIMEOUT_MS", "1")

    try do
      for prefix <- [[], ["--instance", "work"]] do
        assert {"ready\n", 0} = Remote.run(release, prefix ++ ["result", "id", "--wait", "100"])
      end
    after
      restore_env("GEN_AGENT_SERVER_RPC_TIMEOUT_MS", old)
    end
  end

  test "timeout terminates the RPC and its child process", %{dir: dir} do
    child_file = Path.join(dir, "child.pid")

    release =
      script(dir, "stalled", "sleep 60 &\necho $! > #{child_file}\nwait")

    assert {:error, :timeout} =
             Remote.run(release, ["invoke", "codex", "prompt"], timeout_ms: 200)

    child_pid = child_file |> File.read!() |> String.trim() |> String.to_integer()

    assert eventually(fn -> not running?(child_pid) end)
  end

  test "timeout escalates for a child that ignores TERM", %{dir: dir} do
    child_file = Path.join(dir, "term-resistant.pid")

    release =
      script(dir, "term-resistant", "trap '' TERM\nsleep 60 &\necho $! > #{child_file}\nwait")

    assert {:error, :timeout} = Remote.run(release, ["status"], timeout_ms: 200)
    child_pid = child_file |> File.read!() |> String.trim() |> String.to_integer()
    assert eventually(fn -> not running?(child_pid) end)
  end

  test "the remote task reports an actionable timeout", %{dir: dir} do
    release = script(dir, "stalled", "sleep 60")
    old_release = System.get_env("GEN_AGENT_SERVER_RELEASE_BIN")
    old_timeout = System.get_env("GEN_AGENT_SERVER_RPC_TIMEOUT_MS")
    old_ask_timeout = System.get_env("GEN_AGENT_SERVER_ASK_RPC_TIMEOUT_MS")
    System.put_env("GEN_AGENT_SERVER_RELEASE_BIN", release)
    System.put_env("GEN_AGENT_SERVER_RPC_TIMEOUT_MS", "30")
    System.put_env("GEN_AGENT_SERVER_ASK_RPC_TIMEOUT_MS", "30")

    try do
      assert_raise Mix.Error, ~r/server RPC timed out; check release connectivity and logs/, fn ->
        Mix.Tasks.GenAgentServer.Remote.run(["status"])
      end

      assert_raise Mix.Error, ~r/server ask RPC timed out; use invoke followed by result/, fn ->
        Mix.Tasks.GenAgentServer.Remote.run(["ask", "codex", "prompt"])
      end

      assert_raise Mix.Error, ~r/server invoke RPC timed out before an ID was returned/, fn ->
        Mix.Tasks.GenAgentServer.Remote.run(["invoke", "codex", "prompt"])
      end

      assert_raise Mix.Error,
                   ~r/cancellation acknowledgement is unknown; do not retry automatically/,
                   fn ->
                     Mix.Tasks.GenAgentServer.Remote.run([
                       "--instance",
                       "work",
                       "cancel",
                       "inv-test"
                     ])
                   end
    after
      restore_env("GEN_AGENT_SERVER_RELEASE_BIN", old_release)
      restore_env("GEN_AGENT_SERVER_RPC_TIMEOUT_MS", old_timeout)
      restore_env("GEN_AGENT_SERVER_ASK_RPC_TIMEOUT_MS", old_ask_timeout)
    end
  end

  test "invalid explicit timeout does not spawn the release", %{dir: dir} do
    marker = Path.join(dir, "spawned")
    release = script(dir, "marker", "touch #{marker}\nsleep 60")

    assert_raise ArgumentError, ~r/timeout_ms must be a positive integer/, fn ->
      Remote.run(release, ["status"], timeout_ms: nil)
    end

    refute File.exists?(marker)
  end

  defp script(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/sh\n#{body}\n")
    File.chmod!(path, 0o755)
    path
  end

  defp running?(pid) do
    case System.cmd("ps", ["-o", "stat=", "-p", Integer.to_string(pid)], stderr_to_stdout: true) do
      {status, 0} -> not String.starts_with?(String.trim(status), "Z")
      {"", _} -> false
      {error, _} -> raise "could not inspect child process: #{error}"
    end
  end

  defp eventually(fun, attempts \\ 20)
  defp eventually(fun, 0), do: fun.()

  defp eventually(fun, attempts) do
    if fun.() do
      true
    else
      Process.sleep(25)
      eventually(fun, attempts - 1)
    end
  end

  defp restore_env(key, nil), do: System.delete_env(key)
  defp restore_env(key, value), do: System.put_env(key, value)
end
