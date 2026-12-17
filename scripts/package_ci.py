"""PR CI and developer commands for the packages: iOS Simulator tests, export check, Xcode choice, lint, hints, ci-ok.

`make test`, `make lint` and the ci.yml jobs call this file, so local runs and CI run the same commands.
The CI plan (which packages those jobs check) is ci_plan.py. Do not import it here: every script this file imports
selects every package in the plan, so a plan-only change would run every package's tests.
"""
import argparse
import contextlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
from xml.etree import ElementTree
from xml.sax.saxutils import quoteattr

from common import ROOT, anonymous_env, git, inventory, run, runner, url
from dependency_policy import manifest
from project import PLATFORM, export, platform_builds

TYPES = "feat|fix|refactor|perf|style|test|docs|chore|build|ci|revert"
TITLE = re.compile(rf"(?:{TYPES})\((?P<scope>[^)]*)\)!?: ")
PICK_SIMULATOR = ROOT / "scripts/ci/pick-simulator.sh"
# Per-package test scheme, written for each `test (<key>)` run and removed after it (test_scheme).
SCHEME = "package-ci-{}"
# Where the GitHub macOS runner images install each Xcode.
DEVELOPER_DIR = "/Applications/Xcode_{}.app/Contents/Developer"
# The oldest Xcode the monorepo supports: CI and release builds use it unless a package sets `xcode`.
DEFAULT_XCODE = "26.2"
# Line coverage summaries and SonarCloud XML reports from `test` (CI uploads the folder).
COVERAGE_DIR = ".build/coverage"
# `test` measures coverage only when this variable is "1". Instrumentation slows the tests, and several tests assert
# timing, so ci.yml sets it on pushes to main and not on pull requests.
COVERAGE_ENV = "PACKAGE_CI_COVERAGE"
SWIFT_SDK_MIN_LINE_COVERAGE = 75


def matrix(root=ROOT):
    """Package keys for the `test (<key>)` and `export (<key>)` matrices; `[]` skips both."""
    return list(inventory(root))


def test_targets(data, package):
    """Test targets under the package path (D10); otherwise those that depend on the package target."""
    tests = [t for t in data["targets"] if t["type"] == "test"]
    own = [t["name"] for t in tests
           if (t.get("path") or f"Tests/{t['name']}").startswith(package["path"] + "/")]
    if own:
        return own
    return [t["name"] for t in tests
            if any((d.get("byName") or d.get("target") or [None])[0] == package["target"]
                   for d in t["dependencies"])]


def scheme_xml(targets):
    """A scheme whose build and test actions hold only `targets`. `-only-testing` limits what runs, not what builds:
    the package's `-Package` scheme compiles every test target and its vendors (an integration job built Firebase)."""
    def ref(name):
        name = quoteattr(name)
        return (f'<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier={name} BuildableName={name}'
                f' BlueprintName={name} ReferencedContainer="container:"/>')
    build = "".join(f'<BuildActionEntry buildForTesting="YES" buildForRunning="NO" buildForProfiling="NO"'
                    f' buildForArchiving="NO" buildForAnalyzing="NO">{ref(t)}</BuildActionEntry>' for t in targets)
    tests = "".join(f'<TestableReference skipped="NO">{ref(t)}</TestableReference>' for t in targets)
    return ('<?xml version="1.0" encoding="UTF-8"?>\n<Scheme version="1.7">'
            f'<BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries>{build}'
            '</BuildActionEntries></BuildAction><TestAction buildConfiguration="Debug" shouldUseLaunchSchemeArgsEnv="YES">'
            f'<Testables>{tests}</Testables></TestAction></Scheme>\n')


@contextlib.contextmanager
def test_scheme(data, key, package, root=ROOT):
    """Writes the package's test scheme into the git-ignored .swiftpm/ for one run, so nothing is committed (D18)."""
    path = root / ".swiftpm/xcode/xcshareddata/xcschemes" / f"{SCHEME.format(key)}.xcscheme"
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(scheme_xml(test_targets(data, package)))
    try:
        yield path.stem
    finally:
        path.unlink(missing_ok=True)


