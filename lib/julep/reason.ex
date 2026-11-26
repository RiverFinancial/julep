defmodule Julep.Reason do
  @moduledoc false
  # Disconnect reasons built from Mint errors. A malformed header's value is
  # dropped, since it can be a credential and reasons end up in logs.

  @spec from_error(term()) :: term()
  def from_error(%{reason: reason}), do: redact(reason)
  def from_error(error), do: error

  defp redact({:invalid_header_value, name, _value}), do: {:invalid_header_value, name}
  defp redact({:proxy, reason}), do: {:proxy, redact(reason)}
  defp redact(reason), do: reason
end
