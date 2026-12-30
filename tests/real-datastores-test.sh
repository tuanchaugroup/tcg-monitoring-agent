#!/usr/bin/env bash
# Chạy add-datastores.sh với PostgreSQL, MariaDB, MySQL, Redis và RabbitMQ thật trên một máy CI dùng một lần.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/netns.sh
source "$ROOT/tests/netns.sh"
UNIT=tcg-datastores-firewall
PW=ci-only-password

install() {
  OUT="$(bash "$ROOT/add-datastores.sh" "$@" 2>&1 </dev/null)"
  RC=$?
  ((RC == 0)) || echo "$OUT" | sed 's/^/     | /'
  return "$RC"
}
scrape() { ip netns exec "$1" curl -s --noproxy '*' --max-time 10 "http://$HOST:$2/metrics" 2>/dev/null; }
has() { grep -E "$2" >/dev/null <<<"$1"; }
# Cổng exporter của một database, lấy từ dòng kết quả của script.
port_of() { sed -n "s/^  [a-z]* $HOST:\([0-9]*\) $1\$/\1/p" <<<"$OUT"; }
ready() { # tên container, lệnh kiểm tra
  local container="$1"
  shift
  for _ in $(seq 90); do
    docker exec "$container" "$@" >/dev/null 2>&1 && return 0
    sleep 2
  done
  echo "Container $container không sẵn sàng" >&2
  docker logs --tail 30 "$container" >&2
  return 1
}
# Một lần đọc duy nhất, dùng để khẳng định máy đó KHÔNG đọc được.
wait_up_once() { [[ -n "$(scrape "$1" "$2")" ]]; }
wait_up() { # máy, cổng, mẫu
  for _ in $(seq 30); do
    has "$(scrape "$1" "$2")" "$3" && return 0
    sleep 2
  done
  return 1
}

setup_netns
docker network create appnet >/dev/null
docker run -d --name app_pg --network appnet -e POSTGRES_PASSWORD="$PW" postgres:18.7-trixie >/dev/null
docker run -d --name erp-db-1 --network appnet -e MARIADB_ROOT_PASSWORD="$PW" mariadb:11.8 >/dev/null
docker run -d --name old_mysql --network appnet -e MYSQL_ROOT_PASSWORD="$PW" mysql:8.4 >/dev/null
docker run -d --name jms_redis --network appnet redis:8.6-alpine redis-server --requirepass "$PW" >/dev/null
docker run -d --name cache --network appnet redis:8.6-alpine >/dev/null
docker run -d --name mq --network appnet rabbitmq:3 >/dev/null
sleep 15 # gọi rabbitmq-diagnostics quá sớm có thể tạo cookie Erlang trước máy chủ
ready app_pg pg_isready -h 127.0.0.1 || exit 1
ready erp-db-1 mariadb -h127.0.0.1 -uroot "-p$PW" -e 'SELECT 1' || exit 1
ready old_mysql mysql -h127.0.0.1 -uroot "-p$PW" -e 'SELECT 1' || exit 1
ready mq rabbitmq-diagnostics -q check_running || exit 1

echo "== A. máy giám sát ở máy khác"
expect "script chạy xong" install --monitor "$MON" --name app-01 --env ci
expect "giám sát đủ 6 database" grep -q "6 database/cache" <<<"$OUT"
for item in "app_pg ^pg_up 1" "erp-db-1 ^mysql_up 1" "old_mysql ^mysql_up 1" "jms_redis ^redis_up 1" \
  "cache ^redis_up 1" "mq ^rabbitmq_identity_info"; do
  db="${item%% *}" pattern="${item#* }"
  port="$(port_of "$db")"
  expect "$db: có cổng" test -n "$port"
  expect "$db: máy giám sát đọc được cổng $port" wait_up mon "$port" "$pattern"
  refute "$db: máy khác bị chặn" wait_up_once str "$port"
done

# Tên số liệu mà dashboard và cảnh báo dùng phải có thật.
check_metrics() { # database, tên số liệu...
  local db="$1" body name
  shift
  body="$(scrape mon "$(port_of "$db")")"
  for name in "$@"; do expect "$db có $name" has "$body" "^$name"; done
}
check_metrics app_pg pg_stat_database_numbackends pg_settings_max_connections pg_database_size_bytes
for db in erp-db-1 old_mysql; do
  check_metrics "$db" mysql_global_status_threads_connected mysql_global_status_slow_queries mysql_global_status_queries \
    mysql_global_status_connections mysql_global_status_innodb_buffer_pool_bytes_data mysql_global_variables_max_connections \
    mysql_global_status_uptime mysql_global_status_threads_running mysql_global_status_aborted_connects \
    mysql_global_status_innodb_buffer_pool_reads mysql_global_status_innodb_buffer_pool_read_requests \
    mysql_global_status_innodb_row_lock_waits mysql_global_status_table_locks_waited \
    mysql_global_status_created_tmp_disk_tables mysql_global_status_bytes_received mysql_global_status_bytes_sent
