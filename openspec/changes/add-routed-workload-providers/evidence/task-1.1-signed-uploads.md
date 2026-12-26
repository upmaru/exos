# Task 1.1, signed uploads only

Tracks [upmaru/exos#71](https://github.com/upmaru/exos/issues/71). Task 1.1 stays open: WebSockets, hijacks, response streaming and `forward_auth` are not covered here.

## What the check does

`checks.x86_64-linux.uploads` ([test](../../../../nix/tests/uploads.nix)) boots a NixOS VM with the Caddy that the locked nixpkgs packages, as a reverse proxy between two Unix sockets.

- **Sender.** The bytes are those Macus's exOS client wrote, [captured](../../../../nix/tests/uploads/capture.exs) at Macus commit `fad4f2c` with a throwaway key. Running Macus itself would need its whole server build in this repository. The capture keeps heads, trailers and the SHA-256 of each complete request. The replay rebuilds the bodies and stops if a digest differs.
- **Receiver.** It verifies the assertion and body signatures with OpenSSL, stages each body and commits only on a match. A commit is a file, so effects are counted.
- **Control.** Every case first runs without a proxy, where Macus's trailers must commit. A failure behind Caddy is then Caddy's, not the harness's.
- **Cases.** Empty, exactly 4 MiB, 4 MiB + 1 byte and unknown length (300,000 bytes and empty). Missing, changed, short and foreign signatures. A wrong length, a changed body byte, a connection lost halfway and a reply lost after the commit. Each invalid upload must have no effect and leave nothing staged. Each request must arrive at most once.
- **Candidate.** The same uploads with a fixed end record in the body instead of trailers. Macus does not send it: the replay builds it from the values Macus signed.

## Results

| | Packaged Caddy (CI) | Caddy 2.7.5 on a development Mac |
| --- | --- | --- |
| nixpkgs | `9aa1957a97793db1ac0df0b9f6a9d1da286a24f9`, whose Caddy is 2.11.7 | not from nixpkgs |
| Empty and 4 MiB inline | pending | one effect each |
| 4 MiB + 1 and unknown length, trailers | pending | no effect: 502, no trailer value arrives |
| 4 MiB + 1 and unknown length, end record | pending | one effect each |
| Every invalid upload | pending | no effect, nothing left staged |
| Reply lost after the commit | pending | one effect, one delivery, 502 to the sender |

The VM test has not run yet. The Mac run used the same script and proxy configuration.

**Why trailers fail**, from the source:

- Go's HTTP/1.1 server reads the whole trailer section from one buffer, usually 4 KiB, and otherwise fails with "suspiciously long trailer after chunked body". `exos-body-signature` alone is 4,412 characters.
- Caddy's `cloneRequest` copies the trailer map before the body is read. The names are known by then and the values are not, so even short values never reach the upstream. Caddy 2.11.7 still does this.

The test therefore expects trailers to fail behind Caddy, and fails itself if they ever arrive.

## Not covered

- The router module (task 2.3), admission, TLS, vsock and the Macus relay. A static proxy configuration stands in for the router.
- A provider. The receiver is a test program, and task 4.2 still has to stage and verify real uploads.
- Freshness and replay protection. The captured assertions are old, so the receiver checks their signature and request binding only.
- ARM64, where the appliance runs. The check runs on x86_64 with the same Caddy version.
