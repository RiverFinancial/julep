defmodule Julep.TestClient do
  @moduledoc false
  # A Julep client that reports its lifecycle to a test process.
  #
  # Its :arg is a keyword list:
  #   :test          - the pid to report to (required)
  #   :on_disconnect - :reconnect (default) or {:stop, reason}
  #   :on_upgrade    - {:stop, reason} to stop when the upgrade is accepted
  #   :header         - {name, value} to add to the upgrade request, or
  #                     {:fresh, name} for a new value on every attempt
  #   :connect_header - {name, value} to add to the proxy's CONNECT request
  #
  # It reports {:connect_prepared_in, pid} for the process prepare(:connect, ...)
  # ran in.

  use Julep

  @impl Julep
  def init(opts) do
    {:ok,
     %{
       test: Keyword.fetch!(opts, :test),
       on_disconnect: Keyword.get(opts, :on_disconnect, :reconnect),
       on_upgrade: Keyword.get(opts, :on_upgrade),
       header: Keyword.get(opts, :header),
       connect_header: Keyword.get(opts, :connect_header),
       connects: 0
     }}
  end

  @impl Julep
  def handle_upgrade(response, state) do
    send(state.test, {:upgraded, response})

    case state.on_upgrade do
      nil -> {:noreply, state}
      {:stop, reason} -> {:stop, reason, state}
    end
  end

  @impl Julep
  def handle_connect(state) do
    state = %{state | connects: state.connects + 1}
    send(state.test, {:connected, state.connects})
    {:noreply, state}
  end

  @impl Julep
  def handle_frame({type, payload}, state) do
    send(state.test, {:frame, type, payload})
    {:noreply, state}
  end

  @impl Julep
  def handle_disconnect(reason, state) do
    send(state.test, {:disconnected, reason})

    case state.on_disconnect do
      :reconnect -> {:reconnect, state}
      {:stop, stop_reason} -> {:stop, stop_reason, state}
    end
  end

  @impl Julep
  def handle_call({:send, frames}, _from, state), do: {:reply, :sent, state, {:send, frames}}

  def handle_call({:reply_later, reply}, from, state) do
    GenServer.reply(from, reply)
    {:noreply, state}
  end

  def handle_call({:stop, reason, reply}, _from, state), do: {:stop, reason, reply, state}

  @impl Julep
  def handle_cast({:send, frames}, state), do: {:noreply, state, {:send, frames}}
  def handle_cast({:stop, reason}, state), do: {:stop, reason, state}

  @impl Julep
  def handle_info(message, state) do
    send(state.test, {:info, message})
    {:noreply, state}
  end

  @impl Julep
  def terminate(reason, state), do: send(state.test, {:terminated, reason})

  @impl Julep
  def prepare(:upgrade, request, %{header: {:fresh, name}} = state) do
    value = Integer.to_string(System.unique_integer([:positive]))
    send(state.test, {:upgrade_prepared, name, value})
    %{request | headers: [{name, value} | request.headers]}
  end

  def prepare(:upgrade, request, %{header: {name, value}}),
    do: %{request | headers: [{name, value} | request.headers]}

  def prepare(:connect, request, state) do
    send(state.test, {:connect_prepared_in, self()})

    case state.connect_header do
      {name, value} -> %{request | headers: [{name, value} | request.headers]}
      nil -> request
    end
  end

  def prepare(_stage, request, _state), do: request
end
