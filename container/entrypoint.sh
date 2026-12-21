#!/bin/bash
# Copyright © 2026 Evtura LLC.
# SPDX-License-Identifier: Apache-2.0

# The tools container's main process: the image's entrypoint runs this file
# from the checkout mounted at /demo (container/Dockerfile), under tini.
#
#   1. Checks that the host's Docker socket is mounted and answers.
#   2. Reattaches to the kind cluster in the current kubectl context, if there
#      is one (make container/attach): the kind network and the localhost
#      forwards don't survive a container restart.
#   3. With a command (docker run ... evtura-demo-tools bash), becomes it: the
#      container ends when the command does. Without one, stays up, for
#      `docker exec -it <container> bash`, and to keep the forwards running.
set -u

log() { echo "evtura-demo-tools: $*"; }

cd /demo || exit 1

if ! cmp -s /demo/container/Dockerfile /etc/evtura-demo-tools/Dockerfile; then
	log "Warning: this image was built from a different container/Dockerfile than the checkout's. Rebuild it: docker build -t evtura-demo-tools container"
fi

docker_ok=yes
if ! docker version > /dev/null 2>&1; then
	docker_ok=
	if [ -S /var/run/docker.sock ]; then
		log "Error: /var/run/docker.sock is mounted but this user can't use it. On Linux, add --group-add \"\$(stat -c %g /var/run/docker.sock)\" to docker run."
	else
		log "Error: can't reach Docker. Start the container with the host's Docker socket mounted: -v /var/run/docker.sock:/var/run/docker.sock"
	fi
	log "You can still look around, but kind and make deploy won't work."
fi

if [ -n "$docker_ok" ]; then
	make --no-print-directory container/attach || log "Warning: couldn't reattach to the kind cluster (see above). make kind/create tries again."
fi

if [ $# -gt 0 ]; then
	exec "$@"
fi

name="$(docker inspect -f '{{.Name}}' "$(hostname)" 2> /dev/null | sed 's|^/||')"
log "Ready: docker exec -it ${name:-<container name>} bash"
# tini forwards docker stop's SIGTERM to this process; sleep in the
# background and wait, so the signal ends it at once.
trap 'exit 0' TERM INT
sleep infinity &
wait
