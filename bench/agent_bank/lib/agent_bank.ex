defmodule AgentBank do
  @moduledoc """
  A flat bank of named Claude and Codex agents. See the README.

  Every operation takes `as:`, the caller: `:operator` (default) or an agent
  name. Agents reach these operations through the `bank` MCP server, where
  the caller is taken from the token, never from the arguments.
  """

  alias AgentBank.{Agent, Store}

  @max_wait_ms 30_000
  @default_caps %{prompt: [], create: false, stop: false}

  @type caller :: :operator | String.t()

  @doc "Create an agent."
  @spec agent_create(map() | keyword(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def agent_create(spec, opts \\ []) do
    spec = normalize_spec(Map.new(spec))

    with :ok <- check_spec(spec),
         :ok <- authorize(caller(opts), {:create, spec.caps}) do
      spec = Map.put(spec, :incarnation, System.unique_integer([:positive, :monotonic]))
      if Agent.whereis(spec.name), do: {:error, :name_taken}, else: start(spec)
    end
  end

  defp start(spec) do
    case DynamicSupervisor.start_child(AgentBank.AgentSupervisor, {Agent, spec}) do
      {:ok, _} -> {:ok, spec.name}
      {:error, {:already_started, _}} -> {:error, :name_taken}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Queue a prompt. Returns at once."
  @spec agent_prompt(String.t(), String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def agent_prompt(to, text, opts \\ []) do
    from = caller(opts)

    with :ok <- authorize(from, {:prompt, to}),
         pid when is_pid(pid) <- Agent.whereis(to) || {:error, :not_found} do
      rec =
        new_record(to, text, from, Keyword.get(opts, :reply_to_me, false) and from != :operator)
        |> Map.put(:from_inc, from != :operator && Agent.incarnation(from))

      :ok = Agent.enqueue(pid, rec)
      {:ok, rec.id}
    end
  end

  @doc false
  # A reply-as-prompt: queued on `to` from `from`, without a caps check (the
  # original prompt was checked). Only the incarnation `to_inc` that sent the
  # original prompt gets it, and the enqueue does not block the caller, so
  # two agents replying to each other (or one to itself) cannot deadlock.
  def deliver(to, to_inc, text, from, source_id) do
    case Agent.lookup(to) do
      {pid, ^to_inc} ->
        rec = new_record(to, text, from, false) |> Map.put(:reply_of, source_id)
        Store.put(rec)
        Agent.enqueue_async(pid, rec)
        {:ok, rec.id}

      _ ->
        {:error, :recipient_stopped}
    end
  end

  defp new_record(to, text, from, reply_to_me) do
    %{
      id: Store.next_id(),
      to: to,
      from: from,
      from_inc: nil,
      text: text,
      reply_to_me: reply_to_me,
      status: :queued,
      reply: nil,
      error: nil,
      usage: nil,
      end_record: nil,
      note: nil,
      session_id: nil,
      transcript: nil,
      queued_at: System.system_time(:millisecond),
      started_at: nil,
      first_output_at: nil,
      ended_at: nil,
      ready_at: nil
    }
  end

  @doc "Wait for a prompt, at most 30 s. Agents always get a status check."
  @spec agent_wait(String.t(), non_neg_integer(), keyword()) ::
          {:ok, map()} | {:pending, map()} | {:error, term()}
  def agent_wait(id, timeout_ms \\ 0, opts \\ []) do
    who = caller(opts)

    cond do
      not is_integer(timeout_ms) or timeout_ms < 0 or timeout_ms > @max_wait_ms ->
        {:error, {:timeout_out_of_range, 0..@max_wait_ms}}

      who != :operator ->
        own_status(Store.get(id), who)

      true ->
        Store.wait(id, timeout_ms)
    end
  end

  # An agent sees only prompts its own incarnation sent, judged on one read.
  defp own_status(nil, _who), do: {:error, :not_found}

  defp own_status(%{from: who, from_inc: inc} = rec, who) when is_integer(inc) do
    cond do
      inc != Agent.incarnation(who) -> {:error, :forbidden}
      rec.status in Store.terminal() -> {:ok, rec}
      true -> {:pending, rec}
    end
  end

  defp own_status(_rec, _who), do: {:error, :forbidden}

  @doc "Change model or effort from the next turn. Operator only."
  @spec agent_set(String.t(), String.t() | nil, String.t() | nil, keyword()) ::
          :ok | {:error, term()}
  def agent_set(name, model, effort, opts \\ []) do
    with :ok <- authorize(caller(opts), :set),
         pid when is_pid(pid) <- Agent.whereis(name) || {:error, :not_found} do
      Agent.set(pid, model, effort)
    end
  end

  @doc "One agent's status."
  @spec agent_status(String.t(), keyword()) :: {:ok, map()} | {:error, :not_found}
  def agent_status(name, _opts \\ []) do
    case Agent.whereis(name) do
      nil -> {:error, :not_found}
      pid -> {:ok, Agent.status(pid)}
    end
  end

  @doc "Every agent's status."
  @spec agent_list(keyword()) :: {:ok, [map()]}
  def agent_list(_opts \\ []) do
    names =
      Registry.select(AgentBank.Registry, [{{{:agent, :"$1"}, :_, :_}, [], [:"$1"]}])
      |> Enum.sort()

    {:ok,
     Enum.flat_map(names, fn n ->
       case agent_status(n) do
         {:ok, st} -> [st]
         _ -> []
       end
     end)}
  end

  @doc "Stop an agent."
  @spec agent_stop(String.t(), keyword()) :: :ok | {:error, term()}
  def agent_stop(name, opts \\ []) do
    with :ok <- authorize(caller(opts), :stop),
         pid when is_pid(pid) <- Agent.whereis(name) || {:error, :not_found} do
      Agent.stop(pid)
    end
  end

  @doc "Answer an approval request. Operator only."
  @spec agent_respond(String.t(), String.t(), :allow | :deny, keyword()) :: :ok | {:error, term()}
  def agent_respond(name, request_id, decision, opts \\ []) when decision in [:allow, :deny] do
    with :ok <- authorize(caller(opts), :respond),
         pid when is_pid(pid) <- Agent.whereis(name) || {:error, :not_found} do
      Agent.respond(pid, request_id, decision)
    end
  end

  @doc false
  # Bake-off only: kill the agent's CLI process, as a crash would.
  def kill_cli(name) do
    case Agent.whereis(name) do
      nil -> {:error, :not_found}
      pid -> Agent.kill_cli(pid)
    end
  end

  ## Caps

  defp caller(opts), do: Keyword.get(opts, :as, :operator)

  @doc false
  def authorize(:operator, _), do: :ok

  def authorize(name, action) do
    case caps_of(name) do
      nil -> {:error, :forbidden}
      caps -> if allowed?(caps, action), do: :ok, else: {:error, :forbidden}
    end
  end

  defp caps_of(name) do
    case Agent.whereis(name) do
      nil -> nil
      pid -> Agent.status(pid).caps
    end
  end

  defp allowed?(caps, {:prompt, to}), do: caps.prompt == "any" or to in List.wrap(caps.prompt)
  defp allowed?(caps, {:create, child}), do: caps.create == true and within?(child, caps)
  defp allowed?(caps, :stop), do: caps.stop == true
  defp allowed?(_caps, _), do: false

  defp within?(child, parent) do
    prompt_ok =
      parent.prompt == "any" or
        (child.prompt != "any" and Enum.all?(child.prompt, &(&1 in parent.prompt)))

    prompt_ok and (not child.create or parent.create == true) and
      (not child.stop or parent.stop == true)
  end

  ## Specs

  defp normalize_spec(spec) do
    spec = Map.new(spec, fn {k, v} -> {to_atom(k), v} end)

    caps =
      Map.merge(
        @default_caps,
        Map.new(Map.get(spec, :caps) || %{}, fn {k, v} -> {to_atom(k), v} end)
      )

    spec
    |> Map.put(:caps, caps)
    |> Map.update(:provider, nil, &to_atom/1)
    |> Map.update(:backend, :headless, &to_atom/1)
    |> Map.put_new(:model, nil)
    |> Map.put_new(:effort, nil)
    |> Map.put_new(:approvals, :ask)
  end

  defp to_atom(v) when is_atom(v), do: v

  defp to_atom(v) when is_binary(v) do
    String.to_existing_atom(v)
  rescue
    ArgumentError -> v
  end

  defp check_spec(spec) do
    cond do
      not valid_name?(spec[:name]) -> {:error, {:bad_spec, :name}}
      not valid_caps?(spec.caps) -> {:error, {:bad_spec, :caps}}
      spec.provider not in [:claude, :codex] -> {:error, {:bad_spec, :provider}}
      not is_atom(spec.backend) -> {:error, {:bad_spec, :backend}}
      not (is_binary(spec[:cwd]) and File.dir?(spec.cwd)) -> {:error, {:bad_spec, :cwd}}
      true -> :ok
    end
  end

  # Names end up in file names and tmux sessions: keep them plain.
  defp valid_name?(n) when is_binary(n),
    do: Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_-]{0,31}\z/, n)

  defp valid_name?(_), do: false

  defp valid_caps?(%{prompt: p, create: c, stop: st}) do
    (p == "any" or (is_list(p) and Enum.all?(p, &is_binary/1))) and is_boolean(c) and
      is_boolean(st)
  end

  defp valid_caps?(_), do: false
end
