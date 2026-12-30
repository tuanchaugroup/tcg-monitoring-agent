#!/usr/bin/env bash
# shellcheck disable=SC2034  # các biến được đọc bên trong chuỗi eval của check
# Test add-cleanup.sh bang lenh gia (docker, systemctl, pgrep, getent, apt-get).
set -u
SCRIPT="$1"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK:?}"' EXIT
BIN="$WORK/bin"
mkdir -p "$BIN"

VOL_ANON="$(printf 'a%.0s' {1..64})"
stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" >"$BIN/$1"; chmod +x "$BIN/$1"; }
stub id 'echo "${FAKE_UID:-0}"'
stub sleep ':'
stub df 'if [[ "$1" == -Pk ]]; then printf "Filesystem 1024-blocks Used Available Capacity Mounted\nfake 1 1 %s 1%% /\n" "${FAKE_FREE_KB:-100000000}"; else echo "df $*"; fi'
stub tar '[[ -z "${FAKE_TAR_FAIL:-}" ]] || exit 2
exec /usr/bin/tar "$@"'
stub apt-get 'echo "apt-get $*" >>"$LOG"'
stub pgrep '[[ -z "${FAKE_PGREP_BROKEN:-}" ]] || exit 3
[[ -z "${FAKE_BUSY:-}" ]] || exit 0
[[ -n "${FAKE_BUSY_AFTER:-}" ]] || exit 1
n=$(($(cat "$LOG.n" 2>/dev/null || echo 0) + 1)); echo "$n" >"$LOG.n"; ((n > FAKE_BUSY_AFTER))'
stub flock '[[ -z "${FAKE_LOCKED:-}" ]]'
stub getent 'echo "ghr:x:999:999::$FAKE_HOME:/bin/bash"'
stub systemctl 'case "$1" in
  list-units) echo "actions.runner.org.host.service loaded active running GitHub runner" ;;
  show) [[ "$*" == *WorkingDirectory* ]] && echo "$FAKE_RUNNER" || echo ghr ;;
  *) echo "systemctl $*" >>"$LOG" ;;
esac'
stub docker 'case "$1 ${2:-}" in
  "ps -aq") [[ -z "${FAKE_PS_FAIL:-}" ]] || exit 1; echo c1 ;;
  "inspect -f") echo sha256:used ;;
  "inspect ch-test") exit 0 ;;
  "inspect "*) exit 1 ;;
  "images --no-trunc") printf "%s\n" "sha256:used ghcr.io/org/app 2 <none>" "${FAKE_OLD_ID:-sha256:old} ghcr.io/org/app 1 <none>" "sha256:pg postgres 18 <none>" "sha256:dig ghcr.io/org/app <none> sha256:d1" "sha256:ext grafana/loki <none> sha256:d2" "sha256:dangle <none> <none> <none>" ;;
  "volume ls") [[ -z "${FAKE_VOLUME_FAIL:-}" ]] || exit 1; printf "%s\n" "${FAKE_VOLUMES-'"$VOL_ANON"'}" named-data ;;
  "volume inspect") if [[ "$3" == -f ]]; then echo "$FAKE_VOLDIR/$5"; else [[ -n "${FAKE_RESTORE_EXISTS:-}" ]]; fi ;;
  "volume create") mkdir -p "$FAKE_VOLDIR/$3"; echo "docker $*" >>"$LOG" ;;
  "volume rm") if [[ -f "$TCG_BACKUP_DIR/$3.tar.gz" ]]; then echo "docker $* co-ban-sao" >>"$LOG"; else echo "docker $*" >>"$LOG"; fi ;;
  *) echo "docker $*" >>"$LOG" ;;
esac'