def test_command(data, key, package, simulator, results, coverage=False):
    targets = test_targets(data, package)
    if not targets:
        raise ValueError(f"{key}: no test target under {package['path']}/Tests or depending on {package['target']}")
    # No failure diagnostics: `simctl diagnose` after a failing test can stall for many minutes.
    # Serial, like the SDK's `swift test --no-parallel` (its async tests hang in parallel); a hung test fails after 2 min.
    return ["xcodebuild", "test", "-quiet", "-collect-test-diagnostics", "never", "-parallel-testing-enabled", "NO",
            "-test-timeouts-enabled", "YES", "-default-test-execution-time-allowance", "120",
            *(["-enableCodeCoverage", "YES"] if coverage else []),
            "-scheme", SCHEME.format(key), "-destination", f"platform=iOS Simulator,id={simulator}",
            "-resultBundlePath", str(results), *[f"-only-testing:{name}" for name in targets]]


def failures(results):
    """`<test>: <message>` for each failed test in a result bundle; `-quiet` prints only the test names."""
    try:
        summary = json.loads(run(["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", results]))
    except (RuntimeError, ValueError) as error:
        return [f"(no failure details: {str(error).splitlines()[0]})"]
    return [f"{f.get('testIdentifierString', f.get('testName', '?'))}: {f.get('failureText', '').strip()}"
            for f in summary.get("testFailures", [])]


def coverage(results, package, root=ROOT):
    """Covered and executable lines of the package's own sources in a result bundle; None when it has no data.

    SwiftPM links the library code into the test bundle, so xccov lists it under the test target: count files by path.
    """
    try:
        report = json.loads(run(["xcrun", "xccov", "view", "--report", "--json", results]))
    except (RuntimeError, ValueError):
        return None
    sources = str((root / package["path"] / "Sources").resolve()) + os.sep
    files = {f["path"]: f for t in report.get("targets", []) for f in t.get("files", [])
             if str(Path(f.get("path", "")).resolve()).startswith(sources)}
    executable = sum(f.get("executableLines", 0) for f in files.values())
    if not executable:
        print(f"coverage: no file under {package['path']}/Sources in the report", flush=True)
        return None
    return sum(f.get("coveredLines", 0) for f in files.values()), executable


def report_coverage(key, lines, root=ROOT, env=os.environ):
    """Prints the package's line coverage, adds it to the job summary in CI, and writes COVERAGE_DIR/<key>.json.

    Summary and artifact writes are advisory. The SDK minimum uses the in-memory line counts.
    """
    if not lines or not lines[1]:
        if key == "swift-sdk":
            raise SystemExit(f"test ({key}) cannot check line coverage: no data for the package target")
        print(f"test ({key}) coverage: no data for the package target", flush=True)
        return
    covered, executable = lines
    text = f"test ({key}) line coverage: {100 * covered / executable:.2f}% ({covered}/{executable})"
    print(text, flush=True)
    try:
        if env.get("GITHUB_STEP_SUMMARY"):
            with open(env["GITHUB_STEP_SUMMARY"], "a") as summary:
                summary.write(text + "\n")
    except OSError as error:
        print(f"test ({key}) coverage: could not write the job summary: {error}", flush=True)
    try:
        path = root / COVERAGE_DIR / f"{key}.json"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps({"package": key, "coveredLines": covered, "executableLines": executable}) + "\n")
    except OSError as error:
        print(f"test ({key}) coverage: could not write {COVERAGE_DIR}/{key}.json: {error}", flush=True)
    if key == "swift-sdk" and 100 * covered < SWIFT_SDK_MIN_LINE_COVERAGE * executable:
        raise SystemExit(f"{text} is below the {SWIFT_SDK_MIN_LINE_COVERAGE}% minimum")


