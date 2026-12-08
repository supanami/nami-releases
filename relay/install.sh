#!/usr/bin/env bash
# Installs the Relay on a systemd Linux host (x86_64 or aarch64), and stays on it as the command
# nami-relay that manages it. The admin console shows the install command for each relay group:
#
#   curl -fsSL https://github.com/supanami/nami-releases/raw/main/relay/install.sh \
#     | sudo SERVER_URL='https://panel.example.com' RELAY_TOKEN='relay.…' bash
#
# Without SERVER_URL and RELAY_TOKEN an existing configuration is kept. Without RELAY_VERSION
# the release that relay/latest.json names is installed.
set -euo pipefail

repository=supanami/nami-releases
script_url=https://github.com/$repository/raw/main/relay/install.sh
manifest_url=https://github.com/$repository/raw/main/relay/latest.json

user=nami-relay
binary=/opt/nami-relay/nami-relay
manager=/usr/local/bin/nami-relay
config_dir=/etc/nami-relay
state_dir=/var/lib/nami-relay
unit=/etc/systemd/system/nami-relay.service

fail() {
  printf '错误 / error: %s\n' "$*" >&2
  exit 1
}

need_root() {
  [[ $(id -u) -eq 0 ]] || fail "需要 root，请用 sudo 运行 / run as root (sudo)"
}

usage() {
  cat <<USAGE
nami-relay status               版本与运行状态 / version and state
nami-relay log                  实时日志 / follow the log
nami-relay start|stop|restart   启停服务 / control the service
nami-relay update [版本]         更新，默认最新版 / update, to the newest by default
nami-relay uninstall [--purge]  卸载，--purge 连状态一起删 / remove, --purge also the state
USAGE
}

install_relay() {
  need_root
  local arch version=${RELAY_VERSION:-}
  case $(uname -m) in
    x86_64 | amd64) arch=x86_64 ;;
    aarch64 | arm64) arch=aarch64 ;;
    *) fail "不支持的架构 / unsupported architecture: $(uname -m)" ;;
  esac
  if [[ -n ${SERVER_URL:-} || -n ${RELAY_TOKEN:-} ]]; then
    [[ -n ${SERVER_URL:-} && -n ${RELAY_TOKEN:-} ]] ||
      fail "SERVER_URL 和 RELAY_TOKEN 需要同时设置 / set both SERVER_URL and RELAY_TOKEN"
  elif [[ ! -f $config_dir/config.toml ]]; then
    fail "首次安装需要 SERVER_URL 和 RELAY_TOKEN / a first install needs SERVER_URL and RELAY_TOKEN"
  fi

  if [[ -z $version ]]; then
    version=$(curl -fsSL --retry 3 "$manifest_url" |
      sed -n 's/.*"version": *"\([^"]*\)".*/\1/p') || true
    [[ -n $version ]] || fail "找不到 Relay 的发布版本 / no Relay release found in $repository"
  fi

  echo "下载 / downloading Relay $version ($arch)"
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  curl -fsSL --retry 3 "https://github.com/$repository/releases/download/relay-v$version/nami-relay-$arch-linux.gz" |
    gunzip >"$work/nami-relay" || fail "下载失败 / download failed"
  chmod 0755 "$work/nami-relay"
  [[ $("$work/nami-relay" --version) == "nami-relay $version" ]] ||
    fail "下载的程序无法运行或版本不符 / the downloaded binary does not run or is not $version"
  # This script stays as the nami-relay command; piped in, it is fetched once more.
  if [[ -f ${BASH_SOURCE[0]:-} ]]; then
    cp "${BASH_SOURCE[0]}" "$work/manager"
  else
    curl -fsSL --retry 3 -o "$work/manager" "$script_url" || fail "下载失败 / download failed"
  fi

  id -u "$user" >/dev/null 2>&1 ||
    useradd --system --no-create-home --shell "$(command -v nologin || echo /bin/false)" "$user"
  # The Relay owns its binary's directory so it can upgrade itself without root.
  install -d -m 0755 -o "$user" -g "$user" "${binary%/*}"
  install -d -m 0750 -o root -g "$user" "$config_dir"
  install -d -m 0700 -o "$user" -g "$user" "$state_dir"
  install -m 0755 -o "$user" -g "$user" "$work/nami-relay" "$binary.new"
  mv -f "$binary.new" "$binary"
  install -m 0755 "$work/manager" "$manager"

  if [[ -n ${SERVER_URL:-} ]]; then
    [[ $SERVER_URL =~ ^https?://[^[:space:]\"\\]+$ ]] || fail "SERVER_URL 不是 http(s) 地址 / SERVER_URL is not an http(s) URL"
    [[ $RELAY_TOKEN =~ ^relay\.[^[:space:]\"\\]+$ ]] || fail "RELAY_TOKEN 无效 / RELAY_TOKEN is not a Relay token"
    (
      umask 077
      cat >"$config_dir/config.toml" <<CONFIG
server_url = "$SERVER_URL"
relay_token = "$RELAY_TOKEN"
CONFIG
    )
    chown "$user:$user" "$config_dir/config.toml"
  fi
  "$binary" check -c "$config_dir/config.toml" >/dev/null ||
    fail "配置无效 / the configuration does not hold: $config_dir/config.toml"

  cat >"$unit" <<UNIT
[Unit]
Description=Relay
Wants=network-online.target
After=network-online.target

[Service]
User=$user
ExecStart=$binary run -c $config_dir/config.toml
Restart=always
RestartSec=5
LimitNOFILE=1048576
AmbientCapabilities=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes

[Install]
WantedBy=multi-user.target
UNIT
  systemctl daemon-reload
  systemctl enable nami-relay.service >/dev/null 2>&1
  systemctl restart nami-relay.service

  echo "Relay $version 已安装并启动 / installed and running"
  usage
}

uninstall() {
  need_root
  systemctl disable --now nami-relay.service 2>/dev/null || true
  rm -f "$unit" "$manager"
  systemctl daemon-reload
  rm -rf "${binary%/*}" "$config_dir"
  if [[ ${1:-} == --purge ]]; then
    rm -rf "$state_dir"
    userdel "$user" 2>/dev/null || true
  fi
  echo "Relay 已卸载 / uninstalled"
}

main() {
  [[ $(uname -s) == Linux ]] || fail "只支持 Linux / Linux only"
  command -v systemctl >/dev/null || fail "需要 systemd / systemd is required"
  # Piped in, the script installs; as the installed command, it explains itself.
  local command=${1:-$([[ $0 == "$manager" ]] && echo help || echo install)}
  case $command in
    install) install_relay ;;
    status)
      "$binary" --version
      systemctl status nami-relay.service --no-pager
      ;;
    log) journalctl -u nami-relay.service -f ;;
    start | stop | restart)
      need_root
      systemctl "$command" nami-relay.service
      ;;
    update)
      need_root
      curl -fsSL --retry 3 "$script_url" | RELAY_VERSION=${2:-} bash
      ;;
    uninstall) uninstall "${2:-}" ;;
    help | -h | --help) usage ;;
    *)
      usage >&2
      exit 1
      ;;
  esac
}

# Called last, so a download cut short runs nothing.
main "$@"
