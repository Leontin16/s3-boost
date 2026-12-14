# s3-boost patches for Xray-core XDRIVE (S3 backend)

Server-only. The object layout in the bucket does not change, so official clients work.

## xdrive-backpressure-v26.10.31-v26.11.9.patch

Applies to v26.10.31 and v26.11.9: `transport/internet/xdrive/wal.go` is the same in both.

- **In flight.** Upstream, a `walWriter` takes every Write at once and starts one upload goroutine
  per segment, each holding its copy until one of `concurrency` slots frees. A target faster than
  the storage grows memory until the process is OOM-killed (XTLS/Xray-core#7208). Now a Write waits
  while `concurrency` segments are waiting for or in an upload.
- **Window.** A Write also waits while more than `XRAY_XDRIVE_WINDOW_BYTES` (8 MiB) or
  `XRAY_XDRIVE_WINDOW_SEGMENTS` (256) are stored and not consumed. The acks come from the peer's
  deletes: a segment stored before a listing started and missing from it was consumed, with
  everything before it. A full window with no progress for `XRAY_XDRIVE_STALL_SECONDS` (90) fails
  the stream and stores `.err` after the last segment.
- **Peers that do not delete.** Readers from Xray after v26.11.9 (XTLS/Xray-core#7548) leave
  consumed downlink segments to the server's idle-session collector. With the window full and no
  ack at all for `XRAY_XDRIVE_NOACK_SECONDS` (10), the window turns off for that stream and only the
  in-flight limit stays.
- **Probe by GET.** Between listings a `walReader` reads the next segment by name, then the
  following ones in parallel. A listing still runs every `XRAY_XDRIVE_LIST_EVERY_MS` (1000) for end
  and failure markers and holes. `XRAY_XDRIVE_PROBE_GET`: empty means on for VK Object Storage
  (`*.vkcloud-storage.ru`) only, `1` means on for any storage, `0` means off. Yandex and MWS bill
  every GET, 404 included.
- **Sessions of a previous run.** A listener deletes a session's announcement once it accepts it,
  and a client announces only once. After a server restart the new listener never takes the old
  sessions, and their clients see no error: every stream they open hangs until the user
  reconnects (measured: an official v26.11.9 client did not recover in 400 s). Now every
  `XRAY_XDRIVE_ORPHAN_SECONDS` (5; 0 turns it off) the listener lists `streams/` and fails each
  session that it did not accept and that is there on 2 listings in a row: it stores `.err` right
  after the last downlink segment and one at sequence 999999999. A reader at the first one fails
  on its next poll, any other one after its hole timeout (30 s by default); the client then dials
  a new session. Measured with an official v26.11.9 client: back after 49 s. The first new session
  may fail once with `expired ticket` from VLESS Encryption (the old server's 0-RTT ticket); the
  client retries with a full handshake at once.

Tests: `go test -race ./transport/internet/xdrive/` is green on v26.10.31 and v26.11.9; new tests
`TestWindow*`, `TestProbe*`, `TestInflightBoundsMemory`, `TestWindowTurnsOffWithoutDeletes`,
`TestProbeDefault` and `TestOrphan*` passed several runs in a row.

## xdrive-probe-main.patch

Made against `main` at `ea4ba94` (2026-12-12), for the release after v26.11.9. There a Write
already waits for an upload slot (#7548), so the patch adds only the probe by GET, with the same
settings. It skips storages with commit objects (`template`), whose segments only `fetch` checks.
There is no window: clients of that release never delete what they read.

## Build

`../build/build.sh <v26.10.31|v26.11.9|main>`: clones Xray-core, applies the patch, runs the
xdrive tests with -race in `golang:1.27.4` (pinned by digest; `main` is pinned to `ea4ba94`) and builds linux/amd64 and linux/arm64 with
`-trimpath -ldflags "-s -w -buildid="` into `dist/` with SHA256SUMS. The build string is
`<version>-<commit>-s3boost-<first 8 hex of the patch sha256>`. The same inputs give the same
bytes, so a local build matches the release. `.github/workflows/build.yml` runs it by hand only:
given a release tag it attaches v26.10.31 and v26.11.9 to that release, without one it also builds
main and keeps everything as artifacts. Releases that change only the scripts reuse the previous
release's binaries.
