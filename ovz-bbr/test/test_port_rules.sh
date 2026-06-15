#!/bin/bash
#
# Regression tests for port-rules validation in haproxy-lkl.sh
# Tests: single port, valid range, duplicate port, overlapping ranges,
#        reversed range, invalid port numbers, format errors.
#
# Usage: bash test_port_rules.sh

set -u

PASS=0
FAIL=0
SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"

setup_env() {
	TEST_TMPDIR="$(mktemp -d)"
	HAPROXY_LKL_DIR="$TEST_TMPDIR"
	mkdir -p "${HAPROXY_LKL_DIR}/etc"
	PORT_RULES_FILE="${HAPROXY_LKL_DIR}/etc/port-rules"
	HAPROXY_CFG_FILE="${HAPROXY_LKL_DIR}/etc/haproxy.cfg"

	# Create fake iptables in PATH so generate_config doesn't fail
	FAKE_BIN_DIR="${TEST_TMPDIR}/bin"
	mkdir -p "$FAKE_BIN_DIR"
	cat > "${FAKE_BIN_DIR}/iptables" <<-'FAKEEOF'
	#!/bin/sh
	# stub iptables - log calls to file
	echo "iptables $@" >> "${IPTABLES_LOG:-/dev/null}"
	FAKEEOF
	chmod +x "${FAKE_BIN_DIR}/iptables"

	export IPTABLES_LOG="${TEST_TMPDIR}/iptables.log"
	export PATH="${FAKE_BIN_DIR}:${PATH}"

	# Create test harness: a script that defines the env and runs only generate_config
	cat > "${TEST_TMPDIR}/test_harness.sh" <<HARNESS
#!/bin/sh
INTERFACE='venet0'
HAPROXY_LKL_DIR='${HAPROXY_LKL_DIR}'
LKL_TAP_NAME='lkl'
LKL_IN_CHAIN_NAME='LKL_IN'
HAPROXY_CFG_FILE='${HAPROXY_CFG_FILE}'

HARNESS

	# Append the generate_config function from the real script
	# Extract from "generate_config() {" to the matching closing "}"
	sed -n '/^generate_config()/,/^}/p' "${SCRIPT_DIR}/bin/haproxy-lkl.sh" \
		>> "${TEST_TMPDIR}/test_harness.sh"

	# Add invocation
	echo "" >> "${TEST_TMPDIR}/test_harness.sh"
	echo "generate_config" >> "${TEST_TMPDIR}/test_harness.sh"
}

cleanup_env() {
	rm -rf "$TEST_TMPDIR"
}

write_port_rules() {
	cat > "$PORT_RULES_FILE"
}

run_generate() {
	# Run the test harness, capture stdout+stderr, return exit code
	local output
	output="$(bash "${TEST_TMPDIR}/test_harness.sh" 2>&1)"
	local rc=$?
	echo "$output"
	return $rc
}

assert_success() {
	local test_name="$1"
	local output="$2"
	local rc="$3"

	if [ "$rc" -eq 0 ]; then
		PASS=$((PASS + 1))
		echo "[PASS] $test_name"
	else
		FAIL=$((FAIL + 1))
		echo "[FAIL] $test_name - expected success (exit 0) but got exit $rc"
		echo "       Output: $(echo "$output" | head -5)"
	fi
}

assert_failure() {
	local test_name="$1"
	local output="$2"
	local rc="$3"

	if [ "$rc" -ne 0 ]; then
		PASS=$((PASS + 1))
		echo "[PASS] $test_name"
	else
		FAIL=$((FAIL + 1))
		echo "[FAIL] $test_name - expected failure (exit != 0) but got exit 0"
		echo "       Output: $(echo "$output" | head -5)"
	fi
}

assert_output_contains() {
	local test_name="$1"
	local output="$2"
	local pattern="$3"

	if echo "$output" | grep -q "$pattern"; then
		PASS=$((PASS + 1))
		echo "[PASS] $test_name"
	else
		FAIL=$((FAIL + 1))
		echo "[FAIL] $test_name - output does not contain '$pattern'"
		echo "       Output: $(echo "$output" | head -5)"
	fi
}

assert_cfg_contains() {
	local test_name="$1"
	local pattern="$2"

	if [ -f "$HAPROXY_CFG_FILE" ] && grep -q "$pattern" "$HAPROXY_CFG_FILE"; then
		PASS=$((PASS + 1))
		echo "[PASS] $test_name"
	else
		FAIL=$((FAIL + 1))
		echo "[FAIL] $test_name - haproxy.cfg does not contain '$pattern'"
	fi
}

