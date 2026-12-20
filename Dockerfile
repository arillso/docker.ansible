# syntax=docker/dockerfile:1@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183

##############################################
# Base Stage: Common configuration
##############################################
FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e AS base

# Define OCI labels for all stages
ARG BUILD_DATE
ARG ANSIBLE_VERSION
ARG VCS_REF=""
ARG TARGETPLATFORM=""

LABEL org.opencontainers.image.created="${BUILD_DATE}" \
	org.opencontainers.image.authors="Simon Baerlocher <s.baerlocher@sbaerlocher.ch>" \
	org.opencontainers.image.vendor="arillso" \
	org.opencontainers.image.licenses="MIT" \
	org.opencontainers.image.url="https://github.com/arillso/docker.ansible" \
	org.opencontainers.image.documentation="https://github.com/arillso/docker.ansible" \
	org.opencontainers.image.source="https://github.com/arillso/docker.ansible" \
	org.opencontainers.image.ref.name="Ansible ${ANSIBLE_VERSION}" \
	org.opencontainers.image.title="Ansible ${ANSIBLE_VERSION}" \
	org.opencontainers.image.description="Ansible ${ANSIBLE_VERSION} container image" \
	org.opencontainers.image.version="${ANSIBLE_VERSION}" \
	org.opencontainers.image.revision="${VCS_REF}" \
	org.opencontainers.image.architecture="${TARGETPLATFORM}"

# Common environment variables
ENV PIPX_HOME=/pipx \
	PIPX_BIN_DIR=/pipx/bin \
	PATH=/pipx/bin:$PATH

##############################################
# Builder Stage
##############################################
FROM base AS builder

WORKDIR /home

# Copy dependencies
COPY requirements.txt /requirements.txt

# Point apk at the pkg.arillso.io caching proxy for the lower-bound pins below.
# This is the BUILDER stage — it never ships, so the proxy URL stays local to
# the build. Pins use `>=` lower bounds, not exact `=`: the proxy is a
# pull-through cache, not an archive, so once Alpine rotates an old -rN out of
# dl-cdn an exact pin breaks on rebuild. `>=` lets apk take the current -rN and
# tolerates that rotation, while Renovate still lifts the lower bound and the
# text change invalidates the cache. The shared renovate-alpine preset (see
# .github/renovate.json) auto-detects every pin (no per-package markers). The
# preset hardcodes the Alpine series it resolves against, so bumping the FROM
# above to a new Alpine minor also means re-pointing that preset ref to a tag
# whose series matches.
RUN alpine_minor="v$(cut -d'.' -f1-2 /etc/alpine-release)" && \
	printf 'https://pkg.arillso.io/alpine/%s/main\nhttps://pkg.arillso.io/alpine/%s/community\n' \
		"$alpine_minor" "$alpine_minor" > /etc/apk/repositories && \
	apk add --no-cache \
	"py3-pip>=26.2.1-r1" \
	"pipx>=1.18.16-r0" \
	"ca-certificates>=20261020-r0" \
	"git>=2.56.1-r0" \
	"gcc>=15.2.0-r9" \
	"libffi-dev>=3.8.3-r0" \
	"python3-dev>=3.14.11-r0" \
	"make>=4.4.1-r4" \
	"musl-dev>=1.2.6-r7" \
	"build-base>=0.5-r4" \
	"openssh-client-common>=10.6_p2-r0" \
	"openssh-client-default>=10.6_p2-r0" \
	"rsync>=3.5.2-r1" \
	"curl>=8.24.0-r0"

