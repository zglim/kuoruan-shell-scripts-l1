#!/bin/sh
#
# instance_list 功能回归测试
#
# 运行方式: sh kcptun/test_instance_list.sh
#
# 测试场景:
#   1. 单实例 — 验证正常输出包含关键字段
#   2. 多实例 — 验证所有实例都被列出
#   3. 配置缺失 — 验证缺少 JSON 文件时标注 [配置缺失]
#   4. 配置损坏 — 验证非法 JSON 时标注 [配置损坏]
#   5. 默认实例编号 — 验证 kcptun.conf 映射到 ID=""(即 kcptun)
#

set -u

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TEST_ROOT=""
PASS_COUNT=0
FAIL_COUNT=0

# ======================== 测试工具函数 ========================

assert_contains() {
    local output="$1"
    local expected="$2"
    local desc="$3"
    if echo "$output" | grep -qF "$expected"; then
        echo "  PASS: ${desc}"
        PASS_COUNT=$((PASS_COUNT + 1))
    else
        echo "  FAIL: ${desc}"
        echo "        期望包含: '${expected}'"
        echo "        实际输出: $(echo "$output" | head -5)"
        FAIL_COUNT=$((FAIL_COUNT + 1))
    fi
}

assert_not_contains() {
    local output="$1"
    local unexpected="$2"
    local desc="$3"
    if ! echo "$output" | grep -qF "$unexpected"; then
        echo "  PASS: ${desc}"
        PASS_COUNT=$((PASS_COUNT + 1))
    else
        echo "  FAIL: ${desc}"
        echo "        不应包含: '${unexpected}'"
        FAIL_COUNT=$((FAIL_COUNT + 1))
    fi
}

# ======================== 环境准备 ========================

setup() {
    TEST_ROOT="$(mktemp -d)"
    export KCPTUN_INSTALL_DIR="${TEST_ROOT}/kcptun_install"
    mkdir -p "$KCPTUN_INSTALL_DIR"
    mkdir -p "${TEST_ROOT}/supervisor_conf_d"
    mkdir -p "${TEST_ROOT}/bin"

    # 创建 jq 包装器: 优先用系统 jq, 否则用脚本自带的 JQ_BIN 路径
    if command -v jq >/dev/null 2>&1; then
        JQ_BIN="$(command -v jq)"
    else
        # 如果系统没有 jq, 尝试安装
        if command -v apt-get >/dev/null 2>&1; then
            apt-get install -y -q jq >/dev/null 2>&1 || true
        elif command -v yum >/dev/null 2>&1; then
            yum install -y -q jq >/dev/null 2>&1 || true
        fi
        if command -v jq >/dev/null 2>&1; then
            JQ_BIN="$(command -v jq)"
        else
            echo "SKIP: jq 不可用, 无法运行测试"
            teardown
            exit 0
        fi
    fi
    export JQ_BIN

    # 确保 JQ_BIN 在脚本期望的路径存在
    mkdir -p "$(dirname "$JQ_BIN")" 2>/dev/null || true
    if [ ! -f "${KCPTUN_INSTALL_DIR}/bin/jq" ]; then
        mkdir -p "${KCPTUN_INSTALL_DIR}/bin"
        ln -sf "$JQ_BIN" "${KCPTUN_INSTALL_DIR}/bin/jq" 2>/dev/null || true
    fi
}

teardown() {
    if [ -n "$TEST_ROOT" ] && [ -d "$TEST_ROOT" ]; then
        rm -rf "$TEST_ROOT"
    fi
}

# 创建模拟的 supervisorctl (始终返回 NOT_FOUND, 因为我们没有真实 supervisor)
create_mock_supervisorctl() {
    local mock_bin="${TEST_ROOT}/mock_bin"
    mkdir -p "$mock_bin"
    cat > "${mock_bin}/supervisorctl" <<'MOCK_EOF'
#!/bin/sh
echo "$@ No such process"
exit 0
MOCK_EOF
    chmod +x "${mock_bin}/supervisorctl"

    # 如果系统没有 rev, 提供一个 fallback (MSYS2/Git Bash 环境)
    if ! command -v rev >/dev/null 2>&1; then
        cat > "${mock_bin}/rev" <<'REV_EOF'
#!/bin/bash
while IFS= read -r line || [ -n "$line" ]; do
    printf '%s\n' "$line" | awk '{n=split($0,a,""); for(i=n;i>=1;i--) printf "%s",a[i]; print ""}'
done
REV_EOF
        chmod +x "${mock_bin}/rev"
    fi

    export PATH="${mock_bin}:$PATH"
}

# 清空 supervisor 配置目录和 kcptun 安装目录中的 JSON
reset_env() {
    rm -f "${TEST_ROOT}/supervisor_conf_d/"*.conf
    rm -f "${KCPTUN_INSTALL_DIR}/"*.json
}

# ======================== 提取被测函数 ========================
# 从 kcptun.sh 中提取 instance_list、get_supervisor_status、
# get_instance_count 以及所需常量, 避免整文件 source 触发 clear / banner / exit

