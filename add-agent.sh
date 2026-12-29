#!/usr/bin/env bash
# Cài Node Exporter trên một máy Linux để Prometheus đọc CPU, RAM, đĩa và mạng.
# Dùng: sudo bash add-agent.sh [--monitor IP] [--ip IP] [--name TEN] [--env MOI_TRUONG] [--site SITE] [--role VAI_TRO]
set -euo pipefail

IMAGE="quay.io/prometheus/node-exporter:v1.13.1"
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

monitor="" ip="" name="$(hostname -s 2>/dev/null || hostname)" environment="production" site="HO" role="application"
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
# 0.0.0.0 sẽ mở cổng trên mọi giao diện mà rule tường lửa không khớp gói nào.
[[ "$ip" != 0.0.0.0 && "$ip" != 127.* ]] && ip -4 -o addr show | grep -E " inet ${ip//./\\.}(/| peer )" >/dev/null ||
  die "IP của máy này phải là địa chỉ đang gán trên một giao diện mạng: $ip"

if ! command -v docker >/dev/null 2>&1; then
  answer=""
  [[ ! -t 0 ]] || read -rp "Máy chưa có Docker. Cài Docker làm đổi cấu hình mạng (chặn chuyển tiếp gói tin): không cài trên router hay máy chủ ảo hóa đang chạy. Cài docker.io bằng apt? [y/N] " answer
  [[ "$answer" == [yY] ]] || die "Cần Docker. Cài Docker rồi chạy lại."
  apt-get update
  apt-get install -y docker.io
fi

# Mọi bước kiểm tra, tải image và đặt tường lửa làm trước khi thay container,
# để lỗi giữa chừng không làm mất exporter đang chạy.
for tool in curl ss iptables; do
  command -v "$tool" >/dev/null 2>&1 || die "Thiếu lệnh $tool."
done
docker info >/dev/null 2>&1 || die "Không truy cập được Docker daemon."
docker image inspect "$IMAGE" >/dev/null 2>&1 || docker pull "$IMAGE" >/dev/null ||
  die "Không tải được image $IMAGE."

# Chạy lại với cùng địa chỉ thì cổng đang do chính exporter này giữ, không tính là bị chiếm.
current="$(docker inspect --format '{{.State.Running}} {{join .Config.Cmd " "}}' "$CONTAINER" 2>/dev/null || true)"
if [[ "$current " != "true "*"--web.listen-address=$ip:$PORT "* ]]; then
  if ss -Hltn | awk '{print $4}' | grep -xE "(${ip//./\\.}|0\.0\.0\.0|\*|\[::\]):$PORT" >/dev/null; then
    die "Cổng $PORT tại $ip đang bị chiếm. Xem bằng: ss -ltnp | grep $PORT"
  fi
fi

# Chặn cổng trước khi chạy exporter: số liệu không có xác thực.
# Rule DROP riêng cần cả khi UFW bật: UFW có thể mặc định cho vào, hoặc đã có rule rộng hơn.
rule="INPUT -p tcp -d $ip --dport $PORT ! -i lo ! -s $monitor -j DROP"
# Rule tạm giữ cổng đóng trong lúc thay rule cũ (exporter cũ có thể đang chạy).
guard="INPUT -p tcp -d $ip --dport $PORT ! -i lo ! -s $monitor -m comment --comment $CONTAINER-tmp -j DROP"
# shellcheck disable=SC2086
iptables -I $guard
if command -v systemctl >/dev/null 2>&1; then
  # Dừng unit cũ để gỡ rule của lần chạy trước (ví dụ khi đổi IP máy giám sát).
  systemctl stop "$UNIT_NAME" >/dev/null 2>&1 || true
  cat >"$UNIT_DIR/$UNIT_NAME.service" <<UNIT
[Unit]
Description=Chi may giam sat duoc doc cong $PORT
After=ufw.service
Before=docker.service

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
# shellcheck disable=SC2086
iptables -D $guard
# Gỡ cả rule tạm sót lại từ lần chạy lỗi trước, nếu không nó chặn máy giám sát mới.
iptables -S INPUT | grep -- "--comment $CONTAINER-tmp " | sed 's/^-A /-D /' |
  while read -r stale; do
    # shellcheck disable=SC2086
    iptables $stale
  done || true

# UFW đang bật thì mặc định chặn, nên phải cho máy giám sát đi qua.
if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status | grep "Status: active" >/dev/null; then
  # Gỡ rule do lần chạy trước thêm, để IP máy giám sát cũ không còn được phép.
  LC_ALL=C ufw show added |
    sed -n "s/^ufw allow from \([0-9.]*\) to \([0-9.]*\) port $PORT proto tcp comment '$CONTAINER'\$/\1 \2/p" |
    while read -r old_monitor old_ip; do
      [[ "$old_monitor $old_ip" == "$monitor $ip" ]] ||
        ufw delete allow from "$old_monitor" to "$old_ip" port "$PORT" proto tcp </dev/null
    done
  ufw allow from "$monitor" to "$ip" port "$PORT" proto tcp comment "$CONTAINER"
fi

docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
docker run -d --name "$CONTAINER" --restart unless-stopped \
  --network host --pid host --security-opt no-new-privileges:true \
  --init --pids-limit 128 --log-opt max-size=5m --log-opt max-file=2 \
  -v /:/host:ro,rslave \
  "$IMAGE" \
  "--web.listen-address=$ip:$PORT" \
  "--path.rootfs=/host" \
  '--collector.filesystem.mount-points-exclude=^/(dev|proc|sys|run/credentials/.+|var/lib/docker/.+|var/lib/containers/.+)($|/)' \
  >/dev/null

ready=false
for _ in $(seq 30); do
  if curl -fsS --noproxy '*' --max-time 2 "http://$ip:$PORT/metrics" 2>/dev/null | grep '^node_' >/dev/null; then
    ready=true
    break
  fi
  sleep 1
done
[[ "$ready" == true ]] || die "Node Exporter chưa trả số liệu. Xem: docker logs $CONTAINER"

cat <<MSG
XONG phần cài trên $name ($ip): Node Exporter đang trả số liệu tại chỗ.
Chưa kiểm tra được từ máy giám sát. Trên máy giám sát ($monitor), chạy:

  curl -s --max-time 5 http://$ip:$PORT/metrics | head -3

Ra số liệu thì đăng ký, trong thư mục cài Central:

  python3 scripts/add-target.py --kind linux --target $ip:$PORT --label environment=$environment --label site=$site --label host=$name --label hostname=$name --label role=$role
MSG
