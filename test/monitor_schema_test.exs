defmodule GenAgentServer.MonitorSchemaTest do
  use ExUnit.Case, async: false

  alias GenAgentServer, as: Server
  alias Snodo.Schema.Validator.Basic

  @opts [server: __MODULE__]
  @index "gen-agent-server://schemas"
  @monitor "gen-agent-server://schemas/monitor/v2"
  @wait_many "gen-agent-server://schemas/job_wait_many/v1"
  @job_events "gen-agent-server://schemas/job_events/v1"
  @history_list "gen-agent-server://schemas/history_list/v1"

  setup do
    previous = Server.MCP.instance()
    # No instance runs under this name unless a test starts one.
    Server.MCP.put_instance(__MODULE__)

    assert {:ok, admin} = Snodo.Client.direct(Server.MCP.runtime())

    assert {:ok, runner} =
             Snodo.Client.direct(Server.MCP.runtime(), auth: %{role: :runner, subject: "r"})

    on_exit(fn ->
      Snodo.Client.close(admin)
      Snodo.Client.close(runner)
      Server.MCP.put_instance(previous)
    end)

    %{admin: admin, runner: runner}
  end

  test "both scopes discover and read the same static resources", ctx do
    documents =
      for client <- [ctx.admin, ctx.runner] do
        assert {:ok, resources} = Snodo.Client.list_resources(client)
        listed = Map.new(resources, &{&1["uri"], &1})

        for uri <- [@index, @monitor, @wait_many, @job_events, @history_list] do
          assert %{"mimeType" => "application/json", "name" => _, "description" => _} =
                   listed[uri]
        end

        {read(client, @index), read(client, @monitor)}
      end

    assert [{index, schema}, {index, schema}] = documents

    assert index == %{
             "schemas" => [
               %{
                 "tool" => "monitor",
                 "version" => 1,
                 "uri" => @index <> "/monitor/v1",
                 "mimeType" => "application/json"
               },
               %{
                 "tool" => "monitor",
                 "version" => 2,
                 "uri" => @monitor,
                 "mimeType" => "application/json"
               },
               %{
                 "tool" => "job_wait_many",
                 "version" => 1,
                 "uri" => @wait_many,
                 "mimeType" => "application/json"
               },
               %{
                 "tool" => "job_events",
                 "version" => 1,
                 "uri" => @job_events,
                 "mimeType" => "application/json"
               },
               %{
                 "tool" => "history_list",
                 "version" => 1,
                 "uri" => @history_list,
                 "mimeType" => "application/json"
               }
             ]
           }

    assert schema["$id"] == @monitor
    assert schema["$schema"] == "https://json-schema.org/draft/2020-12/schema"
  end

  test "job_events exposes safe pages that match the schema", %{admin: admin, runner: runner} do
    start_supervised!(
      {Server,
       name: __MODULE__, backends: %{"fake" => Server.FakeBackend}, base: %{"backend" => "fake"}}
    )

    agent = "event-schema"
    assert {:ok, _} = Server.start_agent(agent, @opts ++ [runner_access: true])
    on_exit(fn -> GenAgent.stop(agent) end)
    assert {:ok, id} = Server.submit(agent, "tool", @opts ++ [actor: :runner])
    assert {:ok, %{"status" => "completed"}} = Server.await(id, 5_000, @opts)

    args = %{"job_id" => id, "limit" => 1}

    assert {:ok, %{"isError" => false, "structuredContent" => first}} =
             Snodo.Client.call_tool(runner, "job_events", args)

    schema = read(runner, @job_events)
    assert conforms?(first, schema)
    assert %{"job_id" => ^id, "events" => [%{"kind" => "tool_use"}], "has_more" => true} = first

    assert {:ok, %{"isError" => false, "structuredContent" => second}} =
             Snodo.Client.call_tool(admin, "job_events", Map.put(args, "cursor", first["cursor"]))

    assert conforms?(second, schema)
    assert %{"events" => [%{"kind" => "text"}]} = second

    assert {:ok, %{"isError" => true, "content" => [%{"text" => text}]}} =
             Snodo.Client.call_tool(runner, "job_events", Map.put(args, "cursor", "bad"))

    assert text =~ "invalid cursor"

    assert {:ok, admin_job} = Server.submit(agent, "tool", @opts)
    assert {:ok, _} = Server.await(admin_job, 5_000, @opts)

    assert {:ok, %{"isError" => true, "content" => [%{"text" => text}]}} =
             Snodo.Client.call_tool(runner, "job_events", %{"job_id" => admin_job})

    assert text =~ "unknown_job"
  end

  test "unknown schema URIs are errors", %{admin: admin, runner: runner} do
    for client <- [admin, runner],
        uri <- [@index <> "/", @index <> "/monitor", @index <> "/monitor/v3"] do
      assert {:error, %Snodo.Error{}} = Snodo.Client.read_resource(client, uri)
    end
  end

  test "capacity reports only numeric limits or null", %{admin: admin} do
    start_supervised!(
      {Server,
       name: __MODULE__,
       backends: %{"fake" => Server.FakeBackend},
       base: %{"backend" => "fake"},
       max_pending: 1.5,
       max_concurrent_per_backend: %{"unused" => "unexpected-config-value", "fake" => 0.5}}
    )

    assert {:ok, _} = Server.start_agent("schema-fractional", @opts)
    on_exit(fn -> GenAgent.stop("schema-fractional") end)
    assert {:ok, _} = Server.submit("schema-fractional", "slow:15000", @opts)
    snapshot = monitor(admin)
    assert snapshot["capacity"]["max_pending"] == 1.5

    assert [
             %{"backend" => "fake", "max_concurrent" => 0.5, "saturated" => true},
             %{"backend" => "unused", "max_concurrent" => nil}
           ] = snapshot["capacity"]["backends"]

    refute JSON.encode!(snapshot) =~ "unexpected-config-value"
    assert conforms?(snapshot, read(admin, @monitor))
  end

  test "real monitor responses conform in both scopes", ctx do
    start_supervised!(
      {Server,
       name: __MODULE__,
       store: {Server.Store.Memory, []},
       backends: %{"fake" => Server.FakeBackend},
       base: %{"backend" => "fake", "options" => %{}},
       max_concurrent: 2,
       max_pending: :infinity,
       max_concurrent_per_backend: %{"fake" => 2}}
    )

    schema = read(ctx.admin, @monitor)

    for client <- [ctx.admin, ctx.runner] do
      empty = monitor(client)
      assert %{"active_jobs" => [], "oldest_queue_age_ms" => nil} = empty
      assert conforms?(empty, schema)
    end

    for agent <- ["schema-one", "schema-two"] do
      assert {:ok, _} = Server.start_agent(agent, @opts ++ [runner_access: true])
      on_exit(fn -> GenAgent.stop(agent) end)
    end

    for {agent, prompt} <- [
          {"schema-one", "slow:15000"},
          {"schema-two", "session-slow:15000"},
          {"schema-one", "queued"}
        ] do
      assert {:ok, _} = Server.submit(agent, prompt, @opts ++ [actor: :runner])
    end

    admin = monitor(ctx.admin)
    runner = monitor(ctx.runner)

    for {scope, snapshot} <- [{"admin", admin}, {"runner", runner}] do
      assert snapshot["scope"] == scope
      assert Enum.map(snapshot["active_jobs"], & &1["status"]) == ~w(running running queued)
      assert conforms?(snapshot, schema)
    end

    assert %{"capacity" => %{"max_pending" => nil}} = admin
    refute Map.has_key?(runner, "capacity")

    # The contract is closed: scope-specific and unknown fields are rejected.
    refute conforms?(Map.put(runner, "capacity", admin["capacity"]), schema)
    refute conforms?(Map.delete(admin, "capacity"), schema)
    refute conforms?(update_in(admin["job_store"], &Map.delete(&1, "queue")), schema)
    refute conforms?(put_job(runner, "backend", "fake"), schema)
    refute conforms?(put_job(admin, "prompt", "private"), schema)
    refute conforms?(put_job(admin, "status", "completed"), schema)

    # Reading with live jobs returns the same static document.
    assert read(ctx.runner, @monitor) == schema
  end

  defp read(client, uri) do
    assert {:ok, %{"contents" => [content]}} = Snodo.Client.read_resource(client, uri)
    assert %{"uri" => ^uri, "mimeType" => "application/json", "text" => text} = content
    JSON.decode!(text)
  end

  defp monitor(client) do
    assert {:ok, %{"isError" => false, "structuredContent" => snapshot}} =
             Snodo.Client.call_tool(client, "monitor", %{})

    snapshot
  end

  defp put_job(snapshot, key, value) do
    update_in(snapshot["active_jobs"], fn [job | rest] -> [Map.put(job, key, value) | rest] end)
  end

  # Snodo's basic validator ignores `oneOf`, so apply it here at every level
  # this schema uses it and leave the other keywords to the validator.
  defp conforms?(value, schema),
    do: Basic.validate(value, schema) == :ok and one_of?(value, schema)

  defp one_of?(value, %{"oneOf" => branches}),
    do: Enum.count(branches, &conforms?(value, &1)) == 1

  defp one_of?(value, %{"properties" => properties}) when is_map(value) do
    Enum.all?(value, fn {key, child} -> one_of?(child, Map.get(properties, key, %{})) end)
  end

  defp one_of?(value, %{"items" => items}) when is_list(value),
    do: Enum.all?(value, &conforms?(&1, items))

  defp one_of?(_value, _schema), do: true
end
