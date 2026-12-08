#!/usr/bin/env bash
# Installs the Nami panel (PostgreSQL, Redis, the panel and Caddy for HTTPS) with Docker on Linux.
# Run again to upgrade to the latest version: the database is backed up first, and the answers and
# data are kept.
#
#   curl -fsSL https://github.com/supanami/nami-releases/raw/main/install.sh | sudo bash
#
# A first install asks for the language, the domain and the administrator's email and password,
# unless NAMI_LANG (zh or en), NAMI_DOMAIN and NAMI_ADMIN_EMAIL give them; the password is generated
# when left empty or with no terminal to ask on.
#   --uninstall          stop and remove the containers, keeping the data
#   --uninstall --purge  also remove the data and /opt/nami, once the domain is typed to confirm
set -euo pipefail

dir=/opt/nami
base=${NAMI_BASE:-https://github.com/supanami/nami-releases/raw/main}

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

# Dumps the running database before an upgrade, keeping the latest five dumps.
backup() {
  [[ -n $(docker compose ps -q postgres 2>/dev/null) ]] || return 0
  local file
  file=backups/$(date +%Y%m%d-%H%M%S).dump
  install -d -m 0700 backups
  say "备份数据库到 $dir/$file" "Backing up the database to $dir/$file"
  docker compose exec -T postgres pg_dump -U nami -Fc nami >"$file" || {
    rm -f "$file"
    fail "备份失败，没有升级" "the backup failed; nothing was upgraded"
  }
  local dumps=(backups/*.dump) # named by time, so oldest first
  ((${#dumps[@]} <= 5)) || rm -f "${dumps[@]:0:${#dumps[@]}-5}"
}

uninstall() {
  if [[ -f $dir/compose.yaml ]]; then
    if [[ ${1:-} == --purge ]]; then
      if has_tty; then
        local domain answer
        domain=$(env_value NAMI_DOMAIN)
        read -r -p "$(t "将永久删除数据库、配置、日志和备份，输入域名 $domain 确认" \
          "This deletes the database, configuration, logs and backups for good; type the domain $domain to confirm"): " \
          answer </dev/tty
        [[ $answer == "$domain" ]] || fail "域名不符，没有删除" "the domain does not match; nothing was removed"
      fi
      docker compose -f "$dir/compose.yaml" down --volumes
      rm -rf "$dir"
    else
      docker compose -f "$dir/compose.yaml" down
    fi
  fi
  say "Nami 已卸载" "Nami is uninstalled"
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
  if [[ ${1:-} == --uninstall ]]; then
    uninstall "${2:-}"
    return
  fi

  install -d -m 0700 "$dir"
  cd "$dir"
  install -d -o 65534 -g 65534 -m 0750 data
  local admin='' admin_password=''
  if [[ ! -f .env ]]; then
    choose_lang
    check_ports
    configure
  fi
  ensure_docker
  backup
  curl -fsSL --retry 3 -o compose.yaml "$base/compose.yaml" || fail "下载 compose.yaml 失败" "could not download compose.yaml"
  docker compose up -d --remove-orphans --wait --wait-timeout 300 ||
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
