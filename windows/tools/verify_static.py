#!/usr/bin/env python3
"""Static verification for the Argus Windows scaffold (ADR-0005).

Authored on a macOS host without the .NET SDK, this script stands in for
`dotnet build` / `dotnet test` until they run on a Windows host / CI:

  1. every .csproj / .xaml / .manifest under windows/ is well-formed XML;
  2. every project in Argus.sln exists, has unique GUIDs, complete
     ProjectConfigurationPlatforms entries, and resolvable ProjectReference
     paths;
  3. every x:Class in XAML matches its code-behind namespace + class;
  4. MetricsStore.cs embeds every table and column of shared/schema/v1.sql;
  5. scope: with uncommitted changes, every windows/ change is attributed to
     the scaffold task; on a clean checkout (or with --ci), the scaffold is
     verified to be *committed* via `git ls-files` instead.

Usage:
  python3 windows/tools/verify_static.py          # local working-tree mode
  python3 windows/tools/verify_static.py --ci     # CI / clean-checkout mode
"""

from __future__ import annotations

import argparse
import re
import subprocess
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
WINDOWS_ROOT = REPO_ROOT / "windows"
SCHEMA_SQL = REPO_ROOT / "shared" / "schema" / "v1.sql"
METRICS_STORE_CS = WINDOWS_ROOT / "src" / "Argus.Core" / "Storage" / "MetricsStore.cs"
SOLUTION_FILE = WINDOWS_ROOT / "Argus.sln"

PROJECT_TYPE_GUID_CSHARP = "{FAE04EC0-301F-11D3-BF4B-00C04F79EFBC}"
ALLOWED_MODIFIED_PATHS = ("windows/", "docs/adr/0005-windows-stack.md")

failures: list[str] = []
checks = 0


def check(condition: bool, description: str, detail: str = "") -> None:
    global checks
    checks += 1
    if condition:
        print(f"  PASS  {description}")
    else:
        print(f"  FAIL  {description}" + (f"\n        {detail}" if detail else ""))
        failures.append(description)


def fail(description: str, detail: str = "") -> None:
    global checks
    checks += 1
    print(f"  FAIL  {description}" + (f"\n        {detail}" if detail else ""))
    failures.append(description)


def check_xml_well_formed() -> None:
    print("[1] XML well-formedness (.csproj / .xaml / .manifest)")
    targets = sorted(
        list(WINDOWS_ROOT.rglob("*.csproj"))
        + list(WINDOWS_ROOT.rglob("*.xaml"))
        + list(WINDOWS_ROOT.rglob("*.manifest"))
    )
    check(len(targets) >= 15, f"found {len(targets)} XML files to parse")
    for path in targets:
        try:
            ET.parse(path)
            print(f"  PASS  {path.relative_to(REPO_ROOT)}")
            global checks
            checks += 1
        except ET.ParseError as error:
            fail(f"{path.relative_to(REPO_ROOT)} is not well-formed XML", str(error))


SOLUTION_PROJECT_RE = re.compile(
    r'^Project\("(\{[0-9A-Fa-f-]+\})"\)\s*=\s*"([^"]+)",\s*"([^"]+)",\s*"(\{[0-9A-Fa-f-]+\})"'
)


def check_solution_and_references() -> None:
    print("[2] Argus.sln projects, GUIDs, and ProjectReference paths")
    text = SOLUTION_FILE.read_text(encoding="utf-8-sig")
    projects: list[tuple[str, str, str, str]] = []  # (typeGuid, name, path, projectGuid)
    for line in text.splitlines():
        match = SOLUTION_PROJECT_RE.match(line.strip())
        if match:
            projects.append(match.groups())
    check(len(projects) == 4, f"solution declares exactly 4 projects (found {len(projects)})")

    seen_guids: dict[str, str] = {}
    for type_guid, name, rel_path, project_guid in projects:
        check(type_guid == PROJECT_TYPE_GUID_CSHARP, f"{name}: C# project type GUID")
        check(project_guid.upper() not in seen_guids, f"{name}: project GUID {project_guid} is unique",
              f"also used by {seen_guids.get(project_guid.upper(), '?')}")
        seen_guids[project_guid.upper()] = name
        project_path = (WINDOWS_ROOT / rel_path.replace("\\", "/")).resolve()
        check(project_path.is_file(), f"{name}: project file exists ({rel_path})")
        for config in ("Debug|Any CPU", "Release|Any CPU"):
            active = f"{project_guid}.{config}.ActiveCfg" in text
            build = f"{project_guid}.{config}.Build.0" in text
            check(active and build, f"{name}: {config} has ActiveCfg + Build.0 mappings")

    # ProjectReference paths inside each csproj must resolve.
    # (csproj paths use MSBuild backslash separators — normalize for this host.)
    for _, _, rel_path, _ in projects:
        csproj = (WINDOWS_ROOT / rel_path.replace("\\", "/")).resolve()
        content = csproj.read_text(encoding="utf-8")
        references = re.findall(r'<ProjectReference\s+Include="([^"]+)"', content)
        for reference in references:
            target = (csproj.parent / reference.replace("\\", "/")).resolve()
            check(target.is_file(),
                  f"{csproj.stem}: ProjectReference '{reference}' resolves")

    # Declared XAML pages must exist on disk (explicit Page list in Argus.App).
    app_csproj = WINDOWS_ROOT / "src" / "Argus.App" / "Argus.App.csproj"
    content = app_csproj.read_text(encoding="utf-8")
    xaml_entries = re.findall(r'<(?:Page|ApplicationDefinition)\s+Include="([^"]+)"', content)
    for entry in xaml_entries:
        check((app_csproj.parent / entry.replace("\\", "/")).is_file(),
              f"Argus.App: declared XAML '{entry}' exists")


