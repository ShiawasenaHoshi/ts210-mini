/*
 * ts210d - board daemon for the QNAP TS-210 (and TS-219 family PIC).
 *
 * Talks to the PIC microcontroller on a serial port (19200 8N1, one-byte commands and events;
 * protocol from Debian's qcontrol, qnap-pic.h / ts219.c / ts219.lua):
 *   - at start: PIC watchdog off, Wake-on-LAN on (and EuP off, or WoL cannot work while the
 *     box is off), RTC wake on, auto-power-on after outage per config, LEDs to "running";
 *   - temperature events -> fan speed with the same hysteresis as Debian's ts219.lua;
 *   - power button -> clean `poweroff`;
 *   - overheat: the PIC reports 80 C or more for -H seconds in a row -> clean `poweroff`;
 *   - fan error events -> red status LED + long beep;
 *   - commands from other programs through a FIFO (e.g. "status red2hz", "buzzer long"),
 *     used by the RAID/SMART alert hook;
 *   - on SIGTERM: LEDs to "stopping".
 * Usage: ts210d [-d /dev/ttyS1] [-f /run/ts210d.cmd] [-a on|off] [-q] [-w] [-H seconds]
 *   -q: no beeps.  -H: overheat grace before poweroff (default 120, 0 = never power off).  Logs to syslog (stderr too when not daemonized; runs in foreground).
 */
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/select.h>
#include <sys/stat.h>
#include <syslog.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

enum {
	FAN_STOP = 0x30, FAN_SILENCE = 0x31, FAN_LOW = 0x32, FAN_MEDIUM = 0x33, FAN_HIGH = 0x34, FAN_FULL = 0x35,
	STS_TEMP_71_79 = 0x38, STS_TEMP_80 = 0x39,
	STS_POWER_BUTTON = 0x40, STS_POWER_LOSS = 0x43,
	AUTOPOWER_ON = 0x48, AUTOPOWER_OFF = 0x49,
	PLED_OFF = 0x4b, PLED_2HZ = 0x4c, PLED_ON = 0x4d, PLED_1HZ = 0x4e,
	BUZZ_SHORT = 0x50, BUZZ_LONG = 0x51,
	ST_RED_2HZ = 0x54, ST_GREEN_2HZ = 0x55, ST_GREEN_ON = 0x56, ST_RED_ON = 0x57, ST_BOTH_2HZ = 0x58,
	ST_OFF = 0x59, ST_GREEN_1HZ = 0x5a, ST_RED_1HZ = 0x5b, ST_BOTH_1HZ = 0x5c,
	USB_ON = 0x60, USB_8HZ = 0x61, USB_OFF = 0x62,
	WDT_OFF = 0x67,
	POWEROFF_IN_5MIN = 0x69, /* QTS sends this before poweroff: PIC cuts power if poweroff hangs */
	STS_FAN1_ERR = 0x73, STS_FAN4_NORMAL = 0x7a,
	STS_TEMP_0 = 0x80, STS_TEMP_70 = 0xc6,
	RTC_ENABLE = 0xf0, WOL_ENABLE = 0xf2, EUP_DISABLE = 0xf4,
};

static int pic = -1;
static int quiet;
static int wol_cmds; /* -w: send WoL/EuP/RTC setup to the PIC (QTS does it only on 88F6282) */
static volatile sig_atomic_t stop_requested;
static int fan_level = -1; /* index into fan_codes */
static const unsigned char fan_codes[] = { FAN_SILENCE, FAN_LOW, FAN_MEDIUM, FAN_HIGH, FAN_FULL };
static const char *fan_names[] = { "silence", "low", "medium", "high", "full" };
static int fan_errors;
static int alert; /* sticky red LED from RAID/SMART alerts until "alert clear" */
static int hot_grace = 120; /* -H: seconds at 80 C+ before poweroff; 0 = never */
static long hot_since;      /* monotonic second the board first reported 80 C+, 0 = not hot */
static int powering_off;

static long now_s(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (long)ts.tv_sec + 1; /* never 0: 0 means "not hot" */
}

