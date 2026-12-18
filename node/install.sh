#!/usr/bin/env bash
# Published with the latest node release. The panel pipes one Base64 credential
# on stdin to keep the secret out of sudo arguments and process listings.
set -euo pipefail

# Filled together when publishing the Node release.
repository=supanami/nami-releases
version=1.1.0
sha256_x86_64=e2c7047e2a9b5ca2c35a25de4989e592938f514bb7ca25b8d0b83716261f8be4
sha256_aarch64=1a88217a12426c772a569f1b554baa6e300dbb8c7cd363590b0e29656654a6b0

fail() {
  printf '%s\n' "$*" >&2
  exit 1
}

main() {
  [[ $EUID == 0 && $(uname -s) == Linux ]] || fail "Run as root on Linux"
  command -v systemctl >/dev/null || fail "systemd is required"
  [[ $# -le 1 ]] || fail "Expected one node credential"
  local credential decoded role url pin token arch digest
  if [[ $# == 1 ]]; then
    credential=$1
  else
    IFS= read -r credential || fail "Missing node credential"
  fi
  # All three fields are ASCII and contain no spaces. Never eval the payload.
  decoded=$(printf '%s' "$credential" | base64 -d 2>/dev/null) || fail "Invalid node credential"
  IFS=' ' read -r url pin token <<<"$decoded"
  [[ $decoded == "$url $pin $token" && $pin =~ ^[A-Za-z0-9_-]{43}$ &&
     $url =~ ^https://[^/?#@[:space:]\"\\]+$ &&
     $token =~ ^(edge|relay)\.[a-f0-9-]{36}\.[A-Za-z0-9_-]{43}$ ]] || fail "Invalid node credential"
  role=${token%%.*}
  unset credential decoded
  case $(uname -m) in
    x86_64|amd64) arch=x86_64; digest=$sha256_x86_64 ;;
    aarch64|arm64) arch=aarch64; digest=$sha256_aarch64 ;;
    *) fail "Unsupported architecture" ;;
  esac

  [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && $digest =~ ^[a-f0-9]{64}$ ]] ||
    fail "Use the published installer from the panel"

  local user=nami-node service=nami-node.service config=/etc/nami-node/config.toml
  local base=https://github.com/$repository/releases/download/node-v$version
  local archive=nami-node-$arch-linux.gz
  umask 077
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  cd "$work"
  curl -fsSL --retry 3 -o "$archive" "$base/$archive"
  printf '%s  %s\n' "$digest" "$archive" | sha256sum -c -
  gzip -dc "$archive" >nami-node
  chmod 0700 nami-node
  [[ $(./nami-node --version) == "nami-node $version" ]] || fail "Unexpected node version"
  # Serialize read/modify/write, even if two panel commands run together.
  install -d -m 0711 /etc/nami-node
  exec 9</etc/nami-node
  flock 9
  if [[ -e /etc/nami-node/panel.pub && $(cat /etc/nami-node/panel.pub) != "$pin" ]]; then
    fail "Panel public key changed. Verify the new key independently before replacing panel.pub."
  fi
  printf '%s\n' "$pin" >panel.pub
  if [[ -e $config ]]; then
    cp -p "$config" config.toml
  fi
  ./nami-node configure "$role" --server-url "$url" <<<"$token"
  unset token
  ./nami-node check

  id -u "$user" >/dev/null 2>&1 ||
    useradd --system --user-group --no-create-home --shell "$(command -v nologin)" "$user"
  # Stage in a root-owned directory. The node can replace its own binary.
  install -d -o "$user" -g "$user" -m 0700 /opt/nami-node
  install -m 0755 nami-node /opt/.nami-node.new
  mv -Tf /opt/.nami-node.new /opt/nami-node/nami-node
  install -o root -g root -m 0444 panel.pub /etc/nami-node/.panel.pub.new
  mv -Tf /etc/nami-node/.panel.pub.new /etc/nami-node/panel.pub
  install -o "$user" -g "$user" -m 0400 config.toml /etc/nami-node/.config.new
  mv -Tf /etc/nami-node/.config.new "$config"
  cat >nami-node.service <<'UNIT'
[Unit]
Description=Nami Node
Wants=network-online.target
After=network-online.target

[Service]
User=nami-node
StateDirectory=nami-node
StateDirectoryMode=0700
ExecStart=/opt/nami-node/nami-node run --config /etc/nami-node/config.toml --state-dir /var/lib/nami-node
Restart=always
RestartSec=5
LimitNOFILE=1048576
UMask=0077
NoNewPrivileges=yes
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_BIND_SERVICE
PrivateTmp=yes
ProtectHome=yes
ProtectSystem=strict
ReadWritePaths=/opt/nami-node

[Install]
WantedBy=multi-user.target
UNIT
  install -m 0644 nami-node.service /etc/systemd/system/
  systemctl daemon-reload
  systemctl enable "$service"
  systemctl restart "$service"
  systemctl is-active --quiet "$service"
  printf 'nami-node %s (%s) installed. Check with systemctl status %s\n' "$version" "$role" "$service"
}

main "$@"
