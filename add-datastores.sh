#!/usr/bin/env bash
# Giám sát PostgreSQL, MariaDB/MySQL, Redis/Valkey và RabbitMQ đang chạy trong Docker trên máy này.
# Máy giám sát ở máy khác:  sudo bash add-datastores.sh --monitor IP [--ip IP] [--name TEN] [--env MT] [--site SITE]
# Máy giám sát là máy này:  sudo bash add-datastores.sh --register /thu/muc/cai/central
set -euo pipefail

PG_IMAGE="quay.io/prometheuscommunity/postgres-exporter:v0.21.1"
MYSQL_IMAGE="prom/mysqld-exporter:v0.21.0"
REDIS_IMAGE="oliver006/redis_exporter:v1.100.0"
PROXY_IMAGE="nginx:1.30-alpine"
CENTRAL_NETWORK="tcg-monitoring-network"
PREFIX="tcg-exp-"
DB_USER="tcg_monitor"
STATE_DIR="${TCG_STATE_DIR:-/etc/tcg-exporters}"
UNIT_DIR="${TCG_UNIT_DIR:-/etc/systemd/system}"
FW_UNIT="tcg-datastores-firewall"

die() { echo "LỖI: $*" >&2; exit 1; }

valid_ip() {
  local part
  [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  for part in ${1//./ }; do ((10#$part <= 255)) || return 1; done
}

monitor="" ip="" register="" name="$(hostname -s 2>/dev/null || hostname)" environment="production" site="HO"
while (($#)); do
  case "$1" in
    --monitor) monitor="${2:?}"; shift 2 ;;
    --register) register="${2:?}"; shift 2 ;;
    --ip) ip="${2:?}"; shift 2 ;;
    --name) name="${2:?}"; shift 2 ;;
    --env) environment="${2:?}"; shift 2 ;;
    --site) site="${2:?}"; shift 2 ;;
    -h|--help) sed -n '2,4p' "$0"; exit 0 ;;
    *) die "Tùy chọn không hợp lệ: $1" ;;
  esac
done

[[ "$(id -u)" == 0 ]] || die "Cần chạy bằng sudo."
for value in "$name" "$environment" "$site"; do
  [[ "$value" =~ ^[A-Za-z0-9._-]+$ ]] || die "Tên không hợp lệ: $value"
done
for tool in docker curl od; do
  command -v "$tool" >/dev/null 2>&1 || die "Thiếu lệnh $tool."
done
docker info >/dev/null 2>&1 || die "Không truy cập được Docker daemon."

# Hai chế độ: máy giám sát ở ngay đây thì exporter vào mạng của Central, không mở cổng nào.
if [[ -z "$monitor" ]]; then
  docker network inspect "$CENTRAL_NETWORK" >/dev/null 2>&1 ||
    die "Thiếu --monitor IP (máy này không chạy máy giám sát)."
  if [[ -n "$register" ]]; then
    [[ -f "$register/scripts/add-target.py" ]] || die "Không phải thư mục cài Central: $register"
  fi
else
  valid_ip "$monitor" || die "IP máy giám sát không hợp lệ: $monitor"
  [[ -z "$register" ]] || die "--register chỉ dùng khi máy giám sát là máy này (bỏ --monitor)."
  for tool in ip ss iptables systemctl; do
    command -v "$tool" >/dev/null 2>&1 || die "Thiếu lệnh $tool."
  done
  route="$(ip -4 route get "$monitor")" || die "Không có đường đi tới $monitor."
  [[ "$route" != local\ * ]] || die "$monitor chính là máy này: bỏ --monitor."
  [[ -n "$ip" ]] || ip="$(sed -n 's/.* src \([0-9.]*\).*/\1/p' <<<"$route" | head -n1)"
  valid_ip "$ip" && [[ "$ip" != 0.0.0.0 && "$ip" != 127.* ]] || die "IP của máy này không hợp lệ: '$ip'. Chỉ định bằng --ip."
fi

umask 077
mkdir -p "$STATE_DIR"

