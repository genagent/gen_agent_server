defmodule GenAgentServer.LiveDeliveryTest do
  use ExUnit.Case, async: false

  alias GenAgentServer.{Backends, PublicError}

  @moduletag :tmp_dir
  @moduletag :capture_log

  setup ctx do
    for {n, _} <- GenAgent.list(), do: GenAgent.stop(n)
    on_exit(fn -> for {n, _} <- GenAgent.list(), do: GenAgent.stop(n) end)
    Process.register(self(), :live_sink)

    token_file = Path.join(ctx.tmp_dir, "runner-token")
    File.write!(token_file, "token")

    start_supervised!(
      {GenAgentServer,
       backends: %{"live" => %{module: GenAgentServer.FakeLiveBackend, hooks: :claude}},
       base: %{"backend" => "live", "options" => %{"working_dir" => ctx.tmp_dir}},
       hooks: [url: "http://127.0.0.1:4790/mcp", token_file: token_file]}
    )

    {:ok, admin} = Snodo.Client.direct(GenAgentServer.MCP.runtime())

    {:ok, runner} =
      Snodo.Client.direct(GenAgentServer.MCP.runtime(), auth: %{role: :runner, subject: "r"})

    {:ok, admin: admin, runner: runner}
  end

  defp call(client, tool, args) do
    {:ok, r} = Snodo.Client.call_tool(client, tool, args, timeout: 30_000)
    {r["isError"] == true, r["structuredContent"] || hd(r["content"])["text"]}
  end

  defp start(name, opts \\ []) do
    {hooks?, opts} = Keyword.pop(opts, :hooks, false)
    options = %{"hooks" => hooks?}

    {:ok, ^name} =
      GenAgentServer.start_agent(
        name,
        Keyword.merge([options: options, runner_access: true], opts)
      )

    name
  end

  defp busy(name) do
    {:ok, _job} = GenAgentServer.submit(name, "slow:5000")
    wait_processing(name, 200)
    name
  end

  defp wait_processing(name, tries) do
    case GenAgentServer.get_agent(name) do
      {:ok, %{"state" => "processing"}} ->
        :ok

      _ when tries > 0 ->
        Process.sleep(10)
        wait_processing(name, tries - 1)
    end
  end

  defp pending(name) do
    {:ok, %{"hooks" => %{"pending" => pending}}} = GenAgentServer.get_agent(name)
    pending
  end

  describe "routes" do
    test "a running turn gets the message live, once, and not through hooks" do
      busy(start("w", hooks: true))

      assert {:ok, %{"route" => "live"}} = GenAgentServer.message("w", "hi", from: "lead")
      assert_received {:deliver, "hi", :join, "lead"}
      refute_received {:deliver, _, _, _}
      assert pending("w") == 0
    end

    test "with no turn running the message is context for the next one" do
      start("w", hooks: true)

      assert {:ok, %{"route" => "context"}} = GenAgentServer.message("w", "hi")
      assert_received {:deliver, "hi", :context, "unknown"}
      refute_received {:deliver, _, _, _}
      assert pending("w") == 0
    end

    test "unsupported or no session falls back to the hooks inbox" do
      start("w", hooks: true)

      for {text, n} <- Enum.with_index(["unsupported", "old-cli", "no-session"], 1) do
        assert {:ok, %{"route" => "hook", "pending" => ^n}} = GenAgentServer.message("w", text)
      end

      busy("w")

      assert {:ok, %{"route" => "hook", "pending" => 4}} =
               GenAgentServer.message("w", "no-session")
    end

    test "without hooks the fallback is the error naming the alternatives" do
      start("w")

      assert {:error, {:hooks_not_enabled, "w"} = reason} =
               GenAgentServer.message("w", "unsupported")

      assert PublicError.describe(reason) =~ "submit"
      assert PublicError.describe(reason) =~ "agent_notify"
    end

    test "without hooks, no session yet is its own error" do
      start("w")

      assert {:error, {:delivery_failed, "w", :no_session} = reason} =
               GenAgentServer.message("w", "no-session")

      assert PublicError.describe(reason) =~ "no session yet"
      assert PublicError.describe(reason) =~ "not sent"
    end

    test "other delivery errors are returned and never fall back" do
      start("w", hooks: true)

      cases = [
        {"busy", :deliver_busy, "not sent"},
        {"failed", :deliver_failed, "outcome is unknown"},
        {"crash", :deliver_failed, "outcome is unknown"},
        {"bad-text", :invalid_text, "not sent"},
        {"bad-from", :invalid_from, "not sent"}
      ]

      check = fn mode ->
        for {text, kind, words} <- cases do
          assert {:error, {:delivery_failed, "w", ^kind} = reason} =
                   GenAgentServer.message("w", text)

          assert PublicError.describe(reason) =~ words
          assert PublicError.describe(reason) =~ "No other route"
          refute PublicError.describe(reason) =~ "SECRET"
          assert_received {:deliver, ^text, ^mode, _}
          refute_received {:deliver, _, _, _}
          assert pending("w") == 0
        end
      end

      check.(:context)
      busy("w")
      check.(:join)
    end

    test "the server's limits apply before any route" do
      busy(start("w"))

      assert {:error, {:message_too_large, 4096}} =
               GenAgentServer.message("w", String.duplicate("a", 4097))

      assert {:error, {:invalid_message, :text}} = GenAgentServer.message("w", " ")

      assert {:error, {:invalid_message, :from}} =
               GenAgentServer.message("w", "x", from: String.duplicate("a", 65))

      refute_received {:deliver, _, _, _}
    end
  end

  describe "MCP and access" do
    test "responses name the route and errors are public", ctx do
      start("w", hooks: true)

      assert {false, %{"route" => "context", "agent" => "w"} = response} =
               call(ctx.runner, "agent_message", %{"agent" => "w", "text" => "hi"})

      refute Map.has_key?(response, "queued")

      assert {false, %{"route" => "hook", "queued" => true, "pending" => 1}} =
               call(ctx.admin, "agent_message", %{"agent" => "w", "text" => "unsupported"})

      busy("w")

      assert {false, %{"ok" => true, "route" => "live"}} =
               call(ctx.admin, "agent_message", %{"agent" => "w", "text" => "hi"})

      for client <- [ctx.admin, ctx.runner] do
        assert {true, message} =
                 call(client, "agent_message", %{"agent" => "w", "text" => "failed"})

        assert message =~ "outcome is unknown"
        refute message =~ "SECRET"
      end
    end

    test "a runner cannot reach an agent without runner access", ctx do
      busy(start("private", runner_access: false))

      assert {:error, {:unknown_agent, "private"}} =
               GenAgentServer.message("private", "hi", actor: :runner)

      assert {true, _} =
               call(ctx.runner, "agent_message", %{"agent" => "private", "text" => "hi"})

      refute_received {:deliver, _, _, _}
      assert {:ok, %{"route" => "live"}} = GenAgentServer.message("private", "hi")
    end

    test "agent_get shows how the agent can be reached", ctx do
      start("w")

      assert {false, %{"delivery" => "live"}} =
               call(ctx.runner, "agent_get", %{"agent" => "w"})
    end
  end

  describe "Claude mode" do
    defp claude(name, options) do
      {:ok, ^name} =
        GenAgentServer.start_agent(name,
          backend: "claude",
          options: options,
          runner_access: true
        )

      {:ok, %{"delivery" => delivery}} = GenAgentServer.get_agent(name)
      delivery
    end

    test "per-turn is the default and uses hooks; duplex is live" do
      assert claude("plain", %{}) == "none"
      assert claude("turns", %{"hooks" => true}) == "hook"
      assert claude("duplex", %{"mode" => "duplex", "hooks" => true}) == "live"

      # The real adapter: per-turn is unsupported, and duplex has no CLI
      # process before its first turn. Both reach the hooks inbox.
      for name <- ["turns", "duplex"] do
        assert {:ok, %{"route" => "hook", "pending" => 1}} = GenAgentServer.message(name, "hi")
      end

      assert {:error, {:hooks_not_enabled, "plain"}} = GenAgentServer.message("plain", "hi")
    end

    test "admins set mode; runners may not" do
      persona = %{"backend" => "claude", "options" => %{"mode" => "duplex"}}
      assert :ok == elem_ok(GenAgentServer.put_persona("duplex", persona))

      claude = Backends.registry()["claude"]

      assert {:error, {:runner_forbidden_options, ["mode"]}} =
               Backends.check_runner_overrides(claude, %{"mode" => "duplex"})

      assert {:error, {:runner_forbidden_options, ["mode"]}} =
               GenAgentServer.run("hi",
                 persona: "duplex",
                 options: %{"mode" => "per_turn"},
                 actor: :runner
               )
    end

    defp elem_ok({:error, _} = error), do: error
    defp elem_ok(_), do: :ok
  end
end
