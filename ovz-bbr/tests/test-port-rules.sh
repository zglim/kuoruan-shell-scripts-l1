#!/bin/bash
#
# Regression tests for port-rules validation in haproxy-lkl.sh
# and validate_port_rule in ovz-bbr-installer.sh.
#
# Usage: bash ovz-bbr/tests/test-port-rules.sh
#

set -u

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
HAPROXY_LKL_SH="${PROJECT_DIR}/ovz-bbr/bin/haproxy-lkl.sh"
INSTALLER_SH="${PROJECT_DIR}/ovz-bbr/ovz-bbr-installer.sh"

PASS_COUNT=0
FAIL_COUNT=0
TEST_NUM=0

# ---------------------------------------------------------------
# Test helpers
# ---------------------------------------------------------------

setup() {
	TEST_DIR=$(mktemp -d)
	mkdir -p "${TEST_DIR}/etc"
	HAPROXY_LKL_DIR="$TEST_DIR"
	HAPROXY_CFG_FILE="${TEST_DIR}/etc/haproxy.cfg"
	PORT_RULES_FILE="${TEST_DIR}/etc/port-rules"

	# --- Extract functions from haproxy-lkl.sh ---
	# (from command_exists through end of generate_config,
	#  i.e. everything before start_haproxy_lkl)
	local helper="${TEST_DIR}/_helpers.sh"
	local start_line end_line
	start_line=$(grep -n '^command_exists()' "$HAPROXY_LKL_SH" | head -1 | cut -d: -f1)
	end_line=$(grep -n '^start_haproxy_lkl()' "$HAPROXY_LKL_SH" | head -1 | cut -d: -f1)
	end_line=$((end_line - 1))
	sed -n "${start_line},${end_line}p" "$HAPROXY_LKL_SH" > "$helper"
	# shellcheck disable=SC1090
	. "$helper"

	# --- Extract is_port + validate_port_rule from installer ---
	# These are nested inside set_config(); extract their definitions only
	local inst_helper="${TEST_DIR}/_installer_helpers.sh"
	# is_port starts 1 line after set_config, validate_port_rule ends ~30 lines in
	local vpr_start vpr_end
	vpr_start=$(grep -n '^\s*is_port()' "$INSTALLER_SH" | head -1 | cut -d: -f1)
	# Find the line that closes validate_port_rule: look for "^	}" after validate_port_rule
	vpr_end=$(awk "NR>=${vpr_start} && /^\t\}/ {count++; if(count==2){print NR; exit}}" "$INSTALLER_SH")
	if [ -z "$vpr_end" ]; then
		# Fallback: extract ~30 lines which covers both function defs
		vpr_end=$((vpr_start + 30))
	fi
	sed -n "${vpr_start},${vpr_end}p" "$INSTALLER_SH" > "$inst_helper"
	# shellcheck disable=SC1090
	. "$inst_helper"
}

teardown() {
	[ -n "${TEST_DIR:-}" ] && rm -rf "$TEST_DIR"
}

# Assert: last generate_config exited 0, cfg has $1 frontends
assert_success_with_frontends() {
	local expected_count="$1"
	local description="$2"
	local rc="$3"
	TEST_NUM=$((TEST_NUM + 1))

	if [ "$rc" -ne 0 ]; then
		echo "  FAIL [${TEST_NUM}] ${description}: expected exit 0, got ${rc}"
		FAIL_COUNT=$((FAIL_COUNT + 1))
		return
	fi
	local actual
	actual=$(grep -c 'frontend proxy-' "${HAPROXY_CFG_FILE}" 2>/dev/null || echo 0)
	if [ "$actual" -eq "$expected_count" ]; then
		echo "  PASS [${TEST_NUM}] ${description}"
		PASS_COUNT=$((PASS_COUNT + 1))
	else
		echo "  FAIL [${TEST_NUM}] ${description}: expected ${expected_count} frontends, got ${actual}"
		FAIL_COUNT=$((FAIL_COUNT + 1))
	fi
}

