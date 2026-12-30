#!/usr/bin/env bash
# shellcheck disable=SC2034  # các biến được đọc bên trong chuỗi eval của check
# Test add-agent.sh bang lenh gia (docker, ip, ss, ufw, iptables, systemctl, curl).
set -u
SCRIPT="$1"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
BIN="$WORK/bin"
mkdir -p "$BIN"

stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" >"$BIN/$1"; chmod +x "$BIN/$1"; }
stub id 'echo "${FAKE_UID:-0}"'
stub docker 'echo "docker $*" >>"$LOG"
case "$1" in
  pull) [[ -z "${FAKE_PULL_FAIL:-}" ]] ;;
  image) [[ -n "${FAKE_IMAGE:-}" ]] ;;
  inspect) [[ -n "${FAKE_CONTAINER:-}" ]] && echo "$FAKE_CONTAINER" ;;
esac'
stub ip 'if [[ " $* " == *" addr "* ]]; then echo "${FAKE_ADDR:-2: eth0    inet 192.0.2.20/24 brd 192.0.2.255 scope global eth0}"; else echo "${FAKE_ROUTE:-192.0.2.10 dev eth0 src 192.0.2.20 uid 0}"; fi'
stub ss 'printf "%b" "${FAKE_SS:-}"'
stub ufw 'if [[ "$1" == status ]]; then echo "Status: ${FAKE_UFW:-inactive}"; elif [[ "$1 $2" == "show added" ]]; then printf "%b" "${FAKE_UFW_ADDED:-}"; else echo "ufw $*" >>"$LOG"; fi'
stub iptables 'echo "iptables $*" >>"$LOG"; [[ "$1" != -C ]]'
stub systemctl 'echo "systemctl $*" >>"$LOG"; [[ "$1" != restart || -z "${FAKE_SYSTEMCTL_FAIL:-}" ]]'
stub curl 'echo "node_uname_info 1"'
stub sleep ':'

fails=0
run() {
  LOG="$WORK/log"; : >"$LOG"; [[ -n "${KEEP_UNITS:-}" ]] || rm -rf "$WORK/units"; mkdir -p "$WORK/units"
  OUT="$(env LOG="$LOG" TCG_UNIT_DIR="$WORK/units" PATH="$BIN:/usr/bin" "${ENVS[@]}" bash "$SCRIPT" "$@" 2>&1 </dev/null)"
  RC=$?
}
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; echo "$OUT" | sed 's/^/     | /'; sed 's/^/     log /' "$WORK/log"; fails=$((fails+1)); fi; }
started() { grep -q '^docker run ' "$WORK/log"; }

ENVS=(FAKE_UID=1000); run --monitor 192.0.2.10
check "khong phai root thi dung" '[[ $RC -ne 0 && "$OUT" == *"sudo"* ]] && ! started'

ENVS=(FAKE_UID=0); run
check "thieu IP may giam sat thi dung" '[[ $RC -ne 0 && "$OUT" == *"Thiếu IP"* ]] && ! started'

ENVS=(FAKE_UID=0); run --monitor 999.1.1.1
check "IP sai thi dung" '[[ $RC -ne 0 && "$OUT" == *"không hợp lệ"* ]] && ! started'

ENVS=(FAKE_UID=0); run --monitor '192.0.2.10;reboot'
check "IP co ky tu la thi dung" '[[ $RC -ne 0 && "$OUT" == *"không hợp lệ"* ]] && ! started'

ENVS=("FAKE_ROUTE=local 192.0.2.20 dev lo src 192.0.2.20 uid 0"); run --monitor 192.0.2.20
check "IP may giam sat la chinh may nay thi dung" '[[ $RC -ne 0 && "$OUT" == *"chính là máy này"* ]] && ! started'

ENVS=("FAKE_SS=LISTEN 0 4096 0.0.0.0:9100 0.0.0.0:*\n"); run --monitor 192.0.2.10
check "cong 9100 bi chiem tren moi dia chi thi dung" '[[ $RC -ne 0 && "$OUT" == *"đang bị chiếm"* ]] && ! started'

ENVS=("FAKE_SS=LISTEN 0 4096 127.0.0.1:9100 0.0.0.0:*\n"); run --monitor 192.0.2.10
check "exporter khac o 127.0.0.1 khong can tro" '[[ $RC -eq 0 ]] && started'

unit="$WORK/units/tcg-node-exporter-firewall.service"
rule='-d 192.0.2.20 --dport 9100 ! -i lo ! -s 192.0.2.10 -j DROP'

