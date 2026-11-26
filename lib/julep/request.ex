defmodule Julep.Request do
  @moduledoc """
  A request a client can shape before Julep sends it.

  Julep passes one to the optional `c:Julep.prepare/3` callback before every
  connection attempt: for the WebSocket upgrade (`:upgrade`) and, when
  tunnelling through a proxy, for the `CONNECT` request (`:connect`). The
  upgrade request starts out with the `path` and `query` of the `:url` option.

  Return the struct with extra `headers`, such as a signature that has to be
  fresh on every attempt, or with a new `query` for schemes that sign it. Only
  the `headers` of a `CONNECT` request are used.
  """

  @type t :: %__MODULE__{
          path: String.t(),
          query: String.t() | nil,
          headers: [{String.t(), String.t()}]
        }

  defstruct path: "/", query: nil, headers: []
end
