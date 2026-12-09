defmodule GenAgentServer.MCP.HTTPPost do
  @moduledoc false
  # Minimal HTTP/1.1 POST (one request per connection) for the stdio bridge.
  # Avoids :httpc, which is not usable on every OTP install. Handles
  # Content-Length, chunked and read-until-close bodies; http and https.

  @spec post(String.t(), [{String.t(), String.t()}], iodata(), timeout()) ::
          {:ok, non_neg_integer(), [{String.t(), String.t()}], binary()} | {:error, term()}
  def post(url, headers, body, timeout) do
    uri = URI.parse(url)
    {mod, opts} = transport(uri)
    port = uri.port || if(uri.scheme == "https", do: 443, else: 80)
    path = (uri.path || "/") <> if(uri.query, do: "?" <> uri.query, else: "")
    body = IO.iodata_to_binary(body)

    request = [
      "POST ",
      path,
      " HTTP/1.1\r\n",
      "host: ",
      if(String.contains?(uri.host, ":"), do: ["[", uri.host, "]"], else: uri.host),
      ":",
      Integer.to_string(port),
      "\r\n",
      "content-type: application/json\r\n",
      "content-length: ",
      Integer.to_string(byte_size(body)),
      "\r\n",
      "connection: close\r\n",
      Enum.map(headers, fn {k, v} -> [k, ": ", v, "\r\n"] end),
      "\r\n",
      body
    ]

    {address, opts} =
      case :inet.parse_ipv6strict_address(String.to_charlist(uri.host)) do
        {:ok, ip6} -> {ip6, [:inet6 | opts]}
        _ -> {String.to_charlist(uri.host), opts}
      end

    with {:ok, sock} <- mod.connect(address, port, opts, 10_000) do
      try do
        with :ok <- mod.send(sock, request),
             {:ok, raw} <- recv_all(mod, sock, [], deadline(timeout)) do
          parse(raw)
        end
      after
        mod.close(sock)
      end
    end
  end

  defp transport(%URI{scheme: "https", host: host}) do
    {:ok, _} = Application.ensure_all_started(:ssl)

    {:ssl,
     [
       :binary,
       active: false,
       verify: :verify_peer,
       cacerts: :public_key.cacerts_get(),
       server_name_indication: String.to_charlist(host),
       customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
     ]}
  end

  defp transport(_), do: {:gen_tcp, [:binary, active: false]}

  defp deadline(timeout), do: System.monotonic_time(:millisecond) + timeout

  defp recv_all(mod, sock, acc, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    case mod.recv(sock, 0, remaining) do
      {:ok, data} -> recv_all(mod, sock, [acc, data], deadline)
      {:error, :closed} -> {:ok, IO.iodata_to_binary(acc)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp parse(raw) do
    case :binary.split(raw, "\r\n\r\n") do
      [head, body] ->
        [status_line | header_lines] = String.split(head, "\r\n")
        [_, code | _] = String.split(status_line, " ", parts: 3)

        headers =
          for l <- header_lines,
              [k, v] = String.split(l, ":", parts: 2),
              do: {String.downcase(k), String.trim(v)}

        body =
          if List.keyfind(headers, "transfer-encoding", 0) |> chunked?(),
            do: dechunk(body, []),
            else: body

        {:ok, String.to_integer(code), headers, body}

      _ ->
        {:error, :malformed_response}
    end
  end

  defp chunked?({_, v}), do: String.contains?(String.downcase(v), "chunked")
  defp chunked?(nil), do: false

  defp dechunk(data, acc) do
    case :binary.split(data, "\r\n") do
      [size_line, rest] ->
        size = size_line |> String.split(";") |> hd() |> String.trim() |> String.to_integer(16)

        if size == 0 or byte_size(rest) < size,
          do: IO.iodata_to_binary(acc),
          else:
            dechunk(binary_part(rest, size + 2, max(byte_size(rest) - size - 2, 0)), [
              acc,
              binary_part(rest, 0, size)
            ])

      _ ->
        IO.iodata_to_binary(acc)
    end
  end
end
