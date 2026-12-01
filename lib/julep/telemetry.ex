defmodule Julep.Telemetry do
  @moduledoc """
  Telemetry events emitted by Julep clients.

  Every event's metadata includes `:module`, the client module, and `:url`, the
  URL the client connects to without its query, since a query can carry a
  signature. No event carries a frame's payload.

  Durations are in native time units; convert them with
  `System.convert_time_unit/3`.

  ## Connection attempts

    * `[:julep, :connect, :start]` - a connection attempt begins.
      * Measurements: `:system_time`.
      * Metadata: `:attempt`, the attempt number since the last successful
        connection, starting at 1.

    * `[:julep, :connect, :stop]` - the attempt ends.
      * Measurements: `:duration`.
      * Metadata: `:attempt`, and `:result`, which is `:ok` or
        `{:error, reason}` with a `t:Julep.disconnect_reason/0`. When the
        result is `:ok`, also `:subprotocol`, the subprotocol the server
        chose, or `nil` if it chose none.

  ## Disconnects

    * `[:julep, :disconnect]` - an established connection ends.
      * Measurements: `:duration`, how long it was connected.
      * Metadata: `:reason`, a `t:Julep.disconnect_reason/0`, and `:action`,
        which is `{:reconnect, delay}` or `:stop`.

  ## Frames

    * `[:julep, :frame, :received]` and `[:julep, :frame, :sent]` - a frame
      arrives or is written, control frames included.
      * Measurements: `:size`, the payload's length in bytes.
      * Metadata: `:type`, such as `:text`, `:binary`, `:ping` or `:close`.
  """

  @doc false
  @spec emit_connect_start_event(map(), pos_integer()) :: integer()
  def emit_connect_start_event(metadata, attempt) do
    now = System.monotonic_time()

    :telemetry.execute(
      [:julep, :connect, :start],
      %{system_time: System.system_time()},
      Map.put(metadata, :attempt, attempt)
    )

    now
  end

  @doc false
  @spec emit_connect_stop_event(
          map(),
          integer(),
          pos_integer(),
          {:ok, subprotocol :: String.t() | nil} | {:error, term()}
        ) :: integer()
  def emit_connect_stop_event(metadata, started, attempt, result) do
    now = System.monotonic_time()
    metadata = metadata |> Map.put(:attempt, attempt) |> Map.merge(outcome(result))

    :telemetry.execute([:julep, :connect, :stop], %{duration: now - started}, metadata)

    now
  end

  defp outcome({:ok, subprotocol}), do: %{result: :ok, subprotocol: subprotocol}
  defp outcome({:error, _reason} = result), do: %{result: result}

  @doc false
  @spec emit_disconnect_event(map(), integer(), term(), {:reconnect, non_neg_integer()} | :stop) ::
          :ok
  def emit_disconnect_event(metadata, connected, reason, action) do
    :telemetry.execute(
      [:julep, :disconnect],
      %{duration: System.monotonic_time() - connected},
      Map.merge(metadata, %{reason: reason, action: action})
    )
  end

  @doc false
  @spec emit_frame_event(:sent | :received, map(), term()) :: :ok
  def emit_frame_event(direction, metadata, frame) do
    {type, size} = describe(frame)
    :telemetry.execute([:julep, :frame, direction], %{size: size}, Map.put(metadata, :type, type))
  end

  defp describe(type) when is_atom(type), do: {type, 0}
  defp describe({:close, _code, reason}), do: {:close, IO.iodata_length(reason)}
  defp describe({type, payload}), do: {type, IO.iodata_length(payload)}
end
