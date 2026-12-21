defmodule GenAgentServer.HTTPTest do
  use ExUnit.Case, async: false
  alias GenAgentServer.MCP.HTTPPost

  @init ~s({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"0"}}})

  setup do
    for {n, _} <- GenAgent.list(), do: GenAgent.stop(n)

    start_supervised!(
      {GenAgentServer,
       backends: %{"fake" => GenAgentServer.FakeBackend}, base: %{"backend" => "fake"}}
    )

    port = GenAgentServer.TestLoopback.port()
    {mod, args} = GenAgentServer.MCP.http_child_spec(port: port, token: "s3cret")
    start_supervised!({mod, args})
    {:ok, url: "http://127.0.0.1:#{port}/mcp"}
  end

  test "bearer gate and HTTP client", %{url: url} do
    accept = {"accept", "application/json, text/event-stream"}
    assert {:ok, 401, _, _} = HTTPPost.post(url, [accept], @init, 5_000)

    assert {:ok, 401, _, _} =
             HTTPPost.post(url, [accept, {"authorization", "Bearer nope"}], @init, 5_000)

    assert {:ok, 200, _, body} =
             HTTPPost.post(url, [accept, {"authorization", "Bearer s3cret"}], @init, 5_000)

    assert %{"result" => %{"serverInfo" => %{"name" => "gen-agent-server"}}} = JSON.decode!(body)
  end

  # Run the actual stdio loop in a separate VM so that input stays open
  # while the bridge writes asynchronous replies.
  defp bridge(url) do
    Port.open({:spawn_executable, System.find_executable("elixir")}, [
      :binary,
      {:line, 1_000_000},
      args: [
        "--erl",
        "+S 2:2",
        "-pa",
        Application.app_dir(:gen_agent_server, "ebin"),
        "-pa",
        Application.app_dir(:snodo, "ebin"),
        "-e",
        ~s|GenAgentServer.MCP.Bridge.run("#{url}", "s3cret")|
      ]
    ])
  end

  defp call_bridge(port, msg) do
    assert Port.command(port, [JSON.encode!(msg), ?\n])
    assert_receive {^port, {:data, {:eol, reply}}}, 5_000
    JSON.decode!(reply)
  end

  test "the bridge mirrors stateless discovery, list and named tool requests", %{url: url} do
    port = bridge(url)

    meta = %{
      "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
      "io.modelcontextprotocol/clientCapabilities" => %{}
    }

    call = fn id, method, params ->
      call_bridge(port, %{
        "jsonrpc" => "2.0",
        "id" => id,
        "method" => method,
        "params" => Map.put(params, "_meta", meta)
      })
    end

    assert %{"result" => %{"supportedVersions" => _}} = call.(1, "server/discover", %{})
    assert %{"result" => %{"tools" => [_ | _]}} = call.(2, "tools/list", %{})

    assert %{"result" => %{"content" => [_ | _]}} =
             call.(3, "tools/call", %{"name" => "persona_list", "arguments" => %{}})

    # Never forward an unsafe method. A name can be encoded, so it must
    # survive the HTTP mirror check intact and reach the tool lookup.
    assert %{
             "error" => %{
               "code" => -32_020,
               "message" => "Missing or repeated required header: mcp-protocol-version"
             }
           } =
             call.(4, "tools/list\r\nx-injected: yes", %{})

    name = "unknown\r\nx-injected: yes"
    expected = "Unknown tool: " <> name

    assert %{"error" => %{"code" => -32_602, "message" => ^expected}} =
             call.(5, "tools/call", %{"name" => name})

    Port.close(port)
  end

  test "the bridge still remembers the version from legacy initialize", %{url: url} do
    port = bridge(url)

    assert %{"result" => %{"protocolVersion" => "2025-06-18"}} =
             call_bridge(port, JSON.decode!(@init))

    assert %{"result" => %{"tools" => [_ | _]}} =
             call_bridge(port, %{
               "jsonrpc" => "2.0",
               "id" => 2,
               "method" => "tools/list",
               "params" => %{}
             })

    Port.close(port)
  end

  test "embedded listeners select a local catalog and the bridge mirrors it", %{url: unfiltered} do
    port = GenAgentServer.TestLoopback.port()

    listener =
      GenAgentServer.MCP.http_child_spec(
        port: port,
        token: "s3cret",
        tools: %{"allow" => ~w(persona_list run), "deny" => ["run"]}
      )

    start_supervised!(listener, id: :filtered_listener)
    bridge = bridge("http://127.0.0.1:#{port}/mcp")

    try do
      assert %{"result" => %{"protocolVersion" => "2025-06-18"}} =
               call_bridge(bridge, JSON.decode!(@init))

      assert %{"result" => %{"tools" => [%{"name" => "persona_list"}]}} =
               call_bridge(bridge, %{
                 "jsonrpc" => "2.0",
                 "id" => 2,
                 "method" => "tools/list",
                 "params" => %{}
               })

      assert %{"error" => %{"message" => "Unknown tool: run"}} =
               call_bridge(bridge, %{
                 "jsonrpc" => "2.0",
                 "id" => 3,
                 "method" => "tools/call",
                 "params" => %{"name" => "run", "arguments" => %{}}
               })

      assert {:ok, client} =
               Snodo.Client.connect({:http, unfiltered},
                 headers: [{"authorization", "Bearer s3cret"}]
               )

      assert {:ok, tools} = Snodo.Client.list_tools(client)
      assert Enum.any?(tools, &(&1["name"] == "run"))
      Snodo.Client.close(client)
    after
      Port.close(bridge)
    end
  end

  # A raw request, so Host and Origin can be set freely.
  defp raw(url, host, extra \\ []) do
    %URI{port: port} = URI.parse(url)
    {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])

    request =
      [
        "POST /mcp HTTP/1.1\r\n",
        for(h <- List.wrap(host), do: "host: #{h}\r\n"),
        "content-type: application/json\r\naccept: application/json, text/event-stream\r\n",
        "authorization: Bearer s3cret\r\n",
        Enum.map(extra, fn {k, v} -> "#{k}: #{v}\r\n" end),
        "content-length: #{byte_size(@init)}\r\nconnection: close\r\n\r\n",
        @init
      ]

    :ok = :gen_tcp.send(sock, request)
    {:ok, data} = :gen_tcp.recv(sock, 0, 5_000)
    :gen_tcp.close(sock)
    [_, status] = Regex.run(~r{^HTTP/1.1 (\d+)}, data)
    String.to_integer(status)
  end

  test "Host must be the bound address or localhost with the bound port", %{url: url} do
    port = URI.parse(url).port
    assert raw(url, "127.0.0.1:#{port}") == 200
    assert raw(url, "localhost:#{port}") == 200
    assert raw(url, "LocalHost:#{port}") == 200

    for host <- [
          "evil.example:#{port}",
          "evil.example",
          "127.0.0.1",
          "localhost",
          "127.0.0.1:#{port + 1}",
          "localhost:#{port + 1}",
          "127.0.0.1.evil.example:#{port}",
          nil
        ] do
      assert raw(url, host) == 403, "Host #{inspect(host)} should be refused"
    end
  end

  test "malformed Host values are refused with 403, never a crash", %{url: url} do
    port = URI.parse(url).port

    for host <- [
          "::1:#{port}",
          "[::1]]:#{port}",
          "[[::1]]:#{port}",
          "[::1:#{port}",
          "",
          "garbage",
          ":",
          ":#{port}",
          "[]:#{port}",
          "127.0.0.1:",
          "127.0.0.1:#{port}x",
          "127.0.0.1:99999999999999999999",
          "a b:#{port}",
          <<0xFF>> <> "127.0.0.1:#{port}",
          "127.0.0.1" <> <<0xFF>> <> ":#{port}",
          "[" <> <<0xFF>> <> "::1]:#{port}",
          "localhost" <> <<0xC3>> <> ":#{port}"
        ] do
      assert raw(url, host) == 403, "Host #{inspect(host)} should be refused"
    end

    # Hostile bytes in Origin are refused too.
    assert raw(url, "127.0.0.1:#{port}", [{"origin", "http://" <> <<0xFF>>}]) == 403

    # The listener is still healthy afterwards.
    assert raw(url, "127.0.0.1:#{port}") == 200
  end

  test "Origin is refused unless explicitly allowed; no Origin is fine", %{url: url} do
    port = URI.parse(url).port
    host = "127.0.0.1:#{port}"
    assert raw(url, host) == 200
    assert raw(url, host, [{"origin", "http://evil.example"}]) == 403
    assert raw(url, host, [{"origin", "null"}]) == 403
    assert raw(url, host, [{"origin", "http://localhost:#{port}"}]) == 403
  end

  test "an allowed origin passes, others still fail, and the token is still required" do
    port = GenAgentServer.TestLoopback.port()

    {mod, args} =
      GenAgentServer.MCP.http_child_spec(
        port: port,
        token: "s3cret",
        allowed_origins: ["http://app.example:3000"]
      )

    start_supervised!({mod, args}, id: :origin_listener)
    url = "http://127.0.0.1:#{port}/mcp"
    host = "127.0.0.1:#{port}"
    assert raw(url, host, [{"origin", "http://app.example:3000"}]) == 200
    assert raw(url, host, [{"origin", "HTTP://APP.example:3000"}]) == 200
    assert raw(url, host, [{"origin", "http://other.example"}]) == 403

    # A single allowed Origin is admitted; the same Origin twice is ambiguous.
    one = {"origin", "http://app.example:3000"}
    assert raw(url, host, [one]) == 200
    assert raw(url, host, [one, one]) == 403

    accept = {"accept", "application/json, text/event-stream"}

    assert {:ok, 401, _, _} = HTTPPost.post(url, [accept], @init, 5_000)
  end

  test "an unauthenticated listener still checks Host and Origin" do
    port = GenAgentServer.TestLoopback.port()
    {mod, args} = GenAgentServer.MCP.http_child_spec(port: port)
    start_supervised!({mod, args}, id: :open_listener)
    url = "http://127.0.0.1:#{port}/mcp"
    accept = {"accept", "application/json, text/event-stream"}
    assert {:ok, 200, _, _} = HTTPPost.post(url, [accept], @init, 5_000)
    assert raw(url, "evil.example:#{port}") == 403
  end

  test "exactly one Host header is required", %{url: url} do
    port = URI.parse(url).port
    good = "127.0.0.1:#{port}"
    assert raw(url, [good, good]) == 403
    assert raw(url, [good, "evil.example"]) == 403
    assert raw(url, ["evil.example", good]) == 403
  end

  test "token combinations are validated for every entry point" do
    base = [port: 4790]

    assert_raise ArgumentError, ~r/requires token/, fn ->
      GenAgentServer.MCP.http_child_spec(base ++ [runner_token: "r"])
    end

    assert_raise ArgumentError, ~r/must differ/, fn ->
      GenAgentServer.MCP.http_child_spec(base ++ [token: "x", runner_token: "x"])
    end

    # The gate initializer enforces the same rules when used directly.
    assert_raise ArgumentError, ~r/requires token/, fn ->
      GenAgentServer.MCP.RequestGate.init([port: 1, runner_token: "r"], %{path: "/mcp"})
    end

    assert_raise ArgumentError, ~r/must differ/, fn ->
      GenAgentServer.MCP.RequestGate.init(
        [port: 1, token: "x", runner_token: "x"],
        %{path: "/mcp"}
      )
    end
  end

  test "an ephemeral port is refused" do
    assert_raise ArgumentError, ~r/fixed port/, fn ->
      GenAgentServer.MCP.http_child_spec(port: 0, token: "x")
    end
  end

  describe "IPv6 loopback" do
    # Excluded by test_helper.exs only when the host has no IPv6 loopback.
    @describetag :ipv6

    test "the bridge client connects, equivalent Host spellings match, IPv6 origins are allowed" do
      port = GenAgentServer.TestLoopback.port(:inet6)

      {mod, args} =
        GenAgentServer.MCP.http_child_spec(
          ip: {0, 0, 0, 0, 0, 0, 0, 1},
          port: port,
          token: "s3cret",
          allowed_origins: ["http://[::1]:3000"]
        )

      start_supervised!({mod, args}, id: :v6_listener)
      url = "http://[::1]:#{port}/mcp"

      headers = [
        {"accept", "application/json, text/event-stream"},
        {"authorization", "Bearer s3cret"}
      ]

      assert {:ok, 200, _, _} = HTTPPost.post(url, headers, @init, 5_000)

      # The same address spelled out in full (compared as an address).
      expanded = "http://[0:0:0:0:0:0:0:1]:#{port}/mcp"
      assert {:ok, 200, _, _} = HTTPPost.post(expanded, headers, @init, 5_000)

      assert {:ok, 200, _, _} =
               HTTPPost.post(url, [{"origin", "http://[::1]:3000"} | headers], @init, 5_000)

      assert {:ok, 403, _, _} =
               HTTPPost.post(url, [{"origin", "http://[::1]:3001"} | headers], @init, 5_000)
    end
  end

  test "unreachable server is an error, not a crash" do
    assert {:error, _} = HTTPPost.post("http://127.0.0.1:1/mcp", [], "{}", 2_000)
  end
end
