defmodule Julep.Response do
  @moduledoc """
  The server's response to the upgrade request.

  Julep passes one to the optional `c:Julep.handle_upgrade/2` callback every
  time the server accepts the upgrade.

  The `subprotocol` is the one picked by the server out of the `:subprotocols`
  option, or `nil` if it didn't pick one.
  """

  @type t :: %__MODULE__{
          subprotocol: String.t() | nil,
          headers: [{String.t(), String.t()}]
        }

  defstruct subprotocol: nil, headers: []
end