kind_of() { # tên image
  local repo="${1%@*}"
  repo="${repo##*/}"
  case "${repo%%:*}" in
    postgres|pgvector|postgis) echo postgres ;;
    mariadb|mysql) echo mysql ;;
    redis|valkey) echo redis ;;
    rabbitmq) echo rabbitmq ;;
  esac
}

# Mật khẩu của tài khoản giám sát: giữ nguyên qua các lần chạy.
secret_for() { # tên exporter
  local file="$STATE_DIR/$1.secret"
  [[ -s "$file" ]] || od -An -N24 -tx1 /dev/urandom | tr -d ' \n' >"$file"
  cat "$file"
}

pull_image() {
  docker image inspect "$1" >/dev/null 2>&1 || docker pull "$1" >/dev/null || { echo "Không tải được image $1." >&2; return 1; }
}

# Các hàm prepare_* tạo tài khoản và đặt: IMAGE, INSIDE_PORT, BASE_PORT, METRIC, RUN_ARGS, CMD_ARGS.
prepare_postgres() { # container, địa chỉ DB, tên exporter
  local db="$1" address="$2" user password version collectors
  user="$(docker exec "$db" printenv POSTGRES_USER 2>/dev/null || echo postgres)"
  password="$(secret_for "$3")"
  # Tắt ghi câu lệnh của phiên này để mật khẩu không xuất hiện trong log database.
  docker exec -i "$db" psql -v ON_ERROR_STOP=1 -q -U "$user" -d postgres >/dev/null <<SQL || { echo "không tạo được tài khoản giám sát (cần quyền quản trị, không chạy trên bản replica)"; return 1; }
-- Chỉ đặt tham số mà phiên bản này có.
SELECT set_config(name, CASE name WHEN 'log_statement' THEN 'none' WHEN 'log_min_error_statement' THEN 'panic'
  WHEN 'log_transaction_sample_rate' THEN '0' ELSE '-1' END, false)
FROM pg_settings WHERE name IN ('log_statement', 'log_min_error_statement', 'log_min_duration_statement',
  'log_min_duration_sample', 'log_transaction_sample_rate');
DO \$\$ BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '$DB_USER') THEN CREATE ROLE $DB_USER; END IF; END \$\$;
ALTER ROLE $DB_USER WITH LOGIN CONNECTION LIMIT 5 PASSWORD '$password';
GRANT pg_monitor TO $DB_USER;
SQL
  version="$(docker exec "$db" psql -At -U "$user" -d postgres -c 'SHOW server_version_num')"
  collectors=(--collector.database_wraparound --collector.long_running_transactions --collector.postmaster
    --collector.process_idle --collector.stat_activity_autovacuum)
  ((version < 170000)) || collectors+=(--collector.stat_checkpointer)
  printf 'DATA_SOURCE_USER=%s\nDATA_SOURCE_PASS=%s\n' "$DB_USER" "$password" >"$STATE_DIR/$3.env"
  IMAGE="$PG_IMAGE" INSIDE_PORT=9187 BASE_PORT=9187 METRIC='^pg_up 1'
  RUN_ARGS=(--env-file "$STATE_DIR/$3.env")
  CMD_ARGS=("--datasource.uri=$address:5432/postgres?sslmode=disable" --config.file= "${collectors[@]}")
}

# Tài khoản giám sát không được vào binlog (tránh lệch replica) hay log truy vấn (lộ mật khẩu).
MYSQL_QUIET="SET SESSION sql_log_bin=0; SET SESSION sql_log_off=1; SET SESSION long_query_time=31536000;"

# Chạy client bằng mật khẩu root sẵn có trong container; mật khẩu không ra khỏi container.
# shellcheck disable=SC2016  # các biến được mở rộng bên trong container
mysql_admin() {
  docker exec -i "$1" sh -c '
    p="${MARIADB_ROOT_PASSWORD:-${MYSQL_ROOT_PASSWORD:-}}"
    [ -n "$p" ] || p="$(cat "${MARIADB_ROOT_PASSWORD_FILE:-${MYSQL_ROOT_PASSWORD_FILE:-/nonexistent}}" 2>/dev/null)"
    [ -n "$p" ] || exit 3
    client="$(command -v mariadb || command -v mysql)"
    MYSQL_PWD="$p" exec "$client" -uroot'
}

