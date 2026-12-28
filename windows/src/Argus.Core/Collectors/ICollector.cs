using Argus.Core.Models;

namespace Argus.Core.Collectors;

/// <summary>
/// A telemetry source polled by the <see cref="CollectorBus"/>. A collector
/// reports only the samples it can read; collectors stay independent so one
/// failing sensor never blocks the rest of the cycle.
/// </summary>
public interface ICollector
{
    /// <summary>Stable identifier used in logs, config, and failure reports.</summary>
    string Id { get; }

    /// <summary>Human-readable name for UI and diagnostics.</summary>
    string Name { get; }

    /// <summary>Produce the current samples (one collector may emit several metrics).</summary>
    Task<IReadOnlyList<CollectorSample>> CollectAsync(CancellationToken cancellationToken = default);
}

/// <summary>One metric reading, tagged with the moment it was taken.</summary>
public sealed record CollectorSample(DateTimeOffset Timestamp, CollectorPayload Payload);

/// <summary>The union of everything Argus collectors can report.</summary>
public abstract record CollectorPayload
{
    public sealed record Cpu(CpuMetrics Value) : CollectorPayload;

    public sealed record Memory(MemoryMetrics Value) : CollectorPayload;

    public sealed record Gpu(GpuMetrics Value) : CollectorPayload;

    public sealed record Npu(NpuMetrics Value) : CollectorPayload;

    public sealed record Thermal(ThermalReading Value) : CollectorPayload;

    public sealed record Network(NetworkThroughput Value) : CollectorPayload;

    public sealed record Brightness(DisplayBrightness Value) : CollectorPayload;
}

/// <summary>A collector that threw during one cycle.</summary>
public sealed record CollectorFailure(string CollectorId, string Message);

/// <summary>One completed collection cycle.</summary>
public sealed record CollectionResult(
    IReadOnlyList<CollectorSample> Samples,
    IReadOnlyList<CollectorFailure> Failures);

/// <summary>
/// Runs the collectors on a schedule and assembles
/// <see cref="SystemSnapshot"/>s. Mirrors macOS <c>CollectorBus</c>.
/// </summary>
public static class CollectorBus
{
    /// <summary>
    /// Run every collector once. Failures are captured, never thrown: one
    /// broken sensor must not take down the whole cycle.
    /// </summary>
    public static async Task<CollectionResult> RunOnceAsync(
        IReadOnlyList<ICollector> collectors,
        CancellationToken cancellationToken = default)
    {
        var samples = new List<CollectorSample>();
        var failures = new List<CollectorFailure>();
        foreach (var collector in collectors)
        {
            try
            {
                samples.AddRange(await collector.CollectAsync(cancellationToken));
            }
            catch (Exception exception) when (exception is not OperationCanceledException)
            {
                failures.Add(new CollectorFailure(collector.Id, exception.Message));
            }
        }
        return new CollectionResult(samples, failures);
    }

    /// <summary>
    /// Assemble a <see cref="SystemSnapshot"/> from a collection cycle when
    /// both CPU and memory are present; the newest timestamp wins.
    /// </summary>
    public static SystemSnapshot? AggregateSnapshot(
        CollectionResult result,
        DateTimeOffset? fallbackTimestamp = null)
    {
        CpuMetrics? cpu = null;
        MemoryMetrics? memory = null;
        GpuMetrics? gpu = null;
        NpuMetrics? npu = null;
        ThermalReading? thermal = null;
        NetworkThroughput? network = null;
        DisplayBrightness? brightness = null;
        DateTimeOffset? latestTimestamp = null;

        foreach (var sample in result.Samples)
        {
            if (latestTimestamp is null || sample.Timestamp > latestTimestamp)
            {
                latestTimestamp = sample.Timestamp;
            }
            switch (sample.Payload)
            {
                case CollectorPayload.Cpu payload: cpu = payload.Value; break;
                case CollectorPayload.Memory payload: memory = payload.Value; break;
                case CollectorPayload.Gpu payload: gpu = payload.Value; break;
                case CollectorPayload.Npu payload: npu = payload.Value; break;
                case CollectorPayload.Thermal payload: thermal = payload.Value; break;
                case CollectorPayload.Network payload: network = payload.Value; break;
                case CollectorPayload.Brightness payload: brightness = payload.Value; break;
            }
        }

        if (cpu is null || memory is null)
        {
            return null;
        }
        return new SystemSnapshot(
            Timestamp: latestTimestamp ?? fallbackTimestamp ?? DateTimeOffset.UtcNow,
            Cpu: cpu,
            Memory: memory,
            Network: network ?? new NetworkThroughput(0, 0),
            Gpu: gpu,
            Npu: npu,
            Thermal: thermal,
            Brightness: brightness);
    }
}
