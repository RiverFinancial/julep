defmodule Julep.Waiters do
  @moduledoc false
  # Callers blocked in `Julep.connect/2` or `Julep.wait_until_connected/2` on
  # the current connection attempt.

  import Julep.Phase, only: [is_connecting: 1]

  @type t :: [GenServer.from()]
  @type reply :: :ok | {:error, term()}

  @spec await(t(), GenServer.from(), Julep.Phase.t()) :: {:reply, reply(), t()} | {:noreply, t()}
  def await(waiters, _from, :connected),
    do: {:reply, :ok, waiters}

  def await(waiters, from, phase) when phase == :initial or is_connecting(phase),
    do: {:noreply, [from | waiters]}

  def await(waiters, _from, phase),
    do: {:reply, {:error, {:not_connecting, phase}}, waiters}

  @spec resolve(t(), reply()) :: t()
  def resolve(waiters, reply) do
    Enum.each(waiters, &GenServer.reply(&1, reply))
    []
  end

  @spec stop(t(), stop_reason :: term(), disconnect_reason :: term()) :: {term(), t()}
  def stop([], stop_reason, _reason),
    do: {stop_reason, []}

  def stop(waiters, _stop_reason, reason),
    do: {:normal, resolve(waiters, {:error, reason})}
end