ENVS=(FAKE_UFW=active); run --monitor 192.0.2.10 --name app-01
check "UFW bat: them rule ufw co nhan" '[[ $RC -eq 0 ]] && grep -q "^ufw allow from 192.0.2.10 to 192.0.2.20 port 9100 proto tcp comment tcg-node-exporter" "$WORK/log"'
check "UFW bat: van chan nguon khac bang iptables" '[[ -f "$unit" ]] && grep -qF -- "$rule" "$unit"'
check "exporter chi nghe IP cua may" 'grep -q -- "--web.listen-address=192.0.2.20:9100" "$WORK/log"'
check "nhan dang ky: host, hostname, role, production" '[[ "$OUT" == *"--kind linux --target 192.0.2.20:9100"* && "$OUT" == *"environment=production"* && "$OUT" == *" host=app-01"* && "$OUT" == *"hostname=app-01"* && "$OUT" == *"role=application"* ]]'
check "phien ban image trung voi Central" 'grep -q "node-exporter:v1.13.1" "$WORK/log"'
check "khong khang dinh da kiem tu may giam sat" '[[ "$OUT" == *"Chưa kiểm tra được từ máy giám sát"* && "$OUT" == *"curl -s --max-time 5 http://192.0.2.20:9100/metrics"* ]]'

ENVS=(FAKE_UFW=inactive); run --monitor 192.0.2.10 --env dev --role db
check "--env va --role duoc dung" '[[ "$OUT" == *"environment=dev"* && "$OUT" == *"role=db"* ]]'
check "UFW tat: tao unit giu rule sau reboot" '[[ $RC -eq 0 && -f "$unit" ]] && grep -qF -- "$rule" "$unit" && grep -q "^ExecStop=" "$unit"'
check "unit chay truoc Docker" 'grep -q "^Before=docker.service" "$unit"'
check "UFW tat: khong them rule ufw" '! grep -q "^ufw " "$WORK/log"'
check "bat unit" 'grep -q "^systemctl enable tcg-node-exporter-firewall" "$WORK/log" && grep -q "^systemctl restart tcg-node-exporter-firewall" "$WORK/log"'
check "chan cong truoc khi chay exporter" '[[ $(grep -n "^systemctl restart" "$WORK/log" | cut -d: -f1) -lt $(grep -n "^docker run" "$WORK/log" | cut -d: -f1) ]]'

for bad in 0.0.0.0 127.0.0.1 192.0.2.99; do
  ENVS=(FAKE_UFW=inactive); run --monitor 192.0.2.10 --ip "$bad"
  check "--ip $bad bi tu choi" '[[ $RC -ne 0 && "$OUT" == *"IP của máy này"* ]] && ! started && [[ ! -e "$unit" ]] && ! grep -q "^docker rm" "$WORK/log"'
done

ENVS=("FAKE_UFW=active" "FAKE_UFW_ADDED=ufw allow 22/tcp\nufw allow from 192.0.2.5 to 192.0.2.20 port 9100 proto tcp comment 'tcg-node-exporter'\nufw allow from 192.0.2.7 to any port 9100 proto tcp\n"); run --monitor 192.0.2.10
check "go rule ufw cua lan cai truoc" 'grep -q "^ufw delete allow from 192.0.2.5 to 192.0.2.20 port 9100 proto tcp" "$WORK/log"'
check "khong go rule cua nguoi khac" '[[ $(grep -c "^ufw delete" "$WORK/log") -eq 1 ]]'

ENVS=(FAKE_PULL_FAIL=1); run --monitor 192.0.2.10
check "tai image loi thi giu exporter dang chay" '[[ $RC -ne 0 ]] && ! started && ! grep -q "^docker rm" "$WORK/log"'

ENVS=("FAKE_ADDR=5: ppp0    inet 192.0.2.20 peer 192.0.2.1/32 scope global ppp0"); run --monitor 192.0.2.10
check "chap nhan dia chi point-to-point (peer)" '[[ $RC -eq 0 ]] && started'

ENVS=(FAKE_IMAGE=1 FAKE_PULL_FAIL=1); run --monitor 192.0.2.10
check "image co san thi khong can tai lai" '[[ $RC -eq 0 ]] && started && ! grep -q "^docker pull" "$WORK/log"'

own="true --web.listen-address=192.0.2.20:9100 --path.rootfs=/host"
ENVS=("FAKE_CONTAINER=$own" "FAKE_SS=LISTEN 0 4096 192.0.2.20:9100 0.0.0.0:*\n"); run --monitor 192.0.2.10
check "chay lai: cong do chinh exporter giu" '[[ $RC -eq 0 ]] && started'

