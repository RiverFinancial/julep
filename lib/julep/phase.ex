defmodule Julep.Phase do
  @moduledoc false
  # The connection lifecycle.
  #
  #   initial --> connecting --> upgrading --> connected --> closing
  #                ^   |             |             |            |
  #                |   +-------------+------+------+------------+
  #                |                        |  handle_disconnect/2 decides
  #                |          +-------------+-------------+
  #                |          | {:reconnect, state}       | {:stop, reason, state}
  #                |          v                           v
  #                +--- reconnecting                   closed
  #
  #   initial -> connecting        the dial starts
  #   connecting -> upgrading      the socket is open and the upgrade request is sent
  #   upgrading -> connected       the server answers 101
  #   connected -> closing         the client sends a close frame
  #   reconnecting -> connecting   the backoff delay has passed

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

  # One head per legal edge. An illegal transition raises a FunctionClauseError,
  # which prints its arguments, so this takes the two phases and never the state.
  @spec transition(t(), t()) :: t()
  for {from, tos} <- @transitions, to <- tos do
    def transition(unquote(from), unquote(to)), do: unquote(to)
  end
end
