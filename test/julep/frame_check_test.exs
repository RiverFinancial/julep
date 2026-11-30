defmodule Julep.FrameCheckTest do
  use ExUnit.Case, async: true

  alias Julep.FrameCheck

  describe "check/2" do
    test "accepts back-to-back frames in one chunk" do
      assert {:ok, %FrameCheck{state: {:header, ""}}} = check(<<0x81, 2, "ab", 0x89, 0>>)
    end

    test "accepts a 16-bit length that needs its form" do
      assert {:ok, %FrameCheck{state: {:header, ""}}} =
               check(<<0x81, 126, 126::16, :binary.copy("x", 126)::binary>>)
    end

    test "accepts a 64-bit length that needs its form" do
      frame = <<0x82, 127, 65_536::64, :binary.copy("x", 65_536)::binary>>

      assert {:ok, %FrameCheck{state: {:header, ""}}} = check(frame)
    end

    test "buffers a partial header until it can be judged" do
      assert {:ok, state} = check(<<0x81>>)
      assert {:ok, state} = FrameCheck.check(state, <<126>>)
      assert {:ok, state} = FrameCheck.check(state, <<0>>)
      # The 16-bit length completes as 1: non-minimal, caught only now.
      assert {:error, :invalid_payload_length} = FrameCheck.check(state, <<1>>)
    end

    test "skips payload bytes across chunks" do
      assert {:ok, state} = check(<<0x81, 10, "abc">>)
      assert {:ok, state} = FrameCheck.check(state, "defg")
      assert {:ok, %FrameCheck{state: {:header, ""}}} = FrameCheck.check(state, "hij")
    end

    test "rejects a masked server frame" do
      assert {:error, :masked_server_frame} = check(<<0x81, 0x82, 0::32, "ab">>)
    end

    test "rejects a fragmented control frame" do
      assert {:error, :fragmented_control_frame} = check(<<0x09, 0>>)
    end

    test "rejects a control frame over 125 bytes" do
      assert {:error, :oversized_control_frame} = check(<<0x89, 126, 126::16>>)
    end

    test "accepts a frame of exactly :max_frame_size" do
      assert {:ok, %FrameCheck{state: {:header, ""}}} = check(<<0x81, 5, "abcde">>, 5)
    end

    test "rejects a larger frame from its header, before any payload arrives" do
      assert {:error, :oversized_frame} = check(<<0x81, 6>>, 5)
      assert {:error, :oversized_frame} = check(<<0x82, 127, 1_000_000::64>>, 65_536)
    end

    test "counts the fragments of a frame together" do
      assert {:ok, state} = check(<<0x01, 3, "abc">>, 5)
      assert {:error, :oversized_frame} = FrameCheck.check(state, <<0x80, 3>>)
    end

    test "keeps counting across a control frame that arrives between fragments" do
      assert {:ok, state} = check(<<0x01, 3, "abc", 0x89, 0>>, 5)
      assert {:error, :oversized_frame} = FrameCheck.check(state, <<0x80, 3>>)
    end

    test "starts counting again once a frame ends" do
      assert {:ok, state} = check(<<0x01, 3, "abc", 0x80, 2, "de">>, 5)

      assert {:ok, %FrameCheck{state: {:header, ""}}} =
               FrameCheck.check(state, <<0x81, 5, "fghij">>)
    end

    test "rejects a non-minimal 64-bit length" do
      assert {:error, :invalid_payload_length} = check(<<0x81, 127, 65_535::64>>)
    end

    test "rejects a 64-bit length with the most significant bit set" do
      assert {:error, :invalid_payload_length} = check(<<0x81, 127, 1::1, 70_000::63>>)
    end
  end

  defp check(data, max_frame_size \\ :infinity),
    do: FrameCheck.check(FrameCheck.new(max_frame_size), data)
end
