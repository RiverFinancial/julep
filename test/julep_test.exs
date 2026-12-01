defmodule JulepTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Julep.NotConnectedError
  alias Julep.Plan
  alias Julep.Policy
  alias Julep.Proxy
  alias Julep.Response
  alias Julep.TestClient
  alias Julep.TestProxy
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

    test "gives up on an attempt that outlasts :connect_timeout" do
      # A listener that never accepts leaves the upgrade unanswered.
      {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(listener)

      start_client(url: ws_url(port), connect_timeout: 50, on_disconnect: {:stop, :normal})

      assert_receive {:disconnected, :connect_timeout}
    end

    test "reports an upgrade answered with another status" do
      port = TestServer.start(self(), {:reject_upgrade, 403})

      start_client(url: ws_url(port), on_disconnect: {:stop, :normal})

      assert_receive {:disconnected, {:upgrade_failed, 403}}
    end

    test "reports a URL Mint cannot request without its query" do
      url = ws_url(TestServer.start(self(), :idle)) <> "?sig=secret value"

      start_client(url: url, on_disconnect: {:stop, :normal})

      assert_receive {:disconnected, {:upgrade_error, :invalid_request_target}}
    end

    test "connects to a server that chooses a subprotocol the client requested" do
      url = ws_url(TestServer.start(self(), {:subprotocol, "v1"}))

      start_client(url: url, subprotocols: ["v2", "v1"])

      assert_receive {:connected, 1}
    end

    test "connects to a server that chooses a subprotocol requested through prepare/3" do
      url = ws_url(TestServer.start(self(), {:subprotocol, "v1"}))

      start_client(url: url, header: {"sec-websocket-protocol", "v1"})

      assert_receive {:connected, 1}
    end

    test "refuses a server that chooses a subprotocol the client did not request" do
      url = ws_url(TestServer.start(self(), {:subprotocol, "v3"}))

      start_client(url: url, subprotocols: ["v2", "v1"], on_disconnect: {:stop, :normal})

      assert_receive {:disconnected, {:upgrade_error, :unrequested_subprotocol}}
      refute_received {:connected, _count}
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

    test "disconnects on a frame over :max_frame_size without waiting for its payload" do
      url = ws_url(TestRawServer.start(self()))
      start_client(url: url, max_frame_size: 1_000, on_disconnect: {:stop, :normal})
      assert_receive {:raw_server, server}
      assert_receive {:connected, 1}

      send(server, {:send, <<0x82, 126, 1_001::16>>})

      assert_receive {:disconnected, {:ws_error, :oversized_frame}}
    end

    test "disconnects on a text frame that is not UTF-8" do
      url = ws_url(TestRawServer.start(self(), <<0x81, 2, 0xC3, 0x28>>))
      start_client(url: url, on_disconnect: {:stop, :normal})

      assert_receive {:disconnected, {:ws_error, :invalid_utf8}}
      refute_received {:frame, _type, _payload}
    end

    test "answers server pings without passing them to the handler" do
      client = start_client(url: ws_url(TestServer.start(self(), :manual)))
      assert_receive {:server, server}

      send(server, {:push, {:ping, "are you there"}})

      # The pong shows the client has handled the ping, but it comes from the
      # server. Anything the handler was told comes from the client, so wait
      # on the client before looking.
      assert_receive :server_ponged
      sync(client)
      refute_received {:frame, _type, _payload}
    end

    @tag :capture_log
    test "crashes with NotConnectedError when sending while not connected" do
      Process.flag(:trap_exit, true)
      port = TestServer.start(self(), :manual)
      client = start_client(url: ws_url(port), backoff: fn _failures -> :timer.minutes(1) end)
      assert_receive {:server, server}
      send(server, :close)
      assert_receive {:disconnected, :remote_close}

      GenServer.cast(client, {:send, {:text, "lost"}})

      assert_receive {:EXIT, ^client, {%NotConnectedError{phase: :reconnecting}, _stacktrace}}
    end
  end

  describe "send/3" do
    test "writes a frame and returns once it is written" do
      client = start_client(url: ws_url(TestServer.start(self(), :echo)))
      assert_receive {:connected, 1}

      assert :ok == Julep.send(client, {:text, "hello"})

      assert_receive {:frame, :text, "hello"}
    end

    test "writes a list of frames in order" do
      client = start_client(url: ws_url(TestServer.start(self(), :echo)))
      assert_receive {:connected, 1}

      assert :ok == Julep.send(client, [{:text, "one"}, {:binary, ["t", "wo"]}])

      assert_receive {:frame, :text, "one"}
      assert_receive {:frame, :binary, "two"}
    end

    test "returns an error between attempts and leaves the client running" do
      url = ws_url(TestServer.free_port())
      client = start_client(url: url, backoff: fn _failures -> :timer.minutes(1) end)
      assert_receive {:disconnected, {:open_error, :econnrefused}}

      assert {:error, {:not_connected, :reconnecting}} == Julep.send(client, {:text, "hello"})
      assert Process.alive?(client)
    end

    test "starts the closing handshake, after which nothing more can be sent" do
      url = ws_url(TestRawServer.start(self()))
      client = start_client(url: url, close_timeout: :timer.minutes(1))
      assert_receive {:connected, 1}

      assert :ok == Julep.send(client, :close)

      assert_receive {:raw_frame, :close}
      assert {:error, {:not_connected, :closing}} == Julep.send(client, {:text, "late"})

      # The close timer's own message, so the test does not wait the timer out.
      # "gives up on a close the server never answers" lets the real one fire.
      fire(client, :close)
      assert_receive {:disconnected, :close_timeout}
    end

    test "closes with a reason alone" do
      client = start_client(url: ws_url(TestRawServer.start(self())), close_timeout: 500)
      assert_receive {:connected, 1}

      assert :ok == Julep.send(client, {:close, "bye"})

      assert_receive {:raw_close, 1_000, "bye"}
    end

    test "closes with a code and an iodata reason" do
      client = start_client(url: ws_url(TestRawServer.start(self())), close_timeout: 500)
      assert_receive {:connected, 1}

      assert :ok == Julep.send(client, {:close, 1_001, ["go", ~c"ing"]})

      assert_receive {:raw_close, 1_001, "going"}
    end

    test "returns an error for a ping over 125 bytes and drops the connection" do
      client = start_client(url: ws_url(TestServer.start(self(), :idle)))
      assert_receive {:connected, 1}

      assert {:error, {:ws_error, :payload_too_large}} ==
               Julep.send(client, {:ping, String.duplicate("a", 126)})

      assert_receive {:disconnected, {:ws_error, :payload_too_large}}
      assert_receive {:connected, 2}
    end

    test "returns the failure of a write that blocks for longer than :send_timeout" do
      client = start_stalled_client()

      assert {:error, {:transport_error, :timeout}} == Julep.send(client, blocking_frames())
      assert_receive {:disconnected, {:transport_error, :timeout}}
    end

    test "raises in the caller for a malformed frame and leaves the client running" do
      client = start_client(url: ws_url(TestServer.start(self(), :echo)))
      assert_receive {:connected, 1}

      assert_raise FunctionClauseError, fn -> Julep.send(client, {:txt, "hello"}) end

      assert :ok == Julep.send(client, {:text, "still here"})
      assert_receive {:frame, :text, "still here"}
    end
  end

  describe "cast/2" do
    test "writes a frame without waiting" do
      client = start_client(url: ws_url(TestServer.start(self(), :echo)))
      assert_receive {:connected, 1}

      assert :ok == Julep.cast(client, {:text, "hello"})

      assert_receive {:frame, :text, "hello"}
    end

    test "disconnects when a write fails" do
      url = ws_url(TestServer.start(self(), :idle))
      client = start_client(url: url, on_disconnect: {:stop, :normal})
      assert_receive {:connected, 1}

      # Mint refuses to encode a ping over 125 bytes, which fails the write at
      # once. send/3 has the test of a write that blocks.
      assert :ok == Julep.cast(client, {:ping, String.duplicate("a", 126)})

      assert_receive {:disconnected, {:ws_error, :payload_too_large}}
    end

    test "drops the frame between attempts and leaves the client running" do
      url = ws_url(TestServer.free_port())
      client = start_client(url: url, backoff: fn _failures -> :timer.minutes(1) end)
      assert_receive {:disconnected, {:open_error, :econnrefused}}

      assert :ok == Julep.cast(client, {:text, "hello"})

      # The call is handled after the cast, so its answer shows the client
      # survived it.
      assert {:error, {:not_connected, :reconnecting}} == Julep.send(client, :ping)
    end
  end

  describe "proxies" do
    test "tunnels wss through an http proxy" do
      {origin, cacerts} = TestServer.start_tls(self(), :echo)
      proxy = proxy("http://127.0.0.1:#{TestProxy.start(self())}")

      client = start_client(url: wss_url(origin), proxy: proxy, tls_opts: [cacerts: cacerts])

      assert_receive {:proxy_connect, host_port, _headers}
      assert host_port == "localhost:#{origin}"
      assert_receive {:connected, 1}
      GenServer.cast(client, {:send, {:text, "through"}})
      assert_receive {:frame, :text, "through"}
    end

    test "tunnels through an https proxy verified apart from the origin" do
      {origin, origin_cacerts} = TestServer.start_tls(self(), :echo)
      {proxy_port, proxy_cacerts} = TestProxy.start_tls(self())
      proxy = proxy("https://localhost:#{proxy_port}", tls_opts: [cacerts: proxy_cacerts])

      start_client(url: wss_url(origin), proxy: proxy, tls_opts: [cacerts: origin_cacerts])

      assert_receive {:proxy_connect, _host_port, _headers}
      assert_receive {:connected, 1}
    end

    test "sends proxy credentials and prepared headers on the CONNECT request only" do
      {origin, cacerts} = TestServer.start_tls(self(), :idle)
      proxy = proxy("http://user:p%40ss@127.0.0.1:#{TestProxy.start(self())}")

      client =
        start_client(
          url: wss_url(origin),
          proxy: proxy,
          tls_opts: [cacerts: cacerts],
          connect_header: {"x-proxy-trace", "1"}
        )

      assert_receive {:connect_prepared_in, ^client}
      assert_receive {:proxy_connect, _host_port, connect_headers}
      # Hardcoded Base64 of "user:p@ss", so a mirrored encoding bug cannot pass.
      assert {"proxy-authorization", "Basic dXNlcjpwQHNz"} in connect_headers
      assert {"x-proxy-trace", "1"} in connect_headers
      assert_receive {:upgrade, _query, upgrade_headers}
      refute Map.has_key?(upgrade_headers, "proxy-authorization")
      refute Map.has_key?(upgrade_headers, "x-proxy-trace")
    end

    test "fails every attempt to proxy a ws:// URL without contacting the proxy" do
      start_client(
        url: ws_url(TestServer.free_port()),
        proxy: proxy("http://127.0.0.1:#{TestProxy.start(self())}"),
        on_disconnect: {:stop, :normal}
      )

      assert_receive {:disconnected, {:tunnel_error, :plaintext_not_supported}}
      refute_received {:proxy_connect, _host_port, _headers}
    end

    test "reports a refused CONNECT as tunnel_failed" do
      proxy = proxy("http://127.0.0.1:#{TestProxy.start(self(), {:reject, 407})}")

      start_client(
        url: wss_url(TestServer.free_port()),
        proxy: proxy,
        on_disconnect: {:stop, :normal}
      )

      assert_receive {:disconnected, {:tunnel_failed, 407}}
    end

    @tag :capture_log
    test "rejects an https proxy outside the trust store before CONNECT" do
      {proxy_port, _cacerts} = TestProxy.start_tls(self())

      start_client(
        url: wss_url(TestServer.free_port()),
        proxy: proxy("https://localhost:#{proxy_port}"),
        on_disconnect: {:stop, :normal}
      )

      assert_receive {:disconnected, {:open_error, {:tls_alert, _alert}}}
      refute_received {:proxy_connect, _host_port, _headers}
    end

    @tag :capture_log
    test "rejects an https proxy whose certificate names another host" do
      {proxy_port, cacerts} = TestProxy.start_tls(self())

      start_client(
        url: wss_url(TestServer.free_port()),
        proxy: proxy("https://127.0.0.1:#{proxy_port}", tls_opts: [cacerts: cacerts]),
        on_disconnect: {:stop, :normal}
      )

      assert_receive {:disconnected, {:open_error, {:tls_alert, _alert}}}
      refute_received {:proxy_connect, _host_port, _headers}
    end

    @tag :capture_log
    test "does not extend trust in the proxy to the origin" do
      {origin, _origin_cacerts} = TestServer.start_tls(self(), :idle)
      {proxy_port, proxy_cacerts} = TestProxy.start_tls(self())
      proxy = proxy("https://localhost:#{proxy_port}", tls_opts: [cacerts: proxy_cacerts])

      start_client(url: wss_url(origin), proxy: proxy, on_disconnect: {:stop, :normal})

      assert_receive {:proxy_connect, _host_port, _headers}
      assert_receive {:disconnected, {:open_error, {:tls_alert, _alert}}}
      refute_received {:upgrade, _query, _headers}
    end

    test "drops a malformed CONNECT header's value from the disconnect reason" do
      start_client(
        url: wss_url(TestServer.free_port()),
        proxy: proxy("http://127.0.0.1:#{TestProxy.start(self())}"),
        connect_header: {"proxy-authorization", "Basic secret\r\n"},
        on_disconnect: {:stop, :normal}
      )

      # Full equality proves the credential itself is gone.
      assert_receive {:disconnected, reason}
      assert reason == {:tunnel_error, {:invalid_header_value, "proxy-authorization"}}
    end

    test "sends keepalive pings through the tunnel" do
      {origin, cacerts} = TestServer.start_tls(self(), :idle)
      proxy = proxy("http://127.0.0.1:#{TestProxy.start(self())}")

      start_client(
        url: wss_url(origin),
        proxy: proxy,
        tls_opts: [cacerts: cacerts],
        keepalive: 10
      )

      assert_receive :server_pinged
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
      url = ws_url(TestServer.start(self(), :idle))
      attach([[:julep, :frame, :received]], url)
      client = start_client(url: url, keepalive: 10, idle_timeout: :timer.minutes(1))
      assert_receive {:connected, 1}

      # The client reports a pong and only then answers a call, so any pong
      # already reported was counted before the timer was read. Wait for the
      # next one.
      armed = :sys.get_state(client).timers.idle
      flush_received_pongs()

      assert_receive {:telemetry, [:julep, :frame, :received], _measurements, %{type: :pong}}
      assert :sys.get_state(client).timers.idle != armed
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
      url = ws_url(TestRawServer.start(self()))
      attach([[:julep, :frame, :received]], url)
      client = start_client(url: url, close_timeout: :timer.minutes(1))
      assert_receive {:raw_server, server}
      assert_receive {:connected, 1}
      GenServer.cast(client, {:send, :close})
      assert_receive {:raw_frame, :close}

      send(server, {:send, <<0x81, 4, "late">>})

      # The client reports the frame, would pass it to the handler, and only
      # then answers a call, so nothing about it can still be on its way.
      assert_receive {:telemetry, [:julep, :frame, :received], _measurements, %{type: :text}}
      assert :sys.get_state(client).phase == :closing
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

    test "handle_call can leave the reply to GenServer.reply/2" do
      client = start_client(url: ws_url(TestServer.start(self(), :idle)))
      assert_receive {:connected, 1}

      assert GenServer.call(client, {:reply_later, :later}) == :later
    end

    @tag :capture_log
    test "handle_call can reply and stop the client" do
      Process.flag(:trap_exit, true)
      client = start_client(url: ws_url(TestServer.start(self(), :idle)))
      assert_receive {:connected, 1}

      assert GenServer.call(client, {:stop, :done, :bye}) == :bye

      assert_receive {:terminated, :done}
      assert_receive {:EXIT, ^client, :done}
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

  describe "handle_upgrade/2" do
    test "receives the server's response, with the subprotocol it chose, before handle_connect/1" do
      url = ws_url(TestServer.start(self(), {:subprotocol, "v1"}))

      start_client(url: url, subprotocols: ["v2", "v1"])

      # Whichever of the two callbacks the client reported first.
      assert_receive {callback, response} when callback in [:upgraded, :connected]
      assert callback == :upgraded
      assert %Response{subprotocol: "v1"} = response
      assert {"sec-websocket-protocol", "v1"} in response.headers
    end

    test "receives no subprotocol when the server chooses none" do
      start_client(url: ws_url(TestServer.start(self(), :idle)), subprotocols: ["v2", "v1"])

      assert_receive {:upgraded, %Response{subprotocol: nil}}
    end

    test "runs again for every connection" do
      start_client(url: ws_url(TestServer.start(self(), :manual)))
      assert_receive {:upgraded, %Response{}}
      assert_receive {:server, server}

      send(server, :close)

      assert_receive {:connected, 2}
      assert_receive {:upgraded, %Response{}}
    end

    @tag :capture_log
    test "skips handle_connect/1 when it stops the client" do
      Process.flag(:trap_exit, true)
      url = ws_url(TestServer.start(self(), :idle))

      client = start_client(url: url, on_upgrade: {:stop, :refused})

      assert_receive {:EXIT, ^client, :refused}
      refute_received {:connected, _count}
    end
  end

  describe "stale messages" do
    test "ignores an idle timer that fired just before a frame armed it again" do
      url = ws_url(TestServer.start(self(), :manual))
      client = start_client(url: url, idle_timeout: :timer.minutes(1))
      assert_receive {:connected, 1}
      assert_receive {:server, server}
      fired = timer_message(client, :idle)

      send(server, {:push, {:text, "alive"}})
      assert_receive {:frame, :text, "alive"}
      send(client, fired)

      sync(client)
      refute_received {:info, ^fired}
      refute_received {:disconnected, _reason}
    end

    test "ignores an idle timer that fires while waiting for the server's close" do
      url = ws_url(TestRawServer.start(self()))
      opts = [idle_timeout: :timer.minutes(1), close_timeout: :timer.minutes(1)]
      client = start_client([url: url] ++ opts)
      assert_receive {:connected, 1}
      assert :ok == Julep.send(client, :close)

      fire(client, :idle)

      assert :sys.get_state(client).phase == :closing
      refute_received {:disconnected, _reason}
    end

    test "keeps late socket messages from handle_info/2" do
      client = start_client(url: ws_url(TestServer.start(self(), :idle)))
      assert_receive {:connected, 1}
      socket = make_ref()

      send(client, {:tcp, socket, "late"})
      send(client, {:ssl, socket, "late"})
      send(client, {:tcp_error, socket, :etimedout})
      send(client, {:tcp_closed, socket})
      send(client, {:ssl_closed, socket})

      sync(client)
      refute_received {:info, {_tag, ^socket, _data}}
      refute_received {:info, {_tag, ^socket}}
      refute_received {:disconnected, _reason}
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

    test "leave out the frames of a send/3 whose write failed" do
      log = crash_log(&Julep.send/2)

      assert log =~ "Last message: {:continue, {:disconnect,"
      refute log =~ "secret"
    end

    test "leave out the frames of a cast/2 whose write failed" do
      log = crash_log(&Julep.cast/2)

      assert log =~ "Last message: {:continue, {:disconnect,"
      refute log =~ "secret"
    end
  end

  describe "telemetry" do
    test "spans each connection attempt" do
      url = ws_url(TestServer.start(self(), :idle))
      attach([[:julep, :connect, :start], [:julep, :connect, :stop]], url)

      start_client(url: url)

      assert_receive {:telemetry, [:julep, :connect, :start], start,
                      %{module: TestClient, attempt: 1}}

      assert_receive {:telemetry, [:julep, :connect, :stop], stop, %{attempt: 1, result: :ok}}

      assert [:system_time] == Map.keys(start)
      assert [:duration] == Map.keys(stop)
      assert stop.duration >= 0
    end

    test "reports the subprotocol the server chose, or that it chose none" do
      chosen = ws_url(TestServer.start(self(), {:subprotocol, "v1"}))
      none = ws_url(TestServer.start(self(), :idle))
      attach([[:julep, :connect, :stop]], chosen)
      attach([[:julep, :connect, :stop]], none)

      start_client(url: chosen, subprotocols: ["v2", "v1"])
      start_client(url: none, subprotocols: ["v2", "v1"])

      assert_receive {:telemetry, _event, _stop, %{url: ^chosen, result: :ok, subprotocol: "v1"}}
      assert_receive {:telemetry, _event, _stop, %{url: ^none, result: :ok, subprotocol: nil}}
    end

    test "numbers consecutive failed attempts" do
      url = ws_url(TestServer.free_port())
      attach([[:julep, :connect, :start]], url)

      start_client(url: url)

      assert_receive {:telemetry, [:julep, :connect, :start], _measurements, %{attempt: 1}}
      assert_receive {:telemetry, [:julep, :connect, :start], _measurements, %{attempt: 2}}
    end

    test "numbers attempts from 1 again after a dropped connection" do
      url = ws_url(TestServer.start(self(), :manual))
      attach([[:julep, :connect, :start]], url)
      start_client(url: url)
      assert_receive {:telemetry, [:julep, :connect, :start], _measurements, %{attempt: 1}}
      assert_receive {:server, server}

      send(server, :close)

      assert_receive {:telemetry, [:julep, :connect, :start], _measurements, %{attempt: attempt}}
      assert attempt == 1
    end

    test "reports a failed attempt with its reason" do
      url = ws_url(TestServer.free_port())
      attach([[:julep, :connect, :stop]], url)

      start_client(url: url, on_disconnect: {:stop, :normal})

      assert_receive {:telemetry, [:julep, :connect, :stop], _measurements,
                      %{result: {:error, {:open_error, :econnrefused}}}}
    end

    test "reports a dropped connection with how long it lasted and what comes next" do
      url = ws_url(TestServer.start(self(), :manual))
      attach([[:julep, :disconnect]], url)
      start_client(url: url)
      assert_receive {:server, server}

      send(server, :close)

      assert_receive {:telemetry, [:julep, :disconnect], %{duration: duration},
                      %{reason: :remote_close, action: {:reconnect, 0}}}

      assert duration >= 0
    end

    test "reports frames by type and payload size" do
      url = ws_url(TestServer.start(self(), :echo))
      attach([[:julep, :frame, :sent], [:julep, :frame, :received]], url)
      client = start_client(url: url)
      assert_receive {:connected, 1}

      GenServer.cast(client, {:send, {:text, "hello"}})

      assert_receive {:telemetry, [:julep, :frame, :sent], %{size: 5}, %{type: :text}}
      assert_receive {:telemetry, [:julep, :frame, :received], %{size: 5}, %{type: :text}}
    end

    test "reports the URL without its query" do
      url = ws_url(TestServer.start(self(), :idle))
      attach([[:julep, :connect, :start]], url)

      start_client(url: url <> "?sig=secret")

      assert_receive {:telemetry, [:julep, :connect, :start], _measurements, %{url: ^url}}
    end
  end

  describe "connect/2" do
    test "returns the client once it is connected" do
      port = TestServer.start(self(), :echo)

      assert {:ok, client} = Julep.connect(TestClient, client_opts(url: ws_url(port)))

      on_exit(fn -> stop(client) end)
      GenServer.cast(client, {:send, {:text, "ready"}})
      assert_receive {:frame, :text, "ready"}
    end

    test "returns the first attempt's failure and stops normally, sparing the caller" do
      name = unique_name()
      url = ws_url(TestServer.free_port())

      # This test process is linked and not trapping exits, so stopping with the
      # handler's :boom would kill it.
      assert {:error, {:open_error, :econnrefused}} =
               Julep.connect(
                 TestClient,
                 client_opts(url: url, name: name, on_disconnect: {:stop, :boom})
               )

      assert_stopped(name)
    end

    test "returns the error when the client fails to start" do
      name = unique_name()
      url = ws_url(TestServer.start(self(), :idle))
      client = start_client(url: url, name: name)

      assert {:error, {:already_started, ^client}} =
               Julep.connect(TestClient, client_opts(url: url, name: name))
    end

    test "stops a client that asked to reconnect after its first attempt failed" do
      name = unique_name()
      url = ws_url(TestServer.free_port())

      assert {:error, {:open_error, :econnrefused}} =
               Julep.connect(TestClient, client_opts(url: url, name: name))

      assert_stopped(name)
    end

    test "does not start the first attempt until its caller is waiting" do
      url = ws_url(TestServer.free_port())
      opts = client_opts(url: url, backoff: fn _failures -> :timer.minutes(1) end)

      # Julep.connect/2 starts the client like this and asks at once. The two
      # steps are taken apart here, to show that a caller who is slow to ask
      # still gets the first attempt's own failure.
      {:ok, client} =
        GenServer.start_link(
          Julep.Server,
          {TestClient, opts[:arg], Plan.new(opts), Policy.new(opts), false}
        )

      on_exit(fn -> stop(client) end)
      assert :sys.get_state(client).phase == :initial

      assert {:error, {:open_error, :econnrefused}} =
               GenServer.call(client, {Julep.Server, :connect})
    end
  end

  describe "wait_until_connected/2" do
    test "returns :ok once connected" do
      client = start_client(url: ws_url(TestServer.start(self(), :idle)))

      assert :ok = Julep.wait_until_connected(client)
    end

    test "returns the failure of the attempt in flight" do
      # A listener that never accepts leaves the upgrade unanswered.
      {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(listener)
      opts = [connect_timeout: :timer.minutes(1), on_disconnect: {:stop, :normal}]
      client = start_client([url: ws_url(port)] ++ opts)

      # The call wait_until_connected/2 makes, then the connect timer's own
      # message. Both go from this process, so the client takes them in order.
      request = :gen_server.send_request(client, {Julep.Server, :await})
      fire(client, :connect)

      assert {:reply, {:error, :connect_timeout}} = :gen_server.receive_response(request, 1_000)
    end

    test "returns an error for a client that has exited" do
      client = start_client(url: ws_url(TestServer.start(self(), :idle)))
      stop(client)

      assert {:error, :noproc} = Julep.wait_until_connected(client)
    end

    test "answers at once between reconnect attempts" do
      client =
        start_client(
          url: ws_url(TestServer.free_port()),
          backoff: fn _failures -> :timer.minutes(1) end
        )

      assert_receive {:disconnected, {:open_error, :econnrefused}}

      assert {:error, {:not_connecting, :reconnecting}} = Julep.wait_until_connected(client)
    end
  end

  defp start_client(opts) do
    {:ok, client} = Julep.start_link(TestClient, client_opts(opts))
    on_exit(fn -> stop(client) end)
    client
  end

  # A client whose server has stopped reading, so a large enough write blocks.
  defp start_stalled_client do
    url = ws_url(TestRawServer.start(self()))
    client = start_client(url: url, send_timeout: 100, on_disconnect: {:stop, :normal})
    assert_receive {:raw_server, server}
    assert_receive {:connected, 1}
    send(server, :stall)
    client
  end

  # A write only waits once the socket's queue is full. The first frame is more
  # than the buffers on both sides hold, so it fills the queue and the second
  # one waits.
  defp blocking_frames,
    do: [{:binary, :binary.copy(<<0>>, 32 * 1024 * 1024)}, {:text, "blocked"}]

  defp client_opts(opts) do
    {client_opts, opts} =
      Keyword.split(opts, [:on_disconnect, :on_upgrade, :header, :connect_header])

    opts = Keyword.put_new(opts, :backoff, fn _failures -> 0 end)
    [arg: [test: self()] ++ client_opts] ++ opts
  end

  # The log of a client that stops with a crash report after the second of two
  # frames fails to write. Mint refuses to encode a ping over 125 bytes.
  defp crash_log(send) do
    Process.flag(:trap_exit, true)
    url = ws_url(TestServer.start(self(), :idle))

    capture_log(fn ->
      client = start_client(url: url, on_disconnect: {:stop, :gone})
      assert_receive {:connected, 1}

      send.(client, [{:text, "secret"}, {:ping, String.duplicate("a", 126)}])

      assert_receive {:EXIT, ^client, :gone}
    end)
  end

  # The message the client's timer delivers when it fires.
  defp timer_message(client, name) do
    ref = Map.fetch!(:sys.get_state(client).timers, name)
    {:timeout, ref, {Julep.Timers, name}}
  end

  defp fire(client, name), do: send(client, timer_message(client, name))

  defp unique_name, do: :"julep_test_#{System.unique_integer([:positive])}"

  # The client takes its messages in order and the test client echoes what it
  # does not know. Once this reference comes back, everything sent to the
  # client before it has been handled, and so has anything it sent the test.
  defp sync(client) do
    barrier = make_ref()
    send(client, barrier)
    assert_receive {:info, ^barrier}
  end

  defp flush_received_pongs do
    receive do
      {:telemetry, [:julep, :frame, :received], _measurements, %{type: :pong}} ->
        flush_received_pongs()
    after
      0 -> :ok
    end
  end

  # Handlers are global and tests run concurrently, so forward only the events
  # from this test's own server.
  defp attach(events, url) do
    id = make_ref()
    :ok = :telemetry.attach_many(id, events, &__MODULE__.forward_telemetry/4, {self(), url})
    on_exit(fn -> :telemetry.detach(id) end)
  end

  def forward_telemetry(event, measurements, %{url: url} = metadata, {test, url}),
    do: send(test, {:telemetry, event, measurements, metadata})

  def forward_telemetry(_event, _measurements, _metadata, _config), do: :ok

  # Monitoring a name nobody holds yields an immediate :noproc DOWN.
  defp assert_stopped(name) do
    ref = Process.monitor(name)
    assert_receive {:DOWN, ^ref, :process, _pid, _reason}
  end

  # A normal test exit leaves a linked client running, so stop it explicitly.
  defp stop(client) do
    GenServer.stop(client, :normal, 1_000)
  catch
    :exit, _reason -> :ok
  end

  defp proxy(url, opts \\ []) do
    {:ok, proxy} = Proxy.new(url, opts)
    proxy
  end

  defp ws_url(port), do: "ws://127.0.0.1:#{port}/ws"
  defp wss_url(port), do: "wss://localhost:#{port}/ws"
end
