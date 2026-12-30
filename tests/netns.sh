# shellcheck shell=bash disable=SC2034  # dùng chung cho các test thật
[[ "${CI:-}" == true && "$(id -u)" == 0 ]] || { echo "Chỉ chạy bằng root trong CI."; exit 2; }
HOST=10.99.0.1 MON=10.99.0.2 STR=10.99.0.3
fails=0

pass() { echo "ok   $1"; }
fail() { echo "FAIL $1"; fails=$((fails + 1)); }
expect() { local d="$1"; shift; if "$@"; then pass "$d"; else fail "$d"; fi; }
refute() { local d="$1"; shift; if "$@"; then fail "$d"; else pass "$d"; fi; }
quiet() { "$@" >/dev/null; }
# In tên số liệu có thật, để đối chiếu với truy vấn của dashboard.
metric_names() { sed -n 's/^\([a-zA-Z_:][a-zA-Z0-9_:]*\)[{ ].*/\1/p' | sort -u; }

# Hai network namespace: máy giám sát (mon) và máy lạ (str).
setup_netns() {
  ip link add br-t type bridge
  ip addr add "$HOST/24" dev br-t
  ip link set br-t up
  local pair ns addr
  for pair in "mon $MON" "str $STR"; do
    read -r ns addr <<<"$pair"
    ip netns add "$ns"
    ip link add "v-$ns" type veth peer name "e-$ns"
    ip link set "e-$ns" netns "$ns"
    ip link set "v-$ns" master br-t up
    ip netns exec "$ns" ip addr add "$addr/24" dev "e-$ns"
    ip netns exec "$ns" ip link set "e-$ns" up
    ip netns exec "$ns" ip link set lo up
  done
}