# Assert: last generate_config exited non-zero, stderr matches pattern (extended regex)
assert_fail_with_msg() {
	local pattern="$1"
	local description="$2"
	local rc="$3"
	local err_file="$4"
	TEST_NUM=$((TEST_NUM + 1))

	if [ "$rc" -ne 0 ] && grep -qE "$pattern" "$err_file" 2>/dev/null; then
		echo "  PASS [${TEST_NUM}] ${description}"
		PASS_COUNT=$((PASS_COUNT + 1))
	else
		echo "  FAIL [${TEST_NUM}] ${description}"
		[ "$rc" -eq 0 ] && echo "         (exit code was 0, expected non-zero)"
		! grep -qE "$pattern" "$err_file" 2>/dev/null && \
			echo "         (stderr did not match '${pattern}')"
		FAIL_COUNT=$((FAIL_COUNT + 1))
	fi
}

# Assert: port-rules file was NOT modified (compared to saved original)
assert_rules_unchanged() {
	local description="$1"
	local original="$2"
	TEST_NUM=$((TEST_NUM + 1))

	if diff -q "$original" "$PORT_RULES_FILE" >/dev/null 2>&1; then
		echo "  PASS [${TEST_NUM}] ${description}"
		PASS_COUNT=$((PASS_COUNT + 1))
	else
		echo "  FAIL [${TEST_NUM}] ${description}: port-rules was modified"
		FAIL_COUNT=$((FAIL_COUNT + 1))
	fi
}

# Helper: run generate_config and capture return code + stderr
run_generate() {
	local err_file="${TEST_DIR}/stderr.txt"
	generate_config 2>"$err_file"
	_last_rc=$?
	_last_err="$err_file"
}

# ---------------------------------------------------------------
# Test cases — haproxy-lkl.sh generate_config()
# ---------------------------------------------------------------

test_single_port() {
	echo ""
	echo "=== Test: single port ==="
	setup
	echo "8080" > "$PORT_RULES_FILE"
	local original="${TEST_DIR}/original.bak"
	cp "$PORT_RULES_FILE" "$original"

	run_generate
	assert_success_with_frontends 1 "single port 8080 generates 1 frontend" "$_last_rc"

	# Verify cfg content
	TEST_NUM=$((TEST_NUM + 1))
	if grep -q 'bind 10.0.0.2:8080' "$HAPROXY_CFG_FILE"; then
		echo "  PASS [${TEST_NUM}] frontend binds to correct port"
		PASS_COUNT=$((PASS_COUNT + 1))
	else
		echo "  FAIL [${TEST_NUM}] frontend bind port mismatch"
		FAIL_COUNT=$((FAIL_COUNT + 1))
	fi

	teardown
}

test_valid_range() {
	echo ""
	echo "=== Test: valid range ==="
	setup
	echo "8000-8010" > "$PORT_RULES_FILE"

	run_generate
	assert_success_with_frontends 1 "range 8000-8010 generates 1 frontend" "$_last_rc"

	TEST_NUM=$((TEST_NUM + 1))
	if grep -q 'bind 10.0.0.2:8000-8010' "$HAPROXY_CFG_FILE"; then
		echo "  PASS [${TEST_NUM}] frontend binds to correct range"
		PASS_COUNT=$((PASS_COUNT + 1))
	else
		echo "  FAIL [${TEST_NUM}] frontend bind range mismatch"
		FAIL_COUNT=$((FAIL_COUNT + 1))
	fi

	teardown
}

test_multiple_valid_rules() {
	echo ""
	echo "=== Test: multiple valid rules ==="
	setup
	printf '80\n443\n8000-8010\n9000-9100\n' > "$PORT_RULES_FILE"

	run_generate
	assert_success_with_frontends 4 "4 valid rules generate 4 frontends" "$_last_rc"

	teardown
}

