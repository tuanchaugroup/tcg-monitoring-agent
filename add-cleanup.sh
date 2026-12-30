#!/usr/bin/env bash
# Cài lịch dọn đĩa hằng tuần cho máy chạy Docker (và GitHub runner nếu có).
# Dùng: sudo bash add-cleanup.sh [--image-prefix ghcr.io/to-chuc/]... [--clickhouse TEN_CONTAINER] [--schedule 'Sun *-*-* 02:00']
# Gỡ:   sudo bash add-cleanup.sh --remove
set -euo pipefail

SBIN_DIR="${TCG_SBIN_DIR:-/usr/local/sbin}"
UNIT_DIR="${TCG_UNIT_DIR:-/etc/systemd/system}"
CONF="${TCG_CONF:-/etc/tcg-cleanup.conf}"
STATE_DIR="${TCG_STATE_DIR:-/var/lib/tcg-cleanup}"
WORKER="$SBIN_DIR/tcg-cleanup"

die() { echo "LỖI: $*" >&2; exit 1; }

prefixes="" clickhouse="" schedule="Sun *-*-* 02:00" remove=""
while (($#)); do
  case "$1" in
    --image-prefix)
      [[ "${2:?}" =~ ^[A-Za-z0-9._/-]+/$ ]] || die "Tiền tố image không hợp lệ (phải kết thúc bằng /): $2"
      prefixes+="${prefixes:+ }$2"; shift 2 ;;
    --clickhouse)
      [[ "${2:?}" =~ ^[A-Za-z0-9._-]+$ ]] || die "Tên container không hợp lệ: $2"
      clickhouse="$2"; shift 2 ;;
    --schedule)
      [[ "${2:?}" =~ ^[A-Za-z0-9\ *:,./-]+$ ]] || die "Lịch không hợp lệ: $2"
      schedule="$2"; shift 2 ;;
    --remove) remove=1; shift ;;
    -h|--help) sed -n '2,4p' "$0"; exit 0 ;;
    *) die "Tùy chọn không hợp lệ: $1" ;;
  esac
done

[[ "$(id -u)" == 0 ]] || die "Cần chạy bằng sudo."
command -v systemctl >/dev/null 2>&1 || die "Thiếu systemd."

if [[ -n "$remove" ]]; then
  systemctl disable --now tcg-cleanup.timer tcg-cleanup-record.timer || true
  rm -f "$WORKER" "$CONF" "$UNIT_DIR"/tcg-cleanup.{service,timer} "$UNIT_DIR"/tcg-cleanup-record.{service,timer}
  rm -rf "${STATE_DIR:?}"
  systemctl daemon-reload
  echo "Đã gỡ lịch dọn."
  exit 0
fi

for tool in docker pgrep flock; do
  command -v "$tool" >/dev/null 2>&1 || die "Thiếu lệnh $tool."
done
[[ -z "$clickhouse" ]] || docker inspect "$clickhouse" >/dev/null 2>&1 || die "Không thấy container $clickhouse."

mkdir -p "$SBIN_DIR" "$UNIT_DIR" "$STATE_DIR" "$(dirname "$CONF")"
printf 'IMAGE_PREFIXES="%s"\nCLICKHOUSE="%s"\n' "$prefixes" "$clickhouse" >"$CONF"

# Ghi ra tệp tạm rồi đổi tên: cài lại khi script đang chạy thì bản đang chạy không bị đổi giữa chừng.
cat >"$WORKER.new" <<'WORKER'
#!/usr/bin/env bash
# tcg-cleanup: dọn đĩa. Sinh ra bởi add-cleanup.sh (repo tcg-monitoring-agent).
#   --dry-run  chỉ in ra những gì sẽ xoá, không xoá gì
#   --record   chỉ ghi sổ volume/image đang không ai dùng, không xoá gì (timer chạy hằng giờ)
set -uo pipefail
export LC_ALL=C
CONF="${TCG_CONF:-/etc/tcg-cleanup.conf}"
STATE_DIR="${TCG_STATE_DIR:-/var/lib/tcg-cleanup}"
RUNNER_PATTERN="${TCG_RUNNER_PATTERN:-Runner.Worker}"
IMAGE_PREFIXES="" CLICKHOUSE="" WAIT_MINUTES=120
# Volume, image chỉ bị xoá khi mọi lần kiểm tra trong từng này ngày đều thấy không ai dùng.
MIN_IDLE_DAYS=6
# Sổ không được cập nhật lâu hơn thế thì không biết ở giữa có ai dùng không: tính lại từ đầu.
MAX_GAP=86400
# shellcheck source=/dev/null
[[ -f "$CONF" ]] && . "$CONF"

