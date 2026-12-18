#!/usr/bin/env bash
# Installs the Nami panel (PostgreSQL, Redis, the panel and Caddy for HTTPS) with Docker on Linux.
# Bootstrap a new installation. Upgrades of managed hosts go through GitHub Actions.
#
#   curl -fsSL https://github.com/supanami/nami-releases/raw/main/install.sh | sudo bash
#
# A first install asks for the language, the domain and the administrator's email and password,
# unless NAMI_LANG (zh or en), NAMI_DOMAIN and NAMI_ADMIN_EMAIL give them; the password is generated
# when left empty or with no terminal to ask on.
set -euo pipefail

dir=/opt/nami
version=1.1.0
compose_sha=ddb1b2a05055f161266d2bc86e8730729c9b457118bd30c309a71f0efc3b710a
base=https://github.com/supanami/nami-releases/releases/download/panel-v$version

lang=${NAMI_LANG:-}
if [[ $lang != zh && $lang != en ]]; then
  case ${LC_ALL:-${LC_MESSAGES:-${LANG:-}}} in zh*) lang=zh ;; *) lang=en ;; esac
fi

# Prints the Chinese or the English text, in the chosen language.
t() { if [[ $lang == zh ]]; then printf '%s' "$1"; else printf '%s' "$2"; fi; }
say() { t "$@" && echo; }

fail() {
  say "错误：$1" "Error: $2" >&2
  exit 1
}

random() { head -c "$1" /dev/urandom | base64 | tr '+/' '-_' | tr -d '=\n'; }

toml() {
  local value=${1//\\/\\\\}
  printf '"%s"' "${value//\"/\\\"}"
}

has_tty() { { : </dev/tty; } 2>/dev/null; }

env_value() { sed -n "s/^$1=//p" "$dir/.env" 2>/dev/null || true; }

ask() {
  local answer='' prompt
  prompt=$(t "$1" "$2")
  while [[ -z $answer ]]; do
    read -r -p "$prompt: " answer </dev/tty || fail "无法提问，请用环境变量提供：$1" "no terminal to ask: $2"
  done
  printf '%s' "$answer"
}

choose_lang() {
  [[ -z ${NAMI_LANG:-} ]] && has_tty || return 0
  local choice default=1
  [[ $lang == zh ]] || default=2
  printf '1) 简体中文\n2) English\n'
  while true; do
    read -r -p "语言 / Language [$default]: " choice </dev/tty
    case ${choice:-$default} in
      1) lang=zh && return ;;
      2) lang=en && return ;;
    esac
  done
}