def write_sonar_coverage(results, key, package, root=ROOT):
    """Convert Xcode's line counts to SonarCloud Generic Coverage with repository-relative source paths."""
    sources = (root / package["path"] / "Sources").resolve()
    report = ElementTree.Element("coverage", version="1")
    current_file = None
    for line in run(["xcrun", "xccov", "view", "--archive", results], cwd=root).splitlines():
        if line.startswith("/") and line.endswith(":"):
            source = Path(line[:-1]).resolve()
            current_file = None
            if source.is_relative_to(sources) and source.suffix == ".swift":
                current_file = ElementTree.SubElement(report, "file", path=source.relative_to(root.resolve()).as_posix())
        elif current_file is not None:
            match = re.match(r"\s*(\d+):\s+(\d+)(?:\s|$)", line)
            if match:
                number, hits = match.groups()
                ElementTree.SubElement(current_file, "lineToCover", lineNumber=number,
                                       covered="true" if int(hits) else "false")

    if report.find(".//lineToCover") is None:
        raise ValueError("Xcode archive has no executable lines for the package")
    path = root / COVERAGE_DIR / f"{key}.xml"
    path.parent.mkdir(parents=True, exist_ok=True)
    ElementTree.ElementTree(report).write(path, encoding="utf-8", xml_declaration=True)


def clear_coverage(key, root=ROOT):
    """Remove earlier reports so a test run without coverage cannot leave stale data."""
    for extension in ("json", "xml"):
        try:
            (root / COVERAGE_DIR / f"{key}.{extension}").unlink(missing_ok=True)
        except OSError as error:
            print(f"test ({key}) coverage: could not remove the earlier report: {error}", flush=True)

def warm_up(simulator, root=ROOT, limit=600):
    """A test's first UIScreen use waits until SpringBoard registers new processes, which can lag on a fresh simulator."""
    run(["xcrun", "simctl", "bootstatus", simulator, "-b"], cwd=root)
    start = time.monotonic()
    while time.monotonic() - start < limit:
        try:
            subprocess.run(["xcrun", "simctl", "launch", simulator, "com.apple.Preferences"],
                           cwd=root, check=True, capture_output=True, timeout=60)
            subprocess.run(["xcrun", "simctl", "terminate", simulator, "com.apple.Preferences"],
                           cwd=root, capture_output=True, timeout=60)
            print(f"Simulator warm-up: Settings launched after {time.monotonic() - start:.0f} s", flush=True)
            return
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
            time.sleep(5)
    print(f"Simulator warm-up: Settings did not launch in {limit} s; the tests run anyway", flush=True)


def test(keys=None, root=ROOT, env=os.environ):
    """iOS Simulator tests per package (D22), the same command as CI's `test (<key>)` job."""
    packages = inventory(root)
    if not (root / "Package.swift").exists():
        if keys:
            raise ValueError("There is no root Package.swift, so there are no package tests")
        print("No root Package.swift yet: no package tests to run.")
        return
    unknown = sorted(set(keys or []) - set(packages))
    if unknown:
        raise ValueError(f"Unknown package: {', '.join(unknown)} (known: {', '.join(packages) or 'none'})")
    data = manifest(root)
    simulator = run([PICK_SIMULATOR], cwd=root)
    warm_up(simulator, root)
    for key in keys or packages:
        clear_coverage(key, root)
        with tempfile.TemporaryDirectory(prefix=f"test-{key}-") as temp:
            results = Path(temp) / "results.xcresult"
            measure = env.get(COVERAGE_ENV) == "1"
            command = test_command(data, key, packages[key], simulator, results, coverage=measure)
            print(f"test ({key}): {' '.join(command)}", flush=True)
            with test_scheme(data, key, packages[key], root):
                failed = subprocess.run(command, cwd=root).returncode
            if failed:
                print(f"test ({key}) failures:", *[f"  {line}" for line in failures(results)], sep="\n", flush=True)
                raise SystemExit(f"test ({key}) failed")
            if measure:
                report_coverage(key, coverage(results, packages[key], root), root)
                try:
                    write_sonar_coverage(results, key, packages[key], root)
                except (RuntimeError, ValueError, OSError) as error:
                    print(f"test ({key}) coverage: could not write SonarCloud XML: {error}", flush=True)
        print(f"test ({key}) passed", flush=True)


