# =============================================================================
#  Test harness for ubuntu-setup.sh
#
#  A full Ubuntu 24.04 image running systemd as PID 1, so the parts of
#  ubuntu-setup.sh that need a real init system can be exercised. This is not a
#  VM: host-owned settings (swap, clock, CPU governor, power management) are
#  skipped.
#
#  Build:
#    docker build -t init-scripts-test .
#
#  Run (systemd needs these flags; --privileged is required for iptables
#  and swapon):
#    docker run -d --name init-test --privileged --cgroupns=host \
#      --tmpfs /run --tmpfs /run/lock \
#      -v /sys/fs/cgroup:/sys/fs/cgroup:rw \
#      -v "$PWD:/opt/init-scripts" \
#      init-scripts-test
#
#  Exec in and run the script by hand:
#    docker exec -it init-test bash
#    cd /opt/init-scripts && lib/ubuntu-setup.sh --dry-run
#    lib/ubuntu-setup.sh
#
#  Reset to a clean machine between attempts:
#    docker rm -f init-test && docker run -d ... (as above)
#
#  Teardown:
#    docker rm -f init-test
# =============================================================================

FROM ubuntu:24.04

# `container=docker` is what systemd looks for to enable its container mode.
ENV container=docker
ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
        systemd systemd-sysv dbus dbus-user-session \
        sudo procps iproute2 iputils-ping iptables kmod \
        ca-certificates curl wget gnupg less nano vim-tiny \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

# Units that either cannot work in a container or slow the boot to no purpose.
# Leaving them enabled makes `systemctl` report a degraded system, which is
# noise when you are trying to read ubuntu-setup.sh's own output.
RUN systemctl mask \
        dev-hugepages.mount \
        sys-fs-fuse-connections.mount \
        sys-kernel-config.mount \
        sys-kernel-debug.mount \
        sys-kernel-tracing.mount \
        systemd-udevd.service \
        systemd-udev-trigger.service \
        systemd-modules-load.service \
        systemd-journald-audit.socket \
        getty.target \
        console-getty.service

# ubuntu-setup.sh writes run logs to /var/log/server-init and expects a writable /run.
RUN install -d -m 0750 /var/log/server-init
VOLUME [ "/sys/fs/cgroup" ]

WORKDIR /opt/init-scripts

# systemd wants SIGRTMIN+3 for a clean shutdown; without this `docker stop`
# waits the full timeout and then kills it.
STOPSIGNAL SIGRTMIN+3

CMD [ "/sbin/init" ]
