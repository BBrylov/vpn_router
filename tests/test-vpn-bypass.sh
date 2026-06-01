#!/usr/bin/env bash
# tests/test-vpn-bypass.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
VPNBYPASS="$SCRIPT_DIR/../src/vpn-bypass"

PASS=0
FAIL=0
TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR"' EXIT

# Тестовый конфиг
mkdir -p "$TEST_DIR/cache"
cat > "$TEST_DIR/config.yaml" << 'EOF'
update_interval_hours: 24
max_prefix_length: 24
as_list:
  - AS65001
extra_cidrs:
  - 192.0.2.0/24
EOF

# Mock-команды в $TEST_DIR/bin (первые в PATH)
mkdir -p "$TEST_DIR/bin"
export PATH="$TEST_DIR/bin:$PATH"

IP_LOG="$TEST_DIR/ip.log"
touch "$IP_LOG"

# Mock bgpq4: возвращает /24 (проходит фильтр) и /25 (отсеивается)
cat > "$TEST_DIR/bin/bgpq4" << 'EOF'
#!/usr/bin/env bash
echo '{"NN": [{"prefix": "10.1.0.0/24", "exact": true}, {"prefix": "10.2.0.0/25", "exact": true}]}'
EOF
chmod +x "$TEST_DIR/bin/bgpq4"

# Mock ip: по умолчанию логирует вызовы
cat > "$TEST_DIR/bin/ip" << IPEOF
#!/usr/bin/env bash
echo "ip \$*" >> "$IP_LOG"
IPEOF
chmod +x "$TEST_DIR/bin/ip"

# ── Assert-функции ────────────────────────────────────────────────────────────

assert_eq() {
    local desc="$1" expected="$2" actual="$3"
    if [[ "$expected" == "$actual" ]]; then
        echo "  PASS: $desc"
        ((PASS++)) || true
    else
        echo "  FAIL: $desc"
        echo "    expected: $(printf '%q' "$expected")"
        echo "    actual:   $(printf '%q' "$actual")"
        ((FAIL++)) || true
    fi
}

assert_file_exists() {
    local desc="$1" file="$2"
    if [[ -f "$file" ]]; then
        echo "  PASS: $desc"
        ((PASS++)) || true
    else
        echo "  FAIL: $desc (file not found: $file)"
        ((FAIL++)) || true
    fi
}

assert_file_contains() {
    local desc="$1" file="$2" pattern="$3"
    if grep -qF -- "$pattern" "$file" 2>/dev/null; then
        echo "  PASS: $desc"
        ((PASS++)) || true
    else
        echo "  FAIL: $desc (pattern '$pattern' not in $file)"
        ((FAIL++)) || true
    fi
}

assert_file_not_contains() {
    local desc="$1" file="$2" pattern="$3"
    if ! grep -qF -- "$pattern" "$file" 2>/dev/null; then
        echo "  PASS: $desc"
        ((PASS++)) || true
    else
        echo "  FAIL: $desc (pattern '$pattern' found in $file, expected absent)"
        ((FAIL++)) || true
    fi
}

assert_exit_code() {
    local desc="$1" expected="$2"
    shift 2
    local actual=0
    "$@" > /dev/null 2>&1 || actual=$?
    if [[ "$expected" == "$actual" ]]; then
        echo "  PASS: $desc"
        ((PASS++)) || true
    else
        echo "  FAIL: $desc (expected exit $expected, got $actual)"
        ((FAIL++)) || true
    fi
}

# Запуск vpn-bypass с тестовым окружением
run_vpnbypass() {
    VPN_BYPASS_CONFIG="$TEST_DIR/config.yaml" \
    VPN_BYPASS_CACHE_DIR="$TEST_DIR/cache" \
    bash "$VPNBYPASS" "$@"
}

# ── Тесты ────────────────────────────────────────────────────────────────────

echo "=== vpn-bypass test suite ==="
echo ""

echo "[sanity]"
assert_file_exists "vpn-bypass script exists" "$VPNBYPASS"
assert_exit_code "unknown command exits 1" 1 \
    env VPN_BYPASS_CONFIG="$TEST_DIR/config.yaml" \
        VPN_BYPASS_CACHE_DIR="$TEST_DIR/cache" \
        bash "$VPNBYPASS" unknown-cmd


# ── Тесты cmd_update ──────────────────────────────────────────────────────────
echo "[cmd_update]"

rm -f "$TEST_DIR/cache/prefixes.txt" "$TEST_DIR/cache/last-update"
run_vpnbypass update

