"""Model the handover, including a failed Compose start, with no privileged Docker access."""
import contextlib
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib"))
import migration as m


class MigrationTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        base = Path(directory.name)
        self.job = m.Migration(base / "etc", base / "state", base / "node", "remna-node-setup")
        self.job.config.mkdir()
        self.job.journal.parent.mkdir()
        self.host = self.job.config / "host.json"
        self.host.write_text('{"schema":1,"security":"yes","ssh_port":222,"vpn_ports":"443/tcp"}')
        self.original = base / "docker-compose.yml"
        self.original.write_text("unchanged")
        self.secret = "never-print-me-$"
        self.image = "remnawave/node:3.4.6@sha256:" + 64 * "a"
        labels = {m.PREFIX + "project": "old", m.PREFIX + "service": "node",
                  m.PREFIX + "project.working_dir": str(base),
                  m.PREFIX + "project.config_files": str(self.original)}
        env = {"SECRET_KEY": self.secret, "NODE_PORT": "3003", "EXTRA": "private-$foo"}
        self.service = dict(image=self.image, environment=env, network_mode="host", container_name="remnanode",
                            entrypoint=None, command=None,
                            restart="always", cap_add=["NET_ADMIN"],
                            volumes=[dict(type="bind", source=str(base), target="/var/log/remnanode")])
        self.old = {"Id": "old", "Image": "sha256:abc", "Name": "/remnanode",
                    "State": {"Status": "running", "Running": True},
                    "Config": {"Image": "remnawave/node:latest", "Labels": labels,
                               "Env": ["A=1"] + [f"{k}={v}" for k, v in env.items()]},
                    "HostConfig": {"NetworkMode": "host", "AutoRemove": False, "Privileged": False,
                                   "RestartPolicy": {"Name": "always"}, "CapAdd": ["CAP_NET_ADMIN"],
                                   "LogConfig": {"Type": "json-file"}},
                    "Mounts": [{"Type": "bind", "Source": str(base), "Destination": "/var/log/remnanode",
                                "RW": True}]}
        self.containers = {"old": self.old}
        self.operations = []
        self.output = io.StringIO()
        capture = contextlib.redirect_stdout(self.output)
        capture.__enter__()
        self.addCleanup(capture.__exit__, None, None, None)
        for target in (patch.object(m, "docker", self.docker), patch.object(m, "check_path"),
                       patch.object(m, "report_jobs")):
            target.start()
            self.addCleanup(target.stop)

    def docker(self, *args, cwd=None):
        if args[0] == "compose":
            self.assertEqual(str(cwd), str(self.original.parent))
            self.assertIn(str(self.original), args)
            return json.dumps({"name": "old", "services": {"node": self.service}})
        if args[0] == "image":
            self.assertEqual(args[2], self.image)
            return json.dumps([{"Id": "sha256:abc", "Config": {"Env": ["A=1"]}}])
        self.assertEqual(args[0], "container")
        action = args[1]
        if action == "inspect":
            ident = args[2]
            return json.dumps([self.old if ident == "remnanode" else self.containers[ident]])
        if action == "ls":
            if args[-1].startswith("label="):
                return ""
            return next((k for k, v in self.containers.items() if v["Name"] == "/remnanode"), "")
        self.operations.append(action)
        if action == "update":
            self.old["HostConfig"]["RestartPolicy"]["Name"] = args[2].split("=")[1]
        elif action == "stop":
            self.old["State"]["Running"] = False
        elif action == "rename":
            self.old["Name"] = "/" + args[3]
        elif action == "start":
            self.assertNotIn("new", self.containers)
            self.old["State"]["Running"] = True
        elif action == "rm":
            self.assertEqual(args[-1], "new")
            del self.containers["new"]
        else:
            self.fail(str(args))
        return ""

    def test_plan_is_read_only(self):
        self.job.prepare("3003", False)
        self.assertFalse(self.operations)
        self.assertFalse(self.job.node.exists())
        self.assertFalse(self.job.journal.exists())
        self.assertFalse(any(path.exists() for path in self.job.files))
        self.assertIn("SECRET_KEY", self.output.getvalue())
        self.assertNotIn(self.secret, self.output.getvalue())
        self.assertNotIn("private-", self.output.getvalue())

    def test_detects_drift_before_stop(self):
        self.old["Config"]["Env"][-1] = "EXTRA=changed"
        with self.assertRaises(m.MigrationError):
            self.job.prepare("3003", True)
        self.assertFalse(self.operations)
        self.assertFalse(self.job.journal.exists())

    def test_rejects_ulimit_drift_before_stop(self):
        self.old["HostConfig"]["Ulimits"] = [{"Name": "nofile", "Soft": 1024, "Hard": 1024}]
        for limits in ({}, {"nofile": 512}, {"nofile": {"soft": 1024}}, {"nproc": 1024}):
            self.service["ulimits"] = limits
            with self.subTest(limits=limits), self.assertRaises(m.MigrationError):
                self.job.prepare("3003", True)
        self.assertFalse(self.operations)
        self.assertFalse(self.job.journal.exists())
        self.service["ulimits"] = {"nofile": 1024}
        self.job.prepare("3003", False)

    def test_incomplete_switch_rollback(self):
        self.job.prepare("3003", True)
        self.job.transfer("switch")
        self.assertFalse(self.old["State"]["Running"])
        self.assertEqual(self.old["HostConfig"]["RestartPolicy"]["Name"], "no")
        self.job.transfer("restore")
        self.assertTrue(self.old["State"]["Running"])
        self.assertEqual(self.old["Name"], "/remnanode")
        self.assertEqual(self.old["HostConfig"]["RestartPolicy"]["Name"], "always")
        self.assertFalse(any(path.exists() for path in self.job.files))
        self.assertEqual(self.original.read_text(), "unchanged")

    def test_handover_and_explicit_restore(self):
        self.service["ulimits"] = {"nofile": {"soft": 65536, "hard": 1048576}}
        self.old["HostConfig"]["Ulimits"] = [{"Name": "nofile", "Soft": 65536, "Hard": 1048576}]
        self.job.prepare("3003", True)
        config, key, compose = self.job.files
        self.assertEqual(json.loads(config.read_bytes())["ssh_port"], 222)
        self.assertEqual(json.loads(config.read_bytes())["node_version"], "3.4.6")
        self.assertEqual(key.stat().st_mode & 0o777, 0o600)
        self.assertEqual(key.read_text().strip(), self.secret)
        self.assertNotIn(self.secret, compose.read_text())
        model = json.loads(compose.read_text())["services"]["remnanode"]
        self.assertEqual(model["environment"]["EXTRA"], "private-$$foo")
        self.assertEqual(model["logging"]["options"], {"max-size": "10m", "max-file": "3"})
        self.assertEqual(model["volumes"], self.service["volumes"])
        self.assertEqual(model["ulimits"], self.service["ulimits"])
        self.job.transfer("switch")
        labels = {**model["labels"], m.PREFIX + "project": self.job.project}
        self.containers["new"] = {"Image": self.old["Image"], "Name": "/remnanode", "State": {"Running": True},
                                  "HostConfig": {}, "Config": {"Labels": labels, "Env": self.old["Config"]["Env"]}}
        with self.assertRaises(m.MigrationError):
            self.job.transfer("verify")
        self.containers["new"]["HostConfig"]["Ulimits"] = self.old["HostConfig"]["Ulimits"]
        self.job.transfer("verify")
        labels[m.TOKEN] = "foreign"
        with self.assertRaises(m.MigrationError):
            self.job.transfer("restore")
        self.assertIn("new", self.containers)
        labels.update(model["labels"])
        self.job.transfer("restore")
        self.assertEqual(self.operations[-4:], ["rm", "rename", "update", "start"])
        self.assertTrue(self.host.exists())


if __name__ == "__main__":
    unittest.main()
