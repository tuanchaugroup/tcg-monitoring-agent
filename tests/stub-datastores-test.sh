#!/usr/bin/env bash
# shellcheck disable=SC2034,SC2016  # biến và chuỗi được đọc trong eval của check và trong lệnh giả
# Test add-datastores.sh bang lenh gia (docker, ip, ss, iptables, systemctl, curl, runuser).
set -u
SCRIPT="$1"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK:?}"' EXIT
BIN="$WORK/bin"
mkdir -p "$BIN"

stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" >"$BIN/$1"; chmod +x "$BIN/$1"; }
stub id 'echo 0'
stub docker 'echo "docker $*" >>"$LOG"
last="${!#}"
case "$1" in
  info) ;;
  image) ;;
  ps) if [[ " $* " == *" -a "* ]]; then printf "%b" "${FAKE_ALL:-}"; else printf "%b" "${FAKE_PS:-}" | cut -f1; fi ;;
  network)
    if [[ "$*" == *Internal* ]]; then if [[ "$last" == int* ]]; then echo true; else echo false; fi
    elif [[ "$2" == inspect ]]; then [[ -n "${FAKE_CENTRAL:-}" ]]
    fi ;;
  inspect)
    case "$*" in
      *Config.Image*) printf "%b" "${FAKE_PS:-}" | awk -F"\t" -v n="$last" "\$1 == n {print \$2}" ;;
      *IPAddress*) echo 172.30.0.9 ;;
      *PortBindings*) [[ "$last" == "tcg-exp-old-db" ]] && echo 9188 ;;
      *Config.Cmd*) printf "%b" "${FAKE_CMD:-redis-server\n}" ;;
      *) printf "%b\n" "${FAKE_NET:-appnet}" ;;
    esac ;;
  exec)
    case "$*" in
      *"printenv POSTGRES_USER"*) echo admin ;;
      *"printenv REDIS_PASSWORD"*) [[ -n "${FAKE_REDIS_PASSWORD:-}" ]] && echo "$FAKE_REDIS_PASSWORD" ;;
      *server_version_num*) echo "${FAKE_PG:-180004}" ;;
      *" ping"*) echo "${FAKE_PING:-PONG}" ;;
      *" -i "*) cat >>"$SQL"; [[ -z "${FAKE_ADMIN_FAIL:-}" ]] ;;
      *) ;;
    esac ;;
esac'
stub ip 'echo "${FAKE_ROUTE:-192.0.2.10 dev eth0 src 192.0.2.20 uid 0}"'
stub ss 'printf "%b" "${FAKE_SS:-}"'
stub iptables 'echo "iptables $*" >>"$LOG"
if [[ "$1 $2" == "-S FORWARD" ]]; then [[ -n "${FAKE_NO_DOCKER_USER:-}" ]] || echo "-A FORWARD -j DOCKER-USER"; else [[ "$1" != -C ]]; fi'
stub systemctl 'echo "systemctl $*" >>"$LOG"'
stub curl 'echo "curl $*" >>"$LOG"; [[ -z "${FAKE_PUBLISH_FAIL:-}" || "$*" != *192.0.2.20:* ]] || exit 7
printf "pg_up 1\nmysql_up 1\nredis_up %s\nrabbitmq_identity_info{} 1\n" "${FAKE_REDIS_UP:-1}"'
stub sleep ':'
stub runuser 'echo "runuser $*" >>"$LOG"'

fails=0
run() {
  LOG="$WORK/log" SQL="$WORK/sql"
  : >"$LOG"
  : >"$SQL"
  [[ -n "${KEEP:-}" ]] || rm -rf "${WORK:?}/state" "${WORK:?}/units"
  mkdir -p "$WORK/units"
  OUT="$(env LOG="$LOG" SQL="$SQL" TCG_STATE_DIR="$WORK/state" TCG_UNIT_DIR="$WORK/units" PATH="$BIN:/usr/bin" \
    "${ENVS[@]}" bash "$SCRIPT" "$@" 2>&1 </dev/null)"
  RC=$?
}
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; echo "$OUT" | sed 's/^/     | /'; sed 's/^/     log /' "$WORK/log"; fails=$((fails+1)); fi; }
created() { grep "^docker create --name $1 " "$WORK/log"; }
unit="$WORK/units/tcg-datastores-firewall.service"

ALL='app_pg\tpostgres:18.7-trixie\nerp-db-1\tmariadb:11.8\njms_redis\tredis:8.10.3-trixie\nmq\trabbitmq:3\nweb\tnginx:1.30\nkind\tkindest/node:v1.32.2\n'

