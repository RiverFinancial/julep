defmodule Julep.TestServer do
  @moduledoc false
  # Bandit WebSocket servers for tests, plaintext or TLS, stopped with the test.
  # Clients connect to the /ws path.
  #
  # Modes:
  #   :echo                            - echo text and binary frames
  #   :idle                            - accept and never send
  #   :manual                          - report {:server, pid}, then push a frame
  #                                      on {:push, frame}, or close on :close or
  #                                      {:close, reason}
  #   {:subprotocol, name}             - choose that subprotocol, then idle
  #   {:reject_upgrade, status}        - answer the upgrade with that status
  #   {:manual_reject_upgrade, status} - report {:upgrade_pending, pid}, then
  #                                      answer with that status on :reject
  #
  # Every mode reports {:upgrade, query, headers} for the upgrade request, and
  # :server_pinged or :server_ponged for inbound control frames.

  import ExUnit.Callbacks, only: [start_supervised!: 1]

  @spec start(pid(), term()) :: :inet.port_number()
  def start(test, mode \\ :echo), do: listen(test, mode, :http, [])

  @spec start_tls(pid(), term()) :: {:inet.port_number(), [:public_key.der_encoded()]}
  def start_tls(test, mode \\ :echo) do
    {server_opts, cacerts} = Julep.TestTLS.origin()
    {listen(test, mode, :https, server_opts), cacerts}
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
  defp listen(test, mode, scheme, transport_options) do
    opts = [
      plug: {Julep.TestServer.Router, %{test: test, mode: mode}},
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
    send(state.test, {:upgrade, conn.query_string, Map.new(conn.req_headers)})

    case state.mode do
      {:reject_upgrade, status} ->
        Plug.Conn.send_resp(conn, status, "rejected")

      {:manual_reject_upgrade, status} ->
        send(state.test, {:upgrade_pending, self()})

        receive do
          :reject -> Plug.Conn.send_resp(conn, status, "rejected")
        end

      {:subprotocol, name} ->
        conn
        |> Plug.Conn.put_resp_header("sec-websocket-protocol", name)
        |> Plug.Conn.upgrade_adapter(:websocket, {Julep.TestServer.Handler, state, []})

      _mode ->
        Plug.Conn.upgrade_adapter(conn, :websocket, {Julep.TestServer.Handler, state, []})
    end
  end

  def call(conn, _state), do: Plug.Conn.send_resp(conn, 404, "not found")
end

defmodule Julep.TestServer.Handler do
  @moduledoc false

  @behaviour WebSock

  @impl WebSock
  def init(%{mode: :manual} = state) do
    send(state.test, {:server, self()})
    {:ok, state}
  end

  def init(state), do: {:ok, state}

  @impl WebSock
  def handle_in({payload, opcode: opcode}, %{mode: :echo} = state),
    do: {:push, {opcode, payload}, state}

  def handle_in(_frame, state), do: {:ok, state}

  @impl WebSock
  def handle_control({_payload, opcode: :ping}, state) do
    send(state.test, :server_pinged)
    {:ok, state}
  end

  def handle_control({_payload, opcode: :pong}, state) do
    send(state.test, :server_ponged)
    {:ok, state}
  end

  @impl WebSock
  def handle_info({:push, frame}, state), do: {:push, frame, state}
  def handle_info(:close, state), do: handle_info({:close, "bye"}, state)
  def handle_info({:close, reason}, state), do: {:stop, :normal, {1000, reason}, state}
  def handle_info(_message, state), do: {:ok, state}
end