assert_file_exists "update creates cache" "$TEST_DIR/cache/prefixes.txt"
assert_file_exists "update creates last-update timestamp" "$TEST_DIR/cache/last-update"

# mock bgpq4 возвращает /24 (проходит фильтр, max_prefix_length=24) и /25 (отсеивается)
assert_file_contains     "update keeps /24 prefix"   "$TEST_DIR/cache/prefixes.txt" "10.1.0.0/24"
assert_file_not_contains "update filters out /25"     "$TEST_DIR/cache/prefixes.txt" "10.2.0.0/25"

# extra_cidrs из конфига (192.0.2.0/24 ≤ /24, проходит)
assert_file_contains "update includes extra_cidrs" "$TEST_DIR/cache/prefixes.txt" "192.0.2.0/24"

# Идемпотентность: повторный update не дублирует строки
COUNT1=$(wc -l < "$TEST_DIR/cache/prefixes.txt")
run_vpnbypass update
COUNT2=$(wc -l < "$TEST_DIR/cache/prefixes.txt")
assert_eq "update is idempotent (no duplicate lines)" "$COUNT1" "$COUNT2"

# Ошибка bgpq4: кеш должен остаться нетронутым
cp "$TEST_DIR/cache/prefixes.txt" "$TEST_DIR/cache/prefixes.txt.bak"
cat > "$TEST_DIR/bin/bgpq4" << 'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "$TEST_DIR/bin/bgpq4"
run_vpnbypass update 2>/dev/null || true
assert_file_exists "cache survives bgpq4 failure" "$TEST_DIR/cache/prefixes.txt"
LINES_AFTER=$(wc -l < "$TEST_DIR/cache/prefixes.txt")
LINES_BAK=$(wc -l   < "$TEST_DIR/cache/prefixes.txt.bak")
assert_eq "cache unchanged after bgpq4 failure" "$LINES_BAK" "$LINES_AFTER"

# Восстановить рабочий mock
cat > "$TEST_DIR/bin/bgpq4" << 'EOF'
#!/usr/bin/env bash
echo '{"NN": [{"prefix": "10.1.0.0/24", "exact": true}, {"prefix": "10.2.0.0/25", "exact": true}]}'
EOF
chmod +x "$TEST_DIR/bin/bgpq4"

# ── Тесты cmd_apply ───────────────────────────────────────────────────────────
echo "[cmd_apply]"

# Сбросить лог и переключить mock ip: для "route show default" — отдаёт шлюз; остальное логирует
> "$IP_LOG"
cat > "$TEST_DIR/bin/ip" << IPEOF
#!/usr/bin/env bash
if [[ "\$1 \$2 \$3" == "route show default" ]]; then
    echo "default via 192.0.2.1 dev eth0 proto dhcp metric 100"
else
    echo "ip \$*" >> "$IP_LOG"
fi
IPEOF
chmod +x "$TEST_DIR/bin/ip"

# Убедиться что кеш актуален
run_vpnbypass update
run_vpnbypass apply

assert_file_contains "apply calls ip route add for /24" "$IP_LOG" "route add 10.1.0.0/24"
assert_file_contains "apply uses correct gateway"       "$IP_LOG" "via 192.0.2.1"
assert_file_contains "apply uses correct device"        "$IP_LOG" "dev eth0"
assert_file_not_contains "apply skips filtered /25"     "$IP_LOG" "10.2.0.0/25"

# apply без кеша → exit 1
rm "$TEST_DIR/cache/prefixes.txt"
assert_exit_code "apply exits 1 when cache missing" 1 \
    env VPN_BYPASS_CONFIG="$TEST_DIR/config.yaml" \
        VPN_BYPASS_CACHE_DIR="$TEST_DIR/cache" \
        bash "$VPNBYPASS" apply

# Восстановить кеш
run_vpnbypass update

# ── Тесты cmd_remove ──────────────────────────────────────────────────────────
echo "[cmd_remove]"

> "$IP_LOG"
cat > "$TEST_DIR/bin/ip" << IPEOF
#!/usr/bin/env bash
echo "ip \$*" >> "$IP_LOG"
IPEOF
chmod +x "$TEST_DIR/bin/ip"

run_vpnbypass remove
assert_file_contains "remove calls ip route del" "$IP_LOG" "route del 10.1.0.0/24"

# remove без кеша → тихий exit 0
rm "$TEST_DIR/cache/prefixes.txt"
assert_exit_code "remove exits 0 when cache missing" 0 \
    env VPN_BYPASS_CONFIG="$TEST_DIR/config.yaml" \
        VPN_BYPASS_CACHE_DIR="$TEST_DIR/cache" \
        bash "$VPNBYPASS" remove

