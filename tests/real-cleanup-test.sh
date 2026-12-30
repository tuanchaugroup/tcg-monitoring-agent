#!/usr/bin/env bash
# Chạy add-cleanup.sh thật (Docker, systemd) trên một máy Ubuntu dùng một lần. KHÔNG chạy trên máy đang dùng.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
[[ "${CI:-}" == true && "$(id -u)" == 0 ]] || { echo "Chỉ chạy bằng root trên máy CI." >&2; exit 2; }
# Máy CI của GitHub luôn có Runner.Worker, nên đổi mẫu để script không chờ.
export TCG_RUNNER_PATTERN=tcg-khong-co-tien-trinh-nay

fails=0
expect() { local name="$1"; shift; if "$@" >/dev/null 2>&1; then echo "ok   $name"; else echo "FAIL $name"; fails=$((fails+1)); fi; }
refute() { local name="$1"; shift; if "$@" >/dev/null 2>&1; then echo "FAIL $name"; fails=$((fails+1)); else echo "ok   $name"; fi; }
image() { docker image inspect "$1"; }
volume() { docker volume inspect "$1"; }

docker pull -q alpine:3 >/dev/null && docker pull -q busybox:1 >/dev/null || exit 1
docker tag alpine:3 tcg-test.local/app:old
docker tag busybox:1 tcg-test.local/app:used
docker create --name tcg-keep tcg-test.local/app:used true >/dev/null
# Volume không tên đang gắn vào container đã dừng phải được giữ.
docker create --name tcg-keep-volume -v /data busybox:1 true >/dev/null
attached="$(docker inspect -f '{{(index .Mounts 0).Name}}' tcg-keep-volume)"
# Image ngoài tiền tố chỉ còn digest (kiểu deploy ghim digest) phải được giữ.
docker pull -q hello-world:latest >/dev/null || exit 1
pinned="$(docker image inspect -f '{{index .RepoDigests 0}}' hello-world:latest)"
docker rmi hello-world:latest >/dev/null && docker pull -q "$pinned" >/dev/null || exit 1
anonymous="$(docker volume create)"
# Dữ liệu có chủ sở hữu và quyền riêng, như thư mục dữ liệu database.
data="$(docker volume inspect -f '{{.Mountpoint}}' "$anonymous")"
echo hello >"$data/f" && chown 999:999 "$data" "$data/f" && chmod 700 "$data" || exit 1
backups=/var/backups/tcg-cleanup
backup="$backups/$anonymous.tar.gz"
old_backup="$backups/$(printf 'c%.0s' {1..64}).tar.gz"
docker volume create tcg-keep-data >/dev/null

expect "cài được" bash "$ROOT/add-cleanup.sh" --image-prefix tcg-test.local/
expect "timer đã bật" systemctl is-enabled tcg-cleanup.timer tcg-cleanup-record.timer
expect "service ghi sổ chạy được" systemctl start tcg-cleanup-record.service
expect "xem trước chạy được" /usr/local/sbin/tcg-cleanup --dry-run
expect "chạy lần đầu không lỗi" /usr/local/sbin/tcg-cleanup
expect "lần đầu chưa xoá volume" volume "$anonymous"
expect "lần đầu chưa xoá image" image tcg-test.local/app:old

sed -i 's/^[0-9]* /1000 /' /var/lib/tcg-cleanup/volumes /var/lib/tcg-cleanup/images
# Máy CI có Runner.Worker thật: với mẫu mặc định, script phải thấy và không xoá gì của build.
echo "WAIT_MINUTES=0" >>/etc/tcg-cleanup.conf
skipped="$(env -u TCG_RUNNER_PATTERN /usr/local/sbin/tcg-cleanup 2>&1)"
expect "thấy runner đang chạy thì bỏ qua" grep -q "bỏ qua" <<<"$skipped"
expect "bỏ qua thì volume còn" volume "$anonymous"
# Chạy qua systemd như lịch thật.
mkdir -p /etc/systemd/system/tcg-cleanup.service.d
printf '[Service]\nEnvironment=TCG_RUNNER_PATTERN=%s\n' "$TCG_RUNNER_PATTERN" >/etc/systemd/system/tcg-cleanup.service.d/test.conf
systemctl daemon-reload
mkdir -p "$backups" && touch -d '31 days ago' "$old_backup"
expect "service chạy thành công" systemctl start tcg-cleanup.service
refute "volume không tên đã xoá" volume "$anonymous"
expect "có bản sao của volume đã xoá" test -f "$backup"
expect "chỉ root đọc được bản sao" test "$(stat -c %a "$backups") $(stat -c %a "$backup")" = "700 600"
refute "bản sao quá hạn đã xoá" test -e "$old_backup"
expect "volume có tên còn" volume tcg-keep-data
refute "image không dùng đã xoá" image tcg-test.local/app:old
expect "image đang dùng còn" image tcg-test.local/app:used
expect "image ngoài tiền tố còn" image alpine:3
expect "image ghim digest ngoài tiền tố còn" image "$pinned"
expect "volume gắn container đã dừng còn" volume "$attached"

restored="tcg-restore-${anonymous:0:12}"
expect "khôi phục được" /usr/local/sbin/tcg-cleanup --restore "${anonymous:0:12}"
data="$(docker volume inspect -f '{{.Mountpoint}}' "$restored")"
expect "dữ liệu khôi phục đúng" grep -qx hello "$data/f"
expect "chủ sở hữu và quyền giữ nguyên" test "$(stat -c '%u:%g %a' "$data") $(stat -c '%u:%g' "$data/f")" = "999:999 700 999:999"

expect "gỡ được" bash "$ROOT/add-cleanup.sh" --remove
expect "gỡ thì bản sao còn" test -f "$backup"
refute "timer đã tắt" test -e /etc/systemd/system/timers.target.wants/tcg-cleanup.timer
refute "timer ghi sổ đã tắt" test -e /etc/systemd/system/timers.target.wants/tcg-cleanup-record.timer
((fails == 0)) || journalctl -u tcg-cleanup --no-pager | tail -40

rm -rf /etc/systemd/system/tcg-cleanup.service.d
docker rm tcg-keep tcg-keep-volume >/dev/null; docker volume rm tcg-keep-data "$attached" "$restored" >/dev/null
rm -rf "${backups:?}"
echo "Số lỗi: $fails"
exit "$((fails > 0))"