static void send(unsigned char code)
{
	if (pic < 0)
		return;
	if (write(pic, &code, 1) != 1)
		syslog(LOG_WARNING, "PIC write 0x%02x failed: %s", code, strerror(errno));
	tcdrain(pic);
	usleep(20000); /* the PIC is slow; do not flood it */
}

static void set_fan(int level, int temp)
{
	if (level == fan_level)
		return;
	syslog(LOG_INFO, "temperature %d C: fan %s", temp, fan_names[level]);
	fan_level = level;
	send(fan_codes[level]);
}

/* Same thresholds and hysteresis as Debian's ts219.lua. */
/* Clean poweroff; the PIC cuts the power itself if shutdown hangs for 5 minutes. */
static void power_off(int prio, const char *why)
{
	if (powering_off)
		return;
	powering_off = 1;
	syslog(prio, "%s: powering off", why);
	send(POWEROFF_IN_5MIN);
	send(ST_RED_ON);
	if (!quiet)
		send(BUZZ_SHORT);
	if (fork() == 0) {
		execl("/sbin/poweroff", "poweroff", (char *)NULL);
		_exit(127);
	}
}

/* Board at 80 C+ for hot_grace seconds: fan dead or vents blocked; save the disks. */
static void check_hot(int t)
{
	if (t < 80) {
		if (hot_since) {
			syslog(LOG_WARNING, "temperature %d C: cooled down, poweroff cancelled", t);
			hot_since = 0;
			send(alert || fan_errors >= 3 ? ST_RED_2HZ : ST_GREEN_ON);
		}
		return;
	}
	if (!hot_since) {
		hot_since = now_s();
		if (hot_grace > 0)
			syslog(LOG_CRIT, "temperature 80 C or more: powering off in %d s unless it cools down", hot_grace);
		else
			syslog(LOG_CRIT, "temperature 80 C or more (overheat poweroff disabled)");
		send(ST_RED_2HZ);
		if (!quiet)
			send(BUZZ_LONG);
	}
	if (hot_grace > 0 && now_s() - hot_since >= hot_grace)
		power_off(LOG_CRIT, "overheat: 80 C or more for too long");
}

static void on_temp(int t)
{
	check_hot(t);
	static int last_logged = -100;
	if (abs(t - last_logged) >= 5) {
		syslog(LOG_INFO, "temperature %d C", t);
		last_logged = t;
	}
	switch (fan_level) {
	case 4: if (t < 55) set_fan(3, t); break;
	case 3: if (t > 65) set_fan(4, t); else if (t < 45) set_fan(2, t); break;
	case 2: if (t > 50) set_fan(3, t); else if (t < 35) set_fan(1, t); break;
	case 1: if (t > 40) set_fan(2, t); else if (t < 32) set_fan(0, t); break;
	case 0: if (t > 35) set_fan(1, t); break;
	default: /* first reading: pick the band directly */
		set_fan(t > 65 ? 4 : t > 50 ? 3 : t > 40 ? 2 : t > 35 ? 1 : 0, t);
	}
}

static void on_event(unsigned char b)
{
	if (b >= STS_TEMP_0 && b <= STS_TEMP_70) {
		on_temp(b - STS_TEMP_0);
	} else if (b == STS_TEMP_71_79) {
		on_temp(75);
	} else if (b == STS_TEMP_80) {
		on_temp(80);
	} else if (b == STS_POWER_BUTTON) {
		power_off(LOG_NOTICE, "power button pressed");
	} else if (b == STS_POWER_LOSS) {
		/* RTC wake-up notification, nothing to do */
	} else if (b >= STS_FAN1_ERR && b <= STS_FAN4_NORMAL) {
		int is_err = (b - STS_FAN1_ERR) % 2 == 0;
		int fan = (b - STS_FAN1_ERR) / 2 + 1;
		if (is_err) {
			if (++fan_errors == 3) {
				syslog(LOG_ERR, "fan %d error", fan);
				send(ST_RED_2HZ);
				if (!quiet)
					send(BUZZ_LONG);
			}
		} else {
			if (fan_errors >= 3)
				syslog(LOG_NOTICE, "fan %d back to normal", fan);
			fan_errors = 0;
			send(alert ? ST_RED_2HZ : ST_GREEN_ON);
		}
	} else {
		syslog(LOG_DEBUG, "unknown PIC event 0x%02x", b);
	}
}

