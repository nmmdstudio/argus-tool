using System.Diagnostics;
using System.Globalization;
using Argus.Core.Models;

namespace Argus.Core.DevTools;

public enum PackageCheckError
{
    ToolNotFound,
    CommandFailed,
    InvalidOutput,
}

public sealed class PackageCheckException : Exception
{
    public PackageCheckError Kind { get; }
    public int? ExitCode { get; }

    public PackageCheckException(PackageCheckError kind, string message, int? exitCode = null)
        : base(message)
    {
        Kind = kind;
        ExitCode = exitCode;
    }
}

/// <summary>
/// Outdated-package checks via the local <c>winget</c> and <c>scoop</c> CLIs
/// (ARCHITECTURE.md §4) — the Windows counterpart of <c>HomebrewChecker</c>.
/// Parsers are pure and unit-tested; runners invoke the tools read-only.
/// </summary>
public sealed class PackageUpdateChecker
{
    /// <summary>
    /// Parse <c>winget upgrade</c> fixed-width table output. Contract:
    /// a header line whose first five column titles are
    /// <c>Name Id Version Available Source</c>; rows are sliced at the header's
    /// column start offsets. Empty input, header-only input, and the
    /// "no upgrades" messages all return an empty list.
    /// </summary>
    public static IReadOnlyList<OutdatedPackage> ParseWingetOutput(string stdout)
    {
        var lines = stdout.Split('\n')
            .Select(line => line.TrimEnd('\r'))
            .ToList();
        if (lines.Count == 0)
        {
            return [];
        }

        var headerIndex = lines.FindIndex(IsWingetHeader);
        if (headerIndex < 0)
        {
            return []; // "No available upgrades found." and friends
        }

        // Header titles give the column start offsets; rows are fixed-width.
        var header = lines[headerIndex];
        var columns = new[]
        {
            ("Name", header.IndexOf("Name", StringComparison.Ordinal)),
            ("Id", header.IndexOf("Id", StringComparison.Ordinal)),
            ("Version", header.IndexOf("Version", StringComparison.Ordinal)),
            ("Available", header.IndexOf("Available", StringComparison.Ordinal)),
            ("Source", header.IndexOf("Source", StringComparison.Ordinal)),
        };
        if (columns.Any(column => column.offset < 0))
        {
            throw new PackageCheckException(
                PackageCheckError.InvalidOutput, "winget table header is missing a required column");
        }

        var packages = new List<OutdatedPackage>();
        for (var i = headerIndex + 1; i < lines.Count; i++)
        {
            var line = lines[i];
            if (string.IsNullOrWhiteSpace(line) || line.TrimStart().StartsWith('-'))
            {
                continue; // separator / trailing summary lines
            }
            var name = Slice(line, columns[0].offset, NextBoundary(columns, 0));
            if (string.IsNullOrWhiteSpace(name))
            {
                continue;
            }
            var installed = Slice(line, columns[2].offset, NextBoundary(columns, 2));
            var available = Slice(line, columns[3].offset, NextBoundary(columns, 3));
            if (string.IsNullOrWhiteSpace(available))
            {
                continue;
            }
            packages.Add(new OutdatedPackage(
                Name: name.Trim(),
                InstalledVersion: installed.Trim(),
                CurrentVersion: available.Trim(),
                IsScoop: false));
        }
        return packages;

        static bool IsWingetHeader(string line) =>
            line.StartsWith("Name", StringComparison.Ordinal) &&
            line.Contains(" Id ", StringComparison.Ordinal) &&
            line.Contains("Version", StringComparison.Ordinal) &&
            line.Contains("Available", StringComparison.Ordinal);

        static string Slice(string line, int start, int end) =>
            start < 0 || start >= line.Length ? string.Empty
            : end >= 0 && end < start ? line[start..].Trim()
            : end >= 0 && end <= line.Length ? line[start..end].Trim()
            : line[start..].Trim();

        static int NextBoundary((string Title, int Offset)[] columns, int index) =>
            index + 1 < columns.Length ? columns[index + 1].Offset : -1;
    }

