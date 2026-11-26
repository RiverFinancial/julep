defmodule Julep.NotConnectedError do
  @moduledoc """
  Raised in a client process when a callback asks to send a frame while the
  WebSocket is not connected.

  Julep raises rather than dropping the frame. The client process crashes, and
  its supervisor restarts it, so the application recovers from a known state
  instead of carrying on as if the frame had been sent.
  """

  defexception [:module, :phase]

  @impl Exception
  def message(%{module: module, phase: phase}),
    do: "#{inspect(module)} cannot send a frame while #{phase}"
end