ENVS=("FAKE_PS=$ALL" FAKE_REDIS_PASSWORD=s3cret); run --monitor 192.0.2.10 --name app-01 --env dev
check "tim dung 4 loai, bo qua container khac" '[[ $RC -eq 0 && "$OUT" == *"4 database/cache"* ]] && ! grep -q "tcg-exp-web\|tcg-exp-kind" "$WORK/log"'
check "moi loai mot cong rieng tren IP cua may" 'created tcg-exp-app-pg | grep -q -- "-p 192.0.2.20:9187:9187" && created tcg-exp-erp-db-1 | grep -q -- "-p 192.0.2.20:9104:9104" && created tcg-exp-jms-redis | grep -q -- "-p 192.0.2.20:9121:9121" && created tcg-exp-mq | grep -q -- "-p 192.0.2.20:15692:15692"'
check "exporter vao cung mang voi database" 'created tcg-exp-app-pg | grep -q -- "--network appnet"'
check "chi may giam sat doc duoc cong" 'grep -qF -- "--ctorigdstport 9121 ! -s 192.0.2.10 -j DROP" "$unit" && grep -q "^iptables -I DOCKER-USER .*--ctorigdstport 9187 " "$WORK/log"'
check "rule chi chan chieu di, khong chan goi tra loi" 'grep -q "^iptables -I DOCKER-USER .*--ctdir ORIGINAL .*--ctorigdstport 9187 " "$WORK/log" && ! grep "ctorigdstport" "$unit" | grep -qv -- "--ctdir ORIGINAL"'
check "rule co truoc khi Docker chay sau khi khoi dong lai" 'grep -q "^Before=docker.service" "$unit" && grep -q "iptables -N DOCKER-USER" "$unit"'
check "khoi dong lai nhieu lan lien tiep khong bi systemd chan" 'grep -q "^StartLimitIntervalSec=0" "$unit"'
check "luu rule truoc khi exporter chay" '(( $(grep -n "^systemctl restart tcg-datastores-firewall" "$WORK/log" | head -n1 | cut -d: -f1) < $(grep -n "^docker start tcg-exp-app-pg" "$WORK/log" | cut -d: -f1) ))'
check "kiem tra ca cong da mo tren IP cua may" 'grep -q "^curl .*http://192.0.2.20:9187/metrics" "$WORK/log"'
check "redis exporter khong cho goi /scrape toi dia chi khac" 'grep -q "^REDIS_EXPORTER_DISABLE_SCRAPE_ENDPOINT=true" "$WORK/state/tcg-exp-jms-redis.env"'
check "postgres khong ghi mat khau vao log" 'grep -q "log_min_duration_statement" "$WORK/sql" && grep -q "log_min_duration_sample" "$WORK/sql" && grep -q "log_transaction_sample_rate" "$WORK/sql"'
check "mysql khong ghi tai khoan vao binlog va log truy van" '[[ $(grep -c "SET SESSION sql_log_bin=0" "$WORK/sql") -ge 2 ]] && grep -q "sql_log_off=1" "$WORK/sql"'
check "postgres exporter dung tham so moi" 'created tcg-exp-app-pg | grep -qF -- "--datasource.uri=app_pg:5432/postgres?sslmode=disable --config.file= " && ! grep -q DATA_SOURCE_URI "$WORK/state/tcg-exp-app-pg.env"'
check "tai khoan postgres chi co pg_monitor" 'grep -q "GRANT pg_monitor TO tcg_monitor" "$WORK/sql" && ! grep -qi "superuser" "$WORK/sql" && grep -q "log_statement" "$WORK/sql"'
check "tai khoan mysql khong doc duoc du lieu ung dung" 'grep -q "GRANT SELECT ON performance_schema" "$WORK/sql" && ! grep -q "SELECT[^;]* ON \*\.\*" "$WORK/sql"'
check "mat khau khong nam tren dong lenh" '! grep -q "s3cret\|$(cat "$WORK/state/tcg-exp-app-pg.secret")" "$WORK/log"'
check "in lenh dang ky co ten dich vu" 'grep -qF -- "--kind redis --target 192.0.2.20:9121 --label environment=dev --label site=HO --label host=app-01 --label hostname=app-01 --label service=jms_redis" <<<"$OUT"'
check "postgres tu 17 bat stat_checkpointer" 'created tcg-exp-app-pg | grep -q stat_checkpointer'

first="$(cat "$WORK/state/tcg-exp-app-pg.secret")"
KEEP=1
ENVS=("FAKE_PS=app_pg\tpostgres:18\n" "FAKE_ALL=tcg-exp-old-db\n"); run --monitor 192.0.2.11
check "chay lai: giu mat khau cu" '[[ "$(cat "$WORK/state/tcg-exp-app-pg.secret")" == "$first" ]]'
check "exporter cua database dang tat van bi chan" 'grep -qF -- "--ctorigdstport 9188 ! -s 192.0.2.11 -j DROP" "$unit"'
check "doi may giam sat thi go rule cu" 'grep -q "^iptables -D DOCKER-USER .*! -s 192.0.2.10 " "$WORK/log" && ! grep -qF "192.0.2.10" "$unit"'
KEEP=""

