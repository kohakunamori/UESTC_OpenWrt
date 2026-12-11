#!/bin/sh

REPO_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
PKG_ROOT="$REPO_ROOT/packages/luci-app-uestc-authclient/root"

TEST_TMP=$(mktemp -d 2>/dev/null || mktemp -d -t uestc-mon-test)
cleanup() {
    rm -rf "$TEST_TMP"
}
trap cleanup EXIT HUP INT TERM

TEST_BIN="$TEST_TMP/bin"
TEST_STATE="$TEST_TMP/state"
TEST_SYS_NET="$TEST_TMP/sys_net"
mkdir -p "$TEST_BIN" "$TEST_STATE" "$TEST_SYS_NET/eth1"

cat <<'EOF' > "$TEST_BIN/uci"
#!/bin/sh
if [ "$1" = "get" ] && [ "$2" = "luci.main.lang" ]; then
    printf "en\n"
    exit 0
fi
exit 1
EOF

cat <<'EOF' > "$TEST_BIN/ubus"
#!/bin/sh
if [ "$1" = "call" ] && [ "$2" = "network.interface" ] && [ "$3" = "dump" ]; then
    cat <<'JSON'
{
  "interface": [
    {"interface": "loopback", "proto": "static", "device": "lo", "l3_device": "lo"},
    {"interface": "lan", "proto": "static", "device": "br-lan", "l3_device": "br-lan"},
    {"interface": "wan_static", "proto": "static", "device": "eth1", "l3_device": "eth1"},
    {"interface": "wan", "proto": "dhcp", "device": "eth1", "l3_device": "eth1"},
    {"interface": "wan6", "proto": "dhcpv6", "device": "eth1", "l3_device": "eth1"}
  ]
}
JSON
    exit 0
fi
exit 1
EOF

# Install a POSIX jsonfilter fallback only when the host has no real jsonfilter
# (on OpenWrt routers, the real /usr/bin/jsonfilter is exercised directly).
if ! command -v jsonfilter >/dev/null 2>&1; then
    cat <<'EOF' > "$TEST_BIN/jsonfilter"
#!/bin/sh
expr=""
while [ $# -gt 0 ]; do
    case "$1" in
        -e) expr="$2"; shift 2 ;;
        *) shift ;;
    esac
done
cat >/dev/null
case "$expr" in
    *"@.interface="*)
        printf "eth1\n"
        ;;
    *"@.proto=\"dhcp\""*)
        printf "wan\nwan6\n"
        ;;
esac
EOF
    chmod +x "$TEST_BIN/jsonfilter"
fi

cat <<'EOF' > "$TEST_BIN/ip"
#!/bin/sh
state_dir="$TEST_STATE"
case "$*" in
    "-o -4 addr show dev "*)
        [ -s "$state_dir/ip_addr_line" ] && cat "$state_dir/ip_addr_line"
        exit 0
        ;;
    "-4 route show dev "*|"-4 route show")
        [ -s "$state_dir/ip_route_line" ] && cat "$state_dir/ip_route_line"
        exit 0
        ;;
    "-4 neigh show dev "*)
        [ -s "$state_dir/ip_neigh_line" ] && cat "$state_dir/ip_neigh_line"
        exit 0
        ;;
esac
exit 0
EOF

cat <<'EOF' > "$TEST_BIN/ping"
#!/bin/sh
echo "ping $*" >> "$TEST_STATE/ping_calls"
if [ -f "$TEST_STATE/ping_populates_neigh" ] && [ -s "$TEST_STATE/ping_populates_neigh" ]; then
    cp "$TEST_STATE/ping_populates_neigh" "$TEST_STATE/ip_neigh_line"
fi
[ "$(cat "$TEST_STATE/ping_ok" 2>/dev/null)" = "1" ] && exit 0
exit 1
EOF

cat <<'EOF' > "$TEST_BIN/uclient-fetch"
#!/bin/sh
[ "$(cat "$TEST_STATE/https_ok" 2>/dev/null)" = "1" ] && exit 0
exit 1
EOF

cat <<'EOF' > "$TEST_BIN/ifdown"
#!/bin/sh
echo "ifdown $1" >> "$TEST_STATE/ifctl_calls"
exit 0
EOF

cat <<'EOF' > "$TEST_BIN/ifup"
#!/bin/sh
echo "ifup $1" >> "$TEST_STATE/ifctl_calls"
if [ "$1" = "wan" ] && [ "$(cat "$TEST_STATE/ifup_restores_wan" 2>/dev/null)" = "1" ]; then
    printf "3: eth1    inet 100.67.211.169/16 brd 100.67.255.255 scope global eth1\n" > "$TEST_STATE/ip_addr_line"
    printf "default via 100.67.0.1 proto static src 100.67.211.169 \n" > "$TEST_STATE/ip_route_line"
    if [ "$(cat "$TEST_STATE/ifup_keeps_stale_neigh" 2>/dev/null)" != "1" ]; then
        printf "100.67.0.1 lladdr a4:dc:be:ef:e9:f9 REACHABLE \n" > "$TEST_STATE/ip_neigh_line"
    fi
