#!/bin/bash
#
# xiaoyu-50ipc 机型扩展脚本
#
# 由默认 /usr/local/bin/firstboot.sh 在末尾调用（若存在且可执行）。
# 仅承载机型私有逻辑，公共逻辑（分区、网络、SSH、i18n 等）由默认脚本负责。
#
# 私有逻辑：
#   1. 按 variant_id 配置 ISP 的 iqfile 软链与 capture.conf
#   2. 音频初始化与自检
#

function extend_config() {
	local conf="/etc/extend.conf"
	local old_pwd=$(pwd)

	if [ -f "${conf}" ];then
		source "${conf}"
	else
		return
	fi

	if [ -n "${variant_id}" ];then
		echo "Config variant_id ..."
		case "${variant_id}" in
			"sc450ai_4mm")
					cd /etc/iqfiles
					ln -sf sc450ai_CRK4F4209_styleTstP0_4MM.json sc450ai_CRK4F4209_styleTstP0.json
					;;
			"sc450ai_8mm")
					cd /etc/iqfiles
					ln -sf sc450ai_CRK4F4209_styleTstP0_8MM.json sc450ai_CRK4F4209_styleTstP0.json
					;;
			"sc850sl_30fps")
					cd /etc/iqfiles
					ln -sf sc850sl_CMK-OT2115-PC1_30IRC-F16_3840x2160_30fps.json sc850sl_xiaoyu_50ipc.json
					cd /etc
					cp capture.conf capture.conf.backup
					cp capture.conf.hevc_2k30 capture.conf
					;;
		esac
		ls -l
		echo "done"
		echo
	fi
	cd $old_pwd
}

extend_config

# 音频初始化与自检
[ -f /usr/local/bin/audio-init.sh ] && /usr/local/bin/audio-init.sh
[ -x /usr/bin/speaker-test ] && /usr/bin/speaker-test -D default -c 2 -t wav -l 1

exit 0