mode="${1:-run}"
case "$mode" in run|--dry-run|--record) ;; *) echo "Tùy chọn không hợp lệ: $mode" >&2; exit 2 ;; esac
failed=0

# pgrep trả 1 là chắc chắn không có. Mọi kết quả khác (kể cả pgrep lỗi) coi là đang bận.
busy() {
  local rc=0
  pgrep -f "$RUNNER_PATTERN" >/dev/null 2>&1 || rc=$?
  ((rc != 1))
}
act() {
  case "$mode" in
    run) "$@" || { echo "LỖI: $*" >&2; failed=1; } ;;
    --dry-run) echo "[thu] $*" ;;
  esac
}
# Như act, cho những thứ job của runner có thể đang dùng: kiểm tra lại ngay trước mỗi lần xoá.
act_idle() {
  if [[ "$mode" == run ]] && busy; then
    echo "Runner vừa nhận job, dừng tại đây."
    exit "$failed"
  fi
  act "$@"
}

# Đọc từ stdin danh sách đang không ai dùng, mỗi dòng là khoá, từ cuối cùng là thứ đưa cho lệnh xoá.
# $1: tên sổ; phần còn lại: lệnh xoá.
sweep() {
  local file="$STATE_DIR/$1" first last item now
  shift
  local -A since=()
  now="$(date +%s)"
  if [[ -f "$file" ]]; then
    while read -r first last item; do
      if [[ -n "$item" ]] && ((now - last <= MAX_GAP)); then since["$item"]="$first"; fi
    done <"$file"
  fi
  local -a due=()
  : >"$file.new"
  while read -r item; do
    [[ -n "$item" ]] || continue
    first="${since[$item]:-$now}"
    echo "$first $now $item" >>"$file.new"
    if ((now - first >= MIN_IDLE_DAYS * 86400)); then due+=("${item##* }"); fi
  done
  if [[ "$mode" == --dry-run ]]; then rm -f "$file.new"; else mv "$file.new" "$file"; fi
  [[ "$mode" == --record ]] && return 0
  for item in ${due[@]+"${due[@]}"}; do act_idle "$@" "$item"; done
}

anonymous_volumes() {
  local all
  all="$(docker volume ls -qf dangling=true)" || return 1
  grep -E '^[0-9a-f]{64}$' <<<"$all" || true
}

# Image không container nào (kể cả đã dừng) dùng: loại không còn tên, và loại thuộc các tiền tố đã khai báo.
# Image kéo theo digest ở ngoài tiền tố được giữ nguyên.
unused_images() {
  local used all dangling id repo tag digest ref prefix
  local format='{{.ID}} {{.Repository}} {{.Tag}} {{.Digest}}'
  used="$(docker ps -aq | xargs -r docker inspect -f '{{.Image}}')" || return 1
  all="$(docker images --no-trunc --digests --format "$format")" || return 1
  dangling="$(docker images --no-trunc --digests -f dangling=true --format "$format")" || return 1
  printf '%s\n%s\n' "$all" "$dangling" | sort -u | while read -r id repo tag digest; do
    [[ -n "$id" ]] || continue
    grep -qxF -- "$id" <<<"$used" && continue
    if [[ "$repo" == "<none>" ]]; then
      [[ "$digest" == "<none>" ]] && echo "$id $id"
      continue
    fi
    if [[ "$tag" != "<none>" ]]; then ref="$repo:$tag"; else ref="$repo@$digest"; fi
    for prefix in $IMAGE_PREFIXES; do
      # Khoá gồm cả ID: thẻ chuyển sang image mới thì tính lại từ đầu.
      if [[ "$ref" == "$prefix"* ]]; then echo "$id $ref"; break; fi
    done
  done
}

