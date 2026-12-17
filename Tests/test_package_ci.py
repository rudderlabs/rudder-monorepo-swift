"""PR CI package jobs and helpers: matrix, simulator choice, test targets, export manifest check, scope hint, ci-ok."""
import contextlib
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from xml.etree import ElementTree
from unittest.mock import patch
from xml.etree import ElementTree

os.environ["GIT_CONFIG_GLOBAL"] = os.devnull  # ignore personal git settings such as tag.gpgsign
os.environ.update(GIT_CONFIG_COUNT="3", GIT_CONFIG_KEY_0="gc.auto", GIT_CONFIG_VALUE_0="0",  # no background gc
                  GIT_CONFIG_KEY_1="gc.autoDetach", GIT_CONFIG_VALUE_1="false",  # racing temp-dir cleanup
                  GIT_CONFIG_KEY_2="maintenance.auto", GIT_CONFIG_VALUE_2="false")
os.environ["GIT_CONFIG_NOSYSTEM"] = "1"

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import inventory_fixture  # noqa: F401,E402  (default package list for tests)
from common import ROOT, load, write_json
from package_ci import (clear_coverage, coverage, failed_needs, failures, main, manifest_problems, matrix, report_coverage, scope_warnings,
                        test_command, test_scheme, test_targets, write_sonar_coverage, xcode_env, DEFAULT_XCODE)

FIXTURE = ROOT / "Tests/Fixtures/demo"
PICK = ROOT / "scripts/ci/pick-simulator.sh"
WORKFLOW = (ROOT / ".github/workflows/ci.yml").read_text()
PUBLISH = (ROOT / ".github/workflows/publish.yml").read_text()


def device(name, udid, available=True):
    return {"name": name, "udid": udid, "isAvailable": available, "state": "Shutdown"}


def runtime(platform, version):
    return f"com.apple.CoreSimulator.SimRuntime.{platform}-{version}"


class SimulatorTests(unittest.TestCase):
    def pick(self, devices):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "devices.json"
            path.write_text(json.dumps({"devices": devices}))
            return subprocess.run([PICK, path], capture_output=True, text=True)

    def test_first_iphone_on_the_newest_ios_runtime_with_an_iphone(self):
        result = self.pick({
            runtime("iOS", "9-3"): [device("iPhone 6s", "OLD")],
            runtime("iOS", "18-0"): [device("iPad Air", "IPAD"), device("iPhone 16", "A"), device("iPhone 16 Pro", "B")],
            runtime("iOS", "18-2"): [device("iPad Pro", "IPAD2"), device("iPhone 16", "GONE", available=False)],
            runtime("iOS", "17-5"): [device("iPhone 15", "C")],
            runtime("tvOS", "27-0"): [device("Apple TV", "TV")],
        })
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "A")

    def test_numeric_versions_and_patch_runtimes(self):
        result = self.pick({runtime("iOS", "9-3"): [device("iPhone 6s", "OLD")],
                            runtime("iOS", "26-0"): [device("iPhone 17", "NEW")],
                            runtime("iOS", "26-0-1"): [device("iPhone Air", "PATCH")]})
        self.assertEqual(result.stdout.strip(), "PATCH")

    def test_no_iphone_fails_with_a_hint(self):
        result = self.pick({runtime("iOS", "18-0"): [device("iPad Air", "IPAD")], runtime("watchOS", "11-0"): []})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("No available iPhone simulator", result.stderr)


