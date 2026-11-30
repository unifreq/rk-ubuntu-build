#!/usr/bin/perl

use strict;
use warnings;
use Fcntl qw(:flock);
use POSIX qw(strftime);
use File::Path qw(make_path);
use File::Temp qw(tempfile);
use File::Copy;
use File::Basename;

# Digest::SHA 为可选依赖：优先使用系统 sha256sum 命令，
# 仅在命令不可用时回退到 Digest::SHA 模块（部分精简系统如 OpenWrt 缺少该模块）。
my $HAS_DIGEST_SHA = 0;
BEGIN {
    eval { require Digest::SHA; Digest::SHA->import('sha256_hex'); $HAS_DIGEST_SHA = 1; };
}

my $version = "9.1";

# 命令行参数处理
if (@ARGV < 1 || @ARGV > 2) {
    print "Version: $version\n";
    print "Usage: $0 <network_interface> [id_method]\n";
    print "  id_method: 1 - 直接使用随机数 (默认)\n";
    print "             2 - 尝试硬件ID后使用随机数\n";
    exit 1;
}

# 获取接口名称
my $interface = $ARGV[0];

# 验证接口名称
unless ($interface =~ /^[a-z0-9_-]{1,15}$/i) {
    die "错误：无效的接口名称: $interface\n";
}

# ID生成方法
my $id_method = 1;
if (@ARGV == 2) {
    if ($ARGV[1] eq '1') {
        $id_method = 1;
    } elsif ($ARGV[1] eq '2') {
        $id_method = 2;
    } else {
        die "错误：无效的 ID 生成方法，请使用 1 或 2\n";
    }
}

# 配置文件位置
my $mac_prefix_config = "/etc/mac_prefix.conf";
my $mac_address_config = "/etc/mac_address.conf";
my $lock_file = "/var/lock/set_mac.lock";
my $log_file = "/var/log/set_mac.log";

# === Radxa E54C (DSA) 机型相关常量 ===
# 机型 compatible 标识
my $E54C_DSA_COMPATIBLE = "radxa,e54c-dsa";

# nvmem 中 MAC 地址区域的偏移（与 DTS 中 nvmem-layout 定义一致）
#   eth_mac0 @ 0x9e, eth_mac1 @ 0xa4, eth_mac2 @ 0xaa, eth_mac3 @ 0xb0
# DSA 端口与 nvmem 区域的映射（DTS 中 port0->eth_mac3 ... port3->eth_mac0）：
#   eth0p0 -> eth_mac3 @ 0xb0
#   eth0p1 -> eth_mac2 @ 0xaa
#   eth0p2 -> eth_mac1 @ 0xa4
#   eth0p3 -> eth_mac0 @ 0x9e
# 用户要求：基准为 eth0p0，依次递增，即
#   eth0p0 = 基准, eth0p1 = 基准+1, eth0p2 = 基准+2, eth0p3 = 基准+3
my %DSA_PORT_NVMEM_OFFSET = (
    'eth0p0' => 0xb0,
    'eth0p1' => 0xaa,
    'eth0p2' => 0xa4,
    'eth0p3' => 0x9e,
);
# DSA 端口在 MAC 序列中的索引（基准为 eth0p0）
my %DSA_PORT_INDEX = (
    'eth0p0' => 0,
    'eth0p1' => 1,
    'eth0p2' => 2,
    'eth0p3' => 3,
);
# 每个 MAC 区域长度（字节）
my $MAC_CELL_LEN = 6;

# 创建必要的目录
make_path(dirname($mac_prefix_config), dirname($mac_address_config), dirname($lock_file), dirname($log_file));

# 打开日志文件
open(my $log_fh, '>>', $log_file) or die "无法打开日志文件: $!";
$log_fh->autoflush(1);  # 自动刷新日志

# 错误处理函数
sub die_with_error {
    my ($msg) = @_;
    my $timestamp = strftime("%Y-%m-%d %H:%M:%S", localtime);
    print $log_fh "$timestamp 错误：$msg\n";
    exit 1;
}

# 日志记录函数
sub log_message {
    my ($msg) = @_;
    my $timestamp = strftime("%Y-%m-%d %H:%M:%S", localtime);
    print $log_fh "$timestamp $msg\n";
}

# 开始处理
log_message("=== 开始处理接口 $interface ===");

# 文件锁句柄
my $lock_fh;

# MAC地址验证函数
sub validate_mac {
    my ($mac) = @_;
    unless ($mac =~ /^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$/) {
        die_with_error("无效的MAC地址格式：$mac");
    }
}

# === Radxa E54C (DSA) 机型检测 ===
# 通过 /proc/device-tree/compatible 判断是否为 Radxa E54C (DSA) 机型。
# compatible 为以 NUL 分隔的字符串列表，首项通常为 "radxa,e54c-dsa"。
sub is_e54c_dsa {
    my $compat_file = "/proc/device-tree/compatible";
    unless (-f $compat_file) {
        log_message("未找到 $compat_file，无法判断机型");
        return 0;
    }

    my $content = "";
    if (open(my $fh, '<', $compat_file)) {
        local $/;
        $content = <$fh>;
        close($fh);
    } else {
        log_message("无法读取 $compat_file: $!");
        return 0;
    }

    # compatible 以 NUL 分隔
    my @compat = split(/\0/, $content);
    for my $c (@compat) {
        if ($c eq $E54C_DSA_COMPATIBLE) {
            log_message("检测到机型 Radxa E54C (DSA) (compatible: $c)");
            return 1;
        }
    }

    log_message("机型不是 Radxa E54C (DSA) (compatible: " . join(',', @compat) . ")");
    return 0;
}

