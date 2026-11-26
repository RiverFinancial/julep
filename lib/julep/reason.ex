defmodule Julep.Reason do
  @moduledoc false

  @spec error_from_mint(term()) :: term()
  def error_from_mint(%{reason: reason}), do: redact(reason)
  def error_from_mint(error), do: error

  # Drop a malformed header's value as it could be sensitive and end up in logs.
  defp redact({:invalid_header_value, name, _value}), do: {:invalid_header_value, name}
  defp redact({:proxy, reason}), do: {:proxy, redact(reason)}
  defp redact(reason), do: reason
end
