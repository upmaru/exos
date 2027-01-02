# Task 1.3: one listener for the provider protocol and raw upgrades

**Result: the one-listener design works.** One Cowboy listener on a Unix socket serves the provider protocol, Incus SFTP upgrades and Docker attach hijacks at the same time.

This is **fixture evidence**. The Incus and Docker backends are sockets that the test plays. No real Incus, Docker, router or client took part.

## What the test does

[`listener_qualification_test.exs`](../../../../providers/kit/test/listener_qualification_test.exs) starts the provider kit's own `ExOS.Kit.Listener`, not a listener made for the test, on a socket in a temporary directory. It mounts the handlers that the libraries ship:

- `/provider/...` goes to the kit's Plug router;
- every other path goes to `Opsmaru.Incus.Gateway.CowboyHandler`, whose fallback is `Opsmaru.Containers.Docker.CowboyHandler`.

Both handlers are mounted together only to test them on one listener. The Incus and Docker gateways stay separate providers.

| Case | Incus SFTP | Docker attach |
| --- | --- | --- |
| Client bytes sent together with the request head reach the backend | passed | passed |
| Backend bytes sent together with the 101 reach the client | passed | passed |
| `GET /provider/health` answers 200 on the same listener during the relay, and after it | passed | passed |
| 512 KiB of every byte value each way at the same time, compared byte for byte | passed | passed |
| The client ends its input: the backend sees the end, and its later output still arrives | passed | passed |
| The backend ends its output: the client sees the end, and its later input still arrives | passed | passed |

Versions in the kit's `mix.lock` at the time: Cowboy 2.21.0, Plug.Cowboy 2.9.0, Ranch 2.4.0, `opsmaru_incus` 0.2.12, `opsmaru_containers` 0.5.4. The test passes with `opsmaru_incus` 0.2.15 too.

## What makes half-close work

The Docker library keeps the write side open only when the listener's transport is `:ranch_tcp`. The kit checks the peer's user ID in a Ranch protocol in front of Cowboy, so the transport stays `:ranch_tcp`. A listener that wraps the transport would have to be qualified again.

## A limit

A client that ends its input **before the 101 and without having sent any bytes after the request** is disconnected, and the backend is not contacted. Cowboy takes the end of an idle connection as the client leaving. With bytes after the request, the same early end was relayed. Both were observed by hand with both handlers and are not in the test, because the result depends on timing. This comes from Cowboy's HTTP connection, not from sharing the listener.

## Not covered

- A real Incus, a real Docker engine, their command-line clients, and the Caddy router in front (task 1.1).
- Incus NBD and WebSocket routes, Docker exec, BuildKit sessions and WebSocket attach through this listener.
- Many streams at once, slow readers and throughput.