    /// <summary>
    /// Parse <c>scoop status</c> output. Contract: a
    /// "Updates are available for:" section header followed by a table whose
    /// header row contains <c>Name Installed Latest</c>; each data row is
    /// whitespace-split and the first three tokens are name / installed /
    /// latest. "Everything is ok!" and missing sections return an empty list.
    /// </summary>
    public static IReadOnlyList<OutdatedPackage> ParseScoopOutput(string stdout)
    {
        var lines = stdout.Split('\n')
            .Select(line => line.TrimEnd('\r'))
            .ToList();

        var updatesIndex = lines.FindIndex(line =>
            line.TrimStart().StartsWith("Updates are available", StringComparison.OrdinalIgnoreCase));
        if (updatesIndex < 0)
        {
            return []; // "Everything is ok!" / scoop not configured / held packages
        }

        var packages = new List<OutdatedPackage>();
        for (var i = updatesIndex + 1; i < lines.Count; i++)
        {
            var line = lines[i].Trim();
            if (line.Length == 0)
            {
                if (packages.Count > 0) break; // blank line ends the table
                continue;
            }
            if (line.StartsWith("Name", StringComparison.OrdinalIgnoreCase))
            {
                continue; // column header row
            }
            if (line.StartsWith('-'))
            {
                continue; // dashed separator
            }
            var tokens = line.Split(' ', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
            if (tokens.Length < 3)
            {
                continue;
            }
            // Data rows carry a version-shaped second token ("2.47.0", "2025.1",
            // "Unknown"); summary lines ("3 upgrades available.") do not.
            var versionToken = tokens[1];
            var looksLikeVersion = versionToken.Length > 0 &&
                (char.IsDigit(versionToken[0]) ||
                 versionToken.Equals("Unknown", StringComparison.OrdinalIgnoreCase));
            if (!looksLikeVersion)
            {
                continue;
            }
            packages.Add(new OutdatedPackage(
                Name: tokens[0],
                InstalledVersion: tokens[1],
                CurrentVersion: tokens[2],
                IsScoop: true));
        }
        return packages;
    }

    // MARK: - Runners (read-only CLI invocations)

    /// <summary>
    /// Runs <c>winget upgrade --include-unknown --disable-interactivity</c>
    /// and parses the table. Throws <see cref="PackageCheckException"/> when
    /// winget is not on PATH or exits non-zero — callers surface, never crash.
    /// </summary>
    public async Task<IReadOnlyList<OutdatedPackage>> CheckWingetAsync(CancellationToken cancellationToken = default)
    {
        if (!OperatingSystem.IsWindows())
        {
            throw new PackageCheckException(PackageCheckError.ToolNotFound, "winget is only available on Windows");
        }
        var (stdout, exitCode) = await RunCaptureAsync(
            "winget", "upgrade --include-unknown --disable-interactivity", cancellationToken);
        if (exitCode != 0)
        {
            throw new PackageCheckException(
                PackageCheckError.CommandFailed, $"winget exited with {exitCode}", exitCode);
        }
        return ParseWingetOutput(stdout);
    }

    /// <summary>
    /// Runs <c>scoop status</c> (via <c>cmd.exe</c> — scoop is a batch shim)
    /// and parses the updates table.
    /// </summary>
    public async Task<IReadOnlyList<OutdatedPackage>> CheckScoopAsync(CancellationToken cancellationToken = default)
    {
        if (!OperatingSystem.IsWindows())
        {
            throw new PackageCheckException(PackageCheckError.ToolNotFound, "scoop is only available on Windows");
        }
        var (stdout, exitCode) = await RunCaptureAsync("cmd.exe", "/c scoop status", cancellationToken);
        if (exitCode != 0)
        {
            throw new PackageCheckException(
                PackageCheckError.CommandFailed, $"scoop exited with {exitCode}", exitCode);
        }
        return ParseScoopOutput(stdout);
    }

    /// <summary>Runs a tool capturing stdout; Win32Exception maps to ToolNotFound.</summary>
    private static async Task<(string Stdout, int ExitCode)> RunCaptureAsync(
        string fileName, string arguments, CancellationToken cancellationToken)
    {
        using var process = new Process
        {
            StartInfo = new ProcessStartInfo
            {
                FileName = fileName,
                Arguments = arguments,
                UseShellExecute = false,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                CreateNoWindow = true,
            },
        };
        try
        {
            process.Start();
        }
        catch (System.ComponentModel.Win32Exception)
        {
            throw new PackageCheckException(PackageCheckError.ToolNotFound, $"{fileName} not found on PATH");
        }

        var stdoutTask = process.StandardOutput.ReadToEndAsync(cancellationToken);
        _ = process.StandardError.ReadToEndAsync(cancellationToken);
        await process.WaitForExitAsync(cancellationToken);
        return (await stdoutTask, process.ExitCode);
    }
}
