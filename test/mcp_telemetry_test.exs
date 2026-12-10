defmodule GenAgentServer.MCPTelemetryTest do
  use ExUnit.Case, async: false

  @dispatch [:gen_agent_server, :mcp, :dispatch]
  @forward [:gen_agent_server, :mcp, :bridge, :forward]
  @init ~s({"jsonrpc":"2.0","id":"secret-id-7","method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"0"}}})
  @stateless %{
    "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
    "io.modelcontextprotocol/clientCapabilities" => %{}
  }
  @traceparent "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01"

  defmodule Sink do
    def handle_event(_e, _m, _md, pid), do: send(pid, :custom_sink)
  end

  def handle(event, measurements, metadata, pid),
    do: send(pid, {:telemetry, event, measurements, metadata})

  setup do
    # A private instance, so other agents are left alone.
    name = :"mcp_telemetry_#{System.unique_integer([:positive])}"
    previous = GenAgentServer.MCP.instance()

    start_supervised!(
      {GenAgentServer,
       name: name, backends: %{"fake" => GenAgentServer.FakeBackend}, base: %{"backend" => "fake"}}
    )

    GenAgentServer.MCP.put_instance(name)

    id = {__MODULE__, make_ref()}
    :ok = :telemetry.attach_many(id, [@dispatch, @forward], &__MODULE__.handle/4, self())

    on_exit(fn ->
      :telemetry.detach(id)
      GenAgentServer.MCP.put_instance(previous)
    end)

    :ok
  end

  # Dispatch and the handler run in the calling process, so events are already
  # in the mailbox when the call returns.
  defp events(name) do
    receive do
      {:telemetry, ^name, m, md} -> [{m, md} | events(name)]
    after
      0 -> []
    end
  end

  defp dispatch(method, params, extra \\ %{}) do
    raw = Map.merge(%{"jsonrpc" => "2.0", "id" => "req-secret", "method" => method}, extra)
    params = Map.update(params, "_meta", @stateless, &Map.merge(@stateless, &1))
    raw = Map.put(raw, "params", params)

    Snodo.Server.dispatch(GenAgentServer.MCP.runtime(), raw, %Snodo.Transport.Context{
      transport: :direct
    })
  end

  test "direct dispatch emits one content-free event; tool isError is not a JSON-RPC error" do
    params = %{"name" => "persona_list", "arguments" => %{"x" => "param-secret"}}
    assert {:ok, %{"result" => %{"content" => _}}} = dispatch("tools/call", params)

    assert [{%{duration: d}, meta}] = events(@dispatch)
    assert is_integer(d) and d >= 0

    assert meta == %{
             operation: "tools/call",
             tool: "persona_list",
             transport: :direct,
             outcome: :ok
           }

    # A tool failure is a successful JSON-RPC result carrying isError.
    params = %{"name" => "persona_get", "arguments" => %{"persona" => "missing-persona"}}
    assert {:ok, %{"result" => %{"isError" => true}}} = dispatch("tools/call", params)
    assert [{_, %{tool: "persona_get", outcome: :ok} = meta}] = events(@dispatch)
    refute Map.has_key?(meta, :error_code)
    refute inspect(meta) =~ "missing-persona"

    # A JSON-RPC error is reported as one, with its code.
    assert {:ok, %{"error" => %{"code" => code}}} = dispatch("tools/call", %{"name" => 1})
    assert [{_, %{outcome: :error, error_code: ^code}}] = events(@dispatch)
  end

  test "unknown tools, unlisted methods, ids and traces never reach metadata" do
    meta = %{"traceparent" => @traceparent, "tracestate" => "vendor=trace-secret"}

    dispatch("tools/call", %{"name" => "client-chosen-tool", "_meta" => meta})
    dispatch("vendor/evil-method", %{"_meta" => meta})

    assert [{_, %{operation: "tools/call", tool: :unknown} = a}, {_, %{operation: "other"} = b}] =
             events(@dispatch)

    assert (Map.keys(a) -- [:error_code]) |> Enum.sort() == [
             :operation,
             :outcome,
             :tool,
             :transport
           ]

    refute Map.has_key?(b, :tool)

    leaked = inspect([a, b])

    for s <- ["client-chosen-tool", "evil-method", "req-secret", "trace-secret", "0af7651916cd"],
        do: refute(leaked =~ s)
  end

  test "sink can be overridden or disabled" do
    runtime = fn opts -> GenAgentServer.MCP.runtime(opts) end
    raw = %{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"}
    ctx = %Snodo.Transport.Context{transport: :direct}

    Snodo.Server.dispatch(runtime.(instrumentation: nil), raw, ctx)
    refute_received {:telemetry, _, _, _}

    Snodo.Server.dispatch(runtime.(instrumentation: {Sink, self()}), raw, ctx)
    assert_received :custom_sink
    refute_received {:telemetry, _, _, _}
  end

  describe "HTTP and bridge" do
    @accept {"accept", "application/json, text/event-stream"}

    setup do
      {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(socket)
      :ok = :gen_tcp.close(socket)
      {mod, args} = GenAgentServer.MCP.http_child_spec(port: port, token: "s3cret")
      start_supervised!({mod, args})
      {:ok, url: "http://127.0.0.1:#{port}/mcp"}
    end

    test "one HTTP dispatch on success, none when auth refuses", %{url: url} do
      post = &GenAgentServer.MCP.HTTPPost.post(url, [@accept | &1], @init, 5_000)

      assert {:ok, 401, _, _} = post.([])
      assert {:ok, 401, _, _} = post.([{"authorization", "Bearer nope"}])
      refute_received {:telemetry, _, _, _}

      assert {:ok, 200, _, _} = post.([{"authorization", "Bearer s3cret"}])
      assert_receive {:telemetry, @dispatch, %{duration: _}, meta}
      assert %{operation: "initialize", outcome: :ok} = meta
      assert meta.transport in [:http, :streamable_http]
      refute inspect(meta) =~ "secret"
      refute_received {:telemetry, _, _, _}
    end

    # Keep the bridge linked to the task until teardown. A normal task exit
    # would leave the writer waiting on its closed StringIO indefinitely.
    defp run_bridge(url, token) do
      {:ok, io} = StringIO.open(@init <> "\n")

      caller = self()

      task =
        Task.async(fn ->
          Process.group_leader(self(), io)
          GenAgentServer.MCP.Bridge.run(url, token, request_timeout: 5_000)
          send(caller, {:bridge_done, self()})
          Process.sleep(:infinity)
        end)

      try do
        pid = task.pid
        assert_receive {:bridge_done, ^pid}, 10_000
      after
        Task.shutdown(task, :brutal_kill)
        StringIO.close(io)
      end
    end

    defp reply_once(response) do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listener)

      responder =
        Task.async(fn ->
          {:ok, socket} = :gen_tcp.accept(listener, 5_000)
          {:ok, _} = :gen_tcp.recv(socket, 0, 5_000)
          :ok = :gen_tcp.send(socket, response)
          :gen_tcp.close(socket)
        end)

      try do
        run_bridge("http://127.0.0.1:#{port}/mcp", nil)
        Task.await(responder)
      after
        :gen_tcp.close(listener)
      end
    end

    test "redirects are HTTP errors and malformed replies have no status label" do
      reply_once("HTTP/1.1 302 Found\r\nContent-Length: 0\r\n\r\n")
      assert [{_, %{status: 302, outcome: :http_error}}] = events(@forward)

      for line <- ["HTTP/1.1 600", "HTTP/1.1 12345", "HTTP/1.1 xyz", "garbage"] do
        reply_once(line <> "\r\n\r\n")
        assert [{_, %{status: nil, outcome: :transport_error}}] = events(@forward)
      end
    end

    test "bridge measures decoded chunks and reports invalid framing as a transport error" do
      head = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"
      reply_once(head <> "1 \t;ext=a\r\n{\r\n1\r\n}\r\n0\r\n\r\n")
      assert [{%{response_bytes: 2}, %{status: 200, outcome: :ok}}] = events(@forward)

      for bad <- ["xyz\r\n", "1\r\nx", "2\r\nx\r\n"] do
        reply_once(head <> bad)
        assert [{_, %{status: nil, outcome: :transport_error}}] = events(@forward)
      end
    end

    test "bridge forward is a separate event with sizes and status", %{url: url} do
      run_bridge(url, "s3cret")

      assert_receive {:telemetry, @forward, m, meta}
      assert m.request_bytes == byte_size(@init)
      assert m.response_bytes > 0 and m.duration >= 0
      assert meta == %{operation: "initialize", status: 200, outcome: :ok}

      # The server-side dispatch is its own event.
      assert_receive {:telemetry, @dispatch, _, %{operation: "initialize"}}

      run_bridge(url, "wrong-token")
      assert_receive {:telemetry, @forward, m, meta}
      assert meta == %{operation: "initialize", status: 401, outcome: :http_error}
      assert is_integer(m.response_bytes) and m.request_bytes == byte_size(@init)
      refute_received {:telemetry, @dispatch, _, _}
      refute inspect(meta) =~ "wrong-token"
    end

    test "bridge transport failure carries no reason" do
      run_bridge("http://127.0.0.1:1/mcp", "tok")

      assert_receive {:telemetry, @forward, %{request_bytes: n}, meta}
      assert n == byte_size(@init)
      assert meta == %{operation: "initialize", status: nil, outcome: :transport_error}
    end
  end
end
