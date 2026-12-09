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

  test "unreachable server is an error, not a crash" do
    assert {:error, _} = HTTPPost.post("http://127.0.0.1:1/mcp", [], "{}", 2_000)
  end
end
