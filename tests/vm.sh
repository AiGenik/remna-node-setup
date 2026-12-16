#!/usr/bin/env bash
# Disposable Ubuntu guest. No agent forwarding, shared host directories or real credentials.
# shellcheck disable=SC2016 # Commands in single quotes run in the guest.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
work=$(mktemp -d)
cleanup() {
    if [[ -s $work/pid ]]; then kill "$(cat "$work/pid")" 2>/dev/null || true; fi
    rm -rf -- "$work"
}
trap cleanup EXIT
args=()
case "$(uname -sm)" in
    'Darwin arm64')
        arch=arm64
        qemu='qemu-system-aarch64'
        args=(-machine virt -accel hvf -cpu host -bios "$(brew --prefix)/share/qemu/edk2-aarch64-code.fd")
        ;;
    'Linux x86_64')
        arch=amd64
        qemu='qemu-system-x86_64'
        if [[ -w /dev/kvm ]]; then args=(-accel kvm -cpu host); else args=(-accel tcg -cpu max); fi
        ;;
    *) echo 'Требуется Linux x86_64 или macOS arm64.' >&2; exit 2 ;;
esac
image=noble-server-cloudimg-$arch.img
url=https://cloud-images.ubuntu.com/noble/current
curl -fsSL --retry 4 "$url/SHA256SUMS" -o "$work/SHA256SUMS"
if [[ -n ${VM_BASE_IMAGE:-} ]]; then
    ln -s "$(realpath "$VM_BASE_IMAGE")" "$work/$image"
else
    curl -fsSL --retry 4 "$url/$image" -o "$work/$image"
fi
(cd "$work"; awk -v file="*$image" '$2==file' SHA256SUMS | shasum -a 256 -c -)
qemu-img create -q -f qcow2 -F qcow2 -b "$work/$image" "$work/root.qcow2" 16G
ssh-keygen -q -t ed25519 -N '' -f "$work/key"
mkdir "$work/seed"
echo 'instance-id: rns-test' > "$work/seed/meta-data"
cat > "$work/seed/user-data" <<EOF
#cloud-config
hostname: rns-disposable
ssh_pwauth: false
users:
  - name: runner
    shell: /bin/bash
    sudo: ALL=(ALL) NOPASSWD:ALL
    ssh_authorized_keys:
      - $(cat "$work/key.pub")
EOF
if [[ $arch == arm64 ]]; then
    hdiutil makehybrid -quiet -iso -joliet -default-volume-name cidata -o "$work/seed.iso" "$work/seed"
else
    genisoimage -quiet -output "$work/seed.iso" -volid cidata -joliet -rock "$work/seed"
fi
read -r port panel < <(python3 - <<'PY'
import socket
with socket.socket() as a, socket.socket() as b:
    for s in (a, b):
        s.bind(("127.0.0.1", 0))
    print(a.getsockname()[1], b.getsockname()[1])
PY
)
"$qemu" "${args[@]}" -m 2560 -smp 2 -display none -monitor none -serial "file:$work/console" \
    -drive "file=$work/root.qcow2,format=qcow2,if=virtio" \
    -drive "file=$work/seed.iso,format=raw,if=virtio,readonly=on" \
    -nic "user,ipv6=off,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:$port-:22,hostfwd=tcp:127.0.0.1:$panel-:2222" \
    -pidfile "$work/pid" -daemonize
vm() {
    ssh -F /dev/null -o "UserKnownHostsFile=$work/known_hosts" -o StrictHostKeyChecking=accept-new \
        -o LogLevel=ERROR -o BatchMode=yes -o IdentitiesOnly=yes -o ConnectTimeout=4 \
        -i "$work/key" -p "$port" runner@127.0.0.1 "$@"
}
wait_boot() {
    local previous=${1:-} current deadline=$((SECONDS + 360))
    while ((SECONDS < deadline)); do
        if current=$(vm 'cat /proc/sys/kernel/random/boot_id' </dev/null 2>/dev/null) &&
            [[ -n $current && $current != "$previous" ]]; then
            echo "boot_id $current"
            boot=$current
            return
        fi
        sleep 2
    done
    echo 'Не подтверждена новая загрузка и доступность SSH.' >&2
    return 1
}
wait_boot ""
if [[ -n ${VM_DNS:-} ]]; then
    [[ $VM_DNS =~ ^[0-9.]+$ ]] || exit 2
    vm "sudo resolvectl dns \$(ip route show default | awk '{print \$5;exit}') $VM_DNS"
fi
vm 'sudo cloud-init status --wait && test "$(hostname)" = rns-disposable'
vm 'sudo bash -se' <<'GUEST'
export DEBIAN_FRONTEND=noninteractive
apt-get -o Acquire::Retries=3 -o Acquire::Languages=none -o APT::Update::Error-Mode=any update >/var/log/rns-apt.log
apt-get -o Acquire::Retries=3 -o DPkg::Lock::Timeout=180 install -y --no-install-recommends \
    docker.io docker-compose-v2 jq ufw fail2ban iptables ipset python3-systemd >>/var/log/rns-apt.log
systemctl enable --now docker.service
docker pull remnawave/node:3.4.6 >/var/log/rns-pull.log
GUEST
COPYFILE_DISABLE=1 tar --format=ustar -czf - remna-node-setup lib templates versions.json install.sh tests | vm 'mkdir src && tar xzf - -C src'
python3 tests/vm-panel.py create "$work" | vm 'sudo sh -c "umask 077; cat >/root/test.secret"'
vm 'cd src && sudo ./install.sh --local && sudo bash tests/vm-migration.sh'
vm 'cd src && bash tests/psiphon-watchdog.sh && python3 -B tests/psiphon-watchdog.py'

stage() {
    echo "Проверка ВМ · $1"
    vm "cd src && sudo bash tests/vm-guest.sh $1"
}
reboot_guest() {
    vm 'sudo systemctl reboot --no-block'
    wait_boot "$boot"
    python3 tests/vm-panel.py connect "$work" "$panel"
}
stage fresh
vm 'sudo remna-node-setup confirm'
python3 tests/vm-panel.py connect "$work" "$panel"
stage update
stage preboot
reboot_guest
stage healthy
stage legacy
reboot_guest
stage repair
if vm 'sudo remna-node-setup confirm' >/dev/null 2>&1; then
    echo 'Успешное подтверждение без подключения панели.' >&2
    exit 1
fi
# Keep the new connection open until the independent SSH transport verifies it.
python3 - "$panel" <<'PY' &
import socket
import sys
import time
with socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=5):
    time.sleep(8)
PY
peer=$!
sleep 1
vm 'sudo remna-node-setup confirm'
wait "$peer"
stage repeat
reboot_guest
stage fixed
echo 'Проверены три перезагрузки, доступность SSH, панель, Xray, Docker и UFW.'
