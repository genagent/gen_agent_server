# The bake-off script. See the README.
#
#   AGENT_BANK_LIVE=1 mix run scripts/bakeoff.exs -- --backend headless [--idle-min 30] [--steps 1,2,3]
#
# Writes runs/<backend>-<unix>.json with every prompt record and step result.

unless System.get_env("AGENT_BANK_LIVE") == "1",
  do: raise("set AGENT_BANK_LIVE=1: this runs real CLIs")

{opts, _, _} =
  OptionParser.parse(Enum.reject(System.argv(), &(&1 == "--")),
    strict: [
      backend: :string,
      idle_min: :integer,
      steps: :string,
      claude_model: :string,
      claude_model_2: :string,
      codex_model: :string
    ]
  )

backend =
  %{"headless" => :headless, "tui" => :tui} |> Map.fetch!(Keyword.get(opts, :backend, "headless"))

idle_min = Keyword.get(opts, :idle_min, 0)

steps =
  opts
  |> Keyword.get(:steps, "1,2,3,4,5,6,7")
  |> String.split(",")
  |> Enum.map(&String.to_integer/1)

# Model names are passed in, never kept here. claude_model_2 is the model
# step 4 switches agent b to; its resolved id must contain that name.
fetch_model = fn key ->
  Keyword.get(opts, key) ||
    raise "pass --#{key |> to_string() |> String.replace("_", "-")} (a model name for this CLI)"
end

claude_model = fetch_model.(:claude_model)
claude_model_2 = fetch_model.(:claude_model_2)
codex_model = fetch_model.(:codex_model)

fixture = Path.join(System.tmp_dir!(), "agent_bank_fixture_#{backend}_#{System.os_time(:second)}")
File.mkdir_p!(fixture)

File.write!(
  Path.join(fixture, "README.md"),
  "# fixture\n\nA scratch directory for the agent bank bake-off.\n"
)

System.cmd("git", ["init", "-q"], cd: fixture)

defmodule B do
  def mark(tag), do: "#{tag}-#{:rand.uniform(899_999) + 100_000}"

  def wait(id, max_s \\ 900) do
    deadline = System.monotonic_time(:second) + max_s

    Stream.repeatedly(fn -> AgentBank.agent_wait(id, 30_000) end)
    |> Enum.find(fn
      {:ok, _} -> true
      {:pending, _} -> System.monotonic_time(:second) > deadline
    end)
    |> elem(1)
  end

  def until(what, max_s, fun) do
    deadline = System.monotonic_time(:millisecond) + max_s * 1000

    Stream.repeatedly(fn ->
      Process.sleep(200)
      fun.()
    end)
    |> Enum.find(fn v -> v || System.monotonic_time(:millisecond) > deadline end) ||
      (IO.puts("  timed out waiting for #{what}") && nil)
  end

  def has?(rec, mark), do: is_binary(rec.reply) and String.contains?(rec.reply, mark)

  # `:skip` marks a step that ran but could not show what it is for.
  def report(step, ok?, detail, skip \\ false) do
    label = if skip, do: "SKIP", else: if(ok?, do: "PASS", else: "FAIL")
    IO.puts("step #{step}: #{label} #{inspect(detail)}")
    %{step: step, ok: ok? and not skip, skipped: skip, detail: inspect(detail)}
  end

  # The model named on the last assistant message after a byte offset.
  def last_model(nil, _), do: nil

  def last_model(path, provider) do
    path
    |> File.stream!()
    |> Enum.flat_map(fn line ->
      case JSON.decode(line) do
        {:ok, %{"type" => "assistant", "message" => %{"model" => m}}} when provider == :claude ->
          [m]

        {:ok, %{"type" => "turn_context", "payload" => %{"model" => m} = p}}
        when provider == :codex ->
          [{m, p["effort"]}]

        _ ->
          []
      end
    end)
    |> List.last()
  end
end

IO.puts("backend #{backend}, fixture #{fixture}")
canary = Enum.random(~w(heron quartz lantern juniper cobalt))

{:ok, _} =
  AgentBank.agent_create(%{
    name: "a",
    provider: :claude,
    backend: backend,
    model: claude_model,
    cwd: fixture,
    caps: %{prompt: ["b"]}
  })

