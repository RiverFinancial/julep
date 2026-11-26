defmodule Julep.FrameCheck do
  @moduledoc false
  # Enforces the RFC 6455 frame-header rules a client must apply to inbound
  # frames but that Mint.WebSocket does not: server frames must be unmasked
  # (section 5.1), control frames must be unfragmented and at most 125 bytes
  # (section 5.5), and payload lengths must use the minimal encoding (section
  # 5.2). It runs over the raw byte stream ahead of Mint.WebSocket.decode/2,
  # which strips these header details before they can be judged.
  #
  # Two states per connection: accumulate a header (at most 10 bytes: 2 fixed
  # plus 8 of extended length; a mask never follows since masked frames are
  # rejected), validate it, then skip the payload without inspecting it.

  @type t :: {:header, binary()} | {:payload, non_neg_integer()}

  @type violation ::
          :masked_server_frame
          | :fragmented_control_frame
          | :oversized_control_frame
          | :invalid_payload_length

  @spec new() :: t()
  def new, do: {:header, <<>>}

  @spec check(t(), binary()) :: {:ok, t()} | {:error, violation()}
  def check({:header, buffer}, data), do: check_header(buffer <> data)
  def check({:payload, remaining}, data), do: skip_payload(remaining, data)

  defp skip_payload(remaining, data) when byte_size(data) < remaining,
    do: {:ok, {:payload, remaining - byte_size(data)}}

  defp skip_payload(remaining, data) do
    <<_payload::binary-size(^remaining), rest::binary>> = data
    check_header(rest)
  end

  # Header layout: FIN(1), RSV(3), opcode(4), MASK(1), 7-bit length, then a
  # 16- or 64-bit extended length for the 126/127 marker values. Opcodes 8-15
  # are control frames.
  defp check_header(<<_fin::1, _rsv::3, _opcode::4, 1::1, _len::7, _rest::binary>>),
    do: {:error, :masked_server_frame}

  defp check_header(<<0::1, _rsv::3, opcode::4, _masked::1, _len::7, _rest::binary>>)
       when opcode >= 8,
       do: {:error, :fragmented_control_frame}

  defp check_header(<<_fin::1, _rsv::3, opcode::4, _masked::1, len::7, _rest::binary>>)
       when opcode >= 8 and len > 125,
       do: {:error, :oversized_control_frame}

  defp check_header(<<_fin::1, _rsv::3, _opcode::4, 0::1, 126::7, len::16, rest::binary>>)
       when len >= 126,
       do: skip_payload(len, rest)

  defp check_header(<<_fin::1, _rsv::3, _opcode::4, 0::1, 126::7, _len::16, _rest::binary>>),
    do: {:error, :invalid_payload_length}

  defp check_header(<<_fin::1, _rsv::3, _opcode::4, 0::1, 127::7, 0::1, len::63, rest::binary>>)
       when len > 0xFFFF,
       do: skip_payload(len, rest)

  defp check_header(<<_fin::1, _rsv::3, _opcode::4, 0::1, 127::7, _len::64, _rest::binary>>),
    do: {:error, :invalid_payload_length}

  defp check_header(<<_fin::1, _rsv::3, _opcode::4, 0::1, len::7, rest::binary>>)
       when len <= 125,
       do: skip_payload(len, rest)

  defp check_header(partial), do: {:ok, {:header, partial}}
end
