defmodule Julep.NotConnectedError do
  @moduledoc """
  Raised in a client process when a callback asks to send a frame while the
  WebSocket is not connected.

  `:phase` holds the client's `t:Julep.phase/0` at the time.
  """

  defexception [:module, :phase]

  @type t :: %__MODULE__{module: module(), phase: Julep.phase()}

  @impl Exception
  def message(%{module: module, phase: phase}),
    do: "#{inspect(module)} cannot send a frame while #{phase}"
end
