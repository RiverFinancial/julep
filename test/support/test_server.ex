defmodule Julep.TestServer do
  @moduledoc false
  # Bandit WebSocket servers for tests, plaintext or TLS, stopped with the test.
  # Clients connect to the /ws path.
  #
  # Options:
  #   :echo    - echo text and binary frames. Defaults to false.
  #   :upgrade - a function that takes the upgrade request's Plug.Conn and
  #              returns it. Answer it there to refuse the upgrade, or add
  #              headers to the 101. Defaults to accepting it as it is.
  #
  # A server reports to the test that started it, as {:server, pid, event}:
  # {:upgrade_request, query, headers} for each upgrade request, :accepted for
  # each WebSocket it accepts and {:frame, type} for each frame it receives. The
  # pid is the connection's own. It pushes a frame on {:push, frame} and closes
  # on :close or {:close, reason}.

  import ExUnit.Callbacks, only: [start_supervised!: 1]

  @type option :: {:echo, boolean()} | {:upgrade, (Plug.Conn.t() -> Plug.Conn.t())}

  @spec start([option()]) :: :inet.port_number()
  def start(opts \\ []), do: listen(opts, :http, [])

  @spec start_tls([option()]) :: {:inet.port_number(), [:public_key.der_encoded()]}
  def start_tls(opts \\ []) do
    {server_opts, cacerts} = Julep.TestTLS.origin()
    {listen(opts, :https, server_opts), cacerts}
  end

  @spec free_port() :: :inet.port_number()
  def free_port do
    {:ok, socket} = :gen_tcp.listen(0, active: false)
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end

  # A zero shutdown timeout stops the server at once, even with a handler parked
  # mid-request, rather than waiting 15 seconds for it to drain.
  defp listen(opts, scheme, transport_options) do
    opts = Keyword.validate!(opts, echo: false, upgrade: & &1)
    state = %{test: self(), echo: opts[:echo], upgrade: opts[:upgrade]}

    opts = [
      plug: {Julep.TestServer.Router, state},
      scheme: scheme,
      ip: :loopback,
      port: 0,
      startup_log: false,
      thousand_island_options: [shutdown_timeout: 0, transport_options: transport_options]
    ]

    pid = start_supervised!(Supervisor.child_spec({Bandit, opts}, id: make_ref()))
    {:ok, {_address, port}} = ThousandIsland.listener_info(pid)
    port
  end
end

defmodule Julep.TestServer.Router do
  @moduledoc false

  @behaviour Plug

  @impl Plug
  def init(state), do: state

  @impl Plug
  def call(%Plug.Conn{request_path: "/ws"} = conn, state) do
    request = {:upgrade_request, conn.query_string, Map.new(conn.req_headers)}
    send(state.test, {:server, self(), request})

    case state.upgrade.(conn) do
      %Plug.Conn{state: :unset} = conn ->
        Plug.Conn.upgrade_adapter(conn, :websocket, {Julep.TestServer.Handler, state, []})

      answered ->
        answered
    end
  end

  def call(conn, _state), do: Plug.Conn.send_resp(conn, 404, "not found")
end

defmodule Julep.TestServer.Handler do
  @moduledoc false

  @behaviour WebSock

  @impl WebSock
  def init(state) do
    send(state.test, {:server, self(), :accepted})
    {:ok, state}
  end

  @impl WebSock
  def handle_in({payload, opcode: opcode}, state) do
    send(state.test, {:server, self(), {:frame, opcode}})

    if state.echo do
      {:push, {opcode, payload}, state}
    else
      {:ok, state}
    end
  end

  @impl WebSock
  def handle_control({_payload, opcode: opcode}, state) do
    send(state.test, {:server, self(), {:frame, opcode}})
    {:ok, state}
  end

  @impl WebSock
  def handle_info({:push, frame}, state), do: {:push, frame, state}
  def handle_info(:close, state), do: handle_info({:close, "bye"}, state)
  def handle_info({:close, reason}, state), do: {:stop, :normal, {1000, reason}, state}
  def handle_info(_message, state), do: {:ok, state}
end
