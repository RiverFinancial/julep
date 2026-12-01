defmodule Julep.Server do
  @moduledoc false
  # The process behind every Julep client. It routes the socket traffic, dial
  # results and timers, and decides how to handle every event.

  use GenServer

  import Julep.Phase, only: [is_connecting: 1, is_upgraded: 1]

  require Mint.HTTP

  alias Julep.Dialer
  alias Julep.Endpoint
  alias Julep.FrameCheck
  alias Julep.Handler
  alias Julep.NotConnectedError
  alias Julep.Phase
  alias Julep.Plan
  alias Julep.Policy
  alias Julep.Request
  alias Julep.Session
  alias Julep.Telemetry
  alias Julep.Timers
  alias Julep.Waiters

  defmodule State do
    @moduledoc false

    @enforce_keys [:handler, :plan, :policy, :metadata]
    defstruct [
      :handler,
      :plan,
      :policy,
      :metadata,
      :dial,
      :session,
      :since,
      phase: :initial,
      timers: %{},
      waiters: [],
      attempt: 0,
      failures: 0
    ]

    @type t :: %__MODULE__{
            handler: Julep.Handler.t(),
            plan: Julep.Plan.t(),
            policy: Julep.Policy.t(),
            metadata: %{module: module(), url: String.t()},
            dial: Julep.Dialer.t() | nil,
            session: Julep.Session.t() | nil,
            since: integer() | nil,
            phase: Julep.Phase.t(),
            timers: Julep.Timers.t(),
            waiters: Julep.Waiters.t(),
            attempt: non_neg_integer(),
            failures: non_neg_integer()
          }
  end

  @impl GenServer
  def init({module, arg, plan, policy, autoconnect?}) do
    state = %State{
      handler: Handler.init(module, arg),
      plan: plan,
      policy: policy,
      metadata: %{module: module, url: Endpoint.url_without_query(plan.endpoint)}
    }

    if autoconnect? do
      {:ok, state, {:continue, :connect}}
    else
      {:ok, state}
    end
  end

  @impl GenServer
  def handle_continue(:connect, state), do: connect(state)

  def handle_continue({:disconnect, reason}, state), do: disconnect(reason, state)

  @impl GenServer
  def handle_info(message, %State{session: %Session{conn: conn}} = state)
      when Mint.HTTP.is_connection_message(conn, message) do
    case Session.stream(state.session, message) do
      {:ok, session, events} -> handle_events(events, %{state | session: session})
      {:error, session, reason} -> disconnect(reason, %{state | session: session})
    end
  end

  def handle_info({Dialer, pid, result}, %State{dial: {pid, _ref} = dial} = state) do
    state = %{state | dial: Dialer.cancel(dial)}

    with {:ok, conn} <- result,
         frame_check = FrameCheck.new(state.policy.max_frame_size),
         {:ok, session} <- Session.upgrade(conn, upgrade_args(state), frame_check) do
      {:noreply, transition(%{state | session: session}, :upgrading)}
    else
      {:error, reason} -> disconnect(reason, state)
    end
  end

  def handle_info({Dialer, _pid, result}, state) do
    Dialer.discard(result)
    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, pid, reason}, %State{dial: {pid, ref}} = state),
    do: disconnect({:open_error, reason}, %{state | dial: nil})

  def handle_info({:timeout, ref, {Timers, name}}, state) do
    case Timers.expire(state.timers, name, ref) do
      {:ok, timers} -> timeout(name, %{state | timers: timers})
      :stale -> {:noreply, state}
    end
  end

  # Late traffic from a socket this client has already closed.
  def handle_info({tag, _socket, _data}, state)
      when tag in [:tcp, :ssl, :tcp_error, :ssl_error],
      do: {:noreply, state}

  def handle_info({tag, _socket}, state) when tag in [:tcp_closed, :ssl_closed],
    do: {:noreply, state}

  def handle_info(message, state),
    do: apply_handler(state, Handler.handle_info(state.handler, message))

  defp timeout(:connect, %State{phase: phase} = state) when is_connecting(phase),
    do: disconnect(:connect_timeout, state)

  defp timeout(:reconnect, %State{phase: :reconnecting} = state), do: connect(state)

  defp timeout(:idle, %State{phase: :connected} = state), do: disconnect(:idle_timeout, state)

  defp timeout(:keepalive, %State{phase: :connected} = state),
    do: send_frames!([:ping], arm(state, :keepalive, state.policy.keepalive))

  defp timeout(:close, %State{phase: :closing} = state), do: disconnect(:close_timeout, state)

  # The idle and keepalive timers stay armed while the client waits for the
  # server to answer its close, where they have nothing to do.
  defp timeout(_name, state), do: {:noreply, state}

  @impl GenServer
  def handle_call({__MODULE__, :await}, from, state) do
    case Waiters.await(state.waiters, from, state.phase) do
      {:reply, reply, waiters} -> {:reply, reply, %{state | waiters: waiters}}
      {:noreply, waiters} -> {:noreply, %{state | waiters: waiters}}
    end
  end

  # Julep.connect/2 starts the client without connecting and then makes this
  # call, so its caller is already waiting when the first attempt begins.
  def handle_call({__MODULE__, :connect}, from, %State{phase: :initial} = state) do
    {:noreply, waiters} = Waiters.await(state.waiters, from, :initial)
    connect(%{state | waiters: waiters})
  end

  def handle_call({__MODULE__, {:send, frames}}, _from, state) do
    case send_frames(frames, state) do
      {:ok, state} ->
        {:reply, :ok, state}

      {:error, {:not_connected, _phase} = reason, state} ->
        {:reply, {:error, reason}, state}

      {:error, reason, state} ->
        {:reply, {:error, reason}, state, {:continue, {:disconnect, reason}}}
    end
  end

  def handle_call(request, from, state) do
    {handler, reply, action} = Handler.handle_call(state.handler, request, from)

    case {reply, apply_handler(state, {handler, action})} do
      {{:reply, reply}, {:noreply, state}} -> {:reply, reply, state}
      {{:reply, reply}, {:stop, reason, state}} -> {:stop, reason, reply, state}
      {:noreply, result} -> result
    end
  end

  @impl GenServer
  def handle_cast({__MODULE__, {:send, frames}}, state) do
    case send_frames(frames, state) do
      {:ok, state} -> {:noreply, state}
      {:error, {:not_connected, _phase}, state} -> {:noreply, state}
      {:error, reason, state} -> {:noreply, state, {:continue, {:disconnect, reason}}}
    end
  end

  def handle_cast(request, state),
    do: apply_handler(state, Handler.handle_cast(state.handler, request))

  @impl GenServer
  def terminate(reason, state) do
    Handler.terminate(state.handler, reason)
    Session.close(state.session)
  end

  # Crash reports and :sys.get_status/1 show the handler's state, as for any
  # GenServer, but none of the connection's internals. This ensures nothing
  # sensitive is leaked.
  @impl GenServer
  def format_status(status) do
    status
    |> Map.replace_lazy(:state, &summarize/1)
    |> Map.replace_lazy(:message, &redact/1)
  end

  defp summarize(%State{} = state) do
    %{endpoint: endpoint, proxy: proxy} = state.plan

    %{
      handler: state.handler.module,
      handler_state: state.handler.state,
      phase: state.phase,
      attempt: state.attempt,
      failures: state.failures,
      url: Endpoint.url_without_query(endpoint),
      proxy: proxy && "#{proxy.scheme}://#{proxy.host}:#{proxy.port}"
    }
  end

  defp summarize(state), do: state

  defp redact({tag, socket, data}) when tag in [:tcp, :ssl] and is_binary(data),
    do: {tag, socket, :redacted}

  defp redact(message), do: message

  defp connect(state) do
    timeout = state.policy.connect_timeout
    attempt = state.attempt + 1
    since = Telemetry.emit_connect_start_event(state.metadata, attempt)
    dial = Dialer.start(Plan.dial(state.plan, timeout, connect_headers(state)), timeout)
    state = %{state | dial: dial, since: since, attempt: attempt}
    {:noreply, state |> arm(:connect, timeout) |> transition(:connecting)}
  end

  # prepare/3 runs here, in the client process like every other callback, rather
  # than in the dialer.
  defp connect_headers(state) do
    if Plan.tunnelled?(state.plan) do
      request = Handler.prepare(state.handler, :connect, %Request{})
      request.headers
    else
      []
    end
  end

  defp upgrade_args(state) do
    request = %Request{path: state.plan.endpoint.path, query: state.plan.endpoint.query}
    request = Handler.prepare(state.handler, :upgrade, request)
    Plan.upgrade(state.plan, request)
  end

  # Only a complete frame counts as liveness, so a trickle of partial frames
  # cannot hold off idle recycling.
  defp handle_events(events, state) do
    state =
      if Enum.any?(events, &match?({:frame, _frame}, &1)),
        do: arm(state, :idle, state.policy.idle_timeout),
        else: state

    Enum.reduce_while(events, {:noreply, state}, fn event, {:noreply, state} ->
      with {:frame, frame} <- event,
           do: Telemetry.emit_frame_event(:received, state.metadata, frame)

      case handle_event(event, state) do
        {:noreply, %State{phase: phase} = state} when is_upgraded(phase) ->
          {:cont, {:noreply, state}}

        result ->
          {:halt, result}
      end
    end)
  end

  defp handle_event({:upgraded, response}, %State{phase: :upgrading} = state) do
    since =
      Telemetry.emit_connect_stop_event(
        state.metadata,
        state.since,
        state.attempt,
        {:ok, response.subprotocol}
      )

    state =
      state
      |> transition(:connected)
      |> disarm(:connect)
      |> arm(:idle, state.policy.idle_timeout)
      |> arm(:keepalive, state.policy.keepalive)
      |> Map.merge(%{
        attempt: 0,
        failures: 0,
        since: since,
        waiters: Waiters.resolve(state.waiters, :ok)
      })

    case apply_handler(state, Handler.handle_upgrade(state.handler, response)) do
      {:noreply, %State{phase: :connected} = state} ->
        apply_handler(state, Handler.handle_connect(state.handler))

      result ->
        result
    end
  end

  defp handle_event({:frame, {type, _payload} = frame}, %State{phase: :connected} = state)
       when type in [:text, :binary],
       do: apply_handler(state, Handler.handle_frame(state.handler, frame))

  defp handle_event({:frame, {:ping, payload}}, %State{phase: :connected} = state),
    do: send_frames!([{:pong, payload}], state)

  # RFC 6455 owes the server an answering close.
  defp handle_event({:frame, {:close, _code, _reason}}, %State{phase: :connected} = state),
    do: disconnect(:remote_close, send_control_frame(:close, state))

  defp handle_event({:frame, {:close, _code, _reason}}, %State{phase: :closing} = state),
    do: disconnect(:local_close, state)

  # A pong is owed until the server's close arrives, even after our own.
  defp handle_event({:frame, {:ping, payload}}, %State{phase: :closing} = state),
    do: {:noreply, send_control_frame({:pong, payload}, state)}

  # Pongs, and any data frame that arrives after the client's close.
  defp handle_event({:frame, _frame}, state), do: {:noreply, state}

  defp handle_event({:error, reason}, state), do: disconnect(reason, state)

  defp apply_handler(state, {handler, action}) do
    state = %{state | handler: handler}

    case action do
      :none -> {:noreply, state}
      {:send, frames} -> send_frames!(frames, state)
      {:stop, reason} -> {:stop, reason, state}
    end
  end

  # Raises when not connected. A failed write disconnects instead.
  defp send_frames!(frames, state) do
    case send_frames(frames, state) do
      {:ok, state} ->
        {:noreply, state}

      {:error, {:not_connected, phase}, state} ->
        # Crash instead of dropping the frames as this is nonsense.
        raise NotConnectedError, module: state.handler.module, phase: phase

      {:error, reason, state} ->
        disconnect(reason, state)
    end
  end

  # Writes frames in order and stops at the first that fails. What a failure
  # means is left to the caller.
  defp send_frames([], state), do: {:ok, state}

  defp send_frames([frame | frames], %State{phase: :connected} = state) do
    case Session.send_frame(state.session, frame) do
      {:ok, session} ->
        Telemetry.emit_frame_event(:sent, state.metadata, frame)
        send_frames(frames, track_if_closing(%{state | session: session}, frame))

      {:error, session, reason} ->
        {:error, reason, %{state | session: session}}
    end
  end

  defp send_frames(_frames, state), do: {:error, {:not_connected, state.phase}, state}

  # RFC 6455 forbids data frames after a sent close, so the client waits in
  # :closing, where nothing more is sent, until the server answers or
  # :close_timeout passes.
  defp track_if_closing(state, :close), do: closing(state)
  defp track_if_closing(state, {:close, _reason}), do: closing(state)
  defp track_if_closing(state, {:close, _code, _reason}), do: closing(state)
  defp track_if_closing(state, _frame), do: state

  defp closing(state),
    do: state |> transition(:closing) |> arm(:close, state.policy.close_timeout)

  # Control frames are best effort.
  defp send_control_frame(frame, state) do
    case Session.send_frame(state.session, frame) do
      {:ok, session} ->
        Telemetry.emit_frame_event(:sent, state.metadata, frame)
        %{state | session: session}

      {:error, session, _reason} ->
        %{state | session: session}
    end
  end

  defp disconnect(reason, state) do
    phase = state.phase

    if is_connecting(phase) do
      Telemetry.emit_connect_stop_event(
        state.metadata,
        state.since,
        state.attempt,
        {:error, reason}
      )
    end

    Session.close(state.session)

    # We count all failures, including dropped connections, towards backoffs,
    # but don't consider this an "attempt" (which would be reported in telemetry).
    state = %{
      state
      | dial: Dialer.cancel(state.dial),
        session: nil,
        timers: Timers.disarm(state.timers),
        failures: state.failures + 1
    }

    case Handler.handle_disconnect(state.handler, reason) do
      {handler, :reconnect} ->
        delay = Policy.reconnect_delay(state.policy, state.failures)
        maybe_report_drop(phase, state, reason, {:reconnect, delay})
        waiters = Waiters.resolve(state.waiters, {:error, reason})

        state =
          %{state | handler: handler, waiters: waiters}
          |> transition(:reconnecting)
          |> arm(:reconnect, delay)

        {:noreply, state}

      {handler, {:stop, stop_reason}} ->
        maybe_report_drop(phase, state, reason, :stop)
        stop(%{state | handler: handler}, stop_reason, reason)
    end
  end

  defp maybe_report_drop(phase, state, reason, action) when is_upgraded(phase),
    do: Telemetry.emit_disconnect_event(state.metadata, state.since, reason, action)

  defp maybe_report_drop(_phase, _state, _reason, _action), do: :ok

  # If a caller is waiting on this attempt, reply with the failure, and stop
  # with :normal so a linked caller is not killed before it reads it.
  defp stop(state, stop_reason, reason) do
    {final_reason, waiters} = Waiters.stop(state.waiters, stop_reason, reason)
    {:stop, final_reason, transition(%{state | waiters: waiters}, :closed)}
  end

  defp transition(%State{phase: from} = state, to),
    do: %{state | phase: Phase.transition(from, to)}

  defp arm(state, name, time), do: %{state | timers: Timers.arm(state.timers, name, time)}
  defp disarm(state, name), do: %{state | timers: Timers.disarm(state.timers, name)}
end
