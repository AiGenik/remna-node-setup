"""Check ordered UFW user-input rules for one address family and node port."""
import ipaddress
import shlex
import sys


def includes(ports, port):
    for item in ports.split(","):
        start, _, end = item.partition(":")
        if int(start or 0) <= port <= int(end or (65535 if ":" in item else start)):
            return True
    return False


def check(lines, family, port, panel):
    chain = "ufw-user-input" if family == 4 else "ufw6-user-input"
    peers = {ip for ip in map(ipaddress.ip_address, panel.split()) if ip.version == family}
    missing = peers.copy()
    # Ignore informational matches only. Any other option can narrow a rule.
    for raw in lines:
        rule = shlex.split(raw)
        if rule[:2] != ["-A", chain]:
            continue
        options = rule[2:]
        def arg(key, default=None):
            return options[options.index(key) + 1] if key in options else default

        target = arg("-j")
        if target == chain.replace("user-input", "user-logging-input"):
            continue
        if "!" in options:
            raise ValueError(f"не удалось проверить правило {raw.strip()}")
        if arg("-p", "all") not in ("tcp", "all"):
            continue
        dports = arg("--dport") or arg("--dports")
        if dports and not includes(dports, port):
            continue
        source = ipaddress.ip_network(arg("-s", "0.0.0.0/0" if family == 4 else "::/0"))
        covered = {ip for ip in missing if ip in source}
        # Only UFW's plain TCP rules can prove unconditional access or denial.
        simple = True
        i = 0
        while i < len(options):
            key = options[i]
            if key not in ("-s", "-p", "-m", "--dport", "--dports", "-j", "--reject-with", "--comment"):
                simple = False
                break
            if key == "-m" and options[i + 1] not in ("tcp", "multiport", "comment"):
                simple = False
                break
            i += 2
        if target in ("DROP", "REJECT"):
            if covered:
                raise ValueError(f"правило {raw.strip()} стоит перед разрешением для {min(covered)}")
            if simple and source.prefixlen == 0:
                return "protected"
            continue
        if target == "ACCEPT" and source.num_addresses == 1 and source.network_address in peers:
            if simple:
                missing -= covered
            continue
        raise ValueError(f"правило {raw.strip()} может открыть порт другим адресам")
    if missing:
        raise ValueError(f"не найдено действующее разрешение для {min(missing)}")
    return "needs-deny"


if __name__ == "__main__":
    try:
        print(check(sys.stdin, int(sys.argv[1]), int(sys.argv[2]), sys.argv[3]))
    except (ValueError, IndexError) as error:
        sys.exit(f"UFW IPv{sys.argv[1]}, TCP {sys.argv[2]}: {error}. Проверьте порядок ручных правил.")
