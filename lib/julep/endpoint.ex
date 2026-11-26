defmodule Julep.Endpoint do
  @moduledoc false

  @type t :: %__MODULE__{
          scheme: :ws | :wss,
          host: String.t(),
          port: :inet.port_number(),
          path: String.t(),
          query: String.t() | nil
        }

  @enforce_keys [:scheme, :host, :port, :path]
  defstruct [:scheme, :host, :port, :path, :query]

  @spec new(String.t()) :: t()
  def new(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host} = uri
      when scheme in ["ws", "wss"] and host not in [nil, ""] ->
        %__MODULE__{
          scheme: if(scheme == "wss", do: :wss, else: :ws),
          host: host,
          port: uri.port,
          path: uri.path || "/",
          query: uri.query
        }

      # The URL itself stays out of the message: a signed query carries credentials.
      %URI{scheme: scheme} ->
        raise ArgumentError,
              "expected a ws:// or wss:// URL with a host, got a #{inspect(scheme)} URL"
    end
  end

  # For logs and telemetry, where a signed query must not appear.
  @spec url_without_query(t()) :: String.t()
  def url_without_query(%__MODULE__{} = endpoint) do
    URI.to_string(%URI{
      scheme: Atom.to_string(endpoint.scheme),
      host: endpoint.host,
      port: endpoint.port,
      path: endpoint.path
    })
  end
end
