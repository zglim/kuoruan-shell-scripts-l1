#!/bin/sh

: <<-'EOF'
Copyright 2017 Xingwang Liao <kuoruan@gmail.com>
Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at
	http://www.apache.org/licenses/LICENSE-2.0
Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
EOF

INTERFACE='venet0'
HAPROXY_LKL_DIR='/usr/local/haproxy-lkl'
LKL_TAP_NAME='lkl'
LKL_IN_CHAIN_NAME='LKL_IN'

HAPROXY_CFG_FILE="${HAPROXY_LKL_DIR}/etc/haproxy.cfg"
PIDFILE=
LOGFILE='/dev/null'

RETVAL=0

usage() {
	cat >&2 <<-EOF
	Usage: $(basename $0) [options]

	Valid options are:

	    -p <pidfile>        Writes pid to this file
	    -l <logfile>        Writes log to this file
	    -c                  Clear haproxy-lkl iptables rules
	    -h                  Show this help message
	EOF
	exit $1
}

command_exists() {
	command -v "$@" >/dev/null 2>&1
}

make_file_dir() {
	local file="$1"
	local dir="$(dirname $file)"
	if [ ! -d "$dir" ]; then
		mkdir -p "$dir" 2>/dev/null
	fi

	touch "$file" 2>/dev/null
}

pre_check() {
	if [ -z "$INTERFACE" ]; then
		cat >&2 <<-EOF
		Error: Please set your network interface first.
		    * Edit $0 and set INTERFACE at the top.
		EOF
		exit 1
	fi

	if [ -z "$HAPROXY_LKL_DIR" ]; then
		cat >&2 <<-EOF
		Error: Please set your haproxy lkl install dir first.
		    * Edit $0 and set HAPROXY_LKL_DIR at the top.
		    * Default is /usr/local/haproxy-lkl
		EOF
		exit 1
	fi

	notice_wrong_interface() {
		cat >&2 <<-EOF
		Error: You have set a wrong network interface.
		    * Edit $0 and reset the INTERFACE at the top.
		EOF
		exit 1
	}

	if command_exists ip; then
		if ! ( ip -o link show | grep -q "$INTERFACE" ); then
			notice_wrong_interface
		fi
	elif command_exists ifconfig; then
		if ! ( ifconfig -s | grep -q "$INTERFACE" ); then
			notice_wrong_interface
		fi
	else
		cat >&2 <<-'EOF'
		Error: Can't find command ip or ifconfig.
		Please install first.
		EOF
		exit 1
	fi

	if ! command_exists iptables; then
		cat >&2 <<-'EOF'
		Error: Can't find iptables.
		Please install first.
		EOF
		exit 1
	fi
}

clear_iptables_rules() {
	iptables -t nat -D PREROUTING -i ${INTERFACE} -j ${LKL_IN_CHAIN_NAME} 2>/dev/null

	iptables -t nat -F ${LKL_IN_CHAIN_NAME} 2>/dev/null
	iptables -t nat -X ${LKL_IN_CHAIN_NAME} 2>/dev/null
}

set_network() {
	if ( command_exists ip && ip tuntap >/dev/null 2>&1 ); then
		ip tuntap del dev ${LKL_TAP_NAME} mode tap 2>/dev/null
		ip tuntap add dev ${LKL_TAP_NAME} mode tap 2>/dev/null
	elif command_exists tunctl; then
		tunctl -d ${LKL_TAP_NAME} >/dev/null 2>&1
		tunctl -t ${LKL_TAP_NAME} -u haproxy >/dev/null 2>&1
	else
		cat >&2 <<-'EOF'
		Error: Can't find command ip (with tuntap) or tunctl.
		Please install first.
		EOF
		exit 1
	fi

	if command_exists ip; then
		ip addr add dev ${LKL_TAP_NAME} 10.0.0.1/24 2>/dev/null
		ip link set dev ${LKL_TAP_NAME} up 2>/dev/null
	elif command_exists ifconfig; then
		ifconfig ${LKL_TAP_NAME} 10.0.0.1 netmask 255.255.255.0 up
	fi

	clear_iptables_rules

	iptables -P FORWARD ACCEPT 2>/dev/null

	iptables -t nat -N ${LKL_IN_CHAIN_NAME} 2>/dev/null
	iptables -t nat -A PREROUTING -i ${INTERFACE} -j ${LKL_IN_CHAIN_NAME} 2>/dev/null
}

