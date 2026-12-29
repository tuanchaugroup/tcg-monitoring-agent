#!/usr/bin/env bash
# Cài Node Exporter trên một máy Linux để Prometheus đọc CPU, RAM, đĩa và mạng.
# Dùng: sudo bash add-agent.sh [--monitor IP] [--ip IP] [--name TEN] [--env MOI_TRUONG] [--site SITE]
set -euo pipefail

IMAGE="quay.io/prometheus/node-exporter:v1.12.1"
CONTAINER="tcg-node-exporter"
PORT=9100
UNIT_NAME="tcg-node-exporter-firewall"
UNIT_DIR="${TCG_UNIT_DIR:-/etc/systemd/system}"

die() { echo "LỖI: $*" >&2; exit 1; }

valid_ip() {
  local part
  [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  for part in ${1//./ }; do ((10#$part <= 255)) || return 1; done
}

monitor="" ip="" name="$(hostname -s 2>/dev/null || hostname)" environment="dev" site="HO"
while (($#)); do
  case "$1" in
    --monitor) monitor="${2:?}"; shift 2 ;;
    --ip) ip="${2:?}"; shift 2 ;;
    --name) name="${2:?}"; shift 2 ;;
    --env) environment="${2:?}"; shift 2 ;;
    --site) site="${2:?}"; shift 2 ;;
    -h|--help) sed -n '2,3p' "$0"; exit 0 ;;
    *) die "Tùy chọn không hợp lệ: $1" ;;
  esac
done

[[ "$(id -u)" == 0 ]] || die "Cần chạy bằng sudo."
for value in "$name" "$environment" "$site"; do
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

if ! command -v docker >/dev/null 2>&1; then
  answer=""
  [[ ! -t 0 ]] || read -rp "Máy chưa có Docker. Cài gói docker.io bằng apt? [y/N] " answer
  [[ "$answer" == [yY] ]] || die "Cần Docker. Cài Docker rồi chạy lại."
  apt-get update
  apt-get install -y docker.io
fi

# Chạy lại được: bỏ container do script này tạo trước khi kiểm tra cổng.
docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
if ss -Hltn | awk '{print $4}' | grep -xE "(${ip//./\\.}|0\.0\.0\.0|\*|\[::\]):$PORT" >/dev/null; then
  die "Cổng $PORT tại $ip đang bị chiếm. Xem bằng: ss -ltnp | grep $PORT"
fi

# Chặn cổng trước khi chạy exporter: số liệu không có xác thực.
if command -v ufw >/dev/null 2>&1 && ufw status | grep "Status: active" >/dev/null; then
  # UFW đã bật sau lần cài trước: gỡ rule iptables riêng để khỏi chặn lẫn nhau.
  if [[ -f "$UNIT_DIR/$UNIT_NAME.service" ]]; then
    systemctl disable --now "$UNIT_NAME" >/dev/null 2>&1 || true
    rm -f "$UNIT_DIR/$UNIT_NAME.service"
  fi
  ufw allow from "$monitor" to "$ip" port "$PORT" proto tcp
else
  rule="INPUT -p tcp -d $ip --dport $PORT ! -i lo ! -s $monitor -j DROP"
  if command -v systemctl >/dev/null 2>&1; then
    # Dừng unit cũ để gỡ rule của lần chạy trước (ví dụ khi đổi IP máy giám sát).
    systemctl stop "$UNIT_NAME" >/dev/null 2>&1 || true
    cat >"$UNIT_DIR/$UNIT_NAME.service" <<UNIT
[Unit]
Description=Chi may giam sat duoc doc cong $PORT

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'iptables -C $rule 2>/dev/null || iptables -I $rule'
ExecStop=/bin/sh -c 'iptables -D $rule 2>/dev/null || true'

[Install]
WantedBy=multi-user.target
UNIT
    systemctl daemon-reload
    systemctl enable "$UNIT_NAME" >/dev/null
    systemctl restart "$UNIT_NAME"
  else
    # shellcheck disable=SC2086
    iptables -C $rule 2>/dev/null || iptables -I $rule
    echo "CẢNH BÁO: không có systemd, rule tường lửa sẽ mất sau khi khởi động lại." >&2
  fi
fi

docker run -d --name "$CONTAINER" --restart unless-stopped \
  --network host --pid host --security-opt no-new-privileges:true \
  --log-opt max-size=5m --log-opt max-file=2 \
  -v /:/host:ro,rslave \
  "$IMAGE" \
  "--web.listen-address=$ip:$PORT" \
  "--path.rootfs=/host" \
  '--collector.filesystem.mount-points-exclude=^/(dev|proc|sys|run/credentials/.+|var/lib/docker/.+|var/lib/containers/.+)($|/)' \
  >/dev/null

ready=false
for _ in $(seq 30); do
  if curl -fsS --max-time 2 "http://$ip:$PORT/metrics" 2>/dev/null | grep '^node_' >/dev/null; then
    ready=true
    break
  fi
  sleep 1
done
[[ "$ready" == true ]] || die "Node Exporter chưa trả số liệu. Xem: docker logs $CONTAINER"

cat <<MSG
XONG: $name ($ip) đã sẵn sàng, chỉ $monitor đọc được cổng $PORT.

Còn một bước trên máy giám sát, trong thư mục cài Central:

  python3 scripts/add-target.py --kind linux --target $ip:$PORT --label environment=$environment --label site=$site --label hostname=$name
MSG
