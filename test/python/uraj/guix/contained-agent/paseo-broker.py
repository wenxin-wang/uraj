"""End-to-end broker tests with real namespaces and a fake provider.

Run: SUPERVISOR=/path/to/compiled/paseo-agent-supervisor python3 THIS_FILE
Needs writable cgroup v2 delegation at /sys/fs/cgroup for host tests.
Uses no real credentials, providers or Paseo configuration.
"""

import ctypes
import hashlib
import importlib.util
import json
import os
import select
import signal
import socket
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

BROKER = Path(__file__).resolve().parents[5] / "src/python/uraj/paseo/broker.py"
SPEC = importlib.util.spec_from_file_location("paseo_broker_under_test", BROKER)
broker = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(broker)


def wait_until(predicate, timeout=10):
    deadline = time.monotonic() + timeout
    while not predicate():
        if time.monotonic() > deadline:
            raise TimeoutError("condition did not complete")
        time.sleep(0.02)


class PolicySyntax(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="broker-policy-test-")
        self.root = Path(self.tmp.name)
        self.policy = self.root / "broker-sandbox.json"

    def tearDown(self):
        self.tmp.cleanup()

    def load(self, text, mode=0o600):
        self.policy.write_text(text)
        self.policy.chmod(mode)
        return broker.load_policy(self.policy)

    def test_missing_file_selects_nothing(self):
        self.assertEqual(broker.load_policy(self.policy), [])

    def test_preserve_names(self):
        patterns = self.load(
            '{"preserve": ["HTTP_PROXY", "HTTPS_PROXY",'
            ' "ALL_PROXY", "NO_PROXY"]}\n'
        )
        self.assertEqual(
            [p.pattern for p in patterns],
            ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY"],
        )

    def test_preserve_regexp_and_escaped_quote(self):
        patterns = self.load('{"preserve": ["WANDB_.*", "A\\"B"]}\n')
        self.assertEqual([p.pattern for p in patterns], ["WANDB_.*", 'A"B'])
        self.assertEqual(
            broker.preserved_environment(patterns),
            {
                key: value
                for key, value in os.environ.items()
                if key in ("WANDB_RUN", 'A"B')
            },
        )

    def test_rejected_documents(self):
        cases = [
            '["BROKER_TEST"]\n',
            '{"preserve": "BROKER_TEST"}\n',
            '{"preserve": [42]}\n',
            '{"unknown": ["BROKER_TEST"]}\n',
            '{"preserve": ["A"], "extra": 1}\n',
            '{"preserve": ["["]}\n',
            '{"preserve": [""]}\n',
            "{not json}\n",
        ]
        for text in cases:
            with self.subTest(text=text):
                with self.assertRaises(ValueError):
                    self.load(text)

    def test_rejected_permissions(self):
        with self.assertRaises(ValueError):
            self.load('{"preserve": ["BROKER_TEST"]}\n', mode=0o666)
        real = self.root / "real-policy.json"
        real.write_text('{"preserve": ["BROKER_TEST"]}\n')
        real.chmod(0o600)
        self.policy.unlink()
        self.policy.symlink_to(real)
        with self.assertRaises(ValueError):
            broker.load_policy(self.policy)

    def test_preserved_environment_matches_full_names(self):
        os.environ["POLICY_TEST_EXACT"] = "exact"
        os.environ["POLICY_TEST_PREFIXED"] = "prefixed"
        try:
            patterns = self.load(
                '{"preserve": ["POLICY_TEST_EXACT", "POLICY_TEST_.*X"]}\n'
            )
            preserved = broker.preserved_environment(patterns)
        finally:
            del os.environ["POLICY_TEST_EXACT"]
            del os.environ["POLICY_TEST_PREFIXED"]
        self.assertEqual(preserved["POLICY_TEST_EXACT"], "exact")
        self.assertNotIn("POLICY_TEST_PREFIXED", preserved)


