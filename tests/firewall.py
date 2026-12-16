"""Regression cases for mixed UFW/systemd state and container networking."""
import importlib.util
import json
from pathlib import Path
import tempfile
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("firewall", Path(__file__).parents[1] / "lib" / "firewall.py")
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)
service = """LoadState=loaded
UnitFileState=enabled
ActiveState=active
SubState=exited
Result=success
ExecMainStatus=0
"""
rules = """-P INPUT DROP
-N ufw-user-forward
-A INPUT -j ufw-before-input
-A ufw-before-input -j ufw-user-input
-A ufw-user-input -s 192.0.2.3/32 -p tcp -m tcp --dport 2222 -j ACCEPT
-A ufw-user-input -p tcp -m tcp --dport 2222 -j DROP
-A ufw-user-input -p tcp -m tcp --dport 22 -j ACCEPT
-A ufw-user-input -p tcp -m tcp --dport 443 -j ACCEPT
"""
legacy = """# BEGIN UFW AND DOCKER
*filter
:DOCKER-USER - [0:0]
-A DOCKER-USER -j ufw-user-forward
-A DOCKER-USER -j RETURN
COMMIT
# END UFW AND DOCKER
"""
node = {"name": "/remnanode", "mode": "host", "ports": {}}
responses = {
    "systemctl": service,
    "ufw": "Status: active\nDefault: deny (incoming), allow (outgoing)\n",
    "iptables": rules,
    "ip6tables": rules.replace("ufw-", "ufw6-").replace("192.0.2.3/32", "2001:db8::1/128"),
    "ip": '[{"dev":"ens19"}]',
    "docker ps": "id",
    "docker info": "iptables",
    "ss": "0 0 [::ffff:10.0.0.2]:2222 [::ffff:192.0.2.3]:52521\n",
}


def run(*args, stdin=""):
    assert args[0] in responses or args[0] == "docker", args
    if args[0] == "docker":
        assert args[1:3] == ("--host", "unix:///var/run/docker.sock")
        if args[3] == "inspect":
            return json.dumps(node)
        return responses["docker " + args[3]]
    return responses[args[0]]


def check(status, message=""):
    data = fw.report("", "2222", "192.0.2.3 2001:db8::1", "22", "443/tcp")
    assert data["status"] == status and message in data["message"], data
    assert data["interfaces"] == ["ens19"]
    return data


with tempfile.TemporaryDirectory() as work:
    fw.AFTER = Path(work) / "after.rules"
    fw.AFTER.write_text("")
    with patch.object(fw, "read", run), patch.object(fw, "setting", return_value="yes"):
        check("healthy")
        with patch.dict(responses, systemctl=service.replace("active", "failed").replace("success", "exit-code")):
            check("failed", "Result=exit-code")
        with patch.dict(responses, systemctl=service.replace("exited", "start").replace("active", "activating")):
            check("starting")
        with patch.dict(responses, systemctl=None):
            check("unknown", "нет данных")
        with patch.dict(responses, iptables=rules.replace("INPUT DROP", "INPUT ACCEPT")):
            check("failed", "INPUT DROP")
        with patch.dict(responses, iptables=rules.replace("-s 192.0.2.3/32 ", "")):
            check("failed", "панели")
        with patch.dict(responses, iptables="-A INPUT -p tcp --dport 2222 -j ACCEPT\n" + rules):
            check("failed", "панели")
        with patch.dict(responses, iptables="-A INPUT -i lo -j ACCEPT\n" + rules):
            check("healthy")
        with patch.dict(responses, iptables=rules.replace("-j ufw-user-input", "-j ACCEPT")):
            check("failed", "переход")
        with patch.object(fw, "setting", side_effect=lambda _, key: "no" if key == "ENABLED" else "yes"):
            check("failed", "ENABLED=no")
        assert fw.connections("2222", "192.0.2.3") == ["[::ffff:192.0.2.3]:52521"]
        assert not fw.connections("2222", "192.0.2.4")
        fw.AFTER.write_text(legacy)
        check("failed", "ufw-user-forward")
        fw.AFTER.write_text(legacy.replace(":DOCKER-USER", fw.DECLARATION + ":DOCKER-USER"))
        with patch.dict(responses, iptables=rules + """-N DOCKER-USER
-A FORWARD -j DOCKER-USER
-A DOCKER-USER -j ufw-user-forward
-A DOCKER-USER -j RETURN
"""):
            check("healthy")
        fw.AFTER.write_text("")
        node.update(mode="bridge", ports={"443/tcp": [{"HostIp": "127.0.0.1", "HostPort": "8080"}]})
        assert check("healthy")["published"]
        node["ports"]["443/tcp"][0]["HostIp"] = "0.0.0.0"
        check("failed", "DOCKER-USER")
        with patch.dict(responses, {"docker info": "nftables"}):
            assert "DOCKER-USER" not in check("unknown", "nftables")["message"]
        node["ports"]["443/tcp"][0]["HostPort"] = "2222"
        check("failed", "в обход INPUT")
        for untrusted in (legacy + legacy, legacy.replace(fw.START, ""), legacy.replace("RETURN", "RETURN\n-F INPUT")):
            try:
                fw.block(untrusted)
            except ValueError:
                continue
            raise AssertionError("unrecognized block accepted")
print("Проверены UFW, системная служба, политики INPUT, Docker и источник соединения с панелью.")
