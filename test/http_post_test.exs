defmodule GenAgentServer.HTTPPostTest do
  use ExUnit.Case, async: true

  alias GenAgentServer.MCP.HTTPPost

  test "restores bundled TLS applications only for HTTPS on a pruned code path" do
    ebin = Path.join(List.to_string(:code.lib_dir(:gen_agent_server)), "ebin")

    script = """
    alias GenAgentServer.MCP.HTTPPost

    ca = System.fetch_env!("GEN_AGENT_SERVER_TEST_CA_FILE") |> String.to_charlist()
    :ok = :public_key.cacerts_load(ca)
    false = List.keymember?(Application.started_applications(), :ssl, 0)

    for app <- [:asn1, :public_key, :ssl] do
      dir = :code.lib_dir(app)
      true = :code.del_path(:filename.join(dir, ~c"ebin"))
    end

    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, {_, port}} = :inet.sockname(listener)

    peer = Task.async(fn ->
      {:ok, http} = :gen_tcp.accept(listener, 5_000)
      {:ok, _} = :gen_tcp.recv(http, 0, 5_000)
      :ok = :gen_tcp.send(http, "HTTP/1.1 200 OK\\r\\nContent-Length: 2\\r\\n\\r\\n{}")
      :ok = :gen_tcp.close(http)

      {:ok, https} = :gen_tcp.accept(listener, 5_000)
      :ok = :gen_tcp.close(https)
    end)

    target = "127.0.0.1:" <> Integer.to_string(port)
    {:ok, 200, _, "{}"} = HTTPPost.post("http://" <> target, [], "{}", 5_000)
    {:error, :bad_name} = :code.lib_dir(:ssl)

    {:error, _} = HTTPPost.post("https://" <> target, [], "{}", 5_000)
    true = List.keymember?(Application.started_applications(), :ssl, 0)
    :ok = Task.await(peer)
    :ok = :gen_tcp.close(listener)
    """

    {output, status} =
      System.cmd("elixir", ["-pa", ebin, "-e", script],
        env: [{"GEN_AGENT_SERVER_TEST_CA_FILE", Path.expand("fixtures/bridge_ca.pem", __DIR__)}],
        stderr_to_stdout: true
      )

    assert status == 0, output
  end

  @tag :tmp_dir
  test "bundled TLS lookup follows numeric versions and supports an unversioned app", %{
    tmp_dir: dir
  } do
    path = fn name -> Path.join([dir, name, "ebin"]) end

    for name <- ["ssl", "ssl-9.1", "ssl-11.1"] do
      File.mkdir_p!(path.(name))
      File.write!(Path.join(path.(name), "ssl.app"), "")
    end

    assert HTTPPost.bundled_ebin(dir, :ssl, :undefined) == path.("ssl-11.1")
    assert HTTPPost.bundled_ebin(dir, :ssl, {:ok, ~c"9.1"}) == path.("ssl-9.1")
    assert HTTPPost.bundled_ebin(dir, :ssl, {:ok, ~c"0.0"}) == path.("ssl")
    assert HTTPPost.bundled_ebin(dir, :public_key, :undefined) == nil
  end

  @tag :tmp_dir
  test "bundled TLS lookup can recover a single prerelease installation", %{tmp_dir: dir} do
    path = Path.join([dir, "ssl-11.8-rc1", "ebin"])
    other = Path.join([dir, "ssl-11.8-rc2", "ebin"])
    File.mkdir_p!(path)
    File.mkdir_p!(other)
    File.write!(Path.join(path, "ssl.app"), "")

    assert HTTPPost.bundled_ebin(dir, :ssl, :undefined) == path

    File.write!(Path.join(other, "ssl.app"), "")

    assert HTTPPost.bundled_ebin(dir, :ssl, :undefined) == nil
  end
end
