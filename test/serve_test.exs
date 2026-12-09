defmodule GenAgentServer.ServeTest do
  use ExUnit.Case
  alias Mix.Tasks.GenAgentServer.Serve

  @tag :tmp_dir
  test "HTTP serving rejects unreadable and blank token files", %{tmp_dir: dir} do
    blank = Path.join(dir, "blank")
    File.write!(blank, " \n")

    for path <- [dir, blank, Path.join(blank, "token")] do
      assert_raise Mix.Error, ~r/could not obtain HTTP bearer token/, fn ->
        Serve.run([
          "--http",
          "--port",
          "65536",
          "--state",
          Path.join(dir, "state"),
          "--token-file",
          path
        ])
      end
    end
  end

  @tag :tmp_dir
  test "allow-remote cannot waive authentication", %{tmp_dir: dir} do
    assert_raise Mix.Error, ~r/--no-token is only allowed on loopback/, fn ->
      Serve.run([
        "--http",
        "--host",
        "0.0.0.0",
        "--allow-remote",
        "--no-token",
        "--port",
        "65536",
        "--token-file",
        Path.join(dir, "unused-token"),
        "--state",
        Path.join(dir, "state")
      ])
    end
  end
end
