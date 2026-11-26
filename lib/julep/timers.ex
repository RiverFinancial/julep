defmodule Julep.Timers do
  @moduledoc false
  # The client's timers. A timer named `name` delivers `{Julep.Timers, name}` to
  # the process that armed it; the module tag keeps it apart from the handler's
  # own messages, which share the mailbox. Cancelling cannot recall a message that
  # has already been delivered, so the client ignores timer messages that arrive
  # in a phase they no longer apply to.

  @type name :: :connect | :idle | :reconnect | :keepalive | :close | :hold
  @type t :: %{optional(name()) => reference()}

  @spec arm(t(), name(), non_neg_integer() | nil) :: t()
  def arm(timers, _name, nil), do: timers

  def arm(timers, name, time) do
    timers
    |> disarm(name)
    |> Map.put(name, Process.send_after(self(), {__MODULE__, name}, time))
  end

  @spec disarm(t(), name()) :: t()
  def disarm(timers, name) do
    {ref, timers} = Map.pop(timers, name)
    if ref, do: Process.cancel_timer(ref)
    timers
  end

  @spec disarm(t()) :: t()
  def disarm(timers) do
    Enum.each(timers, fn {_name, ref} -> Process.cancel_timer(ref) end)
    %{}
  end
end
