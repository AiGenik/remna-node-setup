#!/usr/bin/env bash
# For the isolated QEMU guest created by tests/vm.sh only.
set -euo pipefail
umask 077
[[ $EUID == 0 && $(hostname) == rns-disposable && -s /root/test.secret ]] || exit 2
unset DOCKER_HOST DOCKER_CONTEXT
cd /root
project=/opt/remnanode
logs=/var/log/remnanode
target=/opt/remna-node-setup-node
config=/etc/remna-node-setup
journal=/var/lib/remna-node-setup/node-migration.json
for path in "$project" "$logs" "$target" "$config"/{node.json,node.secret,host.json} "$journal"; do
    [[ ! -e $path && ! -L $path ]] || exit 2
done
[[ -z $(docker container ls -aq) ]] || exit 2
digest=$(docker image inspect remnawave/node:3.4.6 --format '{{json .RepoDigests}}' |
    jq -er 'map(select(test("^(docker\\.io/)?remnawave/node@sha256:[a-f0-9]{64}$"))) | first // empty | split("@")[1]')
image=remnawave/node:3.4.6@$digest
mkdir -m 0700 "$project"
cd "$project"
compose=(docker compose --project-name vm-legacy --env-file /dev/null -f docker-compose.yml)
cleanup() {
    if [[ -f $journal ]]; then remna-node-setup migrate-node --rollback || return 1; fi
    if [[ -e docker-compose.yml ]]; then "${compose[@]}" down || return 1; fi
    if [[ -d $target ]]; then rmdir "$target"; fi
    cd /root
    rm -rf -- "$project" "$logs"
}
trap cleanup EXIT
mkdir -m 0755 "$logs"
jq -n --arg image "$image" --rawfile secret /root/test.secret '{
    services: {node: {
        image: $image, container_name: "remnanode", hostname: "remnanode", restart: "always",
        cap_add: ["NET_ADMIN"], network_mode: "host", volumes: ["/var/log/remnanode:/var/log/remnanode"],
        ulimits: {nofile: {soft: 1048576, hard: 1048576}},
        environment: {NODE_PORT: "2222", SECRET_KEY: ($secret | rtrimstr("\n"))}
    }}
}' >docker-compose.yml
"${compose[@]}" up -d --no-build --pull never node
old=$(docker inspect -f '{{.Id}}' remnanode)
before=$(sha256sum docker-compose.yml)
for _ in {1..30}; do
    if ss -H -ltn 'sport = :2222' | grep -q .; then break; fi
    sleep 1
done
remna-node-setup migrate-node --plan >plan
grep -q SECRET_KEY plan
if grep -Fqf /root/test.secret plan; then exit 1; fi
[[ ! -e $target && ! -e $journal && ! -e $config/node.json && ! -e $config/node.secret ]]
[[ $(docker inspect -f '{{.Id}}' remnanode) == "$old" ]]
# Fail only the new Compose start, after Docker really stopped and renamed the old container.
mkdir fault
cat >fault/docker <<'SH'
#!/usr/bin/env bash
if [[ " $* " == *' compose '*' up --detach '* ]]; then
    touch /opt/remnanode/start-failed
    exit 1
fi
exec /usr/bin/docker "$@"
SH
chmod 0700 fault/docker
if PATH="$project/fault:$PATH" remna-node-setup migrate-node --apply >fault.log 2>&1; then exit 1; fi
[[ -f start-failed && ! -e $journal && ! -e $config/node.secret && ! -e $config/node.json ]]
[[ $(docker ps --no-trunc -q) == "$old" && $(docker inspect -f '{{.Id}}' remnanode) == "$old" ]]
[[ $(docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' remnanode) == always ]]
remna-node-setup migrate-node --apply
new=$(docker inspect -f '{{.Id}}' remnanode)
[[ $new != "$old" && $(docker ps --no-trunc -q) == "$new" ]]
[[ $(docker inspect -f '{{.State.Running}} {{.HostConfig.RestartPolicy.Name}}' "$old") == 'false no' ]]
docker inspect remnanode | jq -e --arg dir "$logs" '.[0] |
    .HostConfig.Ulimits == [{"Name":"nofile","Soft":1048576,"Hard":1048576}] and
    .HostConfig.LogConfig.Config["max-size"] == "10m" and .HostConfig.LogConfig.Config["max-file"] == "3" and
    (.Mounts | any(.Source == $dir and .Destination == "/var/log/remnanode"))' >/dev/null
remna-node-setup migrate-node --apply
[[ $(docker inspect -f '{{.Id}}' remnanode) == "$new" ]]
remna-node-setup migrate-node --rollback
[[ $(docker ps --no-trunc -q) == "$old" && $(docker ps --no-trunc -aq) == "$old" ]]
[[ $(docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' remnanode) == always ]]
[[ $(sha256sum docker-compose.yml) == "$before" ]]
[[ ! -e $journal && ! -e $config/node.json && ! -e $config/node.secret && ! -e $target/compose.yaml ]]
trap - EXIT
cleanup
[[ -z $(docker container ls -aq) && ! -e $project && ! -e $logs && ! -e $target ]]
echo 'Перенос внешнего Compose и откат на ВМ прошли.'
