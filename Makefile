# QNAP TS-210 minimal system. Everything heavy runs in Docker via build/build.sh.
# Run `make` for the list of targets.

SHELL := /bin/bash
BUILD := build/build.sh
PY := python3 -I

.DEFAULT_GOAL := help
.PHONY: post-deploy clients verify test-rw test-disks recovery-qts settime recovery-images recovery-good recovery-serve deploy perf smoke-real faults soak help all image kconfig qemu-kernel test test-full check sizes shell \
        clean-test-disks clean-work nas-ssh nas-status add-key backup-qts legal split-test

help: ## Show this list
	@grep -hE '^[a-zA-Z_-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  \033[1m%-18s\033[0m %s\n", $$1, $$2}'

all: image qemu-kernel test ## Build image and QEMU kernel, run quick tests

# --- Build -------------------------------------------------------------------
image: ## Buildroot: toolchain, TS-210 kernel (uImage) and initramfs -> out/
	$(BUILD) image

kconfig: ## Regenerate the kernel config from build/.../linux.fragment
	$(BUILD) kconfig

qemu-kernel: ## Build the QEMU test kernel (versatilepb) -> out/
	$(BUILD) qemu

legal: ## Sources and licenses of every package in the image -> out/legal-info.tar (ship it with binaries)
	$(BUILD) legal

add-key: ## Put your public SSH key into the built image: make add-key KEY=~/.ssh/id_ed25519.pub
	@[ -n "$(KEY)" ] || { echo "usage: make add-key KEY=~/.ssh/id_ed25519.pub"; exit 1; }
	$(PY) tools/add-key.py out/mtd2-rootfs.bin $(KEY)

sizes: ## Show image sizes against the flash partitions (2 MiB kernel, 9 MiB rootfs)
	@cat out/sizes.txt

# --- Tests -------------------------------------------------------------------
test: ## Quick QEMU tests: one boot, core checks (for iterating)
	$(BUILD) test quick

test-full: ## Full QEMU tests: + degraded mirror and no-disk boots (before deploying)
	$(BUILD) test full

perf: ## Performance with CPU calibrated to the real NAS and HDD-throttled disks (run last)
	docker run --rm --privileged -v ts210-mini-work:/work -v "$(CURDIR)":/src ts210-mini-build sh -c "cp /src/tests/qemu/perf-tests.sh /tmp/t.sh && exec sh /tmp/t.sh"

test-rw: ## Only the write-mode tests (DISKS_RO=0) after the disk setup (for iterating)
	$(BUILD) test rw

test-disks: ## Build (or reuse) the cached QNAP-like test disks the QEMU suites share
	$(BUILD) test disks

verify: image qemu-kernel ## Everything before a deploy (~8 min): test disks, then boots, rw, clients, faults, split, smoke at once
	@mkdir -p out/verify
	@$(MAKE) -s test-disks > out/verify/disks.log 2>&1 || { tail -20 out/verify/disks.log; exit 1; }
	@echo "boots, rw, clients, faults, split, smoke in parallel; logs in out/verify/"
	@$(BUILD) test boots > out/verify/full.log 2>&1 & p1=$$!; \
	 QEMU_WORK=/work/qemu-rw $(BUILD) test rw > out/verify/rw.log 2>&1 & p5=$$!; \
	 $(MAKE) -s clients > out/verify/clients.log 2>&1 & p6=$$!; \
	 $(MAKE) -s smoke-real > out/verify/smoke.log 2>&1 & p2=$$!; \
	 $(MAKE) -s faults > out/verify/faults.log 2>&1 & p3=$$!; \
	 $(MAKE) -s split-test > out/verify/split.log 2>&1 & p4=$$!; \
	 rc=0; for p in $$p1 $$p2 $$p3 $$p4 $$p5 $$p6; do wait $$p || rc=1; done; \
	 grep -h -E "^(FAIL|RESULT)" out/verify/full.log out/verify/rw.log out/verify/clients.log out/verify/smoke.log out/verify/faults.log out/verify/split.log; \
	 exit $$rc

smoke-real: ## Smoke-test the REAL TS-210 kernel (decompress, appended DTB, ATAG merge) in QEMU
	docker run --rm -v ts210-mini-work:/work -v "$(CURDIR)":/src ts210-mini-build sh -c "cp /src/tests/qemu/real-kernel-smoke.sh /tmp/t.sh && exec sh /tmp/t.sh"

