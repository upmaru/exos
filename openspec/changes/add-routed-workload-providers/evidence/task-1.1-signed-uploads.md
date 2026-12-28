# Task 1.1, signed uploads only

Tracks [upmaru/exos#71](https://github.com/upmaru/exos/issues/71). Task 1.1 stays open: WebSockets, hijacks, response streaming and `forward_auth` are not covered here.

## The check now: Macus's own end records

The results further down decided for the end record, and Macus sends it since commit `033b6fa`. `checks.x86_64-linux.uploads` ([test](../../../../nix/tests/uploads.nix)) replays a new [capture](../../../../nix/tests/uploads/capture.exs) of that commit through the router module.

- **Nothing is built in place of Macus.** Each valid upload has the exact bytes and chunks Macus wrote, with its record in a chunk of its own. The replay stops if the SHA-256 of a request differs. Only the invalid cases change a captured request.
- **17 cases**, each first without a proxy and then through the router: 5 inline and 12 streamed, with the same expected results as in the table below. The ten cases with trailers are gone, because neither side uses them any more.
- **Macus sends such a body only for this capture.** Its client refuses it unless `streamed_bodies` is set.

[CI ran it](https://github.com/upmaru/exos/actions/runs/52250091425) on x86_64 at commit `3645f40` with **Caddy 2.11.7** from nixpkgs `9aa1957a97793db1ac0df0b9f6a9d1da286a24f9`. All 17 cases gave the expected result, both directly and through the router. Each request arrived once, and only the valid uploads were committed.

## What the first check did

`checks.x86_64-linux.uploads` boots a NixOS VM with the Caddy that the locked nixpkgs packages, as a reverse proxy between two Unix sockets. The results below are from a static configuration. See [the router module](#results) for the later run.

- **Sender.** The bytes are those Macus's exOS client wrote, captured at Macus commit `fad4f2c` with a throwaway key. Running Macus itself would need its whole server build in this repository. The capture keeps heads, trailers and the SHA-256 of each complete request. The replay rebuilds the bodies and stops if a digest differs.
- **Receiver.** It verifies the assertion and body signatures with OpenSSL, stages each body and commits only on a match. A commit is a file, so effects are counted.
- **Control.** Every case first runs without a proxy, where Macus's trailers must commit. A failure behind Caddy is then Caddy's, not the harness's.
- **Cases.** Empty, exactly 4 MiB, 4 MiB + 1 byte and unknown length (300,000 bytes and empty). Missing, changed, short and foreign signatures. A wrong length, a changed body byte, a connection lost halfway, one lost after a complete record but before the last chunk, and a reply lost after the commit. Each invalid upload must have no effect and leave nothing staged. Each request must arrive exactly once, with the expected refusal and status.
- **Candidate.** The same uploads with a fixed end record in the body instead of trailers. Macus does not send it: the replay builds it from the values Macus signed.

## Results

[CI ran the check](https://github.com/upmaru/exos/actions/runs/52020810863/job/160844491685) on x86_64 at commit `8029678`: **Caddy 2.11.7** from nixpkgs `9aa1957a97793db1ac0df0b9f6a9d1da286a24f9`. All 27 cases gave the expected result, both directly and through Caddy.

| Through Caddy | Status | Deliveries | Committed |
| --- | --- | --- | --- |
| Inline: empty, 4 MiB | 200 | 1 | 1 |
| Inline: changed byte | 403 | 1 | 0 |
| Inline: interrupted | none | 1 | 0 |
| Inline: reply lost after the commit | 502 | 1 | 1 |
| **Trailers: 4 MiB + 1, unknown length, unknown length and empty** | **502** | 1 | **0** |
| Trailers: none, or no signature | 403 | 1 | 0 |
| Trailers: changed byte, wrong length, another assertion's signature | 502 | 1 | 0 |
| Trailers: interrupted | none | 1 | 0 |
| Trailers: reply to be lost | 502 | 1 | 0, so there was no reply to lose |
| **End record: 4 MiB + 1, unknown length, unknown length and empty** | **200** | 1 | **1** |
| End record: none, cut short, changed byte, wrong length, another assertion's signature, bytes after it | 403 | 1 | 0 |
| End record: interrupted halfway, or before the last chunk | none | 1 | 0 |
| End record: reply lost after the commit | 502 | 1 | 1 |

- **No trailer value reached the receiver** in any case through Caddy, only the announced names. That includes the upload without a signature, whose two short trailers are far below any size limit.
- **Without Caddy** the same three trailer uploads returned 200 and were committed once each.
- **No case left staged bytes** or was delivered twice.
- **A `502` does not mean that nothing happened.** After a lost reply Caddy answers 502 although the upload was committed.

The same script and proxy configuration gave the same results with Caddy 2.7.5 on a development Mac.

**Why trailers fail**, from the source:

- Go's HTTP/1.1 server reads the whole trailer section from one buffer, usually 4 KiB, and otherwise fails with "suspiciously long trailer after chunked body". `exos-body-signature` alone is 4,412 characters.
- Caddy's `cloneRequest` copies the trailer map before the body is read. The names are known by then and the values are not, so even short values never reach the upstream. Caddy 2.11.7 still does this.

**Through the router module.** Since task 2.3 the check runs through `services.exos.router` instead of a static proxy configuration, with a program that admits everything in place of core. [CI ran it](https://github.com/upmaru/exos/actions/runs/52071244742) with Caddy 2.11.7: the same 27 cases gave the same results. The router's own `502` is now a typed `outcome_unknown`.

While it still sent trailers, the test expected them to fail behind Caddy.

## Not covered

- Admission, TLS, vsock and the Macus relay. Core refuses streamed bodies by default, so the check replaces it.
- A provider. The receiver is a test program, and task 4.2 still has to stage and verify real uploads.
- Freshness and replay protection. The captured assertions are old, so the receiver checks their signature and request binding only.
- ARM64, where the appliance runs. The check runs on x86_64 with the same Caddy version.
