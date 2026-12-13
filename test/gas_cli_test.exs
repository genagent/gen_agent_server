defmodule GasCliTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  @gas Path.expand("../bin/gas", __DIR__)

  setup do
    {:ok, lsock} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(lsock)
    parent = self()
    spawn_link(fn -> serve(lsock, parent) end)
    {:ok, url: "http://127.0.0.1:#{port}/mcp"}
  end

  defp serve(lsock, parent) do
    case :gen_tcp.accept(lsock) do
      {:ok, s} ->
        send(parent, {:request, read_request(s, "")})

        resp = JSON.encode!(%{jsonrpc: "2.0", id: 1, result: %{structuredContent: %{ok: true}}})

        :gen_tcp.send(
          s,
          "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\n" <>
            "content-length: #{byte_size(resp)}\r\nconnection: close\r\n\r\n#{resp}"
        )

        :gen_tcp.close(s)
        serve(lsock, parent)

      _ ->
        :ok
    end
  end

  defp read_request(s, acc) do
    with [head, body] <- String.split(acc, "\r\n\r\n", parts: 2),
         [_, len] <- Regex.run(~r/content-length: (\d+)/i, head),
         true <- byte_size(body) >= String.to_integer(len) do
      body
    else
      _ ->
        {:ok, data} = :gen_tcp.recv(s, 0, 5000)
        read_request(s, acc <> data)
    end
  end

  # Runs bin/gas (stderr merged); stdin comes from the given file or /dev/null.
  defp gas(args, url, stdin \\ nil) do
    System.cmd("sh", ["-c", ~s(python3 -I "$0" "$@" 2>&1 < "$GAS_IN"), @gas | args],
      env: [
        {"GEN_AGENT_SERVER_URL", url},
        {"GEN_AGENT_SERVER_TOKEN_FILE", "/nonexistent/token"},
        {"GAS_IN", stdin || "/dev/null"}
      ]
    )
  end

  defp sent_args do
    assert_receive {:request, body}, 5000
    JSON.decode!(body)["params"]["arguments"]
  end

  defp write!(dir, name, content) do
    path = Path.join(dir, name)
    File.write!(path, content)
    path
  end

  test "inline JSON and literal @ strings are unchanged", %{url: url} do
    assert {_, 0} = gas(["run", ~s({"prompt":"@notafile","x":{"a":1}})], url)
    assert sent_args() == %{"prompt" => "@notafile", "x" => %{"a" => 1}}
  end

  test "args from @path, - and @-", %{tmp_dir: dir, url: url} do
    f = write!(dir, "a.json", ~s({"prompt":"hi"}))
    assert {_, 0} = gas(["run", "@" <> f], url)
    assert sent_args() == %{"prompt" => "hi"}
    assert {_, 0} = gas(["run", "-"], url, f)
    assert sent_args() == %{"prompt" => "hi"}
    assert {_, 0} = gas(["run", "@-"], url, f)
    assert sent_args() == %{"prompt" => "hi"}
  end

  test "--file combines with inline JSON", %{tmp_dir: dir, url: url} do
    f = write!(dir, "p.txt", "héllo \"q\" $(x) @y\n")
    assert {_, 0} = gas(["run", ~s({"persona":"reader"}), "--file", "prompt=" <> f], url)
    assert sent_args() == %{"persona" => "reader", "prompt" => "héllo \"q\" $(x) @y\n"}
  end

  test "large Unicode/CRLF/metachar prompt is verbatim via file and stdin",
       %{tmp_dir: dir, url: url} do
    chunk = "naïve 日本語 🚀\r\nline `id` $(echo hi) ; | & > < 'q' \"d\" \\ * ?\r\n"
    prompt = String.duplicate(chunk, div(140_000, byte_size(chunk)) + 1)
    assert byte_size(prompt) > 128 * 1024
    f = write!(dir, "big.txt", prompt)

    assert {_, 0} = gas(["run", "--file", "prompt=" <> f], url)
    assert sent_args() == %{"prompt" => prompt}

    assert {_, 0} = gas(["run", ~s({"persona":"r"}), "--file", "prompt=-"], url, f)
    assert sent_args() == %{"persona" => "r", "prompt" => prompt}
  end

  test "repeated --file succeeds, including stdin for one", %{tmp_dir: dir, url: url} do
    a = write!(dir, "a.txt", "AAA")
    b = write!(dir, "b.txt", "BBB\r\n")
    assert {_, 0} = gas(["run", "--file", "prompt=" <> a, "--file=system=" <> b], url)
    assert sent_args() == %{"prompt" => "AAA", "system" => "BBB\r\n"}

    args = write!(dir, "args.json", ~s({"persona":"r"}))
    assert {_, 0} = gas(["run", "@" <> args, "--file", "prompt=-", "--file", "s=" <> a], url, b)
    assert sent_args() == %{"persona" => "r", "prompt" => "BBB\r\n", "s" => "AAA"}
  end

  test "rejects conflicts and bad input without sending", %{tmp_dir: dir, url: url} do
    p = write!(dir, "p.txt", "secret-content")
    bad = write!(dir, "bad.bin", <<255, 254>>)
    arr = write!(dir, "arr.json", "[1]")
    missing = Path.join(dir, "missing")

    cases = [
      ["run", ~s({"prompt":"a"}), "--file", "prompt=" <> p],
      ["run", "--file", "prompt=" <> p, "--file", "prompt=" <> p],
      ["run", "-", "--file", "prompt=-"],
      ["run", "@-", "--file", "prompt=-"],
      ["run", "--file", "a=-", "--file", "b=-"],
      ["run", "--file", "prompt=" <> missing],
      ["run", "@" <> missing],
      ["run", "--file", "prompt=" <> bad],
      ["run", "--file", "prompt=" <> dir],
      ["run", "@" <> arr],
      ["run", "[1]"],
      ["run", ~s("@str")],
      ["run", "{bad json"],
      ["run", "@" <> p],
      ["run", "@"],
      ["run", "--file", "nokey"],
      ["run", "--file"],
      ["run", "{}", ~s({"prompt":"secret-content"})],
      ["run", ~s({"n":NaN})],
      ["run", ~s({"n":Infinity})],
      ["run", ~s({"n":1e999})],
      ["tools", "--file", "prompt=" <> missing]
    ]

    for args <- cases do
      {out, code} = gas(args, url)
      assert code == 2, "expected input error for #{inspect(args)}"
      assert out =~ "gas:", out
      refute out =~ "secret-content"
    end

    refute_receive {:request, _}, 200
  end

  test "errors name the path", %{tmp_dir: dir, url: url} do
    missing = Path.join(dir, "nope.txt")
    {out, code} = gas(["run", "--file", "prompt=" <> missing], url)
    assert code != 0
    assert out =~ missing

    invalid = write!(dir, "invalid.json", "secret-content")
    assert {out, 2} = gas(["run", "@" <> invalid], url)
    assert out =~ invalid
    refute out =~ "secret-content"
  end

  test "hook sends only the event and tool name, and always exits 0", %{tmp_dir: dir, url: url} do
    token = write!(dir, "runner-token", "TOKEN-VALUE\n")

    event =
      write!(
        dir,
        "event.json",
        JSON.encode!(%{
          "hook_event_name" => "PostToolUse",
          "tool_name" => "Bash",
          "tool_input" => %{"command" => "secret-content"}
        })
      )

    hook = fn args, stdin ->
      System.cmd("sh", ["-c", ~s(python3 -I "$0" hook "$@" 2>&1 < "$GAS_IN"), @gas | args],
        # Hook wiring comes from flags only: these variables point elsewhere.
        env: [
          {"GAS_IN", stdin},
          {"GEN_AGENT_SERVER_AGENT", "other"},
          {"GEN_AGENT_SERVER_URL", "http://127.0.0.1:1/mcp"},
          {"GEN_AGENT_SERVER_TOKEN_FILE", "/nonexistent/token"}
        ]
      )
    end

    args = ["--agent", "w", "--generation", "g1", "--url", url, "--token-file=" <> token]

    # The fake server replies without output: nothing is printed.
    assert {"", 0} = hook.(args, event)

    assert sent_args() == %{
             "agent" => "w",
             "generation" => "g1",
             "event" => %{"hook_event_name" => "PostToolUse", "tool_name" => "Bash"}
           }

    # Missing flags: one line on stderr (merged here), still exit 0, even
    # though the environment names a server.
    assert {"gas hook: hook arguments are missing (--agent, --generation, --url, --token-file)\n",
            0} = hook.([], event)

    {out, 0} = hook.(args, write!(dir, "bad.json", "secret-content"))
    assert out == "gas hook: invalid hook event on stdin\n"
    refute_receive {:request, _}, 200
  end

  test "help documents the options", %{url: url} do
    {out, 0} = gas(["--help"], url)
    assert out =~ "--file KEY=PATH"
  end
end
