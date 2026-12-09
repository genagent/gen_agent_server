defmodule GenAgentServer.TwoClientTest do
  use ExUnit.Case, async: false

  alias GenAgentServer.{FakeBackend, MCP, Store}
  alias Snodo.Client

  @author "two-client-author"
  @listener Snodo.Transport.StreamableHTTP.Server

  @tag :tmp_dir
  test "two HTTP clients cancel, collect, and resume a named author", %{tmp_dir: dir} do
    FakeBackend.table()
    on_exit(fn -> GenAgent.stop(@author) end)

    path = Path.join(dir, "state.json")

    server_opts = [
      store: {Store.File, path: path},
      backends: %{"fake" => FakeBackend},
      base: %{"backend" => "fake", "options" => %{"working_dir" => dir}},
      personas: %{"author" => %{"options" => %{"persona_tag" => "author"}}},
      max_concurrent: 1
    ]

    admin_token = token()
    runner_token = token()
    listener_opts = [port: loopback_port(), token: admin_token, runner_token: runner_token]

    start_instance(server_opts, listener_opts)
    url = "http://127.0.0.1:#{listener_opts[:port]}/mcp"
    admin = connect(url, admin_token)
    runner = connect(url, runner_token)

    author = %{"agent" => @author, "persona" => "author", "runner_access" => true}
    assert %{"isError" => true} = request(runner, "agent_start", author)
    assert %{"agent" => @author} = call(admin, "agent_start", author)

    assert %{"name" => @author, "runner_access" => true} =
             call(runner, "agent_get", %{"agent" => @author})

    # Hold the author before it can process the dispatched turn. The scheduler
    # marks that job running and keeps the next one queued until we release it.
    pid = GenAgent.whereis(@author)
    :ok = :sys.suspend(pid)

    {running, cancelled, runner} =
      try do
        assert %{"id" => running, "status" => "running"} = submit(runner, "first draft")
        assert %{"id" => queued, "status" => "queued"} = submit(runner, "discard this draft")

        assert %{"job" => %{"id" => ^queued, "status" => "cancelled", "result" => nil}} =
                 call(runner, "job_cancel", %{"job_id" => queued})

        assert :ok = Client.close(runner)
        reconnected = connect(url, runner_token)

        assert %{"job" => %{"status" => "running"}} =
                 call(reconnected, "job_get", %{"job_id" => running})

        {running, queued, reconnected}
      after
        :ok = :sys.resume(pid)
      end

    assert %{
             "job" => %{
               "status" => "completed",
               "result" => %{
                 "session_id" => sid,
                 "text" => "[author] first draft | history=0 | first=-"
               }
             }
           } = call(runner, "job_wait", %{"job_id" => running, "wait_seconds" => 5})

    assert %{"session_id" => ^sid} = call(admin, "agent_get", %{"agent" => @author})

    for client <- [admin, runner] do
      assert %{"job" => %{"status" => "completed", "result" => %{"session_id" => ^sid}}} =
               call(client, "job_get", %{"job_id" => running})

      assert :ok = Client.close(client)
    end

    assert %{"agents" => %{@author => %{"session_id" => ^sid}}} =
             path |> File.read!() |> JSON.decode!()

    stop_supervised!(@listener)
    stop_supervised!(GenAgentServer)
    # Core's agent supervisor outlives the GAS instance in this VM. Stop the
    # old author too, as a full server process restart would.
    assert :ok = GenAgent.stop(@author)

    start_instance(server_opts, listener_opts)
    runner = connect(url, runner_token)

    try do
      assert %{"jobs" => []} = call(runner, "job_list", %{})

      for id <- [running, cancelled] do
        assert %{"isError" => true} = request(runner, "job_get", %{"job_id" => id})
      end

      assert %{"name" => @author, "runner_access" => true, "session_id" => ^sid} =
               call(runner, "agent_get", %{"agent" => @author})

      assert %{
               "status" => "completed",
               "result" => %{
                 "session_id" => ^sid,
                 "text" => "[author] revise the draft | history=1 | first=first draft"
               }
             } = submit(runner, "revise the draft", 5)
    after
      Client.close(runner)
    end
  end

  defp start_instance(server_opts, listener_opts) do
    start_supervised!({GenAgentServer, server_opts})
    start_supervised!(MCP.http_child_spec(listener_opts))
  end

  defp loopback_port do
    assert {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)
    port
  end

  defp token, do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

  defp connect(url, token) do
    assert {:ok, client} =
             Client.connect({:http, url},
               headers: [{"authorization", "Bearer " <> token}],
               timeout: 10_000
             )

    client
  end

  defp submit(client, prompt, wait_seconds \\ 0) do
    %{"job" => job} =
      call(client, "submit", %{
        "agent" => @author,
        "prompt" => prompt,
        "wait_seconds" => wait_seconds
      })

    job
  end

  defp call(client, tool, args) do
    assert %{"isError" => false, "structuredContent" => result} = request(client, tool, args)
    result
  end

  defp request(client, tool, args) do
    assert {:ok, result} = Client.call_tool(client, tool, args)
    result
  end
end
