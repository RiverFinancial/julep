defmodule Julep.Handler do
  @moduledoc false
  # The client module and its state. Every callback runs through here, which
  # turns its return value into *one* action for the server: do nothing, send
  # frames, or stop.

  @enforce_keys [:module, :state]
  defstruct [:module, :state]

  @type t :: %__MODULE__{module: module(), state: term()}
  @type action :: :none | {:send, [Julep.frame()]} | {:stop, reason :: term()}
  @type reply :: {:reply, term()} | :noreply

  @spec init(module(), term()) :: t()
  def init(module, arg) do
    {:ok, state} = module.init(arg)
    %__MODULE__{module: module, state: state}
  end

  @spec prepare(t(), Julep.stage(), Julep.Request.t()) :: Julep.Request.t()
  def prepare(%__MODULE__{module: module, state: state}, stage, request),
    do: module.prepare(stage, request, state)

  @spec handle_upgrade(t(), Julep.Response.t()) :: {t(), action()}
  def handle_upgrade(%__MODULE__{} = handler, response),
    do: result(handler, handler.module.handle_upgrade(response, handler.state))

  @spec handle_connect(t()) :: {t(), action()}
  def handle_connect(%__MODULE__{} = handler),
    do: result(handler, handler.module.handle_connect(handler.state))

  @spec handle_frame(t(), {:text | :binary, binary()}) :: {t(), action()}
  def handle_frame(%__MODULE__{} = handler, frame),
    do: result(handler, handler.module.handle_frame(frame, handler.state))

  @spec handle_cast(t(), term()) :: {t(), action()}
  def handle_cast(%__MODULE__{} = handler, request),
    do: result(handler, handler.module.handle_cast(request, handler.state))

  @spec handle_info(t(), term()) :: {t(), action()}
  def handle_info(%__MODULE__{} = handler, message),
    do: result(handler, handler.module.handle_info(message, handler.state))

  @spec handle_call(t(), term(), GenServer.from()) :: {t(), reply(), action()}
  def handle_call(%__MODULE__{} = handler, request, from) do
    case handler.module.handle_call(request, from, handler.state) do
      {:reply, reply, state} ->
        {put(handler, state), {:reply, reply}, :none}

      {:reply, reply, state, {:send, frames}} ->
        {put(handler, state), {:reply, reply}, sends(frames)}

      {:noreply, state} ->
        {put(handler, state), :noreply, :none}

      {:noreply, state, {:send, frames}} ->
        {put(handler, state), :noreply, sends(frames)}

      {:stop, reason, reply, state} ->
        {put(handler, state), {:reply, reply}, {:stop, reason}}

      {:stop, reason, state} ->
        {put(handler, state), :noreply, {:stop, reason}}
    end
  end

  @spec handle_disconnect(t(), term()) :: {t(), :reconnect | {:stop, reason :: term()}}
  def handle_disconnect(%__MODULE__{} = handler, reason) do
    case handler.module.handle_disconnect(reason, handler.state) do
      {:reconnect, state} -> {put(handler, state), :reconnect}
      {:stop, stop_reason, state} -> {put(handler, state), {:stop, stop_reason}}
    end
  end

  @spec terminate(t(), term()) :: term()
  def terminate(%__MODULE__{} = handler, reason),
    do: handler.module.terminate(reason, handler.state)

  defp result(handler, {:noreply, state}), do: {put(handler, state), :none}

  defp result(handler, {:noreply, state, {:send, frames}}),
    do: {put(handler, state), sends(frames)}

  defp result(handler, {:stop, reason, state}), do: {put(handler, state), {:stop, reason}}

  defp sends(frames), do: {:send, List.wrap(frames)}

  defp put(handler, state), do: %{handler | state: state}
end