generate_config() {
	local port_rules_file="${HAPROXY_LKL_DIR}/etc/port-rules"

	if [ ! -r "$port_rules_file" ]; then
		cat >&2 <<-EOF
		Error: Can't read port rules file:
		    ${port_rules_file}
		Please check.
		EOF
		return 1
	fi

	local port_rule_lines
	port_rule_lines="$(grep -v '^[[:space:]]*#' "$port_rules_file" | \
		sed 's/[[:space:]]//g' | sed '/^$/d' 2>/dev/null)"

	if [ -z "$port_rule_lines" ]; then
		cat >&2 <<-EOF
		Error: Can't find rules in your port rules file:
		    ${port_rules_file}
		Please check.
		EOF
		return 1
	fi

	# --- Phase 1: validate all rules before generating anything ---
	local errors=""
	local rule_count=0
	local line_num=0

	# Check whether two ranges [s1,e1] and [s2,e2] overlap
	ranges_overlap() {
		[ "$1" -le "$4" ] && [ "$3" -le "$2" ]
	}

	# Validate a single port number (integer in 1..65535)
	is_valid_port() {
		local p="$1"
		[ -z "$p" ] && return 1
		# Must be all digits
		case "$p" in
			*[!0-9]*) return 1 ;;
			'') return 1 ;;
		esac
		# Strip leading zeros for numeric comparison
		local stripped
		stripped=$(echo "$p" | sed 's/^0*\([0-9]\)/\1/')
		[ "$stripped" -ge 1 ] 2>/dev/null && [ "$stripped" -le 65535 ] 2>/dev/null
	}

	for line in $port_rule_lines; do
		line_num=$((line_num + 1))

		# --- format check: must be N or N-M ---
		local start_port end_port
		case "$line" in
			*-*-*-*)
				errors="${errors}  Line ${line_num}: '${line}' - invalid format, too many dashes\n"
				continue
				;;
			*-*-*)
				# Possible range N-M, but also catch leading/trailing dashes like -80 or 80-
				start_port=$(echo "$line" | cut -d '-' -f1)
				end_port=$(echo "$line" | cut -d '-' -f2)
				if [ -z "$start_port" ] || [ -z "$end_port" ]; then
					errors="${errors}  Line ${line_num}: '${line}' - invalid range format (use N or N-M)\n"
					continue
				fi
				;;
			*-*)
				# Exactly one dash
				start_port=$(echo "$line" | cut -d '-' -f1)
				end_port=$(echo "$line" | cut -d '-' -f2)
				if [ -z "$start_port" ] || [ -z "$end_port" ]; then
					errors="${errors}  Line ${line_num}: '${line}' - invalid range format (use N or N-M)\n"
					continue
				fi
				;;
			*)
				# Single port
				start_port="$line"
				end_port=""
				;;
		esac

		# --- validate port number(s) ---
		if ! is_valid_port "$start_port"; then
			errors="${errors}  Line ${line_num}: '${line}' - '${start_port}' is not a valid port number (must be 1-65535)\n"
			continue
		fi
		# Normalize: strip leading zeros
		start_port=$(echo "$start_port" | sed 's/^0*\([0-9]\)/\1/')

		if [ -n "$end_port" ]; then
			if ! is_valid_port "$end_port"; then
				errors="${errors}  Line ${line_num}: '${line}' - '${end_port}' is not a valid port number (must be 1-65535)\n"
				continue
			fi
			end_port=$(echo "$end_port" | sed 's/^0*\([0-9]\)/\1/')
		else
			end_port="$start_port"
		fi

		# --- reverse range check ---
		if [ "$start_port" -gt "$end_port" ]; then
			errors="${errors}  Line ${line_num}: '${line}' - reversed range (start ${start_port} > end ${end_port})\n"
			continue
		fi

		# --- duplicate / overlap check against already accepted rules ---
		local overlap_found=0
		local j=1
		while [ "$j" -le "$rule_count" ]; do
			local existing
			eval "existing=\$vrule_${j}"
			local es ee
			case "$existing" in
				*-*)
					es=$(echo "$existing" | cut -d '-' -f1)
					ee=$(echo "$existing" | cut -d '-' -f2)
					;;
				*)
					es="$existing"
					ee="$existing"
					;;
			esac
			if ranges_overlap "$start_port" "$end_port" "$es" "$ee"; then
				if [ "$start_port" = "$end_port" ] && [ "$es" = "$ee" ] && [ "$start_port" = "$es" ]; then
					errors="${errors}  Line ${line_num}: '${line}' - duplicate port ${start_port} (already in line with rule '${existing}')\n"
				else
					errors="${errors}  Line ${line_num}: '${line}' - overlaps with existing rule '${existing}'\n"
				fi
				overlap_found=1
				break
			fi
			j=$((j + 1))
		done

		if [ "$overlap_found" -eq 1 ]; then
			continue
		fi

		# --- rule accepted ---
		rule_count=$((rule_count + 1))
		if [ "$start_port" = "$end_port" ]; then
			eval "vrule_${rule_count}=\"${start_port}\""
		else
			eval "vrule_${rule_count}=\"${start_port}-${end_port}\""
		fi
	done

	# --- if any errors, report and bail out (do NOT touch any files) ---
	if [ -n "$errors" ]; then
		cat >&2 <<-EOF
		Error: Port rules validation failed in:
		    ${port_rules_file}

		$(printf '%b' "$errors")
		Please fix the rules above and try again.
		EOF
		return 1
	fi

	if [ "$rule_count" -eq 0 ]; then
		cat >&2 <<-EOF
		Error: No valid port rules found in:
		    ${port_rules_file}
		EOF
		return 1
	fi

	# --- Phase 2: all rules valid — generate config and iptables rules ---
	touch "$HAPROXY_CFG_FILE" 2>/dev/null

	if [ ! -w "$HAPROXY_CFG_FILE" ]; then
		cat >&2 <<-EOF
		Error: Can't create HAproxy config file
		or we don't have write permission to file:
		    ${HAPROXY_CFG_FILE}
		Please check.
		EOF
		return 1
	fi

	cat >"$HAPROXY_CFG_FILE" <<-EOF
	# Autogenerate by port rules file
	# Config will lost after restart haproxy-lkl
	# Do not edit this file.
	global
	    user haproxy
	    group haproxy
	defaults
	    mode tcp
	    timeout connect 5s
	    timeout client 30s
	    timeout server 30s
	backend local
	    server srv 10.0.0.1
	EOF

	local i=0
	local legal_rules=""
	while [ "$i" -lt "$rule_count" ]; do
		i=$((i + 1))
		local rule
		eval "rule=\$vrule_${i}"
		legal_rules="${legal_rules}${rule}
