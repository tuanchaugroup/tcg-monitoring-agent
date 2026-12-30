#!/usr/bin/env bash
# Cài Postgres Exporter trên máy chạy PostgreSQL (không cần Docker) để Prometheus đọc số liệu database.
# Dùng: sudo bash add-postgres.sh [--monitor IP] [--ip IP] [--name TEN] [--env MOI_TRUONG] [--site SITE] [--role VAI_TRO]
set -euo pipefail

VERSION="0.21.1"
SHA_AMD64="02f316da4e9e409749d6f3b25102d3561cb408023110f3653f6514548926ff0c"
SHA_ARM64="a52fb28b0ae9975b75fb7eb55458941a5960ff05b16d9375816f9c7266c89828"
NAME_TAG="tcg-postgres-exporter"
# Trùng tên user Linux và role PostgreSQL để đăng nhập qua socket bằng "peer", không cần mật khẩu.
DB_USER="tcg_monitor"
PORT=9187
UNIT_DIR="${TCG_UNIT_DIR:-/etc/systemd/system}"
BIN_DIR="${TCG_BIN_DIR:-/usr/local/bin}"

die() { echo "LỖI: $*" >&2; exit 1; }

valid_ip() {
  local part
  [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  for part in ${1//./ }; do ((10#$part <= 255)) || return 1; done
}

monitor="" ip="" name="$(hostname -s 2>/dev/null || hostname)" environment="production" site="HO" role="database"
while (($#)); do
  case "$1" in
    --monitor) monitor="${2:?}"; shift 2 ;;
    --ip) ip="${2:?}"; shift 2 ;;
    --name) name="${2:?}"; shift 2 ;;
    --env) environment="${2:?}"; shift 2 ;;
    --site) site="${2:?}"; shift 2 ;;
    --role) role="${2:?}"; shift 2 ;;
    -h|--help) sed -n '2,3p' "$0"; exit 0 ;;
    *) die "Tùy chọn không hợp lệ: $1" ;;
  esac
done

[[ "$(id -u)" == 0 ]] || die "Cần chạy bằng sudo."
for value in "$name" "$environment" "$site" "$role"; do
  [[ "$value" =~ ^[A-Za-z0-9._-]+$ ]] || die "Tên không hợp lệ: $value"
done

if [[ -z "$monitor" && -t 0 ]]; then
  read -rp "IP của máy giám sát: " monitor
fi
[[ -n "$monitor" ]] || die "Thiếu IP của máy giám sát (--monitor)."
valid_ip "$monitor" || die "IP máy giám sát không hợp lệ: $monitor"

route="$(ip -4 route get "$monitor")" || die "Không có đường đi tới $monitor."
[[ "$route" != local\ * ]] || die "$monitor chính là máy này. Script này chỉ dùng cho máy khác."
if [[ -z "$ip" ]]; then
  ip="$(sed -n 's/.* src \([0-9.]*\).*/\1/p' <<<"$route" | head -n1)"
fi
valid_ip "$ip" || die "IP của máy này không hợp lệ: '$ip'. Chỉ định bằng --ip."
[[ "$ip" != 0.0.0.0 && "$ip" != 127.* ]] && ip -4 -o addr show | grep -E " inet ${ip//./\\.}(/| peer )" >/dev/null ||
  die "IP của máy này phải là địa chỉ đang gán trên một giao diện mạng: $ip"

for tool in curl ss iptables sha256sum tar psql runuser systemctl useradd; do
  command -v "$tool" >/dev/null 2>&1 || die "Thiếu lệnh $tool."
done
cd /

pg() { runuser -u postgres -- psql -XAtq -v ON_ERROR_STOP=1 "$@"; }
pg_version="$(pg -c 'show server_version_num')" ||
  die "Script không hỏi được PostgreSQL bằng user 'postgres'. PostgreSQL đã chạy chưa?"
