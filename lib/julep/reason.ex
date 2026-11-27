defmodule Julep.Reason do
  @moduledoc false

  @spec error_from_mint(term()) :: term()
  def error_from_mint(%{reason: reason}), do: redact(reason)
  def error_from_mint(error), do: redact(error)

  # Drop a malformed header's value and the bytes of a frame Mint rejects, as
  # either could be sensitive and end up in logs.
  defp redact({:invalid_header_value, name, _value}), do: {:invalid_header_value, name}
  defp redact({:invalid_utf8, _payload}), do: :invalid_utf8
  defp redact({:invalid_close_payload, _payload}), do: :invalid_close_payload
  defp redact({:cannot_combine_frames, _first, _second}), do: :cannot_combine_frames
  defp redact({:missing_mask, _payload}), do: :missing_mask
  defp redact({:proxy, reason}), do: {:proxy, redact(reason)}
  defp redact(reason), do: reason
end
