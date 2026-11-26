defmodule Julep.EndpointTest do
  use ExUnit.Case, async: true

  alias Julep.Endpoint

  describe "new/1" do
    test "splits a URL into scheme, host, port, path and query" do
      assert %Endpoint{
               scheme: :wss,
               host: "example.com",
               port: 8443,
               path: "/ws/v1",
               query: "token=abc"
             } == Endpoint.new("wss://example.com:8443/ws/v1?token=abc")
    end

    test "defaults the port from the scheme" do
      assert %Endpoint{scheme: :ws, port: 80} = Endpoint.new("ws://example.com/ws")
      assert %Endpoint{scheme: :wss, port: 443} = Endpoint.new("wss://example.com/ws")
    end

    test "defaults the path to the root" do
      assert %Endpoint{path: "/", query: nil} = Endpoint.new("wss://example.com")
    end

    test "rejects a URL that is not ws:// or wss://" do
      assert_raise ArgumentError, ~r/got a "https" URL/, fn ->
        Endpoint.new("https://example.com/ws")
      end
    end

    test "rejects a URL without a host" do
      assert_raise ArgumentError, fn -> Endpoint.new("wss:///ws") end
    end

    test "keeps the URL out of the error so a signed query cannot leak" do
      error =
        assert_raise ArgumentError, fn -> Endpoint.new("https://example.com/?sig=secret") end

      refute Exception.message(error) =~ "secret"
    end
  end
end