test_mixed_ports_and_ranges() {
	echo ""
	echo "=== Test: mixed single ports and ranges ==="
	setup
	printf '22\n80\n443\n8000-9000\n' > "$PORT_RULES_FILE"

	run_generate
	assert_success_with_frontends 4 "mixed ports/ranges generate 4 frontends" "$_last_rc"

	teardown
}

test_non_numeric_port() {
	echo ""
	echo "=== Test: non-numeric port ==="
	setup
	echo "abc" > "$PORT_RULES_FILE"
	local original="${TEST_DIR}/original.bak"
	cp "$PORT_RULES_FILE" "$original"

	run_generate
	assert_fail_with_msg "not a valid port" "non-numeric port rejected" "$_last_rc" "$_last_err"
	assert_rules_unchanged "port-rules preserved on error" "$original"

	teardown
}

test_port_zero() {
	echo ""
	echo "=== Test: port 0 ==="
	setup
	echo "0" > "$PORT_RULES_FILE"
	local original="${TEST_DIR}/original.bak"
	cp "$PORT_RULES_FILE" "$original"

	run_generate
	assert_fail_with_msg "not a valid port" "port 0 rejected" "$_last_rc" "$_last_err"
	assert_rules_unchanged "port-rules preserved on error" "$original"

	teardown
}

test_port_too_large() {
	echo ""
	echo "=== Test: port > 65535 ==="
	setup
	echo "70000" > "$PORT_RULES_FILE"
	local original="${TEST_DIR}/original.bak"
	cp "$PORT_RULES_FILE" "$original"

	run_generate
	assert_fail_with_msg "not a valid port" "port 70000 rejected" "$_last_rc" "$_last_err"
	assert_rules_unchanged "port-rules preserved on error" "$original"

	teardown
}

test_reversed_range() {
	echo ""
	echo "=== Test: reversed range ==="
	setup
	echo "8080-8000" > "$PORT_RULES_FILE"
	local original="${TEST_DIR}/original.bak"
	cp "$PORT_RULES_FILE" "$original"

	run_generate
	assert_fail_with_msg "reversed range" "reversed range 8080-8000 rejected" "$_last_rc" "$_last_err"
	assert_rules_unchanged "port-rules preserved on error" "$original"

	teardown
}

test_duplicate_single_port() {
	echo ""
	echo "=== Test: duplicate single port ==="
	setup
	printf '8080\n8080\n' > "$PORT_RULES_FILE"
	local original="${TEST_DIR}/original.bak"
	cp "$PORT_RULES_FILE" "$original"

	run_generate
	assert_fail_with_msg "duplicate" "duplicate port 8080 rejected" "$_last_rc" "$_last_err"
	assert_rules_unchanged "port-rules preserved on error" "$original"

	teardown
}

test_overlapping_ranges() {
	echo ""
	echo "=== Test: overlapping ranges ==="
	setup
	printf '8000-8100\n8050-8200\n' > "$PORT_RULES_FILE"
	local original="${TEST_DIR}/original.bak"
	cp "$PORT_RULES_FILE" "$original"

	run_generate
	assert_fail_with_msg "overlaps" "overlapping ranges rejected" "$_last_rc" "$_last_err"
	assert_rules_unchanged "port-rules preserved on error" "$original"

	teardown
}

test_single_port_inside_range() {
	echo ""
	echo "=== Test: single port overlapping range ==="
	setup
	printf '8000-8100\n8050\n' > "$PORT_RULES_FILE"
	local original="${TEST_DIR}/original.bak"
	cp "$PORT_RULES_FILE" "$original"

	run_generate
	assert_fail_with_msg "overlaps" "single port inside range rejected" "$_last_rc" "$_last_err"
	assert_rules_unchanged "port-rules preserved on error" "$original"

	teardown
}