# === nvmem 设备定位 ===
# 在 /sys/bus/nvmem/devices/ 下查找 24c16 EEPROM 对应的 nvmem 设备目录。
# 不同内核命名不同：
#   主线 6.18: 0-00501（i2c-0, 地址 0x50, 末尾 1 为 nvmem 子设备编号）
#   BSP  6.12: 4-00571（i2c-4, 地址 0x57, 末尾 1 为 nvmem 子设备编号）
# 因此不能硬编码总线号，需遍历并校验：
#   1) type 为 EEPROM
#   2) of_node 指向 eeprom@50（24c16 的 I2C 地址为 0x50）
# 返回 nvmem 主文件路径（如 /sys/bus/nvmem/devices/0-00501/nvmem），失败返回 undef。
sub find_eeprom_nvmem {
    my $base = "/sys/bus/nvmem/devices";
    unless (-d $base) {
        log_message("nvmem 设备目录 $base 不存在");
        return undef;
    }

    opendir(my $dh, $base) or do {
        log_message("无法打开 $base: $!");
        return undef;
    };
    my @entries = grep { !/^\.\.?$/ } readdir($dh);
    closedir($dh);

    for my $entry (sort @entries) {
        my $dev_dir = "$base/$entry";
        next unless -d $dev_dir;

        # 校验 type 为 EEPROM
        my $type = "";
        if (open(my $tfh, '<', "$dev_dir/type")) {
            $type = <$tfh>;
            close($tfh);
            chomp($type) if defined $type;
        }
        next unless (defined $type && $type eq "EEPROM");

        # 校验 of_node 指向 eeprom@50（24c16 地址 0x50）
        my $of_node = readlink("$dev_dir/of_node");
        next unless (defined $of_node && $of_node =~ m{/eeprom\@50$});

        # 校验 nvmem 主文件存在
        my $nvmem_file = "$dev_dir/nvmem";
        next unless (-e $nvmem_file);

        log_message("找到 24c16 EEPROM nvmem 设备: $dev_dir (of_node: $of_node)");
        return $nvmem_file;
    }

    log_message("未找到 24c16 EEPROM 对应的 nvmem 设备");
    return undef;
}

# === nvmem 读写 ===
# 统一通过 nvmem 主文件按偏移读写，不依赖 cells 目录（BSP 内核无 cells）。
# 读取指定偏移的 $len 字节，返回原始字节串；失败返回 undef。
sub nvmem_read {
    my ($nvmem_file, $offset, $len) = @_;

    open(my $fh, '<:raw', $nvmem_file) or do {
        log_message("无法打开 nvmem 文件 $nvmem_file 读取: $!");
        return undef;
    };
    unless (seek($fh, $offset, 0)) {
        log_message("nvmem seek 到偏移 $offset 失败: $!");
        close($fh);
        return undef;
    }
    my $buf = "";
    my $n = read($fh, $buf, $len);
    close($fh);
    unless (defined $n && $n == $len) {
        log_message("nvmem 读取偏移 $offset 长度 $len 失败 (实际读取 " . (defined $n ? $n : 0) . " 字节)");
        return undef;
    }
    return $buf;
}

# 向指定偏移写入原始字节串；成功返回 1，失败返回 0。
# 写入前会尝试解除 force_ro 只读保护。
sub nvmem_write {
    my ($nvmem_file, $offset, $data) = @_;

    # 解除只读保护（若存在 force_ro 且为 1）
    my $force_ro = dirname($nvmem_file) . "/force_ro";
    if (-e $force_ro) {
        my $ro = "";
        if (open(my $rfh, '<', $force_ro)) {
            $ro = <$rfh>;
            close($rfh);
            chomp($ro) if defined $ro;
        }
        if (defined $ro && $ro eq "1") {
            if (open(my $wfh, '>', $force_ro)) {
                print $wfh "0";
                close($wfh);
                log_message("已解除 nvmem force_ro 只读保护");
            } else {
                log_message("无法解除 nvmem force_ro 只读保护: $!");
            }
        }
    }

    open(my $fh, '+<:raw', $nvmem_file) or do {
        log_message("无法打开 nvmem 文件 $nvmem_file 写入: $!");
        return 0;
    };
    unless (seek($fh, $offset, 0)) {
        log_message("nvmem seek 到偏移 $offset 失败: $!");
        close($fh);
        return 0;
    }
    my $written = syswrite($fh, $data);
    close($fh);
    unless (defined $written && $written == length($data)) {
        log_message("nvmem 写入偏移 $offset 失败 (写入 " . (defined $written ? $written : 0) . "/" . length($data) . " 字节)");
        return 0;
    }
    return 1;
}

# 将 6 字节原始数据转换为 MAC 字符串（小端无关，按字节顺序）
sub bytes_to_mac {
    my ($buf) = @_;
    return undef unless (defined $buf && length($buf) == $MAC_CELL_LEN);
    my @b = unpack('C6', $buf);
    return sprintf("%02x:%02x:%02x:%02x:%02x:%02x", @b);
}

