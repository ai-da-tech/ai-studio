#!/bin/bash
# Exercise the remote CLI using a private loopback sshd and disposable Application Support.
set -euo pipefail
cd "$(dirname "$0")/.."
app="$PWD/${STUDIO_BUILD_DIR:-build}/Build/Products/Debug/AIStudio.app/Contents/MacOS/AIStudio"
[[ -x "$app" && $(uname -m) == arm64 ]] || { echo "Build AIStudio Debug on Apple silicon first" >&2; exit 1; }
# Offline mode exercises the remote status and restore commands using local build copies.
offline=${STUDIO_HOST_OFFLINE:-0}
first=${1:-b13546}
second=${2:-b13547}
[[ $first =~ ^b[0-9]+$ && $second =~ ^b[0-9]+$ && $first != "$second" ]] || exit 2
work=$(mktemp -d "$HOME"/studio-host.XXXXXXXX)
cleanup() {
    local code=$?
    if [[ -n ${daemon:-} ]]; then
        kill "$daemon" 2>/dev/null || true
        wait "$daemon" || true
    fi
    [[ $code == 0 || ! -f log ]] || tail -5 log >&2
    rm -rf "$work"
}
trap cleanup EXIT
cd "$work"
mkdir -p home/Library/'Application Support'
ln -s "$app" studio
for key in client server; do ssh-keygen -q -t ed25519 -N '' -f "$key"; done
port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
echo "[127.0.0.1]:$port $(cat server.pub)" >known
cat >sshd_config <<EOF
ListenAddress 127.0.0.1
Port $port
HostKey $work/server
PidFile $work/pid
AuthorizedKeysFile $work/client.pub
AuthenticationMethods publickey
PasswordAuthentication no
KbdInteractiveAuthentication no
DisableForwarding yes
PermitTTY no
ForceCommand /bin/bash $work/remote
EOF
cat >remote <<'EOF'
set -eu
cd "$(dirname "$0")"
export HOME="$PWD/home" CFFIXED_USER_HOME="$PWD/home"
exec /usr/bin/sandbox-exec -f "$PWD/profile" "$PWD/studio" model-host
EOF
cat >profile <<EOF
(version 1)
(allow default)
(deny file-write* (subpath "$HOME/Library/Application Support/AI Studio"))
EOF
/usr/sbin/sshd -D -e -f "$work/sshd_config" 2>log &
daemon=$!
for i in {1..50}; do
    [[ -s pid ]] && break
    sleep .1
done
[[ -s pid ]]
request() {
    ssh -F /dev/null -T -o BatchMode=yes -o IdentitiesOnly=yes -i client -o StrictHostKeyChecking=yes \
        -o UserKnownHostsFile="$work/known" -p "$port" 127.0.0.1 'exec /Applications/AIStudio.app/Contents/MacOS/AIStudio model-host' <<<"$1"
}
status() {
    local state
    state=$(request '{"status":{}}')
    echo "$state"
    [[ "$state" == *"llama.cpp $1 · ↩ $2"* ]]
}
status — —
engine="home/Library/Application Support/AI Studio/engines/llama.cpp"
if [[ $offline == 1 ]]; then
    mkdir -p "$engine"
    for tag in "$first" "$second"; do
        cp -R "$HOME/Library/Application Support/AI Studio/engines/llama.cpp/$tag" "$engine/$tag"
    done
    printf %s "$first" >"$engine/.previous"
    printf %s "$second" >"$engine/current"
    status "$second" "$first"
else
    for tag in "$first" "$second"; do
        result=$(request '{"install":{"build":"'"$tag"'"}}')
        [[ "$result" == "$tag" ]]
        [[ -d "home/Library/Application Support/AI Studio/engines/llama.cpp" ]]
        if [[ "$tag" == "$first" ]]; then status "$first" —; else status "$second" "$first"; fi
    done
fi
result=$(request '{"restore":{}}')
[[ "$result" == "$first" ]]
status "$first" —
[[ $(cat "$engine/current") == "$first" ]]
version=$("$engine/$first/llama-server" --version 2>&1)
echo "$version"
[[ "$version" == *"build ${first#b},"* ]]
if request '{"restore":{}}' >/dev/null 2>&1; then
    echo "Unexpected second rollback" >&2
    exit 1
fi
status "$first" —
if [[ $offline == 1 ]]; then
    echo "SSH offline status and rollback passed"
else
    echo "SSH install, upgrade and rollback passed"
fi