test_adjacent_ranges_ok() {
	echo ""
	echo "=== Test: adjacent (non-overlapping) ranges ==="
	setup
	printf '8000-8050\n8051-8100\n' > "$PORT_RULES_FILE"

	run_generate
	assert_success_with_frontends 2 "adjacent ranges both accepted" "$_last_rc"

	teardown
}

test_comments_and_empty_lines() {
	echo ""
	echo "=== Test: comments and empty lines ==="
	setup
	printf '# This is a comment\n\n8080\n   \n# Another comment\n9090\n' > "$PORT_RULES_FILE"

	run_generate
	assert_success_with_frontends 2 "comments/blanks skipped, 2 valid rules" "$_last_rc"

	teardown
}

test_empty_rules_file() {
	echo ""
	echo "=== Test: empty rules file ==="
	setup
	touch "$PORT_RULES_FILE"

	run_generate
	assert_fail_with_msg "Can't find rules" "empty file rejected" "$_last_rc" "$_last_err"

	teardown
}

test_only_comments() {
	echo ""
	echo "=== Test: only comments ==="
	setup
	printf '# just a comment\n# another one\n' > "$PORT_RULES_FILE"

	run_generate
	assert_fail_with_msg "Can't find rules" "comments-only file rejected" "$_last_rc" "$_last_err"

	teardown
}

test_mixed_valid_and_invalid() {
	echo ""
	echo "=== Test: mixed valid and invalid rules ==="
	setup
	printf '8080\nabc\n9090\n' > "$PORT_RULES_FILE"
	local original="${TEST_DIR}/original.bak"
	cp "$PORT_RULES_FILE" "$original"

	run_generate
	assert_fail_with_msg "not a valid port" "invalid line among valid ones fails entire file" "$_last_rc" "$_last_err"
	assert_rules_unchanged "port-rules preserved on mixed error" "$original"

	# Verify no frontends were generated
	TEST_NUM=$((TEST_NUM + 1))
	if [ ! -f "$HAPROXY_CFG_FILE" ] || [ ! -s "$HAPROXY_CFG_FILE" ]; then
		echo "  PASS [${TEST_NUM}] no config generated on error"
		PASS_COUNT=$((PASS_COUNT + 1))
	else
		local fc
		fc=$(grep -c 'frontend proxy-' "$HAPROXY_CFG_FILE" 2>/dev/null || echo 0)
		if [ "$fc" -eq 0 ]; then
			echo "  PASS [${TEST_NUM}] no frontends generated on error"
			PASS_COUNT=$((PASS_COUNT + 1))
		else
			echo "  FAIL [${TEST_NUM}] config was partially generated on error (${fc} frontends)"
			FAIL_COUNT=$((FAIL_COUNT + 1))
		fi
	fi

	teardown
}

test_range_including_invalid_port() {
	echo ""
	echo "=== Test: range with invalid end port ==="
	setup
	echo "80-70000" > "$PORT_RULES_FILE"
	local original="${TEST_DIR}/original.bak"
	cp "$PORT_RULES_FILE" "$original"

	run_generate
	assert_fail_with_msg "not a valid port" "range with bad end port rejected" "$_last_rc" "$_last_err"
	assert_rules_unchanged "port-rules preserved on error" "$original"

	teardown
}

test_leading_zeros() {
	echo ""
	echo "=== Test: leading zeros in port ==="
	setup
	echo "08080" > "$PORT_RULES_FILE"

	run_generate
	assert_success_with_frontends 1 "port with leading zeros accepted (normalized)" "$_last_rc"

	# Check that the normalized port is in the config
	TEST_NUM=$((TEST_NUM + 1))
	if grep -q 'bind 10.0.0.2:8080' "$HAPROXY_CFG_FILE"; then
		echo "  PASS [${TEST_NUM}] leading zeros stripped in config"
		PASS_COUNT=$((PASS_COUNT + 1))
	else
		echo "  FAIL [${TEST_NUM}] leading zeros not properly stripped"
		FAIL_COUNT=$((FAIL_COUNT + 1))
	fi

	teardown
}

