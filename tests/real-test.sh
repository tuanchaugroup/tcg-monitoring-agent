#!/usr/bin/env bash
# Chạy add-agent.sh thật (Docker, iptables, ufw, systemd) trên một máy Ubuntu dùng một lần.
# Hai network namespace đóng vai máy giám sát và máy lạ. KHÔNG chạy trên máy đang dùng.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/netns.sh
source "$ROOT/tests/netns.sh"
UNIT=tcg-node-exporter-firewall
reach() { ip netns exec "$1" curl -s --noproxy '*' --max-time 4 "http://$HOST:9100/metrics" 2>/dev/null | grep '^node_' >/dev/null; }
reach_c() { ip netns exec "$1" curl -s --noproxy '*' --max-time 10 "http://$HOST:9338/metrics" 2>/dev/null | grep '^container_' >/dev/null; }
rules() { iptables -S INPUT | grep -c -- '--dport 9100' || true; }
containers() { docker ps -aq --filter name=tcg-node-exporter | wc -l; }
ufw_tagged() { ufw show added | grep "comment 'tcg-node-exporter'" || true; }
install() {
  OUT="$(bash "$ROOT/add-agent.sh" "$@" 2>&1 </dev/null)"
  RC=$?
  ((RC == 0)) || echo "$OUT" | sed 's/^/     | /'
  return "$RC"
}
only() { # chỉ máy $1 đọc được, máy $2 bị chặn
  expect "$3: máy giám sát đọc được" reach "$1"
  refute "$3: máy khác bị chặn" reach "$2"
}
# Chạy đúng khối lệnh gỡ trong README, để README sai thì test trượt.
uninstall() {
  awk '/^## Gỡ/{s=1} s && /^```bash/{b=1; next} b && /^```/{exit} b' "$ROOT/README.md" | bash >/dev/null 2>&1
  systemctl daemon-reload
}

command -v ufw >/dev/null || apt-get install -y ufw >/dev/null
ufw --force disable >/dev/null
setup_netns

echo "== A. cài mới, UFW tắt"
expect "script chạy xong" install --monitor "$MON" --name runner-1
only mon str "A"
expect "in lệnh đăng ký đủ nhãn" grep -q -- "--target $HOST:9100 --label environment=production --label site=HO --label host=runner-1 --label hostname=runner-1 --label role=application" <<<"$OUT"
expect "unit bật cùng máy" systemctl is-enabled --quiet "$UNIT"
expect "unit đang chạy" systemctl is-active --quiet "$UNIT"
expect "unit chạy trước Docker" grep -qw docker.service <<<"$(systemctl show -p Before --value "$UNIT")"
expect "unit hợp lệ" systemd-analyze verify "/etc/systemd/system/$UNIT.service"
metrics="$(curl -s --noproxy '*' --max-time 5 "http://$HOST:9100/metrics")"
for m in 'node_cpu_seconds_total' 'node_memory_MemAvailable_bytes' 'node_filesystem_avail_bytes{.*mountpoint="/"' 'node_network_receive_bytes_total{device="br-t"'; do
  expect "có số liệu $m" grep -q "^$m" <<<"$metrics"
done
expect "tên máy là của máy thật, không phải container" grep -q "nodename=\"$(hostname)\"" <<<"$metrics"

echo "== B. chạy lại"
expect "chạy lại xong" install --monitor "$MON"
expect "đúng 1 rule iptables" test "$(rules)" = 1
expect "đúng 1 container" test "$(containers)" = 1

echo "== B2. rule tạm sót lại từ một lần chạy lỗi, với máy giám sát khác"
iptables -I INPUT -p tcp -d "$HOST" --dport 9100 ! -i lo ! -s 10.99.0.50 -m comment --comment tcg-node-exporter-tmp -j DROP
expect "chạy lại xong" install --monitor "$MON"
only mon str "B2"
expect "rule sót đã được gỡ" test "$(rules)" = 1
echo "== C. đổi máy giám sát"
expect "đổi IP xong" install --monitor "$STR"
only str mon "C"
expect "vẫn đúng 1 rule" test "$(rules)" = 1
install --monitor "$MON" >/dev/null

echo "== D. bật UFW (mặc định chặn) sau khi cài"
ufw default deny incoming >/dev/null
ufw allow 22/tcp >/dev/null
ufw --force enable >/dev/null
refute "D: chưa chạy lại thì máy giám sát bị chặn (đã ghi trong README)" reach mon
refute "D: máy khác bị chặn" reach str
expect "chạy lại xong" install --monitor "$MON"
only mon str "D sau khi chạy lại"
expect "có đúng 1 rule ufw gắn nhãn" test "$(ufw_tagged | wc -l)" = 1
ufw_tagged

echo "== E. đổi máy giám sát khi UFW bật"
expect "đổi IP xong" install --monitor "$STR"
only str mon "E"
expect "rule ufw của IP cũ đã gỡ" test "$(ufw_tagged | grep -c "$MON")" = 0
expect "còn đúng 1 rule ufw" test "$(ufw_tagged | wc -l)" = 1
install --monitor "$MON" >/dev/null