/* Text commands from the FIFO, e.g. "status red2hz". */
static void on_command(char *line)
{
	static const struct { const char *cmd; unsigned char code; } map[] = {
		{ "status green", ST_GREEN_ON }, { "status red", ST_RED_ON }, { "status off", ST_OFF },
		{ "status red2hz", ST_RED_2HZ }, { "status green2hz", ST_GREEN_2HZ },
		{ "status red1hz", ST_RED_1HZ }, { "status green1hz", ST_GREEN_1HZ },
		{ "status both2hz", ST_BOTH_2HZ }, { "status both1hz", ST_BOTH_1HZ },
		{ "power on", PLED_ON }, { "power off", PLED_OFF }, { "power 1hz", PLED_1HZ }, { "power 2hz", PLED_2HZ },
		{ "usb on", USB_ON }, { "usb off", USB_OFF }, { "usb 8hz", USB_8HZ },
		{ "buzzer short", BUZZ_SHORT }, { "buzzer long", BUZZ_LONG },
	};
	line[strcspn(line, "\r\n")] = 0;
	if (strcmp(line, "alert") == 0) {
		alert = 1;
		syslog(LOG_WARNING, "alert raised: status LED red blinking");
		send(ST_RED_2HZ);
		return;
	}
	if (strcmp(line, "poweroff-guard") == 0) {
		/* Sent before any poweroff: if shutdown hangs, the PIC still cuts the power. */
		send(POWEROFF_IN_5MIN);
		return;
	}
	if (strcmp(line, "alert clear") == 0) {
		alert = 0;
		send(ST_GREEN_ON);
		return;
	}
	for (size_t i = 0; i < sizeof(map) / sizeof(map[0]); i++) {
		if (strcmp(line, map[i].cmd) == 0) {
			if (!(quiet && strncmp(line, "buzzer", 6) == 0))
				send(map[i].code);
			return;
		}
	}
	if (line[0])
		syslog(LOG_WARNING, "unknown command: %s", line);
}

static int open_pic(const char *dev)
{
	struct termios tio;
	int fd = open(dev, O_RDWR | O_NOCTTY | O_NONBLOCK | O_CLOEXEC);
	if (fd < 0)
		return -1;
	memset(&tio, 0, sizeof(tio));
	tio.c_iflag = IGNBRK;
	tio.c_cflag = CS8 | CLOCAL | CREAD;
	tio.c_cc[VMIN] = 1;
	tio.c_cc[VTIME] = 0;
	cfsetospeed(&tio, B19200);
	cfsetispeed(&tio, B19200);
	if (tcsetattr(fd, TCSANOW, &tio) < 0) {
		close(fd);
		return -1;
	}
	tcflush(fd, TCIOFLUSH);
	return fd;
}

static void on_signal(int sig)
{
	(void)sig;
	stop_requested = 1;
}

