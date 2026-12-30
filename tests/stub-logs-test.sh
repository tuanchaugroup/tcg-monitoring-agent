#!/usr/bin/env bash
# shellcheck disable=SC2034  # các biến được đọc bên trong chuỗi eval của check
# Test add-logs.sh bang lenh gia (dpkg, curl, sha256sum, systemctl, usermod).
set -u
SCRIPT="$1"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK:?}"' EXIT
BIN="$WORK/bin"
mkdir -p "$BIN"

stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" >"$BIN/$1"; chmod +x "$BIN/$1"; }
stub id 'echo "${FAKE_UID:-0}"'
# Như gói thật: cài lần đầu sinh cấu hình mặc định.
stub dpkg 'if [[ "$1" == --print-architecture ]]; then echo "${FAKE_ARCH:-amd64}"; else echo "dpkg $*" >>"$LOG"
[[ -f "$TCG_ALLOY_DIR/config.alloy" ]] || echo "logging {}" >"$TCG_ALLOY_DIR/config.alloy"; fi'
stub dpkg-query '[[ -n "${FAKE_VERSION:-}" ]] && printf "%s %s" "${FAKE_STATE:-installed}" "$FAKE_VERSION"'
stub sha256sum 'read -r line; echo "sha256sum $line" >>"$LOG"; [[ -z "${FAKE_BAD_SUM:-}" ]]'
stub systemctl 'echo "systemctl $*" >>"$LOG"; [[ "$1" != is-active || -z "${FAKE_INACTIVE:-}" ]]'
stub usermod 'echo "usermod $*" >>"$LOG"; [[ -z "${FAKE_USERMOD_FAIL:-}" ]]'
stub getent '[[ -z "${FAKE_NO_DOCKER_GROUP:-}" ]]'
stub sleep ':'
stub curl 'echo "curl $*" >>"$LOG"
case "$*" in
  *releases/download*) out=""; while (($#)); do [[ "$1" == -o ]] && out="$2"; shift; done; echo deb >"$out" ;;
  *loki/api/v1/push*) printf "%s" "${FAKE_PUSH:-204}" ;;
  *) [[ -z "${FAKE_NOT_READY:-}" ]] ;;
esac'

fails=0
run() {
  LOG="$WORK/log"
  : >"$LOG"
  [[ -n "${KEEP:-}" ]] || rm -rf "${WORK:?}/etc" "${WORK:?}/varlog" "${WORK:?}/units"
  mkdir -p "$WORK/etc" "$WORK/varlog"
  [[ -n "${NO_SYSLOG:-}" ]] || : >"$WORK/varlog/syslog"
  OUT="$(env LOG="$LOG" TCG_ALLOY_DIR="$WORK/etc" TCG_VARLOG="$WORK/varlog" TCG_DOCKER_SOCK="$WORK/docker.sock" TCG_UNIT_DIR="$WORK/units" \
    PATH="$BIN:/usr/bin" "${ENVS[@]}" bash "$SCRIPT" "$@" 2>&1 </dev/null)"
  RC=$?
}
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; echo "$OUT" | sed 's/^/     | /'; sed 's/^/     log /' "$WORK/log"; fails=$((fails+1)); fi; }
CONFIG="$WORK/etc/config.alloy"
installed() { grep -q '^dpkg .*-i ' "$WORK/log"; }
line_of() { grep -n "$1" "$WORK/log" | head -n1 | cut -d: -f1; }

ENVS=(FAKE_UID=1000); run --monitor 192.0.2.10
check "khong phai root thi dung" '[[ $RC -ne 0 && "$OUT" == *"sudo"* ]] && ! installed'
ENVS=(FAKE_UID=0); run
check "thieu IP may giam sat thi dung" '[[ $RC -ne 0 && "$OUT" == *"Thiếu IP"* ]] && ! installed'
ENVS=(FAKE_UID=0); run --monitor '192.0.2.10"}'
check "IP co ky tu la thi dung" '[[ $RC -ne 0 && "$OUT" == *"không hợp lệ"* ]] && ! installed'
ENVS=(FAKE_UID=0); run --monitor 192.0.2.10 --name 'a"b'
check "ten co ky tu la thi dung" '[[ $RC -ne 0 && "$OUT" == *"không hợp lệ"* ]] && ! installed'
ENVS=(FAKE_ARCH=riscv64); run --monitor 192.0.2.10
check "kien truc khong ho tro thi dung" '[[ $RC -ne 0 && "$OUT" == *"riscv64"* ]] && ! installed'

ENVS=(FAKE_UID=0); run --monitor 192.0.2.10 --name db-01 --env dev
check "cai moi: tai dung goi, kiem SHA256 truoc khi cai" '[[ $RC -eq 0 ]] && grep -q "releases/download/v1.23.0/alloy-1.23.0-1.amd64.deb" "$WORK/log" && grep -q "^sha256sum 92717fb8" "$WORK/log" && installed && (( $(line_of "^sha256sum") < $(line_of "^dpkg .*-i ") ))'
check "cau hinh tro dung Loki va nhan cua may" 'grep -q "url = \"http://192.0.2.10:3100/loki/api/v1/push\"" "$CONFIG" && grep -q "host *= \"db-01\"" "$CONFIG" && grep -q "environment *= \"dev\"" "$CONFIG"'
check "doc syslog va log PostgreSQL, bo log cu va DEBUG" 'grep -q "/var/log/syslog" "$CONFIG" && grep -qF "/var/log/postgresql/*.log" "$CONFIG" && grep -q "older_than" "$CONFIG" && grep -q "lean_debug_trace" "$CONFIG" && ! grep -q "loki.source.journal" "$CONFIG"'
check "khong co Docker thi khong doc Docker" '! grep -q "discovery.docker" "$CONFIG" && ! grep -q "usermod -aG docker" "$WORK/log"'
check "user alloy doc duoc /var/log" 'grep -q "usermod -aG adm,systemd-journal alloy" "$WORK/log"'
check "bat dich vu" 'grep -q "systemctl enable alloy" "$WORK/log" && grep -q "systemctl restart alloy" "$WORK/log"'

