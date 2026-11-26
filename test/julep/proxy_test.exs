defmodule Julep.ProxyTest do
  use ExUnit.Case, async: true

  alias Julep.Proxy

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

  test "leaves credentials out of inspect output" do
    {:ok, proxy} = Proxy.new("http://user:secret@proxy:3128")

    refute inspect(proxy) =~ "secret"
  end
end