faults: ## Fault/anomaly tests (dead disk, bad sectors, corrupt metadata, hot-remove...); FAULT_CASES=, FAULT_PAR=
	docker build -q -t ts210-mini-build build >/dev/null
	docker run --rm --privileged -v ts210-mini-work:/work -v "$(CURDIR)":/src \
	  -e FAULT_CASES="$(FAULT_CASES)" -e FAULT_PAR=$(or $(FAULT_PAR),5) ts210-mini-build sh -c "cp /src/tests/qemu/fault-tests.sh /tmp/t.sh && exec sh /tmp/t.sh"

clients: ## Real Linux cifs client: stalled disk, server restart, vanished client, jitter, update under load; ONLY=, MUT=
	docker run --rm --privileged -v ts210-mini-work:/work -v "$(CURDIR)":/src \
	  -e ONLY -e MUT ts210-mini-build sh -c "cp /src/tests/qemu/client-tests.sh /tmp/t.sh && exec bash /tmp/t.sh"

split-test: ## Rehearse ts210-split (mirror -> two volumes): clean run, power cut after each step, bad args; SPLIT_CASES=, SPLIT_PAR=
	docker run --rm -v ts210-mini-work:/work -v "$(CURDIR)":/src \
	  -e SPLIT_CASES="$(SPLIT_CASES)" -e SPLIT_PAR=$(or $(SPLIT_PAR),5) ts210-mini-build sh -c "cp /src/tests/qemu/split-tests.sh /tmp/t.sh && exec sh /tmp/t.sh"

soak: ## Soak test: N full runs, P in parallel (default N=20 P=4); logs in out/soak/
	@mkdir -p out/soak; n=$${N:-20}; p=$${P:-4}; \
	for j in $$(seq 1 $$p); do ( for i in $$(seq $$j $$p $$n); do \
	  QEMU_WORK=/work/qemu-p$$j $(BUILD) test full > out/soak/run-$$i.log 2>&1; \
	  echo "run $$i: $$(grep RESULT out/soak/run-$$i.log)"; done ) & done; wait; \
	echo "--- failures:"; grep -l "^FAIL" out/soak/run-*.log || echo none; \
	grep -h "changed sectors" out/soak/run-*.log | sort | uniq -c

check: image qemu-kernel test-full ## Rebuild everything and run the full suite

clean-test-disks: ## Drop cached QEMU test disks (rebuilt on next test)
	docker run --rm -v ts210-mini-work:/work ts210-mini-build sh -c 'rm -f /work/qemu-base/base-*'

clean-work: ## Delete the whole Docker build volume (next build starts from scratch, ~1 h)
	@read -p "Delete Docker volume ts210-mini-work? [y/N] " a && [ "$$a" = y ] && docker volume rm ts210-mini-work

shell: ## Interactive shell in the build container
	$(BUILD) shell

# --- Reset recovery (U-Boot writes flash 0x200000..0xffffff from file offset 2 MiB) ---------------
# Your own flash backup, made with `make backup-qts` while the NAS still runs QTS.
B0 ?= backup
SHA256 := $(shell command -v sha256sum >/dev/null 2>&1 && echo sha256sum || echo shasum -a 256)
backup-qts: ## FIRST STEP: read the whole flash of a NAS running QTS into backup/; QTS=admin@address
	@[ -n "$(QTS)" ] || { echo "usage: make backup-qts QTS=admin@NAS-ADDRESS"; exit 1; }
	tools/backup-qts.sh $(QTS) $(B0)

recovery-qts: ## Only the QTS image, from your flash backup (no build needed)
	cd $(B0) && $(SHA256) -c SHA256SUMS
	mkdir -p out/recovery/qts out/recovery/empty
	cat $(B0)/mtd0.bin $(B0)/mtd4.bin $(B0)/mtd5.bin $(B0)/mtd1.bin $(B0)/mtd2.bin $(B0)/mtd3.bin > out/recovery/qts/F_TS-210
	@[ $$(wc -c < out/recovery/qts/F_TS-210) -eq 16777216 ] && echo "out/recovery/qts/F_TS-210: 16 MiB OK" || { echo "QTS image has a wrong size"; exit 1; }

