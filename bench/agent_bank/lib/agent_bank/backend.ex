defmodule AgentBank.Backend do
  @moduledoc """
  How a bank agent runs its CLI. Every callback runs in the agent's process.

  A backend delivers input, says where the transcript is and whether the CLI
  can take the next prompt, and answers approvals. It does not decide when a
  turn ends: the agent reads the transcript with `AgentBank.Transcript` for
  that, using the closing kinds the backend names.

  Messages the agent does not know are passed to `handle_info/2`, which
  returns backend events:

    * `{:exited, info}` - the CLI process ended.
    * `{:request, id, %{tool: String.t(), input: map()}}` - an approval request.
    * `{:transcript, path}` - the session file is now known.
  """

  @type st :: term()
  @type ctx :: %{
          name: String.t(),
          incarnation: pos_integer(),
          token: String.t(),
          hook_token: String.t(),
          socket: Path.t(),
          client: Path.t(),
          agent: pid()
        }
  @type event ::
          {:exited, term()}
          | {:request, String.t(), map()}
          | {:transcript, Path.t()}

  @callback init(spec :: map(), ctx()) :: {:ok, st()} | {:error, term()}
  @callback dispatch(st(), text :: String.t()) :: {:ok, st()} | {:error, term(), st()}
  @callback transcript(st()) :: Path.t() | nil
  @callback closing(st()) :: [atom()]
  @callback ready?(st()) :: boolean()
  @callback handle_info(msg :: term(), st()) :: {:ok, st(), [event()]} | :unknown
  @callback respond(st(), request_id :: String.t(), :allow | :deny) ::
              {:ok, st()} | {:error, term()} | {:error, term(), st()}
  @callback set(st(), model :: String.t() | nil, effort :: String.t() | nil) :: {:ok, st()}
  @callback interrupt(st()) :: st()
  @callback kill(st()) :: st()
  @callback stop(st()) :: :ok
  @callback session_id(st()) :: String.t() | nil

  @doc """
  Whether a CLI exit, after a final assistant message, closes the turn on
  its own. Only for a CLI that writes no closing record (headless Claude).
  """
  @callback settle_on_exit?(st(), exit_info :: term()) :: boolean()
  @optional_callbacks settle_on_exit?: 2

  @doc "The backend module for `:headless` or `:tui`."
  @spec module(:headless | :tui | module()) :: module()
  def module(:headless), do: AgentBank.Backend.Headless
  def module(:tui), do: AgentBank.Backend.Tui
  def module(mod) when is_atom(mod), do: mod

  @doc "The bank client script."
  @spec client() :: Path.t()
  def client, do: Application.app_dir(:agent_bank, "priv/bank_client.py")

  @doc "The `bank` MCP server definition for an agent."
  @spec mcp_server(ctx()) :: map()
  def mcp_server(ctx) do
    %{
      "command" => "python3",
      "args" => ["-I", ctx.client, "mcp"],
      "env" => %{"AGENT_BANK_SOCK" => ctx.socket, "AGENT_BANK_TOKEN" => ctx.token}
    }
  end

  @doc "Environment that lets hook commands reach the bank."
  @spec hook_env(ctx()) :: %{String.t() => String.t()}
  def hook_env(ctx),
    do: %{"AGENT_BANK_SOCK" => ctx.socket, "AGENT_BANK_TOKEN" => ctx.hook_token}

  @doc "The hook command for `event`."
  @spec hook_command(ctx(), String.t()) :: String.t()
  def hook_command(ctx, event), do: "python3 -I #{sh(ctx.client)} hook #{event}"

  @doc "Shell-quote a string."
  @spec sh(String.t()) :: String.t()
  def sh(s), do: "'" <> String.replace(s, "'", "'\\''") <> "'"
end
