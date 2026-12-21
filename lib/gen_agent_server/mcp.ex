if Code.ensure_loaded?(Snodo.Server) do
  defmodule GenAgentServer.MCP do
    @moduledoc """
    MCP tools over the `GenAgentServer` API (requires the optional `:snodo` dependency).

    Serve it with `serve_stdio/1`, add `http_child_spec/1` to a supervision tree,
    or run `mix gen_agent_server.serve`. Tools address the instance set with
    `put_instance/1` (default `GenAgentServer`).
    """
    use Snodo.Server,
      name: "gen-agent-server",
      version: "0.1.0",
      instrumentation: GenAgentServer.MCP.Instrumentation,
      protocols: [
        Snodo.Protocol.V2026_07_28,
        Snodo.Protocol.V2025_11_25,
        Snodo.Protocol.V2025_06_18
      ]

    @max_wait 600
    @request_timeout (@max_wait + 60) * 1000

    def request_timeout, do: @request_timeout
    def put_instance(name), do: :persistent_term.put({__MODULE__, :instance}, name)
    def instance, do: :persistent_term.get({__MODULE__, :instance}, GenAgentServer)

    @doc """
    Serve over stdin/stdout until EOF. Logs must not go to stdout.

    `tools:` accepts a map with optional `"allow"` and `"deny"` lists of
    registered tool names. Omit `"allow"` to start with the full catalog.
    """
    def serve_stdio(opts \\ []) do
      {policy, opts} = Keyword.pop(opts, :tools, %{})
      serve_stdio(runtime_for_tools(policy), opts)
    end

    @doc false
    def serve_stdio(%Snodo.Server.Runtime{} = runtime, opts) do
      Snodo.Transport.Stdio.serve(
        runtime,
        Keyword.put_new(opts, :request_timeout, @request_timeout)
      )
    end

    @doc """
    Child spec for the Streamable HTTP listener. Loopback by default.

    Options: `token:` requires a bearer token (the admin token),
    `runner_token:` adds the restricted runner token, `allowed_origins:` lists
    the `Origin` values accepted (none by default; requests without an
    `Origin` header are fine). Requests whose `Host` is not the bound address
    or `localhost` with the bound port are refused (DNS rebinding), and so are
    requests with zero or several `Host` headers. The port must be fixed (port 0
    is refused, since the listener cannot report it to the gate). `runner_token`
    without `token`, or equal to it, raises `ArgumentError`.

    `principals:` adds scoped principals: a list of `{token, %GenAgentServer.Scope{}}`.
    Each token authenticates as a runner narrowed to its scope (see
    `GenAgentServer.Scope`). They need `token`, and every token must differ from
    the admin token, the runner token and each other.

    `tools:` selects this listener's tool catalog using the same policy as
    `serve_stdio/1`.
    """
    def http_child_spec(opts) do
      http_child_spec(runtime_for_tools(Keyword.get(opts, :tools, %{})), opts)
    end

    @doc false
    def http_child_spec(%Snodo.Server.Runtime{} = runtime, opts) do
      ip = Keyword.get(opts, :ip, {127, 0, 0, 1})
      port = Keyword.get(opts, :port, 4790)

      gate_opts = [
        token: opts[:token],
        runner_token: opts[:runner_token],
        principals: Keyword.get(opts, :principals, []),
        ip: ip,
        port: port,
        allowed_origins: Keyword.get(opts, :allowed_origins, [])
      ]

      GenAgentServer.MCP.RequestGate.validate!(gate_opts)
      gate = {GenAgentServer.MCP.RequestGate, gate_opts}

      # Snodo checks Origin again (by default it accepts any local origin);
      # allow only the hosts of the explicitly allowed origins. IPv6 literals
      # are bracketed.
      origin_hosts =
        for o <- Keyword.get(opts, :allowed_origins, []),
            %URI{host: h, port: p} when is_binary(h) <- [URI.parse(o)],
            do: "#{if String.contains?(h, ":"), do: "[#{h}]", else: h}:#{p}"

      {Snodo.Transport.StreamableHTTP.Server,
       [
         runtime: runtime,
         ip: ip,
         port: port,
         request_timeout: @request_timeout,
         request_gate: gate,
         allowed_origin_hosts: origin_hosts
       ]}
    end

    @doc false
    def runtime_for_tools(policy) when is_map(policy) do
      case Map.keys(policy) -- ["allow", "deny"] do
        [] ->
          :ok

        unknown ->
          raise ArgumentError, "mcp.tools has unknown fields: #{inspect(Enum.sort(unknown))}"
      end

      if map_size(policy) == 0 do
        runtime()
      else
        router = router()
        names = Map.keys(router.tools)
        allowed = tool_names(policy, "allow", names, names)
        denied = tool_names(policy, "deny", [], names)
        tools = router.tools |> Map.take(allowed) |> Map.drop(denied)
        runtime(router: %{router | tools: tools})
      end
    end

    def runtime_for_tools(_policy), do: raise(ArgumentError, "mcp.tools must be an object")

    defp tool_names(policy, field, default, catalog) do
      names = Map.get(policy, field, default)

      unless tool_name_list?(names) do
        raise ArgumentError, "mcp.tools.#{field} must be a list of tool names"
      end

      case Enum.uniq(names) -- catalog do
        [] ->
          names

        unknown ->
          raise ArgumentError,
                "mcp.tools.#{field} has unknown tool names: #{inspect(Enum.sort(unknown))}"
      end
    end

    defp tool_name_list?([]), do: true
    defp tool_name_list?([name | rest]) when is_binary(name), do: tool_name_list?(rest)
    defp tool_name_list?(_), do: false

    # ------------------------------------------------------------- discovery
    resource(GenAgentServer.MCP.Schemas.Index)
    resource(GenAgentServer.MCP.Schemas.MonitorV1)
    resource(GenAgentServer.MCP.Schemas.MonitorV2)
    resource(GenAgentServer.MCP.Schemas.JobWaitManyV1)
    resource(GenAgentServer.MCP.Schemas.JobEventsV1)
    resource(GenAgentServer.MCP.Schemas.HistoryListV1)

    tool "history_list",
      description:
        "Administrator only. List metadata for configured local Claude and Codex projects." do
      argument("provider", :string, enum: ["claude", "codex"])
      argument("project", :string, description: "An allowed absolute working directory.")
      argument("limit", :integer, minimum: 1, maximum: 100)

      @impl true
      def call(args, ctx) do
        GenAgentServer.MCP.Helpers.admin(ctx, "history_list", fn ->
          GenAgentServer.MCP.Helpers.reply(
            GenAgentServer.history_list(
              server: GenAgentServer.MCP.instance(),
              provider: args["provider"],
              project: args["project"],
              limit: Map.get(args, "limit", 30)
            ),
            &%{"sessions" => &1}
          )
        end)
      end
    end

    tool "backends_list",
      description:
        "Available agent backends (e.g. claude, codex) and how persona/agent options layer." do
      @impl true
      def call(_args, _ctx) do
        {:ok,
         %{
           "backends" => GenAgentServer.backends(server: GenAgentServer.MCP.instance()),
           "layering" => GenAgentServer.MCP.References.layering()
         }}
      end
    end

    tool "options_reference",
      description:
        "Every option a persona or agent can set for a backend: model, tools, permissions, sandbox, dirs, MCP servers, budget, ..." do
      argument("backend", :string,
        required: true,
        description: "Backend name from backends_list."
      )

      @impl true
      def call(%{"backend" => b}, _ctx) do
        spec =
          case GenAgentServer.backend_spec(b, server: GenAgentServer.MCP.instance()) do
            {:ok, spec} -> spec
            :error -> nil
          end

        {:ok, %{"backend" => b, "options" => GenAgentServer.MCP.References.get(spec)}}
      end
    end

    # -------------------------------------------------------------- personas
    tool "persona_list",
      description: "Saved personas: reusable agent definitions (backend + options)." do
      @impl true
      def call(_args, ctx) do
        personas = GenAgentServer.list_personas(GenAgentServer.MCP.Helpers.read_opts(ctx))

        {:ok,
         %{
           "personas" =>
             for(
               {n, p} <- Enum.sort(personas),
               do: %{
                 "name" => n,
                 "extends" => p["extends"],
                 "backend" => p["backend"],
                 "description" => p["description"]
               }
             )
         }}
      end
    end

    tool "persona_get", description: "A persona's full definition." do
      argument("persona", :string, required: true)
      @impl true
      def call(%{"persona" => p}, ctx),
        do:
          GenAgentServer.MCP.Helpers.reply(
            GenAgentServer.get_persona(p, GenAgentServer.MCP.Helpers.read_opts(ctx)),
            &%{"name" => p, "persona" => &1}
          )
    end

    tool "persona_put",
      description:
        "Create or replace a persona. Options are validated by the backend before saving; see options_reference. Running agents pick up changes via agent_update." do
      argument("persona", :string,
        required: true,
        description: "Name: lowercase letters, digits, - and _."
      )

      argument("description", :string,
        description: "What this persona is for (shown to agents choosing one)."
      )

      argument("backend", :string, description: "claude, codex, ... (default: the base backend).")

      argument("extends", :string,
        description:
          "Parent persona to inherit from. Options merge over the parent's (null unsets); backend and description are inherited unless set."
      )

      argument(
        "options",
        %{
          "type" => "object",
          "additionalProperties" => true,
          "description" => "Backend options."
        },
        required: true
      )

      @impl true
      def call(%{"persona" => p} = a, ctx),
        do:
          GenAgentServer.MCP.Helpers.admin(ctx, "persona_put", fn ->
            GenAgentServer.MCP.Helpers.reply(
              GenAgentServer.put_persona(
                p,
                Map.take(a, ["description", "backend", "options", "extends"]),
                server: GenAgentServer.MCP.instance()
              )
            )
          end)
    end

    tool "persona_delete",
      description: "Delete a persona no agent uses and no persona extends." do
      argument("persona", :string, required: true)
      @impl true
      def call(%{"persona" => p}, ctx),
        do:
          GenAgentServer.MCP.Helpers.admin(ctx, "persona_delete", fn ->
            GenAgentServer.MCP.Helpers.reply(
              GenAgentServer.delete_persona(p, server: GenAgentServer.MCP.instance())
            )
          end)
    end

    # ---------------------------------------------------------------- agents
    tool "agent_list",
      description:
        "Persistent and ephemeral agents: persona, backend, state, queue, turns, labels." do
      argument("labels", %{
        "type" => "object",
        "additionalProperties" => %{"type" => "string"},
        "description" =>
          "Only agents carrying every given label with exactly that value (string keys and values)."
      })

      @impl true
      def call(args, ctx) do
        opts = GenAgentServer.MCP.Helpers.read_opts(ctx)
        opts = if args["labels"], do: [{:labels, args["labels"]} | opts], else: opts

        case GenAgentServer.list_agents(opts) do
          {:error, _} = e -> GenAgentServer.MCP.Helpers.reply(e, & &1, ctx)
          agents -> {:ok, %{"agents" => agents}}
        end
      end
    end

    tool "agent_get",
      description: "An agent's persona, overrides, effective options, and session id." do
      argument("agent", :string, required: true)
      @impl true
      def call(%{"agent" => n}, ctx),
        do:
          GenAgentServer.MCP.Helpers.reply(
            GenAgentServer.get_agent(n, GenAgentServer.MCP.Helpers.read_opts(ctx))
          )
    end

    tool "agent_start",
      description:
        "Create a persistent, named agent from a persona and/or inline options. It keeps its conversation across calls (and server restarts when the server persists state)." do
      argument("agent", :string, required: true, description: "New agent name.")
      argument("persona", :string, description: "Persona to base it on.")
      argument("backend", :string, description: "Override the persona's backend.")

      argument("options", %{
        "type" => "object",
        "additionalProperties" => true,
        "description" => "Option overrides; null unsets."
      })

      argument("runner_access", :boolean,
        description:
          "Let runner clients submit to and notify this agent (default false). It then shares its conversation with every runner and admin who submits to it."
      )

      argument("labels", %{
        "type" => "object",
        "additionalProperties" => %{"type" => "string"},
        "description" =>
          "String labels stored with the agent and returned in reads (at most 32; keys 1-63 of A-Z a-z 0-9 . _ : / -, values up to 256 bytes). Filter agent_list by them."
      })

      @impl true
      def call(%{"agent" => n} = a, ctx) do
        GenAgentServer.MCP.Helpers.admin(ctx, "agent_start", fn ->
          GenAgentServer.MCP.Helpers.reply(
            GenAgentServer.start_agent(
              n,
              Keyword.merge(
                [
                  persona: a["persona"],
                  backend: a["backend"],
                  options: a["options"] || %{},
                  labels: a["labels"],
                  server: GenAgentServer.MCP.instance()
                ],
                # Absent: the manager defaults it to false. Present: it must be a boolean.
                if(Map.has_key?(a, "runner_access"),
                  do: [runner_access: a["runner_access"]],
                  else: []
                )
              )
            ),
            &%{"agent" => &1}
          )
        end)
      end
    end

    tool "agent_update",
      description:
        "Change an agent's persona, backend, or options and restart it. Keeps its conversation unless reset_session (or the backend changes)." do
      argument("agent", :string, required: true)
      argument("persona", :string)
      argument("backend", :string)

      argument("options", %{
        "type" => "object",
        "additionalProperties" => true,
        "description" => "Merged into existing overrides; null unsets."
      })

      argument("replace_options", :boolean,
        description: "Replace all overrides instead of merging."
      )

      argument("runner_access", :boolean,
        description: "Allow or revoke runner clients' access (submit, notify, job_cancel)."
      )

      argument("labels", %{
        "type" => "object",
        "additionalProperties" => %{"type" => ["string", "null"]},
        "description" =>
          "Merged into the agent's labels; a key set to null is removed. An update of only labels does not restart the agent."
      })

      argument("reset_session", :boolean, description: "Start a fresh conversation.")
      argument("force", :boolean, description: "Interrupt an in-flight turn if busy.")
      @impl true
      def call(%{"agent" => n} = a, ctx),
        do:
          GenAgentServer.MCP.Helpers.admin(ctx, "agent_update", fn ->
            GenAgentServer.MCP.Helpers.reply(
              GenAgentServer.update_agent(n, Map.delete(a, "agent"),
                server: GenAgentServer.MCP.instance()
              )
            )
          end)
    end

    tool "agent_stop", description: "Stop and delete an agent." do
      argument("agent", :string, required: true)
      @impl true
      def call(%{"agent" => n}, ctx),
        do:
          GenAgentServer.MCP.Helpers.admin(ctx, "agent_stop", fn ->
            GenAgentServer.MCP.Helpers.reply(
              GenAgentServer.stop_agent(n, server: GenAgentServer.MCP.instance())
            )
          end)
    end

    tool "agent_delete", description: "Delete an agent, including an invalid saved definition." do
      argument("agent", :string, required: true)
      @impl true
      def call(%{"agent" => n}, ctx),
        do:
          GenAgentServer.MCP.Helpers.admin(ctx, "agent_delete", fn ->
            GenAgentServer.MCP.Helpers.reply(
              GenAgentServer.delete_agent(n, server: GenAgentServer.MCP.instance())
            )
          end)
    end

    tool "agent_notify",
      description: "Push an external event into an agent; it reacts with a turn of its own." do
      argument("agent", :string, required: true)
      argument("event", :string, required: true)
      @impl true
      def call(%{"agent" => n, "event" => e}, ctx),
        do:
          GenAgentServer.MCP.Helpers.reply(
            GenAgentServer.notify(n, e,
              actor: GenAgentServer.MCP.Helpers.actor(ctx),
              scope: GenAgentServer.MCP.Helpers.scope(ctx),
              server: GenAgentServer.MCP.instance()
            ),
            & &1,
            ctx
          )
    end

    tool "agent_message",
      description:
        "Experimental. Send information to a running agent without starting a turn, framed as a message from another agent, not from the user. Route \"live\" joins the running turn and \"context\" reaches the next one (Claude with mode duplex); \"hook\" queues it for the next tool call or prompt (agents with hooks enabled). It is not an instruction: use submit for that. For other agents use submit or agent_notify." do
      argument("agent", :string, required: true)

      argument("text", :string,
        required: true,
        description: "Message text, at most 4096 bytes. An agent's hook inbox holds 20 messages."
      )

      argument("from", :string,
        description: "Sender label shown to the model (self-asserted; default \"unknown\")."
      )

      @impl true
      # Not scope-aware yet: refused for scoped principals.
      def call(_args, %{auth: %{scope: %GenAgentServer.Scope{}}}),
        do: GenAgentServer.MCP.Helpers.reply({:error, {:scope_unsupported, "agent_message"}})

      def call(%{"agent" => n, "text" => text} = a, ctx),
        do:
          GenAgentServer.MCP.Helpers.reply(
            GenAgentServer.message(n, text,
              from: a["from"],
              actor: GenAgentServer.MCP.Helpers.actor(ctx),
              scope: GenAgentServer.MCP.Helpers.scope(ctx),
              server: GenAgentServer.MCP.instance()
            ),
            &GenAgentServer.MCP.Helpers.sent(n, &1),
            ctx
          )
    end

    tool "hook_event",
      description:
        "Internal: called by `gas hook` from an agent's provider hooks. Records content-free counters and returns any queued messages as hook output." do
      argument("agent", :string, required: true)

      argument(
        "event",
        %{
          "type" => "object",
          "additionalProperties" => true,
          "description" => "The hook event (hook_event_name, tool_name)."
        },
        required: true
      )

      argument("generation", :string,
        required: true,
        description: "The launch generation from the hook command."
      )

      @impl true
      # Not scope-aware yet: refused for scoped principals.
      def call(_args, %{auth: %{scope: %GenAgentServer.Scope{}}}),
        do: GenAgentServer.MCP.Helpers.reply({:error, {:scope_unsupported, "hook_event"}})

      def call(%{"agent" => n, "event" => event} = a, ctx),
        do:
          GenAgentServer.MCP.Helpers.reply(
            GenAgentServer.hook_event(n, event,
              generation: a["generation"],
              actor: GenAgentServer.MCP.Helpers.actor(ctx),
              scope: GenAgentServer.MCP.Helpers.scope(ctx),
              server: GenAgentServer.MCP.instance()
            ),
            fn
              nil -> %{}
              output -> %{"output" => output}
            end,
            ctx
          )
    end

    # ------------------------------------------------------------------ jobs
    tool "run",
      description:
        "Run a one-off subagent: start a throwaway agent from a persona and/or options, give it the task, dispose of it when done. Waits up to wait_seconds (default 120); if not finished, returns the job to poll with job_wait. Call several times to run subagents in parallel (wait_seconds 0), then job_wait each." do
      argument("prompt", :string,
        required: true,
        description: "The complete task. The subagent has no other context."
      )

      argument("persona", :string, description: "Persona to use (see persona_list).")
      argument("backend", :string)

      argument("options", %{
        "type" => "object",
        "additionalProperties" => true,
        "description" => "Option overrides, e.g. {\"working_dir\": \"/repo\"}."
      })

      argument("wait_seconds", :integer, minimum: 0, maximum: 600)
      argument("label", :string, description: "Short label to recognize the job later.")

      argument("labels", %{
        "type" => "object",
        "additionalProperties" => %{"type" => "string"},
        "description" =>
          "String labels for the throwaway agent, as on agent_start (at most 32; keys 1-63 of A-Z a-z 0-9 . _ : / -, values up to 256 bytes). Returned by agent_get/agent_list and matched by the agent_list filter while the agent exists. They do not place the agent in a scoped principal's label selector."
      })

      argument("parent_job", :string,
        description:
          "The running job this call is made from, when delegating from inside a job. Recorded as parent_job/root_job/depth on the new job; delegation depth and fan-out limits apply."
      )

      @impl true
      def call(%{"prompt" => p} = a, ctx) do
        inst = GenAgentServer.MCP.instance()

        res =
          GenAgentServer.run(p,
            persona: a["persona"],
            backend: a["backend"],
            options: a["options"] || %{},
            label: a["label"],
            labels: a["labels"],
            parent_job: a["parent_job"],
            actor: GenAgentServer.MCP.Helpers.actor(ctx),
            scope: GenAgentServer.MCP.Helpers.scope(ctx),
            server: inst
          )

        GenAgentServer.MCP.Helpers.wait_job(res, Map.get(a, "wait_seconds", 120), inst, ctx)
      end
    end

    tool "submit",
      description:
        "Send a prompt to a persistent agent. Waits up to wait_seconds (default 0 = return the job immediately)." do
      argument("agent", :string, required: true)
      argument("prompt", :string, required: true)
      argument("wait_seconds", :integer, minimum: 0, maximum: 600)
      argument("label", :string)

      argument("parent_job", :string,
        description:
          "The running job this call is made from, when delegating from inside a job. Recorded as parent_job/root_job/depth on the new job; delegation depth and fan-out limits apply."
      )

      @impl true
      def call(%{"agent" => n, "prompt" => p} = a, ctx) do
        inst = GenAgentServer.MCP.instance()

        GenAgentServer.MCP.Helpers.wait_job(
          GenAgentServer.submit(n, p,
            label: a["label"],
            parent_job: a["parent_job"],
            actor: GenAgentServer.MCP.Helpers.actor(ctx),
            scope: GenAgentServer.MCP.Helpers.scope(ctx),
            server: inst
          ),
          Map.get(a, "wait_seconds", 0),
          inst,
          ctx
        )
      end
    end

    tool "job_wait",
      description:
        "Wait up to wait_seconds (default 60) for a job to finish; returns it either way. Reading never consumes the result. A lost job was unsettled at restart. Inspect files before resubmitting." do
      argument("job_id", :string, required: true)
      argument("wait_seconds", :integer, minimum: 0, maximum: 600)
      argument("view", :string, enum: ["full", "summary"])
      @impl true
      def call(%{"wait_seconds" => seconds}, _ctx) when not is_integer(seconds),
        do: {:ok, Snodo.Result.error("invalid wait_seconds: expected an integer")}

      def call(%{"job_id" => id} = a, ctx) do
        case GenAgentServer.MCP.Helpers.view(a) do
          {:ok, view} ->
            GenAgentServer.MCP.Helpers.wait_job(
              {:ok, id},
              Map.get(a, "wait_seconds", 60),
              GenAgentServer.MCP.instance(),
              ctx,
              view
            )

          {:error, reply} ->
            {:ok, reply}
        end
      end
    end

    tool "job_wait_many",
      description:
        "Wait for any or all of up to 32 jobs, then return one snapshot per unique ID in request order. On timeout returns the latest snapshots. Missing, expired or inaccessible jobs fail the wait." do
      argument(
        "job_ids",
        %{
          "type" => "array",
          "items" => %{"type" => "string", "minLength" => 1},
          "minItems" => 1,
          "maxItems" => 32
        },
        required: true
      )

      argument("mode", :string, enum: ["any", "all"], required: true)
      argument("wait_seconds", :integer, minimum: 0, maximum: 600)
      argument("view", :string, enum: ["full", "summary"])

      @impl true
      def call(args, ctx) do
        helpers = GenAgentServer.MCP.Helpers

        with {:ok, view} <- helpers.view(args),
             {:ok, timeout} <- wait_timeout(Map.get(args, "wait_seconds", 60)) do
          opts = [
            server: GenAgentServer.MCP.instance(),
            actor: helpers.actor(ctx),
            scope: helpers.scope(ctx),
            view: view
          ]

          jobs =
            GenAgentServer.RunnerView.await_many(
              args["job_ids"],
              mode(args["mode"]),
              timeout,
              opts
            )

          helpers.reply(jobs, &%{"jobs" => &1}, ctx)
        else
          {:error, reply} -> {:ok, reply}
        end
      end

      defp wait_timeout(seconds) when is_integer(seconds) and seconds in 0..600,
        do: {:ok, seconds * 1000}

      defp wait_timeout(_),
        do:
          {:error, Snodo.Result.error("invalid wait_seconds: expected an integer from 0 to 600")}

      defp mode("any"), do: :any
      defp mode("all"), do: :all
      defp mode(_), do: nil
    end

    tool "job_get",
      description:
        "Read a job: status, progress (events, tool calls, last activity), result, error. A lost job may have changed files before restart. Inspect before resubmitting." do
      argument("job_id", :string, required: true)
      argument("view", :string, enum: ["full", "summary"])
      @impl true
      def call(%{"job_id" => id} = a, ctx) do
        case GenAgentServer.MCP.Helpers.view(a) do
          {:ok, view} ->
            GenAgentServer.MCP.Helpers.wait_job(
              {:ok, id},
              0,
              GenAgentServer.MCP.instance(),
              ctx,
              view
            )

          {:error, reply} ->
            {:ok, reply}
        end
      end
    end

    tool "job_events",
      description:
        "Read a retained job's recent event kinds and receipt times. Pass the last cursor to resume. Runners can read the journal of their own visible jobs." do
      argument("job_id", :string, required: true)

      argument("cursor", :string,
        description: "Cursor from the previous page. Omit to start at the oldest retained event."
      )

      argument("limit", :integer, minimum: 1, maximum: 64)

      @impl true
      def call(%{"job_id" => id} = args, ctx) do
        helpers = GenAgentServer.MCP.Helpers

        opts = [
          actor: helpers.actor(ctx),
          scope: helpers.scope(ctx),
          server: GenAgentServer.MCP.instance(),
          cursor: args["cursor"],
          limit: Map.get(args, "limit", 20)
        ]

        helpers.reply(GenAgentServer.job_events(id, opts), & &1, ctx)
      end
    end

    tool "job_list", description: "Recent jobs, newest first." do
      argument("agent", :string)

      argument("status", :string,
        enum: ["queued", "running", "completed", "failed", "cancelled", "interrupted", "lost"]
      )

      argument("labels", %{
        "type" => "object",
        "additionalProperties" => %{"type" => "string"},
        "description" =>
          "Only jobs whose labels (a snapshot of the agent's labels when the job was submitted) carry every given pair with exactly that value. Narrows the jobs the caller can already see."
      })

      argument("limit", :integer, minimum: 1, maximum: 200)
      argument("view", :string, enum: ["full", "summary"])
      @impl true
      def call(a, ctx) do
        with {:ok, view} <- GenAgentServer.MCP.Helpers.view(a),
             :ok <- GenAgentServer.MCP.Helpers.summary_limit(a, view),
             :ok <- GenAgentServer.MCP.Helpers.label_filter(a["labels"] || %{}, ctx) do
          opts = [
            agent: a["agent"],
            status: a["status"],
            labels: a["labels"] || %{},
            limit: a["limit"] || 20,
            scope: GenAgentServer.MCP.Helpers.scope(ctx),
            server: GenAgentServer.MCP.instance()
          ]

          jobs =
            case view do
              :summary ->
                GenAgentServer.list_job_summaries(opts, GenAgentServer.MCP.Helpers.actor(ctx))

              :full ->
                # The plain runner's reach, fetched once for every lineage link.
                ctx =
                  if GenAgentServer.MCP.Helpers.actor(ctx) == :runner and is_nil(opts[:scope]),
                    do:
                      Map.put(
                        ctx,
                        :runner_reach,
                        GenAgentServer.runner_reach(server: opts[:server])
                      ),
                    else: ctx

                opts
                |> Keyword.put(:actor, GenAgentServer.MCP.Helpers.actor(ctx))
                |> Keyword.put(:runner_reach, Map.get(ctx, :runner_reach))
                |> GenAgentServer.list_jobs()
                |> Enum.map(&GenAgentServer.MCP.Helpers.list_entry(&1, ctx))
            end

          {:ok, %{"jobs" => jobs}}
        else
          {:error, reply} -> {:ok, reply}
        end
      end
    end

    tool "job_changes",
      description:
        "Admin only. Take a job snapshot, page through recent lifecycle changes, or replay from the oldest retained change." do
      argument("cursor", :string,
        description:
          "The cursor from the last response (<epoch>:<position>); omit for a snapshot. Safe to store; valid only for this server."
      )

      argument("from", :string,
        enum: ["oldest"],
        description:
          "\"oldest\": read from the oldest change still kept in this run instead of a cursor; the reply's complete flag says whether that is the run's start."
      )

      argument("limit", :integer, minimum: 1, maximum: 50)

      @impl true
      def call(args, ctx) do
        GenAgentServer.MCP.Helpers.admin(ctx, "job_changes", fn ->
          opts =
            for key <- [:cursor, :limit],
                {:ok, value} <- [Map.fetch(args, Atom.to_string(key))],
                do: {key, value}

          opts =
            case Map.fetch(args, "from") do
              {:ok, "oldest"} -> [{:from, :oldest} | opts]
              {:ok, other} -> [{:from, other} | opts]
              :error -> opts
            end

          opts = opts ++ GenAgentServer.MCP.Helpers.read_opts(ctx)

          case GenAgentServer.job_changes(opts) do
            {:error, :invalid_limit} ->
              {:ok, Snodo.Result.error("limit must be an integer from 1 to 50")}

            {:error, :invalid_cursor} ->
              {:ok, Snodo.Result.error("invalid job changes cursor")}

            {:error, :invalid_from} ->
              {:ok,
               Snodo.Result.error("from must be \"oldest\", and cannot be given with cursor")}

            result ->
              {:ok, result}
          end
        end)
      end
    end

    tool "monitor",
      description:
        "Check queue depth, job activity and retained outcomes in your scope. Samples the oldest active jobs (default 10). Admins also see backend capacity, queue reasons and job store health." do
      argument("limit", :integer, minimum: 1, maximum: 50)

      @impl true
      # Not scope-aware yet: refused for scoped principals.
      def call(_args, %{auth: %{scope: %GenAgentServer.Scope{}}}),
        do: GenAgentServer.MCP.Helpers.reply({:error, {:scope_unsupported, "monitor"}})

      def call(args, ctx) do
        opts = GenAgentServer.MCP.Helpers.read_opts(ctx)

        case GenAgentServer.monitor(Keyword.put(opts, :limit, Map.get(args, "limit", 10))) do
          {:error, :invalid_limit} ->
            {:ok, Snodo.Result.error("limit must be an integer from 1 to 50")}

          snapshot ->
            {:ok, snapshot}
        end
      end
    end

    tool "usage",
      description:
        "In-memory totals for settled jobs by agent, persona, and backend. Notify turns are excluded. Turns count jobs that were dispatched to their agent. Codex can omit usage on the first completed turn after resume and include usage from failed or interrupted turns in a later successful job." do
      argument("agent", :string)
      argument("persona", :string)
      argument("backend", :string)

      @impl true
      # Not scope-aware yet: refused for scoped principals.
      def call(_args, %{auth: %{scope: %GenAgentServer.Scope{}}}),
        do: GenAgentServer.MCP.Helpers.reply({:error, {:scope_unsupported, "usage"}})

      def call(args, ctx) do
        {:ok,
         GenAgentServer.usage(
           actor: GenAgentServer.MCP.Helpers.actor(ctx),
           agent: args["agent"],
           persona: args["persona"],
           backend: args["backend"],
           server: GenAgentServer.MCP.instance()
         )}
      end
    end

    # ----------------------------------------------------------------- tasks
    tool "task_start",
      description:
        "Experimental, admin only. Record a task, start its own agent from a persona and give it the prompt. Returns the task; follow it with task_get or task_changes. Needs a server with a task store." do
      argument("title", :string, required: true, description: "At most 200 bytes.")
      argument("prompt", :string, required: true, description: "The complete task.")
      argument("persona", :string, required: true)
      argument("owner", :string, description: "Free label, default \"main\".")
      argument("tags", %{"type" => "array", "items" => %{"type" => "string"}})
      argument("priority", :string, enum: ["normal", "important", "can_wait"])
      argument("provider", :string, description: "Hint, stored and not enforced.")
      argument("role", :string, description: "Hint, stored and not enforced.")
      argument("parent_id", :string, description: "An existing task this one came from.")

      argument("idempotency_key", :string,
        description: "Repeating the same request returns the task instead of starting another."
      )

      argument("options", %{
        "type" => "object",
        "additionalProperties" => true,
        "description" => "Agent option overrides."
      })

      argument("runner_access", :boolean,
        description:
          "Let runner clients, including a worker holding the runner token, reach the task agent (default false)."
      )

      argument("labels", %{
        "type" => "object",
        "additionalProperties" => %{"type" => "string"},
        "maxProperties" => 32,
        "propertyNames" => %{"pattern" => "^[A-Za-z0-9][A-Za-z0-9._:/-]{0,62}$"},
        "description" =>
          "String labels for the task agent, as on agent_start (at most 32; keys 1-63 of A-Z a-z 0-9 . _ : / -, values up to 256 bytes). Every job of the task carries them from the first."
      })

      @impl true
      def call(%{"title" => title, "prompt" => prompt} = a, ctx) do
        GenAgentServer.MCP.Helpers.admin(ctx, "task_start", fn ->
          keys =
            ~w(persona owner tags priority provider role parent_id idempotency_key options
               runner_access labels)a

          opts = GenAgentServer.MCP.Helpers.task_opts(a, keys)

          GenAgentServer.MCP.Helpers.reply(
            GenAgentServer.task_start(title, prompt, opts),
            &%{"task" => &1}
          )
        end)
      end
    end

    tool "task_get",
      description: "Experimental. A task, its latest job's status and its last 10 events." do
      argument("task_id", :string, required: true)
      @impl true
      # Not scope-aware yet: refused for scoped principals.
      def call(_args, %{auth: %{scope: %GenAgentServer.Scope{}}}),
        do: GenAgentServer.MCP.Helpers.reply({:error, {:scope_unsupported, "task_get"}})

      def call(%{"task_id" => id}, ctx),
        do:
          GenAgentServer.MCP.Helpers.reply(
            GenAgentServer.task_get(id, GenAgentServer.MCP.Helpers.read_opts(ctx)),
            &%{"task" => &1},
            ctx
          )
    end

    tool "task_list",
      description: "Experimental. Compact task rows, most recently updated first." do
      argument("state", :string,
        enum: ~w(not_started working needs_input ready_for_review stopped done dropped)
      )

      argument("tag", :string)
      argument("owner", :string)
      argument("updated_since", :string, description: "ISO 8601 time with an offset.")
      argument("limit", :integer, minimum: 1, maximum: 200)

      @impl true
      # Not scope-aware yet: refused for scoped principals.
      def call(_args, %{auth: %{scope: %GenAgentServer.Scope{}}}),
        do: GenAgentServer.MCP.Helpers.reply({:error, {:scope_unsupported, "task_list"}})

      def call(a, ctx) do
        keys = [:state, :tag, :owner, :updated_since, :limit]
        opts = GenAgentServer.MCP.Helpers.task_opts(a, keys)
        opts = [role: GenAgentServer.MCP.Helpers.actor(ctx)] ++ opts

        GenAgentServer.MCP.Helpers.reply(
          GenAgentServer.task_list(opts),
          &%{"tasks" => &1},
          ctx
        )
      end
    end

    tool "task_update",
      description:
        "Experimental. For the worker of a task: set its state, leave a report, ask a question or list outputs." do
      argument("task_id", :string, required: true)

      argument("state", :string,
        enum: ["working", "needs_input", "ready_for_review", "stopped"],
        description: "stopped means blocked."
      )

      argument("report", :string, description: "At most 4096 bytes.")
      argument("question", :string, description: "At most 1024 bytes.")

      argument("report_key", :string,
        description:
          "The report key in the task's prompt. Required for runner and scoped callers; admins may leave it out."
      )

      argument("options", %{
        "type" => "array",
        "items" => %{"type" => "string"},
        "maxItems" => 8,
        "description" => "Answers offered for the question, at most 200 bytes each."
      })

      argument("outputs", %{
        "type" => "array",
        "maxItems" => 20,
        "items" => %{
          "type" => "object",
          "properties" => %{"label" => %{"type" => "string"}, "url" => %{"type" => "string"}},
          "required" => ["label", "url"],
          "additionalProperties" => false
        }
      })

      @impl true
      # A scoped principal reports on tasks whose agent its scope reaches
      # (only its session agent's task when that is set).
      def call(%{"task_id" => id} = a, ctx) do
        keys = [:state, :report, :question, :options, :outputs, :report_key]
        opts = GenAgentServer.MCP.Helpers.task_opts(a, keys)

        opts =
          [
            actor: GenAgentServer.MCP.Helpers.actor(ctx),
            scope: GenAgentServer.MCP.Helpers.scope(ctx)
          ] ++ opts

        GenAgentServer.MCP.Helpers.reply(
          GenAgentServer.task_update(id, opts),
          &%{"task" => &1},
          ctx
        )
      end
    end

    tool "task_message",
      description:
        "Experimental, admin only. Answer or steer a task: while its job is unfinished this is agent_message; otherwise the text is its next prompt." do
      argument("task_id", :string, required: true)
      argument("text", :string, required: true)
      argument("from", :string, description: "Sender label for a message to a running turn.")

      argument("expected_question", %{
        "type" => ["string", "null"],
        "description" =>
          "The question this text answers, exactly as task_get returns it, on a task in needs_input. If the task's question differs, it has none, or it is not in needs_input, nothing is sent and the error ends in (question_changed). If the running turn cannot take the answer now, nothing is sent and the error ends in (delivery_failed: not_live). null: no check."
      })

      @impl true
      def call(%{"task_id" => id, "text" => text} = a, ctx),
        do:
          GenAgentServer.MCP.Helpers.admin(ctx, "task_message", fn ->
            opts = GenAgentServer.MCP.Helpers.task_opts(a, [:from, :expected_question])
            GenAgentServer.MCP.Helpers.reply(GenAgentServer.task_message(id, text, opts))
          end)
    end

    tool "task_stop",
      description: "Experimental, admin only. Cancel a task's job and mark it stopped." do
      argument("task_id", :string, required: true)
      argument("reason", :string, description: "At most 1024 bytes.")
      @impl true
      def call(%{"task_id" => id} = a, ctx),
        do:
          GenAgentServer.MCP.Helpers.admin(ctx, "task_stop", fn ->
            opts = GenAgentServer.MCP.Helpers.task_opts(a, [:reason])

            GenAgentServer.MCP.Helpers.reply(
              GenAgentServer.task_stop(id, opts),
              &%{"task" => &1}
            )
          end)
    end

    tool "task_close",
      description:
        "Experimental, admin only. Close a task as done or dropped, stopping its job and agent. Closed tasks do not change." do
      argument("task_id", :string, required: true)
      argument("outcome", :string, required: true, enum: ["done", "dropped"])
      argument("note", :string, description: "At most 1024 bytes.")
      @impl true
      def call(%{"task_id" => id, "outcome" => outcome} = a, ctx),
        do:
          GenAgentServer.MCP.Helpers.admin(ctx, "task_close", fn ->
            opts = GenAgentServer.MCP.Helpers.task_opts(a, [:note])

            GenAgentServer.MCP.Helpers.reply(
              GenAgentServer.task_close(id, outcome, opts),
              &%{"task" => &1}
            )
          end)
    end

    tool "task_changes",
      description:
        "Experimental, admin only. Without a cursor, a snapshot of open tasks and a cursor; with it, the task events after it." do
      argument("cursor", :string)
      argument("owner", :string)
      argument("tag", :string)
      argument("limit", :integer, minimum: 1, maximum: 200)

      @impl true
      def call(a, ctx),
        do:
          GenAgentServer.MCP.Helpers.admin(ctx, "task_changes", fn ->
            opts = GenAgentServer.MCP.Helpers.task_opts(a, [:cursor, :owner, :tag, :limit])
            GenAgentServer.MCP.Helpers.reply(GenAgentServer.task_changes(opts))
          end)
    end

    tool "job_cancel", description: "Cancel a queued job or interrupt a running one." do
      argument("job_id", :string, required: true)
      @impl true
      def call(%{"job_id" => id}, ctx),
        do:
          GenAgentServer.MCP.Helpers.reply(
            GenAgentServer.cancel(id,
              actor: GenAgentServer.MCP.Helpers.actor(ctx),
              scope: GenAgentServer.MCP.Helpers.scope(ctx),
              server: GenAgentServer.MCP.instance()
            ),
            &%{"job" => GenAgentServer.MCP.Helpers.project_job(&1, ctx)},
            ctx
          )
    end
  end

  defmodule GenAgentServer.MCP.Helpers do
    @moduledoc false
    alias GenAgentServer.PublicError
    alias Snodo.Result

    def sent(agent, %{"route" => route} = result) do
      note =
        case route do
          "live" -> "sent to the running turn; whether that turn reads it is not known"
          "context" -> "context for the agent's next turn"
          "hook" -> "at the agent's next tool call or next prompt"
        end

      result = Map.merge(result, %{"agent" => agent, "delivery" => note})
      if route == "hook", do: Map.put(result, "queued", true), else: result
    end

    def reply(result, shape \\ & &1)
    def reply(:ok, _shape), do: {:ok, %{"ok" => true}}
    def reply({:ok, value}, shape), do: {:ok, Map.put(to_map(shape.(value)), "ok", true)}

    def reply({:ok, value, [persisted: false, warning: warning]}, shape) do
      result = if value == :ok, do: :ok, else: {:ok, value}
      {:ok, response} = reply(result, shape)
      {:ok, Map.put(response, "warning", warning)}
    end

    def reply({:error, %GenAgent.Backend.Error{} = reason}, _shape),
      do:
        {:ok,
         Result.error(PublicError.describe(reason),
           metadata: %{"error_info" => PublicError.info(reason)}
         )}

    def reply({:error, reason}, _shape), do: {:ok, Result.error(describe(reason))}

    # For tools runners can call: a runner never receives backend free text,
    # only structured codes and the option names this server produced.
    def reply({:error, reason}, shape, ctx) do
      if runner?(ctx),
        do: {:ok, Result.error(runner_describe(reason))},
        else: reply({:error, reason}, shape)
    end

    def reply(result, shape, _ctx), do: reply(result, shape)

    @doc false
    # Clients authenticated with the runner token carry `%{role: :runner}`.
    # Everything else (stdio, the admin token, no auth) is admin.
    def runner?(%{auth: %{role: :runner}}), do: true
    def runner?(_ctx), do: false

    @doc false
    # Clients authenticated with a principal token also carry their scope.
    def scope(%{auth: %{role: :runner, scope: %GenAgentServer.Scope{} = scope}}), do: scope
    def scope(_ctx), do: nil

    def admin(ctx, tool, fun) do
      if runner?(ctx), do: reply({:error, {:admin_only, tool}}), else: fun.()
    end

    # Parses the optional `view` argument once per request. The error is a
    # fixed message that never echoes the caller's value.
    def view(args) do
      case GenAgentServer.JobView.parse(Map.get(args, "view", "full")) do
        {:ok, view} ->
          {:ok, view}

        {:error, :invalid_view} ->
          {:error, Result.error(~s(invalid view: expected "full" or "summary"))}
      end
    end

    # Snodo does not enforce schema bounds at call time; summary lists are
    # polled, so their limit is checked here.
    def summary_limit(args, :summary) do
      case Map.get(args, "limit", 20) do
        n when is_integer(n) and n in 1..200 -> :ok
        _ -> {:error, Result.error("invalid limit: expected an integer from 1 to 200")}
      end
    end

    def summary_limit(_args, _view), do: :ok

    # The role projection runs first; the optional summary view (already
    # parsed) then narrows whatever the role may see, so it can never widen it.
    def wait_job(arg, seconds, inst, ctx, view \\ :full)

    def wait_job({:ok, id}, seconds, inst, %Snodo.Context{progress: progress} = ctx, view)
        when is_binary(id) and id != "" and not is_nil(progress) and is_integer(seconds) and
               seconds > 0 do
      opts = [server: inst, actor: actor(ctx), scope: scope(ctx), view: view]
      deadline = System.monotonic_time(:millisecond) + min(seconds, 600) * 1000
      result = await_with_progress(id, deadline, opts, ctx)
      reply(result, &%{"job" => &1}, ctx)
    end

    def wait_job({:ok, id}, seconds, inst, ctx, view) do
      seconds = seconds |> max(0) |> min(600)

      hidden = {:error, {:unknown_job, id}}

      hidden? = fn ->
        case scope(ctx) do
          nil ->
            runner?(ctx) and GenAgentServer.job_hidden_from_runners?(id, server: inst)

          scope ->
            not GenAgentServer.job_visible_to_scope?(id, scope, server: inst)
        end
      end

      result =
        cond do
          hidden?.() -> hidden
          seconds > 0 -> GenAgentServer.await(id, seconds * 1000, server: inst)
          true -> GenAgentServer.get_job(id, server: inst)
        end

      # Access can be revoked while waiting.
      result = if hidden?.(), do: hidden, else: result

      reply(
        result,
        &%{"job" => GenAgentServer.JobView.apply(project_job(&1, ctx), view)},
        ctx
      )
    end

    def wait_job(error, _seconds, _inst, ctx, _view), do: reply(error, & &1, ctx)

    @progress_interval_ms 500

    defp await_with_progress(id, deadline, opts, ctx) do
      owner = self()

      # Keep the settlement wait active while the transport acknowledges progress.
      reporter =
        Task.async(fn ->
          ctx = Snodo.Progress.handoff(ctx, owner, self())
          sample_progress(id, deadline, Keyword.put(opts, :view, :summary), ctx, 0)
        end)

      try do
        with {:ok, [job]} <-
               GenAgentServer.RunnerView.await_many([id], :all, remaining_ms(deadline), opts),
             do: {:ok, job}
      after
        Task.shutdown(reporter, :brutal_kill)
      end
    end

    defp sample_progress(id, deadline, opts, ctx, reported) do
      Process.sleep(min(remaining_ms(deadline), @progress_interval_ms))

      with true <- remaining_ms(deadline) > 0,
           {:ok, %{"status" => status, "progress" => %{"events" => count}}}
           when status in ["queued", "running"] <- GenAgentServer.RunnerView.get_job(id, opts),
           true <- remaining_ms(deadline) > 0,
           :ok <- if(count > reported, do: Snodo.Progress.report(ctx, count), else: :ok) do
        sample_progress(id, deadline, opts, ctx, max(count, reported))
      else
        _ -> :ok
      end
    rescue
      # The summary read can lose its ETS table during a scheduler restart.
      ArgumentError -> :ok
    catch
      :exit, _ -> :ok
    end

    defp remaining_ms(deadline), do: max(0, deadline - System.monotonic_time(:millisecond))

    defp instance, do: GenAgentServer.MCP.instance()

    @doc false
    def actor(ctx), do: if(runner?(ctx), do: :runner, else: :admin)

    # The arguments given, as keyword options for the server's instance.
    def task_opts(args, keys) do
      given =
        for key <- keys,
            {:ok, value} <- [Map.fetch(args, Atom.to_string(key))],
            do: {key, value}

      [server: instance()] ++ given
    end

    @doc false
    def read_opts(ctx),
      do: [server: GenAgentServer.MCP.instance(), role: actor(ctx), scope: scope(ctx)]

    @doc false
    def label_filter(filter, ctx) do
      case GenAgentServer.Labels.validate(filter) do
        :ok -> :ok
        {:error, _} = e -> {:error, elem(reply(e, & &1, ctx), 1)}
      end
    end

    # The runner projection lives in GenAgentServer.RunnerView; these keep the
    # adapter's ctx-based calls.
    def project_job(job, ctx), do: GenAgentServer.RunnerView.job(job, view_opts(ctx))
    def list_entry(job, ctx), do: GenAgentServer.RunnerView.list_entry(job, view_opts(ctx))
    defdelegate brief(job), to: GenAgentServer.RunnerView

    defp view_opts(ctx) do
      [
        actor: actor(ctx),
        scope: scope(ctx),
        server: instance(),
        runner_reach: Map.get(ctx, :runner_reach)
      ]
    end

    defp to_map(m) when is_map(m), do: m
    defp to_map(v), do: %{"value" => v}

    defp describe(reason), do: GenAgentServer.RunnerView.error_text(reason, actor: :admin)

    defp runner_describe(reason),
      do: GenAgentServer.RunnerView.error_text(reason, actor: :runner)
  end

  defmodule GenAgentServer.MCP.RequestGate do
    @moduledoc """
    Snodo request gate for the HTTP listener, in this order:

      1. Exactly one `Host` header, naming `localhost` or the bound address
         (compared as an address, so equivalent IPv6 spellings match), with
         the bound port, which must be fixed (DNS rebinding protection).
         Otherwise 403.
      2. Zero or one `Origin` header. When present it must be listed in
         `:allowed_origins` (none by default); a request without one (CLI
         clients) passes. Otherwise 403.
      3. With a `:token`, `Authorization: Bearer <token>` is required (admin);
         the optional `:runner_token` grants the restricted `:runner` role.
         Without a token the request is admin (loopback, `--no-token`).
    """
    @behaviour Snodo.Transport.StreamableHTTP.RequestGate
    alias Snodo.Transport.StreamableHTTP.Response

    @impl true
    def init(opts, _ctx) do
      validate!(opts)
      ip = Keyword.get(opts, :ip, {127, 0, 0, 1})

      %{
        token: opts[:token],
        runner_token: opts[:runner_token],
        principals: Keyword.get(opts, :principals, []),
        ip: ip,
        port: Keyword.fetch!(opts, :port),
        origins: opts |> Keyword.get(:allowed_origins, []) |> Enum.map(&normalize_origin/1)
      }
    end

    @doc """
    Raises `ArgumentError` for combinations that would silently weaken access:
    a runner token without an admin token (the listener would be open), equal
    tokens (the runner token would be admin), and a port that is not fixed
    (Host cannot be pinned to an ephemeral port).
    """
    # One check per listener option.
    # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
    def validate!(opts) do
      token = opts[:token]
      runner = opts[:runner_token]

      principals = Keyword.get(opts, :principals, [])
      principal_tokens = for {t, _scope} <- principals, do: t
      tokens = Enum.reject([token, runner | principal_tokens], &is_nil/1)

      cond do
        runner && is_nil(token) ->
          raise ArgumentError, "runner_token requires token (the admin token)"

        principals != [] and is_nil(token) ->
          raise ArgumentError, "principals require token (the admin token)"

        not Enum.all?(principals, &valid_principal?/1) ->
          raise ArgumentError, "principals must be {token, %GenAgentServer.Scope{}} pairs"

        Enum.uniq(tokens) != tokens ->
          raise ArgumentError,
                "every token (admin, runner, principals) must differ from the others"

        length(Enum.uniq_by(principals, fn {_t, scope} -> scope.name end)) != length(principals) ->
          raise ArgumentError, "principal names must be unique"

        runner && runner == token ->
          raise ArgumentError, "runner_token must differ from token"

        not (is_integer(opts[:port]) and opts[:port] in 1..65_535) ->
          raise ArgumentError,
                "the HTTP listener needs a fixed port (1..65535): Host is checked against it"

        true ->
          :ok
      end
    end

    defp valid_principal?({t, %GenAgentServer.Scope{}}) when is_binary(t) and t != "", do: true
    defp valid_principal?(_), do: false

    @impl true
    def check(request, state) do
      with :ok <- check_host(values(request, "host"), state),
           :ok <- check_origin(values(request, "origin"), state) do
        authenticate(values(request, "authorization") |> List.first(), state)
      else
        :forbidden -> forbidden()
      end
    rescue
      # Whatever a hostile header does to the parsers, the answer is a 403,
      # never a dropped connection.
      _ -> forbidden()
    end

    defp forbidden, do: {:response, %Response{status: 403, headers: [], body: ""}}

    defp values(request, name),
      do: for({k, v} <- request.headers, String.downcase(k) == name, do: v)

    defp check_host([host], %{ip: ip, port: port}) do
      # Anything that does not parse is refused, never an exception.
      with true <- visible_ascii?(String.trim(host)),
           [_, name, p] <-
             Regex.run(~r/^(\[[^\[\]]*\]|[^:\[\]]*):(\d{1,5})$/, String.trim(host)),
           true <- String.to_integer(p) == port,
           true <- host_name_ok?(name, ip) do
        :ok
      else
        _ -> :forbidden
      end
    end

    # Missing or repeated Host headers are ambiguous.
    defp check_host(_other, _state), do: :forbidden

    # Checked before any charlist or address conversion.
    defp visible_ascii?(bin),
      do: bin != "" and for(<<b <- bin>>, b not in 0x21..0x7E, do: b) == []

    # `localhost`, or an address literal equal to the bound one as an address
    # (so `[0:0:0:0:0:0:0:1]` is `::1`).
    defp host_name_ok?(name, ip) do
      name = String.downcase(name)

      parsed =
        case name do
          "[" <> rest ->
            :inet.parse_ipv6strict_address(String.to_charlist(String.trim_trailing(rest, "]")))

          _ ->
            :inet.parse_ipv4strict_address(String.to_charlist(name))
        end

      name == "localhost" or parsed == {:ok, ip}
    end

    defp check_origin([], _state), do: :ok

    defp check_origin([origin], %{origins: origins}),
      do: if(normalize_origin(origin) in origins, do: :ok, else: :forbidden)

    defp check_origin(_repeated, _state), do: :forbidden

    defp normalize_origin(origin), do: origin |> String.trim() |> String.downcase()

    # The admin token grants everything; the optional runner token grants the
    # restricted `:runner` role (see `GenAgentServer.MCP.Helpers.runner?/1`).
    defp authenticate(_presented, %{token: nil}),
      do: {:ok, %{subject: "gen-agent-server-client", role: :admin}}

    defp authenticate(presented, %{token: token, runner_token: runner_token} = state) do
      case presented do
        "Bearer " <> given ->
          # Every principal token is compared, so the time taken does not say
          # which one matched.
          scoped =
            Enum.reduce(Map.get(state, :principals, []), nil, fn {t, scope}, found ->
              if same?(given, t), do: scope, else: found
            end)

          cond do
            same?(given, token) ->
              {:ok, %{subject: "gen-agent-server-client", role: :admin}}

            runner_token && same?(given, runner_token) ->
              {:ok, %{subject: "gen-agent-server-runner", role: :runner}}

            scoped ->
              {:ok, %{subject: "principal:" <> scoped.name, role: :runner, scope: scoped}}

            true ->
              unauthorized()
          end

        _ ->
          unauthorized()
      end
    end

    defp same?(given, token),
      do: byte_size(given) == byte_size(token) and :crypto.hash_equals(given, token)

    defp unauthorized,
      do: {:response, %Response{status: 401, headers: [{"www-authenticate", "Bearer"}], body: ""}}
  end
end
