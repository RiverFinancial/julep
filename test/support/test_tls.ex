defmodule Julep.TestTLS do
  @moduledoc false
  # Throwaway certificate chains for TLS tests: one for origins and a separate
  # one for proxies, so a test can show that trusting one does not trust the
  # other. Generated once per run in test_helper.exs, so no private key lives in
  # the repo.

  require Record

  Record.defrecordp(
    :extension,
    :Extension,
    Record.extract(:Extension, from_lib: "public_key/include/public_key.hrl")
  )

  @type chain :: {server_opts :: keyword(), cacerts :: [:public_key.der_encoded()]}

  @spec generate!() :: :ok
  def generate! do
    :persistent_term.put({__MODULE__, :origin}, chain())
    :persistent_term.put({__MODULE__, :proxy}, chain())
  end

  @spec origin() :: chain()
  def origin, do: :persistent_term.get({__MODULE__, :origin})

  @spec proxy() :: chain()
  def proxy, do: :persistent_term.get({__MODULE__, :proxy})

  # SHA-256 because TLS 1.3 rejects the SHA-1 signatures pkix_test_data defaults
  # to, and a localhost SAN so verify_peer works on any machine.
  defp chain do
    san = extension(extnID: {2, 5, 29, 17}, critical: false, extnValue: [dNSName: ~c"localhost"])
    cert_opts = [digest: :sha256, key: {:namedCurve, :secp256r1}]
    chain = %{root: cert_opts, intermediates: [], peer: [{:extensions, [san]} | cert_opts]}

    %{server_config: server, client_config: client} =
      :public_key.pkix_test_data(%{server_chain: chain, client_chain: chain})

    {server, Keyword.fetch!(client, :cacerts)}
  end
end
