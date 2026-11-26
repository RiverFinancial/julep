defmodule Julep.Phase do
  @moduledoc false
  # The connection lifecycle as data. The client checks every phase change against
  # these transitions, so the table is the whole state machine.

  @type t ::
          :initial
          | :connecting
          | :upgrading
          | :connected
          | :closing
          | :reconnecting
          | :closed

  @transitions %{
    initial: [:connecting],
    connecting: [:upgrading, :reconnecting, :closed],
    upgrading: [:connected, :reconnecting, :closed],
    connected: [:closing, :reconnecting, :closed],
    closing: [:reconnecting, :closed],
    reconnecting: [:connecting],
    closed: []
  }

  defguard is_connecting(phase) when phase in [:connecting, :upgrading]
  defguard is_upgraded(phase) when phase in [:connected, :closing]

  @spec legal?(t(), t()) :: boolean()
  def legal?(from, to), do: to in Map.fetch!(@transitions, from)
end
