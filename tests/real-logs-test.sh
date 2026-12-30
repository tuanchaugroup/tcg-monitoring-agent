#!/usr/bin/env bash
# Test that cua add-logs.sh tren may CI dung mot lan: cai Alloy that, gui log vao Loki that roi truy van lai.
# Cần Ubuntu có Docker và systemd. Chạy: sudo CI=true bash tests/real-logs-test.sh
set -u
[[ "${CI:-}" == true && "$(id -u)" == 0 ]] || { echo "Chi chay tren may CI dung mot lan, voi sudo" >&2; exit 2; }
cd "$(dirname "$0")/.." || exit 1

LOKI=http://127.0.0.1:3100
fails=0
expect() { local label="$1"; shift; if "$@"; then echo "ok   $label"; else echo "FAIL $label"; fails=$((fails+1)); fi; }
query() { curl -fsS -G "$LOKI/loki/api/v1/query_range" --data-urlencode "query=$1" --data-urlencode "since=10m"; }
runs() { query "$1" >/dev/null; }
# Chờ tối đa 90 giây cho dòng log xuất hiện với đúng bộ nhãn.
arrives() { # bộ chọn LogQL
  for _ in $(seq 45); do
    query "$1" 2>/dev/null | grep -q '"values"' && return 0
    sleep 2
  done
  return 1
}

docker run -d --name tcg-loki -p 127.0.0.1:3100:3100 grafana/loki:3.7.11 >/dev/null
for _ in $(seq 60); do curl -fsS "$LOKI/ready" >/dev/null 2>&1 && break; sleep 2; done
expect "Loki sẵn sàng" curl -fsS -o /dev/null "$LOKI/ready"

mkdir -p /var/log/postgresql
: >/var/log/postgresql/postgresql-ci.log
chown root:adm /var/log/postgresql/postgresql-ci.log
chmod 0640 /var/log/postgresql/postgresql-ci.log

echo "== A. cài"
expect "add-logs.sh chạy xong" bash add-logs.sh --monitor 127.0.0.1 --name ci-host --env ci
expect "dịch vụ alloy đang chạy" systemctl is-active --quiet alloy
expect "mọi thành phần của Alloy khỏe" curl -fsS -o /dev/null http://127.0.0.1:12345/-/healthy

docker run -d --name tcg-logtest busybox:1.37 sh -c 'while true; do echo "tcg-docker-token level=info"; echo "tcg-debug-token level=debug"; sleep 1; done' >/dev/null
# Chờ Alloy phát hiện tệp và container rồi mới ghi dòng cần tìm.
sleep 45
logger "tcg-syslog-token"
echo "2026-01-01 00:00:00 UTC [1] ERROR:  tcg-postgres-token" >>/var/log/postgresql/postgresql-ci.log

expect "log container có nhãn container và máy" arrives '{host="ci-host", container="tcg-logtest", environment="ci"} |= "tcg-docker-token"'
expect "log hệ điều hành" arrives '{host="ci-host"} |= "tcg-syslog-token"'
expect "log PostgreSQL" arrives '{host="ci-host", job="postgresql"} |= "tcg-postgres-token"'
expect "dòng DEBUG bị bỏ" test "$(query '{host="ci-host"} |= "tcg-debug-token"' | grep -c '"values"')" = 0

echo "== B. truy vấn của dashboard Logs chạy được trên Loki thật"
sel='{host=~".+", compose_service=~".*", container=~".*"} |~ "(?i)"'
err="$sel"' |~ "(?i)(error|exception|fatal|panic|critical)"'
for q in "sum(count_over_time(${sel}[5m]))" \
  "count(sum by (host, container) (count_over_time(${sel}[5m])))" \
  "topk(10, sum by (host, container) (count_over_time(${err}[1m])))" \
  'count(sum by (host) (count_over_time({host=~".+"}[10m])))'; do
  expect "truy vấn: ${q:0:60}" runs "$q"
done

echo "== C. chạy lại"
expect "chạy lại không lỗi" bash add-logs.sh --monitor 127.0.0.1 --name ci-host --env ci

errors="$(journalctl -u alloy --no-pager | grep -i 'level=error' | head -20)"
[[ -z "$errors" ]] || printf '%s\n' "$errors"
expect "log của Alloy không có lỗi" test -z "$errors"

echo "so test loi: $fails"
[[ $fails -eq 0 ]]
