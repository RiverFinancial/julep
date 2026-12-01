defmodule Julep.TestClient do
  @moduledoc false
  # A Julep client that reports each callback to a test process, as
  # {:client, pid, event}, and lets the test answer any of them.
  #
  # Its :arg is a keyword list:
  #   :test - the pid to report to (required)
  #   and any callback's name, with a function to answer it in place of the
  #   client. The function takes the callback's arguments.
  #
  # Left to itself, the client reconnects after a disconnect, and sends the
  # frames of a {:send, frames} call or cast.

  use Julep

  @callbacks [
    :handle_upgrade,
    :handle_connect,
    :handle_frame,
    :handle_disconnect,
    :handle_call,
    :handle_cast,
    :handle_info,
    :terminate,
    :prepare
  ]

  @spec callbacks() :: [atom()]
  def callbacks, do: @callbacks

  @impl Julep
  def init(opts) do
    {test, answers} = Keyword.pop!(opts, :test)
    {:ok, %{test: test, answers: Map.new(Keyword.validate!(answers, @callbacks)), connects: 0}}
  end

  @impl Julep
  def handle_upgrade(response, state) do
    report(state, {:upgraded, response})
    answer(state, :handle_upgrade, [response], fn -> {:noreply, state} end)
  end

  @impl Julep
  def handle_connect(state) do
    state = %{state | connects: state.connects + 1}
    report(state, {:connected, state.connects})
    answer(state, :handle_connect, [], fn -> {:noreply, state} end)
  end

  @impl Julep
  def handle_frame({type, payload} = frame, state) do
    report(state, {:frame, type, payload})
    answer(state, :handle_frame, [frame], fn -> {:noreply, state} end)
  end

  @impl Julep
  def handle_disconnect(reason, state) do
    report(state, {:disconnected, reason})
    answer(state, :handle_disconnect, [reason], fn -> {:reconnect, state} end)
  end

  @impl Julep
  def handle_call(request, from, state) do
    answer(state, :handle_call, [request, from], fn ->
      {:send, frames} = request
      {:reply, :sent, state, {:send, frames}}
    end)
  end

  @impl Julep
  def handle_cast(request, state) do
    answer(state, :handle_cast, [request], fn ->
      {:send, frames} = request
      {:noreply, state, {:send, frames}}
    end)
  end

  @impl Julep
  def handle_info(message, state) do
    report(state, {:info, message})
    answer(state, :handle_info, [message], fn -> {:noreply, state} end)
  end

  @impl Julep
  def terminate(reason, state) do
    report(state, {:terminated, reason})
    answer(state, :terminate, [reason], fn -> :ok end)
  end

  @impl Julep
  def prepare(stage, request, state) do
    report(state, {:prepared, stage})
    answer(state, :prepare, [stage, request], fn -> request end)
  end

  defp report(state, event), do: send(state.test, {:client, self(), event})

  defp answer(state, callback, args, default) do
    case state.answers do
      %{^callback => answer} -> apply(answer, args ++ [state])
      _answers -> default.()
    end
  end
end
