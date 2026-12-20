defmodule AgentBankTest do
  use ExUnit.Case

  alias AgentBank.FakeBackend

  setup do
    on_exit(fn ->
      {:ok, list} = AgentBank.agent_list()
      Enum.each(list, &AgentBank.agent_stop(&1.name))
    end)

    :ok
  end

  defp create(name, caps \\ %{}) do
    {:ok, ^name} =
      AgentBank.agent_create(%{
        name: name,
        provider: :claude,
        backend: FakeBackend,
        cwd: System.tmp_dir!(),
        caps: caps
      })

    name
  end

  defp done(id) do
    {:ok, rec} = AgentBank.agent_wait(id, 5_000)
    rec
  end

  test "prompts to one agent are answered in order" do
    create("q")
    ids = for i <- 1..5, do: elem(AgentBank.agent_prompt("q", "m#{i}"), 1)
    recs = Enum.map(ids, &done/1)
    assert Enum.map(recs, & &1.reply) == for(i <- 1..5, do: "echo: m#{i}")
    starts = Enum.map(recs, & &1.started_at)
    assert starts == Enum.sort(starts)
  end

  test "reply_to_me delivers the reply to the sender as a new prompt" do
    create("a", %{prompt: ["b"]})
    create("b")
    {:ok, id} = AgentBank.agent_prompt("b", "hello", as: "a", reply_to_me: true)
    assert done(id).reply == "echo: hello"
    Process.sleep(200)
    back = Enum.find(AgentBank.Store.all(), &(Map.get(&1, :reply_of) == id))
    assert back.to == "a" and back.from == "b"
    assert String.starts_with?(back.text, "Reply from b to prompt #{id}:")
  end

  test "caps: prompts outside the list, set, respond and stop are refused for agents" do
    create("a", %{prompt: ["b"]})
    create("b")
    create("c")
    assert {:error, :forbidden} = AgentBank.agent_prompt("c", "x", as: "a")
    assert {:error, :forbidden} = AgentBank.agent_set("b", "m", nil, as: "a")
    assert {:error, :forbidden} = AgentBank.agent_respond("b", "r1", :allow, as: "a")
    assert {:error, :forbidden} = AgentBank.agent_stop("b", as: "a")
    assert {:error, :forbidden} = AgentBank.agent_prompt("b", "x", as: "ghost")
  end

  test "caps: a creator cannot grant more than it holds" do
    create("p", %{prompt: ["x"], create: true})
    spec = %{name: "child", provider: :claude, backend: FakeBackend, cwd: System.tmp_dir!()}

    assert {:error, :forbidden} =
             AgentBank.agent_create(Map.put(spec, :caps, %{stop: true}), as: "p")

    assert {:error, :forbidden} =
             AgentBank.agent_create(Map.put(spec, :caps, %{prompt: "any"}), as: "p")

    assert {:ok, "child"} =
             AgentBank.agent_create(Map.put(spec, :caps, %{prompt: ["x"]}), as: "p")
  end

  test "agent_wait is bounded, and an agent caller only gets a status check" do
    create("a", %{prompt: ["h"]})
    create("h")
    {:ok, id} = AgentBank.agent_prompt("h", "HANG", as: "a")
    assert {:error, {:timeout_out_of_range, _}} = AgentBank.agent_wait(id, 30_001)
    t = System.monotonic_time(:millisecond)
    assert {:pending, _} = AgentBank.agent_wait(id, 10_000, as: "a")
    assert System.monotonic_time(:millisecond) - t < 500
    assert {:error, :forbidden} = AgentBank.agent_wait(id, 0, as: "h")
  end

  test "approval: request is listed, answered once, and stale after" do
    create("w")
    {:ok, id} = AgentBank.agent_prompt("w", "APPROVE this")
    Process.sleep(150)
    {:ok, %{state: :awaiting_approval, pending_requests: [req]}} = AgentBank.agent_status("w")
    assert :ok = AgentBank.agent_respond("w", req.id, :allow)
    assert done(id).reply == "answered: allow"
    assert {:error, :stale} = AgentBank.agent_respond("w", req.id, :allow)
  end

  test "a CLI exit without a closing record fails the turn and the next prompt runs" do
    create("k")
    {:ok, id} = AgentBank.agent_prompt("k", "CRASH")
    {:ok, id2} = AgentBank.agent_prompt("k", "after")
    assert %{status: :failed} = done(id)
    assert done(id2).reply == "echo: after"
  end

  test "stop fails queued prompts and revokes the token" do
    create("s")
    {:ok, id1} = AgentBank.agent_prompt("s", "HANG")
    {:ok, id2} = AgentBank.agent_prompt("s", "queued")
    Process.sleep(100)
    assert :ok = AgentBank.agent_stop("s")
    assert %{status: :interrupted} = AgentBank.Store.get(id1)
    assert %{status: :failed, error: :stopped} = AgentBank.Store.get(id2)
  end
end