# 将 MAC 字符串转换为 6 字节原始数据
sub mac_to_bytes {
    my ($mac) = @_;
    my @b = split(/:/, $mac);
    return pack('C6', map { hex($_) } @b);
}

# 判断单个 MAC 是否合法：
#   - 非全 0x00
#   - 非全 0xFF
#   - 首字节非组播位（bit0 必须为 0）
#   - 非全相同字节
sub is_valid_mac_bytes {
    my ($buf) = @_;
    return 0 unless (defined $buf && length($buf) == $MAC_CELL_LEN);

    my @b = unpack('C6', $buf);

    # 全 0
    return 0 if (grep { $_ != 0x00 } @b) == 0;
    # 全 0xFF
    return 0 if (grep { $_ != 0xFF } @b) == 0;
    # 组播位（首字节最低位为 1 表示组播）
    return 0 if ($b[0] & 0x01);
    # 全相同字节
    my $all_same = 1;
    for my $i (1..5) {
        if ($b[$i] != $b[0]) { $all_same = 0; last; }
    }
    return 0 if $all_same;

    return 1;
}

# 读取 nvmem 中 4 个 MAC 区域，返回 hashref { offset => mac_string }。
# 任一区域读取失败返回 undef。
sub read_nvmem_macs {
    my ($nvmem_file) = @_;
    my %macs;
    for my $port (keys %DSA_PORT_NVMEM_OFFSET) {
        my $offset = $DSA_PORT_NVMEM_OFFSET{$port};
        my $buf = nvmem_read($nvmem_file, $offset, $MAC_CELL_LEN);
        return undef unless defined $buf;
        $macs{$offset} = bytes_to_mac($buf);
    }
    return \%macs;
}

# 校验 nvmem 中 4 个 MAC 是否全部合法且互不相同。
# 返回 (是否全部合法, 说明信息)。
sub check_nvmem_macs_valid {
    my ($nvmem_file) = @_;

    my %seen;
    my @offsets = sort { $a <=> $b } values %DSA_PORT_NVMEM_OFFSET;
    for my $offset (@offsets) {
        my $buf = nvmem_read($nvmem_file, $offset, $MAC_CELL_LEN);
        unless (defined $buf) {
            return (0, sprintf("偏移 0x%02x 读取失败", $offset));
        }
        my $mac = bytes_to_mac($buf);
        unless (is_valid_mac_bytes($buf)) {
            return (0, sprintf("偏移 0x%02x 的 MAC 不合法: %s", $offset, $mac));
        }
        if ($seen{$mac}) {
            return (0, sprintf("偏移 0x%02x 的 MAC 与其他区域重复: %s", $offset, $mac));
        }
        $seen{$mac} = 1;
    }
    return (1, "nvmem 中 4 个 MAC 均合法且互不相同");
}

# 逐区域检查 nvmem 中 4 个 MAC 的合法性。
# 返回 hashref：{ offset => { valid => 0/1, mac => "xx:xx:..", reason => "..." } }
# 用于"保留合法区域、仅补写非法/缺失区域"的场景。
sub inspect_nvmem_macs {
    my ($nvmem_file) = @_;

    my %result;
    my %seen;
    my @offsets = sort { $a <=> $b } values %DSA_PORT_NVMEM_OFFSET;
    for my $offset (@offsets) {
        my $buf = nvmem_read($nvmem_file, $offset, $MAC_CELL_LEN);
        if (!defined $buf) {
            $result{$offset} = { valid => 0, mac => undef, reason => "读取失败" };
            next;
        }
        my $mac = bytes_to_mac($buf);
        if (!is_valid_mac_bytes($buf)) {
            $result{$offset} = { valid => 0, mac => $mac, reason => "MAC 不合法" };
            next;
        }
        if ($seen{$mac}) {
            $result{$offset} = { valid => 0, mac => $mac, reason => "MAC 与其他区域重复" };
            next;
        }
        $seen{$mac} = 1;
        $result{$offset} = { valid => 1, mac => $mac, reason => "合法" };
    }
    return \%result;
}

# 将基准 MAC 及偏移后的 4 个 MAC 写入 nvmem 对应区域。
# 基准为 eth0p0（@0xb0），依次递增：eth0p1=+1(@0xaa), eth0p2=+2(@0xa4), eth0p3=+3(@0x9e)。
# 写入后回读校验。成功返回 1，失败返回 0。
sub write_nvmem_macs {
    my ($nvmem_file, $base_mac) = @_;

    validate_mac($base_mac);
    log_message("准备写入 nvmem，基准 MAC (eth0p0): $base_mac");

    # 先计算所有目标 MAC，避免部分写入
    my %target;
    for my $port (sort keys %DSA_PORT_INDEX) {
        my $idx = $DSA_PORT_INDEX{$port};
        my $mac = mac_offset($base_mac, $idx);
        validate_mac($mac);
        $target{$port} = $mac;
        log_message(sprintf("  %s -> %s (偏移 0x%02x)", $port, $mac, $DSA_PORT_NVMEM_OFFSET{$port}));
    }

    # 逐个写入
    for my $port (sort keys %DSA_PORT_INDEX) {
        my $offset = $DSA_PORT_NVMEM_OFFSET{$port};
        my $bytes = mac_to_bytes($target{$port});
        unless (nvmem_write($nvmem_file, $offset, $bytes)) {
            log_message("写入 $port MAC 到偏移 0x$offset 失败");
            return 0;
        }
    }

    # 回读校验
    for my $port (sort keys %DSA_PORT_INDEX) {
        my $offset = $DSA_PORT_NVMEM_OFFSET{$port};
        my $buf = nvmem_read($nvmem_file, $offset, $MAC_CELL_LEN);
        unless (defined $buf) {
            log_message("回读 $port (偏移 0x$offset) 失败");
            return 0;
        }
        my $read_mac = bytes_to_mac($buf);
        if ($read_mac ne $target{$port}) {
            log_message("回读校验失败 $port: 期望 $target{$port}, 实际 $read_mac");
            return 0;
        }
    }

    log_message("nvmem MAC 写入并回读校验成功");
    return 1;
}