int main(int argc, char **argv)
{
	const char *dev = "/dev/ttyS1", *fifo = "/run/ts210d.cmd", *autopower = "off";
	int opt, cmdfd;

	while ((opt = getopt(argc, argv, "d:f:a:qwH:")) != -1) {
		switch (opt) {
		case 'd': dev = optarg; break;
		case 'f': fifo = optarg; break;
		case 'a': autopower = optarg; break;
		case 'q': quiet = 1; break;
		case 'w': wol_cmds = 1; break;
		case 'H': hot_grace = atoi(optarg); break;
		default:
			fprintf(stderr, "usage: %s [-d tty] [-f fifo] [-a on|off] [-q] [-w] [-H seconds]\n", argv[0]);
			return 2;
		}
	}
	openlog("ts210d", LOG_PID | LOG_PERROR, LOG_DAEMON);

	pic = open_pic(dev);
	if (pic < 0) {
		syslog(LOG_ERR, "cannot open PIC on %s: %s", dev, strerror(errno));
		return 1;
	}
	unlink(fifo);
	if (mkfifo(fifo, 0600) < 0) {
		syslog(LOG_ERR, "cannot create %s: %s", fifo, strerror(errno));
		return 1;
	}
	/* O_RDWR keeps the FIFO open even when no writer is connected. */
	cmdfd = open(fifo, O_RDWR | O_NONBLOCK | O_CLOEXEC);

	{
		/* No SA_RESTART: SIGTERM must break select() so the "stopping" LEDs are sent. */
		struct sigaction sa;
		memset(&sa, 0, sizeof(sa));
		sa.sa_handler = on_signal;
		sigaction(SIGTERM, &sa, NULL);
		sigaction(SIGINT, &sa, NULL);
		sa.sa_handler = SIG_IGN;
		sigaction(SIGCHLD, &sa, NULL);
	}

	send(WDT_OFF);
	if (wol_cmds) {
		send(WOL_ENABLE);
		send(EUP_DISABLE);
		send(RTC_ENABLE);
	}
	send(strcmp(autopower, "on") == 0 ? AUTOPOWER_ON : AUTOPOWER_OFF);
	send(FAN_MEDIUM); /* until the first temperature event arrives */
	send(PLED_ON);
	send(ST_GREEN_ON);
	if (!quiet)
		send(BUZZ_SHORT);
	syslog(LOG_INFO, "started on %s (PIC watchdog off, WoL/EuP/RTC commands %s, autopower %s)", dev, wol_cmds ? "sent" : "not sent", autopower);

	while (!stop_requested) {
		fd_set rf;
		int maxfd = pic;
		FD_ZERO(&rf);
		FD_SET(pic, &rf);
		if (cmdfd >= 0) {
			FD_SET(cmdfd, &rf);
			if (cmdfd > maxfd)
				maxfd = cmdfd;
		}
		/* While hot, wake up even if the PIC goes quiet, so the grace period still runs out. */
		struct timeval tv = { 5, 0 };
		if (select(maxfd + 1, &rf, NULL, NULL, hot_since ? &tv : NULL) < 0) {
			if (errno == EINTR)
				continue;
			syslog(LOG_ERR, "select: %s", strerror(errno));
			break;
		}
		if (hot_since && hot_grace > 0 && now_s() - hot_since >= hot_grace)
			power_off(LOG_CRIT, "overheat: 80 C or more for too long");
		if (FD_ISSET(pic, &rf)) {
			unsigned char buf[64];
			ssize_t n = read(pic, buf, sizeof(buf));
			if (n <= 0 && !(n < 0 && (errno == EAGAIN || errno == EINTR))) {
				/* EOF/error on the PIC port: do not spin; init restarts us. */
				syslog(LOG_ERR, "PIC port read failed: %s", n == 0 ? "EOF" : strerror(errno));
				sleep(5);
				break;
			}
			for (ssize_t i = 0; i < n; i++)
				on_event(buf[i]);
		}
		if (cmdfd >= 0 && FD_ISSET(cmdfd, &rf)) {
			/* Accumulate until newline: a writer may deliver a command in pieces. */
			static char acc[256];
			static size_t len;
			ssize_t n = read(cmdfd, acc + len, sizeof(acc) - 1 - len);
			if (n > 0) {
				char *nl;
				len += (size_t)n;
				acc[len] = 0;
				while ((nl = strchr(acc, '\n')) != NULL) {
					*nl = 0;
					on_command(acc);
					len -= (size_t)(nl + 1 - acc);
					memmove(acc, nl + 1, len + 1);
				}
				if (len == sizeof(acc) - 1)
					len = 0; /* garbage without newline: drop it */
			}
		}
	}
	syslog(LOG_INFO, "stopping");
	send(ST_RED_ON);
	send(PLED_1HZ);
	close(pic);
	unlink(fifo);
	return 0;
}
