defmodule GenAgentServer.TestLoopback do
  @moduledoc false

  # The request gate needs a fixed port before the listener starts. Ask the
  # OS for a free port on the same interface, then release it for the gate.
  def port(family \\ :inet) do
    ip =
      case family do
        :inet -> {127, 0, 0, 1}
        :inet6 -> {0, 0, 0, 0, 0, 0, 0, 1}
      end

    {:ok, socket} = :gen_tcp.listen(0, [family, ip: ip])

    try do
      {:ok, port} = :inet.port(socket)
      port
    after
      :gen_tcp.close(socket)
    end
  end
end