extract_functions() {
    cat > "${TEST_ROOT}/functions.sh" <<'FUNC_EOF'
#!/bin/sh

# 复现脚本中的关键常量
KCPTUN_INSTALL_DIR="${KCPTUN_INSTALL_DIR:-/usr/local/kcptun}"
JQ_BIN="${JQ_BIN:-${KCPTUN_INSTALL_DIR}/bin/jq}"

# 判断命令是否存在
command_exists() {
    command -v "$@" >/dev/null 2>&1
}

# 判断输入内容是否为数字
is_number() {
    expr "$1" + 1 >/dev/null 2>&1
}

# 安装 jq 的 stub (测试环境中已有 jq, 直接返回)
install_jq() {
    :
}

# pre_ckeck 的 stub (跳过 root 和安装检查)
pre_ckeck() {
    :
}

# 覆写: 使用测试目录
get_instance_count() {
    local conf_dir="${TEST_SUPERVISOR_CONF_DIR:-/etc/supervisor/conf.d}"
    if [ -d "$conf_dir" ]; then
        ls -l "$conf_dir" | grep "^-" | awk '{print $9}' | grep -cE "^kcptun[0-9]*\.conf$"
    else
        echo "0"
    fi
}

FUNC_EOF

    # 追加 get_supervisor_status 和 instance_list 函数定义,
    # 但把 /etc/supervisor/conf.d 替换为测试目录
    sed -n '/^# 获取实例的 supervisor 运行状态$/,/^}$/p' "${SCRIPT_DIR}/kcptun.sh" >> "${TEST_ROOT}/functions.sh"
    echo "" >> "${TEST_ROOT}/functions.sh"
    sed -n '/^# 查看所有实例列表$/,/^}$/p' "${SCRIPT_DIR}/kcptun.sh" \
        | sed "s|/etc/supervisor/conf.d|\${TEST_SUPERVISOR_CONF_DIR:-/etc/supervisor/conf.d}|g" \
        >> "${TEST_ROOT}/functions.sh"

    export TEST_SUPERVISOR_CONF_DIR="${TEST_ROOT}/supervisor_conf_d"
}

# ======================== 测试用例 ========================

test_single_instance() {
    echo "=== 测试1: 单实例 ==="
    reset_env

    # 创建 kcptun.conf (默认实例, ID 为空字符串)
    cat > "${TEST_ROOT}/supervisor_conf_d/kcptun.conf" <<EOF
[program:kcptun]
user=kcptun
command=/usr/local/kcptun/server_linux_amd64 -c /usr/local/kcptun/server-config.json
EOF

    cat > "${KCPTUN_INSTALL_DIR}/server-config.json" <<EOF
{
  "listen": ":29900",
  "target": "127.0.0.1:12984",
  "key": "very fast",
  "crypt": "aes"
}
EOF

    local output=""
    output="$(. "${TEST_ROOT}/functions.sh" && instance_list 2>&1)"

    assert_contains "$output" "kcptun" "输出包含实例名 kcptun"
    assert_contains "$output" "29900" "输出包含监听端口 29900"
    assert_contains "$output" "127.0.0.1:12984" "输出包含目标地址"
    assert_contains "$output" "1 个" "输出显示共 1 个实例"
    assert_not_contains "$output" "[配置缺失]" "正常实例不应标记配置缺失"
    assert_not_contains "$output" "[配置损坏]" "正常实例不应标记配置损坏"
}

test_multi_instance() {
    echo "=== 测试2: 多实例 ==="
    reset_env

    # 实例 1 (默认)
    cat > "${TEST_ROOT}/supervisor_conf_d/kcptun.conf" <<EOF
[program:kcptun]
user=kcptun
EOF
    cat > "${KCPTUN_INSTALL_DIR}/server-config.json" <<EOF
{"listen": ":29900", "target": "127.0.0.1:12984"}
EOF

    # 实例 2
    cat > "${TEST_ROOT}/supervisor_conf_d/kcptun2.conf" <<EOF
[program:kcptun2]
user=kcptun
EOF
    cat > "${KCPTUN_INSTALL_DIR}/server-config2.json" <<EOF
{"listen": ":30000", "target": "10.0.0.1:8080"}
EOF

    # 实例 3
    cat > "${TEST_ROOT}/supervisor_conf_d/kcptun3.conf" <<EOF
[program:kcptun3]
user=kcptun
EOF
    cat > "${KCPTUN_INSTALL_DIR}/server-config3.json" <<EOF
{"listen": ":30001-30010", "target": "192.168.1.1:443"}
EOF

    local output=""
    output="$(. "${TEST_ROOT}/functions.sh" && instance_list 2>&1)"

    assert_contains "$output" "3 个" "输出显示共 3 个实例"
    assert_contains "$output" "kcptun2" "输出包含实例 kcptun2"
    assert_contains "$output" "kcptun3" "输出包含实例 kcptun3"
    assert_contains "$output" "29900" "输出包含实例1端口 29900"
    assert_contains "$output" "30000" "输出包含实例2端口 30000"
    assert_contains "$output" "10.0.0.1:8080" "输出包含实例2目标"
    assert_contains "$output" "192.168.1.1:443" "输出包含实例3目标"
    assert_contains "$output" "LISTEN_PORT" "输出包含表头"
}

