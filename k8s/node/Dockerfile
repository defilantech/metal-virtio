# Container machine image for a Kubernetes node on a Mac: Ubuntu 24.04 (what the existing cluster's workers run),
# systemd as init, snapd for microk8s. Based on the Ubuntu example in apple/container's
# docs/container-machine.md. PROTOTYPE.
FROM docker.io/library/ubuntu:24.04
ENV container container
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      dbus systemd systemd-sysv openssh-server iproute2 iputils-ping net-tools curl ca-certificates \
      sudo vim-tiny snapd squashfs-tools udev kmod iptables ipset conntrack jq \
 && apt-get clean && rm -rf /var/lib/apt/lists/*
RUN >/etc/machine-id && mkdir -p /var/lib/dbus && >/var/lib/dbus/machine-id
RUN systemctl set-default multi-user.target \
 && systemctl mask dev-hugepages.mount sys-fs-fuse-connections.mount systemd-update-utmp.service \
      systemd-tmpfiles-setup.service console-getty.service \
 && systemctl enable snapd.socket snapd.service
