#!/usr/bin/env bash
# Cài Grafana Alloy trên Ubuntu/Debian để gửi log hệ điều hành, PostgreSQL và container Docker (nếu có) về máy giám sát.
# Dùng: sudo bash add-logs.sh --monitor IP [--name TEN] [--env MOI_TRUONG] [--site SITE] [--role VAI_TRO]
set -euo pipefail

VERSION="1.23.0"
SHA256_amd64="92717fb82d7a0685cd37dc3e7217b00562e003d0ef17390d21bb952ec382e1cc"
SHA256_arm64="b6aa4f8fbf5b453b20a23c46ff47835bdc88c102e3aae8589d7a42d6be8e5d07"
MARKER="// tcg-monitoring-agent: tệp này do add-logs.sh sinh ra, chạy lại sẽ ghi đè."
ALLOY_DIR="${TCG_ALLOY_DIR:-/etc/alloy}"
VARLOG="${TCG_VARLOG:-/var/log}"
DOCKER_SOCK="${TCG_DOCKER_SOCK:-/var/run/docker.sock}"
UNIT_DIR="${TCG_UNIT_DIR:-/etc/systemd/system}"
CONFIG="$ALLOY_DIR/config.alloy"

die() { echo "LỖI: $*" >&2; exit 1; }

valid_ip() {
  local part
  [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  for part in ${1//./ }; do ((10#$part <= 255)) || return 1; done
}

monitor="" name="$(hostname -s 2>/dev/null || hostname)" environment="production" site="HO" role="application"
while (($#)); do
  case "$1" in
    --monitor) monitor="${2:?}"; shift 2 ;;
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

for tool in curl sha256sum dpkg dpkg-query systemctl usermod; do
  command -v "$tool" >/dev/null 2>&1 || die "Thiếu lệnh $tool. Script này dành cho Ubuntu/Debian có systemd."
done
arch="$(dpkg --print-architecture)"
case "$arch" in
  amd64) checksum="$SHA256_amd64" ;;
  arm64) checksum="$SHA256_arm64" ;;
  *) die "Không hỗ trợ kiến trúc $arch." ;;
esac

# shellcheck disable=SC2016  # cú pháp của dpkg-query, không phải biến shell
package="$(dpkg-query -W -f='${db:Status-Status} ${Version}' alloy 2>/dev/null || true)"
# Gói đã gỡ vẫn còn tên trong dpkg: chỉ trạng thái "installed" mới là đang cài.
installed=""
[[ "$package" != "installed "* ]] || installed="${package#installed }"
# Không đè cấu hình của một Alloy mà người khác đã cài.
if [[ -f "$CONFIG" ]] && ! grep -qF "$MARKER" "$CONFIG"; then
  die "Máy đã cài Alloy với cấu hình khác tại $CONFIG. Sao lưu và xóa tệp đó nếu muốn thay."
fi

if [[ "$installed" != "$VERSION"-* ]]; then
  work="$(mktemp -d)"
  trap 'rm -rf "${work:?}"' EXIT
  deb="alloy-$VERSION-1.$arch.deb"
  curl -fsSL --retry 3 --max-time 600 -o "$work/$deb" \
    "https://github.com/grafana/alloy/releases/download/v$VERSION/$deb" || die "Không tải được $deb."
  echo "$checksum  $work/$deb" | sha256sum -c - >/dev/null || die "Tệp tải về sai SHA256, không cài."
  DEBIAN_FRONTEND=noninteractive dpkg --force-confold -i "$work/$deb" >/dev/null || die "Cài gói Alloy thất bại."
fi
# Đánh dấu ngay: lỗi ở bước sau thì lần chạy lại không coi cấu hình mặc định là của người khác.
mkdir -p "$ALLOY_DIR"
[[ -f "$CONFIG" ]] && grep -qF "$MARKER" "$CONFIG" || echo "$MARKER" >"$CONFIG"

# adm: syslog, auth.log, log PostgreSQL. systemd-journal: journal. docker: đọc log container.
usermod -aG adm,systemd-journal alloy
with_docker=false
if [[ -e "$DOCKER_SOCK" ]]; then
  if getent group docker >/dev/null; then
    with_docker=true
    usermod -aG docker alloy
  else
    echo "CẢNH BÁO: không có nhóm docker (Docker cài bằng snap hoặc rootless?): bỏ qua log container." >&2
  fi
fi

# Lọc giống nhau cho mọi nguồn: bỏ log cũ hơn 24 giờ (lần chạy đầu), DEBUG/TRACE và probe thành công.
filters() { # tên nguồn, giới hạn dòng/giây, dòng cấu hình thêm cho stage.limit
  cat <<ALLOY
loki.process "$1" {
  stage.decolorize {}
  stage.drop {
    older_than          = "24h"
    drop_counter_reason = "older_than_24h"
  }
ALLOY
  cat <<'ALLOY'
  stage.drop {
    expression          = "(?:\\b(?i:level|lvl|severity)\"?\\s*[=:]\\s*\"?(?i:trace|debug)\\b)|(?:^(?:[0-9TZ:.,+/-]+\\s+){0,3}[\\[<|]?(TRACE|DEBUG)\\b)"
    drop_counter_reason = "lean_debug_trace"
  }
  stage.drop {
    expression          = "(?i)(GET|HEAD)\\s+/(health|healthz|ready|readiness|live|liveness|metrics)([/?][^\"\\s]*)?(\\s+HTTP/[0-9.]+\")?\\s+(200|204|304)(\\s|$)"
    drop_counter_reason = "lean_success_probe"
  }
  stage.truncate {
    rule {
      limit  = "32KiB"
      suffix = "...[truncated]"
    }
  }
ALLOY
  cat <<ALLOY
  stage.limit {
    rate  = $2
    burst = $(($2 * 2))
    drop  = true$3
  }
  stage.static_labels {
    values = {
      environment = "$environment",
      site        = "$site",
      host        = "$name",
      role        = "$role",
    }
  }
  forward_to = [loki.write.central.receiver]
}
ALLOY
}