ENVS=("FAKE_CONTAINER=true --web.listen-address=192.0.2.21:9100" "FAKE_SS=LISTEN 0 4096 0.0.0.0:9100 0.0.0.0:*\n"); run --monitor 192.0.2.10
check "exporter cu o dia chi khac, cong moi bi chiem: khong doi gi" '[[ $RC -ne 0 && "$OUT" == *"đang bị chiếm"* ]] && ! started && ! grep -qE "^(docker rm|iptables -I|ufw)" "$WORK/log"'

ENVS=(FAKE_SYSTEMCTL_FAIL=1); run --monitor 192.0.2.10
check "tuong lua loi thi giu exporter dang chay" '[[ $RC -ne 0 ]] && ! started && ! grep -q "^docker rm" "$WORK/log"'

ENVS=(FAKE_UFW=inactive); run --monitor 192.0.2.10
check "khong ho cong trong luc thay rule" '[[ $RC -eq 0 ]] && [[ $(grep -n "^iptables -I .*tcg-node-exporter-tmp" "$WORK/log" | head -1 | cut -d: -f1) -lt $(grep -n "^systemctl stop" "$WORK/log" | cut -d: -f1) ]] && [[ $(grep -n "^iptables -D .*tcg-node-exporter-tmp" "$WORK/log" | cut -d: -f1) -gt $(grep -n "^systemctl restart" "$WORK/log" | cut -d: -f1) ]]'

# --docker: cAdvisor
stub curl 'echo "node_uname_info 1"; echo "container_memory_working_set_bytes{id=\"/docker/a\",name=\"web\"} 1"'

ENVS=(FAKE_UFW=inactive); run --monitor 192.0.2.10
check "khong co --docker thi khong cai cadvisor" '[[ $RC -eq 0 ]] && ! grep -q cadvisor "$WORK/log" && [[ ! -e "$WORK/units/tcg-cadvisor-firewall.service" ]]'

ENVS=(FAKE_UFW=active); run --monitor 192.0.2.10 --name app-01 --docker
cunit="$WORK/units/tcg-cadvisor-firewall.service"
check "--docker: chay cadvisor chi nghe IP cua may" '[[ $RC -eq 0 ]] && grep -q "^docker run .*--name tcg-cadvisor .*--network host .*ghcr.io/google/cadvisor:v0.62.0 --listen_ip=192.0.2.20 --port=9338" "$WORK/log"'
check "--docker: tat healthcheck cua image vi no hoi cong 8080" 'grep -q "^docker run .*--name tcg-cadvisor .*--no-healthcheck" "$WORK/log"'
check "--docker: van cai node exporter" 'grep -q "^docker run .*--name tcg-node-exporter" "$WORK/log"'
check "--docker: chan nguon khac o cong 9338" '[[ -f "$cunit" ]] && grep -qF -- "-d 192.0.2.20 --dport 9338 ! -i lo ! -s 192.0.2.10 -j DROP" "$cunit"'
check "--docker: rule ufw cho cong 9338" 'grep -q "^ufw allow from 192.0.2.10 to 192.0.2.20 port 9338 proto tcp comment tcg-cadvisor" "$WORK/log"'
check "--docker: chan cong truoc khi chay cadvisor" '[[ $(grep -n "^systemctl restart tcg-cadvisor" "$WORK/log" | cut -d: -f1) -lt $(grep -n "^docker run .*tcg-cadvisor" "$WORK/log" | cut -d: -f1) ]]'
check "--docker: in lenh dang ky docker" '[[ "$OUT" == *"--kind docker --target 192.0.2.20:9338"* ]]'

ENVS=("FAKE_SS=LISTEN 0 4096 0.0.0.0:9338 0.0.0.0:*\n"); run --monitor 192.0.2.10 --docker
check "--docker: cong 9338 bi chiem thi khong doi gi" '[[ $RC -ne 0 && "$OUT" == *"9338"*"đang bị chiếm"* ]] && ! started && ! grep -qE "^(docker rm|iptables -I|ufw)" "$WORK/log"'

KEEP_UNITS=1
: >"$WORK/units/tcg-cadvisor-firewall.service"
ENVS=(FAKE_UFW=inactive); run --monitor 192.0.2.11
check "chay lai khong co --docker van cap nhat cadvisor da cai" '[[ $RC -eq 0 ]] && grep -q "^docker run .*--name tcg-cadvisor" "$WORK/log" && grep -qF -- "! -s 192.0.2.11 -j DROP" "$WORK/units/tcg-cadvisor-firewall.service"'
KEEP_UNITS=""

stub curl 'echo "node_uname_info 1"'
ENVS=(FAKE_UFW=inactive); run --monitor 192.0.2.10 --docker
check "--docker: cadvisor khong thay container thi bao loi" '[[ $RC -ne 0 && "$OUT" == *"không đọc được container"* ]]'

echo "so test loi: $fails"
[[ $fails -eq 0 ]]