# Prints the password typed twice, or nothing to have one generated.
ask_password() {
  local password again
  has_tty || return 0
  while true; do
    IFS= read -r -s -p "$(t "管理员密码，回车自动生成" "Admin password, Enter to generate"): " password </dev/tty
    echo >&2
    [[ -n $password ]] || return 0
    if ((${#password} < 8 || ${#password} > 64)); then
      say "需要 8 到 64 个字符" "It takes 8 to 64 characters" >&2
      continue
    fi
    IFS= read -r -s -p "$(t "再输入一次" "Again"): " again </dev/tty
    echo >&2
    [[ $password == "$again" ]] && break
    say "两次输入不一致" "They differ" >&2
  done
  printf '%s' "$password"
}

# Caddy needs ports 80 and 443 for itself.
check_ports() {
  local taken
  taken=$(ss -Hltnp '( sport = :80 or sport = :443 )' 2>/dev/null |
    sed -n 's/.*users:(("\([^"]*\)".*/\1/p' | sort -u | paste -sd, -) || return 0
  [[ -z $taken ]] || fail "80 或 443 端口已被 $taken 占用" "port 80 or 443 is taken by $taken"
}

ensure_docker() {
  if ! command -v docker >/dev/null; then
    say "安装 Docker" "Installing Docker"
    curl -fsSL https://get.docker.com | sh
  fi
  docker info >/dev/null 2>&1 || systemctl enable --now docker >/dev/null 2>&1 || true
  docker info >/dev/null 2>&1 || fail "Docker 没有运行" "Docker is not running"
  # 2.23.1 is the first to read a config given inline, as compose.yaml gives Caddy's.
  local version
  version=$(docker compose version --short 2>/dev/null || true)
  if ! [[ ${version#v} =~ ^([0-9]+)\.([0-9]+)\.([0-9]+) ]] ||
    ((BASH_REMATCH[1] * 10000 + BASH_REMATCH[2] * 100 + BASH_REMATCH[3] < 22301)); then
    fail "需要 Docker Compose 2.23.1 以上（当前：${version:-无}）" \
      "Docker Compose 2.23.1 or newer is required (found: ${version:-none})"
  fi
}

configure() {
  local domain=${NAMI_DOMAIN:-} admin_email=${NAMI_ADMIN_EMAIL:-}
  [[ -n $domain && -n $admin_email ]] || say "首次安装，请回答几个问题" "First install, a few questions"
  [[ -n $domain ]] || domain=$(ask "域名（DNS 已指向本机）" "Domain (DNS pointing here)")
  [[ -n $admin_email ]] || admin_email=$(ask "管理员邮箱" "Admin email")
  [[ $domain =~ ^[A-Za-z0-9.-]+$ ]] || fail "域名无效：$domain" "not a domain: $domain"
  local password postgres_password redis_password
  password=$(ask_password)
  [[ -n $password ]] || { password=$(random 18); admin_password=$password; }
  postgres_password=$(random 24)
  redis_password=$(random 24)
  umask 077
  cat >config.toml <<CONFIG
[server]
listen = "0.0.0.0:4433"

[web]
areas = ["admin", "user"]

[log]
level = "info"
retention_days = 30

[database]
host = "postgres"
port = 5432
name = "nami"
username = "nami"
password = "$postgres_password"
ssl_mode = "disable"

[cache]
host = "redis"
port = 6379
password = "$redis_password"

[secrets]
key = "$(random 32)"

# 首次启动时创建的管理员；创建后即可删除这一节
[admin]
email = $(toml "$admin_email")
password = $(toml "$password")
CONFIG
  cat >.env <<ENV
NAMI_LANG=$lang
NAMI_DOMAIN=$domain
POSTGRES_PASSWORD=$postgres_password
REDIS_PASSWORD=$redis_password
ENV
  umask 022
  chown 65534:65534 config.toml
  admin="$admin_email"
}

main() {
  [[ $(uname -s) == Linux ]] || fail "只支持 Linux" "Linux only"
  [[ $(id -u) -eq 0 ]] || fail "需要 root，请用 sudo 运行" "run as root (sudo)"
  local saved
  saved=$(env_value NAMI_LANG)
  [[ -n ${NAMI_LANG:-} || -z $saved ]] || lang=$saved
  [[ $# == 0 && $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && $compose_sha =~ ^[0-9a-f]{64}$ ]] ||
    fail "请使用已发布的安装脚本" "Use the published installer"
  if [[ -e $dir/compose.yaml || -e $dir/compose.override.yaml ]]; then
    fail "已有安装，请用部署工作流更新" "Use the deployment workflow for an existing installation"
  fi
  [[ ! -e $dir/.env && ! -e $dir/config.toml ]] ||
    fail "已有配置，请先检查安装状态" "Configuration exists. Check the installation before retrying."

  install -d -m 0700 "$dir"
  cd "$dir"
  install -d -o 65534 -g 65534 -m 0750 data
  local admin='' admin_password=''
  choose_lang
  check_ports
  ensure_docker
  if docker volume inspect nami_postgres >/dev/null 2>&1; then
    fail "发现旧数据库卷，请先核实数据" "Existing database volume found. Check your data before installing."
  fi
  curl -fsSL --retry 3 -o compose.download "$base/compose.yaml"
  printf '%s  compose.download\n' "$compose_sha" | sha256sum -c -
  configure
  docker compose -f compose.download config -q
  mv compose.download compose.yaml
  docker compose up -d --wait --wait-timeout 300 ||
    fail "服务没有全部启动，查看：docker compose -f $dir/compose.yaml logs${admin_password:+；初始管理员密码在 $dir/config.toml 的 [admin]}" \
      "not every service started, see: docker compose -f $dir/compose.yaml logs${admin_password:+; the initial admin password is under [admin] in $dir/config.toml}"

  local domain
  domain=$(env_value NAMI_DOMAIN)
  echo
  say "Nami 已启动：https://$domain" "Nami is running: https://$domain"
  if [[ -n $admin ]]; then
    say "管理员：$admin${admin_password:+  初始密码：$admin_password}" \
      "Admin: $admin${admin_password:+  initial password: $admin_password}"
    say "在后台设置里把公开地址设为 https://$domain，并配置邮件（SMTP）${admin_password:+；登录后请修改密码}" \
      "In Settings, set the public URL to https://$domain and set up email (SMTP)${admin_password:+, and change the password}"
  fi
  say "配置：$dir/config.toml  日志：$dir/data/logs" "Configuration: $dir/config.toml  Logs: $dir/data/logs"
}

# Called last, so a download cut short runs nothing.
main "$@"