ENVS=("FAKE_PS=app_pg\tpostgres:16\n" FAKE_PG=160010); run --monitor 192.0.2.10
check "postgres 16 chua co stat_checkpointer" 'created tcg-exp-app-pg | grep -q database_wraparound && ! created tcg-exp-app-pg | grep -q stat_checkpointer'

ENVS=("FAKE_PS=c\tredis:8\n" "FAKE_CMD=redis-server\n--requirepass\nfromcmd\n"); run --monitor 192.0.2.10
check "mat khau redis lay duoc tu --requirepass" '[[ $RC -eq 0 ]] && grep -q "REDIS_PASSWORD=fromcmd" "$WORK/state/tcg-exp-c.env"'

ENVS=("FAKE_PS=c\tredis:8\napp_pg\tpostgres:18\n" "FAKE_PING=NOAUTH Authentication required."); run --monitor 192.0.2.10
check "mot database loi khong chan database khac" '[[ $RC -ne 0 && "$OUT" == *"1 database/cache"* && "$OUT" == *"c: không đăng nhập được"* ]] && ! created tcg-exp-c'

ENVS=("FAKE_PS=db\tmysql:8\n" FAKE_ADMIN_FAIL=1); run --monitor 192.0.2.10
check "khong tao duoc tai khoan thi noi ro, khong chay exporter" '[[ $RC -ne 0 && "$OUT" == *"mật khẩu root"* ]] && ! created tcg-exp-db'

ENVS=("FAKE_PS=c\tredis:8\n" FAKE_REDIS_UP=0); run --monitor 192.0.2.10
check "exporter khong doc duoc thi khong in lenh dang ky" '[[ $RC -ne 0 && "$OUT" != *"add-target.py --kind"* ]]'

mkdir -p "$WORK/central/scripts"
: >"$WORK/central/scripts/add-target.py"
ENVS=("FAKE_PS=app_pg\tpostgres:18\n" FAKE_CENTRAL=1); run --register "$WORK/central"
check "may Central: khong mo cong, noi vao mang Central" '[[ $RC -eq 0 ]] && ! created tcg-exp-app-pg | grep -q -- " -p " && grep -q "^docker network connect tcg-monitoring-network tcg-exp-app-pg" "$WORK/log" && ! grep -q "^iptables" "$WORK/log"'
check "may Central: tu dang ky dich theo ten container" 'grep -q "^runuser .*add-target.py --kind postgres --target tcg-exp-app-pg:9187 " "$WORK/log"'

ENVS=("FAKE_PS=app_pg\tpostgres:18\n"); run
check "may khac ma thieu --monitor thi dung" '[[ $RC -ne 0 && "$OUT" == *"--monitor"* ]] && ! created tcg-exp-app-pg'
ENVS=("FAKE_PS=web\tnginx:1.30\n"); run --monitor 192.0.2.10
check "khong co database thi bao va thoat em" '[[ $RC -eq 0 && "$OUT" == *"Không thấy container"* ]] && [[ ! -e "$unit" ]]'

ENVS=("FAKE_PS=app_pg\tpostgres:18\n" "FAKE_NET=intnet\nappnet"); run --monitor 192.0.2.10
check "bo qua mang internal vi khong mo duoc cong" '[[ $RC -eq 0 ]] && created tcg-exp-app-pg | grep -q -- "--network appnet"'
ENVS=("FAKE_PS=app_pg\tpostgres:18\n" FAKE_NET=intnet); run --monitor 192.0.2.10
check "chi co mang internal thi bao ro" '[[ $RC -ne 0 && "$OUT" == *"internal"* ]] && ! created tcg-exp-app-pg'
ENVS=("FAKE_PS=app_pg\tpostgres:18\n" FAKE_PUBLISH_FAIL=1); run --monitor 192.0.2.10
check "cong khong mo duoc thi khong bao thanh cong" '[[ $RC -ne 0 && "$OUT" != *"add-target.py --kind"* ]]'
ENVS=("FAKE_PS=app_pg\tpostgres:18\n" FAKE_NO_DOCKER_USER=1); run --monitor 192.0.2.10
check "khong chan duoc cong thi khong mo" '[[ $RC -ne 0 && "$OUT" == *"DOCKER-USER"* ]] && ! created tcg-exp-app-pg'
ENVS=("FAKE_PS=a_b\tredis:8\na-b\tredis:8\n"); run --monitor 192.0.2.10
check "hai ten trung exporter thi khong ghi de" '[[ $RC -ne 0 && "$OUT" == *"trùng"* && $(grep -c "^docker create --name tcg-exp-a-b " "$WORK/log") -eq 1 ]]'

echo "so test loi: $fails"
[[ $fails -eq 0 ]]