test_too_many_dashes() {
	echo ""
	echo "=== Test: too many dashes ==="
	setup
	echo "80-90-100" > "$PORT_RULES_FILE"
	local original="${TEST_DIR}/original.bak"
	cp "$PORT_RULES_FILE" "$original"

	run_generate
	assert_fail_with_msg "invalid (format|range)" "too many dashes rejected" "$_last_rc" "$_last_err"
	assert_rules_unchanged "port-rules preserved on error" "$original"

	teardown
}

test_port_rules_rewritten_on_success() {
	echo ""
	echo "=== Test: port-rules rewritten on success ==="
	setup
	printf '8080\n9090\n' > "$PORT_RULES_FILE"

	run_generate
	TEST_NUM=$((TEST_NUM + 1))
	if [ "$_last_rc" -eq 0 ]; then
		# Check that port-rules now has header comments
		if grep -q "# You can config" "$PORT_RULES_FILE" && \
		   grep -q "8080" "$PORT_RULES_FILE" && \
		   grep -q "9090" "$PORT_RULES_FILE"; then
			echo "  PASS [${TEST_NUM}] port-rules rewritten with header + rules"
			PASS_COUNT=$((PASS_COUNT + 1))
		else
			echo "  FAIL [${TEST_NUM}] port-rules not properly rewritten"
			FAIL_COUNT=$((FAIL_COUNT + 1))
		fi
	else
		echo "  FAIL [${TEST_NUM}] generate_config failed (rc=$_last_rc)"
		FAIL_COUNT=$((FAIL_COUNT + 1))
	fi

	teardown
}

test_same_port_in_range_boundary() {
	echo ""
	echo "=== Test: single port same as range boundary ==="
	setup
	printf '8000-8100\n8000\n' > "$PORT_RULES_FILE"
	local original="${TEST_DIR}/original.bak"
	cp "$PORT_RULES_FILE" "$original"

	run_generate
	assert_fail_with_msg "overlaps|duplicate" "port at range boundary rejected" "$_last_rc" "$_last_err"
	assert_rules_unchanged "port-rules preserved on error" "$original"

	teardown
}

# ---------------------------------------------------------------
# Test cases — ovz-bbr-installer.sh validate_port_rule()
# ---------------------------------------------------------------

test_installer_validate_single() {
	echo ""
	echo "=== Test: installer validate_port_rule — single port ==="
	setup

	TEST_NUM=$((TEST_NUM + 1))
	if validate_port_rule "8080"; then
		echo "  PASS [${TEST_NUM}] single port 8080 accepted"
		PASS_COUNT=$((PASS_COUNT + 1))
	else
		echo "  FAIL [${TEST_NUM}] single port 8080 rejected"
		FAIL_COUNT=$((FAIL_COUNT + 1))
	fi

	teardown
}

test_installer_validate_range() {
	echo ""
	echo "=== Test: installer validate_port_rule — valid range ==="
	setup

	TEST_NUM=$((TEST_NUM + 1))
	if validate_port_rule "8000-8010"; then
		echo "  PASS [${TEST_NUM}] range 8000-8010 accepted"
		PASS_COUNT=$((PASS_COUNT + 1))
	else
		echo "  FAIL [${TEST_NUM}] range 8000-8010 rejected"
		FAIL_COUNT=$((FAIL_COUNT + 1))
	fi

	teardown
}

test_installer_validate_reversed() {
	echo ""
	echo "=== Test: installer validate_port_rule — reversed range ==="
	setup

	TEST_NUM=$((TEST_NUM + 1))
	if validate_port_rule "8010-8000"; then
		echo "  FAIL [${TEST_NUM}] reversed range 8010-8000 accepted (should reject)"
		FAIL_COUNT=$((FAIL_COUNT + 1))
	else
		echo "  PASS [${TEST_NUM}] reversed range 8010-8000 rejected"
		PASS_COUNT=$((PASS_COUNT + 1))
	fi

	teardown
}