recovery-images: ## out/recovery/{qts,ours}/F_TS-210: FULL 16 MiB flash images (first 2 MiB = current U-Boot area)
	cd $(B0) && $(SHA256) -c SHA256SUMS
	cd out && $(SHA256) -c SHA256SUMS
	mkdir -p out/recovery/ours out/recovery/qts out/recovery/empty
	@# First 2 MiB: what is on the flash there NOW (U-Boot, its env, NAS Config, in flash order).
	@# Recovery should skip them; if our reading of U-Boot were wrong, it would rewrite the same bytes.
	cat $(B0)/mtd0.bin $(B0)/mtd4.bin $(B0)/mtd5.bin > out/recovery/head.bin
	@[ $$(wc -c < out/recovery/head.bin) -eq 2097152 ] || { echo "head.bin is not 2 MiB"; exit 1; }
	cat out/recovery/head.bin $(B0)/mtd1.bin $(B0)/mtd2.bin $(B0)/mtd3.bin > out/recovery/qts/F_TS-210
	cp out/uImage out/recovery/kernel.padded && truncate -s 2097152 out/recovery/kernel.padded
	cat out/recovery/head.bin out/recovery/kernel.padded out/mtd2-rootfs.bin $(B0)/mtd3.bin > out/recovery/ours/F_TS-210
	@for f in out/recovery/*/F_TS-210; do s=$$(wc -c < $$f); [ $$s -eq 16777216 ] && echo "$$f: 16 MiB OK" || { echo "$$f: $$s bytes, expected 16777216"; exit 1; }; done

settime: ## Set the NAS clock and RTC from this computer (NAS=address)
	ssh $(NAS_NEW) "ts210-config time $$(date +%s)"

recovery-good: recovery-images ## Keep the current "ours" image as the known-good one (run after it booted fine)
	mkdir -p out/recovery/good && cp out/recovery/ours/F_TS-210 out/recovery/good/F_TS-210

# Network interface of the direct cable to the NAS (macOS: e.g. en7; Linux: e.g. eth0, enx...).
IFACE ?= en7
recovery-serve: ## DHCP+TFTP for Reset recovery on the cable (macOS/Linux); IMAGE=empty|qts|good|ours IFACE=en7
	@test -f out/recovery/$(or $(IMAGE),empty)/F_TS-210 || [ "$(or $(IMAGE),empty)" = empty ] || { echo "no out/recovery/$(IMAGE)/F_TS-210: for qts run make recovery-qts first (see docs/install.md)"; exit 1; }
	@( ifconfig $(IFACE) 2>/dev/null || ip addr show $(IFACE) 2>/dev/null ) | grep -qE "inet 192\.168\.77\.10[ /]" || { echo "$(IFACE) has no 192.168.77.10. macOS: sudo ifconfig $(IFACE) alias 192.168.77.10 255.255.255.0   Linux: sudo ip addr add 192.168.77.10/24 dev $(IFACE)"; exit 1; }
	sudo sh -c 'trap "kill 0" EXIT INT TERM; $(PY) tools/recovery-dhcp.py --iface $(IFACE) --iface-ip 192.168.77.10 --client-ip 192.168.77.2 & $(PY) tools/tftp-serve.py --bind 192.168.77.10 --root out/recovery/$(or $(IMAGE),empty) --allow 192.168.77.2'

# --- Remote update of the running system (docs/install.md) --------------------------------
# Direct cable: make deploy NAS=192.168.77.2. Extra ssh options (another key): SSH_OPTS="-i ~/.ssh/key"
NAS ?= ts210.local
NAS_NEW ?= $(SSH_OPTS) root@$(NAS)
deploy: ## Write out/uImage + out/mtd2-rootfs.bin to the NAS flash (Kernel, RootFS1), verify, reboot
	ssh $(NAS_NEW) "mkdir -p /tmp/upd"
	for f in uImage mtd2-rootfs.bin SHA256SUMS; do ssh $(NAS_NEW) "cat > /tmp/upd/$$f" < out/$$f || exit 1; done
	@# Detached: an ssh drop must not stop the update between the rootfs and the kernel write.
	ssh $(NAS_NEW) ": > /tmp/upd/log; nohup ts210-update --reboot /tmp/upd > /tmp/upd/log 2>&1 < /dev/null & echo started"
	@i=0; while [ $$i -lt 120 ]; do \
	  out=$$(ssh -o ConnectTimeout=5 $(NAS_NEW) "cat /tmp/upd/log" 2>/dev/null) || { echo "NAS went away (rebooting?)"; break; }; \
	  echo "$$out" | tail -1; echo "$$out" | grep -qE "rebooting|failed|FAILED|refusing|not writing|not a|too big|does not" && break; \
	  sleep 5; i=$$((i+1)); done

post-deploy: ## Read-only health check of the live NAS after a deploy (a few seconds)
	ssh $(NAS_NEW) 'sh -s' < tests/post-deploy.sh

# --- NAS (read-only) -----------------------------------------------------------
nas-ssh: ## Interactive SSH to the NAS
	ssh $(NAS_NEW)

nas-status: ## Uptime, arrays and free space on the NAS (read-only)
	ssh $(NAS_NEW) 'uptime; cat /proc/mdstat; df -h | grep -E "Filesystem|/mnt/"'
