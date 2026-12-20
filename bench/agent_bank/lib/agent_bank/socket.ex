defmodule AgentBank.Socket do
  @moduledoc """
  The bank's Unix socket, used by `priv/bank_client.py`.

  One JSON line in, one JSON line out: `{"token", "op", "args"}`. The
  caller is the agent the token was issued to. `op: "hook"` forwards a CLI
  hook to that agent's process and waits for its answer; it takes only the
  agent's hook token, and the other operations take only its agent token.
  """
  use GenServer

  alias AgentBank.Store

  @hook_timeout_ms 605_000

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The socket path."
  @spec path() :: Path.t()
  def path, do: :persistent_term.get({__MODULE__, :path})

  @impl true
  def init(nil) do
    dir = Path.join(System.tmp_dir!(), "agent_bank-#{System.pid()}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    path = Path.join(dir, "bank.sock")
    _ = File.rm(path)

    {:ok, listen} =
      :gen_tcp.listen(0, [
        :binary,
        packet: :line,
        active: false,
        ifaddr: {:local, path},
        buffer: 1_048_576
      ])

    File.chmod!(path, 0o600)
    :persistent_term.put({__MODULE__, :path}, path)
    spawn_link(fn -> accept(listen) end)
    {:ok, %{listen: listen, path: path}}
  end

  @impl true
  def terminate(_, s) do
    :gen_tcp.close(s.listen)
    File.rm(s.path)
  end

  defp accept(listen) do
    case :gen_tcp.accept(listen) do
      {:ok, sock} ->
        pid = spawn(fn -> serve() end)
        :ok = :gen_tcp.controlling_process(sock, pid)
        send(pid, {:sock, sock})
        accept(listen)

      {:error, :closed} ->
        :ok
    end
  end

  defp serve do
    receive do
      {:sock, sock} ->
        out =
          case :gen_tcp.recv(sock, 0, 10_000) do
            {:ok, line} -> handle(line)
            _ -> %{error: "no request"}
          end

        _ = :gen_tcp.send(sock, JSON.encode!(out) <> "\n")
        :gen_tcp.close(sock)
    after
      10_000 -> :ok
    end
  end

  @doc false
  def handle(line) do
    with {:ok, %{"token" => token, "op" => op} = req} <- JSON.decode(line),
         {name, kind} <- Store.token_owner(token),
         true <- op == "hook" == (kind == :hook) || :wrong_token do
      op(op, Map.get(req, "args") || %{}, name)
    else
      nil -> %{error: "unknown token"}
      :wrong_token -> %{error: "token not valid for this op"}
      _ -> %{error: "bad request"}
    end
  rescue
    e -> %{error: Exception.message(e)}
  end

  defp op("hook", %{"event" => event} = args, name) do
    case AgentBank.Agent.whereis(name) do
      nil ->
        %{output: ""}

      pid ->
        ref = make_ref()
        mon = Process.monitor(pid)
        send(pid, {:bank_hook, self(), ref, event, args["payload"] || %{}})

        receive do
          {:bank_reply, ^ref, out} ->
            Process.demonitor(mon, [:flush])
            %{output: out}

          {:DOWN, ^mon, :process, _, _} ->
            %{output: ""}
        after
          @hook_timeout_ms -> %{output: ""}
        end
    end
  end

  defp op("agent_prompt", a, name) do
    AgentBank.agent_prompt(a["to"], a["text"], as: name, reply_to_me: a["reply_to_me"] == true)
    |> result()
  end

  defp op("agent_wait", a, name),
    do: AgentBank.agent_wait(a["prompt_id"], 0, as: name) |> result()

  defp op("agent_status", a, name), do: AgentBank.agent_status(a["name"], as: name) |> result()
  defp op("agent_list", _a, name), do: AgentBank.agent_list(as: name) |> result()
  defp op("agent_stop", a, name), do: AgentBank.agent_stop(a["name"], as: name) |> result()

  defp op("agent_set", a, name),
    do: AgentBank.agent_set(a["name"], a["model"], a["effort"], as: name) |> result()

  defp op("agent_create", a, name) do
    spec = Map.take(a, ~w(name provider backend model effort cwd caps))
    AgentBank.agent_create(spec, as: name) |> result()
  end

  defp op(other, _a, _name), do: %{error: "unknown op #{other}"}

  defp result(:ok), do: %{ok: true}
  defp result({:ok, v}), do: %{ok: true, value: jsonable(v)}
  defp result({:pending, v}), do: %{ok: true, pending: true, value: jsonable(v)}
  defp result({:error, reason}), do: %{error: inspect(reason)}

  @doc false
  def jsonable(v) when is_map(v) and not is_struct(v),
    do: Map.new(v, fn {k, x} -> {to_string(k), jsonable(x)} end)

  def jsonable(v) when is_list(v), do: Enum.map(v, &jsonable/1)
  def jsonable(v) when is_tuple(v), do: inspect(v)
  def jsonable(v) when is_pid(v), do: inspect(v)
  def jsonable(v) when is_boolean(v) or is_nil(v) or is_number(v) or is_binary(v), do: v
  def jsonable(v) when is_atom(v), do: Atom.to_string(v)
  def jsonable(v), do: inspect(v)
end
