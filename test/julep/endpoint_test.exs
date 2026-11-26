defmodule Julep.EndpointTest do
  use ExUnit.Case, async: true

  alias Julep.Endpoint

  describe "new/1" do
    test "splits a URL into scheme, host, port, path and query" do
      assert {:ok,
              %Endpoint{
                scheme: :wss,
                host: "example.com",
                port: 8443,
                path: "/ws/v1",
                query: "token=abc"
              }} == Endpoint.new("wss://example.com:8443/ws/v1?token=abc")
    end

    test "defaults the port from the scheme" do
      assert {:ok, %Endpoint{scheme: :ws, port: 80}} = Endpoint.new("ws://example.com/ws")
      assert {:ok, %Endpoint{scheme: :wss, port: 443}} = Endpoint.new("wss://example.com/ws")
    end

    test "defaults the path to the root" do
      assert {:ok, %Endpoint{path: "/", query: nil}} = Endpoint.new("wss://example.com")
    end

    test "rejects a URL that is not ws:// or wss://" do
      assert :error == Endpoint.new("https://example.com/ws")
    end

    test "rejects a URL without a host" do
      assert :error == Endpoint.new("wss:///ws")
    end
  end
end
