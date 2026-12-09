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

    port = 40_000 + :rand.uniform(9_000)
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

  # A raw request, so Host and Origin can be set freely.
  defp raw(url, host, extra \\ []) do
    %URI{port: port} = URI.parse(url)
    {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])

    request =
      [
        "POST /mcp HTTP/1.1\r\n",
        if(host, do: "host: #{host}\r\n", else: ""),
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

  test "Origin is refused unless explicitly allowed; no Origin is fine", %{url: url} do
    port = URI.parse(url).port
    host = "127.0.0.1:#{port}"
    assert raw(url, host) == 200
    assert raw(url, host, [{"origin", "http://evil.example"}]) == 403
    assert raw(url, host, [{"origin", "null"}]) == 403
    assert raw(url, host, [{"origin", "http://localhost:#{port}"}]) == 403
  end

  test "an allowed origin passes, others still fail, and the token is still required" do
    port = 40_000 + :rand.uniform(9_000)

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

    accept = {"accept", "application/json, text/event-stream"}

    assert {:ok, 401, _, _} = HTTPPost.post(url, [accept], @init, 5_000)
  end

  test "an unauthenticated listener still checks Host and Origin" do
    port = 40_000 + :rand.uniform(9_000)
    {mod, args} = GenAgentServer.MCP.http_child_spec(port: port)
    start_supervised!({mod, args}, id: :open_listener)
    url = "http://127.0.0.1:#{port}/mcp"
    accept = {"accept", "application/json, text/event-stream"}
    assert {:ok, 200, _, _} = HTTPPost.post(url, [accept], @init, 5_000)
    assert raw(url, "evil.example:#{port}") == 403
  end

  test "unreachable server is an error, not a crash" do
    assert {:error, _} = HTTPPost.post("http://127.0.0.1:1/mcp", [], "{}", 2_000)
  end
end
