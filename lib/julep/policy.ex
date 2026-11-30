defmodule Julep.Policy do
  @moduledoc false
  # The options the client acts on itself rather than handing to Mint: how long a
  # connection attempt may take, when to ping, when to recycle an idle connection,
  # how long a close may take, how long to wait before reconnecting, and how large
  # a frame from the server may be.

  @enforce_keys [:connect_timeout, :close_timeout, :backoff]
  defstruct [
    :connect_timeout,
    :close_timeout,
    :keepalive,
    :idle_timeout,
    :backoff,
    max_frame_size: :infinity
  ]

  @type backoff :: (attempt :: pos_integer() -> non_neg_integer())

  @type t :: %__MODULE__{
          connect_timeout: pos_integer(),
          close_timeout: pos_integer(),
          keepalive: pos_integer() | nil,
          idle_timeout: pos_integer() | nil,
          backoff: backoff(),
          max_frame_size: pos_integer() | :infinity
        }

  @spec new(keyword()) :: t()
  def new(opts) do
    %__MODULE__{
      connect_timeout: Keyword.get(opts, :connect_timeout, :timer.seconds(30)),
      close_timeout: Keyword.get(opts, :close_timeout, :timer.seconds(5)),
      keepalive: Keyword.get(opts, :keepalive),
      idle_timeout: Keyword.get(opts, :idle_timeout),
      backoff: Keyword.get(opts, :backoff, &default_backoff_strategy/1),
      max_frame_size: Keyword.get(opts, :max_frame_size, :infinity)
    }
  end

  @spec reconnect_delay(t(), pos_integer()) :: non_neg_integer()
  def reconnect_delay(%__MODULE__{backoff: backoff}, failures), do: backoff.(failures)

  defp default_backoff_strategy(failures),
    do: min(:timer.seconds(1) * Integer.pow(2, min(failures - 1, 5)), :timer.seconds(30))
end
