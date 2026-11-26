defmodule Julep.Relay do
  @moduledoc """
  A client that relays a WebSocket to another process.

  Use it where a module of callbacks is more than you need, such as a script,
  a test or IEx:

      {:ok, client} = Julep.Relay.connect(url: "wss://example.com/ws")
      :ok = Julep.send(client, {:text, "ping"})

      receive do
        {Julep.Relay, ^client, {:frame, {:text, text}}} -> text
      end

  The owner receives:

    * `{Julep.Relay, client, :connected}` when the WebSocket opens.
    * `{Julep.Relay, client, {:frame, frame}}` for each text and binary frame.
    * `{Julep.Relay, client, {:disconnected, reason}}` when an attempt fails or
      the WebSocket closes, with a `t:Julep.disconnect_reason/0`.

  To send, call `Julep.send/3` or `Julep.cast/2`. The client stops when its
  owner exits.
  """

  use Julep

  @type option :: Julep.option() | {:owner, pid()} | {:reconnect, boolean()}

  @doc """
  Starts a relay linked to the caller, which connects in the background.

  ## Options

    * `:owner` - the process to relay to. Defaults to the caller, so pass it
      when starting a relay under a supervisor.
    * `:reconnect` - whether to reconnect after a failed attempt or a closed
      WebSocket. Defaults to `true`.

  Every other option is passed to `Julep.start_link/2`, except `:arg`, which
  the relay sets itself.
  """
  @spec start_link([option()]) :: GenServer.on_start()
  def start_link(opts) when is_list(opts), do: Julep.start_link(__MODULE__, opts(opts))

  @doc """
  Starts a relay linked to the caller and waits for its first connection.

  Takes the options of `start_link/1` and returns as `Julep.connect/2` does.
  """
  @spec connect([option() | {:timeout, timeout()}]) :: {:ok, pid()} | {:error, term()}
  def connect(opts) when is_list(opts), do: Julep.connect(__MODULE__, opts(opts))

  defp opts(opts) do
    {owner, opts} = Keyword.pop(opts, :owner, self())
    {reconnect?, opts} = Keyword.pop(opts, :reconnect, true)
    Keyword.put(opts, :arg, arg(owner, reconnect?))
  end

  defp arg(owner, reconnect?) when is_pid(owner) and is_boolean(reconnect?),
    do: %{owner: owner, reconnect?: reconnect?}

  @impl Julep
  def init(%{owner: owner} = state) do
    Process.monitor(owner)
    {:ok, state}
  end

  @impl Julep
  def handle_connect(state), do: relay(state, :connected)

  @impl Julep
  def handle_frame(frame, state), do: relay(state, {:frame, frame})

  @impl Julep
  def handle_disconnect(reason, state) do
    relay(state, {:disconnected, reason})

    if state.reconnect? do
      {:reconnect, state}
    else
      {:stop, :normal, state}
    end
  end

  @impl Julep
  def handle_info({:DOWN, _ref, :process, owner, _reason}, %{owner: owner} = state),
    do: {:stop, :normal, state}

  def handle_info(_message, state), do: {:noreply, state}

  defp relay(state, event) do
    send(state.owner, {__MODULE__, self(), event})
    {:noreply, state}
  end
end
