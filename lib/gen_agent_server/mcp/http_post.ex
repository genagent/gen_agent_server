defmodule GenAgentServer.MCP.HTTPPost do
  @moduledoc false
  # Minimal HTTP/1.1 POST (one request per connection) for the stdio bridge.
  # Avoids :httpc, which is not usable on every OTP install. Handles
  # Content-Length, chunked and read-until-close bodies; http and https.

  @compile {:no_warn_undefined, [:ssl, :public_key]}
  @tls_apps [:asn1, :public_key, :ssl]

  @spec post(String.t(), [{String.t(), String.t()}], iodata(), timeout()) ::
          {:ok, non_neg_integer(), [{String.t(), String.t()}], binary()} | {:error, term()}
  def post(url, headers, body, timeout) do
    uri = URI.parse(url)

    with {:ok, transport} <- transport(uri),
         do: request(uri, headers, body, timeout, transport)
  end

  defp request(uri, headers, body, timeout, {mod, opts}) do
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
    with :ok <- tls_paths(),
         {:ok, _} <- Application.ensure_all_started(:ssl) do
      {:ok,
       {:ssl,
        [
          :binary,
          active: false,
          verify: :verify_peer,
          cacerts: :public_key.cacerts_get(),
          server_name_indication: String.to_charlist(host),
          customize_hostname_check: [
            match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
          ]
        ]}}
    end
  end

  defp transport(_), do: {:ok, {:gen_tcp, [:binary, active: false]}}

  # Mix prunes undeclared OTP applications from a minimal consumer's code
  # path. Restore only the bundled TLS libraries when HTTPS needs them.
  defp tls_paths do
    Enum.reduce_while(@tls_apps, :ok, fn app, :ok ->
      case ensure_tls_path(app) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp ensure_tls_path(app) do
    case :code.lib_dir(app) do
      path when is_list(path) -> :ok
      {:error, :bad_name} -> add_bundled_path(app)
    end
  end

  defp add_bundled_path(app) do
    root = List.to_string(:code.lib_dir())

    with path when is_binary(path) <- bundled_ebin(root, app, :application.get_key(app, :vsn)),
         true <- :code.add_pathz(String.to_charlist(path)) do
      :ok
    else
      _ -> {:error, {:tls_application_unavailable, app}}
    end
  end

  @doc false
  def bundled_ebin(root, app, {:ok, version}) do
    name = Atom.to_string(app)
    Enum.find([ebin(root, "#{name}-#{version}"), ebin(root, name)], &app_present?(&1, name))
  end

  def bundled_ebin(root, app, :undefined) do
    name = Atom.to_string(app)
    prefix = name <> "-"

    bundles =
      for dir <- list_bundles(root),
          String.starts_with?(dir, prefix),
          path = ebin(root, dir),
          app_present?(path, name) do
        {String.replace_prefix(dir, prefix, ""), path}
      end

    versions =
      for {version, path} <- bundles, Regex.match?(~r/^\d+(?:\.\d+)*$/, version) do
        {Enum.map(String.split(version, "."), &String.to_integer/1), path}
      end

    case Enum.max(versions, fn -> nil end) do
      {_version, path} -> path
      nil -> fallback_ebin(ebin(root, name), name, bundles)
    end
  end

  defp fallback_ebin(unversioned, name, bundles) do
    case {app_present?(unversioned, name), bundles} do
      {true, _} -> unversioned
      {false, [{_version, path}]} -> path
      {false, _} -> nil
    end
  end

  defp list_bundles(root) do
    case File.ls(root) do
      {:ok, dirs} -> dirs
      {:error, _} -> []
    end
  end

  defp ebin(root, dir), do: Path.join([root, dir, "ebin"])
  defp app_present?(path, name), do: File.regular?(Path.join(path, name <> ".app"))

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
    with [head, body] <- :binary.split(raw, "\r\n\r\n"),
         [status_line | header_lines] <- String.split(head, "\r\n"),
         [version, <<a, b, c>> = code | _]
         when version in ["HTTP/1.0", "HTTP/1.1"] and a in ?1..?5 and b in ?0..?9 and c in ?0..?9 <-
           String.split(status_line, " ", parts: 3) do
      headers =
        for l <- header_lines,
            [k, v] = String.split(l, ":", parts: 2),
            do: {String.downcase(k), String.trim(v)}

      if List.keyfind(headers, "transfer-encoding", 0) |> chunked?() do
        with {:ok, decoded} <- dechunk(body, []) do
          {:ok, String.to_integer(code), headers, decoded}
        end
      else
        {:ok, String.to_integer(code), headers, body}
      end
    else
      _ ->
        {:error, :malformed_response}
    end
  end

  defp chunked?({_, v}), do: String.contains?(String.downcase(v), "chunked")
  defp chunked?(nil), do: false

  defp dechunk(data, acc) do
    with [size_line, rest] <- :binary.split(data, "\r\n"),
         [digits | _] <- :binary.split(size_line, ";"),
         {size, ""} when size >= 0 and size <= byte_size(rest) <-
           Integer.parse(String.trim_trailing(digits), 16) do
      case rest do
        _ when size == 0 -> {:ok, IO.iodata_to_binary(Enum.reverse(acc))}
        <<chunk::binary-size(^size), "\r\n", tail::binary>> -> dechunk(tail, [chunk | acc])
        _ -> {:error, :malformed_response}
      end
    else
      _ -> {:error, :malformed_response}
    end
  end
end