def manifest_problems(data, package, packages):
    """Problems in an exported manifest (`swift package dump-package` of the export)."""
    problems = []
    expected = []
    for value in package["platforms"]:
        name, major, minor = PLATFORM.fullmatch(value).groups()
        expected.append((name.lower(), f"{major}.{minor or 0}"))
    actual = [(p["platformName"].lower(), p["version"]) for p in data.get("platforms") or []]
    if sorted(actual) != sorted(expected):
        problems.append(f"platforms {actual} differ from the inventory {expected}")
    identities = []
    for dependency in data["dependencies"]:
        if "sourceControl" not in dependency:
            problems.append(f"non-Git package dependency (local path?): {sorted(dependency)}")
            continue
        source = dependency["sourceControl"][0]
        identities.append(source["identity"])
        if not source["location"].get("remote"):
            problems.append(f"{source['identity']} is not a remote URL")
    wanted = sorted({v["identity"] for v in package.get("vendors", [])}
                    | {packages[p["package"]]["repository"].lower()
                       for p in package.get("policies", {}).values() if p.get("mode") == "external"})
    if sorted(identities) != wanted:
        problems.append(f"package dependencies {sorted(identities)} differ from one per vendor/SDK {wanted}")
    return problems


def unpublished_dependencies(package, root=ROOT):
    """External packages whose required tag (sdkMinimum) is not public yet; the build then waits for release."""
    missing = []
    for policy in package.get("policies", {}).values():
        if policy.get("mode") == "external":
            tag = f"refs/tags/{package['sdkMinimum']}"
            if not run(["git", "ls-remote", "--tags", url(policy["package"], root), tag], env=anonymous_env()):
                missing.append(f"{policy['package']} {package['sdkMinimum']}")
    return missing


def export_check(key, root=ROOT):
    """Export to a temporary folder, check the generated manifest, then build it for iOS (generic device)."""
    packages = inventory(root)
    package = packages[key]
    version = (root / package["path"] / "version.txt").read_text().strip()
    with tempfile.TemporaryDirectory(prefix=f"export-{key}-") as temp:
        stage = Path(temp) / "export"
        export(key, version, stage, root, preview=True)
        data = json.loads(run(["swift", "package", "dump-package"], cwd=stage, env=anonymous_env()))
        problems = manifest_problems(data, package, packages)
        if problems:
            raise ValueError(f"export ({key}) manifest:\n" + "\n".join(problems))
        print(f"export ({key}) {version}: manifest has the inventory platforms and one package per vendor")
        ios = [p for p in package["platforms"] if p.split()[0] == "iOS"]
        if not ios:
            raise ValueError(f"{key}: PR CI builds iOS only (D22), but the package declares no iOS platform")
        waiting = unpublished_dependencies(package, root)
        if waiting:
            print(f"::warning::export ({key}): skipped the iOS build until {', '.join(waiting)} is published")
            return
        platform_builds(stage, {"target": package["target"], "platforms": ios}, Path(temp) / "state")
        print(f"export ({key}): generic iOS build passed")


def entry(key, root=ROOT):
    packages = inventory(root)
    if key not in packages:
        raise ValueError(f"Unknown package: {key} (known: {', '.join(packages) or 'none'})")
    return packages[key]


def xcode_env(key=None, root=ROOT):
    """`DEVELOPER_DIR=<path>` for $GITHUB_ENV: the package's `xcode` in release/packages.json, else DEFAULT_XCODE."""
    name = key or "default"
    version = entry(key, root).get("xcode", DEFAULT_XCODE) if key else DEFAULT_XCODE
    path = DEVELOPER_DIR.format(version)
    if not Path(path).is_dir():
        raise ValueError(f"{name}: Xcode {version} is not installed at {path}")
    print(f"xcode ({name}): {path}", file=sys.stderr)
    return f"DEVELOPER_DIR={path}"


def lint(paths=None, root=ROOT, strict=False, reporter=None):
    """SwiftLint with the root .swiftlint.yml; `paths=None` lints the repository. Nothing to lint is a pass."""
    if paths is not None and not paths:
        print("No changed Swift files to lint.")
        return 0
    command = ["swiftlint", "lint", "--quiet", *(["--strict"] if strict else []),
               *(["--reporter", reporter] if reporter else []),
               *(["--force-exclude", *paths] if paths else [])]
    try:
        result = subprocess.run(command, cwd=root, text=True, capture_output=True)
    except FileNotFoundError:
        raise SystemExit("SwiftLint is not installed: brew install swiftlint")
    if result.returncode and "No lintable files found" in result.stdout + result.stderr:
        print("No Swift files to lint (all excluded by .swiftlint.yml).")
        return 0
    sys.stdout.write(result.stdout)
    sys.stderr.write(result.stderr)
    if not result.returncode:
        print(f"SwiftLint passed ({len(paths)} changed files)." if paths else "SwiftLint passed.")
    return result.returncode


