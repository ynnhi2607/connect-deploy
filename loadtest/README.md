# Load test

A [k6](https://k6.io) scenario for the chat path: people in servers of 10, each with an open WebSocket
subscribed to their channel, each sending a message every 2 seconds through the REST API. It measures

- **send latency**: the `POST /api/v1/channels/{id}/messages` request (`http_req_duration{name:send}`),
- **delivery latency**: from the send until the message arrives on the other members' sockets
  (`message_delivery_ms`), and how many deliveries arrive (`messages_delivered`).

## Run

```bash
loadtest/run.sh [USERS] [ROOM_SIZE] [SEND_INTERVAL_SECONDS] [DURATION_SECONDS]
loadtest/run.sh 50 10 2 120
```

The script builds the stack from `../be` and `../fe` with [compose.yaml](../compose.yaml) plus
[compose.loadtest.yaml](compose.loadtest.yaml): the production memory limits (backend 512 MB with a
256 MB heap, PostgreSQL 256 MB, Redis 64 MB) and about one CPU for the backend, like the production VM.
Rate limits are switched off so the test measures capacity rather than the per-user limits. k6 runs in
Docker (`grafana/k6`); results and a CPU/memory sample every 10 s go to `loadtest/results/` (git-ignored).

## Results

Lite profile (the production configuration), one CPU for the backend, 2-minute runs, 10 people per
server, one message every 2 s per person. Each message is delivered to the 10 members of its server.

| People | Messages/s offered | Messages/s accepted | Send p50 / p95 | Delivery p50 / p95 | Delivered | Backend CPU, memory (peak) |
|---:|---:|---:|---|---|---|---|
| 20 | 10 | 7 | 33 ms / 191 ms | 31 ms / 195 ms | 100% (2,800 / 2,800) | below 1 CPU |
| 50 | 25 | 21 | 30 ms / 436 ms | 43 ms / 9.4 s | 99.9% (29,478 / 29,500) | 100%, 475 MiB |
| 100 | 50 | 24 | 3.1 s / 5.8 s | over a minute | backlog not drained in the run | 100%, 512 MiB |
| 200 | 100 | 29 | 4.4 s / 8.9 s | over a minute | backlog not drained in the run | 100%, 386 MiB |

**Reading**: one CPU sustains about **20 messages per second fanned out to about 200 deliveries per second**
with a median delivery of tens of milliseconds and nothing lost. Beyond that the backend CPU saturates:
messages are still accepted and stored (no request failed), but live fan-out falls behind, so delivery
latency grows to minutes. Clients would still catch up from the event log, but the live path no longer
keeps up. PostgreSQL stays well below its CPU budget (about a third at 50 people), so the next step is
profiling the backend's send and fan-out path (outbox relay, per-socket serialisation) rather than the
database.

The production VM is a burstable single-vCPU size, so sustained capacity there is at most these numbers.