# 仅补写 nvmem 中非法/缺失的 MAC 区域，保留已合法的区域。
# 基准为 eth0p0（@0xb0），依次递增：eth0p1=+1(@0xaa), eth0p2=+2(@0xa4), eth0p3=+3(@0x9e)。
# $inspect 为 inspect_nvmem_macs() 的返回值。
# 写入后回读校验。成功返回 1，失败返回 0。
sub write_nvmem_macs_partial {
    my ($nvmem_file, $base_mac, $inspect) = @_;

    validate_mac($base_mac);
    log_message("准备补写 nvmem，基准 MAC (eth0p0): $base_mac");

    # 计算所有目标 MAC
    my %target;
    for my $port (sort keys %DSA_PORT_INDEX) {
        my $idx = $DSA_PORT_INDEX{$port};
        my $mac = mac_offset($base_mac, $idx);
        validate_mac($mac);
        $target{$port} = $mac;
    }

    # 仅写入非法/缺失区域
    my @written;
    for my $port (sort keys %DSA_PORT_INDEX) {
        my $offset = $DSA_PORT_NVMEM_OFFSET{$port};
        if ($inspect->{$offset}{valid}) {
            log_message(sprintf("  保留 %s 现有合法 MAC: %s (偏移 0x%02x)",
                $port, $inspect->{$offset}{mac}, $offset));
            next;
        }
        my $bytes = mac_to_bytes($target{$port});
        unless (nvmem_write($nvmem_file, $offset, $bytes)) {
            log_message(sprintf("写入 %s MAC 到偏移 0x%02x 失败", $port, $offset));
            return 0;
        }
        log_message(sprintf("  补写 %s -> %s (偏移 0x%02x)", $port, $target{$port}, $offset));
        push @written, $port;
    }

    # 回读校验（仅校验本次写入的区域）
    for my $port (@written) {
        my $offset = $DSA_PORT_NVMEM_OFFSET{$port};
        my $buf = nvmem_read($nvmem_file, $offset, $MAC_CELL_LEN);
        unless (defined $buf) {
            log_message(sprintf("回读 %s (偏移 0x%02x) 失败", $port, $offset));
            return 0;
        }
        my $read_mac = bytes_to_mac($buf);
        if ($read_mac ne $target{$port}) {
            log_message(sprintf("回读校验失败 %s: 期望 %s, 实际 %s", $port, $target{$port}, $read_mac));
            return 0;
        }
    }

    log_message("nvmem MAC 补写并回读校验成功（写入 " . scalar(@written) . " 个区域）");
    return 1;
}

# 获取所有物理以太网接口
sub get_physical_interfaces {
    my @ifaces;
    opendir(my $dh, '/sys/class/net') or die_with_error("无法打开/sys/class/net: $!");
    
    while (my $iface = readdir($dh)) {
        # 过滤虚拟接口
        next if $iface =~ /^(\.|\.\.|lo|docker|virbr|vnet|wlan|wl|ww|tun|tap|br-|veth)/i;
        
        my $device_path = "/sys/class/net/$iface/device";
        if (-e $device_path) {
            push @ifaces, $iface;
        }
    }
    closedir($dh);
    
    return sort @ifaces;
}

# 获取唯一ID
sub get_unique_id {
    my $serial;
    
    if ($id_method == 2) {
        # 方法2: 按顺序尝试获取硬件ID
        log_message("尝试使用硬件ID方法获取唯一ID");
        
        if (-e '/sys/module/rockchip_cpuinfo/parameters/id') {
            open(my $fh, '<', '/sys/module/rockchip_cpuinfo/parameters/id') or warn "无法读取cpuid";
            $serial = <$fh>;
            close($fh);
            chomp($serial);
            log_message("使用 cpuid: " . $serial);
        } 
        elsif (-e '/sys/block/mmcblk1/device/cid') {
            open(my $fh, '<', '/sys/block/mmcblk1/device/cid') or warn "无法读取mmcblk1 cid";
            $serial = <$fh>;
            close($fh);
            chomp($serial);
            log_message("使用 mmcblk1 cid: " . $serial);
        } 
        elsif (-e '/sys/block/mmcblk0/device/cid') {
            open(my $fh, '<', '/sys/block/mmcblk0/device/cid') or warn "无法读取mmcblk0 cid";
            $serial = <$fh>;
            close($fh);
            chomp($serial);
            log_message("使用 mmcblk0 cid: " . $serial);
        } 
        elsif (-e '/etc/machine-id') {
            open(my $fh, '<', '/etc/machine-id') or warn "无法读取machine-id";
            $serial = <$fh>;
            close($fh);
            chomp($serial);
            log_message("使用 machine-id: $serial");
        }
    }
    
    # 如果以上方法都失败，使用urandom
    unless (defined $serial) {
        log_message("使用随机方法生成唯一ID");
        my $random_data;
        open(my $fh, '<', '/dev/urandom') or die_with_error("无法打开/dev/urandom: $!");
        read($fh, $random_data, 16);
        close($fh);
        $serial = unpack('H*', $random_data);
        log_message("生成随机ID: " . $serial);
    }

    # 转换为小写并去除0x前缀
    $serial = lc($serial);
    $serial =~ s/0x//g;
    
    return $serial;
}

