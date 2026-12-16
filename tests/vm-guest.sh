#!/usr/bin/env bash
# Run only from tests/vm.sh. Every stage is destructive inside a disposable guest.
set -euo pipefail
umask 077
[[ $EUID == 0 && $(hostname) == rns-disposable && -s /root/test.secret ]] || exit 2
trap 'echo "Ошибка ВМ на этапе $1, строка $LINENO" >&2' ERR
state=/var/lib/remna-node-setup
backups=/var/backups/remna-node-setup
config=/etc/remna-node-setup
node=/opt/remna-node-setup-node
tool=/opt/remna-node-setup
after=/etc/ufw/after.rules
unit=remna-node-setup-doctor.service

verify_policy() {
    systemctl is-active --quiet ufw.service
    systemctl is-active --quiet docker.service
    fail2ban-client status sshd >/dev/null
    iptables -C ufw-user-input -p tcp --dport 2222 -s 10.0.2.2 -j ACCEPT
    iptables -C ufw-user-input -p tcp --dport 2222 -j DROP
    iptables -C ufw-user-input -p tcp --dport 443 -j ACCEPT
    remna-node-setup doctor --json > /root/report
    jq -e '.status == "healthy" and .checks.inbounds.listening == ["443/tcp"] and
           .checks.firewall.network_mode == "host" and .checks.management.status == "healthy"
           and .checks.xray.profile and .checks.logging.status == "healthy"' /root/report >/dev/null
    if grep -Fqf /root/test.secret /root/report; then exit 1; fi
}

case "$1" in
    fresh)
        [[ ! -e $config/node.json && ! -e $node/compose.yaml ]]
        install_node() {
            { echo 2222; cat /root/test.secret; echo y; } |
                remna-node-setup install node-only > /root/install.log 2>&1 || { tail -6 /root/install.log; return 1; }
        }
        install_node
        if remna-node-setup doctor --json > /root/report; then exit 1; fi
        jq -e '.waiting_profile and .checks.management.status == "healthy"' /root/report
        id=$(docker inspect -f '{{.Id}}' remnanode)
        before=$(sha256sum "$node/compose.yaml")
        install_node
        [[ $(docker inspect -f '{{.Id}}' remnanode) == "$id" && $(sha256sum "$node/compose.yaml") == "$before" ]]
        # The non-interactive security command uses the selected VPN ports from settings.
        jq '.vpn_ports="443/tcp"' "$config/node.json" > "$config/vm-node.json"
        mv "$config/vm-node.json" "$config/node.json"
        echo 10.0.2.2 | remna-node-setup security >/root/security.log 2>&1 || { tail -8 /root/security.log; exit 1; }
        ;;
    preboot)
        verify_policy
        remna-node-setup backup
        find "$backups" -mindepth 1 -maxdepth 1 -printf '%f\0' | sort -z > /root/snapshots
        mkdir /root/tiny
        mount -t tmpfs -o size=32m tmpfs /root/tiny
        mount --bind /root/tiny "$backups"
        if remna-node-setup backup >/root/full 2>&1; then exit 1; fi
        grep -q 'МиБ' /root/full
        [[ -z $(ls -A "$backups") ]]
        umount "$backups" /root/tiny
        find "$backups" -mindepth 1 -maxdepth 1 -printf '%f\0' | sort -z | cmp /root/snapshots -
        mkdir -p /etc/systemd/system/docker.service.d/
        printf '[Service]\nExecStartPre=/bin/sleep 12\n' >/etc/systemd/system/docker.service.d/delay.conf
        echo 'test reboot' >/run/reboot-required
        echo linux-image-vm >/run/reboot-required.pkgs
        remna-node-setup doctor --json | jq -e '.reboot.required and .reboot.packages==["linux-image-vm"]'
        ;;
    healthy|fixed)
        for _ in {1..90}; do
            if systemctl is-active --quiet "$unit"; then break; fi
            sleep 1
        done
        systemctl is-active --quiet "$unit"
        jq -e --arg boot "$(cat /proc/sys/kernel/random/boot_id)" \
          '.boot_id == $boot and .status == "healthy" and (.reboot.required | not)' "$state/boot.json"
        if [[ $1 == healthy ]]; then jq -e '.attempts > 1' "$state/boot.json"; fi
        verify_policy
        [[ ! -e /run/reboot-required ]]
        if [[ $1 == fixed ]]; then
            [[ $(iptables -S DOCKER-USER | grep -Fc -- '-A DOCKER-USER -j ufw-user-forward') == 1 ]]
            iptables -C ufw-user-forward -p tcp --dport 10443 -s 192.0.2.3 -j ACCEPT
            cmp /root/fixed.rules "$after"
        fi
        ;;
    legacy)
        rm -f /etc/systemd/system/docker.service.d/delay.conf
        ufw route allow proto tcp from 192.0.2.3 to any port 10443
        cat >> "$after" <<'RULES'

# BEGIN UFW AND DOCKER
*filter
:DOCKER-USER - [0:0]
-A DOCKER-USER -j ufw-user-forward
-A DOCKER-USER -j RETURN
COMMIT
# END UFW AND DOCKER
RULES
        cp "$after" /root/broken.rules
        ;;
    repair)
        systemctl is-failed --quiet ufw.service
        LC_ALL=C ufw status | grep '^Status: active'
        if remna-node-setup doctor --json >/root/report; then exit 1; fi
        jq -e '.status=="failed" and .checks.firewall.service.Result=="exit-code"' /root/report
        remna-node-setup firewall plan >/root/plan
        grep -F '+:ufw-user-forward - [0:0]' /root/plan
        cmp "$after" /root/broken.rules
        remna-node-setup firewall apply
        cmp "$backups/$(cat "$state/pending")/files/etc/ufw/after.rules" /root/broken.rules
        ;;
    repeat)
        cp "$after" /root/fixed.rules
        remna-node-setup firewall apply
        cmp "$after" /root/fixed.rules
        [[ ! -e $state/pending ]]
        verify_policy
        ;;
    update)
        before=$(readlink "$tool/current")
        # Kill a separate installer process after staging and before switching current.
        if bash -ec 'source ./install.sh; release_activate() { kill -KILL "$BASHPID"; }; release_install_main --local' >/root/interrupted 2>&1; then
            exit 1
        else
            [[ $? == 137 ]]
        fi
        [[ $(readlink "$tool/current") == "$before" ]]
        remna-node-setup --self-test
        ./install.sh --local
        [[ $(readlink "$tool/current") != "$before" ]]
        remna-node-setup rollback tool
        [[ $(readlink "$tool/current") == "$before" ]]
        systemctl is-enabled --quiet "$unit"
        verify_policy
        ;;
    *) exit 2 ;;
esac