assert_cfg_not_exists_or_empty() {
	local test_name="$1"

	if [ ! -s "$HAPROXY_CFG_FILE" ] || [ ! -f "$HAPROXY_CFG_FILE" ]; then
		PASS=$((PASS + 1))
		echo "[PASS] $test_name"
	else
		FAIL=$((FAIL + 1))
		echo "[FAIL] $test_name - haproxy.cfg should not have been generated"
	fi
}

assert_port_rules_unchanged() {
	local test_name="$1"
	local expected="$2"

	local actual="$(cat "$PORT_RULES_FILE")"
	if [ "$actual" = "$expected" ]; then
		PASS=$((PASS + 1))
		echo "[PASS] $test_name"
	else
		FAIL=$((FAIL + 1))
		echo "[FAIL] $test_name - port-rules file was modified when it should not have been"
	fi
}

# ============================================================
# Test cases
# ============================================================

echo "=== Port Rules Validation Tests ==="
echo ""

# --- Test 1: Single valid port ---
echo "--- Test 1: Single valid port ---"
setup_env
write_port_rules <<'EOF'
8800
EOF
output="$(run_generate)"
rc=$?
assert_success "single port generates config" "$output" "$rc"
assert_cfg_contains "single port in frontend bind" "bind 10.0.0.2:8800"
assert_cfg_contains "single port has backend" "default_backend local"
cleanup_env

# --- Test 2: Valid port range ---
echo "--- Test 2: Valid port range ---"
setup_env
write_port_rules <<'EOF'
8800-8810
EOF
output="$(run_generate)"
rc=$?
assert_success "valid range generates config" "$output" "$rc"
assert_cfg_contains "range in frontend bind" "bind 10.0.0.2:8800-8810"
cleanup_env

# --- Test 3: Multiple valid rules ---
echo "--- Test 3: Multiple valid rules (port + range) ---"
setup_env
write_port_rules <<'EOF'
443
8800-8810
EOF
output="$(run_generate)"
rc=$?
assert_success "multiple rules generate config" "$output" "$rc"
assert_cfg_contains "first rule (443)" "bind 10.0.0.2:443"
assert_cfg_contains "second rule (8800-8810)" "bind 10.0.0.2:8800-8810"
cleanup_env

# --- Test 4: Comments and blank lines ---
echo "--- Test 4: Comments and blank lines are ignored ---"
setup_env
write_port_rules <<'EOF'
# This is a comment
8800

# Another comment
9900
EOF
output="$(run_generate)"
rc=$?
assert_success "comments/blanks are skipped" "$output" "$rc"
assert_cfg_contains "port 8800 present" "bind 10.0.0.2:8800"
assert_cfg_contains "port 9900 present" "bind 10.0.0.2:9900"
cleanup_env

# --- Test 5: Duplicate port ---
echo "--- Test 5: Duplicate port ---"
setup_env
original_rules="8800
8800"
write_port_rules <<'EOF'
8800
8800
EOF
output="$(run_generate)"
rc=$?
assert_failure "duplicate port rejected" "$output" "$rc"
assert_output_contains "duplicate error mentions duplicate" "$output" "duplicate"
cleanup_env

# --- Test 6: Overlapping ranges ---
echo "--- Test 6: Overlapping ranges ---"
setup_env
write_port_rules <<'EOF'
8800-8900
8850-8950
EOF
output="$(run_generate)"
rc=$?
assert_failure "overlapping ranges rejected" "$output" "$rc"
assert_output_contains "overlap error mentions overlap" "$output" "overlap"
cleanup_env

# --- Test 7: Port inside range (overlap) ---
echo "--- Test 7: Single port inside existing range ---"
setup_env
write_port_rules <<'EOF'
8800-8900
8850
EOF
output="$(run_generate)"
rc=$?
assert_failure "port inside range rejected" "$output" "$rc"
assert_output_contains "overlap detected for port in range" "$output" "overlap"
cleanup_env

# --- Test 8: Reversed range ---
echo "--- Test 8: Reversed range (start > end) ---"
setup_env
write_port_rules <<'EOF'
9000-8000
EOF
output="$(run_generate)"
rc=$?
assert_failure "reversed range rejected" "$output" "$rc"
assert_output_contains "reversed range error message" "$output" "reversed"
cleanup_env