{:ok, _} =
  AgentBank.agent_create(%{
    name: "b",
    provider: :claude,
    backend: backend,
    model: claude_model,
    cwd: fixture,
    caps: %{prompt: ["a"]}
  })

{:ok, _} =
  AgentBank.agent_create(%{
    name: "c",
    provider: :codex,
    backend: backend,
    model: codex_model,
    effort: "low",
    cwd: fixture
  })

results = []

# 1. Single turn on each agent; also plants the canary for step 6.
results =
  if 1 in steps do
    ids =
      for n <- ~w(a b c) do
        m = B.mark("S1#{n}")

        {:ok, id} =
          AgentBank.agent_prompt(
            n,
            "Remember this canary word for later: #{canary}. Reply with exactly: #{m}"
          )

        {id, m}
      end

    recs = Enum.map(ids, fn {id, m} -> {B.wait(id), m} end)

    results ++
      [
        B.report(
          1,
          Enum.all?(recs, fn {r, m} -> r.status == :done and B.has?(r, m) end),
          Enum.map(recs, fn {r, _} -> {r.to, r.status, r.reply} end)
        )
      ]
  else
    results
  end

# 2. Five prompts queued on a at once, answered in order.
results =
  if 2 in steps do
    ids =
      for i <- 1..5 do
        m = B.mark("Q#{i}")
        {:ok, id} = AgentBank.agent_prompt("a", "Reply with exactly: #{m}")
        {id, m}
      end

    recs = Enum.map(ids, fn {id, m} -> {B.wait(id), m} end)
    starts = Enum.map(recs, fn {r, _} -> r.started_at end)

    ok =
      Enum.all?(recs, fn {r, m} -> r.status == :done and B.has?(r, m) end) and
        starts == Enum.sort(starts)

    results ++ [B.report(2, ok, Enum.map(recs, fn {r, m} -> {m, r.reply} end))]
  else
    results
  end

# 3. a prompts b through the bank MCP tool with reply_to_me; b's reply reaches a as a prompt.
results =
  if 3 in steps do
    mb = B.mark("AB")

    {:ok, id} =
      AgentBank.agent_prompt(
        "a",
        "Call the bank MCP tool agent_prompt with to=\"b\", text=\"Reply with exactly: #{mb}\" and reply_to_me=true. " <>
          "Do not wait for the answer. Then reply with exactly: SENT"
      )

    ra = B.wait(id)

    to_b =
      B.until("prompt from a to b", 120, fn ->
        Enum.find(AgentBank.Store.all(), &(&1.to == "b" and &1.from == "a"))
      end)

    rb = to_b && B.wait(to_b.id)

    back =
      rb &&
        B.until("reply delivered to a", 120, fn ->
          Enum.find(AgentBank.Store.all(), &(&1.to == "a" and Map.get(&1, :reply_of) == rb.id))
        end)

    rback = back && B.wait(back.id)
    n_to_b = Enum.count(AgentBank.Store.all(), &(&1.to == "b" and &1.from == "a"))
    n_back = Enum.count(AgentBank.Store.all(), &(&1.to == "a" and Map.has_key?(&1, :reply_of)))

    ok =
      ra.status == :done and rb != nil and rb.status == :done and B.has?(rb, mb) and rback != nil and
        String.contains?(back.text, mb) and rback.status == :done and n_to_b == 1 and n_back == 1

    results ++
      [
        B.report(3, ok, %{
          a: ra.reply,
          b: rb && rb.reply,
          delivered: back && back.text,
          delivered_turn: rback && {rback.status, rback.error, rback.reply},
          to_b: n_to_b,
          back: n_back
        })
      ]
  else
    results
  end

# 4. agent_set between turns, checked in the transcript.
results =
  if 4 in steps do
    :ok = AgentBank.agent_set("b", claude_model_2, "low")
    m = B.mark("SET")
    {:ok, id} = AgentBank.agent_prompt("b", "Reply with exactly: #{m}")
    r = B.wait(id)
    model = B.last_model(r.transcript, :claude)
    :ok = AgentBank.agent_set("c", nil, "medium")
    mc = B.mark("SETC")
    {:ok, idc} = AgentBank.agent_prompt("c", "Reply with exactly: #{mc}")
    rc = B.wait(idc)
    cmodel = B.last_model(rc.transcript, :codex)

    ok =
      B.has?(r, m) and is_binary(model) and String.contains?(model, claude_model_2) and
        B.has?(rc, mc) and
        match?({_, "medium"}, cmodel)

    :ok = AgentBank.agent_set("b", claude_model, nil)
    results ++ [B.report(4, ok, %{b_model: model, c_model_effort: cmodel})]
  else
    results
  end