def changed_swift(base, root=ROOT):
    """Changed, uncommitted and untracked .swift files that still exist."""
    paths = set(git(root, "diff", "--name-only", git(root, "merge-base", base, "HEAD")).splitlines())
    paths |= set(git(root, "ls-files", "--others", "--exclude-standard").splitlines())
    return sorted(p for p in paths if p.endswith(".swift") and (root / p).is_file())


def scope_warnings(title, paths, packages):
    """D16: the title scope is cosmetic; warn (never fail) when it names a package the PR does not touch."""
    match = TITLE.match(title)
    if not match:
        return []
    warnings = []
    for scope in (s.strip() for s in match["scope"].split(",")):
        if scope in packages and not any(p.startswith(packages[scope]["path"] + "/") for p in paths):
            warnings.append(f"The PR title scope ({scope}) names package {scope}, but the PR changes nothing under "
                            f"{packages[scope]['path']}/. Folders decide what releases; fix the scope or drop it.")
    return warnings


def failed_needs(needs):
    """ci-ok: every needed job must succeed or be skipped (empty matrix); failed or cancelled fails."""
    return sorted(name for name, value in needs.items() if value.get("result") not in ("success", "skipped"))


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("matrix", help="package keys as JSON")
    command = commands.add_parser("test", help="iOS Simulator tests")
    command.add_argument("--package", action="append")
    commands.add_parser("export-check", help="export, manifest check and iOS build").add_argument(
        "--package", required=True)
    command = commands.add_parser("xcode", help="DEVELOPER_DIR line for $GITHUB_ENV (without --package: the default)")
    command.add_argument("--package")
    command.add_argument("--root", type=Path, default=ROOT)
    command = commands.add_parser("runner", help="runner=<image> line for $GITHUB_OUTPUT")
    command.add_argument("--package", required=True)
    command.add_argument("--root", type=Path, default=ROOT)
    command = commands.add_parser("lint", help="SwiftLint on changed files, or --all")
    command.add_argument("--base", default="origin/main")
    command.add_argument("--all", action="store_true")
    command.add_argument("--strict", action="store_true")
    command.add_argument("--reporter")
    command = commands.add_parser("scope-hint", help="warning-only PR title scope check")
    command.add_argument("--title", required=True)
    command.add_argument("--base", required=True)
    command.add_argument("--head", required=True)
    commands.add_parser("ci-ok", help="fail unless every job in $NEEDS succeeded or was skipped")
    args = parser.parse_args(argv)
    if args.command == "matrix":
        print(json.dumps(matrix(), separators=(",", ":")))
    elif args.command == "test":
        test(args.package)
    elif args.command == "export-check":
        export_check(args.package)
    elif args.command == "xcode":
        print(xcode_env(args.package, args.root))
    elif args.command == "runner":
        print(f"runner={runner(entry(args.package, args.root))}")
    elif args.command == "lint":
        return lint(None if args.all else changed_swift(args.base), strict=args.strict, reporter=args.reporter)
    elif args.command == "scope-hint":
        try:
            paths = git(ROOT, "diff", "--name-only", f"{args.base}...{args.head}").splitlines()
            for warning in scope_warnings(args.title, paths, inventory()):
                print("::warning title=PR title scope::" + warning)
        except Exception as error:  # Warning only (D16): never fail the PR on this hint.
            print(f"::warning title=PR title scope::scope check skipped: {error}")
    elif args.command == "ci-ok":
        needs = json.loads(os.environ["NEEDS"])
        for name, value in sorted(needs.items()):
            print(f"{name}: {value.get('result')}")
        failed = failed_needs(needs)
        if failed:
            print("::error::Required jobs did not pass: " + ", ".join(failed))
            return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
