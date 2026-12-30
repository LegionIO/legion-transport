# Legion::Transport

Legion::Transport is the Ruby gem responsible for connecting LegionIO to its FIFO queue system (RabbitMQ over AMQP 0.9.1). It provides thread-safe connection management, exchange/queue abstractions, message publishing with optional encryption, and consumer wrappers.

**Version**: 1.4.32

## Features

- Thread-safe connection management using `concurrent-ruby`
- AMQP 0.9.1 client via `bunny`
- Topic-based exchange routing with priority queue support
- Optional message encryption via `legion-crypt`
- Dynamic credential retrieval from HashiCorp Vault
- Auto-recovery on connection loss (configurable attempts, 5s shutdown timeout)
- Dead letter exchange support
- Reliable publish with publisher confirms, mandatory routing, and structured result reporting
- Spool buffer for disk-backed message persistence when RabbitMQ is unavailable
- `InProcess` adapter for lite mode (`LEGION_MODE=lite`): no RabbitMQ required, uses in-memory pub/sub
- `Helper` mixin for LEX extensions: `transport_path`, `transport_class`, `messages`, `queues`, `exchanges`

## Supported Ruby Versions

- Ruby >= 3.4

## Installation

```bash
gem install legion-transport
```

Or add to your Gemfile:

```ruby
gem 'legion-transport'
```

## Usage

Keyword-based recovery, spooling, and tenant-migration APIs accept unrelated keyword context without rejecting the call; named option splats still consume or forward their options. Existing positional constructor and message-publish interfaces remain supported.

### Basic Connection

```ruby
require 'legion/transport'

Legion::Transport::Connection.setup
Legion::Transport::Connection.channel  # => Bunny::Channel
Legion::Transport::Connection.session  # => Bunny::Session
```

### Dedicated Sessions

`Connection.create_dedicated_session` creates a separate AMQP connection independent of the shared main session. Useful for consumers that need their own connection (e.g., a dedicated log channel or a build pipeline connection). In lite mode it returns the shared `InProcess::Session` (in-process transport is process-global; true session isolation is not available in lite mode).

```ruby
session = Legion::Transport::Connection.create_dedicated_session(name: 'my-log-session')
channel = session.create_channel
# use channel independently of the main transport session
```

### Publishing a Message

```ruby
Legion::Transport::Messages::Task.new(
  function: 'my_function',
  queue: 'my_extension',
  routing_key: 'my_extension.my_function',
  task_id: SecureRandom.uuid
).publish
```

### Reliable Publish

Pass reliability options to `#publish` to get structured feedback on message delivery:

```ruby
msg = Legion::Transport::Messages::Task.new(
  function: 'process_order',
  routing_key: 'orders.process',
  correlation_id: SecureRandom.uuid
)

result = msg.publish(
  mandatory: true,              # broker returns message if unroutable
  publisher_confirm: true,      # wait for broker acknowledgment
  publish_confirm_timeout_ms: 500, # confirm wait timeout
  spool: false                  # disable disk spool on failure (fail fast)
)

result[:status]   # => :accepted, :unroutable, :nacked, :confirm_timeout, :spooled, or :failed
result[:accepted] # => true/false
```

Options merge with the message's defaults — you can override `routing_key:` or `persistent:` per-publish without constructing a new message.

Mandatory publishing waits for publisher confirmation before reporting routed acceptance. Confirm waits use Bunny's zero-argument API and retire a timed-out channel so late acknowledgments cannot contaminate the next send. A timeout is an unknown delivery outcome, not proof that the broker rejected the message.

#### Task pipeline publication

Task producers and durable outbox relays can opt into `publish!` when they need explicit acceptance. The existing `publish(options = nil)` API remains available; existing callers do not automatically acquire strict publication policy:

```ruby
message = Legion::Transport::Messages::Task.new(
  function: 'process_order', routing_key: 'orders.process',
  task_id: 42, parent_id: 7, master_id: 1,
  principal_id: 'order-service', principal_type: 'service',
  args: { order_id: 123 }
)

begin
  result = message.publish!(spool: false)
  # result[:accepted] == true and result[:status] == :accepted
rescue Legion::Transport::PublishRejected => error
  # error.result has the original :status, :accepted, destination and error details.
  # Let the consumer's existing failure handling retry; do not acknowledge failed work.
end
```

