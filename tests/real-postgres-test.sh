#!/usr/bin/env bash
# Chạy add-postgres.sh thật trên máy Ubuntu dùng một lần có sẵn PostgreSQL. KHÔNG chạy trên máy đang dùng.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/netns.sh
source "$ROOT/tests/netns.sh"
SVC=tcg-postgres-exporter

sql() { (cd / && runuser -u postgres -- psql -XAtq -v ON_ERROR_STOP=1 -c "$1"); }
scrape() { ip netns exec "$1" curl -s --noproxy '*' --max-time 10 "http://$HOST:9187/metrics" 2>/dev/null; }
reach() { scrape "$1" | grep '^pg_up 1' >/dev/null; }
install() {
  OUT="$(bash "$ROOT/add-postgres.sh" "$@" 2>&1 </dev/null)"
  RC=$?
  ((RC == 0)) || { echo "$OUT" | sed 's/^/     | /'; journalctl -u "$SVC" -n 30 --no-pager | sed 's/^/     log /'; }
  return "$RC"
}

setup_netns
echo "PostgreSQL: $(sql 'show server_version')"

echo "== A. cài mới"
expect "script chạy xong" install --monitor "$MON" --name db-1
expect "máy giám sát đọc được" reach mon
refute "máy khác bị chặn" reach str
expect "service chạy" systemctl is-active --quiet "$SVC"
expect "service bật cùng máy" systemctl is-enabled --quiet "$SVC"
expect "chạy bằng user giám sát" test "$(ps -o user= -p "$(systemctl show -p MainPID --value "$SVC")" | tr -d ' ')" = tcg_monitor
expect "role không phải superuser, không mật khẩu" test "$(sql "select rolsuper, rolcreatedb, rolcreaterole, rolpassword is null, rolconnlimit from pg_authid where rolname='tcg_monitor'")" = "f|f|f|t|5"
expect "role thuộc pg_monitor" test "$(sql "select pg_has_role('tcg_monitor','pg_monitor','member')")" = t
sql 'create database app_test' >/dev/null
sql 'create table if not exists t(a int)' >/dev/null
sleep 2
m="$(scrape mon)"
for name in pg_up pg_stat_database_numbackends pg_database_size_bytes pg_settings_max_connections \
            pg_stat_database_xact_commit pg_stat_database_blks_hit pg_stat_database_blks_read pg_stat_database_deadlocks \
            pg_stat_database_temp_bytes pg_stat_database_tup_inserted pg_stat_database_tup_updated pg_stat_database_tup_deleted \
            pg_stat_database_tup_fetched pg_stat_activity_count pg_locks_count pg_postmaster_start_time_seconds \
            pg_long_running_transactions pg_long_running_transactions_oldest_timestamp_seconds \
            pg_database_wraparound_age_datfrozenxid_seconds pg_stat_checkpointer_num_timed_total; do
  expect "có số liệu $name" grep -Eq "^$name(\{| )" <<<"$m"
done
echo "-- collector"; grep '^pg_scrape_collector_success' <<<"$m"
expect "mọi collector đều đọc được" test "$(grep -c '^pg_scrape_collector_success.* 0$' <<<"$m")" = 0
# Collector process_idle ghi lỗi "no rows" khi chưa có kết nối nào đang rảnh: không phải lỗi cấu hình.
errors="$(journalctl -u "$SVC" --no-pager | grep -i 'level=error' | grep -v 'process_idle' || true)"
[[ -z "$errors" ]] || echo "$errors"
expect "log không có lỗi" test -z "$errors"
echo "-- tên số liệu PostgreSQL"; metric_names <<<"$m" | grep '^pg_' | grep -v '^pg_settings_'
echo "-- mẫu nhãn"; for n in pg_stat_database_numbackends pg_stat_activity_count pg_locks_count pg_stat_checkpointer_ pg_database_size_bytes pg_postmaster pg_long_running pg_static; do grep "^$n" <<<"$m" | head -3; done

echo "== A2. giao dịch chạy lâu và replication slot"
sql 'select pg_create_physical_replication_slot($$tcg_test$$, true)' >/dev/null
(sql 'begin; select pg_sleep(80); commit' >/dev/null) &
tx=$!
sleep 8
young="$(scrape mon)"
expect "có tuổi giao dịch theo database (pg_stat_activity_max_tx_duration)" grep -Eq '^pg_stat_activity_max_tx_duration\{[^}]*datname="postgres"[^}]*state="active"[^}]*\} [1-9]' <<<"$young"
# Exporter 0.21 chỉ đếm giao dịch dài hơn 1 phút trong pg_long_running_transactions.
sleep 62
m2="$(scrape mon)"
wait "$tx"
# Số này là tuổi giao dịch tính bằng giây (không phải mốc thời gian): cảnh báo và dashboard dựa vào đó.
age="$(sed -n 's/^pg_long_running_transactions_oldest_timestamp_seconds[^ ]* \([0-9.e+]*\)$/\1/p' <<<"$m2" | head -1)"
expect "tuổi giao dịch dài nhất tính bằng giây ($age)" awk -v a="${age:-0}" 'BEGIN{exit !(a >= 60 && a < 600)}'
expect "đếm được giao dịch đang chạy" grep -Eq '^pg_long_running_transactions(\{[^}]*\})? [1-9]' <<<"$m2"
echo "-- số liệu replication"; grep -E '^pg_replication' <<<"$m2"
sql 'select pg_drop_replication_slot($$tcg_test$$)' >/dev/null

expect "chạy lại khi role đã có đủ quyền" install --monitor "$MON"

echo "== B. chạy lại"
before="$(stat -c %Y /usr/local/bin/tcg-postgres-exporter)"
expect "chạy lại xong" install --monitor "$MON"
expect "không tải lại chương trình" test "$(stat -c %Y /usr/local/bin/tcg-postgres-exporter)" = "$before"
expect "đúng 1 rule" test "$(iptables -S INPUT | grep -c -- '--dport 9187')" = 1
expect "vẫn đọc được" reach mon

echo "== C. PostgreSQL khởi động lại"
systemctl restart postgresql
for _ in $(seq 30); do reach mon && break; sleep 1; done
expect "exporter tự đọc lại được" reach mon

echo "== D. gỡ theo README"
awk '/^## Gỡ Postgres/{s=1} s && /^```bash/{b=1; next} b && /^```/{exit} b' "$ROOT/README.md" | bash
expect "hết rule" test "$(iptables -S INPUT | grep -c -- '--dport 9187')" = 0
expect "hết role" test "$(sql "select count(*) from pg_roles where rolname='tcg_monitor'")" = 0
refute "hết user" id tcg_monitor

echo "số test lỗi: $fails"
((fails == 0))
