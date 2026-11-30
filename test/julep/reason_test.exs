defmodule Julep.ReasonTest do
  use ExUnit.Case, async: true

  alias Julep.Reason

  describe "error_from_mint/1" do
    test "unwraps the reason of a Mint error" do
      assert :closed == Reason.error_from_mint(%Mint.TransportError{reason: :closed})
    end

    test "drops a malformed header's value, also behind a proxy" do
      error = %Mint.HTTPError{reason: {:invalid_header_value, "authorization", "secret"}}
      proxied = %Mint.HTTPError{reason: {:proxy, error.reason}}

      assert {:invalid_header_value, "authorization"} == Reason.error_from_mint(error)
      assert {:proxy, {:invalid_header_value, "authorization"}} == Reason.error_from_mint(proxied)
    end

    test "drops a request target Mint rejects, as it holds the URL's query" do
      error = %Mint.HTTPError{reason: {:invalid_request_target, "/ws?sig=secret value"}}

      assert :invalid_request_target == Reason.error_from_mint(error)
    end

    test "drops the bytes of a frame Mint rejects" do
      assert :invalid_utf8 == Reason.error_from_mint({:invalid_utf8, <<0xC3, 0x28>>})
      assert :invalid_close_payload == Reason.error_from_mint({:invalid_close_payload, <<3>>})
      assert :cannot_combine_frames == Reason.error_from_mint({:cannot_combine_frames, :a, :b})
      assert :missing_mask == Reason.error_from_mint({:missing_mask, "payload"})
    end

    test "drops them from a Mint error too" do
      error = %Mint.WebSocketError{reason: {:invalid_close_payload, <<3>>}}

      assert :invalid_close_payload == Reason.error_from_mint(error)
    end

    test "leaves anything else as it is" do
      assert :timeout == Reason.error_from_mint(:timeout)

      assert {:unsupported_opcode, <<3::4>>} ==
               Reason.error_from_mint({:unsupported_opcode, <<3::4>>})
    end
  end
end