`Message#publish!(**options)` and `Publisher.publish!(exchange:, payload:, envelope:, **options)` use live, process-local `Legion::Settings[:transport][:task_publication]` through `Legion::Transport::Settings::Helper#transport_task_publication_settings`. Transport registers its defaults at startup with generic `legion-settings >= 1.4.5`; reads never register defaults or cache a loader. Message limits and metadata, connection/TLS configuration, and routing read the live canonical Transport subtree. Defaults enable publisher confirmation, mandatory routing and structured results, use a 5000ms confirmation timeout, and disable the secondary disk spool. Constructor options and call options can explicitly override policy; disabling confirmation or mandatory routing weakens the corresponding guarantee. The bang APIs always return a structured accepted result or raise: spooled, unroutable, nacked, failed and ambiguous timeout outcomes are **not** accepted.

The raw `Publisher.publish!` API is for subscription retries: pass the original bytes and full AMQP envelope, including content encoding, IV, message/correlation IDs, and retry headers. It never re-encodes, re-encrypts or spools the payload. The message API continues using the existing Publisher/Spool implementation. Both message publication APIs preserve task encryption IVs; legacy `publish` retains its existing return convention.

Task, SubTask, Dynamic, CheckSubtask and TaskUpdate preserve canonical task metadata in both the JSON body and AMQP headers: lineage, native execution tokens and attempt IDs, identity/tenant/worker policy, engine/schema/options, depth/deadline, schedule/occurrence and definition version. Explicit business arguments stay under `args`, separate from orchestration values such as `results`, `function_args`, `conditions` and `transformation`. Dynamic retains its legacy flat-argument fallback while excluding canonical task metadata; supply `args:` to prevent that fallback from passing orchestration values to the runner. Headers include the fixed `task_protocol_version` (`1`). An empty or missing task routing key is rejected rather than silently sent to the empty route.

`require 'legion/transport/task/protocol'` exposes the immutable wire contract `Legion::Transport::Task::Protocol`: `STATUSES`, `TERMINAL_STATUSES`, `LEGACY_TERMINAL_STATUSES`, `ROUTES`, `MESSAGE_TYPES`, `VERSION` and `METADATA_FIELDS`. Include or extend its `Helper` for `task_status(name:)`, `task_route(name:)` and `task_terminal_status?(status:)`. Status/route lookup rejects unknown names; terminal recognition includes legacy terminal spellings. Shared task-envelope behavior lives in `legion/transport/task/envelope` under `Legion::Transport::Task::Envelope`.

Stage routes remain `task.subtask.check`, `task.subtask.conditioner`, `task.subtask.transform` and `task.update`. CheckSubtask and TaskUpdate always use these fixed routes; Task, SubTask and Dynamic retain explicit target routing keys, including per-publication overrides. Local settings, including obsolete root `task_execution` overrides, cannot rename wire identities or redefine metadata/version/terminal semantics. Settings is not distributed-consistent storage: publication policy is local, while wire identity is fixed and durable execution authority belongs to the hosting application's database.

Nonblank short templates such as `{}` and structured conditions are routed to their stages rather than bypassed by string-length heuristics. TaskUpdate accepts canonical statuses, including the previously supported `task.scheduled` and `transformer.exception`. `Messages::Task` needs no database and supports an explicit exchange/routing key; `Messages::Dynamic` resolves its existing `function_id` through the host's optional Data model.

#### Lite-mode delivery limits

With `LEGION_MODE=lite`, strict publication accepts only a matching declared queue when mandatory routing is enabled. Acceptance means **queued in process memory**, not durable broker storage or successful execution. Restart/session shutdown loses pending work; there are no RabbitMQ durability, priority, TTL or dead-letter guarantees.

