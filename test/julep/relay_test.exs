defmodule Julep.RelayTest do
  use ExUnit.Case, async: true

  alias Julep.Relay
  alias Julep.TestServer

  test "relays the connection and its frames to the caller" do
    {:ok, client} = Relay.start_link(url: url(TestServer.start(self(), :echo)))
    assert_receive {Relay, ^client, :connected}

    assert :ok == Julep.send(client, [{:text, "hello"}, {:binary, <<1, 2>>}])

    assert_receive {Relay, ^client, {:frame, {:text, "hello"}}}
    assert_receive {Relay, ^client, {:frame, {:binary, <<1, 2>>}}}
  end

  test "waits for the first connection with connect/1" do
    assert {:ok, client} = Relay.connect(url: url(TestServer.start(self(), :echo)))

    assert :ok == Julep.send(client, {:text, "ready"})
    assert_receive {Relay, ^client, {:frame, {:text, "ready"}}}
  end

  test "returns the failure of a first attempt from connect/1" do
    assert {:error, {:open_error, :econnrefused}} ==
             Relay.connect(url: url(TestServer.free_port()))
  end

  test "relays to another owner" do
    test = self()
    owner = spawn_link(fn -> forward(test) end)

    {:ok, client} = Relay.start_link(url: url(TestServer.start(self(), :echo)), owner: owner)

    assert_receive {:forwarded, {Relay, ^client, :connected}}

    # The owner's message says nothing about what the client sent this process.
    # The client answers a call after anything it sent while connecting.
    _state = :sys.get_state(client)
    refute_received {Relay, ^client, :connected}
  end

  test "relays a disconnect and reconnects by default" do
    port = TestServer.start(self(), :manual)
    {:ok, client} = Relay.start_link(url: url(port), backoff: fn _failures -> 0 end)
    assert_receive {Relay, ^client, :connected}
    assert_receive {:server, server}

    send(server, :close)

    assert_receive {Relay, ^client, {:disconnected, :remote_close}}
    assert_receive {Relay, ^client, :connected}
  end

  test "stops after a disconnect when told not to reconnect" do
    Process.flag(:trap_exit, true)
    {:ok, client} = Relay.start_link(url: url(TestServer.free_port()), reconnect: false)

    assert_receive {Relay, ^client, {:disconnected, {:open_error, :econnrefused}}}
    assert_receive {:EXIT, ^client, :normal}
  end

  # The link from start_link/1 exists before the client runs, so its exit signal
  # carries the real reason. A monitor taken afterwards can reach the client
  # after the owner's :DOWN, since signals from different processes are not
  # ordered, and then fires with :noproc.
  test "stops when its owner exits" do
    Process.flag(:trap_exit, true)
    owner = spawn(fn -> Process.sleep(:infinity) end)
    {:ok, client} = Relay.start_link(url: url(TestServer.start(self(), :idle)), owner: owner)

    Process.exit(owner, :kill)

    assert_receive {:EXIT, ^client, :normal}
  end

  test "ignores a message it does not know" do
    {:ok, client} = Relay.start_link(url: url(TestServer.start(self(), :echo)))
    assert_receive {Relay, ^client, :connected}

    send(client, :unknown)

    assert :ok == Julep.send(client, {:text, "still here"})
    assert_receive {Relay, ^client, {:frame, {:text, "still here"}}}
  end

  test "raises in the caller for an owner that is not a pid" do
    assert_raise FunctionClauseError, fn ->
      Relay.start_link(url: "ws://localhost", owner: :me)
    end
  end

  defp forward(to) do
    receive do
      message ->
        send(to, {:forwarded, message})
        forward(to)
    end
  end

  defp url(port), do: "ws://127.0.0.1:#{port}/ws"
end