sweep_all() {
  local list
  if list="$(anonymous_volumes)"; then
    sweep volumes docker volume rm <<<"$list"
  else
    echo "LỖI: không đọc được danh sách volume." >&2
    failed=1
  fi
  if list="$(unused_images)"; then
    sweep images docker rmi <<<"$list"
  else
    echo "LỖI: không đọc được danh sách container hoặc image, không xoá image." >&2
    failed=1
  fi
}

mkdir -p "$STATE_DIR"
exec 9>"$STATE_DIR/lock"
if [[ "$mode" == --record ]]; then
  flock -n 9 || exit 0
  sweep_all
  exit "$failed"
fi

if [[ "$mode" == run ]]; then
  # Hai việc này không đụng gì tới build nên làm luôn.
  if [[ -n "$CLICKHOUSE" ]]; then
    for table in query_log processors_profile_log trace_log metric_log part_log asynchronous_metric_log query_views_log; do
      act docker exec "$CLICKHOUSE" clickhouse-client -q "TRUNCATE TABLE IF EXISTS system.$table"
    done
  fi
  if command -v apt-get >/dev/null 2>&1; then act apt-get clean; fi
  waited=0
  while busy; do
    if ((waited >= WAIT_MINUTES)); then
      echo "Runner vẫn đang build sau $WAIT_MINUTES phút, bỏ qua phần dọn của build."
      exit "$failed"
    fi
    sleep 300
    waited=$((waited + 5))
  done
elif [[ -n "$CLICKHOUSE" ]]; then
  echo "[thu] xoá log hệ thống của ClickHouse trong container $CLICKHOUSE"
fi
flock -w 600 9 || { echo "LỖI: không khoá được sổ." >&2; exit 1; }

# Thư mục tạm của job và cache npm của GitHub runner: job sau tự tạo, tự tải lại.
while read -r unit _; do
  [[ "$unit" == actions.runner.* ]] || continue
  dir="$(systemctl show -p WorkingDirectory --value "$unit")"
  user="$(systemctl show -p User --value "$unit")"
  if [[ -n "$dir" && -d "$dir/_work/_temp" ]]; then act_idle find "$dir/_work/_temp" -mindepth 1 -delete; fi
  home="$(getent passwd "${user:-root}" | cut -d: -f6)"
  if [[ -n "$home" && -d "$home/.npm/_cacache" ]]; then act_idle rm -rf "$home/.npm/_cacache"; fi
done < <(systemctl list-units --all --plain --no-legend 'actions.runner.*')

act_idle docker builder prune -f --filter until=168h
sweep_all

df -h /
exit "$failed"
WORKER
chmod 755 "$WORKER.new"
mv "$WORKER.new" "$WORKER"

unit() { # unit <tên> <mô tả> <lệnh> <lịch>
  cat >"$UNIT_DIR/$1.service" <<EOF
[Unit]
Description=$2
Requires=docker.service
After=docker.service

[Service]
Type=oneshot
ExecStart=$3
EOF
  cat >"$UNIT_DIR/$1.timer" <<EOF
[Unit]
Description=Lịch: $2

[Timer]
OnCalendar=$4
Persistent=true

[Install]
WantedBy=timers.target
EOF
}
unit tcg-cleanup "tcg-cleanup: dọn đĩa hằng tuần" "$WORKER" "$schedule"
unit tcg-cleanup-record "tcg-cleanup: ghi sổ thứ không ai dùng" "$WORKER --record" hourly

systemctl daemon-reload
systemctl enable --now tcg-cleanup.timer tcg-cleanup-record.timer
# Ghi sổ ngay để thời gian không ai dùng được tính từ lúc này.
TCG_CONF="$CONF" TCG_STATE_DIR="$STATE_DIR" bash "$WORKER" --record || echo "Cảnh báo: chưa ghi được sổ, lần chạy sau sẽ ghi." >&2

echo "Đã cài lịch dọn: $schedule."
echo "Xem trước sẽ xoá gì:  sudo tcg-cleanup --dry-run"
echo "Xem lần chạy gần nhất: sudo journalctl -u tcg-cleanup -n 50"
systemctl list-timers tcg-cleanup.timer --no-pager || true