Manual consumers must acknowledge successful work. `queue.acknowledge(tag)` removes an outstanding delivery; `queue.reject(tag, requeue: true)` retains the original bytes/properties and marks redelivery. Cancellation and channel closure return unacknowledged work to surviving session-owned queues and resume already-subscribed consumers without waiting for another publication. Session shutdown closes its consumers before handing shared work to surviving sessions. `requeue: false` discards it. A synchronous rejection is left pending until subsequent queue activity or a replacement subscription, avoiding a tight retry loop. Callback failures propagate and retain pending work; a failing initial backlog subscription is cancelled so replacement consumers can recover it. Direct `Local.subscribe` retains its automatic-acknowledgement API.

Task persistence belongs to the hosting application and its consumers. Transport defaults its channels to prefetch one; subscription actors can override that value. Each persistence message performs one ordinary model insert or update before acknowledgment. Transport does not depend on Data; lite publication does not provide crash durability.

### Spooling and automatic replay

Connection failures can persist the already encoded wire payload, complete AMQP envelope, effective broker destination, and tenant identity. `:spooled` means the disk write succeeded; a full spool or failed write returns `:failed`.

- Startup, native recovery, and forced recovery schedule one asynchronous replay worker. Network operations run outside spool-write and connection locks.
- Replay uses the original ciphertext and IV, checks the stored tenant's encoded-byte quota, and removes records only after routed broker confirmation.
- Replay restores numeric strings and saved date/time strings to Unix timestamp seconds, preserving timezone offsets. Unparseable timestamp strings are quarantined with their original records instead of blocking later messages.
- Delivery is **at least once**: interruption after broker acceptance but before confirmation is recorded can cause redelivery. Consumers must tolerate duplicates.
- Concurrent appends are not part of a drainer's claimed file. Shutdown retains the unconfirmed tail for the next startup.
- Configure `Legion::Settings[:transport][:spool][:directory]` or pass `directory:` to `Spool.setup`; the default is `~/.legionio/spool`. Capacity limits reject new writes rather than deleting pending messages.
- Manual `Spool.drain` callbacks acknowledge a record only by returning literal `true`.

Older unversioned JSONL files upgrade automatically during replay; no migration command or opt-in is required. Their raw payloads are encoded once, with saved routing, tenant and envelope metadata preserved. Saved encryption flags and evidence of an earlier encrypted attempt take precedence over the current encryption default; explicit plaintext and cluster-secret bootstrap requests remain supported. A stale saved IV is replaced with the IV for the newly encoded bytes, not reused.

The claimed file is streamed to a locked replacement, flushed and fsynced, then atomically renamed before any upgraded record is published. Interrupted conversion retains the original data; interruption after conversion replays the stored wire bytes without re-encrypting. Missing key readiness or extension classes still loading at startup are retried automatically. Concurrent appends and existing versioned records remain intact.

Incomplete destinations, malformed records, and broker-rejected destinations are moved into durable per-record recovery storage under `spool/recovery/`; they do not block healthy records. Missing crypto or extension metadata stays `waiting` and retries automatically. Saved Dynamic function metadata is used when available; a destination that was never recorded is supplied through the repair API, never guessed.

#### Inspect, repair, and replay

```ruby
spool = Legion::Transport::Spool
spool.status # pending, quarantined, waiting, delivered_recoveries
entry = spool.recovery_entries(status: 'quarantined', limit: 100, offset: 0).first
original = spool.recovery_record(id: entry.fetch(:id))
# original[:record] is the parsed original; original[:raw_line] is exact original bytes in Base64.
spool.repair_record(id: entry.fetch(:id), changes: { exchange: 'task', routing_key: 'worker.run' })
```

Repair atomically persists a `ready` wire record and schedules confirmed replay. Destination-only repairs preserve existing ciphertext and IV. Supported changes are `exchange`, `routing_key`, `tenant_id`, `exchange_type`, `payload`, `headers`, and `encrypt`. Changing a wire record's encryption requires an explicit raw `payload`; changing its tenant requires an explicit `exchange`. A completely malformed record can be repaired by supplying its raw payload, exchange, and routing key. Validation/encryption errors leave the stored record unchanged.