# 加载MAC前缀
sub load_mac_prefixes {
    my @mac_groups;
    
    unless (-f $mac_prefix_config) {
        log_message("创建默认MAC前缀配置文件");
        
        my @default_prefixes = (
            '00:0e:8e', '00:14:22', '00:18:8c', '00:1b:77', '00:1d:92',
            '00:20:18', '00:4f:49', '00:60:52', '00:e0:4c', '52:54:ab',
            'd4:3d:7f', 'f0:25:b7', '28:6a:8d', 'b0:7b:d5', 'd8:0d:26'
        );
        
        make_path(dirname($mac_prefix_config));
        open(my $fh, '>', $mac_prefix_config) or die_with_error("无法创建前缀配置文件: $!");
        print $fh join("\n", @default_prefixes) . "\n";
        close($fh);
        chmod 0644, $mac_prefix_config;
    }
    
    open(my $fh, '<', $mac_prefix_config) or die_with_error("无法读取前缀配置文件: $!");
    while (my $line = <$fh>) {
        chomp $line;
        # 跳过空行和注释
        next if $line =~ /^\s*$/ || $line =~ /^#/;
        push @mac_groups, $line;
    }
    close($fh);
    
    log_message("加载 " . scalar(@mac_groups) . " 个MAC前缀");
    return @mac_groups;
}

# 计算字符串的 SHA256 十六进制摘要。
# 优先使用系统 sha256sum 命令（兼容缺少 Digest::SHA 的精简系统），
# 命令不可用时回退到 Digest::SHA 模块。
sub sha256_hex_compat {
    my ($data) = @_;

    # 优先使用 sha256sum 命令（通过临时文件传递数据，避免管道读写冲突）
    my ($tmp_fh, $tmp_name) = tempfile();
    if ($tmp_fh) {
        binmode($tmp_fh);
        print $tmp_fh $data;
        close($tmp_fh);
        my $out = `sha256sum "$tmp_name" 2>/dev/null`;
        unlink($tmp_name);
        if (defined $out && $out =~ /^([0-9a-fA-F]{64})/) {
            return lc($1);
        }
    }

    # 回退到 Digest::SHA 模块
    if ($HAS_DIGEST_SHA) {
        return Digest::SHA::sha256_hex($data);
    }

    die_with_error("无法计算 SHA256：sha256sum 命令与 Digest::SHA 模块均不可用");
}

# 生成基准MAC地址
# 可选参数 $salt：用于在发生冲突时生成不同的结果（默认无盐，保持原有行为）。
sub generate_base_mac {
    my ($salt) = @_;
    my @mac_groups = load_mac_prefixes();
    my $unique_id = get_unique_id();

    # 若提供了盐值，则附加到唯一ID后参与哈希，以产生不同的结果
    if (defined $salt && length($salt)) {
        $unique_id = $unique_id . ":" . $salt;
    }

    log_message("生成基准MAC地址，唯一ID: " . $unique_id);

    my $raw_hash = sha256_hex_compat($unique_id);
    log_message("SHA256哈希: " . $raw_hash);

    # 计算MAC前缀数组索引
    my $bitfield_index = hex(substr($raw_hash, 8, 4)) % scalar(@mac_groups);
    my $prefix = $mac_groups[$bitfield_index];
    log_message("选择MAC前缀: $prefix (索引: $bitfield_index)");

    # 计算MAC后缀在哈希中的起始位置
    my $start_pos = hex(substr($raw_hash, 16, 4)) % (length($raw_hash) - 6);
    log_message("MAC后缀起始位置: $start_pos");

    # 从哈希中提取6个字符（3字节）
    my $mac_tail = substr($raw_hash, $start_pos, 6);
    $mac_tail = join(':', $mac_tail =~ /(..)/g);
    log_message("初始MAC后缀: $mac_tail");

    # 分解MAC尾部
    my @tail_parts = split /:/, $mac_tail;
    
    # 强制设置本地管理位（第2位为1）
    my $octet4 = sprintf("%02x", (hex($tail_parts[0]) & 0xFE) | 0x02);
    $tail_parts[0] = $octet4;
    
    # 重新组合MAC尾部
    $mac_tail = join(':', @tail_parts);
    
    my $base_mac = "$prefix:$mac_tail";
    log_message("生成基准MAC地址: $base_mac");
    
    return $base_mac;
}