# Create virtual environment and install dependencies
RUN	python3 -m venv /pipx/venvs/ansible && \
	/pipx/venvs/ansible/bin/pip install --upgrade pip --no-cache-dir && \
	/pipx/venvs/ansible/bin/pip install --no-cache-dir -r /requirements.txt && \
	mkdir -p /pipx/bin && \
	for file in /pipx/venvs/ansible/bin/*; do \
	ln -sf "$file" "/pipx/bin/$(basename "$file")"; \
	done && \
	# Cleanup
	rm -rf /var/cache/apk/* /tmp/*

# Replace the msgpack and urllib3 copies pip vendors (GHSA-6v7p-g79w-8964,
# CVE-2026-97687, CVE-2026-97689). The script carries the reasoning; it runs in
# the builder stage, so it never ships.
COPY build/vendorfix.sh /tmp/vendorfix.sh
RUN sh /tmp/vendorfix.sh /pipx/venvs/ansible msgpack "msgpack>=1.2.1" && \
	sh /tmp/vendorfix.sh /pipx/venvs/ansible urllib3 "urllib3>=2.8.0" && \
	rm -f /tmp/vendorfix.sh

##############################################
# Production Stage
##############################################
FROM base AS production

# User parameters. The ids are defined here as ARGs and mirrored into ENV below,
# because `USER` further down has to be written literally: hadolint reads that
# instruction statically and rejects ${UID} as non-numeric (DL3066) just as it
# rejects ${USER}.
#
# So overriding --build-arg UID/GID moves the account and the ENV, but not that
# literal, and the image would run as a uid it did not create. Change both
# together; the structure test asserts the metadata user and these environment
# variables, so a mismatch fails there.
ARG USER=ansible
ARG GROUP=ansible
ARG UID=1000
ARG GID=1000

ENV USER=${USER} \
	GROUP=${GROUP} \
	UID=${UID} \
	GID=${GID}

WORKDIR /home/ansible

# Install all runtime dependencies in a single layer. apk pins use `>=` lower
# bounds (not exact `=`) auto-bumped by Renovate (see .github/renovate.json),
# resolved through the pkg.arillso.io proxy configured inline in this RUN, then
# reset to the public mirrors so the shipped image does not depend on the proxy.
# The proxy is a pull-through cache, not an archive: an exact pin breaks on
# rebuild once Alpine rotates an old -rN out of dl-cdn, whereas `>=` lets apk
# take the current -rN and tolerates that rotation.
# `--upgrade` matters for packages the base image already ships (busybox,
# ssl_client, openssl, libexpat): without it apk keeps the base image's copy as
# long as it satisfies the lower bound, so a pin below the fixed -rN would leave
# a vulnerable build in place. The busybox lower bound stays at the newest -rN
# every architecture has, because Alpine does not publish the same -rN for
# x86_64 and aarch64 at the same time; `--upgrade` then takes the fixed -rN
# wherever it exists.
SHELL ["/bin/ash", "-eo", "pipefail", "-c"]
RUN alpine_minor="v$(cut -d'.' -f1-2 /etc/alpine-release)" && \
	printf 'https://pkg.arillso.io/alpine/%s/main\nhttps://pkg.arillso.io/alpine/%s/community\n' \
		"$alpine_minor" "$alpine_minor" > /etc/apk/repositories && \
	apk add --no-cache --upgrade \
	"python3>=3.14.11-r0" \
	"bash>=5.3.9-r2" \
	"git>=2.56.1-r0" \
	"curl>=8.24.0-r0" \
	"openssh-client-common>=10.6_p2-r0" \
	"openssh-client-default>=10.6_p2-r0" \
	"openssh-keygen>=10.6_p2-r0" \
	"sshpass>=1.10-r0" \
	"rsync>=3.5.2-r1" \
	"kubectl>=1.37.4-r0" \
	"helm>=3.19.0-r9" \
	"kustomize>=5.8.3-r0" \
	"jq>=1.8.2-r0" \
	"gnupg>=2.5.22-r0" \
	"openssl>=3.5.10-r0" \
	"libexpat>=2.11.0-r0" \
	"busybox>=1.38.0-r13" \
	"busybox-binsh>=1.38.0-r13" \
	"ssl_client>=1.38.0-r13" \
	"tini>=0.19.0-r3" && \
	# Reset to the public Alpine mirrors so the SHIPPED image does not depend
	# on the private build-time proxy — downstream `apk add` uses dl-cdn.
	printf 'https://dl-cdn.alpinelinux.org/alpine/%s/main\nhttps://dl-cdn.alpinelinux.org/alpine/%s/community\n' \
		"$alpine_minor" "$alpine_minor" > /etc/apk/repositories && \
	# User setup
	addgroup -g ${GID} ${GROUP} && \
	adduser -h /home/ansible -s /bin/bash -G ${GROUP} -D -u ${UID} ${USER} && \
	ln -sf /usr/bin/python3 /usr/bin/python && \
	mkdir -p /home/ansible/.gnupg /home/ansible/.ssh /data && \
	chown -R ${USER}:${GROUP} /home/ansible /data && \
	chmod 0700 /home/ansible/.gnupg /home/ansible/.ssh && \
	chmod 0755 /data && \
	rm -rf /var/cache/apk/* /tmp/*

# Copy pipx environment and create Ansible configuration
COPY --from=builder /pipx /pipx
RUN mkdir -p /etc/ansible && \
	echo 'all:' > /etc/ansible/hosts.yml && \
	echo '  hosts:' >> /etc/ansible/hosts.yml && \
	echo '    localhost:' >> /etc/ansible/hosts.yml && \
	echo '      ansible_connection: local' >> /etc/ansible/hosts.yml && \
	echo '      ansible_python_interpreter: /pipx/venvs/ansible/bin/python3' >> /etc/ansible/hosts.yml && \
	echo '[defaults]' > /etc/ansible/ansible.cfg && \
	echo 'inventory = /etc/ansible/hosts.yml' >> /etc/ansible/ansible.cfg && \
	# host_key_checking is disabled because this image targets ephemeral
	# CI/automation runs against freshly provisioned, short-lived hosts
	# whose host keys are not known ahead of time and would otherwise abort
	# the first connection. Override at runtime (ANSIBLE_HOST_KEY_CHECKING=True
	# or a mounted ansible.cfg) when connecting to persistent, trusted hosts.
	echo 'host_key_checking = False' >> /etc/ansible/ansible.cfg && \
	# Mitogen is installed and its strategy path registered, but not set as
	# the default strategy: ansible-core deprecates third-party strategy
	# plugins and warns on every run. Opt in at runtime with
	# ANSIBLE_STRATEGY=mitogen_linear.
	echo "strategy_plugins = $(/pipx/venvs/ansible/bin/python3 -c 'import os, ansible_mitogen.plugins.strategy as s; print(os.path.dirname(s.__file__))')" >> /etc/ansible/ansible.cfg && \
	echo 'stdout_callback = default' >> /etc/ansible/ansible.cfg && \
	echo 'pipelining = True' >> /etc/ansible/ansible.cfg && \
	rm -rf /tmp/*

# Use non-root user, numeric so a host can resolve the id without reading the
# image's passwd file. Literal rather than ${UID}:${GID} — see the ARG block.
USER 1000:1000
ENV ANSIBLE_FORCE_COLOR=True

# tini is PID 1: it forwards signals to the actual command and reaps the
# connection-multiplexer children Mitogen forks. Exec-form ENTRYPOINT keeps
# CMD overridable — `docker run ... arillso/ansible bash` becomes
# `/sbin/tini -- bash`, as documented in README.md.
ENTRYPOINT ["/sbin/tini", "--"]

# Default command
CMD ["ansible-playbook", "--version"]

# `docker stop` sends SIGTERM by default. Ansible implements a graceful
# interrupt path for SIGINT — it finishes the running task and prints the
# recap — but not an equivalent one for SIGTERM.
STOPSIGNAL SIGINT