((pg_version >= 130000)) || die "Cần PostgreSQL 13 trở lên (đang là $pg_version)."
pg_port="$(pg -c 'show port')"
socket_dir="$(pg -c 'show unix_socket_directories' | cut -d, -f1 | tr -d ' ')"
[[ "$socket_dir" == /* && "$pg_port" =~ ^[0-9]+$ ]] || die "Không xác định được socket của PostgreSQL."

holders="$(ss -Hltnp | awk -v a="$ip:$PORT" -v b="0.0.0.0:$PORT" -v c="*:$PORT" -v d="[::]:$PORT" '$4==a||$4==b||$4==c||$4==d')"
# Chạy lại thì cổng đang do chính exporter này giữ (tên tiến trình bị cắt còn 15 ký tự).
if [[ -n "$holders" && "$holders" != *'"tcg-postgres-ex'* ]]; then
  die "Cổng $PORT tại $ip đang bị chiếm. Xem bằng: ss -ltnp | grep $PORT"
fi

# Tải và kiểm tra chương trình trước khi đổi bất cứ thứ gì trên máy.
case "$(uname -m)" in
  x86_64) arch=amd64 sha="$SHA_AMD64" ;;
  aarch64) arch=arm64 sha="$SHA_ARM64" ;;
  *) die "Kiến trúc máy chưa hỗ trợ: $(uname -m)" ;;
esac
binary="$BIN_DIR/$NAME_TAG"
if ! { [[ -x "$binary" ]] && "$binary" --version 2>&1 | grep "version $VERSION" >/dev/null; }; then
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT
  package="postgres_exporter-$VERSION.linux-$arch"
  curl -fsSL --max-time 300 -o "$tmp/$package.tar.gz" \
    "https://github.com/prometheus-community/postgres_exporter/releases/download/v$VERSION/$package.tar.gz" ||
    die "Không tải được Postgres Exporter từ GitHub."
  echo "$sha  $tmp/$package.tar.gz" | sha256sum -c - >/dev/null ||
    die "Tệp tải về sai mã kiểm tra, không cài."
  tar -xzf "$tmp/$package.tar.gz" -C "$tmp"
  install -m 0755 "$tmp/$package/postgres_exporter" "$binary"
fi

# User hệ thống và role chỉ có quyền đọc số liệu (pg_monitor), không mật khẩu.
id "$DB_USER" >/dev/null 2>&1 ||
  useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$DB_USER"
pg -c "DO \$\$ BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '$DB_USER') THEN CREATE ROLE $DB_USER LOGIN CONNECTION LIMIT 5; END IF; IF NOT pg_has_role('$DB_USER', 'pg_monitor', 'member') THEN GRANT pg_monitor TO $DB_USER; END IF; END \$\$;" >/dev/null ||
  die "Không tạo được role $DB_USER (máy này là bản sao chỉ đọc thì chạy trên máy chính trước)."
[[ "$(runuser -u "$DB_USER" -- psql -XAtq -h "$socket_dir" -p "$pg_port" -d postgres -c 'select 1' || true)" == 1 ]] ||
  die "$DB_USER không đăng nhập được qua socket. pg_hba.conf cần dòng: local all all peer. Sửa rồi chạy lại."

# Chặn cổng trước khi chạy exporter: số liệu không có xác thực.
rule="INPUT -p tcp -d $ip --dport $PORT ! -i lo ! -s $monitor -j DROP"
guard="INPUT -p tcp -d $ip --dport $PORT ! -i lo ! -s $monitor -m comment --comment $NAME_TAG-tmp -j DROP"
# shellcheck disable=SC2086
iptables -I $guard
systemctl stop "$NAME_TAG-firewall" >/dev/null 2>&1 || true
cat >"$UNIT_DIR/$NAME_TAG-firewall.service" <<UNIT
[Unit]
Description=Chi may giam sat duoc doc cong $PORT
After=ufw.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'iptables -C $rule 2>/dev/null || iptables -I $rule'
ExecStop=/bin/sh -c 'iptables -D $rule 2>/dev/null || true'

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable "$NAME_TAG-firewall" >/dev/null
systemctl restart "$NAME_TAG-firewall"
# shellcheck disable=SC2086
iptables -D $guard
iptables -S INPUT | grep -- "--comment $NAME_TAG-tmp " | sed 's/^-A /-D /' |
  while read -r stale; do
    # shellcheck disable=SC2086
    iptables $stale
  done || true

if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status | grep "Status: active" >/dev/null; then
  LC_ALL=C ufw show added |
    sed -n "s/^ufw allow from \([0-9.]*\) to \([0-9.]*\) port $PORT proto tcp comment '$NAME_TAG'\$/\1 \2/p" |
    while read -r old_monitor old_ip; do
      [[ "$old_monitor $old_ip" == "$monitor $ip" ]] ||
        ufw delete allow from "$old_monitor" to "$old_ip" port "$PORT" proto tcp </dev/null
    done
  ufw allow from "$monitor" to "$ip" port "$PORT" proto tcp comment "$NAME_TAG"
fi

collectors="--collector.database_wraparound --collector.long_running_transactions --collector.postmaster --collector.process_idle --collector.stat_activity_autovacuum"
# pg_stat_checkpointer chỉ có từ PostgreSQL 17.
((pg_version < 170000)) || collectors+=" --collector.stat_checkpointer"
cat >"$UNIT_DIR/$NAME_TAG.service" <<UNIT
[Unit]
Description=Postgres Exporter cho may giam sat
After=network-online.target postgresql.service $NAME_TAG-firewall.service
Wants=network-online.target $NAME_TAG-firewall.service
StartLimitIntervalSec=0

[Service]
User=$DB_USER
Environment="DATA_SOURCE_NAME=user=$DB_USER host=$socket_dir port=$pg_port dbname=postgres sslmode=disable"
ExecStart=$binary --web.listen-address=$ip:$PORT $collectors
Restart=always
RestartSec=5
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateDevices=yes
MemoryMax=256M

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable "$NAME_TAG" >/dev/null
systemctl restart "$NAME_TAG"

ready=false
for _ in $(seq 30); do
  if curl -fsS --noproxy '*' --max-time 10 "http://$ip:$PORT/metrics" 2>/dev/null | grep -E '^pg_up(\{[^}]*\})? 1$' >/dev/null; then
    ready=true
    break
  fi
  sleep 1
done
[[ "$ready" == true ]] || die "Postgres Exporter chưa đọc được database. Xem: journalctl -u $NAME_TAG -n 50"

cat <<MSG
XONG phần cài trên $name ($ip): Postgres Exporter đang đọc được PostgreSQL.
Chưa kiểm tra được từ máy giám sát. Trên máy giám sát ($monitor), chạy:

  curl -s --max-time 5 http://$ip:$PORT/metrics | grep '^pg_up'

Ra "pg_up 1" thì đăng ký, trong thư mục cài Central:

  python3 scripts/add-target.py --kind postgres --target $ip:$PORT --label environment=$environment --label site=$site --label host=$name --label hostname=$name --label role=$role
MSG