fails=0
reset() {
  rm -rf "${WORK:?}/sbin" "${WORK:?}/units" "${WORK:?}/conf" "${WORK:?}/state" "${WORK:?}/runner" "${WORK:?}/home" "${WORK:?}/vols" "${WORK:?}/backups"
  mkdir -p "$WORK/vols/$VOL_ANON/base"
  echo 18 >"$WORK/vols/$VOL_ANON/PG_VERSION"
  mkdir -p "$WORK/runner/_work/_temp/_github_home/.nuget" "$WORK/runner/_work/repo" "$WORK/home/.npm/_cacache"
  : >"$WORK/runner/_work/_temp/_github_home/.nuget/pkg"
}
call() {  # call <tệp> [đối số...]
  LOG="$WORK/log"
  : >"$LOG"
  rm -f "$LOG.n"
  OUT="$(env LOG="$LOG" FAKE_RUNNER="$WORK/runner" FAKE_HOME="$WORK/home" TCG_SBIN_DIR="$WORK/sbin" TCG_UNIT_DIR="$WORK/units" \
    TCG_CONF="$WORK/conf" TCG_STATE_DIR="$WORK/state" TCG_BACKUP_DIR="$WORK/backups" FAKE_VOLDIR="$WORK/vols" PATH="$BIN:/usr/bin" "${ENVS[@]}" bash "$@" 2>&1 </dev/null)"
  RC=$?
}
install_() { ENVS=(FAKE_UID=0); call "$SCRIPT" "$@"; }
worker() { call "$WORK/sbin/tcg-cleanup" "$@"; }
age_state() { for f in "$WORK"/state/{volumes,images}; do sed -i 's/^[0-9]* /1000 /' "$f"; done; }
# Ca lan thay dau va lan thay cuoi deu cu: khong biet o giua co ai dung khong.
gap_state() { for f in "$WORK"/state/{volumes,images}; do sed -i 's/^[0-9]* [0-9]* /1000 1000 /' "$f"; done; }
state() { cat "$WORK"/state/volumes "$WORK"/state/images 2>/dev/null; }
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; echo "$OUT" | sed 's/^/     | /'; sed 's/^/     log /' "$WORK/log"; fails=$((fails+1)); fi; }
has() { grep -qF -- "$1" "$WORK/log"; }
removed_any() { grep -qE '^docker (volume rm|rmi) ' "$WORK/log"; }

reset; ENVS=(FAKE_UID=1000); call "$SCRIPT"
check "khong phai root thi dung" '[[ $RC -ne 0 && "$OUT" == *"sudo"* && ! -e "$WORK/sbin/tcg-cleanup" ]]'
reset; install_ --image-prefix ghcr.io/org
check "tien to image thieu dau / thi dung" '[[ $RC -ne 0 && "$OUT" == *"không hợp lệ"* && ! -e "$WORK/sbin/tcg-cleanup" ]]'
reset; install_ --clickhouse khong-co
check "container ClickHouse khong co thi dung" '[[ $RC -ne 0 && "$OUT" == *"khong-co"* && ! -e "$WORK/sbin/tcg-cleanup" ]]'

reset; install_ --image-prefix ghcr.io/org/ --clickhouse ch-test
check "cai: tao script, cau hinh, timer hang tuan" '[[ $RC -eq 0 && -x "$WORK/sbin/tcg-cleanup" ]] && grep -q "ghcr.io/org/" "$WORK/conf" && grep -q "^OnCalendar=Sun \*-\*-\* 02:00$" "$WORK/units/tcg-cleanup.timer" && grep -q "^Persistent=true$" "$WORK/units/tcg-cleanup.timer" && has "systemctl enable --now tcg-cleanup.timer tcg-cleanup-record.timer"'
check "cai them timer ghi so hang gio" 'grep -q "^OnCalendar=hourly$" "$WORK/units/tcg-cleanup-record.timer" && grep -q "tcg-cleanup --record$" "$WORK/units/tcg-cleanup-record.service" && has "tcg-cleanup-record.timer"'
check "luc cai chi ghi so, khong xoa gi" '! removed_any && ! has "prune" && grep -q "$VOL_ANON" "$WORK/state/volumes" && [[ -e "$WORK/runner/_work/_temp/_github_home/.nuget/pkg" ]]'

worker
check "lan dau: don cache, thu muc tam, log ClickHouse" '[[ $RC -eq 0 ]] && has "docker builder prune -f --filter until=168h" && [[ -d "$WORK/runner/_work/_temp" && ! -e "$WORK/runner/_work/_temp/_github_home" && -d "$WORK/runner/_work/repo" && ! -e "$WORK/home/.npm/_cacache" ]] && has "TRUNCATE TABLE IF EXISTS system.query_log" && has "apt-get clean"'
check "khong dung docker image prune" '! has "docker image prune"'
check "moi thay khong dung thi chua xoa volume, image" '! removed_any'

