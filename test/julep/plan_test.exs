defmodule Julep.PlanTest do
  use ExUnit.Case, async: true

  alias Julep.Plan
  alias Julep.Proxy
  alias Julep.Request

  @timeout 1_000

  describe "new/1" do
    test "rejects a URL that is not ws:// or wss:// with a host" do
      assert_raise MatchError, fn -> Plan.new(url: "https://origin/ws") end
      assert_raise MatchError, fn -> Plan.new(url: "wss:///ws") end
    end

    test "keeps the URL out of the error so a signed query cannot leak" do
      error = assert_raise MatchError, fn -> Plan.new(url: "https://origin/?sig=secret") end

      refute Exception.message(error) =~ "secret"
    end
  end

  describe "dial/3 without a proxy" do
    test "dials a wss:// origin over TLS with the origin TLS options" do
      plan =
        Plan.new(url: "wss://origin/ws", tls_opts: [verify: :verify_none], send_timeout: 7_000)

      assert {:ok, {:https, "origin", 443, opts}} = Plan.dial(plan, @timeout, [])
      assert opts[:protocols] == [:http1]

      assert opts[:transport_opts] == [
               timeout: @timeout,
               send_timeout: 7_000,
               send_timeout_close: true,
               verify: :verify_none
             ]
    end

    test "dials a ws:// origin in plaintext without TLS options" do
      plan = Plan.new(url: "ws://origin/ws", tls_opts: [verify: :verify_none])

      assert {:ok, {:http, "origin", 80, opts}} = Plan.dial(plan, @timeout, [])
      refute Keyword.has_key?(opts[:transport_opts], :verify)
    end
  end

  describe "dial/3 through a proxy" do
    test "tunnels to the origin with the origin TLS options inside the tunnel" do
      plan =
        Plan.new(url: "wss://origin/ws", proxy: proxy(), tls_opts: [cacertfile: "origin.pem"])

      assert {:ok, {:https, "origin", 443, opts}} = Plan.dial(plan, @timeout, [])
      assert opts[:transport_opts][:cacertfile] == "origin.pem"

      assert {:http, "squid", 3128, proxy_opts} = opts[:proxy]
      assert proxy_opts[:tunnel_timeout] == @timeout
      assert proxy_opts[:transport_opts][:timeout] == @timeout
      refute Keyword.has_key?(proxy_opts[:transport_opts], :cacertfile)
    end

    test "dials an https proxy over TLS with the proxy's own TLS options" do
      proxy = proxy(scheme: :https, port: 8443, tls_opts: [cacertfile: "proxy.pem"])
      plan = Plan.new(url: "wss://origin/ws", proxy: proxy, tls_opts: [cacertfile: "origin.pem"])

      assert {:ok, {:https, "origin", 443, opts}} = Plan.dial(plan, @timeout, [])
      assert {:https, "squid", 8443, proxy_opts} = opts[:proxy]
      assert proxy_opts[:transport_opts][:cacertfile] == "proxy.pem"
      assert opts[:transport_opts][:cacertfile] == "origin.pem"
    end

    test "ignores TLS options on an http proxy" do
      plan = Plan.new(url: "wss://origin/ws", proxy: proxy(tls_opts: [cacertfile: "proxy.pem"]))

      assert {:ok, {_scheme, _host, _port, opts}} = Plan.dial(plan, @timeout, [])
      assert {:http, _host, _port, proxy_opts} = opts[:proxy]
      refute Keyword.has_key?(proxy_opts[:transport_opts], :cacertfile)
    end

    test "sends proxy credentials ahead of the client's CONNECT headers" do
      plan = Plan.new(url: "wss://origin/ws", proxy: proxy(auth: {"user", "p@ss"}))

      assert {:ok, {_scheme, _host, _port, opts}} = Plan.dial(plan, @timeout, [{"x-trace", "1"}])

      assert opts[:proxy_headers] == [
               {"proxy-authorization", "Basic " <> Base.encode64("user:p@ss")},
               {"x-trace", "1"}
             ]
    end
  end

  describe "dial/3 for a ws:// origin behind a proxy" do
    test "fails, since only wss:// origins can be tunnelled" do
      plan = Plan.new(url: "ws://origin/ws", proxy: proxy())

      assert {:error, {:tunnel_error, :plaintext_not_supported}} = Plan.dial(plan, @timeout, [])
    end
  end

  describe "upgrade/2" do
    test "targets the prepared path and query with the prepared headers" do
      plan = Plan.new(url: "wss://origin/ws")
      request = %Request{path: "/ws", query: "sig=abc", headers: [{"x-key", "k"}]}

      assert {:wss, "/ws?sig=abc", [{"x-key", "k"}]} = Plan.upgrade(plan, request)
    end

    test "requests every subprotocol in one header" do
      plan = Plan.new(url: "ws://origin/ws", subprotocols: ["v2.json", "v1.json"])

      assert {:ws, "/ws", [{"sec-websocket-protocol", "v2.json, v1.json"}]} =
               Plan.upgrade(plan, %Request{path: "/ws"})
    end
  end

  defp proxy(overrides \\ []),
    do: struct!(%Proxy{scheme: :http, host: "squid", port: 3128}, overrides)
end
