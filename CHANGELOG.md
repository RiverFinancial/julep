# Changelog

## Unreleased

Initial release.

  * `Julep`, a behaviour for WebSocket clients that reconnect, with keepalive,
    idle recycling and stricter frame checks than `Mint.WebSocket`.
  * `Julep.Relay`, a ready-made client that relays frames to another process.
  * `Julep.Proxy`, for tunnelling through HTTP and HTTPS proxies, including one
    named in the environment.
  * `Julep.Telemetry`, events for connection attempts, disconnects and frames.