After broker acceptance the entry becomes `delivered`, retains an idempotence tombstone, and releases its stored payload. Delivered entries cannot be repaired/re-published. `spool.retry_recovery(id: ...)` retries the retained destination after external topology/metadata repair; retries preserve earlier repairs and are idempotent after delivery. Per-record cross-process locks serialize repair and replay without blocking unrelated inspection or spool writes.

The host Legion API exposes the same operations under its existing authentication:

| Method | Path | Result |
|--------|------|--------|
| GET | `/api/transport/spool` | Pending and recovery-state counts |
| GET | `/api/transport/spool/recovery?status=quarantined&limit=100&offset=0` | Metadata-only page; no message payloads |
| GET | `/api/transport/spool/recovery/:id` | Explicit original-record/raw-byte inspection |
| POST | `/api/transport/spool/recovery/:id/repair` | JSON repair fields; `202` means durable and queued, not yet delivered |
| POST | `/api/transport/spool/recovery/:id/retry` | `202` ready/waiting, `200` already delivered, `422` still quarantined |

Unknown IDs return `404`; invalid repairs return `422`; unavailable encryption/storage returns `503`. `pending` includes waiting/ready recovery work but excludes quarantined records and delivered tombstones. Ordinary wire replay and repaired replay remain at least once across a crash between broker acceptance and durable local completion.

### Encryption policy

`transport.messages.encrypt: true` or `encrypt: true` requires a ready cluster secret. An unready key raises `Legion::Transport::EncryptionNotReady` before publishing or spooling plaintext. Encryption itself is bounded by `crypt.cluster_secret_timeout` (five seconds when unset). Explicit `encrypt: false` and the cluster-secret bootstrap message remain deliberately unencrypted.

### HTTP publish outcomes

`POST /api/transport/publish` requests mandatory routing and publisher confirmation. Responses distinguish accepted (`201`), spooled/deferred (`202`), unroutable (`422`), confirm timeout (`504`), and failed/nacked (`503`) results. `published: true` is returned only for accepted publication; unexpected exceptions return an error response.

### Creating a Queue

```ruby
queue = Legion::Transport::Queues::Node.new
queue.subscribe do |delivery_info, properties, payload|
  # process message
  queue.acknowledge(delivery_info.delivery_tag)
end
```

### Creating an Exchange

```ruby
exchange = Legion::Transport::Exchanges::Task.new
exchange.publish(payload, routing_key: 'task.my_runner.my_function')
```

## Connection Configuration

```json
{
  "transport": {
    "connection": {
      "host": "rabbitmq1.example.com",
      "servers": ["rabbitmq2.example.com", "rabbitmq3.example.com:5673"],
      "port": 5672,
      "user": "legion",
      "password": "secret",
      "vhost": "/"
    }
  }
}
```

Supported server keys: `host:` (string), `hosts:` (array), `server:` (string), `servers:` (array). All are merged and deduped. Port 5672 is injected where omitted. Connection setup attempts each configured host, including the AMQP handshake, and closes failed attempts before moving to the next host.

### Pooling and recovery

- Set `transport.connection_pool_size` above `1` to enable lazy session pooling. Publisher channels are reused per thread and tracked for cleanup.
- Pool checkout uses one monotonic deadline for waiting and connection creation. Shutdown wakes blocked callers with `Legion::Transport::PoolClosed`; a late factory result is closed instead of returning to the pool.
- `Connection.shutdown` shares a five-second teardown deadline across owned sessions, closes their sockets, and stops consumer workers. Channel or session creation racing with shutdown cannot install stale resources.
- `Connection.force_reconnect` permits one active reconnect. It restores existing consumer/channel/queue objects, declarations, bindings, and QoS before running `on_force_reconnect` callbacks. Cancelled consumers remain cancelled, and repeated reconnects reuse publisher channels.
- Receiver declarations retain their queue options and one session-owned recovery channel. A rejected declaration cannot remove that owner from the next native recovery; failed local reopens release their registration for a later retry. Confirmed queue and exchange bindings replace equal records from retired worker channels. Complete dead-letter topology is reused within its session and remains recorded while the owner is recovering.
- Restoration failures return `false`, close the failed replacement, and retain the subscription snapshot for a later reconnect attempt. Restoration refuses to rebind channels while old consumer workers remain alive.
- Recovery snapshots have their own five-second deadline. If an old Bunny channel/consumer lock is stuck, reconnect returns `false` without detaching the old session; release the lock and retry.
- Shutdown invalidates the entire in-flight reconnect generation. A cancelled snapshot, replacement attempt, or cleanup cannot reopen transport, tear down a newer session, or clear a newer reconnect owner's guard.
- Intentional teardown stops socket readers before closing their sockets, avoiding Bunny 2.x asynchronous network errors in the session-owning thread. An open lite-mode connection needs no network recovery and retains its consumers during `force_reconnect`.

