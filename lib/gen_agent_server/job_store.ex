defmodule GenAgentServer.JobStore do
  @moduledoc """
  Optional retention of job outcomes. Configure `:job_store` with
  `{GenAgentServer.JobStore.File, path: path}` for a single server.

  Each record contains the admin job_get map (id, agent, persona, backend,
  ephemeral flag, label, status, timestamps, prompt preview, progress summary,
  result including session id, public error and error info, usage and cost),
  plus creator role, runner error code, agent incarnation, revision,
  ephemeral ownership, whether a task owns the agent and the id of the task
  that submitted the job. Treat previews, labels, results and errors as
  sensitive.
  No separate full prompt, stream events, pids, refs or monitors are stored.
  A short prompt fits in the preview and a result can quote its input.

  Jobs writes an acceptance record with no started_at, acknowledged (and
  synced with `put_durable/2` where the store has it), before replying to
  the submit; a failed write refuses the job. It queues a running record
  before sending the request to the agent, and writes the settled record,
  acknowledged, before replying to waiters. Admin monitor reports failures
  and the writer mailbox length without job content.

  On VM shutdown, agents can stop before Jobs. Their shutdown can settle
  both active and waiting jobs as failures while Jobs is still alive.
  During that interval only completed settlements are saved. Other jobs
  keep their unsettled records so recovery marks them lost.
  Sweeps delete expired and excess outcomes. A load must return one record
  per retained id or fail. Recovery marks unsettled jobs lost without
  dispatching them or recording usage.

  Manager keeps live persistent request refs in memory. When Jobs
  resubscribes, Manager asynchronously cancels or interrupts those exact
  orphan requests. This is best effort and old work may briefly overlap new
  permits. Old completions target the dead process and the new scheduler
  starts with empty refs and permits. Ephemeral agents use dispose_orphans.
  """

  @callback init(keyword()) :: {:ok, term()} | {:error, term()}
  @callback load(term()) :: {:ok, [map()]} | {:error, term()}
  @callback put(term(), map()) :: :ok | {:error, term()}
  @callback delete(term(), [String.t()]) :: :ok | {:error, term()}

  @doc """
  Optional. Like `put/2`, but returns only once the record is durable (for a
  file, written and synced). Used for job acceptance and settlement; a store
  without it gets `put/2` for those too.
  """
  @callback put_durable(term(), map()) :: :ok | {:error, term()}

  @doc """
  Optional. Like `delete/2`, but returns only once the delete is durable.
  Used to remove the record of an acceptance that was refused after its write
  was attempted; a store without it gets `delete/2` for those.
  """
  @callback delete_durable(term(), [String.t()]) :: :ok | {:error, term()}
  @optional_callbacks put_durable: 2, delete_durable: 2
end

defmodule GenAgentServer.JobStore.Memory do
  @moduledoc "No durable storage. Jobs live in ETS until expiry or restart."
  @behaviour GenAgentServer.JobStore

  @impl true
  def init(_opts), do: {:ok, nil}
  @impl true
  def load(_), do: {:ok, []}
  @impl true
  def put(_, _), do: :ok
  @impl true
  def delete(_, _), do: :ok
end