fi
exit 0
EOF

cat <<'EOF' > "$TEST_TMP/stub_auth.sh"
#!/bin/sh
echo "auth $*" >> "$TEST_STATE/auth_calls"
if [ "$(cat "$TEST_STATE/auth_succeeds_after_recovery" 2>/dev/null)" = "1" ] && \
   grep -q '^ifup wan$' "$TEST_STATE/ifctl_calls" 2>/dev/null; then
    printf "1" > "$TEST_STATE/ping_ok"
    printf "1" > "$TEST_STATE/https_ok"
    printf "Successfully logged in\n"
    exit 0
fi
printf 'time="2026-12-11T09:00:00Z" level=panic msg="Cannot initialize login portal"\n'
exit 3
EOF

chmod +x "$TEST_BIN/uci" "$TEST_BIN/ubus" "$TEST_BIN/ip" "$TEST_BIN/ping" \
    "$TEST_BIN/uclient-fetch" "$TEST_BIN/ifdown" "$TEST_BIN/ifup" "$TEST_TMP/stub_auth.sh"

export PATH="$TEST_BIN:$PATH"
export TEST_STATE

# Verify PATH interception before sourcing monitor script
[ "$(command -v ifdown)" = "$TEST_BIN/ifdown" ] || { echo "FAIL: ifdown not stubbed"; exit 1; }
[ "$(command -v ifup)" = "$TEST_BIN/ifup" ] || { echo "FAIL: ifup not stubbed"; exit 1; }
[ "$(command -v ip)" = "$TEST_BIN/ip" ] || { echo "FAIL: ip not stubbed"; exit 1; }

export UESTC_AUTHCLIENT_LIB_DIR="$PKG_ROOT/usr/lib/uestc_authclient"
export UESTC_AUTHCLIENT_SYS_NET_DIR="$TEST_SYS_NET"
export UESTC_AUTHCLIENT_WAN_DOWN_SLEEP=0
export UESTC_AUTHCLIENT_WAN_SETTLE_SLEEP=0
export UESTC_AUTHCLIENT_MONITOR_SOURCE_ONLY=1

. "$PKG_ROOT/usr/bin/uestc_authclient_monitor.sh" ""

PASS_COUNT=0
FAIL_COUNT=0

fail() {
    echo "FAIL: $1"
    FAIL_COUNT=$((FAIL_COUNT + 1))
}

pass() {
    echo "PASS: $1"
    PASS_COUNT=$((PASS_COUNT + 1))
}

assert_eq() {
    if [ "$1" != "$2" ]; then
        fail "$3 (expected [$2], got [$1])"
        return 1
    fi
    return 0
}

reset_case() {
    local case_name="$1"
    rm -rf "$TEST_STATE" "$TEST_TMP/logs"
    mkdir -p "$TEST_STATE" "$TEST_TMP/logs/$case_name/logs"

    SESSION_ID="$case_name"
    LOG_BASE_DIR="$TEST_TMP/logs"
    set_log_domain "$case_name"

    AUTH_TYPE="ct"
    INTERFACE="eth1"
    AUTH_PARAMS="-t ct -i eth1 -s http://connectivitycheck.gstatic.com/generate_204 -u test -p secret -w 5"
    AUTH_SCRIPT="$TEST_TMP/stub_auth.sh"
    LAST_LOGIN_FILE="$TEST_STATE/last_login"
    NETWORK_STATUS_FILE="$TEST_STATE/network_status"

    HEARTBEAT_HOSTS="223.5.5.5 119.29.29.29"
    HTTPS_PROBE_URLS="https://www.baidu.com/robots.txt"
    HTTPS_PROBE_TIMEOUT=1
    MAX_WAIT=5
    MAX_FAILURES=3
    ORIGINAL_CHECK_INTERVAL=30
    CURRENT_CHECK_INTERVAL=10
    MAX_BACKOFF_INTERVAL=1800
    failure_count=2
    network_down=0
    in_backoff_mode=0
    interface_is_down=0
    interface_is_down_reason=""
    https_fallback_notice_flag=0

    WAN_RECOVERY_ENABLED=1
    WAN_RECOVERY_COOLDOWN=900
    WAN_RECOVERY_WAIT=3
    last_wan_recovery_time=0
    wan_stale_reason=""
    wan_stale_gateway=""

    printf "1\n" > "$TEST_SYS_NET/eth1/carrier"
    printf "0" > "$TEST_STATE/ping_ok"
    printf "0" > "$TEST_STATE/https_ok"
    printf "0" > "$TEST_STATE/ifup_restores_wan"
    printf "0" > "$TEST_STATE/ifup_keeps_stale_neigh"
    printf "0" > "$TEST_STATE/auth_succeeds_after_recovery"
    printf "3: eth1    inet 100.67.106.95/16 brd 100.67.255.255 scope global eth1\n" > "$TEST_STATE/ip_addr_line"
    printf "default via 100.67.0.1 proto static src 100.67.106.95 \n" > "$TEST_STATE/ip_route_line"
    printf "100.67.0.1 lladdr a4:dc:be:ef:e9:f9 REACHABLE \n" > "$TEST_STATE/ip_neigh_line"
    : > "$TEST_STATE/ifctl_calls"
    : > "$TEST_STATE/auth_calls"
    : > "$TEST_STATE/ping_calls"
}

