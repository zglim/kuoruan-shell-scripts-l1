#!/bin/bash
# test_instance_list.sh - Regression tests for instance list feature
#
# Usage: bash test_instance_list.sh
#
# Tests cover: single instance, multiple instances, missing config,
# corrupt config, and default instance ID mapping.

set +u

TESTS=0
PASS=0
FAIL=0

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SCRIPT_FILE="${SCRIPT_DIR}/kcptun.sh"

# ============================================================
# Check prerequisites
# ============================================================
if [ ! -f "$SCRIPT_FILE" ]; then
	echo "ERROR: kcptun.sh not found at ${SCRIPT_FILE}"
	exit 1
fi

# Use system jq if available, otherwise create a Python-based shim
if command -v jq >/dev/null 2>&1; then
	JQ_CMD="$(command -v jq)"
elif command -v python >/dev/null 2>&1; then
	JQ_CMD=""  # will be set after TMPDIR creation
	PYTHON_BIN="$(command -v python)"
else
	echo "SKIP: neither jq nor python found, tests require one of them"
	exit 0
fi

# ============================================================
# Setup temp directory
# ============================================================
TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT

# Create Python-based jq shim if jq is not available
if [ -z "$JQ_CMD" ]; then
	cat > "${TMPDIR}/jq" <<PYEOF
#!/bin/bash
RAW=""
SELECTOR=""
for arg in "\$@"; do
    case "\$arg" in
        -r) RAW="True" ;;
        --help) echo "JSON processor shim"; exit 0 ;;
        *) SELECTOR="\$arg" ;;
    esac
done
export JQ_SEL="\$SELECTOR"
export JQ_RAW="\${RAW:-}"
"${PYTHON_BIN}" -c '
import json, sys, os
try:
    data = json.loads(sys.stdin.read())
except:
    sys.exit(1)
selector = os.environ.get("JQ_SEL", "")
raw = os.environ.get("JQ_RAW", "") == "True"
if selector.startswith(".") and "|" not in selector and "[" not in selector:
    key = selector[1:]
    if key in data:
        val = data[key]
        if raw and isinstance(val, str):
            print(val)
        elif isinstance(val, bool):
            print("true" if val else "false")
        elif val is None:
            print("null")
        else:
            print(val)
    else:
        print("null")
elif "to_entries" in selector:
    for k, v in data.items():
        if isinstance(v, str):
            print(f"{k}={chr(39)}{v}{chr(39)}")
        elif isinstance(v, bool):
            print(f"{k}={str(v).lower()}")
        elif v is None:
            print(f"{k}=null")
        else:
            print(f"{k}={v}")
else:
    print("null")
'
PYEOF
	chmod +x "${TMPDIR}/jq"
	JQ_CMD="${TMPDIR}/jq"
fi

JQ_BIN="$JQ_CMD"

# Extract function definitions from kcptun.sh (everything before main dispatch)
ACTION_LINE=$(grep -n '^action=' "$SCRIPT_FILE" | tail -1 | cut -d: -f1)
if [ -z "$ACTION_LINE" ]; then
	echo "ERROR: Cannot find main dispatch in kcptun.sh"
	exit 1
fi
head -n $((ACTION_LINE - 1)) "$SCRIPT_FILE" | sed '/^clear$/d' > "${TMPDIR}/functions.sh"

# Source the functions (suppress the banner output)
# Save PATH since kcptun.sh resets it to Linux-only paths
ORIG_PATH="$PATH"
. "${TMPDIR}/functions.sh" > /dev/null 2>&1
export PATH="$ORIG_PATH"

# Provide 'rev' if not available (e.g. on MINGW/Git Bash)
if ! command -v rev >/dev/null 2>&1; then
	rev() {
		awk '{for(i=length;i>0;i--) printf "%s", substr($0,i,1); print ""}'
	}
	export -f rev
fi

# Override path variables AFTER sourcing (sourcing resets them to defaults)
SUPERVISOR_CONF_DIR="${TMPDIR}/supervisor/conf.d"
KCPTUN_INSTALL_DIR="${TMPDIR}/kcptun"
KCPTUN_LOG_DIR="${TMPDIR}/log"
JQ_BIN="$JQ_CMD"

# Override functions that require root, network, or real supervisor
pre_ckeck() { return 0; }
check_root() { return 0; }
install_jq() { return 0; }
is_installed() { return 0; }
any_key_to_continue() { return 0; }

# Override command_exists to hide real supervisorctl
command_exists() {
	case "$1" in
		supervisorctl) return 1 ;;
		*) command -v "$@" >/dev/null 2>&1 ;;
	esac
}

# ============================================================
# Test utilities
# ============================================================
assert_contains() {
	local description="$1"
	local haystack="$2"
	local needle="$3"
	TESTS=$((TESTS + 1))
	if echo "$haystack" | grep -qF "$needle"; then
		PASS=$((PASS + 1))
		echo "  PASS: ${description}"
	else
		FAIL=$((FAIL + 1))
		echo "  FAIL: ${description}"
		echo "    Expected to find: ${needle}"
		echo "    In output: ${haystack}"
	fi
}

assert_not_contains() {
	local description="$1"
	local haystack="$2"
	local needle="$3"
	TESTS=$((TESTS + 1))
	if echo "$haystack" | grep -qF "$needle"; then
		FAIL=$((FAIL + 1))
		echo "  FAIL: ${description}"
		echo "    Expected NOT to find: ${needle}"
	else
		PASS=$((PASS + 1))
		echo "  PASS: ${description}"
	fi
}

# Reset temp directories for a clean test
setup_clean() {
	rm -rf "${TMPDIR}/supervisor" "${TMPDIR}/kcptun" "${TMPDIR}/log"
	mkdir -p "$SUPERVISOR_CONF_DIR" "$KCPTUN_INSTALL_DIR" "$KCPTUN_LOG_DIR"
	current_instance_id=""
}

