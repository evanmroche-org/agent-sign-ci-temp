# A server as people have it: systemd, sudo, git, and curl. python3 and openssl are for the test itself.
ARG BASE
FROM $BASE
RUN apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
  systemd systemd-sysv dbus sudo git openssh-client curl ca-certificates iproute2 procps zsh python3 >/dev/null
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
