# Copyright © 2026 Evtura LLC.
# SPDX-License-Identifier: Apache-2.0

# The tools container's shell setup: /etc/bash.bashrc in the image sources
# this file from the checkout mounted at /demo, so it runs for every
# `docker exec -it <container> bash`.
if [ -n "${PS1:-}" ]; then
	PS1='evtura-demo-tools:\w\$ '
	if ! cmp -s /demo/container/Dockerfile /etc/evtura-demo-tools/Dockerfile; then
		echo "This image was built from a different container/Dockerfile than the checkout's. Rebuild it on the host: docker build -t evtura-demo-tools container, then recreate the container."
	fi
	if [ ! -e /demo/evtura.env ]; then
		echo "Start with: cp evtura.env.example evtura.env, set ACTIVATION_CODE, then make kind/create deploy (the demo is the default). https://evtura.ai/docs/getting-started/demo has the rest."
	fi
	[ -f /etc/bash_completion ] && . /etc/bash_completion
fi