# Create a mock instance with supervisor conf and JSON config
# Usage: create_instance <id> <listen_port> <target_addr> <target_port>
# id=1 means default instance (no suffix)
create_instance() {
	local id="$1"
	local listen_port="$2"
	local target_addr="$3"
	local target_port="$4"

	local suffix="$id"
	[ "$id" = "1" ] && suffix=""

	# Create supervisor conf file
	cat > "${SUPERVISOR_CONF_DIR}/kcptun${suffix}.conf" <<-SUPEOF
	[program:kcptun${suffix}]
	command=/usr/local/kcptun/server -c /usr/local/kcptun/server-config${suffix}.json
	SUPEOF

	# Create server config JSON
	cat > "${KCPTUN_INSTALL_DIR}/server-config${suffix}.json" <<-JSONEOF
	{
	  "listen": ":${listen_port}",
	  "target": "${target_addr}:${target_port}",
	  "key": "testkey",
	  "crypt": "aes",
	  "mode": "fast"
	}
	JSONEOF
}

# ============================================================
# Test 1: Single default instance
# ============================================================
echo "=== Test 1: Single default instance ==="
setup_clean
create_instance "1" "29900" "127.0.0.1" "12984"
output=$(instance_list 2>&1)

assert_contains "shows instance count of 1" "$output" "1"
assert_contains "shows instance name kcptun" "$output" "kcptun"
assert_contains "shows listen port 29900" "$output" "29900"
assert_contains "shows target address" "$output" "127.0.0.1"
assert_contains "shows target port" "$output" "12984"

# ============================================================
# Test 2: Multiple instances
# ============================================================
echo ""
echo "=== Test 2: Multiple instances ==="
setup_clean
create_instance "1" "29900" "127.0.0.1" "12984"
create_instance "2" "30000" "127.0.0.1" "12985"
create_instance "3" "31000-32000" "10.0.0.5" "443"
output=$(instance_list 2>&1)

assert_contains "shows total count 3" "$output" "3"
assert_contains "shows kcptun (default)" "$output" "kcptun"
assert_contains "shows kcptun2" "$output" "kcptun2"
assert_contains "shows kcptun3" "$output" "kcptun3"
assert_contains "shows port 29900" "$output" "29900"
assert_contains "shows port 30000" "$output" "30000"
assert_contains "shows port range 31000-32000" "$output" "31000-32000"
assert_contains "shows target 10.0.0.5" "$output" "10.0.0.5"
assert_contains "shows target port 443" "$output" "443"

# ============================================================
# Test 3: Missing config file
# ============================================================
echo ""
echo "=== Test 3: Missing config file ==="
setup_clean
# Create supervisor conf but NO JSON config
cat > "${SUPERVISOR_CONF_DIR}/kcptun.conf" <<-EOF
[program:kcptun]
command=/usr/local/kcptun/server
EOF
output=$(instance_list 2>&1)

assert_contains "shows missing config warning" "$output" "配置文件缺失"
assert_not_contains "does not crash with traceback" "$output" "Error"

# ============================================================
# Test 4: Corrupt config file (invalid JSON)
# ============================================================
echo ""
echo "=== Test 4: Corrupt config file ==="
setup_clean
cat > "${SUPERVISOR_CONF_DIR}/kcptun.conf" <<-EOF
[program:kcptun]
command=/usr/local/kcptun/server
EOF
echo "NOT VALID JSON {{{{" > "${KCPTUN_INSTALL_DIR}/server-config.json"
output=$(instance_list 2>&1)

assert_contains "shows corrupt config warning" "$output" "配置文件损坏"

# ============================================================
# Test 5: Default instance displays as #1
# ============================================================
echo ""
echo "=== Test 5: Default instance ID mapping ==="
setup_clean
create_instance "1" "29900" "127.0.0.1" "12984"
output=$(instance_list 2>&1)

assert_contains "default instance shows as #1" "$output" "#1"

# ============================================================
# Test 6: Mixed healthy and broken instances
# ============================================================
echo ""
echo "=== Test 6: Mixed healthy and broken instances ==="
setup_clean
create_instance "1" "29900" "127.0.0.1" "12984"
# Instance 2: supervisor conf exists but config missing
cat > "${SUPERVISOR_CONF_DIR}/kcptun2.conf" <<-EOF
[program:kcptun2]
command=/usr/local/kcptun/server
EOF
create_instance "3" "31000" "192.168.1.1" "8080"
output=$(instance_list 2>&1)

assert_contains "healthy instance 1 shows port" "$output" "29900"
assert_contains "broken instance 2 flagged" "$output" "配置文件缺失"
assert_contains "healthy instance 3 shows port" "$output" "31000"
assert_contains "healthy instance 3 shows target" "$output" "192.168.1.1"
assert_contains "all 3 instances counted" "$output" "3"

# ============================================================
# Test 7: Empty config file
# ============================================================
echo ""
echo "=== Test 7: Empty config file ==="
setup_clean
cat > "${SUPERVISOR_CONF_DIR}/kcptun.conf" <<-EOF
[program:kcptun]
command=/usr/local/kcptun/server
EOF
touch "${KCPTUN_INSTALL_DIR}/server-config.json"
output=$(instance_list 2>&1)

assert_contains "shows empty config warning" "$output" "配置文件为空"

# ============================================================
# Summary
# ============================================================
echo ""
echo "========================================"
echo "Results: ${PASS}/${TESTS} passed, ${FAIL} failed"
echo "========================================"

if [ "$FAIL" -gt 0 ]; then
	exit 1
fi
exit 0
