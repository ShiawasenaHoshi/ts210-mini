# Interactive sessions must not inherit dropbear's OOM shield (-1000).
echo 0 > /proc/self/oom_score_adj 2>/dev/null
[ -f /etc/ts210.conf ] && { . /etc/ts210.conf; export TZ; }