line_count() {
    if [ -f "$1" ]; then
        wc -l < "$1" | tr -d ' '
    else
        printf "0\n"
    fi
}

# Test 1: Portal outage with REACHABLE gateway ARP must NOT bounce WAN
reset_case "t1_reachable_arp_no_bounce"
check_network_connectivity 0
if assert_eq "$in_backoff_mode" "1" "t1 in_backoff_mode" && \
   assert_eq "$CURRENT_CHECK_INTERVAL" "30" "t1 check interval" && \
   assert_eq "$(line_count "$TEST_STATE/auth_calls")" "1" "t1 auth call count" && \
   assert_eq "$(line_count "$TEST_STATE/ifctl_calls")" "0" "t1 zero ifdown/ifup calls"; then
    pass "Test 1: portal outage with REACHABLE ARP skips WAN rebuild"
fi

# Test 2: Physical link down (carrier=0) with FAILED ARP must NOT bounce WAN
reset_case "t2_carrier_down_no_bounce"
printf "0\n" > "$TEST_SYS_NET/eth1/carrier"
printf "100.67.0.1 lladdr a4:dc:be:ef:e9:f9 FAILED \n" > "$TEST_STATE/ip_neigh_line"
check_network_connectivity 0
if assert_eq "$in_backoff_mode" "1" "t2 in_backoff_mode" && \
   assert_eq "$(line_count "$TEST_STATE/auth_calls")" "1" "t2 auth call count" && \
   assert_eq "$(line_count "$TEST_STATE/ifctl_calls")" "0" "t2 zero ifdown/ifup calls"; then
    pass "Test 2: carrier=0 skips WAN rebuild"
fi

# Test 3: Stale BRAS session (carrier=1, gateway ARP INCOMPLETE) recovers and resets backoff
reset_case "t3_incomplete_arp_recovers"
in_backoff_mode=1
failure_count=3
CURRENT_CHECK_INTERVAL=1800
printf "100.67.0.1 INCOMPLETE \n" > "$TEST_STATE/ip_neigh_line"
printf "1" > "$TEST_STATE/ifup_restores_wan"
printf "1" > "$TEST_STATE/auth_succeeds_after_recovery"
check_network_connectivity 0
expected_ifctl=$(printf "ifdown wan\nifdown wan6\nifup wan\nifup wan6")
actual_ifctl=$(cat "$TEST_STATE/ifctl_calls")
if assert_eq "$actual_ifctl" "$expected_ifctl" "t3 ifctl sequence" && \
   assert_eq "$(line_count "$TEST_STATE/auth_calls")" "2" "t3 auth retried after recovery" && \
   assert_eq "$in_backoff_mode" "0" "t3 backoff reset" && \
   assert_eq "$failure_count" "0" "t3 failure_count reset" && \
   assert_eq "$CURRENT_CHECK_INTERVAL" "30" "t3 interval reset" && \
   assert_eq "$(cat "$NETWORK_STATUS_FILE")" "1" "t3 network_status=1"; then
    if grep -q "restarting logical interfaces (wan wan6)" "$LOG_FILE" && \
       grep -q "re-acquired IP 100.67.211.169" "$LOG_FILE"; then
        pass "Test 3: INCOMPLETE ARP triggers wan/wan6 rebuild, re-auths, and resets backoff"
    else
        fail "Test 3: missing expected recovery log lines"
    fi
fi

# Test 4: Stale BRAS session (carrier=1, gateway ARP FAILED) triggers recovery
reset_case "t4_failed_arp_recovers"
printf "100.67.0.1 lladdr a4:dc:be:ef:e9:f9 FAILED \n" > "$TEST_STATE/ip_neigh_line"
printf "1" > "$TEST_STATE/ifup_restores_wan"
printf "1" > "$TEST_STATE/auth_succeeds_after_recovery"
check_network_connectivity 0
actual_ifctl=$(cat "$TEST_STATE/ifctl_calls")
if assert_eq "$actual_ifctl" "$expected_ifctl" "t4 ifctl sequence" && \
   assert_eq "$in_backoff_mode" "0" "t4 backoff reset" && \
   assert_eq "$(cat "$NETWORK_STATUS_FILE")" "1" "t4 network_status=1"; then
    pass "Test 4: FAILED ARP triggers wan/wan6 rebuild and recovers"