# 获取或创建基准MAC
sub get_or_create_base_mac {
    # 检查是否已有基准MAC
    if (-f $mac_address_config) {
        log_message("检查现有MAC配置文件");
        
        open(my $fh, '<', $mac_address_config) or die_with_error("无法读取MAC配置文件: $!");
        while (my $line = <$fh>) {
            chomp $line;
            next if $line =~ /^\s*$/ || $line =~ /^#/;
            
            if ($line =~ /^BASE\s+([0-9a-fA-F]{2}(:[0-9a-fA-F]{2}){5})$/) {
                my $base_mac = $1;
                close($fh);
                log_message("使用现有基准MAC地址: $base_mac");
                return $base_mac;
            }
        }
        close($fh);
    }
    
    # 生成新的基准MAC
    log_message("生成新的基准MAC地址");
    my $new_mac = generate_base_mac();
    
    # 确保生成的MAC是有效的
    unless ($new_mac =~ /^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$/) {
        log_message("生成的MAC地址无效，使用备用方法: $new_mac");
        
        my $random_data;
        open(my $fh, '<', '/dev/urandom') or die_with_error("无法打开/dev/urandom: $!");
        read($fh, $random_data, 3);
        close($fh);
        $new_mac = '00:0e:8e:' . join(':', unpack('H2H2H2', $random_data));
        log_message("备用MAC地址: $new_mac");
    }

    # 创建配置文件备份
    if (-f $mac_address_config) {
        my $backup_file = $mac_address_config . ".bak";
        copy($mac_address_config, $backup_file) or log_message("无法创建配置文件备份");
        log_message("创建配置文件备份: $backup_file");
    }

    # 创建或更新配置文件 - 只写数据，不添加注释
    make_path(dirname($mac_address_config));
    open(my $fh, '>', $mac_address_config) or die_with_error("无法写入MAC配置文件: $!");
    print $fh "BASE $new_mac\n";
    close($fh);
    chmod 0600, $mac_address_config;
    
    log_message("保存基准MAC地址到配置文件: $new_mac");
    return $new_mac;
}

# MAC地址偏移计算
sub mac_offset {
    my ($mac_address, $offset) = @_;
    validate_mac($mac_address);
    
    log_message("计算MAC地址偏移: $mac_address + $offset");
    
    my @bytes = split /:/, $mac_address;
    my $mac_dec = (hex($bytes[0]) << 40) | 
                  (hex($bytes[1]) << 32) | 
                  (hex($bytes[2]) << 24) | 
                  (hex($bytes[3]) << 16) | 
                  (hex($bytes[4]) << 8) | 
                  hex($bytes[5]);
    
    $mac_dec += $offset;
    
    # 处理后24位溢出
    my $tail = $mac_dec & 0xFFFFFF;
    
    my $new_mac = sprintf("%02x:%02x:%02x:%02x:%02x:%02x",
        ($mac_dec >> 40) & 0xFF,
        ($mac_dec >> 32) & 0xFF,
        ($mac_dec >> 24) & 0xFF,
        ($tail >> 16) & 0xFF,
        ($tail >> 8) & 0xFF,
        $tail & 0xFF);
    
    log_message("偏移后MAC地址: $new_mac");
    return $new_mac;
}

