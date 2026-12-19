defmodule GenAgentServer.JobChangesTest do
  use ExUnit.Case, async: false

  alias GenAgentServer, as: Server

  @opts [server: __MODULE__]
  @agent "job-changes-test"

  setup context do
    supervisor =
      start_supervised!(
        {Server,
         name: __MODULE__,
         store: {Server.Store.Memory, []},
         backends: %{"fake" => Server.FakeBackend},
         base: %{"backend" => "fake", "options" => %{}},
         max_concurrent: Map.get(context, :max_concurrent, 1)}
      )

    assert {:ok, _} = Server.start_agent(@agent, @opts)
    on_exit(fn -> GenAgent.stop(@agent) end)

    %{supervisor: supervisor}
  end

  test "pages admission, dispatch and outcomes without repeating transitions" do
    assert %{"snapshot" => snapshot, "cursor" => cursor} = Server.job_changes(@opts)
    assert snapshot == Server.monitor(@opts)

    completed = submit("private prompt")
    assert {:ok, %{"status" => "completed"}} = Server.await(completed, 5_000, @opts)

    failed = submit("fail")
    assert {:ok, %{"status" => "failed"}} = Server.await(failed, 5_000, @opts)

    running = submit("slow:15000")
    first = submit("first queued")
    second = submit("second queued")
    assert {:ok, %{"status" => "cancelled"}} = Server.cancel(first, @opts)
    assert {:ok, %{"status" => "cancelled"}} = Server.cancel(second, @opts)
    assert {:ok, %{"status" => "cancelled"}} = Server.cancel(second, @opts)

    assert %{"changes" => changes, "cursor" => next, "has_more" => true} = page(cursor, 9)

    assert changes == [
             change(completed, "queued"),
             change(completed, "running"),
             change(completed, "completed"),
             change(failed, "queued"),
             change(failed, "running"),
             change(failed, "failed"),
             change(running, "queued"),
             change(running, "running"),
             change(first, "queued")
           ]

    assert %{"changes" => [queued], "cursor" => next, "has_more" => true} = page(next, 1)
    assert queued == change(second, "queued")

    assert %{"changes" => cancellations, "cursor" => last, "has_more" => false} = page(next, 2)
    assert cancellations == [change(first, "cancelled"), change(second, "cancelled")]
    assert page(last) == %{"changes" => [], "cursor" => last, "has_more" => false}

    assert %{"snapshot" => %{"active_jobs" => [%{"id" => ^running}]}, "cursor" => ^last} =
             Server.job_changes(@opts)
  end

  @tag max_concurrent: 0
  test "retention accepts the exact boundary and resets an overrun cursor" do
    %{"cursor" => stale} = Server.job_changes(@opts)
    first = submit("first")
    %{"cursor" => boundary} = Server.job_changes(@opts)
    retained = for _ <- 1..256, do: submit("queued")

    assert %{"snapshot" => %{"queued" => 257}, "cursor" => latest, "resync_required" => true} =
             reset = page(stale)

    refute Map.has_key?(reset, "changes")
    refute latest == boundary

    assert %{"changes" => changes, "has_more" => true} = page(boundary, 50)
    assert changes == Enum.map(Enum.take(retained, 50), &change(&1, "queued"))
    refute change(first, "queued") in changes
    assert page(latest)["changes"] == []
  end

  test "a Jobs restart requires a fresh snapshot", %{supervisor: supervisor} do
    %{"cursor" => before_restart} = Server.job_changes(@opts)
    assert :ok = Supervisor.terminate_child(supervisor, Server.Jobs)
    assert {:ok, _} = Supervisor.restart_child(supervisor, Server.Jobs)

    assert %{"resync_required" => true, "snapshot" => %{"scope" => "admin"}, "cursor" => cursor} =
             reset = page(before_restart)

    refute Map.has_key?(reset, "changes")
    refute cursor == before_restart
    assert page(cursor) == %{"changes" => [], "cursor" => cursor, "has_more" => false}
  end

  test "the cursor format is stable: <epoch>:<position>" do
    %{"cursor" => start} = Server.job_changes(@opts)
    assert start =~ ~r/\A[0-9a-f]{32}:0\z/
    [epoch, "0"] = String.split(start, ":")

    ids = for p <- ~w(a b c d), do: submit(p)
    for id <- ids, do: assert({:ok, _} = Server.await(id, 5_000, @opts))

    # Positions are decimal (12 is not 0xc) and order cursors of one epoch.
    assert %{"changes" => changes, "cursor" => cursor} = page(start, 50)
    assert length(changes) == 12
    assert cursor == epoch <> ":12"
    assert byte_size(cursor) <= 53

    assert %{"changes" => tail} = page(epoch <> ":10", 50)
    assert tail == Enum.drop(changes, 10)
    assert page(epoch <> ":0", 50)["changes"] == changes
  end

  test "rejects invalid limits, roles and malformed or future cursors" do
    %{"cursor" => cursor} = Server.job_changes(@opts)
    [epoch, "0"] = String.split(cursor, ":")

    for invalid <- [nil, 0, 51, "10", 1.0] do
      assert {:error, :invalid_limit} = Server.job_changes(@opts ++ [limit: invalid])
    end

    assert {:error, :invalid_role} = Server.job_changes(@opts ++ [role: :runner])

    for invalid <- [
          nil,
          1,
          "",
          "junk",
          epoch <> ":1",
          epoch <> ":00",
          String.upcase(epoch) <> ":0",
          epoch <> ":-1",
          epoch <> ":" <> String.duplicate("9", 1_000)
        ] do
      assert {:error, :invalid_cursor} = page(invalid)
    end
  end

  describe "from: :oldest" do
    test "reads the run from its first transition and continues with the cursor" do
      ids =
        for p <- ~w(a b) do
          id = submit(p)
          assert {:ok, _} = Server.await(id, 5_000, @opts)
          id
        end

      assert %{"changes" => first, "cursor" => cursor, "has_more" => true, "complete" => true} =
               Server.job_changes(@opts ++ [from: :oldest, limit: 4])

      assert first == [
               change(hd(ids), "queued"),
               change(hd(ids), "running"),
               change(hd(ids), "completed"),
               change(List.last(ids), "queued")
             ]

      assert %{"changes" => rest, "has_more" => false} = page(cursor, 50)
      assert length(rest) == 2
    end

    @tag max_concurrent: 0
    test "after more than the retained transitions, starts at the oldest kept one" do
      first = submit("first")
      retained = for _ <- 1..256, do: submit("queued")

      assert %{"changes" => changes, "cursor" => cursor, "complete" => false, "has_more" => true} =
               Server.job_changes(@opts ++ [from: :oldest, limit: 3])

      refute change(first, "queued") in changes
      assert changes == Enum.map(Enum.take(retained, 3), &change(&1, "queued"))
      # The cursor continues from the oldest kept position, not offset 0.
      assert page(cursor, 3)["changes"] ==
               Enum.map(Enum.slice(retained, 3, 3), &change(&1, "queued"))

      assert {:ok, _, %{"changes" => kept, "complete" => false}} =
               Server.subscribe_job_changes(@opts ++ [from: :oldest])

      assert length(kept) == 256
      assert hd(kept) == change(hd(retained), "queued")
    end

    @tag max_concurrent: 0
    test "exactly the retained transitions still read as complete" do
      ids = for _ <- 1..256, do: submit("queued")

      assert %{"complete" => true, "changes" => [first | _]} =
               Server.job_changes(@opts ++ [from: :oldest])

      assert first == change(hd(ids), "queued")

      assert {:ok, _, %{"changes" => kept, "complete" => true}} =
               Server.subscribe_job_changes(@opts ++ [from: :oldest])

      assert length(kept) == 256
    end

    test "an empty run reads as complete with nothing to read" do
      %{"cursor" => cursor} = Server.job_changes(@opts)

      assert Server.job_changes(@opts ++ [from: :oldest]) == %{
               "changes" => [],
               "cursor" => cursor,
               "has_more" => false,
               "complete" => true
             }
    end

    test "is refused with a cursor or another value" do
      %{"cursor" => cursor} = Server.job_changes(@opts)

      assert {:error, :invalid_from} =
               Server.job_changes(@opts ++ [from: :oldest, cursor: cursor])

      assert {:error, :invalid_from} = Server.job_changes(@opts ++ [from: :start])
      assert {:error, :invalid_from} = Server.job_changes(@opts ++ [from: "oldest"])
      assert {:error, :invalid_role} = Server.job_changes(@opts ++ [from: :oldest, role: :runner])
    end

    test "over MCP, and refused for runners" do
      previous = Server.MCP.instance()
      Server.MCP.put_instance(__MODULE__)
      on_exit(fn -> Server.MCP.put_instance(previous) end)
      {:ok, admin} = Snodo.Client.direct(Server.MCP.runtime())

      {:ok, runner} =
        Snodo.Client.direct(Server.MCP.runtime(), auth: %{role: :runner, subject: "r"})

      id = submit("x")
      assert {:ok, _} = Server.await(id, 5_000, @opts)

      assert {:ok,
              %{
                "isError" => false,
                "structuredContent" => %{"changes" => changes, "complete" => true}
              }} =
               Snodo.Client.call_tool(admin, "job_changes", %{"from" => "oldest", "limit" => 50})

      assert hd(changes) == change(id, "queued")

      %{"cursor" => valid} = Server.job_changes(@opts)

      assert {:ok, %{"isError" => true, "content" => [%{"text" => text}]}} =
               Snodo.Client.call_tool(admin, "job_changes", %{
                 "from" => "oldest",
                 "cursor" => valid
               })

      assert text =~ "from must be"

      assert {:ok, %{"isError" => true}} =
               Snodo.Client.call_tool(runner, "job_changes", %{"from" => "oldest"})
    end

    test "subscribe hands over every retained change, then pushes the rest" do
      done = submit("before")
      assert {:ok, _} = Server.await(done, 5_000, @opts)

      assert {:ok, ref, %{"changes" => retained, "cursor" => cursor, "complete" => true}} =
               Server.subscribe_job_changes(@opts ++ [from: :oldest])

      assert retained == [
               change(done, "queued"),
               change(done, "running"),
               change(done, "completed")
             ]

      assert page(cursor) == %{"changes" => [], "cursor" => cursor, "has_more" => false}

      later = submit("after")

      assert_receive {:job_change, ^ref, %{"id" => ^later, "status" => "queued", "cursor" => c2}},
                     2_000

      # The first push is the next transition after the retained chain.
      assert %{"changes" => [next | _]} = page(cursor)
      assert next == change(later, "queued")

      assert page(cursor, 1) == %{
               "changes" => [next],
               "cursor" => c2,
               "has_more" => page(cursor, 1)["has_more"]
             }

      assert {:error, :invalid_from} = Server.subscribe_job_changes(@opts ++ [from: :start])
      assert {:error, :invalid_from} = Server.subscribe_job_changes(@opts ++ [from: :now])

      # The default start carries no retained changes.
      assert {:ok, _, reply} = Server.subscribe_job_changes(@opts)
      refute Map.has_key?(reply, "changes")
    end
  end

  test "MCP uses trusted roles for snapshots and pages" do
    previous = Server.MCP.instance()
    Server.MCP.put_instance(__MODULE__)
    on_exit(fn -> Server.MCP.put_instance(previous) end)

    assert {:ok, admin} = Snodo.Client.direct(Server.MCP.runtime())

    assert {:ok, runner} =
             Snodo.Client.direct(Server.MCP.runtime(), auth: %{role: :runner, subject: "r"})

    on_exit(fn ->
      Snodo.Client.close(runner)
      Snodo.Client.close(admin)
    end)

    assert {:ok,
            %{
              "isError" => false,
              "structuredContent" => %{"cursor" => cursor, "snapshot" => %{"scope" => "admin"}}
            }} = Snodo.Client.call_tool(admin, "job_changes", %{})

    id = submit("private prompt")
    assert {:ok, %{"status" => "completed"}} = Server.await(id, 5_000, @opts)

    assert {:ok, %{"isError" => false, "structuredContent" => result}} =
             Snodo.Client.call_tool(admin, "job_changes", %{"cursor" => cursor, "limit" => 1})

    assert result == page(cursor, 1)
    assert result["changes"] == [change(id, "queued")]

    for args <- [%{}, %{"cursor" => cursor, "role" => "admin"}] do
      assert {:ok, %{"isError" => true} = denied} =
               Snodo.Client.call_tool(runner, "job_changes", args)

      refute JSON.encode!(denied) =~ id
      refute JSON.encode!(denied) =~ cursor
    end
  end

  describe "subscribe_job_changes" do
    test "pushes each change with the cursor after it, matching the paged feed" do
      assert {:ok, ref, %{"snapshot" => snapshot, "cursor" => cursor}} =
               Server.subscribe_job_changes(@opts)

      assert snapshot == Server.monitor(@opts)

      done = submit("hello")
      assert {:ok, %{"status" => "completed"}} = Server.await(done, 5_000, @opts)

      pushed = for _ <- 1..3, do: receive_change(ref)

      assert Enum.map(pushed, &Map.delete(&1, "cursor")) ==
               [change(done, "queued"), change(done, "running"), change(done, "completed")]

      # The pushed cursors are the paged feed's positions.
      assert %{"changes" => paged, "cursor" => last} = page(cursor)
      assert paged == Enum.map(pushed, &Map.delete(&1, "cursor"))
      assert List.last(pushed)["cursor"] == last
      assert page(hd(pushed)["cursor"])["changes"] == tl(paged)
    end

    test "unsubscribe stops messages and removes both monitors; unknown refs are ok" do
      {:ok, ref, _} = Server.subscribe_job_changes(@opts)
      {:ok, kept, _} = Server.subscribe_job_changes(@opts)
      assert :ok = Server.unsubscribe_job_changes(ref, @opts)
      assert :ok = Server.unsubscribe_job_changes(make_ref(), @opts)

      # Our monitor is gone, and the server holds only the other subscription.
      refute Process.demonitor(ref, [:info])
      assert [{_, {_, ^kept}}] = Map.to_list(:sys.get_state(jobs_pid()).subscribers)

      done = submit("hello")
      assert {:ok, %{"status" => "completed"}} = Server.await(done, 5_000, @opts)
      assert receive_change(kept)["id"] == done
      refute_received {:job_change, ^ref, _}
    end

    test "unsubscribe after the server stopped returns ok; subscribe exits", %{
      supervisor: supervisor
    } do
      {:ok, ref, _} = Server.subscribe_job_changes(@opts)
      assert :ok = Supervisor.terminate_child(supervisor, Server.Jobs)
      assert_receive {:DOWN, ^ref, :process, _, _}
      assert :ok = Server.unsubscribe_job_changes(ref, @opts)
      assert {:noproc, _} = catch_exit(Server.subscribe_job_changes(@opts))
      assert {:ok, _} = Supervisor.restart_child(supervisor, Server.Jobs)
    end

    @tag max_concurrent: 1
    test "a subscription taken mid-flight pushes only later transitions" do
      running = submit("slow:300")
      queued = submit("queued")

      wait_until(fn ->
        match?({:ok, %{"status" => "running"}}, Server.get_job(running, @opts))
      end)

      {:ok, ref, %{"snapshot" => snapshot, "cursor" => cursor}} =
        Server.subscribe_job_changes(@opts)

      assert running in Enum.map(snapshot["active_jobs"], & &1["id"])
      assert {:ok, %{"status" => "completed"}} = Server.await(queued, 5_000, @opts)

      pushed = for _ <- 1..3, do: Map.delete(receive_change(ref), "cursor")

      assert pushed == [
               change(running, "completed"),
               change(queued, "running"),
               change(queued, "completed")
             ]

      assert page(cursor)["changes"] == pushed
      refute_received {:job_change, ^ref, _}
    end

    test "several subscribers each get every change; a dead one is dropped" do
      test = self()

      other =
        spawn(fn ->
          {:ok, ref, _} = Server.subscribe_job_changes(@opts)
          send(test, {:subscribed, ref})
          receive do: (:stop -> :ok)
        end)

      assert_receive {:subscribed, _}
      {:ok, ref, _} = Server.subscribe_job_changes(@opts)

      mon = Process.monitor(other)
      send(other, :stop)
      assert_receive {:DOWN, ^mon, _, _, _}

      wait_until(fn -> map_size(:sys.get_state(jobs_pid()).subscribers) == 1 end)

      done = submit("hello")
      assert {:ok, _} = Server.await(done, 5_000, @opts)
      assert receive_change(ref)["id"] == done
    end

    test "a Jobs restart arrives as DOWN under the same ref", %{supervisor: supervisor} do
      {:ok, ref, %{"cursor" => before}} = Server.subscribe_job_changes(@opts)
      assert :ok = Supervisor.terminate_child(supervisor, Server.Jobs)
      assert_receive {:DOWN, ^ref, :process, _, _}
      assert {:ok, _} = Supervisor.restart_child(supervisor, Server.Jobs)

      assert {:ok, _ref, %{"cursor" => fresh}} = Server.subscribe_job_changes(@opts)
      refute fresh == before
      assert %{"resync_required" => true} = page(before)
    end

    test "rejects invalid limits and roles" do
      for invalid <- [nil, 0, 51, "10"] do
        assert {:error, :invalid_limit} = Server.subscribe_job_changes(@opts ++ [limit: invalid])
      end

      assert {:error, :invalid_role} = Server.subscribe_job_changes(@opts ++ [role: :runner])
    end
  end

  defp jobs_pid, do: Process.whereis(Module.concat(__MODULE__, Jobs))

  defp receive_change(ref) do
    assert_receive {:job_change, ^ref, change}, 5_000
    change
  end

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition not met")
      true -> Process.sleep(20) && wait_until(fun, tries - 1)
    end
  end

  defp submit(prompt) do
    assert {:ok, id} = Server.submit(@agent, prompt, @opts)
    id
  end

  defp page(cursor, limit \\ 10), do: Server.job_changes(@opts ++ [cursor: cursor, limit: limit])
  defp change(id, status), do: %{"id" => id, "status" => status, "labels" => %{}}
end