test_missing_config() {
    echo "=== 测试3: 配置缺失 ==="
    reset_env

    # supervisor 配置存在, 但 JSON 文件不存在
    cat > "${TEST_ROOT}/supervisor_conf_d/kcptun.conf" <<EOF
[program:kcptun]
user=kcptun
EOF
    # 不创建 server-config.json

    # 同时创建一个正常实例确保不会整体崩溃
    cat > "${TEST_ROOT}/supervisor_conf_d/kcptun2.conf" <<EOF
[program:kcptun2]
user=kcptun
EOF
    cat > "${KCPTUN_INSTALL_DIR}/server-config2.json" <<EOF
{"listen": ":30000", "target": "10.0.0.1:8080"}
EOF

    local output=""
    output="$(. "${TEST_ROOT}/functions.sh" && instance_list 2>&1)"

    assert_contains "$output" "[配置缺失]" "缺失配置实例应标记 [配置缺失]"
    assert_contains "$output" "30000" "正常实例仍应显示端口"
    assert_contains "$output" "10.0.0.1:8080" "正常实例仍应显示目标"
    assert_contains "$output" "2 个" "输出显示共 2 个实例"
}

test_corrupted_config() {
    echo "=== 测试4: 配置损坏 ==="
    reset_env

    cat > "${TEST_ROOT}/supervisor_conf_d/kcptun.conf" <<EOF
[program:kcptun]
user=kcptun
EOF
    # 写入损坏的 JSON
    echo "this is not valid json {{{" > "${KCPTUN_INSTALL_DIR}/server-config.json"

    # 同时创建一个正常实例
    cat > "${TEST_ROOT}/supervisor_conf_d/kcptun2.conf" <<EOF
[program:kcptun2]
user=kcptun
EOF
    cat > "${KCPTUN_INSTALL_DIR}/server-config2.json" <<EOF
{"listen": ":30000", "target": "10.0.0.1:8080"}
EOF

    local output=""
    output="$(. "${TEST_ROOT}/functions.sh" && instance_list 2>&1)"

    assert_contains "$output" "[配置损坏]" "损坏配置实例应标记 [配置损坏]"
    assert_contains "$output" "30000" "正常实例仍应显示端口"
    assert_contains "$output" "2 个" "输出显示共 2 个实例"
}

test_default_instance_id() {
    echo "=== 测试5: 默认实例编号 (kcptun.conf → ID 为空) ==="
    reset_env

    cat > "${TEST_ROOT}/supervisor_conf_d/kcptun.conf" <<EOF
[program:kcptun]
user=kcptun
EOF
    cat > "${KCPTUN_INSTALL_DIR}/server-config.json" <<EOF
{"listen": ":29900", "target": "127.0.0.1:12984"}
EOF

    local output=""
    output="$(. "${TEST_ROOT}/functions.sh" && instance_list 2>&1)"

    # 默认实例的名称列应为 "kcptun" (不带数字)
    assert_contains "$output" "kcptun" "默认实例名应为 kcptun"
    assert_not_contains "$output" "kcptun1" "默认实例不应显示为 kcptun1"
    assert_contains "$output" "29900" "默认实例端口应正确显示"
}

test_no_instances() {
    echo "=== 测试6: 无实例 ==="
    reset_env

    local output=""
    output="$(. "${TEST_ROOT}/functions.sh" && instance_list 2>&1)"

    assert_contains "$output" "未找到任何 Kcptun 实例" "无实例时应提示"
}

test_port_range() {
    echo "=== 测试7: 端口范围格式 ==="
    reset_env

    cat > "${TEST_ROOT}/supervisor_conf_d/kcptun.conf" <<EOF
[program:kcptun]
user=kcptun
EOF
    cat > "${KCPTUN_INSTALL_DIR}/server-config.json" <<EOF
{"listen": ":30000-35000", "target": "127.0.0.1:12984"}
EOF

    local output=""
    output="$(. "${TEST_ROOT}/functions.sh" && instance_list 2>&1)"

    assert_contains "$output" "30000-35000" "端口范围应原样展示"
    assert_contains "$output" "127.0.0.1:12984" "目标地址应正确显示"
}

# ======================== 主流程 ========================

main() {
    echo "============================================"
    echo "  instance_list 回归测试"
    echo "============================================"
    echo ""

    setup
    create_mock_supervisorctl
    extract_functions

    test_single_instance
    test_multi_instance
    test_missing_config
    test_corrupted_config
    test_default_instance_id
    test_no_instances
    test_port_range

    teardown

    echo ""
    echo "============================================"
    echo "  测试结果: ${PASS_COUNT} 通过, ${FAIL_COUNT} 失败"
    echo "============================================"

    if [ "$FAIL_COUNT" -gt 0 ]; then
        exit 1
    fi
    exit 0
}

main
