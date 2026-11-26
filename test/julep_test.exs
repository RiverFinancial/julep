defmodule JulepTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Julep.NotConnectedError
  alias Julep.TestClient
  alias Julep.TestRawServer
  alias Julep.TestServer

  describe "start_link/2" do
    test "connects and exchanges frames" do
      client = start_client(url: ws_url(TestServer.start(self(), :echo)))
      assert_receive {:connected, 1}

      GenServer.cast(client, {:send, {:text, "hello"}})

      assert_receive {:frame, :text, "hello"}
    end

    test "connects over TLS with peer verification" do
      {port, cacerts} = TestServer.start_tls(self(), :idle)

      start_client(url: wss_url(port), tls_opts: [cacerts: cacerts])

      assert_receive {:connected, 1}
    end

    @tag :capture_log
    test "rejects a TLS server that chains to a CA outside the trust store" do
      {port, _cacerts} = TestServer.start_tls(self(), :idle)

      start_client(url: wss_url(port), on_disconnect: {:stop, :normal})

      assert_receive {:disconnected, {:open_error, {:tls_alert, _alert}}}
      refute_received {:connected, _count}
    end

    test "reports a failed dial to handle_disconnect" do
      start_client(url: ws_url(TestServer.free_port()), on_disconnect: {:stop, :normal})

      assert_receive {:disconnected, {:open_error, :econnrefused}}
    end

    test "reports an upgrade answered with another status" do
      port = TestServer.start(self(), {:reject_upgrade, 403})

      start_client(url: ws_url(port), on_disconnect: {:stop, :normal})

      assert_receive {:disconnected, {:upgrade_failed, 403}}
    end

    test "sends the prepared upgrade headers" do
      port = TestServer.start(self(), :idle)

      start_client(url: ws_url(port) <> "?v=1", header: {"x-token", "abc"})

      assert_receive {:upgrade, "v=1", %{"x-token" => "abc"}}
    end

    test "raises in the caller for an unknown option" do
      assert_raise ArgumentError, ~r/unknown keys \[:bogus\]/, fn ->
        Julep.start_link(TestClient, url: "ws://localhost/ws", bogus: true)
      end
    end
  end

  describe "reconnecting" do
    test "reconnects after the server closes" do
      client = start_client(url: ws_url(TestServer.start(self(), :manual)))
      assert_receive {:connected, 1}
      assert_receive {:server, server}

      send(server, :close)

      assert_receive {:disconnected, :remote_close}
      assert_receive {:connected, 2}
      assert Process.alive?(client)
    end

    test "prepares the upgrade afresh for every attempt" do
      port = TestServer.start(self(), :manual)
      start_client(url: ws_url(port), header: {:fresh, "x-attempt"})
      assert_receive {:upgrade_prepared, "x-attempt", first}
      assert_receive {:upgrade, _query, %{"x-attempt" => ^first}}
      assert_receive {:server, server}

      send(server, :close)

      assert_receive {:upgrade_prepared, "x-attempt", second}
      assert_receive {:upgrade, _query, %{"x-attempt" => ^second}}
      assert first != second
    end

    test "retries a rejected upgrade" do
      port = TestServer.start(self(), {:manual_reject_upgrade, 403})
      start_client(url: ws_url(port))
      assert_receive {:upgrade_pending, first}

      send(first, :reject)

      assert_receive {:disconnected, {:upgrade_failed, 403}}
      assert_receive {:upgrade_pending, second}
      assert first != second
    end

    @tag :capture_log
    test "stops with the handler's reason when it stops on disconnect" do
      Process.flag(:trap_exit, true)

      client =
        start_client(
          url: ws_url(TestServer.start(self(), :manual)),
          on_disconnect: {:stop, :gone}
        )

      assert_receive {:server, server}

      send(server, :close)

      assert_receive {:disconnected, :remote_close}
      assert_receive {:terminated, :gone}
      assert_receive {:EXIT, ^client, :gone}
    end
  end

  describe "frames" do
    test "sends a list of frames in order" do
      client = start_client(url: ws_url(TestServer.start(self(), :echo)))
      assert_receive {:connected, 1}

      GenServer.cast(client, {:send, [{:text, "first"}, {:binary, "second"}]})

      assert_receive {:frame, type, payload}
      assert {type, payload} == {:text, "first"}
      assert_receive {:frame, :binary, "second"}
    end

    test "delivers frames sent along with the 101, after handle_connect" do
      start_client(url: ws_url(TestRawServer.start(self(), <<0x81, 5, "early">>)))

      assert_receive message when is_tuple(message) and elem(message, 0) in [:connected, :frame]
      assert message == {:connected, 1}
      assert_receive {:frame, :text, "early"}
    end

    test "disconnects when the server sends a frame a client must reject" do
      start_client(url: ws_url(TestRawServer.start(self())), on_disconnect: {:stop, :normal})
      assert_receive {:raw_server, server}
      assert_receive {:connected, 1}

      send(server, {:send, <<0x81, 0x82, 0::32, "ab">>})

      assert_receive {:disconnected, {:ws_error, :masked_server_frame}}
      refute_received {:frame, _type, _payload}
    end

    test "answers server pings without passing them to the handler" do
      start_client(url: ws_url(TestServer.start(self(), :manual)))
      assert_receive {:server, server}

      send(server, {:push, {:ping, "are you there"}})

      assert_receive :server_ponged
      refute_received {:frame, _type, _payload}
    end

    @tag :capture_log
    test "crashes with NotConnectedError when sending while not connected" do
      Process.flag(:trap_exit, true)
      port = TestServer.start(self(), :manual)
      client = start_client(url: ws_url(port), backoff: fn _attempt -> :timer.minutes(1) end)
      assert_receive {:server, server}
      send(server, :close)
      assert_receive {:disconnected, :remote_close}

      GenServer.cast(client, {:send, {:text, "lost"}})

      assert_receive {:EXIT, ^client, {%NotConnectedError{phase: :reconnecting}, _stacktrace}}
    end
  end

  describe "keepalive and idle" do
    test "pings the server at the keepalive interval" do
      start_client(url: ws_url(TestServer.start(self(), :idle)), keepalive: 10)

      assert_receive :server_pinged
      assert_receive :server_pinged
    end

    test "drops a connection that stays idle, then reconnects" do
      start_client(url: ws_url(TestServer.start(self(), :idle)), idle_timeout: 50)
      assert_receive {:connected, 1}

      assert_receive {:disconnected, :idle_timeout}
      assert_receive {:connected, 2}
    end

    test "counts pongs answering keepalive pings as liveness" do
      port = TestServer.start(self(), :idle)
      start_client(url: ws_url(port), keepalive: 10, idle_timeout: 100)
      assert_receive {:connected, 1}

      refute_receive {:disconnected, :idle_timeout}, 300
    end
  end

  describe "closing" do
    test "disconnects with :local_close once the server answers the client's close" do
      client = start_client(url: ws_url(TestServer.start(self(), :echo)))
      assert_receive {:connected, 1}

      GenServer.cast(client, {:send, {:close, 1000, "done"}})

      assert_receive {:disconnected, :local_close}
    end

    test "gives up on a close the server never answers" do
      client = start_client(url: ws_url(TestRawServer.start(self())), close_timeout: 50)
      assert_receive {:connected, 1}

      GenServer.cast(client, {:send, :close})

      assert_receive {:raw_frame, :close}
      assert_receive {:disconnected, :close_timeout}
    end

    test "drops data frames that arrive after the client's close" do
      client = start_client(url: ws_url(TestRawServer.start(self())), close_timeout: 50)
      assert_receive {:raw_server, server}
      assert_receive {:connected, 1}
      GenServer.cast(client, {:send, :close})
      assert_receive {:raw_frame, :close}

      send(server, {:send, <<0x81, 4, "late">>})

      assert_receive {:disconnected, :close_timeout}
      refute_received {:frame, _type, _payload}
    end

    test "still answers pings while waiting for the server's close" do
      client = start_client(url: ws_url(TestRawServer.start(self())))
      assert_receive {:raw_server, server}
      assert_receive {:connected, 1}
      GenServer.cast(client, {:send, :close})
      assert_receive {:raw_frame, :close}

      send(server, {:send, <<0x89, 2, "hi">>})

      assert_receive {:raw_frame, :pong}
    end

    @tag :capture_log
    test "crashes with NotConnectedError when sending after the client's close" do
      Process.flag(:trap_exit, true)
      client = start_client(url: ws_url(TestRawServer.start(self())))
      assert_receive {:connected, 1}

      GenServer.cast(client, {:send, [:close, {:text, "too late"}]})

      assert_receive {:EXIT, ^client, {%NotConnectedError{phase: :closing}, _stacktrace}}
    end
  end

  describe "callbacks" do
    test "handle_call replies and sends the returned frames" do
      client = start_client(url: ws_url(TestServer.start(self(), :echo)))
      assert_receive {:connected, 1}

      assert GenServer.call(client, {:send, {:text, "ack"}}) == :sent
      assert_receive {:frame, :text, "ack"}
    end

    test "handle_info receives messages that are not the client's own" do
      client = start_client(url: ws_url(TestServer.start(self(), :idle)))
      assert_receive {:connected, 1}

      send(client, {:hello, 1})

      assert_receive {:info, {:hello, 1}}
    end

    @tag :capture_log
    test "a callback can stop the client" do
      Process.flag(:trap_exit, true)
      client = start_client(url: ws_url(TestServer.start(self(), :idle)))
      assert_receive {:connected, 1}

      GenServer.cast(client, {:stop, :done})

      assert_receive {:terminated, :done}
      assert_receive {:EXIT, ^client, :done}
    end
  end

  describe "crash reports" do
    test "leave out the URL's query and the socket's bytes" do
      Process.flag(:trap_exit, true)
      port = TestServer.start(self(), :manual)

      log =
        capture_log(fn ->
          client =
            start_client(url: ws_url(port) <> "?sig=secret", on_disconnect: {:stop, :gone})

          assert_receive {:server, server}
          send(server, {:close, "bye"})
          assert_receive {:EXIT, ^client, :gone}
        end)

      assert log =~ "Julep.TestClient"
      assert log =~ ~r/Last message: \{:tcp, #Port<[\d.]+>, :redacted\}/
      refute log =~ "secret"
    end
  end

  defp start_client(opts) do
    {client_opts, opts} = Keyword.split(opts, [:on_disconnect, :header])
    opts = Keyword.put_new(opts, :backoff, fn _attempt -> 0 end)
    {:ok, client} = Julep.start_link(TestClient, [arg: [test: self()] ++ client_opts] ++ opts)
    on_exit(fn -> stop(client) end)
    client
  end

  # A normal test exit leaves a linked client running, so stop it explicitly.
  defp stop(client) do
    GenServer.stop(client, :normal, 1_000)
  catch
    :exit, _reason -> :ok
  end

  defp ws_url(port), do: "ws://127.0.0.1:#{port}/ws"
  defp wss_url(port), do: "wss://localhost:#{port}/ws"
end