age_state; worker
check "du 6 ngay: xoa volume khong ten va image cu cua to chuc" '[[ $RC -eq 0 ]] && has "docker volume rm $VOL_ANON" && has "docker rmi ghcr.io/org/app:1"'
check "image cua to chuc keo theo digest, image khong con ten cung theo luat 6 ngay" 'has "docker rmi ghcr.io/org/app@sha256:d1" && has "docker rmi sha256:dangle"'
check "khong dung toi volume co ten, image dang dung, image ngoai (ca loai keo theo digest)" '! has named-data && ! has "app:2" && ! has "postgres" && ! has "grafana/loki"'

reset; install_ --image-prefix ghcr.io/org/; gap_state; worker
check "so bi dut qua lau thi tinh lai tu dau" '! removed_any'

reset; install_ --image-prefix ghcr.io/org/; age_state
ENVS=(FAKE_OLD_ID=sha256:new); worker
check "the chuyen sang image moi thi tinh lai tu dau" '! has "docker rmi ghcr.io/org/app:1" && has "docker rmi sha256:dangle"'

reset; install_ --image-prefix ghcr.io/org/; age_state
ENVS=(FAKE_VOLUMES=); worker --record; ENVS=(FAKE_UID=0); worker
check "volume duoc dung lai giua hai lan don thi tinh lai tu dau" '! has "docker volume rm"'

reset; install_ --image-prefix ghcr.io/org/; age_state; before="$(state)"
ENVS=(FAKE_PS_FAIL=1); worker
check "docker ps loi thi khong xoa image, giu nguyen so image" '[[ $RC -ne 0 ]] && ! has "docker rmi"'
reset; install_ --image-prefix ghcr.io/org/; age_state; before="$(cat "$WORK/state/volumes")"
ENVS=(FAKE_VOLUME_FAIL=1); worker
check "docker volume ls loi thi bao loi, giu nguyen so" '[[ $RC -ne 0 && "$(cat "$WORK/state/volumes")" == "$before" ]] && ! has "docker volume rm"'

reset; install_ --image-prefix ghcr.io/org/; age_state
ENVS=(FAKE_BUSY=1); worker
check "runner dang build thi khong xoa gi cua build" '[[ $RC -eq 0 && "$OUT" == *"bỏ qua"* ]] && ! removed_any && ! has prune && [[ -e "$WORK/runner/_work/_temp/_github_home/.nuget/pkg" ]]'
ENVS=(FAKE_BUSY_AFTER=3); worker
check "runner nhan job giua chung thi dung xoa" '[[ "$OUT" == *"vừa nhận job"* ]] && ! removed_any'
ENVS=(FAKE_PGREP_BROKEN=1); worker
check "khong kiem tra duoc runner thi coi la dang ban" '! removed_any && ! has prune'
ENVS=(FAKE_LOCKED=1); worker --record
check "ghi so khi dang don thi bo qua" '[[ $RC -eq 0 && "$(state)" != "" ]] && ! removed_any'

mkdir -p "$WORK/runner/_work/_temp/_github_home/.nuget"; : >"$WORK/runner/_work/_temp/_github_home/.nuget/pkg"
before="$(state)"
ENVS=(FAKE_UID=0); worker --dry-run
check "chay thu chi in, khong xoa, khong ghi so" '[[ $RC -eq 0 && "$OUT" == *"sao lưu rồi xoá volume $VOL_ANON"* && "$OUT" == *"docker rmi ghcr.io/org/app:1"* ]] && ! removed_any && ! has prune && [[ -e "$WORK/runner/_work/_temp/_github_home/.nuget/pkg" && "$(state)" == "$before" ]]'
check "khong khai bao ClickHouse thi khong goi" '[[ "$OUT" != *"TRUNCATE"* ]]'

reset; install_; age_state; worker
check "khong khai tien to thi chi xoa image khong con ten" '! has "ghcr.io/org" && has "docker rmi sha256:dangle"'