# 获取当前MAC地址
sub get_current_mac {
    my ($iface) = @_;
    
    # 使用安全方式执行命令
    open(my $fh, '-|', 'ip', '-o', 'link', 'show', $iface) 
        or die_with_error("无法执行ip命令: $!");
    
    while (my $line = <$fh>) {
        if ($line =~ /link\/ether\s+(([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2})/) {
            close($fh);
            return $1;
        }
    }
    close($fh);
    
    die_with_error("无法获取接口 $iface 的MAC地址");
}

# 设置MAC地址
sub set_mac_address {
    my ($iface, $new_mac) = @_;
    
    log_message("设置接口 $iface MAC地址为: $new_mac");
    
    # 保存原始MAC地址用于恢复
    my $original_mac = get_current_mac($iface);
    
    # 尝试设置新MAC地址
    my $success = 0;
    for my $attempt (1..3) {
        log_message("尝试 $attempt: 设置MAC地址");
        
        system('ip', 'link', 'set', 'dev', $iface, 'down') == 0
            or (log_message("无法关闭接口") && next);
        
        system('ip', 'link', 'set', 'dev', $iface, 'address', $new_mac) == 0
            or (log_message("设置MAC地址失败") && next);
        
        system('ip', 'link', 'set', 'dev', $iface, 'up') == 0
            or (log_message("无法启动接口") && next);
        
        # 验证新MAC地址
        my $current_mac = get_current_mac($iface);
        if ($current_mac eq $new_mac) {
            $success = 1;
            last;
        }
        
        log_message("验证失败: 当前 $current_mac, 预期 $new_mac");
        
        # 恢复原始MAC地址
        system('ip', 'link', 'set', 'dev', $iface, 'down');
        system('ip', 'link', 'set', 'dev', $iface, 'address', $original_mac);
        system('ip', 'link', 'set', 'dev', $iface, 'up');
    }
    
    unless ($success) {
        # 恢复原始MAC地址
        system('ip', 'link', 'set', 'dev', $iface, 'down');
        system('ip', 'link', 'set', 'dev', $iface, 'address', $original_mac);
        system('ip', 'link', 'set', 'dev', $iface, 'up');
        
        die_with_error("无法设置接口 $iface 的MAC地址");
    }
    
    return 1;
}

# 更新配置文件中的MAC地址
sub update_mac_config {
    my ($interface, $new_mac) = @_;
    
    my $temp_file = "/tmp/mac_temp_$$";
    my $found = 0;
    
    # 读取现有配置，更新当前接口的MAC
    if (-f $mac_address_config) {
        open(my $in_fh, '<', $mac_address_config) or die_with_error("[$interface] 无法读取配置文件: $!");
        open(my $out_fh, '>', $temp_file) or die_with_error("[$interface] 无法创建临时文件: $!");
        
        while (my $line = <$in_fh>) {
            chomp $line;
            
            # 更新当前接口的MAC
            if ($line =~ /^(\s*$interface\s+)([0-9a-f:]+)/i) {
                print $out_fh "$interface $new_mac\n";
                $found = 1;
            }
            # 保留BASE行和其他接口
            else {
                print $out_fh "$line\n";
            }
        }
        close($in_fh);
        close($out_fh);
        
        # 如果当前接口不在配置文件中，添加它
        unless ($found) {
            open(my $out_fh, '>>', $temp_file) or die_with_error("[$interface] 无法追加到临时文件: $!");
            print $out_fh "$interface $new_mac\n";
            close($out_fh);
        }
        
        # 替换原配置文件
        move($temp_file, $mac_address_config) or die_with_error("[$interface] 无法更新配置文件: $!");
        chmod 0600, $mac_address_config;
        log_message("[$interface] 配置文件更新完成");
    } else {
        # 如果配置文件不存在，创建新文件
        open(my $out_fh, '>', $mac_address_config) or die_with_error("[$interface] 无法创建配置文件: $!");
        print $out_fh "$interface $new_mac\n";
        close($out_fh);
        chmod 0600, $mac_address_config;
        log_message("[$interface] 创建新配置文件");
    }
    
    unlink($temp_file) if -e $temp_file;
}

# 主过程
{
    # === 文件锁处理 ===
    make_path(dirname($lock_file));
    open($lock_fh, '>', $lock_file) or die_with_error("[$interface] 无法创建锁文件: $!");
    chmod 0644, $lock_file;
    
    # 等待最多30秒获取排他锁
    my $lock_acquired = 0;
    for my $attempt (1..30) {
        if (flock($lock_fh, LOCK_EX | LOCK_NB)) {
            $lock_acquired = 1;
            last;
        }
        
        log_message("[$interface] 等待文件锁... ($attempt/30)");
        sleep 1;
    }
    
    unless ($lock_acquired) {
        close($lock_fh);
        die_with_error("[$interface] 无法获取文件锁");
    }
    
    log_message("[$interface] 成功获取文件锁");
    
    # 获取当前MAC地址
    my $current_mac = get_current_mac($interface);
    log_message("[$interface] 当前MAC地址: $current_mac");

    # 获取物理接口列表
    my @interfaces = get_physical_interfaces();
    log_message("[$interface] 找到物理接口: " . join(', ', @interfaces));
    
    # 验证接口有效性
    unless (grep { $_ eq $interface } @interfaces) {
        die_with_error("[$interface] 不存在或不是物理以太网接口\n可用接口: " . join(' ', @interfaces));
    }

    # === Radxa E54C (DSA) 机型专用处理分支 ===
    if (is_e54c_dsa()) {
        # eth0 (gmac1, CPU 口) 不使用 nvmem 中的 MAC，直接跳过
        if ($interface eq 'eth0') {
            log_message("[$interface] Radxa E54C (DSA) 的 eth0(gmac1) 不使用 nvmem MAC，跳过处理");
            log_message("[$interface] 处理完成");
            exit 0;
        }

        # 仅处理 eth0p0 ~ eth0p3
        unless (exists $DSA_PORT_NVMEM_OFFSET{$interface}) {
            log_message("[$interface] 非 DSA 用户端口，跳过处理");
            log_message("[$interface] 处理完成");
            exit 0;
        }

        # 定位 24c16 EEPROM 对应的 nvmem 设备
        my $nvmem_file = find_eeprom_nvmem();
        if (defined $nvmem_file) {
            # 逐区域检查 nvmem 中 4 个 MAC 的合法性
            my $inspect = inspect_nvmem_macs($nvmem_file);
            my @invalid_offsets = grep { !$inspect->{$_}{valid} }
                                  sort { $a <=> $b } keys %$inspect;

            if (!@invalid_offsets) {
                log_message("[$interface] nvmem 中 4 个 MAC 均合法且互不相同，直接使用 nvmem 中的 MAC");
            } else {
                # 记录非法区域详情
                for my $off (@invalid_offsets) {
                    log_message(sprintf("[$interface] 偏移 0x%02x 的 MAC 需初始化：%s (%s)",
                        $off,
                        (defined $inspect->{$off}{mac} ? $inspect->{$off}{mac} : "N/A"),
                        $inspect->{$off}{reason}));
                }

                # 确定基准 MAC：
                # 若 eth0p0（@0xb0）已有合法 MAC，则以它为基准，保证 4 个 MAC 连续；
                # 否则用软件算法生成新的基准 MAC。
                my $base_offset = $DSA_PORT_NVMEM_OFFSET{'eth0p0'};
                my $base_mac;
                if ($inspect->{$base_offset}{valid}) {
                    $base_mac = $inspect->{$base_offset}{mac};
                    log_message("[$interface] 使用 nvmem 中已有的 eth0p0 合法 MAC 作为基准: $base_mac");
                } else {
                    $base_mac = get_or_create_base_mac();
                    validate_mac($base_mac);
                    log_message("[$interface] 生成的基准 MAC (eth0p0): $base_mac");
                }

                # 校验基准 MAC 与"将被保留的合法区域"是否冲突。
                # 若冲突（例如 eth0p0 被判重复，而基准恰好等于其他保留区域的 MAC），
                # 则重新生成一个不与任何保留 MAC 冲突的基准。
                my %reserved;
                for my $off (keys %$inspect) {
                    next if $off == $base_offset;          # 基准区域本身会被重写
                    next unless $inspect->{$off}{valid};
                    $reserved{lc($inspect->{$off}{mac})} = 1;
                }
                if ($reserved{lc($base_mac)}) {
                    log_message("[$interface] 基准 MAC $base_mac 与保留区域冲突，重新生成");
                    my $attempt = 0;
                    while ($attempt++ < 16) {
                        # 传入盐值，确保每次重试产生不同的哈希结果
                        my $candidate = generate_base_mac("retry-$attempt");
                        next unless ($candidate =~ /^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$/);
                        next if $reserved{lc($candidate)};
                        # 同时确保候选基准的 4 个偏移值都不与保留 MAC 冲突
                        my $conflict = 0;
                        for my $port (keys %DSA_PORT_INDEX) {
                            my $off = $DSA_PORT_NVMEM_OFFSET{$port};
                            next if $off == $base_offset;
                            next unless $inspect->{$off}{valid};
                            my $m = mac_offset($candidate, $DSA_PORT_INDEX{$port});
                            if (lc($m) eq lc($inspect->{$off}{mac})) { $conflict = 1; last; }
                        }
                        next if $conflict;
                        $base_mac = $candidate;
                        last;
                    }
                    validate_mac($base_mac);
                    log_message("[$interface] 重新生成的基准 MAC (eth0p0): $base_mac");
                }

                # 仅补写非法/缺失区域，保留已合法的区域
                unless (write_nvmem_macs_partial($nvmem_file, $base_mac, $inspect)) {
                    log_message("[$interface] 写入 nvmem 失败，回退到纯软件算法");
                }
            }

            # 从 nvmem 读取本接口对应的 MAC
            my $offset = $DSA_PORT_NVMEM_OFFSET{$interface};
            my $buf = nvmem_read($nvmem_file, $offset, $MAC_CELL_LEN);
            if (defined $buf && is_valid_mac_bytes($buf)) {
                my $final_mac = bytes_to_mac($buf);
                validate_mac($final_mac);
                log_message(sprintf("[$interface] 从 nvmem 读取到 MAC: %s (偏移 0x%02x)", $final_mac, $offset));

                # 更新配置文件中的MAC地址
                update_mac_config($interface, $final_mac);

                # 设置MAC地址（如果需要）
                if ($current_mac ne $final_mac) {
                    set_mac_address($interface, $final_mac);
                    log_message("[$interface] MAC地址更新成功: $current_mac -> $final_mac");
                } else {
                    log_message("[$interface] MAC地址无需变更");
                }

                log_message("[$interface] 处理完成");
                exit 0;
            } else {
                log_message("[$interface] 从 nvmem 读取 MAC 失败或非法，回退到纯软件算法");
            }
        } else {
            log_message("[$interface] 未找到可用的 24c16 nvmem 设备，回退到纯软件算法");
        }
        # 若 nvmem 分支失败，继续走下方原有软件算法
    }

    # === 原有软件算法（非 DSA 机型，或 DSA 机型 nvmem 不可用时的回退） ===
    # 生成或获取基准MAC
    my $base_mac = get_or_create_base_mac();
    validate_mac($base_mac);
    log_message("[$interface] 基准MAC地址: $base_mac");

    # 确定接口索引
    my $interface_index = 0;
    for my $i (0..$#interfaces) {
        if ($interfaces[$i] eq $interface) {
            $interface_index = $i;
            last;
        }
    }
    log_message("[$interface] 索引: $interface_index");

    # 计算最终MAC地址
    my $final_mac = mac_offset($base_mac, $interface_index);
    validate_mac($final_mac);
    log_message("[$interface] 目标MAC地址: $final_mac");

    # 更新配置文件中的MAC地址
    update_mac_config($interface, $final_mac);

    # 设置MAC地址（如果需要）
    if ($current_mac ne $final_mac) {
        set_mac_address($interface, $final_mac);
        log_message("[$interface] MAC地址更新成功: $current_mac -> $final_mac");
    } else {
        log_message("[$interface] MAC地址无需变更");
    }

    # 确保退出时释放锁
    END {
        if ($lock_fh) {
            flock($lock_fh, LOCK_UN);
            close($lock_fh);
            log_message("[$interface] 释放文件锁") if $lock_acquired;
        }
    }

    log_message("[$interface] 处理完成");
    exit 0;
}
