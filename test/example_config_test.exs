defmodule GenAgentServer.ExampleConfigTest do
  use ExUnit.Case, async: true

  alias GenAgentServer.Backends

  @example "examples/cross-review.json"

  defp read(path), do: path |> File.read!() |> JSON.decode!()

  test "the cross-review example keeps the bundled base and personas unchanged" do
    example = read(@example)
    default = read("priv/default_config.json")

    assert example["base"] == default["base"]

    for {name, persona} <- default["personas"] do
      assert example["personas"][name] == persona, "#{name} differs from priv/default_config.json"
    end
  end

  test "every persona in the cross-review example passes its backend's option check" do
    backends = Backends.registry()

    for {name, persona} <- read(@example)["personas"] do
      spec = Map.fetch!(backends, persona["backend"])
      # watchdog_ms is the server's own option, split off before the backend sees the rest.
      options = Map.drop(persona["options"], ["watchdog_ms"])

      assert {:ok, opts} = Backends.to_opts(spec, options), "#{name}: #{inspect(options)}"

      assert :ok = GenAgent.Backend.validate_options(spec.module, opts),
             "#{name} fails #{inspect(spec.module)} option validation"
    end
  end
end
