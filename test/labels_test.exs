defmodule GenAgentServer.LabelsTest do
  use ExUnit.Case, async: false

  alias GenAgentServer.Labels

  @backends %{"fake" => %{module: GenAgentServer.FakeBackend, atom_values: ["mode"]}}
  @base %{"backend" => "fake", "options" => %{}}

  setup do
    for {n, _} <- GenAgent.list(), do: GenAgent.stop(n)
    path = Path.join(System.tmp_dir!(), "gas-labels-#{System.unique_integer([:positive])}.json")
    on_exit(fn -> File.rm(path) end)
    {:ok, path: path}
  end

  defp boot(path, extra \\ []) do
    opts =
      Keyword.merge(
        [store: {GenAgentServer.Store.File, path: path}, backends: @backends, base: @base],
        extra
      )

    start_supervised!({GenAgentServer, opts}, restart: :temporary)
  end

  defp names(list), do: Enum.map(list, & &1["name"])

  describe "GenAgentServer.Labels" do
    test "validate/1 checks shape, count, keys and values" do
      assert :ok = Labels.validate(%{})
      assert :ok = Labels.validate(%{"team" => "infra", "a.b/c:d-e_f" => ""})

      assert {:error, {:invalid_labels, :not_an_object}} = Labels.validate(["a"])
      assert {:error, {:invalid_labels, :not_an_object}} = Labels.validate(nil)

      too_many = Map.new(1..33, &{"k#{&1}", "v"})
      assert {:error, {:invalid_labels, :too_many}} = Labels.validate(too_many)
      assert :ok = Labels.validate(Map.new(1..32, &{"k#{&1}", "v"}))

      for key <- ["", "-lead", "has space", String.duplicate("k", 64), "é", "k\n"] do
        assert {:error, {:invalid_labels, {:key, ^key}}} = Labels.validate(%{key => "v"})
      end

      assert {:error, {:invalid_labels, {:key, :atom}}} = Labels.validate(%{atom: "v"})
      assert :ok = Labels.validate(%{String.duplicate("k", 63) => "v"})

      for value <- [1, true, nil, %{}, String.duplicate("v", 257), "a\nb", <<0xFF>>] do
        assert {:error, {:invalid_labels, {:value, "k"}}} = Labels.validate(%{"k" => value})
      end

      assert :ok = Labels.validate(%{"k" => String.duplicate("v", 256)})
    end

    test "merge/2 sets keys, removes keys set to nil, and validates the result" do
      assert {:ok, %{"a" => "1", "c" => "3"}} =
               Labels.merge(%{"a" => "0", "b" => "2"}, %{"a" => "1", "b" => nil, "c" => "3"})

      assert {:ok, %{}} = Labels.merge(nil, %{"gone" => nil})

      assert {:error, {:invalid_labels, {:key, "bad key"}}} =
               Labels.merge(%{}, %{"bad key" => "v"})

      assert {:ok, %{"ok" => "v"}} =
               Labels.merge(%{"bad key" => "v", "ok" => "v"}, %{"bad key" => nil})

      assert {:error, {:invalid_labels, {:value, "a"}}} = Labels.merge(%{}, %{"a" => 1})
      assert {:error, {:invalid_labels, :not_an_object}} = Labels.merge(%{}, "x")

      full = Map.new(1..32, &{"k#{&1}", "v"})
      assert {:error, {:invalid_labels, :too_many}} = Labels.merge(full, %{"one-more" => "v"})
      assert {:ok, _} = Labels.merge(full, %{"k1" => nil, "one-more" => "v"})
    end

    test "matches?/2 is an exact match on every pair" do
      labels = %{"team" => "infra", "tier" => "2"}
      assert Labels.matches?(labels, %{})
      assert Labels.matches?(labels, %{"team" => "infra"})
      assert Labels.matches?(labels, labels)
      refute Labels.matches?(labels, %{"team" => "Infra"})
      refute Labels.matches?(labels, %{"team" => "infra", "zone" => "a"})
      refute Labels.matches?(labels, %{"tier" => ""})
    end
  end

  test "labels are stored, returned, filtered on and survive a restart", %{path: path} do
    boot(path)

    assert {:ok, "a"} =
             GenAgentServer.start_agent("a", labels: %{"team" => "infra", "tier" => "1"})

    assert {:ok, "b"} = GenAgentServer.start_agent("b", labels: %{"team" => "infra"})
    assert {:ok, "c"} = GenAgentServer.start_agent("c")
    assert {:ok, "d"} = GenAgentServer.start_agent("d", labels: %{team: "ops"})
    assert names(GenAgentServer.list_agents(labels: %{team: "ops"})) == ["d"]
    assert :ok = GenAgentServer.stop_agent("d")

    assert {:ok, %{"labels" => %{"team" => "infra", "tier" => "1"}}} =
             GenAgentServer.get_agent("a")

    assert {:ok, %{"labels" => %{}}} = GenAgentServer.get_agent("c")

    all = GenAgentServer.list_agents()
    assert names(all) == ["a", "b", "c"]
    assert Enum.find(all, &(&1["name"] == "b"))["labels"] == %{"team" => "infra"}

    assert names(GenAgentServer.list_agents(labels: %{})) == ["a", "b", "c"]
    assert names(GenAgentServer.list_agents(labels: %{"team" => "infra"})) == ["a", "b"]

    assert names(GenAgentServer.list_agents(labels: %{"team" => "infra", "tier" => "1"})) ==
             ["a"]

    assert GenAgentServer.list_agents(labels: %{"team" => "ops"}) == []

    assert {:error, {:invalid_labels, {:value, "team"}}} =
             GenAgentServer.list_agents(labels: %{"team" => 1})

    stop_supervised!(GenAgentServer)
    for {n, _} <- GenAgent.list(), do: GenAgent.stop(n)
    boot(path)

    assert {:ok, %{"labels" => %{"team" => "infra", "tier" => "1"}}} =
             GenAgentServer.get_agent("a")

    assert names(GenAgentServer.list_agents(labels: %{"team" => "infra"})) == ["a", "b"]
  end

  test "invalid labels on agent_start are refused and nothing is created", %{path: path} do
    boot(path)

    assert {:error, {:invalid_labels, :not_an_object}} =
             GenAgentServer.start_agent("x", labels: "team=infra")

    assert {:error, {:invalid_labels, {:key, "bad key"}}} =
             GenAgentServer.start_agent("x", labels: %{"bad key" => "v"})

    assert {:error, {:invalid_labels, {:value, "k"}}} =
             GenAgentServer.start_agent("x", labels: %{"k" => nil})

    assert {:error, {:unknown_agent, "x"}} = GenAgentServer.get_agent("x")
    assert GenAgentServer.list_agents() == []
  end

  test "an update of only labels merges them without restarting a busy agent", %{path: path} do
    boot(path)
    assert {:ok, _} = GenAgentServer.start_agent("w", labels: %{"a" => "1", "b" => "2"})
    pid = GenAgent.whereis("w")

    assert {:ok, job} = GenAgentServer.submit("w", "slow:300")

    assert {:ok, %{"labels" => %{"a" => "10", "c" => "3"}}} =
             GenAgentServer.update_agent("w", %{
               "labels" => %{"a" => "10", "b" => nil, "c" => "3"}
             })

    assert GenAgent.whereis("w") == pid

    # The agent really was busy: any other update is refused until it is idle.
    assert {:error, :busy} = GenAgentServer.update_agent("w", %{"labels" => nil})
    assert {:ok, %{"status" => "completed"}} = GenAgentServer.await(job, 5_000)

    # A nil labels value changes no labels (alone it is an empty update).
    assert {:ok, %{"labels" => %{"a" => "10", "c" => "3"}}} =
             GenAgentServer.update_agent("w", %{"labels" => nil})

    assert {:error, {:invalid_labels, {:value, "a"}}} =
             GenAgentServer.update_agent("w", %{"labels" => %{"a" => 1}})

    assert {:ok, %{"labels" => %{"a" => "10", "c" => "3"}}} = GenAgentServer.get_agent("w")

    # Together with other changes, labels apply with the restart.
    assert {:ok, %{"labels" => %{"a" => "10", "c" => "3", "d" => "4"}}} =
             GenAgentServer.update_agent("w", %{
               "options" => %{"mode" => "loud"},
               "labels" => %{"d" => "4"}
             })

    refute GenAgent.whereis("w") == pid

    # A failed update with other changes keeps the old labels.
    assert {:error, {:invalid_labels, _}} =
             GenAgentServer.update_agent("w", %{
               "options" => %{"mode" => "normal"},
               "labels" => %{"bad key" => "v"}
             })

    assert {:ok, %{"labels" => %{"a" => "10", "c" => "3", "d" => "4"}}} =
             GenAgentServer.get_agent("w")

    stop_supervised!(GenAgentServer)
    for {n, _} <- GenAgent.list(), do: GenAgent.stop(n)
    boot(path)

    assert {:ok, %{"labels" => %{"a" => "10", "c" => "3", "d" => "4"}}} =
             GenAgentServer.get_agent("w")
  end

  test "a seed with invalid labels is quarantined and can be repaired", %{path: path} do
    boot(path,
      agents: %{
        "seeded" => %{"labels" => %{"team" => "infra"}},
        "broken" => %{"labels" => %{"bad key" => "v", "team" => "infra"}}
      }
    )

    assert {:ok, %{"labels" => %{"team" => "infra"}}} = GenAgentServer.get_agent("seeded")
    assert {:ok, %{"state" => "invalid", "labels" => %{}}} = GenAgentServer.get_agent("broken")

    # The filter sees the valid seed only; the broken one has no valid labels.
    assert names(GenAgentServer.list_agents(labels: %{"team" => "infra"})) == ["seeded"]

    # It cannot be reactivated while its labels are invalid.
    assert {:error, {:invalid_labels, {:key, "bad key"}}} =
             GenAgentServer.update_agent("broken", %{})

    assert {:ok, %{"state" => "invalid"}} = GenAgentServer.get_agent("broken")

    # Removing the bad key repairs the labels but leaves the agent quarantined.
    assert {:ok, %{"state" => "invalid", "labels" => %{"team" => "infra"}}} =
             GenAgentServer.update_agent("broken", %{"labels" => %{"bad key" => nil}})

    assert names(GenAgentServer.list_agents(labels: %{"team" => "infra"})) ==
             ["broken", "seeded"]

    # An empty update reactivates it with its labels.
    assert {:ok, %{"state" => _, "labels" => %{"team" => "infra"}}} =
             GenAgentServer.update_agent("broken", %{})

    refute match?({:ok, %{"state" => "invalid"}}, GenAgentServer.get_agent("broken"))
  end

  describe "over MCP" do
    setup %{path: path} do
      boot(path)
      {:ok, admin} = Snodo.Client.direct(GenAgentServer.MCP.runtime())

      {:ok, runner} =
        Snodo.Client.direct(GenAgentServer.MCP.runtime(), auth: %{role: :runner, subject: "r"})

      {:ok, admin: admin, runner: runner}
    end

    defp call(c, tool, args) do
      {:ok, r} = Snodo.Client.call_tool(c, tool, args, timeout: 30_000)
      {r["isError"] == true, r["structuredContent"] || hd(r["content"])["text"]}
    end

    test "agent_start, agent_update and agent_list carry labels", %{admin: admin} do
      assert {false, %{"agent" => "one"}} =
               call(admin, "agent_start", %{"agent" => "one", "labels" => %{"team" => "infra"}})

      assert {false, _} = call(admin, "agent_start", %{"agent" => "two"})

      assert {false, %{"agents" => [%{"name" => "one", "labels" => %{"team" => "infra"}}]}} =
               call(admin, "agent_list", %{"labels" => %{"team" => "infra"}})

      assert {false, %{"agents" => agents}} = call(admin, "agent_list", %{})
      assert names(agents) == ["one", "two"]

      pid = GenAgent.whereis("one")

      assert {false, %{"labels" => %{"zone" => "a"}}} =
               call(admin, "agent_update", %{
                 "agent" => "one",
                 "labels" => %{"team" => nil, "zone" => "a"}
               })

      assert {false, %{"labels" => %{"zone" => "a"}}} =
               call(admin, "agent_get", %{"agent" => "one"})

      # A labels-only update over MCP takes the no-restart path.
      assert GenAgent.whereis("one") == pid

      assert {true, text} =
               call(admin, "agent_start", %{"agent" => "three", "labels" => %{"bad key" => "v"}})

      assert text =~ "invalid label key"

      assert {true, text} =
               call(admin, "agent_update", %{"agent" => "one", "labels" => %{"k" => "a\nb"}})

      assert text =~ "invalid value for label"
      refute text =~ "a\nb"

      # The input schema refuses non-string values before the tool runs.
      assert {true, _} = call(admin, "agent_list", %{"labels" => %{"team" => 1}})
    end

    test "runners see labels on reachable agents only and cannot set them", ctx do
      assert {:ok, _} =
               GenAgentServer.start_agent("open", runner_access: true, labels: %{"team" => "x"})

      assert {:ok, _} = GenAgentServer.start_agent("closed", labels: %{"team" => "x"})

      assert {false, %{"agents" => [%{"name" => "open", "labels" => %{"team" => "x"}}]}} =
               call(ctx.runner, "agent_list", %{"labels" => %{"team" => "x"}})

      assert {false, %{"labels" => %{"team" => "x"}}} =
               call(ctx.runner, "agent_get", %{"agent" => "open"})

      assert {true, text} =
               call(ctx.runner, "agent_update", %{"agent" => "open", "labels" => %{"team" => "y"}})

      assert text =~ "admin"
      assert {:ok, %{"labels" => %{"team" => "x"}}} = GenAgentServer.get_agent("open")

      assert {true, text} =
               call(ctx.runner, "agent_list", %{"labels" => %{"bad key" => "x"}})

      assert text =~ "invalid label key"
    end
  end
end