### Tenant topology and quotas

Enable `transport.tenant_topology.enabled` to scope ordinary queue/exchange declarations, bindings, and DLXs to the active `Legion::TenantContext.current` identity. The default format is `t.<tenant_id>.<name>`; disabled topology and the `default` tenant retain unprefixed names. Configured shared exchanges remain shared. Exchange caches include tenant, effective name, declaration options, and explicit channel context.

`TenantProvisioner.provision(tenant_id)` creates the same `task`, `results`, and `events` resources and corresponding dead-letter topology used by producers and consumers. Message and helper publishing enforce per-tenant message/encoded-byte limits; replay preserves the stored tenant instead of using its worker's ambient context.

Queue, exchange, and DLX mismatches fail without deleting existing topology or messages. Required DLX provisioning errors prevent source-queue construction.

#### Migrating existing unprefixed queues and data

`TenantMigration.migrate` plans and transfers existing queue **and dead-letter** data into tenant-scoped topology. It preserves payload bytes, cipher/IV, AMQP properties and routing keys, and acknowledges each source message only after mandatory routed confirmation at its target. A dedicated per-source transfer exchange prevents delivery to unrelated queues sharing the destination exchange. The original exchange is retained in `x-legion-original-exchange`.

Pause legacy producers and consumers for the selected queues, enable tenant topology, and specify the owning tenant. Active source consumers and contradictory tenant headers/plaintext metadata are refused; ambient thread context never establishes migration ownership.

```ruby
manifest = [{
  name: 'orders.jobs',
  options: { durable: true, arguments: { 'x-queue-type' => 'quorum',
                                         'x-dead-letter-exchange' => 'orders.dlx' } },
  bindings: [{ exchange: 'orders', exchange_type: 'topic', routing_key: 'orders.#' }]
}]

plan = Legion::Transport::TenantMigration.migrate(
  tenant_id: 'alpha', queues: manifest, dry_run: true
)
result = Legion::Transport::TenantMigration.migrate(
  tenant_id: 'alpha', queues: manifest, max_messages: 10_000, timeout: 30
)
```

Dry runs inspect source counts/consumers and resolve names without consuming or creating topology. Execution declares all targets and bindings before transfer, migrates the associated `orders.dlx.queue`, and reports per-queue source/target names, moved/remaining counts, status, and errors. Repeat a `pending` result to resume until `completed`; verify all source counts are zero before resuming tenant-scoped producers/consumers. Sources and their bindings are never deleted. Producers must remain paused during cutover so they cannot repopulate legacy queues after verification.

Omit `queues:` when the process has already instantiated and bound the tenant's real queue wrappers; declarations and bindings are registered automatically and survive wrapper recreation. After a process restart, or for passive-only declarations, supply the manifest or instantiate/bind those wrappers again. Specify non-default exchange types/options and actual queue arguments; unavailable source metadata is not invented. Shared DLQs and connection-exclusive targets are refused rather than assigned to an arbitrary tenant.

`POST /api/transport/tenants/:tenant_id/migrate` accepts the same JSON fields (`queues`, `dry_run`, `max_messages`, `timeout`). Responses are `200` planned/completed, `202` pending, `409` ownership/consumer/topology conflicts, `422` invalid input, or `503` failure. The API inherits the host's authentication.

Broker locks exclude concurrent migrations of the same source. Interrupted/unconfirmed transfers are requeued; a repeat invocation resumes the remaining source messages. Delivery is at least once if the target accepted before source acknowledgement was interrupted. Count/time bounds, encoded-byte quotas, and bounded owned-session teardown apply. Lite mode has no persisted broker topology and explicitly rejects this operation.

