defmodule Julep.Waiters do
  @moduledoc false
  # Callers blocked in `Julep.wait_until_connected/2` on the current connection
  # attempt. When `Julep.connect/2` started the client, `starter` is its caller:
  # that call can arrive after the first attempt has already failed, so a final
  # failure is held for it rather than stopping first, which would kill the
  # linked caller before it learns why.

  import Julep.Phase, only: [is_connecting: 1]

  defstruct froms: [], starter: nil, held: nil, monitor: nil

  @type held :: {stop_reason :: term(), disconnect_reason :: term()}

  @type t :: %__MODULE__{
          froms: [GenServer.from()],
          starter: pid() | nil,
          held: held() | nil,
          monitor: reference() | nil
        }

  @type reply :: :ok | {:error, term()}

  @spec new(pid() | nil) :: t()
  def new(starter \\ nil), do: %__MODULE__{starter: starter}

  @spec await(t(), GenServer.from(), Julep.Phase.t()) ::
          {:reply, reply(), t()} | {:noreply, t()} | {:stop, :normal, reply(), t()}
  def await(%__MODULE__{held: {_stop_reason, reason}} = waiters, _from, _phase),
    do: {:stop, :normal, {:error, reason}, waiters}

  def await(%__MODULE__{} = waiters, from, :connected),
    do: {:reply, :ok, answered(waiters, [from])}

  def await(%__MODULE__{} = waiters, from, phase) when is_connecting(phase),
    do: {:noreply, %{waiters | froms: [from | waiters.froms]}}

  def await(%__MODULE__{} = waiters, from, phase),
    do: {:reply, {:error, {:not_connecting, phase}}, answered(waiters, [from])}

  @spec resolve(t(), reply()) :: t()
  def resolve(%__MODULE__{} = waiters, :ok), do: %{reply_all(waiters, :ok) | starter: nil}
  def resolve(%__MODULE__{} = waiters, {:error, _reason} = error), do: reply_all(waiters, error)

  @spec stop(t(), stop_reason :: term(), disconnect_reason :: term()) ::
          {:stop, term(), t()} | {:hold, t()}
  def stop(%__MODULE__{froms: [_ | _]} = waiters, _stop_reason, reason),
    do: {:stop, :normal, resolve(waiters, {:error, reason})}

  def stop(%__MODULE__{starter: starter} = waiters, stop_reason, reason) when is_pid(starter),
    do: {:hold, %{waiters | held: {stop_reason, reason}, monitor: Process.monitor(starter)}}

  def stop(%__MODULE__{} = waiters, stop_reason, _reason), do: {:stop, stop_reason, waiters}

  defp reply_all(%__MODULE__{froms: froms} = waiters, reply) do
    Enum.each(froms, &GenServer.reply(&1, reply))
    answered(%{waiters | froms: []}, froms)
  end

  # Once the starter has its answer, a later failure has nobody to wait for.
  defp answered(%__MODULE__{starter: starter} = waiters, froms) do
    if Enum.any?(froms, &match?({^starter, _tag}, &1)),
      do: %{waiters | starter: nil},
      else: waiters
  end
end