fi

# Test 5: Missing IPv4 address triggers recovery (missing-ipv4)
reset_case "t5_missing_ipv4_recovers"
: > "$TEST_STATE/ip_addr_line"
: > "$TEST_STATE/ip_route_line"
: > "$TEST_STATE/ip_neigh_line"
printf "1" > "$TEST_STATE/ifup_restores_wan"
printf "1" > "$TEST_STATE/auth_succeeds_after_recovery"
check_network_connectivity 0
actual_ifctl=$(cat "$TEST_STATE/ifctl_calls")
if assert_eq "$actual_ifctl" "$expected_ifctl" "t5 ifctl sequence" && \
   assert_eq "$(cat "$NETWORK_STATUS_FILE")" "1" "t5 network_status=1" && \
   grep -q "reason: missing-ipv4" "$LOG_FILE"; then
    pass "Test 5: missing IPv4 triggers wan/wan6 rebuild"
fi

# Test 6: Missing default route triggers recovery (missing-default-route)
reset_case "t6_missing_route_recovers"
: > "$TEST_STATE/ip_route_line"
: > "$TEST_STATE/ip_neigh_line"
printf "1" > "$TEST_STATE/ifup_restores_wan"
printf "1" > "$TEST_STATE/auth_succeeds_after_recovery"
check_network_connectivity 0
actual_ifctl=$(cat "$TEST_STATE/ifctl_calls")
if assert_eq "$actual_ifctl" "$expected_ifctl" "t6 ifctl sequence" && \
   assert_eq "$(cat "$NETWORK_STATUS_FILE")" "1" "t6 network_status=1" && \
   grep -q "reason: missing-default-route" "$LOG_FILE"; then
    pass "Test 6: missing default route triggers wan/wan6 rebuild"
fi

# Test 7: Cooldown prevents repeated rebuilds when auth continues failing
reset_case "t7_cooldown_blocks_repeat"
printf "100.67.0.1 INCOMPLETE \n" > "$TEST_STATE/ip_neigh_line"
printf "1" > "$TEST_STATE/ifup_restores_wan"
printf "1" > "$TEST_STATE/ifup_keeps_stale_neigh"
check_network_connectivity 0
first_count=$(line_count "$TEST_STATE/ifctl_calls")
check_network_connectivity 0
second_count=$(line_count "$TEST_STATE/ifctl_calls")
if assert_eq "$first_count" "4" "t7 first run rebuilds once" && \
   assert_eq "$second_count" "4" "t7 second run skipped by cooldown" && \
   grep -q "in cooldown" "$LOG_FILE"; then
    pass "Test 7: cooldown blocks repeated WAN rebuilds"
fi

# Test 8: Disabled toggle (WAN_RECOVERY_ENABLED=0) & logical interface name (INTERFACE=wan)
reset_case "t8a_disabled_toggle"
WAN_RECOVERY_ENABLED=0
printf "100.67.0.1 INCOMPLETE \n" > "$TEST_STATE/ip_neigh_line"
check_network_connectivity 0
assert_eq "$(line_count "$TEST_STATE/ifctl_calls")" "0" "t8a disabled makes zero calls"
t8a_ok=$?

reset_case "t8b_logical_interface_wan"
INTERFACE="wan"
AUTH_PARAMS="-t ct -i wan -s http://connectivitycheck.gstatic.com/generate_204 -u test -p secret -w 5"
printf "100.67.0.1 INCOMPLETE \n" > "$TEST_STATE/ip_neigh_line"
printf "1" > "$TEST_STATE/ifup_restores_wan"
printf "1" > "$TEST_STATE/auth_succeeds_after_recovery"
resolved_dev=$(resolve_wan_netdev)
resolved_ifaces=$(resolve_netifd_interfaces "$resolved_dev")
check_network_connectivity 0
if [ "$t8a_ok" -eq 0 ] && \
   assert_eq "$resolved_dev" "eth1" "t8b resolved netdev" && \
   assert_eq "$resolved_ifaces" "wan wan6" "t8b resolved netifd interfaces" && \
   assert_eq "$(cat "$TEST_STATE/ifctl_calls")" "$expected_ifctl" "t8b ifctl sequence" && \
   assert_eq "$(cat "$NETWORK_STATUS_FILE")" "1" "t8b network_status=1"; then
    pass "Test 8: disabled toggle respected and logical INTERFACE=wan resolves eth1 -> wan wan6"
fi

echo "Summary: $PASS_COUNT passed, $FAIL_COUNT failed"
[ "$FAIL_COUNT" -eq 0 ]
