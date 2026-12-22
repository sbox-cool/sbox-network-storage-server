#!/usr/bin/env bash
# Runs ON the disposable Vultr test VPS, as root, over SSH from .github/workflows/test-server.yml.
#
#   deploy-test-server.sh [--reset] <sbox-ns-linux-x64.tar.gz> <public-url>   install a build (upgrade in place)
#   deploy-test-server.sh --no-install <public-url>                           keep what live-baseline-install.sh installed
#
# Installs the tarball's binary at /usr/local/bin/sbox-ns using the same Linux service layout as
# install/install.sh (config /etc/sbox-ns, data /var/lib/sbox-ns, unprivileged `sbox-ns` user),
# (re)starts the systemd service, and writes /root/live-fixture.env with a fresh fixture project
# and its keys for the parity corpus. The first run also does the SQLite setup; later runs only
# swap the binary, so projects and records survive and the schema migrates forward like a real
# update. `--reset` wipes config and data first (clean reinstall).
#
# If live-baseline-install.sh left a baseline snapshot, the run is an upgrade test: the version must
# change (unless --no-install) and every baseline project must still be listed afterwards.
# The box is a throwaway: never point production traffic at it.
set -euo pipefail

reset=0
install_binary=1
while [ "${1:-}" = "--reset" ] || [ "${1:-}" = "--no-install" ]; do
    case "$1" in
        --reset) reset=1 ;;
        --no-install) install_binary=0 ;;
    esac
    shift
done
usage="usage: deploy-test-server.sh [--reset] <tarball> <public-url> | --no-install <public-url>"
if [ "$install_binary" = 1 ]; then
    tarball="${1:?$usage}"
    public_url="${2:?$usage}"
else
    tarball=""
    public_url="${1:?$usage}"
fi
[ "$reset" = 0 ] || [ "$install_binary" = 1 ] || { echo "--reset needs a tarball to reinstall" >&2; exit 2; }

port=8080
user=sbox-ns
bin=/usr/local/bin/sbox-ns
config_dir=/etc/sbox-ns
data_dir=/var/lib/sbox-ns
dirs=(--config-dir "$config_dir" --data-dir "$data_dir")
baseline_projects=/root/baseline-projects.txt
baseline_version=/root/baseline-version

# On disk: /tmp is a RAM-backed tmpfs on Debian 13, and this 512 MB box cannot hold an unpacked build there.
stage="$(mktemp -d -p /var/tmp)"
df -h /tmp /var/tmp
trap 'rm -rf "$stage" ${tarball:+"$tarball"}' EXIT

if ! id "$user" >/dev/null 2>&1; then
    printf '%s\n' 'u sbox-ns - "sbox Network Storage Server" /var/lib/sbox-ns /usr/sbin/nologin' \
        > /usr/lib/sysusers.d/sbox-ns.conf
    systemd-sysusers /usr/lib/sysusers.d/sbox-ns.conf
fi

# Runtime commands run as the service user; the single-file binary unpacks into the data dir.
ns() { runuser -u "$user" -- env "DOTNET_BUNDLE_EXTRACT_BASE_DIR=$data_dir/.net" "$bin" "$@"; }

if [ "$install_binary" = 1 ]; then
    tar -xzf "$tarball" -C "$stage"
    test -x "$stage/sbox-ns"
    systemctl stop sbox-ns 2>/dev/null || true
    if [ "$reset" = 1 ]; then
        rm -rf "$config_dir" "$data_dir"
        rm -f "$baseline_projects" "$baseline_version"
    fi
    install -m 0755 "$stage/sbox-ns" "$bin"

    umask 0027
    install -d -o root -g "$user" -m 0750 "$config_dir"
    install -d -o "$user" -g "$user" -m 0750 "$data_dir" \
        "$data_dir/state" "$data_dir/state/secrets" "$data_dir/state/conf.d" "$data_dir/state/bin"

    if [ ! -f "$config_dir/server.toml" ]; then
        "$bin" setup --non-interactive --database sqlite --listen "[::]:$port" --public-url "$public_url" "${dirs[@]}"
        find "$config_dir" -type d -exec chown "root:$user" {} + -exec chmod 0750 {} +
        find "$config_dir" -type f -exec chown "root:$user" {} + -exec chmod 0640 {} +
    fi

    "$bin" service install "${dirs[@]}"
    "$bin" service start
else
    test -x "$bin"
    systemctl is-active --quiet sbox-ns
fi

for _ in $(seq 1 30); do
    if curl -fsS -m 3 "http://127.0.0.1:$port/health" >/dev/null 2>&1; then break; fi
    sleep 2
done
if ! curl -fsS -m 3 "http://127.0.0.1:$port/health" >/dev/null; then
    echo "server did not become healthy on :$port" >&2
    journalctl -u sbox-ns --no-pager -n 40 >&2 || true
    exit 1