ENVS=(FAKE_ARCH=arm64); run --monitor 192.0.2.10
check "arm64 dung ma SHA256 rieng" '[[ $RC -eq 0 ]] && grep -q "arm64.deb" "$WORK/log" && grep -q "^sha256sum b6aa4f8f" "$WORK/log"'

: >"$WORK/docker.sock"
ENVS=(FAKE_UID=0); run --monitor 192.0.2.10
check "co Docker thi doc log container" '[[ $RC -eq 0 ]] && grep -q "loki.source.docker" "$CONFIG" && grep -q "tcg_monitoring_logs" "$CONFIG" && grep -q "usermod -aG docker alloy" "$WORK/log"'
rm -f "${WORK:?}/docker.sock"

NO_SYSLOG=1
ENVS=(FAKE_UID=0); run --monitor 192.0.2.10
check "may khong ghi syslog thi doc journal" 'grep -q "loki.source.journal" "$CONFIG"'
NO_SYSLOG=""

ENVS=(FAKE_BAD_SUM=1); run --monitor 192.0.2.10
check "sai SHA256 thi khong cai" '[[ $RC -ne 0 && "$OUT" == *"SHA256"* ]] && ! installed && [[ ! -e "$CONFIG" ]]'

echo 'logging { level = "warn" }' >"$CONFIG"
KEEP=1
ENVS=(FAKE_VERSION=1.20.0-1); run --monitor 192.0.2.10
check "Alloy co san voi cau hinh khac thi khong ghi de" '[[ $RC -ne 0 && "$OUT" == *"cấu hình khác"* ]] && ! installed && grep -q "level = \"warn\"" "$CONFIG"'
KEEP=""

ENVS=(FAKE_UID=0); run --monitor 192.0.2.10
KEEP=1
ENVS=(FAKE_VERSION=1.23.0-1); run --monitor 192.0.2.11
check "chay lai: khong tai lai, cap nhat may giam sat" '[[ $RC -eq 0 ]] && ! grep -q "releases/download" "$WORK/log" && ! installed && grep -q "192.0.2.11:3100" "$CONFIG"'
KEEP=""

ENVS=(FAKE_PUSH=403); run --monitor 192.0.2.10
check "may giam sat tu choi thi bao ro" '[[ $RC -eq 0 && "$OUT" == *"chưa cho phép"* ]]'
ENVS=(FAKE_PUSH=000); run --monitor 192.0.2.10
check "cong chua mo thi bao se gui sau" '[[ $RC -eq 0 && "$OUT" == *"chưa tới được"* ]]'
ENVS=(FAKE_INACTIVE=1); run --monitor 192.0.2.10
check "dich vu khong chay thi bao loi" '[[ $RC -ne 0 && "$OUT" == *"journalctl"* ]]'

ENVS=(FAKE_UID=0); run --monitor 192.0.2.10
check "gioi han RAM cho Alloy" 'grep -q "^MemoryMax=512M" "$WORK/units/alloy.service.d/tcg.conf"'

# Biểu thức lọc DEBUG lấy từ cấu hình vừa sinh, bỏ lớp thoát chuỗi của Alloy.
debug_re="$(grep -m1 'TRACE|DEBUG)' "$CONFIG" | sed 's/^ *expression *= "//; s/"$//; s/\\"/"/g; s/\\\\/\\/g')"
drops() { grep -qP -- "$debug_re" <<<"$1"; }
kept() { ! drops "$1"; }
check "bo dong DEBUG" 'drops "DEBUG start" && drops "2026-12-30 10:00:00.123 DEBUG start" && drops "[TRACE] x" && drops "time=1 level=debug msg=x"'
check "giu dong loi co chu TRACE" 'kept "ERROR at line 3 STACK TRACE: boom" && kept "2026-12-30 10:00:00 UTC [7] ERROR:  could not DEBUG it" && kept "Exception, see TRACE below"'

: >"$WORK/docker.sock"
ENVS=(FAKE_NO_DOCKER_GROUP=1); run --monitor 192.0.2.10
check "co socket nhung khong co nhom docker thi van cai, bo log container" '[[ $RC -eq 0 && "$OUT" == *"nhóm docker"* ]] && ! grep -q "discovery.docker" "$CONFIG"'
rm -f "${WORK:?}/docker.sock"

ENVS=(FAKE_USERMOD_FAIL=1); run --monitor 192.0.2.10
KEEP=1
ENVS=(FAKE_VERSION=1.23.0-1); run --monitor 192.0.2.10
check "lan truoc loi giua chung thi chay lai duoc" '[[ $RC -eq 0 ]] && grep -q "loki.write" "$CONFIG"'
KEEP=""

ENVS=(FAKE_VERSION=1.23.0-1 FAKE_STATE=config-files); run --monitor 192.0.2.10
check "da go goi thi cai lai" '[[ $RC -eq 0 ]] && installed'

echo "so test loi: $fails"
[[ $fails -eq 0 ]]