test_installer_validate_nonnumeric() {
	echo ""
	echo "=== Test: installer validate_port_rule — non-numeric ==="
	setup

	TEST_NUM=$((TEST_NUM + 1))
	if validate_port_rule "abc"; then
		echo "  FAIL [${TEST_NUM}] non-numeric 'abc' accepted (should reject)"
		FAIL_COUNT=$((FAIL_COUNT + 1))
	else
		echo "  PASS [${TEST_NUM}] non-numeric 'abc' rejected"
		PASS_COUNT=$((PASS_COUNT + 1))
	fi

	teardown
}

test_installer_validate_out_of_range() {
	echo ""
	echo "=== Test: installer validate_port_rule — out of range ==="
	setup

	TEST_NUM=$((TEST_NUM + 1))
	if validate_port_rule "70000"; then
		echo "  FAIL [${TEST_NUM}] port 70000 accepted (should reject)"
		FAIL_COUNT=$((FAIL_COUNT + 1))
	else
		echo "  PASS [${TEST_NUM}] port 70000 rejected"
		PASS_COUNT=$((PASS_COUNT + 1))
	fi

	teardown
}

test_installer_validate_zero() {
	echo ""
	echo "=== Test: installer validate_port_rule — port 0 ==="
	setup

	TEST_NUM=$((TEST_NUM + 1))
	if validate_port_rule "0"; then
		echo "  FAIL [${TEST_NUM}] port 0 accepted (should reject)"
		FAIL_COUNT=$((FAIL_COUNT + 1))
	else
		echo "  PASS [${TEST_NUM}] port 0 rejected"
		PASS_COUNT=$((PASS_COUNT + 1))
	fi

	teardown
}

test_installer_validate_empty() {
	echo ""
	echo "=== Test: installer validate_port_rule — empty input ==="
	setup

	TEST_NUM=$((TEST_NUM + 1))
	if validate_port_rule ""; then
		echo "  FAIL [${TEST_NUM}] empty input accepted (should reject)"
		FAIL_COUNT=$((FAIL_COUNT + 1))
	else
		echo "  PASS [${TEST_NUM}] empty input rejected"
		PASS_COUNT=$((PASS_COUNT + 1))
	fi

	teardown
}

# ---------------------------------------------------------------
# Run all tests
# ---------------------------------------------------------------

echo "=============================================="
echo " Port Rules Validation — Regression Tests"
echo "=============================================="

# haproxy-lkl.sh generate_config tests
test_single_port
test_valid_range
test_multiple_valid_rules
test_mixed_ports_and_ranges
test_non_numeric_port
test_port_zero
test_port_too_large
test_reversed_range
test_duplicate_single_port
test_overlapping_ranges
test_single_port_inside_range
test_adjacent_ranges_ok
test_same_port_in_range_boundary
test_comments_and_empty_lines
test_empty_rules_file
test_only_comments
test_mixed_valid_and_invalid
test_range_including_invalid_port
test_leading_zeros
test_too_many_dashes
test_port_rules_rewritten_on_success

# ovz-bbr-installer.sh validate_port_rule tests
test_installer_validate_single
test_installer_validate_range
test_installer_validate_reversed
test_installer_validate_nonnumeric
test_installer_validate_out_of_range
test_installer_validate_zero
test_installer_validate_empty

echo ""
echo "=============================================="
TOTAL=$((PASS_COUNT + FAIL_COUNT))
echo " Results: ${PASS_COUNT}/${TOTAL} passed, ${FAIL_COUNT} failed"
echo "=============================================="

if [ "$FAIL_COUNT" -gt 0 ]; then
	exit 1
fi
exit 0