write_config() {
  cat <<ALLOY
$MARKER
logging {
  level  = "warn"
  format = "logfmt"
}

local.file_match "host_logs" {
  path_targets = [
    { __path__ = "/var/log/syslog",           job = "host-files" },
    { __path__ = "/var/log/messages",         job = "host-files" },
    { __path__ = "/var/log/auth.log",         job = "host-security" },
    { __path__ = "/var/log/secure",           job = "host-security" },
    { __path__ = "/var/log/kern.log",         job = "host-kernel" },
    { __path__ = "/var/log/postgresql/*.log", job = "postgresql" },
  ]
  sync_period = "30s"
}

loki.source.file "host_logs" {
  targets                 = local.file_match.host_logs.targets
  tail_from_end           = true
  on_positions_file_error = "restart_from_end"
  forward_to              = [loki.process.host.receiver]
}

loki.write "central" {
  endpoint {
    url = "http://$monitor:3100/loki/api/v1/push"
  }
}

ALLOY
  filters host 30 ""
  # Máy không ghi syslog ra tệp thì đọc journal.
  if [[ ! -e "$VARLOG/syslog" && ! -e "$VARLOG/messages" ]]; then
    cat <<'ALLOY'

loki.source.journal "system" {
  labels     = { job = "host-journal" }
  max_age    = "1h"
  forward_to = [loki.process.host.receiver]
}
ALLOY
  fi
  [[ "$with_docker" == true ]] || return 0
  cat <<'ALLOY'

discovery.docker "local" {
  host             = "unix:///var/run/docker.sock"
  refresh_interval = "15s"
}

discovery.relabel "docker_logs" {
  targets = []

  // Ứng dụng có thể tự loại mình bằng label Docker tcg.monitoring.logs=off.
  rule {
    source_labels = ["__meta_docker_container_label_tcg_monitoring_logs"]
    regex         = "(?i)(off|false|disabled|0)"
    action        = "drop"
  }
  rule {
    source_labels = ["__meta_docker_container_name"]
    regex         = "/(tcg-node-exporter|tcg-cadvisor|tcg-exp-.*)"
    action        = "drop"
  }
  rule {
    source_labels = ["__meta_docker_container_name"]
    regex         = "/(.*)"
    target_label  = "container"
  }
  rule {
    source_labels = ["__meta_docker_container_label_com_docker_compose_project"]
    target_label  = "compose_project"
  }
  rule {
    source_labels = ["__meta_docker_container_label_com_docker_compose_service"]
    target_label  = "compose_service"
  }
  rule {
    source_labels = ["__meta_docker_container_log_stream"]
    target_label  = "stream"
  }
}

loki.source.docker "local" {
  host          = "unix:///var/run/docker.sock"
  targets       = discovery.docker.local.targets
  relabel_rules = discovery.relabel.docker_logs.rules
  forward_to    = [loki.process.docker.receiver]
}

ALLOY
  # Mỗi container có giới hạn riêng để một container ồn không lấn các container khác.
  filters docker 50 '
    by_label_name       = "container"
    max_distinct_labels = 500'
}

write_config >"$CONFIG"
chmod 0644 "$CONFIG"

# Không để Alloy lấn database hay ứng dụng khi phải đọc nhiều log.
mkdir -p "$UNIT_DIR/alloy.service.d"
printf '[Service]\nMemoryMax=512M\nCPUQuota=50%%\n' >"$UNIT_DIR/alloy.service.d/tcg.conf"
systemctl daemon-reload

systemctl enable alloy >/dev/null
systemctl restart alloy
ready=false
for _ in $(seq 60); do
  if systemctl is-active --quiet alloy && curl -fsS --noproxy '*' --max-time 5 http://127.0.0.1:12345/-/ready >/dev/null 2>&1; then
    ready=true
    break
  fi
  sleep 1
done
[[ "$ready" == true ]] || die "Alloy chưa chạy được. Xem: journalctl -u alloy -n 50"

code="$(curl -s -o /dev/null -w '%{http_code}' --noproxy '*' --max-time 10 -H 'Content-Type: application/json' \
  -d '{"streams":[]}' "http://$monitor:3100/loki/api/v1/push" || true)"
case "$code" in
  403) echo "CẢNH BÁO: máy giám sát ($monitor) chưa cho phép IP của máy này gửi log. Cần thêm IP vào danh sách của Loki." >&2 ;;
  ""|000) echo "CẢNH BÁO: chưa tới được cổng 3100 của $monitor. Alloy sẽ tự gửi khi cổng này mở." >&2 ;;
  *) echo "Máy giám sát nhận kết nối (HTTP $code)." ;;
esac

source_text="log hệ điều hành và PostgreSQL"
[[ "$with_docker" == false ]] || source_text="$source_text và log container Docker"
echo "XONG: $name đang gửi $source_text về $monitor. Xem trong Grafana, dashboard Logs, chọn máy $name."
