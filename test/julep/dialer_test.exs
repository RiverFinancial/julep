defmodule Julep.DialerTest do
  use ExUnit.Case, async: true

  alias Julep.Dialer

  describe "start/2" do
    test "gives up on a dial that outlasts the timeout and closes its socket" do
      # A listener that never answers the TLS handshake holds the dial open.
      {listener, port} = listen()
      dial = {:https, "localhost", port, transport_opts: [verify: :verify_none]}

      {pid, _ref} = Dialer.start({:ok, dial}, 50)
      assert_receive {Dialer, ^pid, {:error, :connect_timeout}}

      # Under load the timeout can fire before the dial reaches the listener,
      # and then there is no socket to close.
      case :gen_tcp.accept(listener, 1_000) do
        {:ok, socket} -> assert :closed = read_until_closed(socket)
        {:error, :timeout} -> :ok
      end
    end

    @tag :capture_log
    test "reports a dial that crashes as an open error" do
      # Mint has no clause for the scheme, so the dial raises.
      {pid, _ref} = Dialer.start({:ok, {:ftp, "localhost", 1, []}}, 1_000)

      assert_receive {Dialer, ^pid, {:error, {:open_error, {:function_clause, _stacktrace}}}}
    end
  end

  describe "discard/1" do
    test "closes a connection" do
      {listener, port} = listen()
      conn = connect(port)
      {:ok, socket} = :gen_tcp.accept(listener)

      assert :ok = Dialer.discard({:ok, conn})
      assert :closed = read_until_closed(socket)
    end

    test "ignores a failed dial" do
      assert :ok = Dialer.discard({:error, :econnrefused})
    end
  end

  describe "handover/2" do
    test "reports a connection whose socket has closed as an open error" do
      {_listener, port} = listen()
      {:ok, conn} = Mint.HTTP.close(connect(port))

      assert {:error, {:open_error, :einval}} = Dialer.handover(conn, self())
    end

    test "reports a process that has exited as an open error" do
      {_listener, port} = listen()
      {pid, ref} = spawn_monitor(fn -> :ok end)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}

      assert {:error, {:open_error, :badarg}} = Dialer.handover(connect(port), pid)
    end
  end

  defp listen do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    {listener, port}
  end

  defp connect(port) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", port, [])
    conn
  end

  defp read_until_closed(socket) do
    case :gen_tcp.recv(socket, 0, 1_000) do
      {:ok, _data} -> read_until_closed(socket)
      {:error, reason} -> reason
    end
  end
end
