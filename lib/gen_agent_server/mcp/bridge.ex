defmodule GenAgentServer.MCP.Bridge do
  @moduledoc """
  A stdio MCP endpoint that forwards every message to a remote Streamable HTTP
  MCP server (for example a long-running `mix gen_agent_server.serve --http`).

  This lets one launcher serve both modes: an MCP client that only speaks
  stdio (or a plugin that wants a fixed command) can attach to a shared,
  persistent runner. The bridge carries legacy session headers or mirrors
  stateless request metadata into HTTP headers. Requests are
  forwarded concurrently; responses are written to stdout by a single writer,
  one JSON message per line.
  """
  require Logger

  alias GenAgentServer.MCP.HTTPPost

  @doc "Run until stdin closes. `token` may be nil."
  def run(url, token, opts \\ []) do
    ctx = %{
      url: url,
      token: token,
      timeout: Keyword.get(opts, :request_timeout, 660_000),
      state: :ets.new(:bridge_state, [:public, :set]),
      writer: spawn_link(fn -> write_loop() end)
    }

    read_loop(ctx)
  end

  defp read_loop(ctx) do
    case IO.binread(:stdio, :line) do
      :eof ->
        :ok

      {:error, _} ->
        :ok

      line ->
        line = String.trim(line)
        if line != "", do: dispatch(ctx, line)
        read_loop(ctx)
    end
  end

  defp dispatch(ctx, line) do
    case JSON.decode(line) do
      # initialize must settle (it fixes the protocol version) before anything else.
      {:ok, %{"method" => "initialize"} = msg} -> forward(ctx, line, msg)
      {:ok, msg} when is_map(msg) -> spawn(fn -> forward(ctx, line, msg) end)
      _ -> Logger.error("bridge: dropping unparseable line")
    end
  end

  defp forward(ctx, body, msg) do
    headers =
      [{"accept", "application/json, text/event-stream"}] ++
        protocol_headers(ctx, msg) ++
        if(ctx.token, do: [{"authorization", "Bearer " <> ctx.token}], else: [])

    started = System.monotonic_time()
    result = HTTPPost.post(ctx.url, headers, body, ctx.timeout)
    telemetry(result, started, body, msg)

    case result do
      {:ok, status, resp_headers, resp_body} ->
        remember(ctx, resp_headers, msg, resp_body)
        emit(ctx, status, resp_headers, resp_body, msg)

      {:error, reason} ->
        error_reply(
          ctx,
          msg,
          "gen_agent_server bridge: #{GenAgentServer.PublicError.describe(reason)}"
        )
    end
  end

  # One terminal event per forwarded request: the sizes of the bodies as sent
  # and received, nothing from their content.
  defp telemetry(result, started, body, msg) do
    {status, outcome, resp_bytes} =
      case result do
        {:ok, s, _h, b} when s in 200..299 -> {s, :ok, byte_size(b)}
        {:ok, s, _h, b} -> {s, :http_error, byte_size(b)}
        _ -> {nil, :transport_error, 0}
      end

    GenAgentServer.MCP.Telemetry.execute(
      [:gen_agent_server, :mcp, :bridge, :forward],
      %{
        duration: System.monotonic_time() - started,
        request_bytes: byte_size(body),
        response_bytes: resp_bytes
      },
      %{
        operation: GenAgentServer.MCP.Telemetry.operation(msg["method"]),
        status: status,
        outcome: outcome
      }
    )
  end

  # Stateless clients start with server/discover and never negotiate a
  # session. The HTTP transport requires mirrors of fields in each request.
  defp protocol_headers(_ctx, %{
         "method" => method,
         "params" =>
           %{"_meta" => %{"io.modelcontextprotocol/protocolVersion" => "2026-07-28"}} = params
       })
       when is_binary(method) do
    # HTTPPost writes raw headers. Leave invalid methods to the server's
    # missing-header check instead of copying control characters to the wire.
    if Regex.match?(~r/\A[!-~]+\z/, method) do
      [{"mcp-protocol-version", "2026-07-28"}, {"mcp-method", method}] ++
        name_header(method, params)
    else
      []
    end
  end

  defp protocol_headers(ctx, _msg) do
    header(ctx, :version, "mcp-protocol-version") ++ header(ctx, :session, "mcp-session-id")
  end

  defp name_header(method, params) do
    name =
      case method do
        "resources/read" -> params["uri"]
        m when m in ["tools/call", "prompts/get"] -> params["name"]
        _ -> nil
      end

    if is_binary(name), do: [{"mcp-name", encode_name(name)}], else: []
  end

  # The bridge can be used without installing the optional server dependency.
  if Code.ensure_loaded?(Snodo.Client.HTTP) do
    defp encode_name(name), do: Snodo.Client.HTTP.encode_sentinel(name)
  else
    defp encode_name(name), do: "=?base64?" <> Base.encode64(name) <> "?="
  end

  # Notifications get 202/204 and no body: nothing to relay.
  defp emit(_ctx, status, _headers, _body, msg)
       when status in [202, 204] and not is_map_key(msg, "id"),
       do: :ok

  defp emit(ctx, status, headers, body, msg) do
    ctype = Enum.find_value(headers, "", fn {k, v} -> k == "content-type" && v end)

    cond do
      String.starts_with?(ctype, "text/event-stream") ->
        for "data:" <> data <- String.split(body, ["\r\n", "\n"]),
            (d = String.trim(data)) != "",
            do: send(ctx.writer, {:line, d})

      body != "" and status < 500 and status != 401 ->
        send(ctx.writer, {:line, String.trim_trailing(body)})

      true ->
        hint = if status == 401, do: " (check GEN_AGENT_SERVER_TOKEN_FILE)", else: ""
        error_reply(ctx, msg, "gen_agent_server bridge: HTTP #{status}#{hint}")
    end
  end

  defp error_reply(ctx, %{"id" => id}, message) do
    reply = %{
      "jsonrpc" => "2.0",
      "id" => id,
      "error" => %{"code" => -32_603, "message" => message}
    }

    send(ctx.writer, {:line, JSON.encode!(reply)})
  end

  defp error_reply(_ctx, _msg, message), do: Logger.error(message)

  defp remember(ctx, headers, msg, body) do
    sid = Enum.find_value(headers, fn {k, v} -> k == "mcp-session-id" && v end)
    if sid, do: :ets.insert(ctx.state, {:session, sid})

    if msg["method"] == "initialize" do
      case JSON.decode(body) do
        {:ok, %{"result" => %{"protocolVersion" => v}}} -> :ets.insert(ctx.state, {:version, v})
        _ -> :ok
      end
    end
  end

  defp header(ctx, key, name) do
    case :ets.lookup(ctx.state, key) do
      [{_, v}] -> [{name, v}]
      [] -> []
    end
  end

  defp write_loop do
    receive do
      {:line, line} ->
        IO.binwrite(:stdio, [line, ?\n])
        write_loop()
    end
  end
end
