# Sourced by every suite: extra initramfs segment (/tmp/ta) with test settings and a test SSH host key.
# The shipped defaults have no password-less access (SMB_GUEST=0, RSYNC=0), but the suites use guest
# SMB and rsync to compare files. Same ts210.conf with only these values changed: guest SMB and rsync
# on, the test share, a made-up MAC, a board clock in UTC+3. run-tests.sh checks the shipped values.
mkdir -p /tmp/ta/etc/dropbear /work/testkey
TESTMAC=00:08:9b:12:34:56
sed -e 's/^RSYNC=0$/RSYNC=1/' -e 's/^SMB_GUEST=0$/SMB_GUEST=1/' -e 's/^SHARES=.*/SHARES="Movie Multimedia Download Public"/' \
  -e "s/^MAC=\$/MAC=$TESTMAC/" -e 's/^RTC_TZ=.*/RTC_TZ="<+03>-3"/' \
  /src/build/br2-external/board/ts210/overlay/etc/ts210.conf > /tmp/ta/etc/ts210.conf
for l in RSYNC=1 SMB_GUEST=1 "MAC=$TESTMAC" 'RTC_TZ="<+03>-3"' 'SHARES="Movie Multimedia Download Public"'; do
  grep -qxF "$l" /tmp/ta/etc/ts210.conf || { echo "test profile not applied: $l" >&2; exit 1; }
done
# A fixed host key, so ssh can pin it. The image has none: client-tests.sh boots it as shipped and
# checks that the NAS makes its own.
HK=/work/testkey/dropbear_ed25519_host_key
[ -f $HK ] || dropbearkey -t ed25519 -f $HK >/dev/null 2>&1
dropbearkey -y -f $HK | grep '^ssh-' > /work/testkey/host_key.pub
cp $HK /tmp/ta/etc/dropbear/; chmod 700 /tmp/ta/etc/dropbear; chmod 600 /tmp/ta/etc/dropbear/*
chmod 755 /tmp/ta/etc; chmod 644 /tmp/ta/etc/ts210.conf