done
check_metrics jms_redis redis_memory_used_bytes redis_connected_clients redis_commands_processed_total \
  redis_evicted_keys_total redis_keyspace_hits_total redis_connected_slaves redis_uptime_in_seconds \
  redis_memory_max_bytes redis_db_keys redis_rdb_changes_since_last_save redis_keyspace_misses_total \
  redis_blocked_clients redis_expired_keys_total redis_mem_fragmentation_ratio redis_net_input_bytes_total \
  redis_net_output_bytes_total
check_metrics mq rabbitmq_queue_messages_ready rabbitmq_queue_messages_unacked rabbitmq_queue_consumers \
  rabbitmq_connections rabbitmq_process_resident_memory_bytes rabbitmq_channels rabbitmq_queues \
  rabbitmq_resident_memory_limit_bytes rabbitmq_disk_space_available_bytes

sleep 5
for exporter in tcg-exp-app-pg tcg-exp-erp-db-1 tcg-exp-old-mysql tcg-exp-jms-redis tcg-exp-cache; do
  # Collector process_idle báo "no rows" khi chưa có kết nối rảnh: không phải lỗi cấu hình.
  errors="$(docker logs "$exporter" 2>&1 | grep -iE 'level=error' | grep -v process_idle | head -5)"
  [[ -z "$errors" ]] || printf '     %s\n' "$errors"
  expect "$exporter không ghi lỗi" test -z "$errors"
done

grants="$(docker exec erp-db-1 mariadb -uroot "-p$PW" -e "SHOW GRANTS FOR 'tcg_monitor'@'%'")"
expect "đọc được quyền của tài khoản MariaDB" grep -q PROCESS <<<"$grants"
refute "tài khoản MariaDB không đọc được dữ liệu ứng dụng" grep -qE 'SELECT[^O]* ON \*\.\*' <<<"$grants"
expect "tài khoản PostgreSQL không phải superuser" test "$(docker exec app_pg psql -U postgres -At -c \
  "SELECT rolsuper FROM pg_roles WHERE rolname='tcg_monitor'")" = f

echo "== B. chạy lại, database được tạo lại"
first="$(port_of app_pg)"
docker rm -f mq >/dev/null
docker run -d --name mq --network appnet rabbitmq:3 >/dev/null
sleep 15
ready mq rabbitmq-diagnostics -q check_running
expect "chạy lại xong" install --monitor "$MON" --name app-01 --env ci
expect "cổng giữ nguyên" test "$(port_of app_pg)" = "$first"
expect "rabbitmq đọc lại được sau khi tạo lại" wait_up mon "$(port_of mq)" '^rabbitmq_identity_info'
expect "không trùng rule" test "$(iptables -S DOCKER-USER | grep -c -- "--ctorigdstport $first ")" = 1

echo "== C. đổi máy giám sát khi một database đang tắt"
stopped="$(port_of cache)"
docker stop cache >/dev/null
expect "đổi xong" install --monitor "$STR" --name app-01 --env ci
expect "máy mới đọc được" wait_up str "$first" '^pg_up 1'
refute "máy cũ bị chặn" wait_up_once mon "$first"
refute "exporter của database đang tắt vẫn bị chặn với máy khác" wait_up_once mon "$stopped"
expect "unit còn rule cho cổng đó" grep -q -- "--ctorigdstport $stopped ! -s $STR " "/etc/systemd/system/$UNIT.service"
docker start cache >/dev/null

echo "== D. máy giám sát chạy ngay trên máy này"
docker network create tcg-monitoring-network >/dev/null
central="$(mktemp -d)"
mkdir -p "$central/scripts"
printf 'import sys\nopen(__file__ + ".log", "a").write(" ".join(sys.argv[1:]) + "\\n")\n' >"$central/scripts/add-target.py"
chmod -R a+rwX "$central"
expect "script chạy xong" install --register "$central" --name central-1 --env ci
expect "đăng ký đủ 6 đích" test "$(wc -l <"$central/scripts/add-target.py.log")" = 6
expect "đích là tên container" grep -q -- "--kind redis --target tcg-exp-jms-redis:9121 " "$central/scripts/add-target.py.log"
expect "không mở cổng ra ngoài" test -z "$(docker port tcg-exp-app-pg)"
expect "từ mạng Central đọc được theo tên" docker run --rm --network tcg-monitoring-network busybox:1.37 \
  sh -c 'wget -qO- http://tcg-exp-app-pg:9187/metrics | grep -q "^pg_up 1"'

echo
echo "so test loi: $fails"
[[ $fails -eq 0 ]]
