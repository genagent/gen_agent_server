defmodule GenAgentServer.MCP.Bridge do
  @moduledoc """
  A stdio MCP endpoint that forwards every message to a remote Streamable HTTP
  MCP server (for example a long-running `mix gen_agent_server.serve --http`).

  This lets one launcher serve both modes: an MCP client that only speaks
  stdio (or a plugin that wants a fixed command) can attach to a shared,
  persistent runner. Requests are forwarded concurrently; responses are
  written to stdout by a single writer, one JSON message per line.
  """
  require Logger

  @doc "Run until stdin closes. `token` may be nil."
  def run(url, token, opts \\ []) do
    {:ok, _} = Application.ensure_all_started(:inets)
    {:ok, _} = Application.ensure_all_started(:ssl)
    timeout = Keyword.get(opts, :request_timeout, 660_000)
    state = :ets.new(:bridge_state, [:public, :set])
    writer = spawn_link(fn -> write_loop() end)

    read_loop(%{
      url: String.to_charlist(url),
      token: token,
      timeout: timeout,
      state: state,
      writer: writer
    })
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
    msg = JSON.decode!(line)

    # initialize must settle (it fixes the protocol version) before anything else.
    if msg["method"] == "initialize",
      do: forward(ctx, line, msg),
      else: spawn(fn -> forward(ctx, line, msg) end)
  rescue
    _ -> Logger.error("bridge: dropping unparseable line")
  end

  defp forward(ctx, body, msg) do
    headers =
      [{~c"accept", ~c"application/json, text/event-stream"}] ++
        header(ctx, :version, ~c"mcp-protocol-version") ++
        header(ctx, :session, ~c"mcp-session-id") ++
        if(ctx.token,
          do: [{~c"authorization", String.to_charlist("Bearer " <> ctx.token)}],
          else: []
        )

    request = {ctx.url, headers, ~c"application/json", body}

    case :httpc.request(:post, request, [timeout: ctx.timeout, connect_timeout: 10_000],
           body_format: :binary
         ) do
      {:ok, {{_, status, _}, resp_headers, resp_body}} ->
        remember(ctx, resp_headers, msg, resp_body)
        emit(ctx, status, resp_headers, resp_body, msg)

      {:error, reason} ->
        error_reply(ctx, msg, "gen_agent_server bridge: #{inspect(reason)}")
    end
  end

  defp emit(_ctx, status, _h, _body, msg) when status in [202, 204] and not is_map_key(msg, "id"),
    do: :ok

  defp emit(ctx, status, headers, body, msg) do
    ctype =
      headers |> Enum.find_value(~c"", fn {k, v} -> k == ~c"content-type" && v end) |> to_string()

    cond do
      String.starts_with?(ctype, "text/event-stream") ->
        for "data:" <> data <- String.split(body, ["\r\n", "\n"]),
            (d = String.trim(data)) != "",
            do: send(ctx.writer, {:line, d})

      body != "" and status < 500 and status != 401 ->
        send(ctx.writer, {:line, body})

      true ->
        error_reply(
          ctx,
          msg,
          "gen_agent_server bridge: HTTP #{status}#{if status == 401, do: " (check the token)", else: ""}"
        )
    end
  end

  defp error_reply(ctx, %{"id" => id}, message),
    do:
      send(
        ctx.writer,
        {:line,
         JSON.encode!(%{
           "jsonrpc" => "2.0",
           "id" => id,
           "error" => %{"code" => -32603, "message" => message}
         })}
      )

  defp error_reply(_ctx, _msg, message), do: Logger.error(message)

  defp remember(ctx, headers, msg, body) do
    if sid = Enum.find_value(headers, fn {k, v} -> k == ~c"mcp-session-id" && v end),
      do: :ets.insert(ctx.state, {:session, sid})

    if msg["method"] == "initialize" do
      case JSON.decode(body) do
        {:ok, %{"result" => %{"protocolVersion" => v}}} ->
          :ets.insert(ctx.state, {:version, String.to_charlist(v)})

        _ ->
          :ok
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
