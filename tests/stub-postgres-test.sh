#!/usr/bin/env bash
# shellcheck disable=SC2034  # các biến được đọc bên trong chuỗi eval của check
# Test add-postgres.sh bằng lệnh giả (psql qua runuser, curl, systemctl, iptables...).
set -u
SCRIPT="$1"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
BIN="$WORK/bin"
mkdir -p "$BIN"

stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" >"$BIN/$1"; chmod +x "$BIN/$1"; }
stub id 'if [[ "$1" == -u && -z "${2:-}" ]]; then echo "${FAKE_UID:-0}"; else [[ -n "${FAKE_USER:-}" ]]; fi'
stub uname 'echo "${FAKE_ARCH:-x86_64}"'
stub useradd 'echo "useradd $*" >>"$LOG"'
stub ip 'if [[ " $* " == *" addr "* ]]; then echo "2: eth0    inet 192.0.2.30/24 brd 192.0.2.255 scope global eth0"; else echo "${FAKE_ROUTE:-192.0.2.10 dev eth0 src 192.0.2.30 uid 0}"; fi'
stub ss 'printf "%b" "${FAKE_SS:-}"'
stub ufw 'if [[ "$1" == status ]]; then echo "Status: ${FAKE_UFW:-inactive}"; elif [[ "$1 $2" == "show added" ]]; then :; else echo "ufw $*" >>"$LOG"; fi'
stub iptables 'echo "iptables $*" >>"$LOG"; [[ "$1" != -C ]]'
stub systemctl 'echo "systemctl $*" >>"$LOG"'
# psql chạy qua runuser: trả lời theo câu lệnh cuối cùng.
stub runuser 'echo "runuser $*" >>"$LOG"; sql="${*: -1}"
case "$sql" in
  "show port") echo "${FAKE_PGPORT:-5432}" ;;
  "show unix_socket_directories") echo "/var/run/postgresql, /tmp" ;;
  "show server_version_num") [[ -z "${FAKE_PG_DOWN:-}" ]] || exit 2; echo "${FAKE_PGVER:-180004}" ;;
  "select 1") [[ -z "${FAKE_PEER_FAIL:-}" ]] || exit 2; echo 1 ;;
esac'
stub psql ':'
stub curl 'if [[ " $* " == *" -o "* ]]; then echo "curl-download $*" >>"$LOG"; out=""; while (($#)); do [[ "$1" != -o ]] || out="$2"; shift; done; echo archive >"$out"; else echo "${FAKE_METRICS:-pg_up 1}"; fi'
stub sha256sum 'cat >>"$LOG"; [[ -z "${FAKE_SHA_FAIL:-}" ]]'
stub tar 'dir=""; while (($#)); do [[ "$1" != -C ]] || dir="$2"; shift; done
mkdir -p "$dir/postgres_exporter-0.21.1.linux-amd64" "$dir/postgres_exporter-0.21.1.linux-arm64"
for a in amd64 arm64; do printf "#!/usr/bin/env bash\necho \"postgres_exporter, version 0.21.1\"\n" >"$dir/postgres_exporter-0.21.1.linux-$a/postgres_exporter"; done'
stub sleep ':'

fails=0
run() {
  LOG="$WORK/log"; : >"$LOG"; rm -rf "$WORK/units"; mkdir -p "$WORK/units"
  [[ -n "${KEEP_BIN:-}" ]] || rm -rf "${WORK:?}/opt"
  mkdir -p "$WORK/opt"
  OUT="$(env LOG="$LOG" TCG_UNIT_DIR="$WORK/units" TCG_BIN_DIR="$WORK/opt" PATH="$BIN:/usr/bin" "${ENVS[@]}" bash "$SCRIPT" "$@" 2>&1 </dev/null)"
  RC=$?
}
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; echo "$OUT" | sed 's/^/     | /'; sed 's/^/     log /' "$WORK/log"; fails=$((fails+1)); fi; }
untouched() { ! grep -qE '^(useradd|iptables|ufw|systemctl (enable|restart))|CREATE ROLE' "$WORK/log" && [[ ! -e "$WORK/opt/tcg-postgres-exporter" ]]; }

unit="$WORK/units/tcg-postgres-exporter.service"
fw="$WORK/units/tcg-postgres-exporter-firewall.service"

ENVS=(FAKE_UID=1000); run --monitor 192.0.2.10
check "khong phai root thi dung" '[[ $RC -ne 0 && "$OUT" == *"sudo"* ]] && untouched'

ENVS=(FAKE_UID=0); run
check "thieu IP may giam sat thi dung" '[[ $RC -ne 0 && "$OUT" == *"Thiếu IP"* ]] && untouched'

ENVS=("FAKE_ROUTE=local 192.0.2.30 dev lo src 192.0.2.30 uid 0"); run --monitor 192.0.2.30
check "IP may giam sat la chinh may nay thi dung" '[[ $RC -ne 0 && "$OUT" == *"chính là máy này"* ]] && untouched'

ENVS=(FAKE_PG_DOWN=1); run --monitor 192.0.2.10
check "PostgreSQL khong tra loi thi dung" '[[ $RC -ne 0 && "$OUT" == *"không hỏi được PostgreSQL"* ]] && untouched'

