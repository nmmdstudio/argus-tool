import Foundation

/// Buffered, single-writer persistence for telemetry samples (ADR-003).
///
/// Stub: samples buffer in memory only. The real store is GRDB on SQLite in WAL
/// mode: `busy_timeout = 5000`, `synchronous = NORMAL`, batched flushes every
/// 5–10s from an in-memory ring buffer, 24h raw retention, and 1m/15m rollup +
/// pruning jobs on a low-priority background timer.
public actor MetricsStore {
    private var buffer: [CollectorSample] = []

    public init() {}

    /// Buffer one sample; the flush timer drains these into SQLite in batches.
    public func append(_ sample: CollectorSample) {
        // TODO(M1): ring buffer with a hard cap so a stuck flush can't balloon memory.
        buffer.append(sample)
    }

    /// Number of samples waiting to be flushed.
    public var bufferedCount: Int {
        buffer.count
    }

    /// Drain the buffer, returning everything that was pending.
    public func flush() -> [CollectorSample] {
        let drained = buffer
        buffer.removeAll()
        return drained
    }

    // TODO(M1): GRDB-backed API once the dependency lands (Package.swift TODO):
    //  - open/verify the DB at ~/Library/Application Support/Argus/metrics.sqlite
    //  - schema + indexes from shared/schema/v1.sql; this actor is the single writer
    //  - persist(_ batch:), recentSnapshots(window:) for UI history
    //  - rollup(bucket:) 1s → 1m → 15m (min/avg/max) and prune() enforcing
    //    24h raw / 30d+ rollup retention (ADR-003)
}