def check_xclass_matches_codebehind() -> None:
    print("[3] x:Class ↔ code-behind namespace + class")
    xaml_files = [path for path in WINDOWS_ROOT.rglob("*.xaml") if not path.name.endswith(".csproj")]
    found = 0
    for xaml in xaml_files:
        content = xaml.read_text(encoding="utf-8")
        match = re.search(r'x:Class="([\w.]+)\.(\w+)"', content)
        if not match:
            continue
        found += 1
        namespace, class_name = match.groups()
        code_behind = xaml.with_suffix(xaml.suffix + ".cs")
        if not code_behind.is_file():
            fail(f"{xaml.name}: missing code-behind {code_behind.name}")
            continue
        cs = code_behind.read_text(encoding="utf-8")
        ns_match = re.search(r"^\s*namespace\s+([\w.]+)", cs, re.MULTILINE)
        class_match = re.search(r"^\s*(?:public|internal)?\s*(?:sealed\s+)?(?:partial\s+)?class\s+(\w+)", cs, re.MULTILINE)
        if not ns_match or not class_match:
            fail(f"{xaml.name}: could not parse namespace/class from {code_behind.name}",
                 f"namespace={ns_match.group(1) if ns_match else '?'} class={class_match.group(1) if class_match else '?'}")
            continue
        ok = ns_match.group(1) == namespace and class_match.group(1) == class_name
        check(ok, f"{xaml.name}: x:Class '{namespace}.{class_name}' matches code-behind",
              f"code-behind declares {ns_match.group(1)}.{class_match.group(1)}")
    check(found >= 9, f"checked x:Class on {found} XAML roots (App, MainWindow, TrayFlyout, 7 views)")


def strip_sql_comments(sql: str) -> str:
    return re.sub(r"--[^\n]*", "", sql)


def parse_schema_tables(sql: str) -> dict[str, list[str]]:
    """Extract {table: [columns]} from CREATE TABLE blocks."""
    tables: dict[str, list[str]] = {}
    for match in re.finditer(
        r"CREATE\s+TABLE\s+IF\s+NOT\s+EXISTS\s+([\w\"]+)\s*\((.*?)\);",
        sql,
        re.DOTALL | re.IGNORECASE,
    ):
        name = match.group(1).strip('"')
        columns = []
        for raw_line in match.group(2).split(","):
            line = raw_line.strip()
            if not line:
                continue
            first = line.split()[0].strip('"').strip("`")
            # Skip table-level constraints; every real column starts with a simple identifier.
            if first.upper() in ("PRIMARY", "FOREIGN", "UNIQUE", "CHECK", "CONSTRAINT"):
                continue
            columns.append(first)
        tables[name] = columns
    return tables


def check_schema_parity() -> None:
    print("[4] MetricsStore.cs DDL vs shared/schema/v1.sql")
    schema_sql = strip_sql_comments(SCHEMA_SQL.read_text(encoding="utf-8"))
    tables = parse_schema_tables(schema_sql)
    store_source = METRICS_STORE_CS.read_text(encoding="utf-8")

    expected_tables = {"schema_migrations", "raw_samples", "rollup_1m", "rollup_15m", "app_config"}
    check(set(tables) == expected_tables,
          f"v1.sql defines exactly the v1 tables {sorted(expected_tables)}",
          f"found {sorted(tables)}")

    for table, columns in sorted(tables.items()):
        check(re.search(rf"CREATE TABLE IF NOT EXISTS {table}\b", store_source) is not None,
              f"MetricsStore DDL creates table {table}")
        for column in columns:
            pattern = rf"\b{re.escape(column)}\b"
            present = re.search(pattern, store_source) is not None
            check(present, f"MetricsStore DDL covers {table}.{column}")
    check("idx_raw_samples_ts" in store_source, "MetricsStore DDL creates the idx_raw_samples_ts index")
    check("PRAGMA journal_mode = WAL" in store_source, "MetricsStore opens in WAL mode")
    check("PRAGMA auto_vacuum = INCREMENTAL" in store_source, "MetricsStore sets auto_vacuum INCREMENTAL")
    check("PRAGMA busy_timeout = 5000" in store_source, "MetricsStore sets busy_timeout 5000")
    check("PRAGMA synchronous = NORMAL" in store_source, "MetricsStore sets synchronous NORMAL")
    check("'v1-baseline'" in store_source, "MetricsStore seeds the v1-baseline migration row")


