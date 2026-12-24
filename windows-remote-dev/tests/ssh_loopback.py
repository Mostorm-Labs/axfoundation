"""Exercise SSH, SCP and SFTP using a dedicated loopback Win32 OpenSSH server."""

import base64
import csv
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile

from integration import RELEASE, SCRATCH_BASE, SOURCE, VERSION, WindowsIntegration, digest, invoke, ps_literal, wait_for


def check(result):
    if result.returncode:
        raise RuntimeError(f"Fixture command exited {result.returncode}: {result.stderr}")
    return result.stdout


def socket_ready(port):
    with socket.socket() as probe:
        probe.settimeout(0.1)
        return probe.connect_ex(("127.0.0.1", port)) == 0


def run(scratch):
    with socket.socket() as port_reservation:
        port_reservation.bind(("127.0.0.1", 0))
        port = port_reservation.getsockname()[1]
    openssh = Path(os.environ["SystemRoot"]) / "System32" / "OpenSSH"
    git_ssh = Path(shutil.which("git")).parent.parent / "usr" / "bin" / "ssh.exe"
    command_client = git_ssh if git_ssh.is_file() else openssh / "ssh.exe"
    user = os.environ["USERNAME"].lower()
    sid = next(csv.reader(invoke("whoami", "/user", "/fo", "csv", "/nh").stdout.splitlines()))[1]
    host_key, client_key = (scratch / name for name in ("host-key", "client-key"))
    for key in (host_key, client_key):
        invoke(openssh / "ssh-keygen.exe", "-q", "-t", "ed25519", "-N", "", "-f", key)
        invoke("icacls.exe", key, "/inheritance:r", "/grant:r", f"*{sid}:(F)", "*S-1-5-18:(F)", "*S-1-5-32-544:(F)")
    keys = scratch / "authorized_keys"
    shutil.copyfile(client_key.with_suffix(".pub"), keys)
    invoke("icacls.exe", keys, "/inheritance:r", "/grant:r", f"*{sid}:(F)", "*S-1-5-18:(F)", "*S-1-5-32-544:(F)")
    known_hosts = scratch / "known_hosts"
    public_host = " ".join(host_key.with_suffix(".pub").read_text().split()[:2])
    known_hosts.write_text(f"[127.0.0.1]:{port} {public_host}\n", encoding="ascii")
    daemon_config = scratch / "sshd_config"
    daemon_config.write_text(
        f'Port {port}\nListenAddress 127.0.0.1\nHostKey "{host_key.as_posix()}"\n'
        f'PidFile "{(scratch / "sshd.pid").as_posix()}"\nAuthorizedKeysFile "{keys.as_posix()}"\n'
        f'AllowUsers {user}\nAuthenticationMethods publickey\nStrictModes yes\nPasswordAuthentication no\n'
        f'Subsystem sftp "{(openssh / "sftp-server.exe").as_posix()}"\n', encoding="ascii",
    )
    empty = scratch / "empty_known_hosts"
    empty.touch()
    client_config = scratch / "ssh_config"
    client_config.write_text(
        f'Host fixture\n HostName 127.0.0.1\n Port {port}\n User {user}\n'
        f' IdentityFile "{client_key.as_posix()}"\n UserKnownHostsFile "{known_hosts.as_posix()}"\n'
        f' GlobalKnownHostsFile "{empty.as_posix()}"\n StrictHostKeyChecking yes\n IdentitiesOnly yes\n BatchMode yes\n',
        encoding="ascii",
    )
    log = scratch / "sshd.log"
    check(invoke(openssh / "sshd.exe", "-t", "-f", daemon_config, check=False))
    daemon = subprocess.Popen([openssh / "sshd.exe", "-D", "-E", log, "-f", daemon_config], creationflags=subprocess.CREATE_NO_WINDOW)
    try:
        if not wait_for(lambda: socket_ready(port), 10):
            raise RuntimeError("Isolated SSH listener did not start")

        def remote(script):
            code = "$ErrorActionPreference = 'Stop'; $ProgressPreference = 'SilentlyContinue'; " + script
            encoded = base64.b64encode(code.encode("utf-16-le")).decode("ascii")
            try:
                return check(invoke(command_client, "-n", "-T", "-F", client_config, "fixture",
                                    "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand " + encoded, check=False, timeout=30))
            except subprocess.TimeoutExpired as error:
                raise RuntimeError(f"SSH command timed out. Output {error.stdout!r}, errors {error.stderr!r}") from None

        transfer = scratch / "received"
        remote(f"[void][IO.Directory]::CreateDirectory({ps_literal(transfer)})")
        if remote("[Console]::WriteLine('ready')").strip() != "ready":
            raise AssertionError("SSH launcher did not return command output")
        output = scratch / "assets"
        invoke(sys.executable, SOURCE / "tools" / "build_release.py", "build", "--output", output)
        archive = output / RELEASE
        hash_value = digest(archive)
        invoke(sys.executable, SOURCE / "tools" / "build_release.py", "verify", archive, "--sha256", hash_value)
        scp_path = (transfer / "via-scp.zip").as_posix()
        check(invoke(openssh / "scp.exe", "-F", client_config, archive, f"fixture:{scp_path}", check=False))
        batch = scratch / "sftp.batch"
        sftp_path = (transfer / "via-sftp.zip").as_posix()
        batch.write_text(f'put "{archive.as_posix()}" "/{sftp_path}"\n', encoding="ascii")
        check(invoke(openssh / "sftp.exe", "-F", client_config, "-b", batch, "fixture", check=False))
        if not all(digest(path) == hash_value for path in (transfer / "via-scp.zip", transfer / "via-sftp.zip")):
            raise AssertionError("Transferred package hash differs")
        print("PASS verified archive transferred by SCP and SFTP over loopback SSH")

        bundle, device, registration = (scratch / name for name in ("bundle", "custom-device", "registration"))
        remote_hash = f"(Get-FileHash -LiteralPath {ps_literal(transfer / 'via-scp.zip')} -Algorithm SHA256).Hash"
        bootstrap = bundle / "bootstrap.ps1"
        remote(f"if ({remote_hash} -ne '{hash_value}') {{ exit 5 }}; "
               f"Add-Type -AssemblyName System.IO.Compression.FileSystem; [IO.Compression.ZipFile]::ExtractToDirectory({ps_literal(transfer / 'via-scp.zip')}, {ps_literal(bundle)})")
        initial = remote(f"& {ps_literal(bootstrap)} -ExpectedVersion {VERSION} -Root {ps_literal(device)} -RegistrationDirectory {ps_literal(registration)} -Json; exit $LASTEXITCODE")
        if str(device).replace("\\", "\\\\") not in initial:
            raise AssertionError("SSH bootstrap did not report the installed root")
        discovered = remote(f"& {ps_literal(bootstrap)} -ExpectedVersion {VERSION} -RegistrationDirectory {ps_literal(registration)} -Json; exit $LASTEXITCODE")
        if str(device).replace("\\", "\\\\") not in discovered:
            raise AssertionError("Reconnect did not discover custom root")

        fixture = WindowsIntegration()
        fixture.case = scratch
        repository, commit = fixture.repository()
        workspace = device / "tools" / "axfoundation" / VERSION / "workspace.ps1"
        args = f"-Project sample -RegistrationDirectory {ps_literal(registration)}"
        git_path = Path(shutil.which("git")).parent
        cmake_path = Path(shutil.which("cmake")).parent
        ninja_path = Path(shutil.which("ninja")).parent
        path = f"$env:Path = {ps_literal(f'{git_path};{cmake_path};{ninja_path};')} + $env:Path; "
        ensure = f"& {ps_literal(workspace)} -Action Ensure {args} -Repository {ps_literal(repository)} -ExpectedCommit {commit}"
        remote(path + ensure + " -Task main -Branch main -Json; exit $LASTEXITCODE")
        remote(path + ensure + " -Task ssh-task -Branch ssh-fixture -Json; exit $LASTEXITCODE")
        build = (f"$build = & {ps_literal(workspace)} -Action Build {args} -Task ssh-task -Target demo -Platform windows "
                 "-Architecture x64 -Configuration release -Generator Ninja -Toolchain fixture -Json | ConvertFrom-Json; "
                 "if ($LASTEXITCODE) { exit $LASTEXITCODE }; ")
        remote(path + build + "cmake -S $build.build.source -B $build.build.path -G Ninja; if ($LASTEXITCODE) { exit $LASTEXITCODE }; "
               "cmake --build $build.build.path; exit $LASTEXITCODE")
        output = remote(path + build + "cmake --build $build.build.path; exit $LASTEXITCODE")
        task_dirs = list((device / "worktrees" / "sample").iterdir())
        if "no work to do" not in output.lower() or [entry.name for entry in task_dirs] != ["ssh-task"]:
            raise AssertionError("Reconnect did not reuse the source and build outputs")
        print("PASS fresh remote bootstrap, independent SSH reconnect and real incremental CMake/Ninja build")
    finally:
        if daemon.poll() is None:
            daemon.terminate()
            daemon.wait(timeout=15)


if __name__ == "__main__":
    directory = Path(tempfile.mkdtemp(prefix="axf3-ssh-", dir=SCRATCH_BASE)).resolve(strict=True)
    try:
        run(directory)
    finally:
        WindowsIntegration.remove_owned_tree(directory)