prepare_mysql() {
  local db="$1" address="$2" password
  password="$(secret_for "$3")"
  # Chỉ đọc số liệu, không cấp SELECT trên dữ liệu ứng dụng.
  mysql_admin "$db" >/dev/null <<SQL || { echo "không tạo được tài khoản giám sát (cần mật khẩu root trong biến môi trường của container)"; return 1; }
$MYSQL_QUIET
CREATE USER IF NOT EXISTS '$DB_USER'@'%' IDENTIFIED BY '$password' WITH MAX_USER_CONNECTIONS 3;
ALTER USER '$DB_USER'@'%' IDENTIFIED BY '$password';
GRANT PROCESS, REPLICATION CLIENT ON *.* TO '$DB_USER'@'%';
GRANT SELECT ON performance_schema.* TO '$DB_USER'@'%';
SQL
  # MariaDB tách quyền xem trạng thái replica; MySQL không có quyền này.
  mysql_admin "$db" >/dev/null 2>&1 <<SQL || true
$MYSQL_QUIET
GRANT REPLICA MONITOR ON *.* TO '$DB_USER'@'%';
SQL
  printf 'MYSQLD_EXPORTER_PASSWORD=%s\n' "$password" >"$STATE_DIR/$3.env"
  IMAGE="$MYSQL_IMAGE" INSIDE_PORT=9104 BASE_PORT=9104 METRIC='^mysql_up 1'
  RUN_ARGS=(--env-file "$STATE_DIR/$3.env")
  CMD_ARGS=("--mysqld.address=$address:3306" "--mysqld.username=$DB_USER" --exporter.max_open_connections=1)
}

redis_password() { # container
  local value
  value="$(docker exec "$1" printenv REDIS_PASSWORD 2>/dev/null || true)"
  [[ -n "$value" ]] || value="$(docker inspect --format '{{range .Config.Cmd}}{{println .}}{{end}}' "$1" |
    awk 'found {print; exit} $0 == "--requirepass" {found=1}')"
  printf '%s' "$value"
}

prepare_redis() {
  local db="$1" address="$2" password answer
  password="$(redis_password "$db")"
  # shellcheck disable=SC2016
  answer="$(REDISCLI_AUTH="$password" docker exec -e REDISCLI_AUTH "$db" sh -c \
    '[ -n "$REDISCLI_AUTH" ] || unset REDISCLI_AUTH; "$(command -v redis-cli || command -v valkey-cli)" ping' 2>&1 || true)"
  [[ "$answer" == *PONG* ]] ||
    { echo "không đăng nhập được (mật khẩu không nằm ở biến REDIS_PASSWORD hay --requirepass)"; return 1; }
  # /scrape cho người gọi chọn địa chỉ đích và gửi mật khẩu này tới đó: tắt.
  printf 'REDIS_ADDR=redis://%s:6379\nREDIS_PASSWORD=%s\nREDIS_EXPORTER_DISABLE_SCRAPE_ENDPOINT=true\n' \
    "$address" "$password" >"$STATE_DIR/$3.env"
  IMAGE="$REDIS_IMAGE" INSIDE_PORT=9121 BASE_PORT=9121 METRIC='^redis_up 1'
  RUN_ARGS=(--env-file "$STATE_DIR/$3.env") CMD_ARGS=()
}

