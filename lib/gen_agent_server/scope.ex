defmodule GenAgentServer.Scope do
  @moduledoc """
  The scope of a scoped principal: a restricted client with its own token
  that reaches only some of what the runner token reaches.

  A scoped principal is a runner first: every runner rule applies (no admin
  tools, option and persona checks on `run`, redacted reads, no backend text).
  Its scope narrows that further:

    * **Agents.** It reaches an agent only if the agent has
      `runner_access: true` and either is named in `agents`, carries every
      label in `agent_labels` (a non-empty selector; labels never match a
      `run` agent), or is a throwaway `run` agent this principal started. Other runners' `run` agents are out of
      reach.
    * **Job labels.** It sees, and can filter by, a job's labels only on the
      jobs it created: a snapshot can predate its reach.
    * **Personas.** `run` may use only the personas in `personas`; with none
      listed, the principal cannot `run`. `persona_list` and `persona_get`
      show only those personas.
    * **Jobs.** It sees a job only if it created it, or the job ran on an
      agent launch it reaches now. It gets full details only for jobs it
      created; for others the runner metadata view.
    * **Delegation.** With `session_agent` set (the agent whose session
      holds this principal's token), a `submit` or `run` made while that
      agent runs a job is that job's child: the server sets `parent_job`
      itself, so the delegation limits apply and cannot be skipped by
      leaving it out. A different stated `parent_job` is refused. When the
      agent runs no job, calls are top-level.
    * **Tasks.** `task_update`, with the task's report key, reaches tasks whose agent launch the scope
      reaches, and with `session_agent` set only that agent's task.
    * **Tools that are not scope-aware yet** (`agent_message`, `monitor`,
      `usage`, and the other `task_*` tools) are refused.

  Built from configuration with `new/2`; see "Scoped principals" in the
  [MCP server guide](mcp-server.md#scoped-principals).
  """

  @enforce_keys [:name]
  defstruct name: nil,
            agents: MapSet.new(),
            agent_labels: %{},
            personas: MapSet.new(),
            session_agent: nil

  @type t :: %__MODULE__{
          name: String.t(),
          agents: MapSet.t(String.t()),
          agent_labels: %{optional(String.t()) => String.t()},
          personas: MapSet.t(String.t()),
          session_agent: String.t() | nil
        }

  @name_re ~r/\A[a-z][a-z0-9_-]{0,47}\z/

  @doc """
  Builds a scope from a principal's name and its string-keyed config:
  `"agents"` (list of agent names), `"agent_labels"` (label selector) and
  `"personas"` (list of persona names) and `"session_agent"` (an agent
  name). Unknown keys are refused, so a typo
  cannot silently widen or drop a restriction.
  """
  @spec new(String.t(), map()) :: {:ok, t()} | {:error, String.t()}
  def new(name, config) when is_map(config) do
    known = ~w(agents agent_labels personas session_agent)

    with :ok <- check(is_binary(name) and Regex.match?(@name_re, name), "invalid principal name"),
         [] <- Map.keys(config) -- known,
         {:ok, agents} <- names(config["agents"], "agents", &agent_name?/1),
         {:ok, personas} <- names(config["personas"], "personas", &is_binary/1),
         labels = config["agent_labels"] || %{},
         session_agent = config["session_agent"],
         :ok <-
           check(
             is_nil(session_agent) or agent_name?(session_agent),
             "session_agent must be an agent name"
           ),
         :ok <-
           check(GenAgentServer.Labels.valid?(labels), "agent_labels must be a valid label map") do
      {:ok,
       %__MODULE__{
         name: name,
         agents: MapSet.new(agents),
         agent_labels: labels,
         personas: MapSet.new(personas),
         session_agent: session_agent
       }}
    else
      [_ | _] = unknown -> {:error, "unknown key(s) #{Enum.join(unknown, ", ")}"}
      {:error, _} = e -> e
    end
  end

  def new(_name, _config), do: {:error, "principal config must be an object"}

  @doc """
  Whether the scope reaches agent `name` with definition `spec` (a stored
  agent spec or a Jobs target, both carrying `runner_access`, labels and the
  principal that started a `run` agent). The label selector matches
  persistent agents only; a scope reaches its own run agents by principal.
  """
  def reaches?(%__MODULE__{} = scope, name, spec) do
    runner_access?(spec) and
      (MapSet.member?(scope.agents, name) or labels_match?(scope, spec) or
         principal(spec) == scope.name)
  end

  @doc "Whether `run` may use `persona`."
  def persona?(%__MODULE__{} = scope, persona), do: MapSet.member?(scope.personas, persona)

  defp labels_match?(%{agent_labels: selector}, _spec) when map_size(selector) == 0, do: false

  # A run agent's labels were chosen by whoever ran it, so they never place
  # it in a scope; the scope reaches its own run agents by principal.
  defp labels_match?(_scope, %{"run" => true}), do: false
  defp labels_match?(_scope, %{run: true}), do: false

  defp labels_match?(%{agent_labels: selector}, spec),
    do: GenAgentServer.Labels.matches?(labels(spec), selector)

  defp runner_access?(%{"runner_access" => true}), do: true
  defp runner_access?(%{runner_access: true}), do: true
  defp runner_access?(_), do: false

  defp labels(%{"labels" => l}) when is_map(l), do: l
  defp labels(%{labels: l}) when is_map(l), do: l
  defp labels(_), do: %{}

  defp principal(%{"principal" => p}), do: p
  defp principal(%{principal: p}), do: p
  defp principal(_), do: nil

  defp names(nil, _key, _valid?), do: {:ok, []}

  defp names(list, key, valid?) when is_list(list) do
    if Enum.all?(list, valid?),
      do: {:ok, list},
      else: {:error, "#{key} must be a list of names"}
  end

  defp names(_, key, _valid?), do: {:error, "#{key} must be a list of names"}

  # Agent names follow the manager's rules (the same as principal names), so a
  # misspelt name is refused instead of never matching.
  defp agent_name?(name), do: is_binary(name) and Regex.match?(@name_re, name)

  defp check(true, _msg), do: :ok
  defp check(_, msg), do: {:error, msg}
end