fi

now_version="$(curl -fsS -m 5 "http://127.0.0.1:$port/health" | sed -n 's/.*"version":"\([^"]*\)".*/\1/p')"

# Upgrade test: what the baseline install created must have survived the new build.
if [ -f "$baseline_projects" ]; then
    before="$(cat "$baseline_version" 2>/dev/null || echo unknown)"
    echo "upgrade: $before -> $now_version"
    if [ "$install_binary" = 1 ] && [ "$before" = "$now_version" ]; then
        echo "the version did not change; nothing was upgraded" >&2
        exit 1
    fi
    listed="$(ns project list "${dirs[@]}")"
    kept=0
    while read -r id; do
        [ -n "$id" ] || continue
        if ! grep -q "^$id " <<<"$listed"; then
            echo "baseline project $id is missing after the upgrade" >&2
            exit 1
        fi
        kept=$((kept + 1))
    done < "$baseline_projects"
    [ "$kept" -gt 0 ] || { echo "baseline snapshot lists no projects" >&2; exit 1; }
    echo "upgrade kept $kept baseline project(s)"
    rm -f "$baseline_projects" "$baseline_version"
fi

# Fresh fixture project per deploy, same shape as scripts/smoke.sh.
project_output="$(ns project create "Live test $(date -u +%Y%m%dT%H%M%SZ)" --key-mode public --require-sbox-auth false "${dirs[@]}")"
project="$(sed -n 's/^Project ID: //p' <<<"$project_output" | tr -d '\r' | head -n1)"
[ -n "$project" ] || { echo "cannot parse project id: $project_output" >&2; exit 1; }
parse_key() { sed -nE 's/^[[:space:]]+(sbox_[^[:space:]]+)[[:space:]]*$/\1/p' | tr -d '\r' | tail -n1; }
public="$(ns key create "$project" --type public "${dirs[@]}" | parse_key)"
secret="$(ns key create "$project" --type secret "${dirs[@]}" | parse_key)"
[ -n "$public" ] && [ -n "$secret" ] || { echo "cannot parse fixture keys" >&2; exit 1; }
install -m 0600 /dev/null /root/live-fixture.env
printf 'PROJECT_ID=%s\nPUBLIC_KEY=%s\nSECRET_KEY=%s\n' "$project" "$public" "$secret" > /root/live-fixture.env

# The public read-only demo (docs/admin-panel.md) runs this build as a second service on loopback, behind a
# sboxns.com tunnel. It has its own folders, which the wipes above never touch, so its address stays the same.
demo_config=/etc/sbox-ns-demo
demo_data=/var/lib/sbox-ns-demo
demo_dirs=(--config-dir "$demo_config" --data-dir "$demo_data")
demo() { runuser -u "$user" -- env "DOTNET_BUNDLE_EXTRACT_BASE_DIR=$demo_data/.net" "$bin" "$@" "${demo_dirs[@]}"; }

systemctl stop sbox-ns-demo 2>/dev/null || true
install -d -o root -g "$user" -m 0750 "$demo_config"
install -d -o "$user" -g "$user" -m 0750 "$demo_data"
if [ ! -f "$demo_config/server.toml" ]; then
    "$bin" setup --non-interactive --database sqlite --listen "127.0.0.1:8081" --public-url "http://127.0.0.1:8081" "${demo_dirs[@]}"
    "$bin" config set adminpanel.demo_read_only true "${demo_dirs[@]}"
fi
# Visitors cannot update it, and this build number would always look out of date.
"$bin" config set updates.check false "${demo_dirs[@]}"
chown -R "root:$user" "$demo_config"
chmod -R u=rwX,g=rX,o= "$demo_config"
chown -R "$user:$user" "$demo_data"
demo tunnel status | grep -q '^Tunnel: enabled' || demo tunnel enable

sed -e "s#$config_dir#$demo_config#g" -e "s#$data_dir#$demo_data#g" /etc/systemd/system/sbox-ns.service \
    > /etc/systemd/system/sbox-ns-demo.service
systemctl daemon-reload
systemctl enable --now sbox-ns-demo

demo_url="$(demo tunnel status | sed -n 's/^Public URL: //p')"
for _ in $(seq 1 30); do
    if curl -fsS -m 5 "$demo_url/health" >/dev/null 2>&1; then break; fi
    sleep 2
done
if ! curl -fsS -m 5 "$demo_url/health"; then
    echo "demo did not become reachable at $demo_url" >&2
    journalctl -u sbox-ns-demo --no-pager -n 40 >&2 || true
    exit 1
fi
echo
echo "demo: $demo_url"
free -m

curl -fsS -m 5 "http://127.0.0.1:$port/v3/server-info"; echo