### Lite delivery

Lite mode supports exchange-scoped direct, fanout, and topic bindings (`*` matches one word; `#` matches zero or more). Only undelivered messages remain pending; callbacks run outside the global storage mutex, and cancellation unregisters callbacks before completing. Session shutdown retires its own queues and consumers without resetting unrelated sessions.

Direct `Local.subscribe` callers must specify `exchange_name:` for named exchanges; omitting it subscribes only to the default exchange:

```ruby
Legion::Transport::Local.subscribe('worker.run', exchange_name: 'events') { |payload| puts payload }
Legion::Transport::Local.publish('events', 'worker.run', 'work')
```

## Configuration

Configuration is managed through `legion-settings` with environment variable overrides:

| Setting | Env Var | Default |
|---------|---------|---------|
| Host | `transport.connection.host` | `127.0.0.1` |
| Port | `transport.connection.port` | `5672` |
| User | `transport.connection.user` | `guest` |
| Password | `transport.connection.password` | `guest` |
| VHost | `transport.connection.vhost` | `/` |
| Prefetch | `transport.prefetch` | `1` |
| Encrypt | `transport.messages.encrypt` | `false` |
| TTL | `transport.messages.ttl` | `nil` |
| Persistent | `transport.messages.persistent` | `true` |

`Legion::Transport::Connection.settings` exposes the current `Legion::Settings[:transport]` subtree for subscription actors and other connection consumers. It does not cache settings; replacing the live configuration takes effect on the next call.

### Full Default Settings

```json
{
  "type": "rabbitmq",
  "connected": false,
  "logger_level": "warn",
  "messages": {
    "encrypt": false,
    "ttl": null,
    "priority": 0,
    "persistent": true
  },
  "prefetch": 1,
  "exchanges": {
    "type": "topic",
    "arguments": {},
    "auto_delete": false,
    "durable": true,
    "internal": false
  },
  "queues": {
    "manual_ack": true,
    "durable": true,
    "exclusive": false,
    "block": false,
    "auto_delete": false,
    "arguments": {
      "x-queue-type": "quorum"
    }
  },
  "connection": {
    "read_timeout": 3,
    "heartbeat": 30,
    "automatically_recover": true,
    "continuation_timeout": 8000,
    "network_recovery_interval": 2,
    "connection_timeout": 10,
    "frame_max": 65536,
    "user": "guest",
    "password": "guest",
    "host": "127.0.0.1",
    "port": 5672,
    "vhost": "/",
    "recovery_attempts": 10,
    "logger_level": "warn",
    "connected": false
  },
  "channel": {
    "default_worker_pool_size": 1,
    "session_worker_pool_size": 16
  }
}
```

### Vault Integration

RabbitMQ credentials are managed by the LeaseManager via `lease://` URI references in transport settings:

```json
{
  "transport": {
    "connection": {
      "user": "lease://rabbitmq#username",
      "password": "lease://rabbitmq#password"
    }
  }
}
```

The lease path (e.g., `rabbitmq/creds/agent`) is configured in `crypt.vault.leases.rabbitmq.path`.

### TLS Support

TLS can be configured through transport settings:

```ruby
# Settings under [:transport][:tls]
{
  use_tls: true,
  tls_cert: '/path/to/cert.pem',
  tls_key: '/path/to/key.pem',
  ca_certs: '/path/to/ca.pem',
  verify_peer: true,
  vault_pki: false
}
```

Vault-issued PEM files remain owned by their Bunny session through native recovery and are explicitly removed when that session is retired or connection creation fails.

## Dependencies

| Gem | Version | Purpose |
|-----|---------|---------|
| `bunny` | >= 3.5 | AMQP 0.9.1 client with session topology recovery |
| `concurrent-ruby` | >= 1.2 | Thread-safe data structures |
| `legion-json` | any | JSON serialization |
| `legion-settings` | any | Configuration management |

## Development

```bash
bundle install
bundle exec rspec
bundle exec rubocop
```

## License

Apache-2.0
