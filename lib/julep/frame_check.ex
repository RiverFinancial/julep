defmodule Julep.FrameCheck do
  @moduledoc false
  # Enforces the RFC 6455 frame-header rules a client must apply to inbound
  # frames but that Mint.WebSocket does not:
  #   * Server frames must be unmasked (section 5.1)
  #   * Control frames must be unfragmented and at most 125 bytes (section 5.5)
  #   * Payload lengths must use the minimal encoding (section 5.2).
  #
  # It also holds text and binary frames to :max_frame_size, counted across
  # their fragments, since Mint.WebSocket joins the fragments of a frame in
  # memory before handing it over.
  #
  # This accumulates a header (at most 10 bytes: 2 fixed plus 8 of extended
  # length; a mask never follows since masked frames are rejected) and
  # validates it, then skips the payload without inspecting it.

  @enforce_keys [:max]
  defstruct [:max, state: {:header, <<>>}, size: 0]

  @type t :: %__MODULE__{
          state: {:header, buffer :: binary()} | {:payload, remaining :: non_neg_integer()},
          size: non_neg_integer(),
          max: pos_integer() | :infinity
        }

  @type violation ::
          :masked_server_frame
          | :fragmented_control_frame
          | :oversized_control_frame
          | :invalid_payload_length
          | :oversized_frame

  @continuation 0

  @spec new(pos_integer() | :infinity) :: t()
  def new(max \\ :infinity), do: %__MODULE__{max: max}

  @spec check(t(), binary()) :: {:ok, t()} | {:error, violation()}
  def check(%__MODULE__{state: {:header, buffer}} = check, data),
    do: check_header(check, buffer <> data)

  def check(%__MODULE__{state: {:payload, remaining}} = check, data),
    do: skip_payload(check, remaining, data)

  defp skip_payload(check, remaining, data) when byte_size(data) < remaining,
    do: {:ok, %{check | state: {:payload, remaining - byte_size(data)}}}

  defp skip_payload(check, remaining, data) do
    <<_payload::binary-size(^remaining), rest::binary>> = data
    check_header(check, rest)
  end

  # Header layout: FIN(1), RSV(3), opcode(4), MASK(1), 7-bit length, then a
  # 16- or 64-bit extended length for the 126/127 marker values. Opcodes 8-15
  # are control frames.
  defp check_header(_check, <<_fin::1, _rsv::3, _opcode::4, 1::1, _len::7, _rest::binary>>),
    do: {:error, :masked_server_frame}

  defp check_header(_check, <<0::1, _rsv::3, opcode::4, _masked::1, _len::7, _rest::binary>>)
       when opcode >= 8,
       do: {:error, :fragmented_control_frame}

  defp check_header(_check, <<_fin::1, _rsv::3, opcode::4, _masked::1, len::7, _rest::binary>>)
       when opcode >= 8 and len > 125,
       do: {:error, :oversized_control_frame}

  defp check_header(check, <<fin::1, _rsv::3, opcode::4, 0::1, 126::7, len::16, rest::binary>>)
       when len >= 126,
       do: check_payload(check, opcode, fin, len, rest)

  defp check_header(_check, <<_fin::1, _rsv::3, _opcode::4, 0::1, 126::7, _len::16, _::binary>>),
    do: {:error, :invalid_payload_length}

  defp check_header(
         check,
         <<fin::1, _rsv::3, opcode::4, 0::1, 127::7, 0::1, len::63, rest::binary>>
       )
       when len > 0xFFFF,
       do: check_payload(check, opcode, fin, len, rest)

  defp check_header(_check, <<_fin::1, _rsv::3, _opcode::4, 0::1, 127::7, _len::64, _::binary>>),
    do: {:error, :invalid_payload_length}

  defp check_header(check, <<fin::1, _rsv::3, opcode::4, 0::1, len::7, rest::binary>>)
       when len <= 125,
       do: check_payload(check, opcode, fin, len, rest)

  defp check_header(check, partial), do: {:ok, %{check | state: {:header, partial}}}

  defp check_payload(check, opcode, fin, len, rest) do
    with {:ok, check} <- check_frame_size(check, opcode, fin, len),
         do: skip_payload(check, len, rest)
  end

  # Control frames have their own limit, and one may arrive between two
  # fragments without ending the frame they belong to.
  defp check_frame_size(check, opcode, _fin, _len) when opcode >= 8, do: {:ok, check}

  defp check_frame_size(%__MODULE__{max: :infinity} = check, _opcode, _fin, _len),
    do: {:ok, check}

  # A continuation frame carries on the frame before it, so its length adds to
  # what has already arrived. Any other data frame starts again.
  defp check_frame_size(check, @continuation, fin, len),
    do: check_size(check, check.size + len, fin)

  defp check_frame_size(check, _opcode, fin, len), do: check_size(check, len, fin)

  defp check_size(%__MODULE__{max: max}, size, _fin) when size > max,
    do: {:error, :oversized_frame}

  defp check_size(check, _size, 1), do: {:ok, %{check | size: 0}}
  defp check_size(check, size, 0), do: {:ok, %{check | size: size}}
end
