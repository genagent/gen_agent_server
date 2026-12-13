if Code.ensure_loaded?(Exqlite.Sqlite3) do
  defmodule GenAgentServer.TaskStore.SQLite do
    @moduledoc """
    SQLite task store (requires the optional `:exqlite` dependency), for a single
    server. Option `path:`. The database is in WAL mode, mode 0600, with its
    schema version in `user_version`; a newer schema is refused.

    Records are stored as JSON beside the columns used to filter them. Titles,
    reports, questions and outputs are sensitive.
    """
    @behaviour GenAgentServer.TaskStore

    alias Exqlite.Sqlite3

    @version 1

    @schema [
      """
      CREATE TABLE tasks (
        id TEXT PRIMARY KEY,
        state TEXT NOT NULL,
        owner TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        job_id TEXT,
        idempotency_key TEXT UNIQUE,
        record TEXT NOT NULL
      )
      """,
      "CREATE INDEX tasks_job ON tasks(job_id)",
      "CREATE INDEX tasks_updated ON tasks(updated_at)",
      """
      CREATE TABLE task_tags (
        task_id TEXT NOT NULL,
        tag TEXT NOT NULL,
        PRIMARY KEY (task_id, tag)
      )
      """,
      """
      CREATE TABLE task_events (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        task_id TEXT NOT NULL,
        kind TEXT NOT NULL,
        payload TEXT NOT NULL,
        at TEXT NOT NULL
      )
      """,
      "CREATE INDEX task_events_task ON task_events(task_id, id)"
    ]

    @impl true
    def init(opts) do
      path = Path.expand(Keyword.fetch!(opts, :path))

      with :ok <- File.mkdir_p(Path.dirname(path)),
           :ok <- private_file(path),
           {:ok, db} <- Sqlite3.open(path) do
        case setup(db) do
          :ok ->
            {:ok, db}

          {:error, _} = error ->
            Sqlite3.close(db)
            error
        end
      end
    end

    # SQLite gives its -wal and -shm files the permissions of the database, so
    # the database must have them before it is opened.
    # Only a regular file is changed: a directory or the target of a symlink
    # keeps its permissions.
    defp private_file(path) do
      with :ok <- create(path),
           {:ok, %File.Stat{type: :regular}} <- File.lstat(path) do
        File.chmod(path, 0o600)
      else
        {:ok, %File.Stat{}} -> {:error, :task_store_path_not_a_regular_file}
        error -> error
      end
    end

    defp create(path) do
      case File.write(path, "", [:exclusive]) do
        {:error, :eexist} -> :ok
        other -> other
      end
    end

    defp setup(db) do
      with :ok <- Sqlite3.execute(db, "PRAGMA busy_timeout = 5000"),
           {:ok, [[version]]} <- query(db, "PRAGMA user_version"),
           :ok <- supported(version),
           :ok <- Sqlite3.execute(db, "PRAGMA journal_mode = WAL"),
           do: migrate(db, version)
    end

    defp supported(version) when version <= @version, do: :ok
    defp supported(version), do: {:error, {:task_store_schema_too_new, version}}

    defp migrate(_db, @version), do: :ok

    defp migrate(db, 0) do
      transaction(db, fn ->
        Enum.each(@schema, &run!(db, &1))
        run!(db, "PRAGMA user_version = #{@version}")
      end)
    end

    @impl true
    def commit(db, record, events) do
      transaction(db, fn ->
        id = record["id"]

        run!(
          db,
          """
          INSERT INTO tasks (id, state, owner, updated_at, job_id, idempotency_key, record)
          VALUES (?, ?, ?, ?, ?, ?, ?)
          ON CONFLICT(id) DO UPDATE SET state = excluded.state, owner = excluded.owner,
            updated_at = excluded.updated_at, job_id = excluded.job_id,
            idempotency_key = excluded.idempotency_key, record = excluded.record
          """,
          [
            id,
            record["state"],
            record["owner"],
            record["updated_at"],
            record["job_id"],
            record["idempotency_key"],
            JSON.encode!(record)
          ]
        )

        run!(db, "DELETE FROM task_tags WHERE task_id = ?", [id])

        for tag <- record["tags"],
            do: run!(db, "INSERT INTO task_tags (task_id, tag) VALUES (?, ?)", [id, tag])

        for event <- events do
          run!(db, "INSERT INTO task_events (task_id, kind, payload, at) VALUES (?, ?, ?, ?)", [
            event["task_id"],
            event["kind"],
            JSON.encode!(event["payload"]),
            event["at"]
          ])
        end
      end)
    end

    @impl true
    def delete(db, id) do
      transaction(db, fn ->
        run!(db, "DELETE FROM task_tags WHERE task_id = ?", [id])
        run!(db, "DELETE FROM tasks WHERE id = ?", [id])
      end)
    end

    @impl true
    def get(db, id) do
      with {:ok, rows} <- query(db, "SELECT record FROM tasks WHERE id = ?", [id]) do
        {:ok, rows |> decode_records() |> List.first()}
      end
    end

    @impl true
    def list(db, filters) do
      {where, params} = where(filters)

      sql =
        "SELECT t.record FROM tasks t#{where} ORDER BY t.updated_at DESC, t.id DESC LIMIT ?"

      with {:ok, rows} <- query(db, sql, params ++ [filters[:limit] || -1]),
           do: {:ok, decode_records(rows)}
    end

    @impl true
    def events(db, task_id, limit) do
      sql =
        "SELECT id, task_id, kind, payload, at FROM task_events WHERE task_id = ? ORDER BY id DESC LIMIT ?"

      with {:ok, rows} <- query(db, sql, [task_id, limit]),
           do: {:ok, rows |> Enum.reverse() |> Enum.map(&event/1)}
    end

    @impl true
    def changes(db, after_id, filters, limit) do
      {where, params} = where(filters)
      where = if where == "", do: " WHERE e.id > ?", else: where <> " AND e.id > ?"

      sql =
        "SELECT e.id, e.task_id, e.kind, e.payload, e.at FROM task_events e " <>
          "JOIN tasks t ON t.id = e.task_id#{where} ORDER BY e.id LIMIT ?"

      read(db, fn ->
        {Enum.map(query!(db, sql, params ++ [after_id, limit]), &event/1), last_id(db)}
      end)
    end

    @impl true
    def snapshot(db, filters, limit) do
      {where, params} = where(Map.put(filters, :open, true))

      read(db, fn ->
        [[total]] = query!(db, "SELECT COUNT(*) FROM tasks t#{where}", params)

        sql =
          "SELECT t.record FROM tasks t#{where} ORDER BY t.updated_at DESC, t.id DESC LIMIT ?"

        {decode_records(query!(db, sql, params ++ [limit])), total, last_id(db)}
      end)
    end

    @impl true
    def close(db) do
      Sqlite3.close(db)
      :ok
    end

    defp where(filters) do
      {clauses, params} =
        filters
        |> Map.delete(:limit)
        |> Enum.map(&clause/1)
        |> Enum.unzip()

      where = if clauses == [], do: "", else: " WHERE " <> Enum.join(clauses, " AND ")
      {where, Enum.concat(params)}
    end

    defp clause({:open, true}), do: {"t.state NOT IN ('done', 'dropped')", []}
    defp clause({:state, v}), do: {"t.state = ?", [v]}
    defp clause({:owner, v}), do: {"t.owner = ?", [v]}
    defp clause({:job_id, v}), do: {"t.job_id = ?", [v]}
    defp clause({:idempotency_key, v}), do: {"t.idempotency_key = ?", [v]}
    defp clause({:updated_since, v}), do: {"t.updated_at >= ?", [v]}

    defp clause({:tag, v}),
      do: {"EXISTS (SELECT 1 FROM task_tags g WHERE g.task_id = t.id AND g.tag = ?)", [v]}

    defp last_id(db) do
      [[id]] = query!(db, "SELECT COALESCE(MAX(id), 0) FROM task_events")
      id
    end

    defp decode_records(rows), do: Enum.map(rows, fn [json] -> JSON.decode!(json) end)

    defp event([id, task_id, kind, payload, at]) do
      %{
        "id" => id,
        "task_id" => task_id,
        "kind" => kind,
        "payload" => JSON.decode!(payload),
        "at" => at
      }
    end

    # A consistent view for reads made of several statements.
    defp read(db, fun) do
      with :ok <- Sqlite3.execute(db, "BEGIN") do
        try do
          {:ok, fun.()}
        rescue
          e in [MatchError] -> {:error, e.term}
        after
          Sqlite3.execute(db, "COMMIT")
        end
      end
    end

    defp transaction(db, fun) do
      with :ok <- Sqlite3.execute(db, "BEGIN IMMEDIATE") do
        try do
          fun.()
          :ok = Sqlite3.execute(db, "COMMIT")
        rescue
          e in [MatchError] ->
            Sqlite3.execute(db, "ROLLBACK")
            {:error, e.term}
        end
      end
    end

    defp run!(db, sql, params \\ []) do
      query!(db, sql, params)
      :ok
    end

    defp query!(db, sql, params \\ []) do
      {:ok, rows} = query(db, sql, params)
      rows
    end

    defp query(db, sql, params \\ []) do
      with {:ok, statement} <- Sqlite3.prepare(db, sql) do
        try do
          :ok = Sqlite3.bind(statement, params)
          Sqlite3.fetch_all(db, statement)
        after
          Sqlite3.release(db, statement)
        end
      end
    end
  end
end
