"""Run the public scripts against independent fixtures on Windows PowerShell 5.1."""

from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from zipfile import ZipFile


SOURCE = Path(__file__).resolve().parents[1]
POWERSHELL = ["powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass"]
VERSION = json.loads((SOURCE / "version.json").read_text(encoding="utf-8"))["version"]
RELEASE = f"axfoundation-windows-remote-dev-{VERSION}.zip"
SCRATCH_BASE = Path(os.environ.get("AXFOUNDATION_TEST_SCRATCH", tempfile.gettempdir())).resolve(strict=True)


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def invoke(*args, check=True, timeout=120):
    return subprocess.run([str(arg) for arg in args], capture_output=True, text=True, encoding="utf-8",
                          errors="replace", check=check, timeout=timeout)


def ps_literal(value):
    return "'" + str(value).replace("'", "''") + "'"


def wait_for(predicate, seconds=20):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if predicate():
            return True
        time.sleep(0.01)
    return False


class WindowsIntegration(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.scratch = Path(tempfile.mkdtemp(prefix="axf3-", dir=SCRATCH_BASE)).resolve(strict=True)
        cls.addClassCleanup(cls.remove_owned_tree, cls.scratch)
        cls.bundle = cls.scratch / "bundle"
        cls.builder = SOURCE / "tools" / "build_release.py"
        for folder in ("package-a", "package-b"):
            invoke(sys.executable, cls.builder, "build", "--output", cls.scratch / folder)
        cls.archive = cls.scratch / "package-a" / RELEASE
        if digest(cls.archive) != digest(cls.scratch / "package-b" / RELEASE):
            raise AssertionError("Bundle builds are not byte-identical")
        cls.bundle_hash = digest(cls.archive)
        invoke(sys.executable, cls.builder, "verify", cls.archive, "--sha256", cls.bundle_hash)
        with ZipFile(cls.archive) as archive:
            archive.extractall(cls.bundle)

    @staticmethod
    def remove_owned_tree(path):
        if os.environ.get("AXFOUNDATION_TEST_KEEP") == "1":
            print(f"Fixture retained under {path}")
            return
        if path.resolve(strict=True).parent != SCRATCH_BASE or not path.name.startswith("axf3-"):
            raise RuntimeError("Refusing to remove a non-fixture directory")
        def remove_read_only_fixture(operation, filename, exception_info):
            item = Path(filename)
            details = item.lstat()
            if (not isinstance(exception_info[1], PermissionError) or not stat.S_ISREG(details.st_mode) or
                    details.st_file_attributes & stat.FILE_ATTRIBUTE_REPARSE_POINT or not item.resolve().is_relative_to(path)):
                raise exception_info[1]
            item.chmod(stat.S_IWRITE)
            operation(filename)

        shutil.rmtree(path, onerror=remove_read_only_fixture)

    def setUp(self):
        self.case = self.scratch / self._testMethodName.removeprefix("test_")
        self.case.mkdir()
        self.device = self.case / "device root"
        self.registration = self.case / "registration"
        self.installed = self.device / "tools" / "axfoundation" / VERSION

    def tool_command(self, name, *args, bundle=None, registration=None, json_output=True):
        program = (bundle or self.installed) / f"{name}.ps1"
        command = [*POWERSHELL, "-File", program, "-RegistrationDirectory", registration or self.registration, *args]
        if json_output:
            command.append("-Json")
        return [str(arg) for arg in command]

    def tool(self, name, *args, expected=0, bundle=None, registration=None, json_output=True):
        process = invoke(*self.tool_command(name, *args, bundle=bundle, registration=registration, json_output=json_output), check=False)
        self.assertEqual(process.returncode, expected, f"{name} {args}: {process.stdout}\n{process.stderr}")
        return json.loads(process.stdout) if expected == 0 and json_output else process

    def bootstrap(self, *args, expected=0, registration=None, bundle=None):
        return self.tool("bootstrap", "-ExpectedVersion", VERSION, *args, expected=expected,
                         bundle=bundle or self.bundle, registration=registration)

    def git(self, *args):
        result = invoke("git.exe", *args, check=False)
        self.assertEqual(result.returncode, 0, f"git {args}: {result.stderr}")
        return result.stdout.strip()

    def repository(self):
        remote = self.case / "upstream"
        self.git("init", "-b", "main", remote)
        self.git("-C", remote, "config", "user.name", "Windows Fixture")
        self.git("-C", remote, "config", "user.email", "fixture@example.invalid")
        (remote / "input.txt").write_text("demo data\n", encoding="ascii")
        (remote / "CMakeLists.txt").write_text(
            "cmake_minimum_required(VERSION 3.15)\nproject(Fixture NONE)\n"
            'add_custom_command(OUTPUT demo.txt COMMAND "${CMAKE_COMMAND}" -E copy "${CMAKE_SOURCE_DIR}/input.txt" demo.txt\n'
            '  DEPENDS "${CMAKE_SOURCE_DIR}/input.txt" VERBATIM)\nadd_custom_target(fixture ALL DEPENDS demo.txt)\n',
            encoding="ascii",
        )
        self.git("-C", remote, "add", "--all")
        self.git("-C", remote, "commit", "-m", "Fixture")
        return remote, self.git("-C", remote, "rev-parse", "HEAD")

    def ensure_workspace(self, repository, commit, task, branch):
        return self.tool("workspace", "-Action", "Ensure", "-Project", "sample", "-Task", task,
                         "-Repository", repository, "-Branch", branch, "-ExpectedCommit", commit)

    def test_bootstrap_and_compatibility(self):
        original = self.bootstrap("-Root", self.device)
        config = self.device / ".dev-environment.json"
        before = digest(config)
        repeated = self.bootstrap()
        self.assertEqual(original["root"], repeated["root"])
        self.assertEqual(before, digest(config))
        self.assertEqual([entry.name for entry in (self.device / "tools" / "axfoundation").iterdir()], [VERSION])
        discovery = self.tool("status", "-Discover")
        self.assertEqual(discovery["toolsPath"], str(self.installed))

        conflict = self.case / "conflicting"
        conflict.mkdir()
        (conflict / "cache").write_text("unmanaged", encoding="ascii")
        rejected = self.case / "conflict-reg"
        self.bootstrap("-Root", conflict, registration=rejected, expected=2)
        self.assertFalse(rejected.exists())
        self.assertEqual((conflict / "cache").read_text(), "unmanaged")

        legacy = self.case / "legacy device"
        rules = legacy / "AGENTS.md"
        (legacy / "repos").mkdir(parents=True)
        rules.write_bytes(b"# Locally maintained rules\r\n")
        remote, commit = self.repository()
        bare = self.case / "legacy source"
        self.git("clone", "--no-local", remote, bare)
        invoke(*POWERSHELL, "-Command", f"New-Item -ItemType Junction -Path {ps_literal(legacy / 'repos' / 'sample')} -Target {ps_literal(bare)} | Out-Null")
        legacy_registration = self.case / "legacy-reg"
        self.bootstrap("-Root", legacy, registration=legacy_registration)
        workspace = self.tool("workspace", "-Action", "Ensure", "-Project", "sample", "-Task", "main", "-Branch", "main",
                              "-Repository", remote, "-ExpectedCommit", commit, "-AllowCompatibilityLink",
                              bundle=legacy / "tools" / "axfoundation" / VERSION, registration=legacy_registration)
        self.assertEqual(workspace["workspace"]["source"], str(bare))
        self.assertTrue(workspace["workspace"]["compatibilityLink"])
        self.assertEqual(rules.read_bytes(), b"# Locally maintained rules\r\n")
        self.assertEqual((bare / "input.txt").read_text(), "demo data\n")

    def test_concurrent_and_interrupted_bootstrap(self):
        command = self.tool_command("bootstrap", "-Root", self.device, "-ExpectedVersion", VERSION, bundle=self.bundle)
        with ThreadPoolExecutor(2) as pool:
            runs = list(pool.map(lambda _: invoke(*command, check=False), range(2)))
        self.assertEqual([run.returncode for run in runs], [0, 0], [run.stderr for run in runs])
        self.assertEqual(len(list((self.device / "tools" / "axfoundation").iterdir())), 1)

        # A larger authentic fixture bundle gives the test time to stop the installer during its copy.
        interrupt = self.case / "interrupted"
        registration = self.case / "interrupted-reg"
        bundle = self.case / "interrupt-bundle"
        shutil.copytree(self.bundle, bundle)
        padding = bundle / "templates" / "interruption-test.dat"
        with padding.open("wb") as stream:
            stream.truncate(64 * 1024 * 1024)
        manifest_path = bundle / "release.json"
        manifest = json.loads(manifest_path.read_text())
        manifest["files"].append({"path": padding.relative_to(bundle).as_posix(), "bytes": padding.stat().st_size, "sha256": digest(padding)})
        manifest_path.write_text(json.dumps(manifest), encoding="ascii")
        command = self.tool_command("bootstrap", "-ExpectedVersion", VERSION, "-Root", interrupt, bundle=bundle, registration=registration)
        child = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            staging = interrupt / "tools" / "axfoundation"
            self.assertTrue(wait_for(lambda: list(staging.glob(".incoming-*"))), "installer did not reach the staging directory")
            child.kill()
            child.communicate(timeout=20)
            self.assertFalse((interrupt / ".dev-environment.json").exists())
        finally:
            if child.poll() is None:
                child.kill()
                child.communicate(timeout=20)
        resumed = self.bootstrap(registration=registration, bundle=bundle)
        self.assertEqual(resumed["root"], str(interrupt))
        self.assertEqual([entry.name for entry in staging.iterdir() if not entry.name.startswith('.')], [VERSION])

    def test_version_upgrade_and_integrity(self):
        self.bootstrap("-Root", self.device)
        config_path = self.device / ".dev-environment.json"
        original = json.loads(config_path.read_text())
        original["local"]["diskGiB"]["warn"] = 42
        config_path.write_text(json.dumps(original), encoding="ascii")
        other = self.case / "upgrade-fixture"
        shutil.copytree(self.bundle, other)
        (other / "tools").mkdir()
        shutil.copy2(self.builder, other / "tools" / self.builder.name)
        version_file = other / "version.json"
        version = json.loads(version_file.read_text())
        version["version"] = "99.0.0"
        version_file.write_text(json.dumps(version), encoding="ascii")
        invoke(sys.executable, other / "tools" / self.builder.name, "build", "--output", self.case)
        candidate = self.case / "candidate"
        with ZipFile(self.case / "axfoundation-windows-remote-dev-99.0.0.zip") as archive:
            archive.extractall(candidate)
        self.tool("bootstrap", "-ExpectedVersion", "99.0.0", bundle=candidate, expected=2)
        self.tool("bootstrap", "-ExpectedVersion", "99.0.0", "-Upgrade", bundle=candidate)
        self.assertEqual(self.tool("status", "-Discover", bundle=self.bundle)["toolVersion"], "99.0.0")
        self.tool("bootstrap", "-Action", "Rollback", bundle=candidate)
        rolled_back = json.loads(config_path.read_text())
        self.assertEqual(rolled_back["toolVersion"], VERSION)
        self.assertEqual(rolled_back["local"]["diskGiB"]["warn"], 42)
        with (candidate / "templates" / "device" / "AGENTS.md").open("ab") as rules:
            rules.write(b"fixture modification")
        self.tool("bootstrap", "-ExpectedVersion", "99.0.0", "-Upgrade", bundle=candidate, expected=5)
        self.assertEqual(invoke(sys.executable, self.builder, "verify", self.archive, "--sha256", "0" * 64, check=False).returncode, 1)

    def test_workspace_build_status_and_cleanup(self):
        self.bootstrap("-Root", self.device)
        remote, commit = self.repository()
        self.ensure_workspace(remote, commit, "main", "main")
        one = self.ensure_workspace(remote, commit, "one", "fixture-one")
        two = self.ensure_workspace(remote, commit, "two", "fixture-two")
        self.assertNotEqual(one["workspace"]["path"], two["workspace"]["path"])
        args = ("-Action", "Build", "-Project", "sample", "-Task", "one", "-Target", "demo", "-Platform", "windows",
                "-Architecture", "x64", "-Configuration", "Release", "-Generator", "Ninja", "-Toolchain", "fixture-1")
        first = self.tool("workspace", *args)["build"]
        second = self.tool("workspace", *["two" if arg == "one" else arg for arg in args])["build"]
        self.assertNotEqual(first["path"], second["path"])
        self.assertNotEqual(Path(first["path"]).parent, Path(second["path"]).parent)
        if not shutil.which("cmake") or not shutil.which("ninja"):
            self.fail("Run this integration suite with real CMake and Ninja on PATH")
        invoke("cmake", "-S", first["source"], "-B", first["path"], "-G", "Ninja")
        invoke("cmake", "--build", first["path"])
        reconnected = self.tool("workspace", "-Project", "sample", "-Task", "one")["workspace"]
        self.assertEqual(one["workspace"], reconnected)
        self.assertEqual(first["path"], self.tool("workspace", *args)["build"]["path"])
        self.assertIn("no work to do", invoke("cmake", "--build", first["path"]).stdout.lower())
        self.tool("workspace", *["changed" if arg == "fixture-1" else arg for arg in args], expected=3)
        cache = Path(first["path"]) / "CMakeCache.txt"
        original_cache = cache.read_bytes()
        changed_cache = original_cache.replace(first["source"].replace("\\", "/").encode("utf-8"), b"C:/other-fixture")
        self.assertNotEqual(changed_cache, original_cache)
        cache.write_bytes(changed_cache)
        self.tool("workspace", *args, expected=3)
        cache.write_bytes(original_cache)

        in_place = tuple("in-place" if arg == "demo" else "two" if arg == "one" else arg for arg in args)
        self.tool("workspace", *in_place, "-InPlace", "-OutputDirectory", ".git", expected=4)
        inplace_path = Path(self.tool("workspace", *in_place, "-InPlace", "-OutputDirectory", "generated")["build"]["path"])
        self.assertEqual(inplace_path.parent, Path(two["workspace"]["path"]))
        self.tool("cleanup", "-Project", "sample", "-Task", "two", "-Path", inplace_path, "-Apply", "-ConfirmRegenerable", expected=4)

        workspace_path = Path(reconnected["path"])
        dirty = workspace_path / "input.txt"
        dirty.write_text("keep this local edit", encoding="ascii")
        self.assertTrue(self.ensure_workspace(remote, commit, "one", "fixture-one")["workspace"]["dirty"])
        self.tool("workspace", *args, expected=3)
        self.tool("workspace", *args, "-AllowDirty")

        temporary = self.device / "temp" / "sample" / "one"
        target = temporary / "generated.txt"
        target.write_bytes(b"rebuildable fixture")
        outside = self.case / "protected"
        outside.mkdir()
        sentinel = outside / "sentinel.txt"
        sentinel.write_bytes(b"preserve junction target")
        junction = temporary / "legacy"
        invoke(*POWERSHELL, "-Command", f"New-Item -ItemType Junction -Path {ps_literal(junction)} -Target {ps_literal(outside)} | Out-Null")
        symlink = temporary / "legacy-file.txt"
        try:
            os.symlink(sentinel, symlink)
        except OSError as error:
            if error.winerror != 1314:
                raise
            symlink = None
        cleanup_args = ("-Project", "sample", "-Task", "one")
        before = (digest(target), digest(sentinel), digest(dirty))
        preview = self.tool("cleanup", *cleanup_args)
        self.assertFalse(preview["applied"])
        self.assertIn("reparse-point", next(item for item in preview["paths"] if item["kind"] == "temp")["skipReasons"])
        self.assertEqual(before, (digest(target), digest(sentinel), digest(dirty)))
        apply = (*cleanup_args, "-Apply", "-ConfirmRegenerable", "-Path")
        self.tool("cleanup", *apply, temporary, expected=3)
        self.tool("cleanup", *apply, str(temporary) + "\\..\\..\\protected", expected=4)
        self.tool("cleanup", *apply, sentinel, expected=4)
        self.tool("cleanup", *apply, dirty, expected=4)
        self.tool("cleanup", *apply, junction / "sentinel.txt", expected=3)
        if symlink:
            self.tool("cleanup", *apply, symlink, expected=3)

        program = (
            f"$p = {ps_literal(self.installed / 'lock.ps1')}; $r = {ps_literal(self.registration)}; "
            "$lease = & $p -Action Acquire -Scope Workspace -Project sample -Task one -RegistrationDirectory $r -Json | ConvertFrom-Json; "
            f"$work = {ps_literal(self.installed / 'workspace.ps1')}; "
            "try { & $work -Action Ensure -Project sample -Task one -RegistrationDirectory $r -LeaseId $lease.id -Json; "
            '$code = $LASTEXITCODE } finally { & $p -Action Release -Scope Workspace -Project sample -Task one -RegistrationDirectory $r -LeaseId $lease.id | Out-Null }; exit $code'
        )
        held = invoke(*POWERSHELL, "-Command", program)
        self.assertTrue(json.loads(held.stdout)["workspace"]["dirty"])
        locker = subprocess.Popen([*POWERSHELL, "-Command", f"$lock = [IO.File]::Open({ps_literal(target)}, 'Open', 'Read', 'None'); 'READY'; Start-Sleep -Seconds 20"],
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            self.assertEqual(locker.stdout.readline().strip(), "READY")
            self.tool("cleanup", *apply, target, expected=3)
        finally:
            locker.kill()
            locker.communicate(timeout=10)
        self.assertEqual(self.tool("cleanup", *apply, target)["removed"], [str(target)])
        self.assertFalse(target.exists())
        self.assertEqual(before[1:], (digest(sentinel), digest(dirty)))
        self.assertTrue(junction.is_dir())
        if symlink:
            self.assertTrue(symlink.is_symlink())
        built = Path(first["path"]) / "demo.txt"
        self.assertEqual(self.tool("cleanup", *apply, built)["removed"], [str(built)])
        self.assertFalse(built.exists())
        invoke("cmake", "--build", first["path"])
        self.assertTrue(built.exists())
        old_log = self.device / "logs" / "sample" / "one" / "regenerable-fixture.log"
        old_log.write_bytes(b"fixture log")
        self.tool("cleanup", *apply, old_log, expected=3)
        self.tool("cleanup", *apply, old_log, "-AuthorizeHistory")
        self.assertFalse(old_log.exists())
        report = self.tool("status", "-Project", "sample")
        self.assertEqual(len(report["workspaces"]), 3)
        self.assertEqual(len(report["builds"]), 3)
        self.assertTrue(any(entry["path"] == str(built) for build in report["builds"] for entry in build["artifactEntries"]))
        (self.device / "cache" / "fixture" / "1.2.3").mkdir(parents=True)
        doctor = self.tool("doctor")
        self.assertEqual({tool["name"] for tool in doctor["tools"]}, {"Git", "MSVC", "WindowsSDK", "CMake", "Ninja", "Node", "Python", "DotNet"})
        self.assertEqual(doctor["caches"][0]["versions"][0]["version"], "1.2.3")
        config_path = self.device / ".dev-environment.json"
        config = json.loads(config_path.read_text())
        config["local"]["minimumVersions"]["Git"] = "999.0"
        config_path.write_text(json.dumps(config), encoding="ascii")
        failed_doctor = json.loads(self.tool("doctor", "-RequireHealthy", expected=8).stdout)
        self.assertEqual(next(tool for tool in failed_doctor["tools"] if tool["name"] == "Git")["state"], "incompatible")

    def test_foreground_lock_atomic_and_dead_owner_recovery(self):
        self.bootstrap("-Root", self.device)
        processes = [subprocess.Popen([sys.executable, "-c", "import time; time.sleep(90)"]) for _ in range(2)]
        owners = {name: process for name, process in zip(("alpha", "beta"), processes)}
        try:
            def acquire(name):
                command = self.tool_command("lock", "-Action", "Acquire", "-Scope", "Foreground", "-Project", name, "-Task", "demo", "-OwnerPid", owners[name].pid)
                return invoke(*command, check=False)

            with ThreadPoolExecutor(2) as pool:
                results = list(pool.map(acquire, owners))
            self.assertEqual(sorted(result.returncode for result in results), [0, 3], [result.stderr for result in results])
            lease = json.loads(next(result.stdout for result in results if result.returncode == 0))
            args = ("-Scope", "Foreground", "-Project", lease["project"], "-Task", "demo", "-LeaseId", lease["id"])
            self.tool("lock", "-Action", "Heartbeat", *args, "-OwnerPid", owners[lease["project"]].pid)
            self.tool("lock", "-Action", "Recover", *args, expected=3)
            owners[lease["project"]].kill()
            owners[lease["project"]].wait(timeout=5)
            self.tool("lock", "-Action", "Recover", *args)
            self.assertEqual(self.tool("lock"), [])
        finally:
            for process in processes:
                if process.poll() is None:
                    process.kill()
                    process.wait(timeout=5)

    def runtime_package(self, source, version, *, health=0, guard=0, interrupt=False):
        package = self.case / f"pkg-{version}"
        package.mkdir()
        shutil.copy2(source, package / source.name)
        (package / "deps").mkdir()
        (package / "deps" / "fixture.txt").write_bytes(b"test path entry")
        health_script = "param([int]$ProcessId,[string]$RuntimePath,[int]$SessionId)\n"
        health_script += "$ErrorActionPreference = 'Stop'\n$process = Get-Process -Id $ProcessId\n"
        health_script += "if ($process.SessionId -ne $SessionId -or $process.Path -ne (Join-Path $RuntimePath 'FixtureApp.exe')) { exit 11 }\n"
        health_script += "if (($env:Path -split ';')[0] -ne (Join-Path $RuntimePath 'deps')) { exit 12 }\n"
        health_script += "Write-Output 'synthetic-health-output-61'\n"
        if interrupt:
            health_script += f"[IO.File]::WriteAllText({ps_literal(self.case / 'health-started')}, 'ok')\n"
            health_script += f"while (!(Test-Path -LiteralPath {ps_literal(self.case / 'finish-health')})) {{ Start-Sleep -Milliseconds 20 }}\n"
        health_script += f"exit {health}\n"
        (package / "health.ps1").write_text(health_script, encoding="ascii")
        guard_script = "param([int]$ProcessId,[string]$RuntimePath,[int]$SessionId,[string]$Operation)\n"
        guard_script += f"exit {guard}\n"
        (package / "guard.ps1").write_text(guard_script, encoding="ascii")
        files = [{"path": file.relative_to(package).as_posix(), "bytes": file.stat().st_size, "sha256": digest(file)}
                 for file in package.rglob("*") if file.is_file()]
        manifest = {"schemaVersion": 1, "project": "sample", "version": version, "entrypoint": source.name,
                    "arguments": [], "pathEntries": ["deps"], "healthCheck": "health.ps1", "guardCheck": "guard.ps1", "files": files}
        path = package / "runtime-manifest.json"
        path.write_text(json.dumps(manifest), encoding="ascii")
        return package, digest(path)

    def test_runtime_switch_restore_and_interrupted_recovery(self):
        self.bootstrap("-Root", self.device)
        source = self.case / "FixtureApp.exe"
        compile_code = ("Add-Type -TypeDefinition 'public static class FixtureApp { public static void Main() "
                        "{ System.Threading.Thread.Sleep(120000); } }' -OutputType ConsoleApplication "
                        f"-OutputAssembly {ps_literal(source)}")
        invoke(*POWERSHELL, "-Command", compile_code)
        unrelated = subprocess.Popen([source], creationflags=subprocess.CREATE_NO_WINDOW)
        self.addCleanup(lambda: self.stop_own_process(unrelated))
        self.addCleanup(self.stop_runtime_fixtures)
        common = ("-Project", "sample", "-Task", "demo", "-Mode", "Background")
        activate = (*common, "-Activate", "-AuthorizeSwitch")

        def deploy(version, **kwargs):
            package, checksum = self.runtime_package(source, version, **kwargs)
            return (*activate, "-Version", version, "-PackagePath", package, "-ManifestSha256", checksum)

        self.tool("deploy", *deploy("guarded", guard=9), expected=3)
        self.assertIsNone(self.tool("status")["runtime"][0]["state"]["current"])
        first = self.tool("deploy", *deploy("one"))["runtime"]
        self.assertEqual(first["current"]["version"], "one")
        second = self.tool("deploy", *deploy("two"))["runtime"]
        self.assertEqual(second["previous"], "one")
        failure = self.tool("deploy", *deploy("broken", health=9), expected=6)
        self.assertNotIn("synthetic-health-output-61", failure.stdout + failure.stderr)
        recovered = self.tool("status")["runtime"][0]
        self.assertEqual(recovered["state"]["current"]["version"], "two")
        self.assertEqual(recovered["processState"], "running")
        self.assertNotEqual(recovered["state"]["current"]["process"]["pid"], second["current"]["process"]["pid"])
        self.assertEqual(recovered["state"]["previous"], "one")
        self.assertEqual(self.tool("rollback", *common, "-AuthorizeSwitch")["current"]["version"], "one")

        interrupted = subprocess.Popen(self.tool_command("deploy", *deploy("interrupted", interrupt=True)), stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            self.assertTrue(wait_for(lambda: (self.case / "health-started").exists()), "runtime did not reach health hook")
            interrupted.kill()
            (self.case / "finish-health").touch()
            interrupted.communicate(timeout=15)
        finally:
            (self.case / "finish-health").touch()
            if interrupted.poll() is None:
                interrupted.kill()
                interrupted.communicate(timeout=10)
        lock = self.tool("lock")[0]["lock"]
        self.tool("lock", "-Action", "Recover", "-Scope", "Deploy", "-Project", "sample", "-Task", "demo", "-LeaseId", lock["id"])
        rollback = self.tool("rollback", *common, "-Action", "Recover", "-AuthorizeSwitch")
        self.assertEqual(rollback["current"]["version"], "one")
        self.assertIsNone(rollback["pending"])
        self.assertIsNone(unrelated.poll())
        report = self.tool("status")
        self.assertEqual(len(report["backgroundTasks"]), 1)
        deployed = self.device / "runtime" / "sample" / "releases"
        for version in ("one", "two"):
            self.tool("cleanup", "-Project", "sample", "-Task", "demo", "-Apply", "-ConfirmRegenerable", "-Path", deployed / version, expected=4)
            self.assertEqual(digest(deployed / version / source.name), digest(source))
        for file in (self.device / "logs" / "sample" / "demo").glob("*.json"):
            self.assertNotIn("synthetic-health-output-61", file.read_text())

    @staticmethod
    def stop_own_process(process):
        if process.poll() is None:
            process.kill()
            process.wait(timeout=10)

    def stop_runtime_fixtures(self):
        state_path = self.device / ".axfoundation" / "runtime" / "sample" / "state.json"
        if not state_path.exists():
            return
        state = json.loads(state_path.read_text())
        current = state.get("current") or {}
        pending = state.get("pending") or {}
        library = self.installed / "lib"
        for identity in (current.get("process"), pending.get("candidate"), pending.get("restored")):
            if not identity:
                continue
            executable = Path(identity["executable"])
            if self.device not in executable.parents or executable.name != "FixtureApp.exe":
                raise RuntimeError("Refusing to stop a non-fixture process")
            code = (f". {ps_literal(library / 'common.ps1')}; . {ps_literal(library / 'runtime.ps1')}; "
                    f"$identity = {ps_literal(json.dumps(identity))} | ConvertFrom-Json; "
                    f"Stop-DevTrackedRuntime $identity @{{Entry = {ps_literal(executable)}}}")
            invoke(*POWERSHELL, "-Command", code)


if __name__ == "__main__":
    unittest.main(verbosity=2)