prepare_rabbitmq() {
  local db="$1" address="$2"
  docker exec "$db" rabbitmq-plugins enable rabbitmq_prometheus >/dev/null 2>&1 ||
    { echo "không bật được plugin rabbitmq_prometheus"; return 1; }
  # RabbitMQ không mở thêm được cổng khi đang chạy: chuyển tiếp qua một nginx nhỏ.
  # Phân giải lại tên mỗi lần gọi để container database tạo lại (đổi IP) vẫn đọc được.
  cat >"$STATE_DIR/$3.conf" <<NGINX
server {
  listen 15692;
  resolver 127.0.0.11 valid=10s;
  set \$upstream http://$address:15692;
  location /metrics { proxy_pass \$upstream; }
  location / { return 404; }
}
NGINX
  chmod 0644 "$STATE_DIR/$3.conf"
  IMAGE="$PROXY_IMAGE" INSIDE_PORT=15692 BASE_PORT=15692 METRIC='^rabbitmq_identity_info'
  RUN_ARGS=(-v "$STATE_DIR/$3.conf:/etc/nginx/conf.d/default.conf:ro") CMD_ARGS=()
}

used_ports=" "
# Exporter đã có thì giữ nguyên cổng, nếu không đích đã đăng ký trở nên sai.
choose_port() { # tên exporter, cổng bắt đầu -> đặt biến PORT
  local current candidate
  current="$(docker inspect --format '{{range $k, $v := .HostConfig.PortBindings}}{{(index $v 0).HostPort}}{{end}}' "$1" 2>/dev/null || true)"
  if [[ -n "$current" ]]; then
    PORT="$current"
  else
    for ((candidate = $2; candidate < $2 + 50; candidate++)); do
      [[ "$used_ports" != *" $candidate "* ]] || continue
      ss -Hltn | awk '{print $4}' | grep -E "(^|:|\])$candidate\$" >/dev/null && continue
      break
    done
    PORT="$candidate"
  fi
  used_ports+="$PORT "
}

# Cổng publish của Docker không đi qua INPUT nên phải chặn ở chuỗi DOCKER-USER.
# --ctdir ORIGINAL: thiếu nó thì rule khớp cả gói trả lời của exporter và máy giám sát cũng không đọc được.
rule_for() { echo "DOCKER-USER -p tcp -m conntrack --ctdir ORIGINAL --ctorigdst $ip --ctorigdstport $1 ! -s $monitor -j DROP"; }

open_only_to_monitor() { # cổng
  local rule
  rule="$(rule_for "$1")"
  # shellcheck disable=SC2086
  iptables -C $rule 2>/dev/null || iptables -I $rule
}

# Ghi unit để rule còn sau khi khởi động lại, rồi gỡ rule cũ không còn dùng.
save_firewall() { # các cổng đang dùng
  local unit="$UNIT_DIR/$FW_UNIT.service" old="" port rule
  [[ ! -f "$unit" ]] || old="$(sed -n "s/^ExecStart=.*|| iptables -I \(.*\)'\$/\1/p" "$unit")"
  {
    # StartLimitIntervalSec=0: unit được khởi động lại sau mỗi database, mặc định systemd chặn từ lần thứ 6 trong 10 giây.
    # Chạy trước Docker để không có khoảng hở lúc khởi động: tự tạo chuỗi, Docker giữ nguyên rule trong đó.
    printf '[Unit]\nDescription=Chi may giam sat duoc doc exporter cua database\nBefore=docker.service\nStartLimitIntervalSec=0\n\n'
    printf '[Service]\nType=oneshot\nRemainAfterExit=yes\n'
    printf "ExecStart=/bin/sh -c 'iptables -N DOCKER-USER 2>/dev/null || true'\n"
    for port in "$@"; do
      rule="$(rule_for "$port")"
      printf "ExecStart=/bin/sh -c 'iptables -C %s 2>/dev/null || iptables -I %s'\n" "$rule" "$rule"
    done
    printf '\n[Install]\nWantedBy=multi-user.target\n'
  } >"$unit"
  chmod 0644 "$unit"
  systemctl daemon-reload
  systemctl enable "$FW_UNIT" >/dev/null 2>&1
  systemctl restart "$FW_UNIT"
  while IFS= read -r rule; do
    [[ -n "$rule" ]] || continue
    for port in "$@"; do
      [[ "$rule" != "$(rule_for "$port")" ]] || continue 2
    done
    # shellcheck disable=SC2086
    iptables -D $rule 2>/dev/null || true
  done <<<"$old"
}

