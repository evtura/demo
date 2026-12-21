# Copyright © 2026 Evtura LLC.
# SPDX-License-Identifier: Apache-2.0

# The demo's tools container: only the tools this repo uses, so that Docker
# is the only thing a user installs. The repo isn't in the image: you mount
# your checkout at /demo, and the image runs its scripts from there, so the
# two can't drift apart. It drives the host's Docker through the mounted
# socket (kind's nodes run on the host, next to this container).
#
# From the top of your checkout, a shell in a container that's removed when
# you exit it:
#
#   docker build -t evtura-demo-tools container
#   docker run --rm -it --name evtura-demo \
#     -v /var/run/docker.sock:/var/run/docker.sock -v "$PWD":/demo \
#     --add-host host.docker.internal:host-gateway evtura-demo-tools bash
#
# While it's open, `docker exec -it evtura-demo bash` gives another shell.
# In PowerShell, use -v "${PWD}:/demo" and end lines with a backtick. On
# Linux, add --user "$(id -u):$(id -g)"
# --group-add "$(stat -c %g /var/run/docker.sock)".
#
# Or keep it running in the background: with no command, it stays up until
# `docker stop evtura-demo`.
#
#   docker run -d --rm --name evtura-demo \
#     -v /var/run/docker.sock:/var/run/docker.sock -v "$PWD":/demo \
#     --add-host host.docker.internal:host-gateway evtura-demo-tools
#   docker exec -it evtura-demo bash
#
# The build context is this directory, and only this file is copied in (to
# tell when the image is older than the checkout's Dockerfile).

ARG DOCKER_CLI_VERSION=29

# Only the Docker CLI is taken from here: a static binary, no daemon.
FROM docker:${DOCKER_CLI_VERSION}-cli AS docker-cli

FROM debian:trixie-slim

# Pinned to the versions this repo was tested with. Bump them together with
# a test run.
ARG KUBECTL_VERSION=v1.36.1
ARG KIND_VERSION=v0.32.0
# Set by the builder: amd64 or arm64.
ARG TARGETARCH

LABEL org.opencontainers.image.title="Evtura demo tools" \
      org.opencontainers.image.description="The tools the evtura/demo repo needs (make, kubectl, kind, jq, openssl, curl, Docker CLI); the repo is mounted at /demo" \
      org.opencontainers.image.source="https://github.com/evtura/demo" \
      org.opencontainers.image.licenses="Apache-2.0"

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# socat: the localhost forwards (container/net.sh). tini: PID 1, so the
# forwards' processes are reaped and docker stop is prompt. procps: pkill for
# the forwards. git: the checkout is mounted, so git status and friends work
# in the container too (safe.directory: the checkout's owner is the host
# user, not the container's). The editors and less are for evtura.env.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      bash bash-completion ca-certificates curl git jq less make nano openssl \
      procps socat tini vim-tiny \
 && rm -rf /var/lib/apt/lists/* \
 && git config --system --add safe.directory /demo

COPY --from=docker-cli /usr/local/bin/docker /usr/local/bin/docker

# Each download is checked against the checksum its project publishes.
RUN case "${TARGETARCH:-}" in amd64|arm64) ;; *) echo "Unsupported TARGETARCH '${TARGETARCH:-}' (amd64 or arm64)" >&2; exit 1;; esac \
 && cd /tmp \
 && curl -fsSLo kubectl "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/${TARGETARCH}/kubectl" \
 && echo "$(curl -fsSL "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/${TARGETARCH}/kubectl.sha256")  kubectl" | sha256sum -c - \
 && install -m 0755 kubectl /usr/local/bin/kubectl \
 && curl -fsSLo "kind-linux-${TARGETARCH}" "https://github.com/kubernetes-sigs/kind/releases/download/${KIND_VERSION}/kind-linux-${TARGETARCH}" \
 && curl -fsSL "https://github.com/kubernetes-sigs/kind/releases/download/${KIND_VERSION}/kind-linux-${TARGETARCH}.sha256sum" | sha256sum -c - \
 && install -m 0755 "kind-linux-${TARGETARCH}" /usr/local/bin/kind \
 && rm -rf /tmp/* \
 && kubectl completion bash > /etc/bash_completion.d/kubectl \
 && kind completion bash > /etc/bash_completion.d/kind

# The Dockerfile this image was built from: the shell setup compares it with
# the checkout's, and says to rebuild when they differ.
COPY Dockerfile /etc/evtura-demo-tools/Dockerfile

# The shell setup lives in the checkout (container/bashrc.sh), so it's
# always the one that matches the scripts.
RUN printf '\n[ -f /demo/container/bashrc.sh ] && . /demo/container/bashrc.sh\n' >> /etc/bash.bashrc \
 && mkdir -m 1777 /home/evtura

# EVTURA_TOOLS_CONTAINER switches on the Makefile's container steps (attach
# to the kind network, the localhost forwards). The state the tools keep
# outside the repo directory goes in the checkout too, where .gitignore
# already leaves it out. HOME is writable whatever user the container runs
# as.
ENV EVTURA_TOOLS_CONTAINER=1 \
    PORT_CHECK_HOST=host.docker.internal \
    HOME=/home/evtura \
    KUBECONFIG=/demo/build/kubeconfig.internal \
    DOCKER_CONFIG=/demo/.docker

WORKDIR /demo

# The entrypoint is the checkout's, for the same reason as the shell setup.
# The last word is the script's $0, so that docker run's command is its "$@".
ENTRYPOINT ["/usr/bin/tini", "--", "/bin/bash", "-c", "if [ -f /demo/container/entrypoint.sh ]; then exec bash /demo/container/entrypoint.sh \"$@\"; fi; echo 'evtura-demo-tools: no checkout at /demo. From the top of your evtura/demo checkout, start the container with -v \"$PWD\":/demo (PowerShell: -v \"${PWD}:/demo\").' >&2; exit 1", "evtura-demo-tools"]
