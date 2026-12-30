#!/usr/bin/env bash
# Cài Node Exporter trên một máy Linux để Prometheus đọc CPU, RAM, đĩa và mạng; thêm --docker để đọc từng container.
# Dùng: sudo bash add-agent.sh [--monitor IP] [--docker] [--ip IP] [--name TEN] [--env MOI_TRUONG] [--site SITE] [--role VAI_TRO]
set -euo pipefail

IMAGE="quay.io/prometheus/node-exporter:v1.13.1"
CONTAINER="tcg-node-exporter"
PORT=9100
CADVISOR_IMAGE="ghcr.io/google/cadvisor:v0.62.0"
CADVISOR_CONTAINER="tcg-cadvisor"
CADVISOR_PORT=9338
UNIT_DIR="${TCG_UNIT_DIR:-/etc/systemd/system}"

die() { echo "LỖI: $*" >&2; exit 1; }

valid_ip() {
  local part
  [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  for part in ${1//./ }; do ((10#$part <= 255)) || return 1; done
}

monitor="" ip="" name="$(hostname -s 2>/dev/null || hostname)" environment="production" site="HO" role="application" with_docker=false
while (($#)); do
  case "$1" in
    --monitor) monitor="${2:?}"; shift 2 ;;
    --docker) with_docker=true; shift ;;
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
# Đã cài cAdvisor thì lần chạy sau cũng cập nhật nó, nếu không cổng 9338 giữ rule của máy giám sát cũ.
[[ ! -e "$UNIT_DIR/$CADVISOR_CONTAINER-firewall.service" ]] || with_docker=true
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

pull_image() {
  docker image inspect "$1" >/dev/null 2>&1 || docker pull "$1" >/dev/null || die "Không tải được image $1."
}

# Chạy lại với cùng địa chỉ thì cổng đang do chính exporter này giữ, không tính là bị chiếm.
check_port() { # cổng, tên container, tham số địa chỉ của container đó
  local current
  current="$(docker inspect --format '{{.State.Running}} {{join .Config.Cmd " "}}' "$2" 2>/dev/null || true)"
  [[ "$current " != "true "*"$3 "* ]] || return 0
  if ss -Hltn | awk '{print $4}' | grep -xE "(${ip//./\\.}|0\.0\.0\.0|\*|\[::\]):$1" >/dev/null; then
    die "Cổng $1 tại $ip đang bị chiếm. Xem bằng: ss -ltnp | grep $1"
  fi
}

# Chặn cổng trước khi chạy exporter: số liệu không có xác thực.
# Rule DROP riêng cần cả khi UFW bật: UFW có thể mặc định cho vào, hoặc đã có rule rộng hơn.
protect_port() { # cổng, tên dùng cho unit và nhãn rule
  local port="$1" name_tag="$2" rule guard unit
  unit="$2-firewall"
  rule="INPUT -p tcp -d $ip --dport $port ! -i lo ! -s $monitor -j DROP"
  # Rule tạm giữ cổng đóng trong lúc thay rule cũ (exporter cũ có thể đang chạy).
  guard="INPUT -p tcp -d $ip --dport $port ! -i lo ! -s $monitor -m comment --comment $name_tag-tmp -j DROP"
  # shellcheck disable=SC2086
  iptables -I $guard
  if command -v systemctl >/dev/null 2>&1; then
    # Dừng unit cũ để gỡ rule của lần chạy trước (ví dụ khi đổi IP máy giám sát).
    systemctl stop "$unit" >/dev/null 2>&1 || true
    cat >"$UNIT_DIR/$unit.service" <<UNIT
[Unit]
Description=Chi may giam sat duoc doc cong $port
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
    systemctl enable "$unit" >/dev/null
    systemctl restart "$unit"
  else
    # shellcheck disable=SC2086
    iptables -C $rule 2>/dev/null || iptables -I $rule
    echo "CẢNH BÁO: không có systemd, rule tường lửa sẽ mất sau khi khởi động lại." >&2
  fi
  # shellcheck disable=SC2086
  iptables -D $guard
  # Gỡ cả rule tạm sót lại từ lần chạy lỗi trước, nếu không nó chặn máy giám sát mới.
  iptables -S INPUT | grep -- "--comment $name_tag-tmp " | sed 's/^-A /-D /' |
    while read -r stale; do
      # shellcheck disable=SC2086
      iptables $stale
    done || true

  # UFW đang bật thì mặc định chặn, nên phải cho máy giám sát đi qua.
  if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status | grep "Status: active" >/dev/null; then
    # Gỡ rule do lần chạy trước thêm, để IP máy giám sát cũ không còn được phép.
    LC_ALL=C ufw show added |
      sed -n "s/^ufw allow from \([0-9.]*\) to \([0-9.]*\) port $port proto tcp comment '$name_tag'\$/\1 \2/p" |
      while read -r old_monitor old_ip; do
        [[ "$old_monitor $old_ip" == "$monitor $ip" ]] ||
          ufw delete allow from "$old_monitor" to "$old_ip" port "$port" proto tcp </dev/null
      done
    ufw allow from "$monitor" to "$ip" port "$port" proto tcp comment "$name_tag"
  fi
}

wait_metric() { # cổng, mẫu dòng số liệu
  for _ in $(seq "$3"); do
    if curl -fsS --noproxy '*' --max-time 10 "http://$ip:$1/metrics" 2>/dev/null | grep -E "$2" >/dev/null; then
      return 0
    fi
    sleep 1
  done
  return 1
}

pull_image "$IMAGE"
[[ "$with_docker" == false ]] || pull_image "$CADVISOR_IMAGE"
check_port "$PORT" "$CONTAINER" "--web.listen-address=$ip:$PORT"
[[ "$with_docker" == false ]] || check_port "$CADVISOR_PORT" "$CADVISOR_CONTAINER" "--listen_ip=$ip --port=$CADVISOR_PORT"

protect_port "$PORT" "$CONTAINER"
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
wait_metric "$PORT" '^node_' 30 || die "Node Exporter chưa trả số liệu. Xem: docker logs $CONTAINER"

if [[ "$with_docker" == true ]]; then
  protect_port "$CADVISOR_PORT" "$CADVISOR_CONTAINER"
  docker rm -f "$CADVISOR_CONTAINER" >/dev/null 2>&1 || true
  # cAdvisor cần --privileged để đọc cgroup và sự kiện hết bộ nhớ của mọi container.
  docker run -d --name "$CADVISOR_CONTAINER" --restart unless-stopped \
    --network host --privileged --device /dev/kmsg --no-healthcheck \
    --memory 384m --pids-limit 256 --log-opt max-size=5m --log-opt max-file=2 \
    -v /:/rootfs:ro -v /var/run:/var/run:ro -v /sys:/sys:ro \
    -v /var/lib/docker:/var/lib/docker:ro -v /dev/disk:/dev/disk:ro \
    "$CADVISOR_IMAGE" \
    "--listen_ip=$ip" "--port=$CADVISOR_PORT" \
    --docker_only=true --store_container_labels=false --housekeeping_interval=30s \
    --enable_metrics=cpu,memory,network,diskIO,oom_event \
    >/dev/null
  # Có số liệu kèm tên container mới là đọc được Docker; chỉ mở được cổng thì chưa đủ.
  wait_metric "$CADVISOR_PORT" '^container_memory_working_set_bytes\{.*name="[^"]+"' 90 ||
    die "cAdvisor không đọc được container nào. Xem: docker logs $CADVISOR_CONTAINER"
fi

cat <<MSG
XONG phần cài trên $name ($ip): Node Exporter đang trả số liệu tại chỗ.
Chưa kiểm tra được từ máy giám sát. Trên máy giám sát ($monitor), chạy:

  curl -s --max-time 5 http://$ip:$PORT/metrics | head -3

Ra số liệu thì đăng ký, trong thư mục cài Central:

  python3 scripts/add-target.py --kind linux --target $ip:$PORT --label environment=$environment --label site=$site --label host=$name --label hostname=$name --label role=$role
MSG
if [[ "$with_docker" == true ]]; then
  cat <<MSG

cAdvisor đang trả số liệu từng container. Đăng ký thêm:

  python3 scripts/add-target.py --kind docker --target $ip:$CADVISOR_PORT --label environment=$environment --label site=$site --label host=$name --label hostname=$name --label role=$role
MSG
fi