ENVS=(FAKE_PGVER=120010); run --monitor 192.0.2.10
check "PostgreSQL qua cu thi dung" '[[ $RC -ne 0 && "$OUT" == *"PostgreSQL 13"* ]] && untouched'

ENVS=("FAKE_SS=LISTEN 0 4096 0.0.0.0:9187 0.0.0.0:*\n"); run --monitor 192.0.2.10
check "cong 9187 bi chiem thi dung" '[[ $RC -ne 0 && "$OUT" == *"đang bị chiếm"* ]] && untouched'

ENVS=(FAKE_SHA_FAIL=1); run --monitor 192.0.2.10
check "sai ma kiem tra thi khong cai gi" '[[ $RC -ne 0 && "$OUT" == *"mã kiểm tra"* ]] && untouched'

ENVS=(FAKE_UFW=active); run --monitor 192.0.2.10 --name db-01
check "cai thanh cong" '[[ $RC -eq 0 ]]'
check "tai dung phien ban va kiem dung ma" 'grep -q "v0.21.1/postgres_exporter-0.21.1.linux-amd64.tar.gz" "$WORK/log" && grep -q "02f316da4e9e409749d6f3b25102d3561cb408023110f3653f6514548926ff0c" "$WORK/log"'
check "tao user he thong" 'grep -q "^useradd --system .*tcg_monitor" "$WORK/log"'
check "role chi co quyen giam sat" 'grep -q "CREATE ROLE tcg_monitor LOGIN CONNECTION LIMIT 5" "$WORK/log" && grep -q "IF NOT pg_has_role(.tcg_monitor., .pg_monitor., .member.) THEN GRANT pg_monitor TO tcg_monitor" "$WORK/log" && ! grep -qiE "SUPERUSER|PASSWORD" "$WORK/log"'
check "kiem dang nhap bang chinh user giam sat" 'grep -q "^runuser -u tcg_monitor .*select 1" "$WORK/log"'
check "exporter chi nghe IP cua may" 'grep -q -- "--web.listen-address=192.0.2.30:9187" "$unit"'
check "exporter chay bang user giam sat, qua socket" 'grep -q "^User=tcg_monitor" "$unit" && grep -q "DATA_SOURCE_NAME=user=tcg_monitor host=/var/run/postgresql port=5432 " "$unit"'
check "PG18: bat stat_checkpointer" 'grep -q -- "--collector.stat_checkpointer" "$unit"'
check "chan nguon khac" 'grep -qF -- "-d 192.0.2.30 --dport 9187 ! -i lo ! -s 192.0.2.10 -j DROP" "$fw"'
check "UFW bat: cho may giam sat" 'grep -q "^ufw allow from 192.0.2.10 to 192.0.2.30 port 9187 proto tcp comment tcg-postgres-exporter" "$WORK/log"'
check "chan cong truoc khi chay exporter" '[[ $(grep -n "^systemctl restart tcg-postgres-exporter-firewall" "$WORK/log" | cut -d: -f1) -lt $(grep -n "^systemctl restart tcg-postgres-exporter$" "$WORK/log" | cut -d: -f1) ]]'
check "in lenh dang ky postgres" '[[ "$OUT" == *"--kind postgres --target 192.0.2.30:9187"* && "$OUT" == *"host=db-01"* ]]'

KEEP_BIN=1
ENVS=(FAKE_USER=1 "FAKE_SS=LISTEN 0 4096 192.0.2.30:9187 0.0.0.0:* users:((\"tcg-postgres-ex\",pid=7,fd=3))\n"); run --monitor 192.0.2.10
check "chay lai: khong tai lai, khong tao lai user" '[[ $RC -eq 0 ]] && ! grep -q "^curl-download" "$WORK/log" && ! grep -q "^useradd" "$WORK/log"'
KEEP_BIN=""

ENVS=(FAKE_PGVER=160009); run --monitor 192.0.2.10
check "PG16: khong bat stat_checkpointer" '[[ $RC -eq 0 ]] && ! grep -q -- "--collector.stat_checkpointer" "$unit"'

ENVS=(FAKE_ARCH=aarch64); run --monitor 192.0.2.10
check "may arm64 tai dung goi" '[[ $RC -eq 0 ]] && grep -q "linux-arm64.tar.gz" "$WORK/log" && grep -q "a52fb28b0ae9975b75fb7eb55458941a5960ff05b16d9375816f9c7266c89828" "$WORK/log"'

ENVS=(FAKE_PEER_FAIL=1); run --monitor 192.0.2.10
check "khong dang nhap duoc thi khong mo exporter" '[[ $RC -ne 0 && "$OUT" == *"pg_hba.conf"* && ! -e "$unit" ]] && ! grep -q "^iptables" "$WORK/log"'

ENVS=("FAKE_METRICS=pg_up 0"); run --monitor 192.0.2.10
check "exporter khong ket noi duoc DB thi bao loi" '[[ $RC -ne 0 && "$OUT" == *"journalctl"* ]]'

echo "so test loi: $fails"
[[ $fails -eq 0 ]]
