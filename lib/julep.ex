defmodule Julep do
  @moduledoc """
  A behaviour for WebSocket clients built on Mint and Mint.WebSocket.

  A module that calls `use Julep` runs as a process that owns one WebSocket
  connection for its whole life. Julep dials the server, optionally through an
  HTTP proxy, upgrades the connection, answers pings and reconnects when the
  connection drops. The module decides what happens to frames and lifecycle
  events by implementing callbacks shaped like a GenServer's.

      defmodule MyApp.Ticker do
        use Julep

        def start_link(url), do: Julep.start_link(__MODULE__, url: url)

        @impl Julep
        def init(_arg), do: {:ok, %{}}

        @impl Julep
        def handle_connect(state),
          do: {:noreply, state, {:send, {:text, ~s({"subscribe":"ticker"})}}}

        @impl Julep
        def handle_frame({:text, json}, state) do
          IO.puts(json)
          {:noreply, state}
        end

        @impl Julep
        def handle_disconnect(_reason, state), do: {:reconnect, state}
      end

  ## Callbacks

  `c:init/1`, `c:handle_frame/2` and `c:handle_disconnect/2` are required.
  `use Julep` provides the others. The defaults do nothing, except
  `c:handle_call/3`, which stops the client with `{:bad_call, request}` as a
  GenServer would.

  ## Return values

  `c:handle_connect/1`, `c:handle_frame/2`, `c:handle_cast/2` and
  `c:handle_info/2` return one of:

    * `{:noreply, state}` to carry on.
    * `{:noreply, state, {:send, frames}}` to send a frame, or a list of frames
      in order, then carry on.
    * `{:stop, reason, state}` to stop the client.

  `c:handle_call/3` returns `{:reply, reply, state}` or `{:noreply, state}`,
  either optionally followed by `{:send, frames}`, or `{:stop, reason, reply,
  state}` or `{:stop, reason, state}`.

  `c:handle_disconnect/2` returns `{:reconnect, state}` to try again after the
  backoff delay, or `{:stop, reason, state}`.
  """

  alias Julep.Plan
  alias Julep.Policy
  alias Julep.Request

  @typedoc """
  A frame a client can send.

  `:close` and `{:close, reason}` close with status 1000 (normal closure).
  `{:close, code, reason}` picks the status code.
  """
  @type frame ::
          {:text, iodata()}
          | {:binary, iodata()}
          | :ping
          | {:ping, iodata()}
          | :pong
          | {:pong, iodata()}
          | :close
          | {:close, iodata()}
          | {:close, code :: non_neg_integer(), reason :: iodata()}

  @typedoc "Frames to send after a callback returns, in order."
  @type action :: {:send, frame() | [frame()]}

  @type result ::
          {:noreply, state :: term()}
          | {:noreply, state :: term(), action()}
          | {:stop, reason :: term(), state :: term()}

  @typedoc """
  The request `c:prepare/3` shapes.

    * `:upgrade` - the WebSocket upgrade request.
    * `:connect` - the `CONNECT` request that opens a tunnel through a proxy.
  """
  @type stage :: :upgrade | :connect

  @doc """
  Builds the initial state from the `:arg` option.

  Runs in the client process before the first connection attempt.
  """
  @callback init(arg :: term()) :: {:ok, state :: term()}

  @doc """
  Runs when the WebSocket upgrade succeeds, before any frame from the server is
  handled.

  This is the place to send a subscription or an authentication frame, since it
  runs again after every reconnect.
  """
  @callback handle_connect(state :: term()) :: result()

  @doc """
  Handles a text or binary frame from the server.

  Julep answers pings and handles close frames itself, so control frames never
  reach this callback.
  """
  @callback handle_frame({:text | :binary, binary()}, state :: term()) :: result()

  @doc """
  Runs when a connection attempt fails or an established connection drops.

  Return `{:reconnect, state}` to try again after the backoff delay, or
  `{:stop, reason, state}` to stop the client.

  `reason` is one of:

    * `:connect_timeout` - the attempt took longer than `:connect_timeout`.
    * `:idle_timeout` - nothing arrived from the server for `:idle_timeout`.
    * `:remote_close` - the server closed the WebSocket.
    * `:local_close` - the client sent a close frame and the server answered it.
    * `:close_timeout` - the client sent a close frame and the server did not
      answer within `:close_timeout`.
    * `{:open_error, reason}` - the dial failed, for example with
      `:econnrefused` or a TLS alert.
    * `{:tunnel_failed, status}` - the proxy answered the `CONNECT` request
      with an HTTP status other than 2xx.
    * `{:tunnel_error, reason}` - the tunnel through the proxy failed for
      another reason.
    * `{:upgrade_failed, status}` - the server answered the upgrade with an
      HTTP status other than 101.
    * `{:upgrade_error, reason}` - the upgrade failed for another reason.
    * `{:transport_error, reason}` - the socket failed or closed, or a write
      blocked for longer than `:send_timeout`.
    * `{:ws_error, reason}` - the server sent a frame a client must reject.
  """
  @callback handle_disconnect(reason :: term(), state :: term()) ::
              {:reconnect, state :: term()} | {:stop, reason :: term(), state :: term()}

  @doc """
  Handles a call to the client process, as in `c:GenServer.handle_call/3`.
  """
  @callback handle_call(request :: term(), GenServer.from(), state :: term()) ::
              {:reply, reply :: term(), state :: term()}
              | {:reply, reply :: term(), state :: term(), action()}
              | {:noreply, state :: term()}
              | {:noreply, state :: term(), action()}
              | {:stop, reason :: term(), reply :: term(), state :: term()}
              | {:stop, reason :: term(), state :: term()}

  @doc """
  Handles a cast to the client process, as in `c:GenServer.handle_cast/2`.
  """
  @callback handle_cast(request :: term(), state :: term()) :: result()

  @doc """
  Handles any other message to the client process.

  Julep's own messages, including socket traffic and timers, never reach this
  callback.
  """
  @callback handle_info(msg :: term(), state :: term()) :: result()

  @doc """
  Runs when the client stops, before the connection is closed.
  """
  @callback terminate(reason :: term(), state :: term()) :: term()

  @doc """
  Shapes the request for `stage` before every connection attempt.

  Defining this callback replaces the default for every stage, so return the
  request unchanged for any stage you don't shape. See `Julep.Request`.
  """
  @callback prepare(stage(), Request.t(), state :: term()) :: Request.t()

  @optional_callbacks handle_connect: 1,
                      handle_call: 3,
                      handle_cast: 2,
                      handle_info: 2,
                      terminate: 2,
                      prepare: 3

  @type option ::
          {:url, String.t()}
          | {:arg, term()}
          | {:name, GenServer.name()}
          | {:tls_opts, keyword()}
          | {:proxy, Julep.Proxy.t() | nil}
          | {:subprotocols, [String.t()]}
          | {:connect_timeout, pos_integer()}
          | {:send_timeout, pos_integer()}
          | {:keepalive, pos_integer() | nil}
          | {:idle_timeout, pos_integer() | nil}
          | {:close_timeout, pos_integer()}
          | {:backoff, (attempt :: pos_integer() -> non_neg_integer())}

  @options [
    :url,
    :arg,
    :tls_opts,
    :proxy,
    :subprotocols,
    :connect_timeout,
    :send_timeout,
    :keepalive,
    :idle_timeout,
    :close_timeout,
    :backoff
  ]

  @doc """
  Starts a client process linked to the caller.

  Returns as soon as the process has started. The first connection attempt runs
  in the background, and `c:handle_connect/1` runs when it succeeds. An invalid
  option raises `ArgumentError` in the caller.

  ## Options

    * `:url` - the `ws://` or `wss://` URL to connect to. Required.
    * `:arg` - passed to `c:init/1`. Defaults to `nil`.
    * `:name` - registers the process, as for `GenServer.start_link/3`.
    * `:tls_opts` - TLS options for a `wss://` server, merged over Mint's
      defaults, which verify the server against the system trust store.
    * `:proxy` - a `Julep.Proxy` to tunnel through. Only `wss://` URLs can be
      proxied. Defaults to `nil`, which connects directly.
    * `:subprotocols` - WebSocket subprotocols to request, most preferred first.
    * `:connect_timeout` - how long a connection attempt may take, from the
      dial to the end of the upgrade, in milliseconds. Defaults to 30 seconds.
    * `:send_timeout` - how long a single socket write may block before the
      connection is treated as broken, in milliseconds. Defaults to 10 seconds.
    * `:keepalive` - how often to ping the server while connected, in
      milliseconds. Defaults to `nil`, which sends no pings.
    * `:idle_timeout` - how long the connection may go without a frame from the
      server before it is dropped with `:idle_timeout`, in milliseconds. Any
      frame counts, including the pong that answers a keepalive ping. Defaults
      to `nil`, which never drops an idle connection.
    * `:close_timeout` - how long to wait for the server to answer a close frame
      the client sent, in milliseconds. Defaults to 5 seconds.
    * `:backoff` - a function from the attempt number, starting at 1, to the
      delay before reconnecting in milliseconds. Defaults to doubling from one
      second up to 30 seconds.
  """
  @spec start_link(module(), [option()]) :: GenServer.on_start()
  def start_link(module, opts) when is_atom(module) and is_list(opts) do
    {result, _policy} = start(module, opts, true)
    result
  end

  @doc """
  Starts a client process linked to the caller and waits for its first
  connection attempt.

  Returns `{:ok, pid}` once the WebSocket is connected. If the first attempt
  fails, returns `{:error, reason}` with the reason `c:handle_disconnect/2`
  received, and the client process has stopped normally, so the linked caller
  survives it. That holds even if `c:handle_disconnect/2` asked to reconnect: a
  client that should keep retrying until it connects belongs under
  `start_link/2` instead.

  Takes the options of `start_link/2`, plus `:timeout`, how long to wait in
  milliseconds. It defaults to five seconds beyond `:connect_timeout`, so the
  attempt gives up first.
  """
  @spec connect(module(), [option() | {:timeout, timeout()}]) :: {:ok, pid()} | {:error, term()}
  def connect(module, opts) when is_atom(module) and is_list(opts) do
    {timeout, opts} = Keyword.pop(opts, :timeout)

    case start(module, opts, false) do
      {{:ok, pid}, policy} ->
        await_first_connection(pid, timeout || policy.connect_timeout + :timer.seconds(5))

      {error, _policy} ->
        error
    end
  end

  @doc """
  Waits for the client's current connection attempt to finish.

  Returns `:ok` once the WebSocket is connected, or `{:error, reason}` with the
  reason `c:handle_disconnect/2` received if the attempt fails. While the client
  is neither connected nor connecting, for example between reconnect attempts,
  it returns `{:error, {:not_connecting, phase}}` at once.

  A client started with `start_link/2` whose first attempt fails at once can
  stop before this call arrives. `connect/2` starts the client and waits for it
  without that race.

  The default timeout is five seconds beyond the default `:connect_timeout`.
  """
  @spec wait_until_connected(GenServer.server(), timeout()) :: :ok | {:error, term()}
  def wait_until_connected(server, timeout \\ :timer.seconds(35)),
    do: call(server, :await, timeout)

  defp call(server, request, timeout) do
    GenServer.call(server, {Julep.Server, request}, timeout)
  catch
    :exit, {reason, {GenServer, :call, _args}} -> {:error, reason}
  end

  defp start(module, opts, autoconnect?) do
    {name, opts} = Keyword.pop(opts, :name)
    opts = Keyword.validate!(opts, @options)
    policy = Policy.new(opts)
    init = {module, Keyword.get(opts, :arg), Plan.new(opts), policy, autoconnect?}
    {GenServer.start_link(Julep.Server, init, if(name, do: [name: name], else: [])), policy}
  end

  defp await_first_connection(pid, timeout) do
    case call(pid, :connect, timeout) do
      :ok ->
        {:ok, pid}

      {:error, reason} ->
        try do
          GenServer.stop(pid, :normal)
        catch
          # The client may already have stopped, having answered with its failure.
          :exit, _reason -> :ok
        end

        {:error, reason}
    end
  end

  defmacro __using__(_opts) do
    quote do
      @behaviour Julep

      @doc """
      Returns a specification to start this module under a supervisor.

      See `Supervisor`.
      """
      def child_spec(arg) do
        %{id: __MODULE__, start: {__MODULE__, :start_link, [arg]}}
      end

      @impl Julep
      def handle_connect(state), do: {:noreply, state}

      @impl Julep
      def handle_call(request, _from, state), do: {:stop, {:bad_call, request}, state}

      @impl Julep
      def handle_cast(_request, state), do: {:noreply, state}

      @impl Julep
      def handle_info(_msg, state), do: {:noreply, state}

      @impl Julep
      def terminate(_reason, _state), do: :ok

      @impl Julep
      def prepare(_stage, request, _state), do: request

      defoverridable child_spec: 1,
                     handle_connect: 1,
                     handle_call: 3,
                     handle_cast: 2,
                     handle_info: 2,
                     terminate: 2,
                     prepare: 3
    end
  end
end