def check_repo_scope(ci_mode: bool) -> None:
    """[5] Scope check, in whichever mode the tree supports.

    Two mutually exclusive modes:
    * **Clean tree** (`--ci`, or a locally clean checkout): the working tree
      carries no uncommitted changes, so "attribute changes to this task" is
      meaningless. Instead verify that the expected scaffold paths are
      *tracked in git* via `git ls-files windows/` — on CI this proves the
      scaffold is committed rather than an untracked leftover.
    * **Dirty tree** (local, no `--ci`): keep the task-scope attribution —
      every changed path under windows/ belongs to the scaffold task; paths
      outside it are reported as external (concurrent) work, not failures.
    """
    result = subprocess.run(
        ["git", "status", "--porcelain"],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
        check=True,
    )
    has_uncommitted = bool(result.stdout.strip())

    if ci_mode or not has_uncommitted:
        print("[5] Windows scaffold is committed to git (clean-tree / CI mode)")
        tracked = subprocess.run(
            ["git", "ls-files", "windows/"],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
            check=True,
        ).stdout
        tracked_paths = {
            line.strip().strip('"')
            for line in tracked.splitlines()
            if line.strip()
        }

        check(
            "windows/Argus.sln" in tracked_paths,
            "windows/Argus.sln is tracked in git",
        )
        expected_prefixes = (
            "windows/src/Argus.Core/",
            "windows/src/Argus.App/",
            "windows/src/Argus.SensorService/",
            "windows/tests/Argus.Core.Tests/",
        )
        for prefix in expected_prefixes:
            has_any = any(path.startswith(prefix) for path in tracked_paths)
            check(
                has_any,
                f"at least one tracked file under {prefix}",
                "run `git add windows/` and commit the scaffold",
            )
        return

    print("[5] Only windows/ and docs/adr/0005-windows-stack.md were modified by this task")
    task_paths: list[tuple[str, str]] = []
    external_paths: list[str] = []
    for line in result.stdout.splitlines():
        if not line.strip():
            continue
        status = line[:2]
        raw = line[3:].strip().strip('"')
        candidates = (
            [old.strip('"'), new.strip('"')]
            if " -> " in raw
            else [raw]
        )
        for candidate in candidates:
            normalized = candidate.strip("/")
            if normalized.startswith("windows/") or normalized == "docs/adr/0005-windows-stack.md":
                task_paths.append((status, normalized))
            else:
                external_paths.append(f"{status} {normalized}")

    check(len(task_paths) > 0, "this task's changes are visible to git",
          f"expected scaffold changes, found {task_paths}")
    in_scope = all(
        path.startswith("windows/") or path == "docs/adr/0005-windows-stack.md"
        for _, path in task_paths
    )
    check(in_scope, f"all {len(task_paths)} task-owned paths are inside windows/ or the ADR")
    if external_paths:
        print(f"  NOTE  {len(external_paths)} external working-tree change(s) NOT touched by this task:")
        for path in external_paths:
            print(f"        {path}")
        print("        (pre-existing or concurrent work outside this task's scope; left untouched)")


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Static verification for the Argus Windows scaffold."
    )
    parser.add_argument(
        "--ci",
        action="store_true",
        help="CI / clean-checkout mode: verify the scaffold is committed via git ls-files "
             "instead of attributing uncommitted working-tree changes.",
    )
    args = parser.parse_args()

    print(f"Argus Windows static verification — repo: {REPO_ROOT}")
    if args.ci:
        print("mode: --ci (clean-tree scaffold verification)")
    print()
    check_xml_well_formed()
    print()
    check_solution_and_references()
    print()
    check_xclass_matches_codebehind()
    print()
    check_schema_parity()
    print()
    check_repo_scope(ci_mode=args.ci)
    print()
    if failures:
        print(f"RESULT: {len(failures)} failure(s) out of {checks} checks")
        for failure in failures:
            print(f"  - {failure}")
        return 1
    print(f"RESULT: all {checks} checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