# 5. A turn that needs approval, on a and on c, allowed through agent_respond.
results =
  if 5 in steps do
    approve = fn name, file, prompt ->
      {:ok, id} = AgentBank.agent_prompt(name, prompt)

      req =
        B.until("approval request on #{name}", 240, fn ->
          case AgentBank.agent_status(name) do
            {:ok, %{pending_requests: [r | _]}} -> r
            _ -> nil
          end
        end)

      seen_at = System.system_time(:millisecond)
      if req, do: :ok = AgentBank.agent_respond(name, req.id, :allow)
      r = B.wait(id)

      %{
        name: name,
        request: req && req.tool,
        seen_after_ms: req && seen_at - r.started_at,
        status: r.status,
        file: File.exists?(Path.join(fixture, file)),
        reply: r.reply
      }
    end

    ra =
      approve.(
        "a",
        "approval-a.txt",
        "Use the Write tool to create the file approval-a.txt containing the word ok. Then reply with exactly: DONE-A"
      )

    rc =
      approve.(
        "c",
        "approval-c.txt",
        "Create the file approval-c.txt containing the word ok with a shell command. The sandbox is read-only, so request escalated permissions for that command. Then reply with exactly: DONE-C"
      )

    ok = Enum.all?([ra, rc], &(&1.request != nil and &1.status == :done and &1.file))
    results ++ [B.report(5, ok, [ra, rc])]
  else
    results
  end

# 6. c killed once its turn is running, then prompted again: same session, recalls the canary.
results =
  if 6 in steps do
    {:ok, %{session_id: sid0}} = AgentBank.agent_status("c")

    {:ok, id} =
      AgentBank.agent_prompt(
        "c",
        "Write a 1500-word story about a lighthouse keeper, in five numbered parts, then reply with exactly: STORY-END"
      )

    B.until("c running", 60, fn -> AgentBank.Store.get(id).status == :running end)
    Process.sleep(1_500)
    running_at_kill = AgentBank.Store.get(id).status == :running
    AgentBank.kill_cli("c")
    killed = B.wait(id, 120)
    t0 = System.system_time(:millisecond)

    {:ok, id2} =
      AgentBank.agent_prompt(
        "c",
        "What was the canary word I asked you to remember? Reply with only that word."
      )

    r2 = B.wait(id2)

    ok =
      running_at_kill and killed.status in [:failed, :interrupted] and r2.status == :done and
        B.has?(r2, canary) and r2.session_id == sid0

    results ++
      [
        B.report(6, ok, %{
          killed: {killed.status, killed.error},
          running_at_kill: running_at_kill,
          recovered: r2.reply,
          same_session: r2.session_id == sid0,
          recovery_ms: r2.ended_at - t0
        })
      ]
  else
    results
  end

# 7. Idle, then a prompt to every agent.
results =
  if 7 in steps do
    if idle_min > 0 do
      IO.puts("idle #{idle_min} min")
      Process.sleep(idle_min * 60_000)
    end

    ids =
      for n <- ~w(a b c) do
        m = B.mark("IDLE#{n}")
        {:ok, id} = AgentBank.agent_prompt(n, "Reply with exactly: #{m}")
        {id, m}
      end

    recs = Enum.map(ids, fn {id, m} -> {B.wait(id), m} end)

    results ++
      [
        B.report(
          7,
          Enum.all?(recs, fn {r, m} -> B.has?(r, m) end),
          %{
            idle_min: idle_min,
            replies: Enum.map(recs, fn {r, _} -> {r.to, r.status, r.reply} end)
          },
          idle_min == 0
        )
      ]
  else
    results
  end

for n <- ~w(a b c), do: AgentBank.agent_stop(n)

File.mkdir_p!("runs")
out = "runs/#{backend}-#{System.os_time(:second)}.json"
records = AgentBank.Store.all() |> Enum.map(&AgentBank.Socket.jsonable/1)

File.write!(
  out,
  JSON.encode!(%{backend: backend, fixture: fixture, steps: results, records: records})
)

IO.puts("wrote #{out}")
