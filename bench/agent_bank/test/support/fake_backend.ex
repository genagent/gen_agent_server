defmodule AgentBank.FakeBackend do
  @moduledoc """
  A backend that writes Claude-style transcript lines instead of running a
  CLI. Prompt text drives it: `APPROVE` raises a request and finishes after
  the answer, `HANG` never finishes, `CRASH` exits without a closing record.
  """
  @behaviour AgentBank.Backend

  @impl true
  def init(spec, ctx) do
    path =
      Path.join(System.tmp_dir!(), "fake-#{ctx.name}-#{System.unique_integer([:positive])}.jsonl")

    File.write!(path, "")
    {:ok, %{spec: spec, ctx: ctx, path: path, busy: false, answers: %{}, n: 0}}
  end

  @impl true
  def dispatch(st, text) do
    me = self()
    n = st.n + 1
    write(st.path, %{type: "user", message: %{content: text}})

    cond do
      String.contains?(text, "APPROVE") -> send(me, {:fake_request, "r#{n}", text})
      String.contains?(text, "HANG") -> :ok
      String.contains?(text, "CRASH") -> Process.send_after(me, :fake_exit, 20)
      true -> Process.send_after(me, {:fake_finish, n, "echo: " <> text}, 20)
    end

    {:ok, %{st | busy: true, n: n}}
  end

  def write(path, map), do: File.write!(path, JSON.encode!(map) <> "\n", [:append])

  defp finish(st, n, text) do
    write(st.path, %{
      type: "assistant",
      message: %{
        id: "m#{n}",
        stop_reason: "end_turn",
        content: [%{type: "text", text: text}],
        usage: %{input_tokens: 1, output_tokens: 2}
      }
    })

    write(st.path, %{type: "system", subtype: "turn_duration", durationMs: 5})
    %{st | busy: false}
  end

  @impl true
  def transcript(st), do: st.path
  @impl true
  def closing(_), do: [:turn_duration, :interrupted, :api_error]
  @impl true
  def ready?(st), do: not st.busy

  @impl true
  def handle_info({:fake_finish, n, text}, st), do: {:ok, finish(st, n, text), []}
  def handle_info(:fake_exit, st), do: {:ok, %{st | busy: false}, [{:exited, %{status: 137}}]}

  def handle_info({:fake_request, rid, _text}, st),
    do:
      {:ok, %{st | answers: Map.put(st.answers, rid, :open)},
       [{:request, rid, %{tool: "Write", input: %{}}}]}

  def handle_info(_, _), do: :unknown

  @impl true
  def respond(st, rid, decision) do
    case st.answers do
      %{^rid => :open} ->
        st = %{st | answers: Map.put(st.answers, rid, decision)}
        if st.busy, do: send(self(), {:fake_finish, st.n, "answered: #{decision}"})
        {:ok, st}

      _ ->
        {:error, :stale}
    end
  end

  @impl true
  def set(st, m, e),
    do: {:ok, %{st | spec: %{st.spec | model: m || st.spec.model, effort: e || st.spec.effort}}}

  @impl true
  def interrupt(st) do
    write(st.path, %{type: "user", message: %{content: "[Request interrupted by user]"}})
    %{st | busy: false}
  end

  @impl true
  def kill(st) do
    send(self(), :fake_exit)
    st
  end

  @impl true
  def stop(_), do: :ok
  @impl true
  def session_id(st), do: "fake-" <> st.ctx.name
end