class TierValidation(unittest.TestCase):
    def test_legacy_defaults_and_explicit_tiers(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            message = {
                "version": 1,
                "type": "start",
                "provider": "codex",
                "argv": [],
                "cwd": directory,
                "env": {"PASEO_AGENT_ID": "same-agent"},
            }
            legacy = broker.validate_start_request(message, [root], root)
            self.assertEqual(legacy[5], "daily")
            for tier in ("daily", "system", "host"):
                request = broker.validate_start_request(
                    dict(message, tier=tier), [root], root
                )
                self.assertEqual(request[5], tier)
                self.assertEqual(request[4], legacy[4])
            for tier in ("root", None, [], {}):
                with self.subTest(tier=tier), self.assertRaises(ValueError):
                    broker.validate_start_request(
                        dict(message, tier=tier), [root], root
                    )

    def test_antigravity_is_host_only_and_models_is_a_probe(self):
        with tempfile.TemporaryDirectory() as directory:
            home = Path(directory)
            project = home / "src"
            project.mkdir()
            message = {
                "version": 1,
                "type": "start",
                "provider": "antigravity",
                "tier": "host",
                "argv": ["models"],
                "cwd": str(project),
                "env": {"PASEO_AGENT_ID": "session"},
            }
            for probe_argv in (
                ["models"],
                ["-p", "/usage", "--output-format", "json"],
            ):
                with self.subTest(probe_argv=probe_argv):
                    probe = broker.validate_start_request(
                        dict(message, argv=probe_argv), [project], home
                    )
                    self.assertIsNone(probe[4])
            session = broker.validate_start_request(
                dict(message, argv=["acp"]),
                [project],
                home,
            )
            self.assertEqual(session[2], project)
            self.assertEqual(session[4], ("antigravity", "session"))
            for tier in ("daily", "system"):
                with self.subTest(tier=tier), self.assertRaises(ValueError):
                    broker.validate_start_request(
                        dict(message, tier=tier), [project], home
                    )
            with self.assertRaises(ValueError):
                broker.validate_start_request(message, [], home)

    def test_opencode_runs_only_on_host_from_its_home(self):
        with tempfile.TemporaryDirectory() as directory:
            home = Path(directory)
            server = home / ".paseo/opencode-home"
            server.mkdir(parents=True)
            project = home / "src"
            project.mkdir()
            message = {
                "version": 1,
                "type": "start",
                "provider": "opencode",
                "tier": "host",
                "argv": ["serve", "--port", "4096"],
                "cwd": str(server),
            }
            request = broker.validate_start_request(message, [project], home)
            self.assertEqual(request[2], server)
            for tier in ("daily", "system", None):
                with self.subTest(tier=tier), self.assertRaises(ValueError):
                    broker.validate_start_request(
                        dict(message, tier=tier), [project], home
                    )
            with self.assertRaises(ValueError):
                broker.validate_start_request(
                    dict(message, provider="pi"), [project], home
                )
            for tier in ("daily", "system", "host"):
                request = broker.validate_start_request(
                    dict(message, provider="pi", tier=tier, cwd=str(project)),
                    [project],
                    home,
                )
                self.assertEqual(request[0], "pi")


class Broker(unittest.TestCase):
    def setUp(self):
        # Reap test-owned orphans after intentionally killing the broker.
        self.assertEqual(ctypes.CDLL(None).prctl(36, 1, 0, 0, 0), 0)
        self.tmp = tempfile.TemporaryDirectory(prefix="broker-test-")
        self.root = Path(self.tmp.name)
        self.runtime = self.root / "runtime"
        self.launcher = self.root / "launcher"
        self.launcher.write_text(
            f"#!{sys.executable}\n"
            + """
import os, sys, signal, time
from pathlib import Path
args = sys.argv[2:]
if args == ['--version']:
    print('fake-provider 1.0'); sys.exit(0)
if args == ['echo']:
    print(sys.stdin.readline().strip()); print('diagnostic', file=sys.stderr); sys.exit(7)
if args == ['signal']:
    os.kill(os.getpid(), signal.SIGTERM)
if args == ['leak']:
    if os.fork() == 0:
        os.setsid()
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        while True: time.sleep(1)
    sys.exit(0)
if args == ['hang']:
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    if os.fork() == 0:
        os.setsid()
        if os.fork(): os._exit(0)
        while True: time.sleep(1)
    print('ready', flush=True)
    while True: time.sleep(1)
if args and args[0] == 'env':
    print(os.environ.get(args[1], '<unset>')); sys.exit(0)
sys.exit(99)
"""
        )
        self.launcher.chmod(0o700)
        self.host_binary = self.root / "host-agent"
        self.host_binary.write_text(
            f"#!{sys.executable}\n"
            "import os, signal, sys, time\n"
            "from pathlib import Path\n"
            "if sys.argv[1:] == ['namespaces']:\n"
            "    print(' '.join(os.readlink('/proc/self/ns/' + n) "
            "for n in ('user', 'pid', 'mnt')))\n"
            "elif sys.argv[1:] == ['echo']:\n"
            "    print(sys.stdin.readline().strip()); sys.exit(7)\n"
            "elif sys.argv[1:] == ['temporary']:\n"
            "    print(os.environ.get('TMPDIR', '<unset>'))\n"
            "elif sys.argv[1:] == ['signal']:\n"
            "    os.kill(os.getpid(), signal.SIGTERM)\n"
            "elif sys.argv[1:] == ['hang']:\n"
            "    print('ready', flush=True)\n"
            "    while True: time.sleep(1)\n"
        )
        with self.host_binary.open("a") as script:
            script.write("""
elif sys.argv[1:] == ['detached']:
    root = Path(os.environ['PASEO_EXECUTION_DIRECTORY'])
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    first = os.fork()
    if first == 0:
        os.setsid()
        if os.fork(): os._exit(0)
        membership = next(line[3:] for line in
                          Path('/proc/self/cgroup').read_text().splitlines()
                          if line.startswith('0::'))
        nested = Path('/sys/fs/cgroup') / membership.lstrip('/') / 'nested'
        nested.mkdir()
        (nested / 'cgroup.procs').write_text(str(os.getpid()))
        (root / 'worker.pid').write_text(str(os.getpid()))
        while True: time.sleep(1)
    os.waitpid(first, 0)
    while not (root / 'worker.pid').exists(): time.sleep(.01)
    print('ready', flush=True)
    while not (root / 'finish').exists(): time.sleep(.01)
    sys.exit(7)
""")
        self.host_binary.chmod(0o700)
        self.env = {
            "PATH": "/run/current-system/profile/bin",
            "LANG": "C.UTF-8",
            "BROKER_TEST_ALPHA": "host-alpha",
            "BROKER_TEST_BETA": "host-beta",
            "OPENAI_BROKER_TEST": "host",
        }
        self.prefix = [
            sys.executable,
            str(BROKER),
            "--directory",
            str(self.runtime),
        ]
        self.clients = []
        self.start_server()

    def start_server(self):
        self.server = subprocess.Popen(
            self.prefix
            + [
                "serve",
                "--supervisor",
                os.environ["SUPERVISOR"],
                "--launcher",
                str(self.launcher),
                "--host-cgroup-root",
                str(getattr(self, "cgroup_root", "/sys/fs/cgroup")),
                "--host-codex",
                str(self.host_binary),
                "--root",
                str(self.root),
                "--policy",
                str(self.root / "broker-sandbox.json"),
            ],
            env=self.env,
            stderr=subprocess.PIPE,
        )

        def available():
            if self.server.poll() is not None:
                return True
            try:
                with socket.socket(
                    socket.AF_UNIX, socket.SOCK_SEQPACKET
                ) as peer:
                    peer.settimeout(0.2)
                    peer.connect(str(self.runtime / "connection/socket"))
                    peer.send(b'{"version":1,"type":"status"}')
                    return json.loads(peer.recv(65536)).get("type") == "status"
            except OSError:
                return False

        wait_until(available)
        if self.server.poll() is not None:
            self.fail(self.server.stderr.read().decode())

    def client(self, *args, agent_id=None, env_extra=None, tier="daily"):
        env = dict(self.env)
        if agent_id:
            env["PASEO_AGENT_ID"] = agent_id
        if env_extra:
            env.update(env_extra)
        proc = subprocess.Popen(
            self.prefix + ["client", "--tier", tier, "codex", *args],
            cwd=self.root,
            env=env,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        self.clients.append(proc)
        return proc

    def ready(self, client):
        readable, _, _ = select.select([client.stdout], [], [], 10)
        self.assertTrue(readable)
        self.assertEqual(client.stdout.readline(), b"ready\n")
        wait_until(
            lambda: bool(list(self.runtime.glob("execution-*/namespace.stat")))
        )
        record = next(
            self.runtime.glob("execution-*/namespace.stat")
        ).read_text()
        return os.pidfd_open(int(record.split()[0]))

    def assert_dead(self, fd):
        try:
            readable, _, _ = select.select([fd], [], [], 10)
            self.assertTrue(readable, "namespace init survived")
        finally:
            os.close(fd)

    def test_system_uses_daily_launcher(self):
        client = self.client("--version", tier="system")
        self.assertEqual(
            client.communicate(timeout=10), (b"fake-provider 1.0\n", b"")
        )
        self.assertEqual(client.returncode, 0)

    def test_replaced_launcher_serves_the_next_execution(self):
        # A Home reconfigure replaces the launcher under a running broker.
        replacement = self.root / "replacement"
        replacement.write_text(f"#!{sys.executable}\nprint('replaced')\n")
        replacement.chmod(0o700)
        self.launcher.unlink()
        self.launcher.symlink_to(replacement)
        client = self.client("--version")
        self.assertEqual(client.communicate(timeout=10), (b"replaced\n", b""))
        self.assertEqual(client.returncode, 0)

    def test_host_temporary_directory_is_not_execution_directory(self):
        for temporary in (None, str(self.root / "host-tmp")):
            with self.subTest(temporary=temporary):
                self.server.terminate()
                self.server.communicate(timeout=10)
                if temporary is not None:
                    Path(temporary).mkdir()
                    self.env["TMPDIR"] = temporary
                self.start_server()
                client = self.client("temporary", tier="host")
                self.assertEqual(
                    client.communicate(timeout=10),
                    ((temporary or "<unset>").encode() + b"\n", b""),
                )
                self.assertEqual(client.returncode, 0)
                wait_until(lambda: not list(self.runtime.glob("execution-*")))

    def test_host_keeps_namespaces_and_streams(self):
        client = self.client("namespaces", tier="host")
        expected = " ".join(
            os.readlink(f"/proc/self/ns/{name}")
            for name in ("user", "pid", "mnt")
        )
        self.assertEqual(
            client.communicate(timeout=10), ((expected + "\n").encode(), b"")
        )
        self.assertEqual(client.returncode, 0)
        client = self.client("echo", tier="host")
        self.assertEqual(
            client.communicate(b"hello\n", timeout=10), (b"hello\n", b"")
        )
        self.assertEqual(client.returncode, 7)
        client = self.client("signal", tier="host")
        self.assertEqual(client.communicate(timeout=10), (b"", b""))
        self.assertEqual(client.returncode, -signal.SIGTERM)

    def test_unconfigured_host_binary_fails_closed(self):
        client = subprocess.run(
            self.prefix + ["client", "--tier", "host", "claude", "--version"],
            cwd=self.root,
            env=self.env,
            capture_output=True,
            timeout=10,
        )
        self.assertEqual(client.returncode, 125)
        self.assertIn(b"configured absolute binary", client.stderr)

    def test_host_cancellation_and_broker_death(self):
        for stop_broker in (False, True):
            with self.subTest(stop_broker=stop_broker):
                client = self.client("hang", tier="host")
                identity = self.ready(client)
                if stop_broker:
                    self.server.kill()
                    self.server.wait(timeout=10)
                else:
                    client.terminate()
                client.communicate(timeout=10)
                self.assert_dead(identity)

    def test_host_detached_descendants(self):
        for mode in (
            "exit",
            "cancel",
            "outer",
            "guardian",
            "broker",
            "restart",
        ):
            with self.subTest(mode=mode):
                client = self.client("detached", tier="host")
                guardian = self.ready(client)
                record = next(self.runtime.glob("execution-*/host-cgroup"))
                directory = record.parent
                group = Path(record.read_text())
                worker = os.pidfd_open(
                    int((directory / "worker.pid").read_text())
                )
                if mode == "exit":
                    (directory / "finish").touch()
                elif mode == "cancel":
                    client.terminate()
                elif mode == "guardian":
                    signal.pidfd_send_signal(guardian, signal.SIGKILL)
                elif mode == "outer":
                    pid = int(
                        (directory / "namespace.stat").read_text().split()[0]
                    )
                    outer = int(
                        Path(f"/proc/{pid}/stat")
                        .read_text()
                        .rsplit(")", 1)[1]
                        .split()[1]
                    )
                    fd = os.pidfd_open(outer)
                    try:
                        signal.pidfd_send_signal(fd, signal.SIGKILL)
                    finally:
                        os.close(fd)
                else:
                    # Stop the guardian first to deterministically exercise
                    # recovery when neither broker nor guardian can clean up.
                    if mode == "restart":
                        signal.pidfd_send_signal(guardian, signal.SIGSTOP)
                    self.server.kill()
                    self.server.wait(timeout=10)
                    self.server.stderr.close()
                    if mode == "restart":
                        signal.pidfd_send_signal(guardian, signal.SIGKILL)
                    self.start_server()
                client.communicate(timeout=15)
                if mode == "exit":
                    self.assertEqual(client.returncode, 7)
                self.assert_dead(guardian)
                self.assert_dead(worker)
                wait_until(lambda group=group: not group.exists())
                self.assertFalse(directory.exists())

    def test_host_missing_delegation_fails_closed(self):
        self.server.terminate()
        self.server.wait(timeout=10)
        self.server.stderr.close()
        # An ordinary directory must never be accepted as a cgroup filesystem.
        self.cgroup_root = self.root / "not-cgroup"
        self.cgroup_root.mkdir()
        self.start_server()
        client = self.client("echo", tier="host")
        _, error = client.communicate(b"hello\n", timeout=10)
        self.assertEqual(client.returncode, 125)
        self.assertIn(b"cgroup.kill", error)

    def test_probe_and_streams(self):
        probe = self.client("--version")
        self.assertEqual(
            probe.communicate(timeout=10), (b"fake-provider 1.0\n", b"")
        )
        self.assertEqual(probe.returncode, 0)
        echo = self.client("echo")
        self.assertEqual(
            echo.communicate(b'{"stream":true}\n', timeout=10),
            (b'{"stream":true}\n', b"diagnostic\n"),
        )
        self.assertEqual(echo.returncode, 7)

    def test_previous_boot_records_do_not_match_live_pids(self):
        self.server.terminate()
        self.server.wait(timeout=10)
        self.server.stderr.close()
        old = self.runtime / "execution-previous-boot"
        old.mkdir()
        (old / "boot-id").write_text("different-boot\n")
        # A PID and start-time collision across boots must not block startup.
        (old / "namespace.stat").write_text(Path("/proc/self/stat").read_text())
        self.start_server()
        self.assertFalse(old.exists())

    def test_signal_fidelity(self):
        proc = self.client("signal")
        proc.communicate(timeout=10)
        self.assertEqual(proc.returncode, -signal.SIGTERM)

    def test_normal_exit_cleans_detached_children(self):
        proc = self.client("leak")
        proc.communicate(timeout=10)  # inherited stdout must reach EOF
        self.assertEqual(proc.returncode, 0)
        wait_until(lambda: not list(self.runtime.glob("execution-*")))

    def test_client_sigkill(self):
        proc = self.client("hang")
        fd = self.ready(proc)
        proc.kill()
        self.assert_dead(fd)
        proc.communicate(timeout=10)
        wait_until(lambda: not list(self.runtime.glob("execution-*")))

    def test_term_ignoring_provider_and_replacement(self):
        proc = self.client("hang", agent_id="same-agent")
        fd = self.ready(proc)
        proc.terminate()
        replacement = self.client("echo", agent_id="same-agent")
        self.assert_dead(fd)
        proc.communicate(timeout=10)
        self.assertEqual(proc.returncode, -signal.SIGKILL)
        self.assertEqual(
            replacement.communicate(b"next\n", timeout=10)[0], b"next\n"
        )
        self.assertEqual(replacement.returncode, 7)

    def test_broker_sigkill_and_restart(self):
        proc = self.client("hang")
        fd = self.ready(proc)
        self.server.kill()
        self.server.wait(timeout=10)
        self.server.stderr.close()
        self.assert_dead(fd)
        proc.communicate(timeout=10)
        self.assertEqual(proc.returncode, 125)
        self.start_server()
        probe = self.client("--version")
        probe.communicate(timeout=10)
        self.assertEqual(probe.returncode, 0)

    def test_invalid_request(self):
        with socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET) as peer:
            peer.settimeout(5)
            peer.connect(str(self.runtime / "connection/socket"))
            peer.send(
                json.dumps(
                    {"version": 1, "type": "start", "provider": "sh"}
                ).encode()
            )
            self.assertEqual(json.loads(peer.recv(65536))["type"], "error")
        self.assertIsNone(self.server.poll())

    def test_status(self):
        proc = self.client("hang")
        fd = self.ready(proc)
        result = subprocess.run(
            self.prefix + ["status"],
            env=self.env,
            capture_output=True,
            check=True,
            timeout=5,
        )
        entries = json.loads(result.stdout)["executions"]
        self.assertEqual(len(entries), 1)
        self.assertEqual(entries[0]["provider"], "codex")
        self.assertEqual(entries[0]["cwd"], str(self.root))
        proc.terminate()
        self.assert_dead(fd)

    def test_policy_preserves_broker_environment(self):
        policy = self.root / "broker-sandbox.json"
        policy.write_text('{"preserve": ["BROKER_TEST_ALPHA"]}\n')
        # The client holds a conflicting value but cannot forward this name.
        probe = self.client(
            "env",
            "BROKER_TEST_ALPHA",
            env_extra={"BROKER_TEST_ALPHA": "client"},
        )
        self.assertEqual(probe.communicate(timeout=10), (b"host-alpha\n", b""))
        # The policy is read per start: a new clause needs no broker restart.
        policy.write_text('{"preserve": ["BROKER_TEST_BETA"]}\n')
        probe = self.client("env", "BROKER_TEST_BETA")
        self.assertEqual(probe.communicate(timeout=10), (b"host-beta\n", b""))
        result = subprocess.run(
            self.prefix + ["status"],
            env=self.env,
            capture_output=True,
            check=True,
            timeout=5,
        )
        self.assertEqual(json.loads(result.stdout)["policy"]["preserve"], 1)
        self.assertIsNone(json.loads(result.stdout)["policy"]["error"])

    def test_policy_does_not_override_forwarded_values(self):
        (self.root / "broker-sandbox.json").write_text(
            '{"preserve": ["OPENAI_BROKER_TEST"]}\n'
        )
        probe = self.client(
            "env",
            "OPENAI_BROKER_TEST",
            env_extra={"OPENAI_BROKER_TEST": "client"},
        )
        self.assertEqual(probe.communicate(timeout=10), (b"client\n", b""))

    def test_bad_policy_fails_starts_not_broker(self):
        policy = self.root / "broker-sandbox.json"
        policy.write_text('{"share": ["~/Projects"]}\n')
        probe = self.client("--version")
        _, stderr = probe.communicate(timeout=10)
        self.assertEqual(probe.returncode, 125)
        self.assertIn(b"unsupported policy key", stderr)
        result = subprocess.run(
            self.prefix + ["status"],
            env=self.env,
            capture_output=True,
            check=True,
            timeout=5,
        )
        self.assertEqual(
            json.loads(result.stdout)["policy"]["error"],
            "unsupported policy key 'share'",
        )
        policy.write_text('{"preserve": ["BROKER_TEST_ALPHA"]}\n')
        probe = self.client("env", "BROKER_TEST_ALPHA")
        self.assertEqual(probe.communicate(timeout=10), (b"host-alpha\n", b""))

    def test_policy_symlink_rejected(self):
        real = self.root / "real-policy.json"
        real.write_text('{"preserve": ["BROKER_TEST_ALPHA"]}\n')
        real.chmod(0o600)
        (self.root / "broker-sandbox.json").symlink_to(real)
        probe = self.client("--version")
        _, stderr = probe.communicate(timeout=10)
        self.assertEqual(probe.returncode, 125)
        self.assertIn(b"regular user-owned file", stderr)

    def test_parent_death(self):
        command = self.prefix + ["client", "codex", "hang"]
        parent = subprocess.Popen(
            [
                sys.executable,
                "-c",
                "import subprocess,sys; p=subprocess.Popen(sys.argv[1:]); p.wait()",
                *command,
            ],
            cwd=self.root,
            env=self.env,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        self.clients.append(parent)
        fd = self.ready(parent)
        parent.kill()
        self.assert_dead(fd)
        parent.communicate(timeout=10)

    def test_configure_and_restore(self):
        clients = self.root / "clients"
        clients.mkdir()
        for provider in ("codex", "claude"):
            script = clients / provider
            script.write_text(
                f"#!{sys.executable}\nimport os,sys\n"
                f"os.execv(sys.executable, {self.prefix + ['client', provider]!r} + sys.argv[1:])\n"
            )
            script.chmod(0o700)
        config = self.root / "config.json"
        original = {
            "other": {"keep": True},
            "agents": {
                "providers": {
                    "codex": {
                        "command": ["/old/codex"],
                        "env": {"KEEP": "yes"},
                    },
                    "claude": {"enabled": True},
                }
            },
        }
        config.write_text(json.dumps(original))
        base = self.prefix + ["configure", "--config", str(config)]
        subprocess.run(
            base + ["--client-directory", str(clients)],
            env=self.env,
            check=True,
            stdout=subprocess.DEVNULL,
            timeout=20,
        )
        changed = json.loads(config.read_text())
        self.assertEqual(changed["other"], original["other"])
        self.assertEqual(
            changed["agents"]["providers"]["codex"]["env"], {"KEEP": "yes"}
        )
        self.assertEqual(
            changed["agents"]["providers"]["codex"]["command"],
            [str(clients / "codex")],
        )
        backup = next(self.root.glob("config.json.before-broker-*"))
        self.assertEqual(backup.stat().st_mode & 0o777, 0o600)
        subprocess.run(
            base + ["--restore", str(backup)],
            env=self.env,
            check=True,
            stdout=subprocess.DEVNULL,
            timeout=10,
        )
        self.assertEqual(json.loads(config.read_text()), original)

    def tearDown(self):
        for proc in self.clients:
            if proc.poll() is None:
                proc.kill()
        if self.server.poll() is None:
            self.server.terminate()
        self.server.wait(timeout=10)
        self.server.stderr.close()
        for proc in self.clients:
            proc.communicate(timeout=10)
        deadline = time.monotonic() + 10
        while True:
            try:
                pid, _ = os.waitpid(-1, os.WNOHANG)
            except ChildProcessError:
                break
            if not pid:
                self.assertLess(
                    time.monotonic(), deadline, "unreaped test descendant"
                )
                time.sleep(0.01)
        for path in self.runtime.glob("execution-*"):
            broker.wait_for_old_execution_and_remove_directory(path)
        key = hashlib.sha256(os.fsencode(self.runtime.resolve())).hexdigest()[
            :16
        ]
        parent = Path("/sys/fs/cgroup") / f"paseo-{os.getuid()}-{key}"
        if parent.exists():
            parent.rmdir()
        self.tmp.cleanup()


if __name__ == "__main__":
    unittest.main()