wait_metric() { # tên exporter, cổng bên trong, mẫu dòng số liệu
  local address
  for _ in $(seq 30); do
    address="$(grep -m1 . <<<"$(docker inspect --format '{{range .NetworkSettings.Networks}}{{println .IPAddress}}{{end}}' "$1" 2>/dev/null)" || true)"
    if [[ -n "$address" ]] &&
      curl -fsS --noproxy '*' --max-time 10 "http://$address:$2/metrics" 2>/dev/null | grep -E "$3" >/dev/null; then
      return 0
    fi
    sleep 2
  done
  return 1
}

# Cổng của mọi exporter đã có, kể cả exporter của database đang tắt: phải giữ rule và không cấp trùng.
remember_port() { # cổng
  [[ " ${ports[*]} " == *" $1 "* ]] || ports+=("$1")
  [[ "$used_ports" == *" $1 "* ]] || used_ports+="$1 "
}

done_list=() failed=() ports=() names=" "
if [[ -n "$monitor" ]]; then
  # Không có đường nhảy vào DOCKER-USER thì không chặn được cổng Docker publish.
  grep -qF -- '-j DOCKER-USER' <<<"$(iptables -S FORWARD)" ||
    die "iptables không dùng chuỗi DOCKER-USER (Docker tắt iptables, rootless hoặc nftables): không mở cổng."
  while IFS= read -r exporter; do
    [[ "$exporter" == "$PREFIX"* ]] || continue
    port="$(docker inspect --format '{{range $k, $v := .HostConfig.PortBindings}}{{(index $v 0).HostPort}}{{end}}' "$exporter" 2>/dev/null || true)"
    [[ -n "$port" ]] || continue
    open_only_to_monitor "$port"
    remember_port "$port"
  done < <(docker ps -a --format '{{.Names}}')
  ((${#ports[@]} == 0)) || save_firewall "${ports[@]}"
fi

while IFS= read -r db; do
  # "docker ps" hiện mã image khi tag đã chuyển sang bản mới, nên đọc tên image từ cấu hình container.
  kind="$(kind_of "$(docker inspect --format '{{.Config.Image}}' "$db")")"
  [[ -n "$kind" ]] || continue
  [[ "$db" != "$PREFIX"* && "$db" != tcg-monitoring-* ]] || continue
  exporter="$PREFIX${db//_/-}"
  echo "== $db ($kind)"
  [[ "$names" != *" $exporter "* ]] || { failed+=("$db: trùng tên exporter $exporter với container khác"); continue; }
  names+="$exporter "

  network="" internal_only=false
  while IFS= read -r candidate; do
    case "$candidate" in ""|host|none) continue ;; esac
    # Mạng internal không publish được cổng: chỉ dùng được khi máy giám sát nối thẳng vào exporter.
    if [[ -n "$monitor" && "$(docker network inspect --format '{{.Internal}}' "$candidate")" == true ]]; then
      internal_only=true
      continue
    fi
    network="$candidate"
    break
  done <<<"$(docker inspect --format '{{range $k, $v := .NetworkSettings.Networks}}{{println $k}}{{end}}' "$db")"
  if [[ -z "$network" ]]; then
    reason="không có mạng Docker dùng được (mạng host hoặc none chưa hỗ trợ)"
    [[ "$internal_only" == false ]] || reason="chỉ ở mạng internal nên không mở được cổng cho máy giám sát"
    failed+=("$db: $reason")
    continue
  fi
  address="$db"
  if [[ "$network" == bridge ]]; then
    address="$(docker inspect --format '{{.NetworkSettings.Networks.bridge.IPAddress}}' "$db")"
    echo "   Mạng bridge mặc định: IP của database có thể đổi sau khi khởi động lại, khi đó chạy lại script."
  fi

  if ! "prepare_$kind" "$db" "$address" "$exporter" >"$STATE_DIR/.reason"; then
    failed+=("$db: $(cat "$STATE_DIR/.reason")")
    continue
  fi
  pull_image "$IMAGE" || { failed+=("$db: không tải được image"); continue; }

  publish=()
  if [[ -n "$monitor" ]]; then
    choose_port "$exporter" "$BASE_PORT"
    # Chặn cổng trước khi exporter chạy: số liệu không có xác thực.
    open_only_to_monitor "$PORT"
    publish=(-p "$ip:$PORT:$INSIDE_PORT")
    remember_port "$PORT"
    # Lưu trước khi chạy: dừng giữa chừng rồi khởi động lại máy thì cổng vẫn đóng.
    save_firewall "${ports[@]}"
  else
    PORT="$INSIDE_PORT"
  fi

  docker rm -f "$exporter" >/dev/null 2>&1 || true
  docker create --name "$exporter" --restart unless-stopped --network "$network" \
    --memory 128m --pids-limit 128 --security-opt no-new-privileges:true \
    --log-opt max-size=5m --log-opt max-file=2 --label tcg.monitoring.logs=off \
    "${publish[@]}" "${RUN_ARGS[@]}" "$IMAGE" "${CMD_ARGS[@]}" >/dev/null ||
    { failed+=("$db: không tạo được exporter"); continue; }
  [[ -n "$monitor" ]] || docker network connect "$CENTRAL_NETWORK" "$exporter" ||
    { failed+=("$db: không nối được vào mạng Central"); continue; }
  docker start "$exporter" >/dev/null || { failed+=("$db: exporter không khởi động được"); continue; }

  if ! wait_metric "$exporter" "$INSIDE_PORT" "$METRIC"; then
    failed+=("$db: exporter chưa đọc được database, xem: docker logs $exporter")
    continue
  fi
  if [[ -n "$monitor" ]]; then
    target="$ip:$PORT"
    curl -fsS --noproxy '*' --max-time 10 "http://$target/metrics" >/dev/null 2>&1 ||
      { failed+=("$db: exporter chạy nhưng cổng $target không mở được, xem: docker port $exporter"); continue; }
  else
    target="$exporter:$INSIDE_PORT"
  fi
  done_list+=("$kind $target $db")
done < <(docker ps --format '{{.Names}}')
rm -f "$STATE_DIR/.reason"

echo
if ((${#done_list[@]} == 0 && ${#failed[@]} == 0)); then
  echo "Không thấy container PostgreSQL, MariaDB/MySQL, Redis hay RabbitMQ nào đang chạy."
  exit 0
fi
if ((${#done_list[@]})); then
  echo "Đã giám sát được ${#done_list[@]} database/cache:"
  printf '  %s\n' "${done_list[@]}"
  arguments() { # kind đích tên
    echo "--kind $1 --target $2 --label environment=$environment --label site=$site --label host=$name --label hostname=$name --label service=$3"
  }
  if [[ -n "$register" ]]; then
    owner="$(stat -c %U "$register")"
    for item in "${done_list[@]}"; do
      read -r kind target db <<<"$item"
      # shellcheck disable=SC2046  # các tham số đã được kiểm tra, không chứa khoảng trắng
      runuser -u "$owner" -- python3 "$register/scripts/add-target.py" $(arguments "$kind" "$target" "$db") >/dev/null ||
        failed+=("$db: không đăng ký được đích $target")
    done
    echo "Đã đăng ký vào $register."
  else
    echo
    echo "Đăng ký trên máy giám sát, trong thư mục cài Central:"
    echo
    for item in "${done_list[@]}"; do
      read -r kind target db <<<"$item"
      echo "  python3 scripts/add-target.py $(arguments "$kind" "$target" "$db")"
    done
  fi
fi
if ((${#failed[@]})); then
  echo
  echo "CHƯA giám sát được:" >&2
  printf '  %s\n' "${failed[@]}" >&2
  exit 1
fi