class MatrixTests(unittest.TestCase):
    def test_empty_inventory_gives_an_empty_matrix_and_skips_the_package_jobs(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            shutil.copytree(FIXTURE / "release", root / "release")
            (root / "release/packages.json").write_text('{"schemaVersion": 1, "packages": {}}\n')
            # `[]` is exactly what the workflow compares against.
            self.assertEqual(json.dumps(matrix(root), separators=(",", ":")), "[]")
        for job in ("test", "export"):
            block = WORKFLOW.split(f"\n  {job}:\n", 1)[1].split("\n\n  ", 1)[0]
            self.assertIn("needs: packages\n", block)
            self.assertIn(f"if: needs.packages.outputs.{job} != '[]'", block)
            self.assertIn(f"package: ${{{{ fromJSON(needs.packages.outputs.{job}) }}}}", block)
            self.assertIn(f"name: {job} (${{{{ matrix.package }}}})", block)

    def test_fixture_inventory_gives_one_job_per_package_in_allowlist_order(self):
        self.assertEqual(matrix(FIXTURE), ["swift-sdk", "sprig", "firebase"])

    def test_ci_ok_needs_every_gating_job_and_always_runs(self):
        block = WORKFLOW.split("\n  ci-ok:\n", 1)[1].split("\n\n  ", 1)[0]
        self.assertIn("if: always()", block)
        self.assertIn("needs: [packages, policy, lint, test, export]", block)
        jobs = [line[2:-1] for line in WORKFLOW.split("\njobs:\n", 1)[1].splitlines()
                if line.startswith("  ") and not line.startswith("   ") and line.endswith(":")]
        # sonarcloud is advisory: outside ci-ok, so it never changes the required check.
        self.assertEqual(sorted(jobs), sorted(["packages", "policy", "lint", "test", "export", "ci-ok",
                                               "sonarcloud"]))

    def test_sonarcloud_runs_only_when_enabled(self):
        block = WORKFLOW.split("\n  sonarcloud:\n", 1)[1].split("\n\n  ", 1)[0]
        self.assertIn("vars.SONARCLOUD_ENABLED == 'true'", block)

    def test_ci_ok_passes_skipped_and_fails_failed_or_cancelled(self):
        self.assertEqual(failed_needs({"policy": {"result": "success"}, "test": {"result": "skipped"}}), [])
        self.assertEqual(failed_needs({"policy": {"result": "failure"}, "lint": {"result": "success"},
                                       "test": {"result": "cancelled"}}), ["policy", "test"])
        needs = {"packages": {"result": "success"}, "export": {"result": "failure"}}
        os.environ["NEEDS"] = json.dumps(needs)
        self.addCleanup(os.environ.pop, "NEEDS")
        with contextlib.redirect_stdout(io.StringIO()) as output:
            self.assertEqual(main(["ci-ok"]), 1)
        self.assertIn("::error::Required jobs did not pass: export", output.getvalue())
        os.environ["NEEDS"] = json.dumps({"packages": {"result": "success"}, "test": {"result": "skipped"}})
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(main(["ci-ok"]), 0)


DEMO = {"name": "RudderMonorepoSwift", "targets": [
    {"name": "DemoSDK", "type": "regular", "path": "Packages/DemoSDK/Sources/DemoSDK", "dependencies": []},
    {"name": "DemoSprig", "type": "regular", "path": "Integrations/Sprig/Sources/DemoSprig",
     "dependencies": [{"byName": ["DemoSDK", None]}]},
    {"name": "DemoTests", "type": "test", "path": None,
     "dependencies": [{"byName": ["DemoSDK", None]}, {"byName": ["DemoSprig", None]}]},
    {"name": "RudderIntegrationKitTests", "type": "test", "path": "Integrations/Kit/Tests/RudderIntegrationKitTests",
     "dependencies": [{"target": ["RudderIntegrationKit", None]}, {"byName": ["DemoSDK", None]}]},
]}


class TestTargetTests(unittest.TestCase):
    def test_tests_under_the_package_path_win(self):
        self.assertEqual(test_targets(DEMO, {"path": "Integrations/Kit", "target": "RudderIntegrationKit"}),
                         ["RudderIntegrationKitTests"])

    def test_otherwise_tests_that_depend_on_the_package_target(self):
        self.assertEqual(test_targets(DEMO, {"path": "Packages/DemoSDK", "target": "DemoSDK"}),
                         ["DemoTests", "RudderIntegrationKitTests"])
        self.assertEqual(test_targets(DEMO, {"path": "Integrations/Sprig", "target": "DemoSprig"}), ["DemoTests"])

    def test_coverage_counts_only_the_package_sources(self):
        root = Path("/repo")
        report = {"targets": [{"name": "DemoTests", "files": [
            {"path": "/repo/Integrations/Sprig/Sources/DemoSprig/Sprig.swift", "coveredLines": 30, "executableLines": 40},
            {"path": "/repo/Integrations/Sprig/Tests/DemoTests/SprigTests.swift", "coveredLines": 50, "executableLines": 50},
            {"path": "/repo/Shared/Kit/Kit.swift", "coveredLines": 1, "executableLines": 100}]}]}
        package = {"path": "Integrations/Sprig", "target": "DemoSprig"}
        with patch("package_ci.run", return_value=json.dumps(report)):
            self.assertEqual(coverage("r.xcresult", package, root), (30, 40))
        with patch("package_ci.run", return_value=json.dumps({"targets": []})), patch("sys.stdout", new_callable=io.StringIO):
            self.assertIsNone(coverage("r.xcresult", package, root))
        with patch("package_ci.run", side_effect=RuntimeError("Command failed: xcrun ['xccov']")):
            self.assertIsNone(coverage("r.xcresult", package, root))

    def test_sonar_coverage_uses_repository_paths_and_executable_source_lines(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp).resolve()
            package = {"path": "Integrations/Sprig"}
            archive = (
                f"{root}/Integrations/Sprig/Sources/Sprig&Client.swift:\n"
                "  1: *\n  2: 0\n  3: 4 [\n    (3, 4, 0)\n  ]\n"
                f"{root}/Integrations/Sprig/Tests/SprigTests.swift:\n"
                "  1: 5\n"
            )
            with patch("package_ci.run", return_value=archive):
                write_sonar_coverage("r.xcresult", "sprig", package, root)
            report = ElementTree.parse(root / ".build/coverage/sprig.xml").getroot()
            self.assertEqual([file.attrib["path"] for file in report], ["Integrations/Sprig/Sources/Sprig&Client.swift"])
            self.assertEqual([line.attrib for line in report[0]], [
                {"lineNumber": "2", "covered": "false"},
                {"lineNumber": "3", "covered": "true"},
            ])

    def test_report_coverage_prints_summarises_and_writes_json(self):
        with tempfile.TemporaryDirectory() as temp:
            root, summary = Path(temp), Path(temp) / "summary.md"
            with patch("sys.stdout", new_callable=io.StringIO) as out:
                report_coverage("sprig", (30, 40), root, {"GITHUB_STEP_SUMMARY": str(summary)})
                report_coverage("braze", None, root, {})
            self.assertIn("test (sprig) line coverage: 75.00% (30/40)", out.getvalue())
            self.assertIn("test (braze) coverage: no data", out.getvalue())
            self.assertEqual(summary.read_text(), "test (sprig) line coverage: 75.00% (30/40)\n")
            self.assertEqual(json.loads((root / ".build/coverage/sprig.json").read_text()),
                             {"package": "sprig", "coveredLines": 30, "executableLines": 40})
            self.assertFalse((root / ".build/coverage/braze.json").exists())

    def test_sdk_line_minimum_uses_unrounded_counts_and_requires_data(self):
        with tempfile.TemporaryDirectory() as temp, patch("sys.stdout", new_callable=io.StringIO):
            root = Path(temp)
            report_coverage("swift-sdk", (75, 100), root, {})
            with self.assertRaisesRegex(SystemExit, "below the 75% minimum"):
                report_coverage("swift-sdk", (74999, 100000), root, {})
            for lines in (None, (0, 0)):
                with self.assertRaisesRegex(SystemExit, "no data"):
                    report_coverage("swift-sdk", lines, root, {})
            report_coverage("sprig", (1, 100), root, {})

    def test_report_coverage_write_errors_do_not_fail(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root / ".build/coverage/sprig.json").mkdir(parents=True)  # a directory where the file goes
            with patch("sys.stdout", new_callable=io.StringIO) as out:
                report_coverage("sprig", (30, 40), root, {"GITHUB_STEP_SUMMARY": str(root / "missing/summary.md")})
            self.assertIn("could not write the job summary", out.getvalue())
            self.assertIn("could not write .build/coverage/sprig.json", out.getvalue())

    def test_clear_coverage_removes_the_earlier_report(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            report = root / ".build/coverage/sprig.json"
            report.parent.mkdir(parents=True)
            report.write_text("{}")
            clear_coverage("sprig", root)
            self.assertFalse(report.exists())
            clear_coverage("sprig", root)  # no earlier report: nothing to do

    def test_command_uses_the_package_test_scheme_and_the_picked_simulator(self):
        command = test_command(DEMO, "sprig", {"path": "Integrations/Sprig", "target": "DemoSprig"}, "UDID-1", "/tmp/r.xcresult")
        self.assertEqual(command, ["xcodebuild", "test", "-quiet", "-collect-test-diagnostics", "never", "-parallel-testing-enabled", "NO",
                                   "-test-timeouts-enabled", "YES", "-default-test-execution-time-allowance", "120", "-scheme", "package-ci-sprig",
                                   "-destination", "platform=iOS Simulator,id=UDID-1", "-resultBundlePath", "/tmp/r.xcresult",
                                   "-only-testing:DemoTests"])
        with_coverage = test_command(DEMO, "sprig", {"path": "Integrations/Sprig", "target": "DemoSprig"}, "UDID-1",
                                     "/tmp/r.xcresult", coverage=True)
        self.assertEqual(with_coverage[with_coverage.index("-enableCodeCoverage") + 1], "YES")
        self.assertEqual(len(with_coverage), len(command) + 2)
        with self.assertRaisesRegex(ValueError, "no test target"):
            test_command(DEMO, "x", {"path": "Integrations/X", "target": "X"}, "UDID-1", "/tmp/r.xcresult")

    def test_failures_print_each_failed_test_with_its_message(self):
        summary = {"testFailures": [{"testIdentifierString": "AnalyticsTests/testTrack()",
                                     "failureText": "Expectation failed: count == 1\n"}]}
        with patch("package_ci.run", return_value=json.dumps(summary)):
            self.assertEqual(failures("r.xcresult"), ["AnalyticsTests/testTrack(): Expectation failed: count == 1"])
        with patch("package_ci.run", side_effect=RuntimeError("Command failed: xcrun ['xcresulttool']\nno bundle")):
            self.assertEqual(failures("r.xcresult"), ["(no failure details: Command failed: xcrun ['xcresulttool'])"])

    def test_scheme_builds_and_tests_only_the_package_test_targets_and_is_removed_after_the_run(self):
        # `-only-testing` limits what runs, not what builds: the scheme must hold only this package's test targets.
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            folder = root / ".swiftpm/xcode/xcshareddata/xcschemes"
            with test_scheme(DEMO, "swift-sdk", {"path": "Packages/DemoSDK", "target": "DemoSDK"}, root) as name:
                self.assertEqual(name, "package-ci-swift-sdk")
                scheme = ElementTree.parse(folder / "package-ci-swift-sdk.xcscheme").getroot()
                built, tested = ([e.find("BuildableReference").get("BlueprintName") for e in scheme.iter(tag)]
                                 for tag in ("BuildActionEntry", "TestableReference"))
                self.assertEqual(built, ["DemoTests", "RudderIntegrationKitTests"])
                self.assertEqual(tested, ["DemoTests", "RudderIntegrationKitTests"])
                self.assertEqual({e.get("buildForTesting") for e in scheme.iter("BuildActionEntry")}, {"YES"})
                self.assertEqual({e.get("buildForRunning") for e in scheme.iter("BuildActionEntry")}, {"NO"})
            self.assertEqual(list(folder.iterdir()), [])
            with self.assertRaises(RuntimeError):
                with test_scheme(DEMO, "sprig", {"path": "Integrations/Sprig", "target": "DemoSprig"}, root):
                    raise RuntimeError("xcodebuild interrupted")
            self.assertEqual(list(folder.iterdir()), [])

    def test_swiftpm_folder_is_git_ignored(self):
        self.assertIn(".swiftpm/", (ROOT / ".gitignore").read_text().splitlines())


def dump(platforms, dependencies):
    return {"platforms": [{"platformName": n, "version": v, "options": []} for n, v in platforms],
            "dependencies": dependencies}


def remote(identity, location="https://github.com/example/{}.git"):
    return {"sourceControl": [{"identity": identity, "location": {"remote": [{"urlString": location.format(identity)}]},
                               "requirement": {"exact": ["1.0.0"]}}]}


class ExportManifestTests(unittest.TestCase):
    packages = {"swift-sdk": {"repository": "rudder-sdk-swift"}}
    kit = {"platforms": ["iOS 15", "tvOS 15.4"], "policies": {"Core": {"mode": "external", "package": "swift-sdk"}},
           "vendors": [{"identity": "vendor-kit", "product": "A"}, {"identity": "vendor-kit", "product": "B"}]}

    def test_matching_manifest_has_no_problems(self):
        data = dump([("ios", "15.0"), ("tvos", "15.4")],
                    [remote("rudder-sdk-swift"), remote("vendor-kit")])
        self.assertEqual(manifest_problems(data, self.kit, self.packages), [])

    def test_local_path_platforms_and_duplicate_vendor_lines_are_reported(self):
        data = dump([("ios", "16.0")], [remote("rudder-sdk-swift"), remote("vendor-kit"),
                                        remote("vendor-kit"), {"fileSystem": [{"identity": "core", "path": "/x"}]}])
        problems = "\n".join(manifest_problems(data, self.kit, self.packages))
        self.assertIn("platforms", problems)
        self.assertIn("non-Git package dependency", problems)
        self.assertIn("one per vendor/SDK", problems)


class XcodeTests(unittest.TestCase):
    """`xcode` in a package entry selects that Xcode for its CI jobs and release builds (DEVELOPER_DIR)."""
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name) / "source"
        shutil.copytree(FIXTURE / "release", self.root / "release")
        self.apps = Path(temp.name) / "Applications"
        path = self.root / "release/packages.json"
        data = load(path)
        data["packages"]["firebase"].update(xcode="26.2", runner="macos-26")
        write_json(path, data)

    def env(self, key):
        with patch("package_ci.DEVELOPER_DIR", str(self.apps / "Xcode_{}.app/Contents/Developer")), \
                contextlib.redirect_stderr(io.StringIO()):
            return xcode_env(key, self.root)

    def test_package_without_xcode_and_no_package_get_the_default_xcode(self):
        developer = self.apps / f"Xcode_{DEFAULT_XCODE}.app/Contents/Developer"
        developer.mkdir(parents=True)
        self.assertEqual(self.env("sprig"), f"DEVELOPER_DIR={developer}")
        self.assertEqual(self.env(None), f"DEVELOPER_DIR={developer}")

    def test_package_with_xcode_gets_its_developer_dir(self):
        developer = self.apps / "Xcode_26.2.app/Contents/Developer"
        developer.mkdir(parents=True)
        self.assertEqual(self.env("firebase"), f"DEVELOPER_DIR={developer}")

    def test_missing_xcode_or_unknown_package_fails(self):
        with self.assertRaisesRegex(ValueError, "firebase: Xcode 26.2 is not installed at "):
            self.env("firebase")
        with self.assertRaisesRegex(ValueError, "Unknown package: zzz"):
            self.env("zzz")

    def test_runner_line_for_github_output_defaults_to_macos_15(self):
        for key, expected in (("sprig", "runner=macos-15\n"), ("firebase", "runner=macos-26\n")):
            with contextlib.redirect_stdout(io.StringIO()) as output:
                self.assertEqual(main(["runner", "--package", key, "--root", str(self.root)]), 0)
            self.assertEqual(output.getvalue(), expected)
        with self.assertRaisesRegex(ValueError, "Unknown package: zzz"):
            main(["runner", "--package", "zzz", "--root", str(self.root)])
        data = json.loads((self.root / "release/packages.json").read_text())
        data["packages"]["sprig"]["runner"] = "self-hosted"
        (self.root / "release/packages.json").write_text(json.dumps(data))
        with self.assertRaisesRegex(ValueError, "runner must be one of macos-15, macos-26, not 'self-hosted'"):
            main(["runner", "--package", "sprig", "--root", str(self.root)])

    def test_package_jobs_and_the_publication_run_on_the_package_runner(self):
        for job in ("test", "export"):
            text = WORKFLOW.split(f"\n  {job}:\n", 1)[1].split("\n    steps:\n", 1)[0]
            self.assertIn("runs-on: ${{ fromJSON(needs.packages.outputs.runners)[matrix.package] }}", text, job)
        runner, publish = PUBLISH.split("\n  runner:\n", 1)[1].split("\n  publish:\n", 1)
        self.assertIn('python3 scripts/package_ci.py runner --package "$PACKAGE" --root .lab/release-source'
                      ' >> "$GITHUB_OUTPUT"', runner)
        self.assertIn("ref: ${{ inputs.source_sha }}", runner)
        self.assertEqual(runner.split("\n    runs-on:", 1)[0].split("    if: ", 1)[1], publish.split("    if: ", 1)[1].split("\n", 1)[0])
        self.assertIn("needs: runner\n    runs-on: ${{ needs.runner.outputs.runner }}\n", publish)

    def test_package_jobs_and_the_publication_select_the_xcode_before_building(self):
        step = 'python3 scripts/package_ci.py xcode --package "$PACKAGE"'
        for job, build in (("test", "package_ci.py test "), ("export", "package_ci.py export-check ")):
            text = WORKFLOW.split(f"\n  {job}:\n", 1)[1].split("\n  ci-ok:\n" if job == "export" else "\n  export:\n", 1)[0]
            self.assertLess(text.index(step + ' >> "$GITHUB_ENV"'), text.index(build), job)
        self.assertLess(PUBLISH.index(step + ' --root .lab/release-source >> "$GITHUB_ENV"'),
                        PUBLISH.index("python3 scripts/publish.py"))


class ScopeHintTests(unittest.TestCase):
    packages = {"swift-sdk": {"path": "Packages/RudderStackAnalytics"}, "sprig": {"path": "Integrations/Sprig"}}

    def test_scope_naming_an_untouched_package_warns(self):
        warnings = scope_warnings("fix(sprig): skip empty traits", ["Packages/RudderStackAnalytics/Sources/A.swift"],
                                  self.packages)
        self.assertEqual(len(warnings), 1)
        self.assertIn("(sprig)", warnings[0])
        self.assertIn("Integrations/Sprig/", warnings[0])

    def test_touched_unknown_missing_or_invalid_scopes_do_not_warn(self):
        paths = ["Integrations/Sprig/Sources/RudderIntegrationSprig/Sprig.swift"]
        for title in ["fix(sprig): skip empty traits", "feat(sprig)!: drop iOS 14", "ci(release): pin actions",
                      "fix: no scope", "Fix(swift-sdk): not a valid title", "chore(deps): bump"]:
            self.assertEqual(scope_warnings(title, paths, self.packages), [], title)
        # A prefix of the folder name is not the folder.
        self.assertEqual(len(scope_warnings("fix(sprig): x", ["Integrations/SprigLegacy/A.swift"], self.packages)), 1)

    def test_several_scopes_are_checked_one_by_one(self):
        warnings = scope_warnings("feat(swift-sdk,sprig): coordinated", ["Integrations/Sprig/README.md"], self.packages)
        self.assertEqual([w.split(")")[0] for w in warnings], ["The PR title scope (swift-sdk"])

    def test_cli_never_fails(self):
        with contextlib.redirect_stdout(io.StringIO()) as output:
            self.assertEqual(main(["scope-hint", "--title", "fix(swift-sdk): x", "--base", "0" * 40, "--head", "1" * 40]), 0)
        self.assertIn("::warning title=PR title scope::scope check skipped", output.getvalue())


if __name__ == "__main__":
    unittest.main()
