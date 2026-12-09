GenAgentServer.FakeBackend.table()

# IPv6 tests are excluded (reported as excluded) only when the host has no IPv6
# loopback. Any other probe failure raises instead of hiding the tests.
ipv6_exclude =
  case :gen_tcp.listen(0, [:inet6, ip: {0, 0, 0, 0, 0, 0, 0, 1}]) do
    {:ok, sock} ->
      :gen_tcp.close(sock)
      []

    {:error, reason} when reason in [:eafnosupport, :eaddrnotavail, :einval, :enoprotoopt] ->
      [:ipv6]

    {:error, reason} ->
      raise "unexpected IPv6 probe failure: #{inspect(reason)}"
  end

ExUnit.start(capture_log: true, exclude: ipv6_exclude)
