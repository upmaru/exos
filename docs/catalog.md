# Gateway catalog

The private [gateway endpoint](gateway-access.md) exposes two discovery routes. Use a fresh admission and one-use delivery for each call. ExOS takes the gateway, principal, target and scopes from the verified assertion. Successful responses carry `Cache-Control: no-store`. Gateways serve MCP to agents.

For host and guest selection, see [Discover execution environments](environments.md).

## Negotiate versions

Send `GET /catalog` on the apex host with an empty signed body. Omit `api_version` for bootstrap. The response lists visible operations in ID order and separates execution API versions from operation contract versions. For example, the [test gateway](../test/exos/web/catalog_controller_test.exs) can see a package installation fixture.

```json
{
  "execution_api_versions": ["1"],
  "operations": [{"operation_id": "package.install", "contract_version": "2"}]
}
```

The release starts with an empty registry. Discovery requires all of the descriptor's permissions in the signed scopes and a current [host grant](capability-dispatch.md#scope-a-read-to-resources) covering those permissions and one complete resource binding for the exact gateway, principal, target, operation and version. A governed write needs a [project in which it is open](execution-intake.md#governed-writes) instead, from the baseline or, in the other modes, from a host entry that names no principal. A [governed operation](capability-dispatch.md#governed-operations) also has to be listed for the caller by the active [deployment policy](deployment-policy.md#at-admission). The response reveals no granted resource values. A [read of a provider](execution-intake.md#reads-of-a-provider) needs no host grant. It is listed if the caller signs its scopes and the policy allows it in at least one project without an approval. A [write of a provider](execution-intake.md#what-the-provider-gets) is listed like any other governed write. A caller without matching grants sees an empty list.

## Search for a contract

Send `POST /catalog/search` with `api_version` set to `"1"` in the assertion, one inline JSON body and its signed length and digest. Put search arguments in the body.

```json
{"nonce": "3q2-7wAAECAwQFBgcICQoL", "query": "install git", "limit": 5}
```

A dotted ExOS operation ID such as `package.install` requests an exact lookup. A hidden ID and an absent ID both return `{"results":[],"truncated":false}`. Other queries use Dex prefix search across the operation ID, description, usage and input fields. Only authorized operations contribute to ranking or truncation.

An ID without a dot belongs to a provider's operation and is searched like other text.

Each item in `results` contains the full [public contract](capability-dispatch.md#register-a-capability), including `usage`, `input_schema`, `result_schema`, `resource_fields`, effects, permissions and approval requirements. Use the returned contract version when constructing the call. The fixture requires a package name and a profile. The gateway must get the profile from trusted context or the caller. Discovery never runs a handler or grants authority. [Execution intake](execution-intake.md) rechecks permissions on every new call. For writes the host must [bind an independent approval](execution-intake.md#approved-writes).

- The only fields are `nonce` (required, [as for a submission](execution-intake.md#send-a-request)), `query` (required, at most 256 UTF-8 bytes) and `limit` (integer from 1 to 10, default 5). Free text needs 1–16 searchable terms. Invalid bodies return `400 invalid_search`.
- Both routes reject unsupported API versions and enrollment generations with `400 unsupported_execution_api`. Search requires a selected version. The signed deadline must still be live.
- Both responses are limited to the smaller of 65,536 bytes and the configured [output budget](capability-dispatch.md#configure-admission-limits). Search removes whole trailing results and sets `truncated` when more matched. Narrow the query to retrieve another contract. If even one leading match or the complete version manifest cannot fit, ExOS returns `413 limit_exceeded`.
- ExOS answers a search only after journaling the query and the returned operation IDs, sealed to the [reader key](gateway-access.md#provision-a-journal-reader-key). Without that key it returns `503 reader_key_unavailable`.
- ExOS fails closed with `503 catalog_unavailable` if it cannot verify the index or if registrations change during a lookup. Retry with a fresh assertion.

For a provider's operation, `result_schema` and `input_schema` are the provider's own. They can be nested and larger than those of core. `namespace_field` names the field of the input for the [namespace](provider-protocol.md#the-namespace), such as `project`, or is `null`. `resource_fields` has the same field or nothing. For an operation with a namespace `usage` says what happens without one, for [reads](execution-intake.md#reads-of-a-provider) and [writes](execution-intake.md#governed-writes). The answer never names the caller's projects or the provider.

## Index choice

Use **Tama Dex 0.3.0 with an in-memory SQLite FTS5 index** for live registrations. On the first request after a registry change, ExOS projects validated descriptors into a `tama-operations/2` document. Dex validates and atomically replaces the document. The current single document must fit Dex's 1,024-operation and 4 MiB limits. An empty registry clears the index. Restarting the index rebuilds it on demand.

The operations of providers have a document of their own for each target, because two targets can offer the same operation. It is replaced on the first request after a provider of the target became active, changed or went away. It holds only the ID, the description and the names of the input fields. The answer takes the contract from the active provider.

A private Dex scope per operation lets ExOS apply live grants before ranking, even when two operations share the same permissions. Only ExOS derives these scope tokens. Hyphenated IDs use a dotless internal key to satisfy the Dex grammar. The original ID remains searchable and is always returned to the gateway. Executable modules, grants and caller-specific results stay out of the index.

Run `mix run --no-start bench/catalog.exs` to repeat the [comparison](../bench/catalog.exs). The synthetic catalog covers eight operation families with 32 variants each, split evenly between visible and hidden operations. The benchmark warms validation, loads each fresh index, checks identical ordered results and times 20 passes of eight queries including an exact ID, usage text and a miss. These are local index timings on macOS ARM64 with Elixir 1.19.5 and OTP 27. They exclude HTTP, policy checks and response encoding.

| Dex storage | Load | Median lookup | p95 lookup |
| --- | ---: | ---: | ---: |
| In memory | 16.060 ms | 707 µs | 791 µs |
| SQLite file | 16.477 ms | 718 µs | 806 µs |

Both returned the same ordered IDs. The small measured difference leaves lifecycle as the deciding factor. Live registrations start empty on each boot, so an in-memory index avoids retaining withdrawn documents across restarts. Revisit file-backed storage for persistent provider cassettes and measure on the reference VM during qualification.