"
		cat >>"$HAPROXY_CFG_FILE" <<-EOF
		frontend proxy-${i}
		    bind 10.0.0.2:${rule}
		    default_backend local
		EOF

		iptables -t nat -A ${LKL_IN_CHAIN_NAME} -p tcp \
			--dport "$(echo "$rule" | tr '-' ':')" -j DNAT \
			--to-destination 10.0.0.2 2>/dev/null
	done

	# Only rewrite port-rules when everything succeeded
	if [ -w "$port_rules_file" ]; then
		{
			echo "# You can config HAproxy-lkl ports in this file."
			echo "# Eg. 8800 or 8800-8810"
			echo "# It is the port(s) you want accelerate."
			echo "# One port(port range) per line."
			printf '%s' "$legal_rules"
		} > "$port_rules_file"
	fi

	return 0
}

start_haproxy_lkl() {
	local haproxy_bin="${HAPROXY_LKL_DIR}/sbin/haproxy"
	local lkl_lib="${HAPROXY_LKL_DIR}/lib64/liblkl-hijack.so"

	if [ ! -f "$haproxy_bin" ]; then
		cat >&2 <<-EOF
		Error: Can't find haproxy bin.
		Please put haproxy in $(dirname ${haproxy_bin})
		EOF
		exit 1
	fi

	if [ ! -f "$lkl_lib" ]; then
		cat >&2 <<-EOF
		Error: Can't find Linux kernel library.
		Please put liblkl-hijack.so in $(dirname ${lkl_lib})
		EOF
		exit 1
	fi

	if [ ! -s "$HAPROXY_CFG_FILE" ]; then
		cat >&2 <<-EOF
		Error: HAproxy config file is empty.
		May be insufficient disk space.
		    ${HAPROXY_CFG_FILE}
		EOF
		exit 1
	fi

	[ ! -x "$haproxy_bin" ] && chmod +x "$haproxy_bin"

	LD_PRELOAD="$lkl_lib" \
	LKL_HIJACK_NET_QDISC='root|fq' \
	LKL_HIJACK_SYSCTL='net.ipv4.tcp_wmem=4096 65536 67108864' \
	LKL_HIJACK_NET_IFTYPE=tap \
	LKL_HIJACK_NET_IFPARAMS="$LKL_TAP_NAME" \
	LKL_HIJACK_NET_IP=10.0.0.2 \
	LKL_HIJACK_NET_NETMASK_LEN=24 \
	LKL_HIJACK_NET_GATEWAY=10.0.0.1 \
	LKL_HIJACK_OFFLOAD=0x8883 \
	$haproxy_bin -f "$HAPROXY_CFG_FILE" >"$LOGFILE" 2>&1 &
}

do_start() {
	pre_check
	set_network
	generate_config || exit $?

	local pid=
	start_haproxy_lkl && pid=$! || RETVAL=$?

	if [ -n "$pid" -a -n "$PIDFILE" ]; then
		echo "$pid" >"$PIDFILE" 2>/dev/null
	fi
}

while getopts "p:l:hc" opt; do
	case "$opt" in
		c)
			clear_iptables_rules
			exit 0
			;;
		p)
			if [ -n "$OPTARG" ]; then
				PIDFILE="$OPTARG"
				make_file_dir "$PIDFILE"
			fi
			;;
		l)
			if [ -n "$OPTARG" ]; then
				LOGFILE="$OPTARG"
				make_file_dir "$LOGFILE"
			fi
			;;
		h)
			usage 0
			;;
		[?])
			usage 1
			;;
	esac
done

do_start

exit $RETVAL
