defmodule GenAgentServer.PublicErrorTest do
  use ExUnit.Case, async: true

  alias GenAgentServer.PublicError

  test "scrubs credentials and terminal escapes before bounding provider and binary messages" do
    message =
      "\e[31mfailed\e[0m\r\nBearer bearer-value Basic YmFzaWM= " <>
        "sk-proj-****abcd key-abcdef123 https://example.test/?key=one&token=two&secret=three" <>
        "\e]0;hidden terminal title\a\x00"

    expected =
      "failed Bearer [redacted] Basic [redacted] [redacted] [redacted] " <>
        "https://example.test/?key=[redacted]&token=[redacted]&secret=[redacted]"

    error = GenAgent.Backend.Error.new(:openai, :authentication, %{}, message: message)
    assert PublicError.describe(error) == expected
    assert PublicError.describe(message) == expected
    assert byte_size(PublicError.describe(String.duplicate("é", 200))) == 256

    near_limit = String.duplicate("a", 248) <> " Bearer private-beyond-limit"
    refute PublicError.describe(near_limit) =~ "private"
  end

  test "quoted authorization and query credentials are replaced in full" do
    input =
      ~s(Bearer "private token" Basic 'encoded' ?api_key="abc def"&token='more'&secret="unfinished)

    assert PublicError.describe(input) ==
             "Bearer [redacted] Basic [redacted] ?api_key=[redacted]&token=[redacted]&secret=[redacted]"
  end
end
