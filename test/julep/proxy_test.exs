defmodule Julep.ProxyTest do
  use ExUnit.Case, async: true

  alias Julep.Proxy

  @wss "wss://example.com/ws"
  @ws "ws://example.com/ws"

  describe "new/2" do
    test "builds an http proxy" do
      assert {:ok, %Proxy{scheme: :http, host: "proxy.internal", port: 3128, auth: nil}} =
               Proxy.new("http://proxy.internal:3128")
    end

    test "keeps TLS options for an https proxy" do
      assert {:ok, %Proxy{scheme: :https, port: 8443, tls_opts: [cacertfile: "proxy.pem"]}} =
               Proxy.new("https://proxy.internal:8443", tls_opts: [cacertfile: "proxy.pem"])
    end

    test "decodes percent-encoded credentials" do
      assert {:ok, %Proxy{auth: {"user", "p@ss"}}} = Proxy.new("http://user:p%40ss@proxy:3128")
    end

    test "keeps an encoded colon inside the password" do
      assert {:ok, %Proxy{auth: {"user", "a:b"}}} = Proxy.new("http://user:a%3Ab@proxy:3128")
    end

    test "accepts a username without a password" do
      assert {:ok, %Proxy{auth: {"user", ""}}} = Proxy.new("http://user@proxy:3128")
    end

    test "rejects a URL without an http or https scheme" do
      assert :error = Proxy.new("proxy:3128")
      assert :error = Proxy.new("socks5://proxy:1080")
    end

    test "rejects a URL without a host" do
      assert :error = Proxy.new("http://")
    end
  end

  describe "resolve/2" do
    test "prefers https_proxy for a wss:// URL, lowercase before uppercase" do
      env = %{
        "https_proxy" => "http://lower:1",
        "HTTPS_PROXY" => "http://upper:2",
        "http_proxy" => "http://plain:3"
      }

      assert {:ok, %Proxy{host: "lower", port: 1}} = Proxy.resolve(@wss, env: env)
    end

    test "falls back to the uppercase variable" do
      env = %{"HTTPS_PROXY" => "http://upper:2"}

      assert {:ok, %Proxy{host: "upper"}} = Proxy.resolve(@wss, env: env)
    end

    test "falls through to http_proxy, then all_proxy, for a wss:// URL" do
      env = %{"http_proxy" => "http://plain:3", "all_proxy" => "http://all:4"}

      assert {:ok, %Proxy{host: "plain"}} = Proxy.resolve(@wss, env: env)
      assert {:ok, %Proxy{host: "all"}} = Proxy.resolve(@wss, env: Map.delete(env, "http_proxy"))
    end

    test "does not use https_proxy for a ws:// URL" do
      env = %{"https_proxy" => "http://secure:1", "all_proxy" => "http://all:4"}

      assert {:ok, %Proxy{host: "all"}} = Proxy.resolve(@ws, env: env)
      assert :none == Proxy.resolve(@ws, env: Map.delete(env, "all_proxy"))
    end

    test "names the proxy for a ws:// URL instead of bypassing it" do
      assert {:ok, %Proxy{host: "plain"}} =
               Proxy.resolve(@ws, env: %{"http_proxy" => "http://plain:3"})
    end

    test "resolves to :none when no variable is set" do
      assert :none == Proxy.resolve(@wss, env: %{})
    end

    test "treats an empty variable as unset" do
      env = %{"https_proxy" => "", "HTTPS_PROXY" => "http://upper:2"}

      assert {:ok, %Proxy{host: "upper"}} = Proxy.resolve(@wss, env: env)
      assert :none == Proxy.resolve(@wss, env: %{"https_proxy" => ""})
    end

    test "returns :error for a proxy URL it cannot use" do
      assert :error == Proxy.resolve(@wss, env: %{"https_proxy" => "proxy:3128"})
      assert :error == Proxy.resolve(@wss, env: %{"all_proxy" => "socks5://proxy:1080"})
    end

    test "decodes credentials and passes TLS options to the resolved proxy" do
      env = %{"https_proxy" => "https://user:p%40ss@proxy:8443"}

      assert {:ok,
              %Proxy{scheme: :https, auth: {"user", "p@ss"}, tls_opts: [verify: :verify_peer]}} =
               Proxy.resolve(@wss, env: env, tls_opts: [verify: :verify_peer])
    end

    test "rejects an unknown option" do
      assert_raise ArgumentError, fn -> Proxy.resolve(@wss, environment: %{}) end
    end
  end

  describe "resolve!/2" do
    test "returns the proxy that applies" do
      env = %{"https_proxy" => "https://proxy:8443"}

      assert %Proxy{scheme: :https, host: "proxy", tls_opts: [verify: :verify_peer]} =
               Proxy.resolve!(@wss, env: env, tls_opts: [verify: :verify_peer])
    end

    test "returns nil when the URL should be reached directly" do
      assert nil == Proxy.resolve!(@wss, env: %{})

      assert nil ==
               Proxy.resolve!(@wss,
                 env: %{"https_proxy" => "http://proxy:3128", "no_proxy" => "*"}
               )
    end

    test "raises for a proxy URL it cannot use, without printing it" do
      env = %{"https_proxy" => "socks5://user:secret@proxy:1080"}

      error = assert_raise CaseClauseError, fn -> Proxy.resolve!(@wss, env: env) end

      refute Exception.message(error) =~ "secret"
    end
  end

  describe "resolve/2 with no_proxy" do
    test "bypasses every host for *" do
      assert :none == resolve(@wss, "*")
      assert :none == resolve(@wss, "internal, *")
    end

    test "bypasses an exact host" do
      assert :none == resolve("wss://example.com/ws", "example.com")
    end

    test "bypasses subdomains for bare, dotted and wildcard entries" do
      for entry <- ["example.com", ".example.com", "*.example.com"] do
        assert :none == resolve("wss://feed.example.com/ws", entry)
      end
    end

    test "does not bypass a host that only ends with the entry's letters" do
      assert {:ok, %Proxy{}} = resolve("wss://notexample.com/ws", "example.com")
    end

    test "matches an entry with a port on that port only" do
      assert :none == resolve("wss://example.com:8443/ws", "example.com:8443")
      assert {:ok, %Proxy{}} = resolve("wss://example.com/ws", "example.com:8443")
    end

    test "ignores case and the whitespace around entries" do
      assert :none == resolve("wss://Feed.Example.com/ws", "internal , EXAMPLE.COM ")
    end

    test "still proxies a host that is not listed" do
      assert {:ok, %Proxy{}} = resolve("wss://example.com/ws", "internal,other.test")
    end

    test "ignores blank and dot-only entries" do
      assert {:ok, %Proxy{}} = resolve("wss://example.com./ws", " , ., *.")
    end

    test "matches an IPv4 address exactly" do
      assert :none == resolve("wss://10.1.2.3/ws", "10.1.2.3")
      assert {:ok, %Proxy{}} = resolve("wss://10.1.2.30/ws", "10.1.2.3")
    end

    test "matches an IPv6 address however it is written" do
      for entry <- ["::1", "[::1]", "0:0:0:0:0:0:0:1"] do
        assert :none == resolve("wss://[::1]:8443/ws", entry)
      end

      assert :none == resolve("wss://[FE80::1]/ws", "fe80:0::1")
      assert {:ok, %Proxy{}} = resolve("wss://[::2]/ws", "::1")
    end

    test "matches a bracketed IPv6 entry with a port on that port only" do
      assert :none == resolve("wss://[::1]:8443/ws", "[::1]:8443")
      assert {:ok, %Proxy{}} = resolve("wss://[::1]/ws", "[::1]:8443")
    end

    test "copes with a bracketed entry that is never closed" do
      assert :none == resolve("wss://[::1]/ws", "[::1")
      assert :none == resolve("wss://example.com/ws", "[::1,example.com")
      assert {:ok, %Proxy{}} = resolve("wss://[::2]/ws", "[::1")
    end

    test "matches an address inside an IPv4 range" do
      assert :none == resolve("wss://10.1.2.3/ws", "10.0.0.0/8")
      assert :none == resolve("wss://192.168.1.255/ws", "192.168.1.0/24")
      assert {:ok, %Proxy{}} = resolve("wss://192.168.2.1/ws", "192.168.1.0/24")
      assert {:ok, %Proxy{}} = resolve("wss://11.0.0.1/ws", "10.0.0.0/8")
    end

    test "splits a range inside a byte" do
      assert :none == resolve("wss://172.31.255.1/ws", "172.16.0.0/12")
      assert {:ok, %Proxy{}} = resolve("wss://172.32.0.1/ws", "172.16.0.0/12")
    end

    test "matches an address inside an IPv6 range" do
      assert :none == resolve("wss://[fd12:3456::1]/ws", "fd00::/8")
      assert {:ok, %Proxy{}} = resolve("wss://[fe80::1]/ws", "fd00::/8")
    end

    test "matches every address of one family for a zero-length prefix" do
      assert :none == resolve("wss://203.0.113.9/ws", "0.0.0.0/0")
      assert {:ok, %Proxy{}} = resolve("wss://[::1]/ws", "0.0.0.0/0")
    end

    test "does not resolve a name to check it against a range" do
      assert {:ok, %Proxy{}} = resolve("wss://localhost/ws", "127.0.0.0/8")
    end

    test "ignores a range with an invalid prefix" do
      for entry <- ["10.0.0.0/33", "10.0.0.0/x", "10.0.0.0/", "fd00::/129"] do
        assert {:ok, %Proxy{}} = resolve("wss://10.0.0.0/ws", entry)
      end
    end

    test "copes with a host that is not ASCII" do
      assert {:ok, %Proxy{}} = resolve("wss://bücher.example/ws", "example.com")
    end
  end

  test "leaves credentials out of inspect output" do
    {:ok, proxy} = Proxy.new("http://user:secret@proxy:3128")

    refute inspect(proxy) =~ "secret"
  end

  defp resolve(url, no_proxy),
    do: Proxy.resolve(url, env: %{"https_proxy" => "http://proxy:3128", "no_proxy" => no_proxy})
end