# --- Test 9: Invalid port number (0) ---
echo "--- Test 9: Port 0 (below minimum) ---"
setup_env
write_port_rules <<'EOF'
0
EOF
output="$(run_generate)"
rc=$?
assert_failure "port 0 rejected" "$output" "$rc"
assert_output_contains "invalid port error for 0" "$output" "invalid port"
cleanup_env

# --- Test 10: Invalid port number (65536) ---
echo "--- Test 10: Port 65536 (above maximum) ---"
setup_env
write_port_rules <<'EOF'
65536
EOF
output="$(run_generate)"
rc=$?
assert_failure "port 65536 rejected" "$output" "$rc"
assert_output_contains "invalid port error for 65536" "$output" "invalid port"
cleanup_env

# --- Test 11: Non-numeric port ---
echo "--- Test 11: Non-numeric port ---"
setup_env
write_port_rules <<'EOF'
abc
EOF
output="$(run_generate)"
rc=$?
assert_failure "non-numeric port rejected" "$output" "$rc"
assert_output_contains "invalid port error for abc" "$output" "invalid port"
cleanup_env

# --- Test 12: Negative port ---
echo "--- Test 12: Negative port ---"
setup_env
write_port_rules <<'EOF'
-100
EOF
output="$(run_generate)"
rc=$?
assert_failure "negative port rejected" "$output" "$rc"
cleanup_env

# --- Test 13: Too many dashes ---
echo "--- Test 13: Malformed rule with multiple dashes ---"
setup_env
write_port_rules <<'EOF'
100-200-300
EOF
output="$(run_generate)"
rc=$?
assert_failure "multi-dash format rejected" "$output" "$rc"
assert_output_contains "multi-dash error message" "$output" "too many dashes"
cleanup_env

# --- Test 14: Invalid end port in range ---
echo "--- Test 14: Invalid end port in range ---"
setup_env
write_port_rules <<'EOF'
8800-99999
EOF
output="$(run_generate)"
rc=$?
assert_failure "invalid end port rejected" "$output" "$rc"
assert_output_contains "invalid end port error" "$output" "invalid end port"
cleanup_env

# --- Test 15: Config not written on failure ---
echo "--- Test 15: Failed validation does not generate config ---"
setup_env
# Remove any pre-existing cfg
rm -f "$HAPROXY_CFG_FILE"
write_port_rules <<'EOF'
8800-8000
EOF
output="$(run_generate)"
rc=$?
assert_failure "reversed range fails" "$output" "$rc"
assert_output_contains "no config generated message" "$output" "No config has been generated"
cleanup_env

# --- Test 16: Boundary port values ---
echo "--- Test 16: Boundary port values (1 and 65535) ---"
setup_env
write_port_rules <<'EOF'
1
65535
EOF
output="$(run_generate)"
rc=$?
assert_success "boundary ports accepted" "$output" "$rc"
assert_cfg_contains "port 1 in config" "bind 10.0.0.2:1"
assert_cfg_contains "port 65535 in config" "bind 10.0.0.2:65535"
cleanup_env

# --- Test 17: Valid rules with one bad rule ---
echo "--- Test 17: Mix of valid and invalid rules ---"
setup_env
write_port_rules <<'EOF'
8800
9999-1000
443
EOF
output="$(run_generate)"
rc=$?
assert_failure "mix with bad rule rejected" "$output" "$rc"
assert_output_contains "error on the bad line" "$output" "reversed"
cleanup_env

# --- Test 18: Adjacent ranges (not overlapping) ---
echo "--- Test 18: Adjacent non-overlapping ranges ---"
setup_env
write_port_rules <<'EOF'
8800-8899
8900-8999
EOF
output="$(run_generate)"
rc=$?
assert_success "adjacent ranges accepted" "$output" "$rc"
assert_cfg_contains "first range present" "bind 10.0.0.2:8800-8899"
assert_cfg_contains "second range present" "bind 10.0.0.2:8900-8999"
cleanup_env

# ============================================================
# Summary
# ============================================================

echo ""
echo "=== Results ==="
TOTAL=$((PASS + FAIL))
echo "Total: $TOTAL  Passed: $PASS  Failed: $FAIL"

if [ "$FAIL" -gt 0 ]; then
	exit 1
fi
exit 0