echo "== F. UFW mặc định cho vào, và có rule rộng cho cổng 9100"
ufw default allow incoming >/dev/null
ufw allow 9100/tcp >/dev/null
only mon str "F"
systemctl stop "$UNIT"
expect "F đối chứng: bỏ rule DROP thì máy khác đọc được" reach str
systemctl start "$UNIT"
ufw delete allow 9100/tcp >/dev/null

echo "== G. tắt UFW"
ufw --force disable >/dev/null
only mon str "G"

echo "== H. khởi động lại Docker, dừng và chạy unit"
systemctl restart docker
for _ in $(seq 30); do reach mon && break; sleep 1; done
only mon str "H sau khi Docker khởi động lại"
systemctl stop "$UNIT"
expect "dừng unit thì gỡ rule" test "$(rules)" = 0
expect "đối chứng: không có rule thì máy lạ đọc được" reach str
systemctl start "$UNIT"
expect "chạy unit thì có lại 1 rule" test "$(rules)" = 1
only mon str "H sau khi chạy lại unit"

echo "== I. --ip không hợp lệ không thay đổi gì"
before="$(iptables -S INPUT)"
for bad in 0.0.0.0 127.0.0.1 10.99.0.77; do
  refute "--ip $bad bị từ chối" quiet install --monitor "$MON" --ip "$bad"
  expect "--ip $bad: đúng lý do" grep -q "IP của máy này" <<<"$OUT"
done
expect "rule giữ nguyên" test "$(iptables -S INPUT)" = "$before"
only mon str "I"

echo "== J. gỡ theo README"
uninstall
expect "hết rule" test "$(rules)" = 0
expect "hết container" test "$(containers)" = 0

echo "== K. cổng đã có chương trình khác"
python3 -m http.server 9100 --bind 0.0.0.0 >/dev/null 2>&1 &
other=$!
sleep 2
refute "cổng bị chiếm mọi địa chỉ thì dừng" quiet install --monitor "$MON"
expect "đúng lý do: cổng bị chiếm" grep -q "đang bị chiếm" <<<"$OUT"
expect "không thêm rule chặn lên chương trình khác" test "$(rules)" = 0
kill "$other"
wait "$other" 2>/dev/null
python3 -m http.server 9100 --bind 127.0.0.1 >/dev/null 2>&1 &
other=$!
sleep 2
expect "chương trình khác ở 127.0.0.1 không cản trở" install --monitor "$MON"
only mon str "K"
expect "chương trình ở 127.0.0.1 vẫn chạy" curl -s --noproxy '*' --max-time 4 -o /dev/null http://127.0.0.1:9100/
kill "$other"
uninstall

echo "== L. --docker: số liệu từng container"
expect "cài kèm cAdvisor" install --monitor "$MON" --docker --name runner-1
expect "máy giám sát đọc được cAdvisor" reach_c mon
refute "máy khác bị chặn ở cổng cAdvisor" reach_c str
only mon str "L node exporter"
cm="$(ip netns exec mon curl -s --noproxy '*' --max-time 20 "http://$HOST:9338/metrics")"
for m in container_cpu_usage_seconds_total container_memory_working_set_bytes container_network_receive_bytes_total \
         container_network_transmit_bytes_total container_start_time_seconds container_spec_memory_limit_bytes \
         container_last_seen container_oom_events_total; do
  expect "cAdvisor có $m theo tên container" grep -Eq "^$m\{.*name=\"tcg-node-exporter\"|^$m\{.*name=\"tcg-cadvisor\"" <<<"$cm"
done
expect "số liệu có nhãn image (cảnh báo container dựa vào nhãn này)" grep -Eq '^container_memory_working_set_bytes\{.*image="quay.io/prometheus/node-exporter' <<<"$cm"
expect "đúng 1 container cAdvisor" test "$(docker ps -q --filter name=tcg-cadvisor | wc -l)" = 1
echo "-- tên số liệu cAdvisor"; metric_names <<<"$cm"
echo "-- mẫu nhãn"; grep -E '^container_(memory_working_set_bytes|network_receive_bytes_total|cpu_usage_seconds_total|fs_reads_bytes_total|fs_writes_bytes_total)\{' <<<"$cm" | head -12
expect "chạy lại --docker không lỗi" install --monitor "$MON" --docker
expect "vẫn đúng 1 rule cổng 9338" test "$(iptables -S INPUT | grep -c -- '--dport 9338')" = 1
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' tcg-cadvisor
uninstall
expect "gỡ hết cAdvisor" test "$(docker ps -aq --filter name=tcg-cadvisor | wc -l)" = 0
expect "gỡ hết rule cổng 9338" test "$(iptables -S INPUT | grep -c -- '--dport 9338')" = 0

echo "số test lỗi: $fails"
((fails == 0))
