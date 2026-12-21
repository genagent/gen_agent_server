defmodule GenAgentServer.HistoryTest do
  use ExUnit.Case, async: false

  alias GenAgentServer, as: Server

  @moduletag :tmp_dir

  defp start_catalog(sources), do: start_supervised!({Server, history_sources: sources})

  defp source(root, projects), do: %{"root" => root, "projects" => projects}

  defp write_session(root, relative, records, minute) do
    path = Path.join(root, relative)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Enum.map_join(records, "\n", &JSON.encode!/1))
    File.touch!(path, {{2026, 12, 21}, {1, minute, 0}})
  end

  defp claude_record(cwd) do
    %{
      "type" => "user",
      "cwd" => cwd,
      "message" => %{"role" => "user", "content" => "private prompt"}
    }
  end

  defp codex_record(cwd) do
    %{"type" => "session_meta", "payload" => %{"cwd" => cwd}}
  end

  test "lists metadata for opted-in projects across both providers", %{tmp_dir: dir} do
    allowed = Path.join(dir, "my-project")
    excluded = Path.join(dir, "my_project")
    claude = Path.join(dir, "projects")
    codex = Path.join(dir, ".codex[work]{active,archive}")

    write_session(
      claude,
      "same-slug/claude-allowed.jsonl",
      [
        %{"type" => %{}},
        %{"type" => [%{}]},
        %{"type" => [0x110000]},
        %{"type" => [], "cwd" => excluded},
        claude_record(allowed)
      ],
      10
    )

    write_session(claude, "same-slug/claude-excluded.jsonl", [claude_record(excluded)], 40)
    write_session(claude, "same-slug/no-cwd.jsonl", [%{"type" => "assistant"}], 55)

    write_session(
      codex,
      "sessions/2026/12/21/rollout-2026-12-21T01-10-00-thread.jsonl",
      [codex_record(allowed)],
      30
    )

    write_session(
      codex,
      "archived_sessions/rollout-2026-12-21T01-10-00-thread_branch.jsonl",
      [codex_record(allowed)],
      20
    )

    write_session(
      codex,
      "sessions/2026/12/21/rollout-2026-12-21T01-10-00-compressed.jsonl.zst",
      [codex_record(allowed)],
      50
    )

    File.mkdir_p!(
      Path.join(codex, "sessions/2026/11/20/rollout-2026-12-21T01-10-00-thread.jsonl")
    )

    write_session(
      codex,
      "sessions/2026/12/.21/rollout-2026-12-21T01-10-00-backup.jsonl",
      [codex_record(allowed)],
      50
    )

    start_catalog(%{"claude" => source(claude, [allowed]), "codex" => source(codex, [allowed])})

    assert {:ok, [active, archived, claude_session]} = Server.history_list()

    assert %{
             "provider" => "codex",
             "session_id" => "thread",
             "rollout_id" => nil,
             "archived" => false,
             "project" => ^allowed,
             "modified_at" => _
           } = active

    assert %{"session_id" => "thread", "rollout_id" => "branch", "archived" => true} = archived
    assert %{"provider" => "claude", "session_id" => "claude-allowed"} = claude_session

    assert :ok =
             Snodo.Schema.Validator.Basic.validate(
               %{"ok" => true, "sessions" => [active, archived, claude_session]},
               history_schema()
             )

    assert {:ok, [^active]} = Server.history_list(project: allowed, limit: 1)
    assert {:ok, [^claude_session]} = Server.history_list(provider: "claude")
    assert {:ok, []} = Server.history_list(project: excluded)
    refute JSON.encode!([active, archived, claude_session]) =~ "private prompt"
  end

  test "supports configuring just one provider and refuses runner access", %{tmp_dir: dir} do
    root = Path.join(dir, "projects")
    project = Path.join(dir, "project")
    write_session(root, "p/test.jsonl", [claude_record(project)], 10)
    start_catalog(%{"claude" => source(root, [project])})

    {:ok, scope} = Server.Scope.new("project-runner", %{})
    assert {:error, {:admin_only, "history_list"}} = Server.history_list(actor: :runner)
    assert {:error, {:scope_unsupported, "history_list"}} = Server.history_list(scope: scope)

    {:ok, admin} = Snodo.Client.direct(Server.MCP.runtime())
    {:ok, runner} = Snodo.Client.direct(Server.MCP.runtime(), auth: %{role: :runner})

    {:ok, scoped} =
      Snodo.Client.direct(Server.MCP.runtime(), auth: %{role: :runner, scope: scope})

    for client <- [runner, scoped] do
      assert {:ok, %{"isError" => true}} = Snodo.Client.call_tool(client, "history_list", %{})
    end

    assert {:ok, %{"structuredContent" => %{"ok" => true, "sessions" => [session]}}} =
             Snodo.Client.call_tool(admin, "history_list", %{"project" => project})

    assert session["session_id"] == "test"
    assert {:ok, []} = Server.history_list(provider: "codex")
    assert {:error, :invalid_history_limit} = Server.history_list(limit: 101)
    assert {:error, :invalid_history_project} = Server.history_list(project: "../project")
  end

  test "accepts final metadata at the sample boundary only when it reaches EOF", %{tmp_dir: dir} do
    root = Path.join(dir, "projects")
    project = Path.join(dir, "prójèct")
    path = Path.join(root, "p")
    File.mkdir_p!(path)

    record = JSON.encode!(claude_record(project))
    metadata = record <> String.duplicate(" ", 65_536 - byte_size(record))

    File.write!(Path.join(path, "at-eof.jsonl"), metadata)
    File.write!(Path.join(path, "beyond-sample.jsonl"), [metadata, "\n"])

    start_catalog(%{"claude" => source(root, [project])})

    assert {:ok, [%{"session_id" => "at-eof", "project" => ^project}]} = Server.history_list()
  end

  test "requires explicit sources and absolute project paths", %{tmp_dir: dir} do
    start_catalog(%{})
    assert {:error, :history_disabled} = Server.history_list()

    assert_raise ArgumentError, fn ->
      Server.History.configure!(%{"codex" => source(dir, ["relative"])})
    end
  end

  defp history_schema do
    {:ok, schema} = Server.MCP.Schemas.HistoryListV1.read(%{}, %{})
    schema
  end
end
