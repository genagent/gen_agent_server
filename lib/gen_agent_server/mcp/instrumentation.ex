defmodule GenAgentServer.MCP.Telemetry do
  @moduledoc false
  # Content-free MCP telemetry. Metadata is built only from fixed atoms,
  # integers, and catalog-bounded tool names. Raw methods, params, URLs, ids,
  # headers, credentials, traces and error content never reach it.
  # `:telemetry` is loaded lazily so the bridge works in a VM without it.

  @methods ~w(initialize ping server/discover tools/list tools/call prompts/list prompts/get
              resources/list resources/read resources/templates/list resources/subscribe
              resources/unsubscribe logging/setLevel completion/complete subscriptions/listen
              notifications/initialized notifications/cancelled)
  @transports [:direct, :http, :stdio, :streamable_http, :sse, :websocket, :test]

  def operation(m) when m in @methods, do: m
  def operation(:invalid), do: "invalid"
  def operation(_), do: "other"

  def transport(t) when t in @transports, do: t
  def transport(_), do: :other

  def execute(event, measurements, metadata) do
    if Code.ensure_loaded?(:telemetry), do: :telemetry.execute(event, measurements, metadata)
    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end
end

defmodule GenAgentServer.MCP.Instrumentation do
  @moduledoc """
  Snodo instrumentation sink for `GenAgentServer.MCP`.

  Turns Snodo's terminal dispatch events into one content-free
  `[:gen_agent_server, :mcp, :dispatch]` event per dispatch (direct, HTTP and
  stdio). Measurements: `:duration` (native monotonic units). Metadata:

    * `:operation` - an allowlisted MCP method, `"invalid"` or `"other"`
    * `:transport` - a known transport atom or `:other`
    * `:tool` - for `tools/call` only, a registered tool name or `:unknown`
    * `:outcome` - `:ok`, `:error` (JSON-RPC error), `:stream`, `:no_reply`
      or `:exception`
    * `:error_code` - the JSON-RPC integer code, on `:error`

  The outcome is the JSON-RPC outcome. Snodo does not report a tool result's
  `isError` to sinks, so a failed tool call still shows as `:ok`.

  Pass `instrumentation:` to `GenAgentServer.MCP.runtime/1` to replace the
  sink, or `instrumentation: nil` to disable it.
  """
  alias GenAgentServer.MCP.Telemetry

  @max_tool 128

  def handle_event([:snodo, :server, :dispatch, phase], measurements, metadata, _opts)
      when phase in [:stop, :exception] do
    op = Telemetry.operation(Map.get(metadata, :method))

    meta =
      %{
        operation: op,
        transport: Telemetry.transport(Map.get(metadata, :transport)),
        outcome: if(phase == :exception, do: :exception, else: outcome(metadata))
      }
      |> put_tool(op, metadata)
      |> put_code(metadata)

    Telemetry.execute(
      [:gen_agent_server, :mcp, :dispatch],
      %{duration: Map.get(measurements, :duration, 0)},
      meta
    )
  end

  def handle_event(_event, _measurements, _metadata, _opts), do: :ok

  defp outcome(%{outcome: o}) when o in [:ok, :error, :stream, :no_reply], do: o
  defp outcome(_), do: :ok

  defp put_tool(meta, "tools/call", %{component: name})
       when is_binary(name) and byte_size(name) <= @max_tool,
       do: Map.put(meta, :tool, name)

  defp put_tool(meta, "tools/call", _), do: Map.put(meta, :tool, :unknown)
  defp put_tool(meta, _op, _), do: meta

  defp put_code(%{outcome: :error} = meta, %{error_code: c}) when is_integer(c),
    do: Map.put(meta, :error_code, c)

  defp put_code(meta, _), do: meta
end