# ── Тесты cmd_status ─────────────────────────────────────────────────────────
echo "[cmd_status]"

# Восстановить кеш и mock ip с шлюзом
run_vpnbypass update
cat > "$TEST_DIR/bin/ip" << IPEOF
#!/usr/bin/env bash
if [[ "\$1 \$2 \$3" == "route show default" ]]; then
    echo "default via 192.0.2.1 dev eth0 proto dhcp metric 100"
else
    echo ""
fi
IPEOF
chmod +x "$TEST_DIR/bin/ip"

STATUS_OUT=$(run_vpnbypass status)
assert_file_contains "status shows config path"   <(echo "$STATUS_OUT") "$TEST_DIR/config.yaml"
assert_file_contains "status shows Prefixes line" <(echo "$STATUS_OUT") "Prefixes:"
assert_file_contains "status shows gateway IP"    <(echo "$STATUS_OUT") "192.0.2.1"
assert_file_contains "status shows Last update"   <(echo "$STATUS_OUT") "Last update:"

# ── Тесты cmd_lookup ─────────────────────────────────────────────────────────
echo "[cmd_lookup]"

# Mock dig: возвращает один IPv4
cat > "$TEST_DIR/bin/dig" << 'EOF'
#!/usr/bin/env bash
echo "1.2.3.4"
EOF
chmod +x "$TEST_DIR/bin/dig"

# Mock whois: возвращает ASN в RIPE-формате
cat > "$TEST_DIR/bin/whois" << 'EOF'
#!/usr/bin/env bash
cat << 'WHOIS'
inetnum: 1.2.3.0 - 1.2.3.255
origin: AS99999
netname: TEST-CORP
WHOIS
EOF
chmod +x "$TEST_DIR/bin/whois"

# ip mock: tun0 не существует (нет VPN), route show default отдаёт шлюз
> "$IP_LOG"
cat > "$TEST_DIR/bin/ip" << IPEOF
#!/usr/bin/env bash
if [[ "\$*" == "link show tun0" ]]; then exit 1; fi
if [[ "\$1 \$2 \$3" == "route show default" ]]; then
    echo "default via 192.0.2.1 dev eth0 proto dhcp metric 100"
    exit 0
fi
echo "ip \$*" >> "$IP_LOG"
IPEOF
chmod +x "$TEST_DIR/bin/ip"

LOOKUP_OUT=$(run_vpnbypass lookup example.com)
assert_file_contains "lookup shows resolved IP"   <(echo "$LOOKUP_OUT") "1.2.3.4"
assert_file_contains "lookup shows ASN"           <(echo "$LOOKUP_OUT") "AS99999"
assert_file_contains "lookup shows org name"      <(echo "$LOOKUP_OUT") "TEST-CORP"
assert_file_contains "lookup suggests --add hint" <(echo "$LOOKUP_OUT") "--add"

# lookup --add добавляет ASN в конфиг и запускает update
run_vpnbypass lookup --add example.com
assert_file_contains "lookup --add writes ASN to config" "$TEST_DIR/config.yaml" "AS99999"

# lookup --add повторно — не дублирует и сообщает об этом
LOOKUP_DUP=$(run_vpnbypass lookup --add example.com)
assert_file_contains "lookup --add duplicate reports already present" \
    <(echo "$LOOKUP_DUP") "already in"
COUNT_AS=$(yq -r '.as_list[]' "$TEST_DIR/config.yaml" | grep -c "AS99999" || true)
assert_eq "lookup --add does not duplicate ASN in config" "1" "$COUNT_AS"

# lookup без аргументов — exit 1
assert_exit_code "lookup exits 1 with no domain" 1 \
    env VPN_BYPASS_CONFIG="$TEST_DIR/config.yaml" \
        VPN_BYPASS_CACHE_DIR="$TEST_DIR/cache" \
        bash "$VPNBYPASS" lookup

# lookup — домен не резолвится (dig возвращает пустоту)
cat > "$TEST_DIR/bin/dig" << 'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$TEST_DIR/bin/dig"
assert_exit_code "lookup exits 1 when domain unresolvable" 1 \
    env VPN_BYPASS_CONFIG="$TEST_DIR/config.yaml" \
        VPN_BYPASS_CACHE_DIR="$TEST_DIR/cache" \
        bash "$VPNBYPASS" lookup no-such.invalid

echo ""
echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
