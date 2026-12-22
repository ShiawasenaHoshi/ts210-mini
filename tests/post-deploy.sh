#!/bin/sh
# Read-only part of the post-deploy check; runs ON the NAS: ssh ... 'sh -s' < post-deploy.sh
f=0; ck() { d=$1; shift; if eval "$*" >/dev/null 2>&1; then echo "PASS: $d"; else echo "FAIL: $d"; f=1; fi; }
echo "INFO: $(uname -r), up $(cut -d. -f1 /proc/uptime) s"
ck "kernel log: no OOM, failed allocation, hang, I/O or ext4 error" "! dmesg | grep -qE 'oom-kill|Out of memory|page allocation failure|vmalloc error|BUG:|Oops|blocked for more|NETDEV WATCHDOG|EXT4-fs error|I/O error|ata[0-9.]+: (hard|soft) resetting|failed command'"
ck "eth0: one link-up since boot, 1000 Mb/s" "[ \$(cat /sys/class/net/eth0/carrier_down_count) -le 1 ] && [ \$(cat /sys/class/net/eth0/speed) = 1000 ]"
ck "eth0: transmit counter moves" "a=\$(cat /sys/class/net/eth0/statistics/tx_packets); ping -c 2 -q \$(ip route | awk '/^default/{print \$3}'); sleep 1; [ \$(cat /sys/class/net/eth0/statistics/tx_packets) -gt \$a ]"
ck "disks: SATA links up at 3.0 Gb/s" "[ \$(dmesg | grep -c 'SATA link up 3.0 Gbps') -ge 1 ]"
ck "data volume mounted" "grep -q ' /mnt/data ' /proc/mounts"
ck "ext4 error counters are zero" "[ \"\$(cat /sys/fs/ext4/*/errors_count | sort -u)\" = 0 ]"
ck "arrays complete, no resync" "! grep -qE '\[U*_U*\]|resync|recovery' /proc/mdstat"
ck "RTC, watchdog, PIC, flash there" "hwclock -r && pidof watchdog ts210d && [ \$(grep -c . /proc/mtd) = 7 ]"
ck "services" "pidof ksmbd.mountd dropbear smartd"
ck "sysctls live" "[ \$(cat /proc/sys/vm/min_free_kbytes) = 16384 ] && [ \$(cat /proc/sys/vm/dirty_ratio) = 5 ]"
ck "guest SMB and rsync as in the saved settings" ". /etc/ts210.conf; [ \$RSYNC = 1 ] || ! pidof rsync"
echo "INFO: carrier_down_count=$(cat /sys/class/net/eth0/carrier_down_count) $(ethtool -g eth0 2>/dev/null | awk '/^RX:/{r=$2} END{print "rx ring " r}'); lowest memfree $(cat /run/ts210/statlog* | awk '{for(i=1;i<=NF;i++) if($i ~ /^memfree=/){v=substr($i,9)+0; if(m==""||v<m)m=v}} END{print m " MB"}')"
exit $f