# Sao luu truoc khi xoa volume.
BACKUP="$WORK/backups/$VOL_ANON.tar.gz"
reset; install_ --image-prefix ghcr.io/org/; age_state; worker
check "volume duoc sao luu truoc khi xoa" '[[ $RC -eq 0 && -f "$BACKUP" && ! -e "$BACKUP.tmp" ]] && /usr/bin/tar -tzf "$BACKUP" | grep -q PG_VERSION && has "docker volume rm $VOL_ANON co-ban-sao"'
ENVS=(FAKE_UID=0); worker --restore "${VOL_ANON:0:12}"
check "khoi phuc ra volume co ten rieng, du lieu nguyen" '[[ $RC -eq 0 && "$OUT" == *"tcg-restore-aaaaaaaaaaaa"* && "$(cat "$WORK/vols/tcg-restore-aaaaaaaaaaaa/PG_VERSION")" == 18 ]] && has "docker volume create tcg-restore-aaaaaaaaaaaa"'
ENVS=(FAKE_RESTORE_EXISTS=1); worker --restore "$VOL_ANON"
check "volume khoi phuc da co thi khong ghi de" '[[ $RC -ne 0 ]] && ! has "docker volume create"'
ENVS=(FAKE_UID=0); worker --restore bbbbbbbbbbbb
check "khong co ban sao thi bao loi" '[[ $RC -ne 0 && "$OUT" == *"Không tìm thấy"* ]] && ! has "docker volume create"'
ENVS=(FAKE_UID=0); worker --restore ../../etc
check "ma volume sai dang thi bao loi" '[[ $RC -ne 0 && "$OUT" == *"ít nhất 12"* ]] && ! has "docker volume create"'
ENVS=(FAKE_TAR_FAIL=1); worker --restore "$VOL_ANON"
check "giai nen loi thi bo volume vua tao, giu ban sao" '[[ $RC -ne 0 && -f "$BACKUP" ]] && has "docker volume rm tcg-restore-aaaaaaaaaaaa"'

reset; install_; age_state; ENVS=(FAKE_TAR_FAIL=1); worker
check "nen loi thi giu volume" '[[ $RC -ne 0 && "$OUT" == *"giữ nguyên"* && ! -e "$BACKUP" && ! -e "$BACKUP.tmp" ]] && ! has "docker volume rm"'
reset; install_; age_state; ENVS=(FAKE_FREE_KB=10); worker
check "o khong du cho thi giu volume" '[[ $RC -ne 0 && "$OUT" == *"Không đủ chỗ"* && ! -e "$BACKUP" ]] && ! has "docker volume rm"'
reset; install_; age_state; rm -rf "${WORK:?}/vols/$VOL_ANON"; ENVS=(FAKE_UID=0); worker
check "khong doc duoc du lieu volume thi giu volume" '[[ $RC -ne 0 ]] && ! has "docker volume rm"'

reset; install_; age_state
mkdir -p "$WORK/backups"
old="$WORK/backups/$(printf 'c%.0s' {1..64}).tar.gz"; recent="$WORK/backups/$(printf 'd%.0s' {1..64}).tar.gz"; other="$WORK/backups/tu-luu.tar.gz"
touch -d '31 days ago' "$old" "$other"; touch -d '20 days ago' "$recent"
ENVS=(FAKE_UID=0); worker --dry-run
check "chay thu khong tao, khong xoa ban sao" '[[ $RC -eq 0 && "$OUT" == *"sao lưu rồi xoá volume $VOL_ANON"* && -f "$old" && ! -e "$BACKUP" ]]'
ENVS=(FAKE_BUSY=1); worker
check "ban sao qua 30 ngay duoc xoa, ke ca khi runner ban; tep khac giu" '[[ ! -e "$old" && -f "$recent" && -f "$other" ]]'

install_ --remove
check "go thi giu lai ban sao" '[[ $RC -eq 0 && -f "$recent" && "$OUT" == *"Bản sao"* ]]'

reset; install_; install_ --remove
check "go: tat timer va xoa tep" '[[ $RC -eq 0 && ! -e "$WORK/sbin/tcg-cleanup" && ! -e "$WORK/units/tcg-cleanup.timer" && ! -e "$WORK/units/tcg-cleanup-record.timer" && ! -e "$WORK/conf" ]] && has "systemctl disable --now tcg-cleanup.timer tcg-cleanup-record.timer"'

echo "Số lỗi: $fails"
exit "$((fails > 0))"
