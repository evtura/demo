# Copyright © 2026 Evtura LLC.
# SPDX-License-Identifier: Apache-2.0

SHELL := /bin/bash
.DEFAULT_GOAL := help

# ---------------------------------------------------------------------------
# Settings. Put yours in evtura.env (gitignored; start from
# evtura.env.example) rather than editing this file:
#   cp evtura.env.example evtura.env
# Precedence: command line > environment > evtura.env > the defaults below.
# `make help` shows each setting's value and where it came from.
# ---------------------------------------------------------------------------

# Everything generated locally lives under build/ (gitignored), which is
# itself a kustomize Component that base/kustomization.yaml pulls in - see
# `config` below.
BUILD_DIR       := build

# The settings file. Set ENV_FILE on the command line or in the environment
# to use another one, e.g. `make deploy ENV_FILE=staging.env`; it can't be set
# inside the file itself. A missing evtura.env is fine (everything keeps its
# default), but a missing file named explicitly is an error.
#
# ENV_FILE and _ENV_FILE_MODE are exported so that sub-makes read the same
# file the same way.
ifeq ($(origin ENV_FILE),undefined)
  ENV_FILE := evtura.env
  _ENV_FILE_MODE := optional
else
  _ENV_FILE_MODE ?= required
endif
export ENV_FILE _ENV_FILE_MODE

# scripts/env-to-mk.sh turns the dotenv file into make syntax (escaping $ and
# #, so any value works) in $(BUILD_DIR)/env.mk, which is included right here,
# before the `?=` defaults below. It runs on every invocation, so the include
# always matches the file. Each setting it writes only applies if the variable
# isn't already defined, which is what lets the command line and the
# environment win over the file. It records the source of each value in
# _ENV_SRC_<NAME>, for `make help`.
_ENV_STATUS := $(shell mkdir -p $(BUILD_DIR) && umask 077 && bash scripts/env-to-mk.sh '$(ENV_FILE)' evtura.env.example $(_ENV_FILE_MODE) > $(BUILD_DIR)/env.mk.tmp && mv $(BUILD_DIR)/env.mk.tmp $(BUILD_DIR)/env.mk && echo ok)
ifneq ($(_ENV_STATUS),ok)
  $(error Could not read the settings file $(ENV_FILE); see the error above)
endif
include $(BUILD_DIR)/env.mk

# The demo (overlays/demo) is the default: make deploy sets up Evtura and the
# demo on kind. OVERLAY_DIR=overlays/kind deploys Evtura alone; any other
# overlay is for a cluster other than kind.
OVERLAY_DIR          ?= overlays/demo

# The demo is the overlays/demo overlay. DEMO is yes when it's the
# one in use. It adds the demo's host ports to the kind cluster
# (scripts/kind-ports.sh reads it), and the demo's steps to deploy, status
# and undeploy.
DEMO_OVERLAY         := overlays/demo
DEMO                 := $(if $(filter $(DEMO_OVERLAY) $(DEMO_OVERLAY)/ ./$(DEMO_OVERLAY),$(OVERLAY_DIR)),yes)
export DEMO

# Activation / admin bootstrap.
# ACTIVATION_CODE is only ever sent to the API by `activate` and `deploy` - it
# stays a make variable and must never reach the Secret, ConfigMap or manifests
# (`config` checks). It can live in evtura.env, but codes expire within 24
# hours, so a saved one only helps until then.
ACTIVATION_CODE      ?= 
# How long, in seconds, `activate` and `deploy` keep retrying the activation call.
ACTIVATE_TIMEOUT     ?= 300
# The name Evtura and the Evtura portal show for this Deployment. `activate`
# and `deploy` send it to the API with the activation code, or on its own to an
# active Deployment when no code is set. Unset or empty, the Deployment has no
# name (an active one's earlier name is cleared), and the portal shows the
# activation code's name. Use a label such as staging-cluster, never personal
# data.
DEPLOYMENT_NAME      ?=

# Internal, leave unset. Written only to the evtura-secret-env Secret when set.
# They work in evtura.env like any other setting, but evtura.env.example
# deliberately doesn't list them (see UNLISTED in scripts/env-to-mk.sh), and
# `make help` only shows them when they're set.
PORTAL_V             ?=
PORTAL_M             ?=

# Database (used by both the Evtura app and, in the kind overlay, the local
# Postgres container). Defaults are dev-only placeholders - override for
# anything beyond throwaway local testing.
DB_HOST              ?= postgres
DB_PORT              ?= 5432
DB_USER              ?= postgres
DB_PASSWORD          ?= postgres
DB_NAME              ?= evtura
DB_SSL_MODE          ?= require
DB_SERVER_SSL_MODE   ?= on

# Container image. Override individual parts or set EVTURA_IMAGE directly.
IMAGE_REGISTRY       ?= ghcr.io
IMAGE_TAG            ?= latest

# One of: production, beta. Selects which published build to deploy. The
# cluster pulls it from the registry itself, kind's nodes included. Overriding
# IMAGE_REPOSITORY or EVTURA_IMAGE directly still works as an escape hatch regardless of BUILD_CHANNEL.
BUILD_CHANNEL        ?= beta

ifeq ($(BUILD_CHANNEL),production)
  IMAGE_REPOSITORY   ?= evtura/evtura
else ifeq ($(BUILD_CHANNEL),beta)
  IMAGE_REPOSITORY   ?= evtura/beta/evtura
else ifeq ($(BUILD_CHANNEL),dev)
  # Login-protected: kind/load-image puts it on the kind nodes.
  IMAGE_REPOSITORY   ?= evtura/dev/evtura
else
  $(error Unknown BUILD_CHANNEL '$(BUILD_CHANNEL)' - must be one of: production, beta)
endif

EVTURA_IMAGE         ?= $(IMAGE_REGISTRY)/$(IMAGE_REPOSITORY):$(IMAGE_TAG)
# Always for :latest, so that a redeploy (whose new bootstrap key restarts the
# pods) runs the current build of the tag; IfNotPresent for a fixed tag. An
# image kind/load-image put on the nodes always uses IfNotPresent: the nodes
# have no login to pull it with.
ifeq ($(BUILD_CHANNEL),dev)
EVTURA_IMAGE_PULL_POLICY ?= IfNotPresent
else ifeq ($(IMAGE_TAG),latest)
EVTURA_IMAGE_PULL_POLICY ?= Always
else
EVTURA_IMAGE_PULL_POLICY ?= IfNotPresent
endif

# The kind cluster's name.
#
# With the demo (DEMO=yes), it's evtura unless set, and the demo has a
# kubeconfig of its own: $(BUILD_DIR)/kubeconfig, written by kind/create and
# exported as KUBECONFIG below, so every target and script acts on the demo's
# kind cluster whatever kubectl's current context is, and the user's
# ~/.kube/config is never read or written. In the tools container it's
# $(BUILD_DIR)/kubeconfig.internal, the same cluster at its address on the
# kind network. scripts/demo-kubeconfig.sh writes and checks them.
#
# Without the demo, deploy goes to whatever cluster the current context is,
# as before, and this is derived from the current kubectl context when it
# looks like a kind context ("kind-<name>"); empty otherwise. Override
# explicitly if detection guesses wrong. Used by `kind/load-image` to know
# which kind cluster to load into - an empty value here means "current
# context isn't kind", so this must NOT default to a fixed name.
# `kind/create`/`kind/delete` fall back to a fixed default ("evtura")
# themselves, only when this is unset - see below.
ifeq ($(DEMO),yes)
KIND_CLUSTER_NAME    ?= evtura
DEMO_KUBECONFIG      := $(abspath $(BUILD_DIR)/kubeconfig$(if $(EVTURA_TOOLS_CONTAINER),.internal))
export KUBECONFIG    := $(DEMO_KUBECONFIG)
else
KIND_CLUSTER_NAME    ?= $(shell kubectl config current-context 2>/dev/null | sed -n 's/^kind-//p')
endif
# scripts/demo-kubeconfig.sh, with the build directory it writes to.
DEMO_KUBECONFIG_SH   := BUILD_DIR='$(BUILD_DIR)' bash scripts/demo-kubeconfig.sh

# kind cluster topology used by `kind/create`.
KIND_CONFIG          ?= kind-config.yaml

# The ports on this machine that a kind cluster publishes Evtura and the demo
# on: five in a row from HOST_PORT_BASE, 10440-10444 unless you set another.
#   HOST_PORT_BASE      Evtura API             API_HOST_PORT
#   HOST_PORT_BASE + 1  Postgres               POSTGRES_HOST_PORT
#   HOST_PORT_BASE + 2  Grafana (demo)         GRAFANA_HOST_PORT
#   HOST_PORT_BASE + 3  Envoy HTTPS (demo)     DEMO_ENVOY_TLS_HOST_PORT
#   HOST_PORT_BASE + 4  Envoy HTTP (demo)      DEMO_ENVOY_HOST_PORT
# Change HOST_PORT_BASE to move them all when something here already uses one,
# or set one of the five to move just that port. The demo's three are only
# published, and only checked, when DEMO is yes; the metric stores have none
# (Grafana is the way to them). kind fixes a cluster's ports when it creates
# it, so set these before `make kind/create`; to change one later, recreate the
# cluster (`make kind/delete`, then `make kind/create`). `kind/create` fills
# them into $(KIND_CONFIG), and `kind/check-ports` stops with the reason when
# a setting no longer matches the running cluster. API_HOST_PORT is also the
# local port every API call from this Makefile goes to, on any cluster.
# scripts/kind-ports.sh.
HOST_PORT_BASE       ?= 10440
_HOST_PORTS          := $(shell b='$(HOST_PORT_BASE)'; expr "x$$b" : 'x[0-9][0-9]*$$' > /dev/null && echo $$b $$((b + 1)) $$((b + 2)) $$((b + 3)) $$((b + 4)))
API_HOST_PORT        ?= $(word 1,$(_HOST_PORTS))
POSTGRES_HOST_PORT   ?= $(word 2,$(_HOST_PORTS))
GRAFANA_HOST_PORT    ?= $(word 3,$(_HOST_PORTS))
DEMO_ENVOY_TLS_HOST_PORT ?= $(word 4,$(_HOST_PORTS))
DEMO_ENVOY_HOST_PORT ?= $(word 5,$(_HOST_PORTS))
export HOST_PORT_BASE API_HOST_PORT POSTGRES_HOST_PORT GRAFANA_HOST_PORT DEMO_ENVOY_HOST_PORT DEMO_ENVOY_TLS_HOST_PORT

# The address the kind cluster publishes all of the ports above on: this
# machine only, unless you need another machine to reach the cluster (another
# address of this machine, or 0.0.0.0 for all). Fixed when the cluster is
# created, like the ports. kind-config.yaml says why. With any other address,
# kind/create warns and asks first (CONFIRM=yes answers ahead).
HOST_LISTEN_ADDRESS  ?= 127.0.0.1
export HOST_LISTEN_ADDRESS

# Grafana's admin password. Like DB_PASSWORD, it only applies when Grafana
# first creates its database, so decide on it before the first demo deploy.
GRAFANA_ADMIN_PASSWORD ?= admin
# What anonymous visitors to Grafana can do: Editor (change and save
# dashboards) or Viewer (look only).
GRAFANA_ANONYMOUS_ROLE ?= Editor
# Seconds `demo/wait` gives each demo workload to become ready.
DEMO_WAIT_TIMEOUT    ?= 180
# Whether `deploy` configures Evtura for the demo (demo/configure, then
# demo/verify) once the workloads are up: true or false.
DEMO_CONFIGURE       ?= true
# Seconds demo/configure waits for Evtura to apply each change, and then for
# everything to be live (demo/fault too).
DEMO_PUBLISH_TIMEOUT ?= 90

# The demo's optional AI validation workflows (make demo/ai). They use
# your Claude account and cost money. CLAUDE_PLATFORM_WORKSPACE_API_KEY is a Claude Platform API key for a
# workspace of your Claude organization; never set it on the command line,
# where any process listing shows it. CLAUDE_PLUGIN_DIR is a checkout of the
# Evtura toolkit for Claude, whose skills make demo/ai syncs (it offers to clone the
# public repo if there's none). DEMO_AI is what make deploy does about them
# when the key is set: ask (one question, with every step and its cost), yes
# (run make demo/ai, which asks that one question) or no (never offer them,
# and no note about them).
CLAUDE_PLATFORM_WORKSPACE_API_KEY ?=
CLAUDE_PLUGIN_DIR    ?= ../claude
DEMO_AI              ?= ask

# Port ranges (inclusive) exposed outside the cluster for the Envoy servers
# and Otel receivers that Evtura creates at runtime. Evtura only opens these
# on the pod itself; `config` renders them into the ext-evtura-envoy /
# ext-evtura-otel LoadBalancer Services, one Service port per port with
# targetPort == port. Pick the ports you assign to your Envoy server / Otel
# receiver resources from inside these ranges, or they stay reachable only
# from inside the cluster. Keep the ranges small - every port is its own
# Service port entry.
ENVOY_PORT_START     ?= 18000
ENVOY_PORT_END       ?= 18004
OTEL_PORT_START      ?= 4317
OTEL_PORT_END        ?= 4321

# The admin key files live in keys/ (gitignored, mode 0700) and are not
# settings:
#   keys/bootstrap.key  Written with a new random key by every `make deploy`
#                       (`bootstrap-key`), and given to evtura as
#                       ADMIN_BOOTSTRAP_API_KEY. evtura adds it as an admin
#                       API key valid for 24 hours when a pod starts with it.
#   keys/admin.key      A one-year admin API key that `deploy` and `activate`
#                       create through the API once the Deployment is active,
#                       and only replace when it's missing, refused or within
#                       a month of expiring. This is the key to use.
# scripts/activate-evtura.sh reads both, from these exported names.
#
# keys/ is deliberately not under build/: `make clean` and `make distclean`
# delete build/, and the admin key has to outlive that. `keys-dir` creates the
# folder.
KEYS_DIR           := keys
BOOTSTRAP_KEY_FILE := $(KEYS_DIR)/bootstrap.key
API_KEY_FILE       := $(KEYS_DIR)/admin.key
export KEYS_DIR BOOTSTRAP_KEY_FILE API_KEY_FILE

# Ordinary users that `deploy` and `activate` create once the Deployment is
# active, each with an API key in $(KEYS_DIR)/<user>.key, so there's someone
# other than the admin to try role-based access with. They start with the
# mcp-server-user role only: their key is accepted and they can see nothing.
# Comma-separated; set it to nothing (SAMPLE_USERS=) to create none. The same
# step writes $(KEYS_DIR)/claude.config.json, the profiles file the
# Evtura toolkit for Claude reads: Amber (the admin) plus one profile per sample user.
# scripts/sample-users.sh does both.
SAMPLE_USERS         ?= izzy,walter,sam,suzy
export SAMPLE_USERS

EVTURA_CERT_DIR := $(BUILD_DIR)/certs/evtura
DB_CERT_DIR    := $(BUILD_DIR)/certs/db
SETTINGS_DIR    := $(BUILD_DIR)/settings

# ext-evtura-api from this machine. The certificate's SAN includes localhost.
EVTURA_API_URL  := https://localhost:$(API_HOST_PORT)

# Read from base/kustomization.yaml so the namespace is only set in one place.
NAMESPACE       := $(shell sed -n 's/^namespace: *//p' base/kustomization.yaml)
KUBECTL_NS      := kubectl -n $(NAMESPACE)

# The demo's namespaces, read from their kustomization.yaml the same way.
OBS_NAMESPACE   := $(shell sed -n 's/^namespace: *//p' $(DEMO_OVERLAY)/observability/kustomization.yaml)
KUBECTL_OBS     := kubectl -n $(OBS_NAMESPACE)
FLEET_NAMESPACE := $(shell sed -n 's/^namespace: *//p' $(DEMO_OVERLAY)/envoy-fleet/kustomization.yaml)
# The demo's metric stores, one per workspace: Deployment, Service, PVC and
# TLS Secret prometheus-<store>, in $(OBS_NAMESPACE)
# (overlays/demo/observability/prometheus/). Grafana's datasource for each is
# prom-<store>.
DEMO_STORES     := infra web sales support
# Generated settings for the demo overlay, a Component like build/ itself.
DEMO_BUILD_DIR  := $(BUILD_DIR)/demo
# The demo's TLS material (scripts/generate-demo-certs.sh), next to Evtura's.
DEMO_CERT_DIR   := $(BUILD_DIR)/certs/demo

.PHONY: help check-tools check-tools/quiet check-kubeconfig check-kind check-evtura-healthy \
        certs regen-certs keys-dir bootstrap-key config kind/load-image \
        kind/create kind/delete kind/kubeconfig kind/kubeconfig/hint kind/check-ports container/attach \
        deploy activate activate/after-deploy redeploy upgrade undeploy \
        status logs clean distclean \
        check-demo check-demo-tools demo/apply demo/wait demo/configure demo/verify demo/reset demo/urls \
        demo/traffic demo/traffic/show demo/traffic/stop demo/backend/scale demo/backend/kill \
        demo/envoy/scale demo/fault demo/fault/clear demo/reset-scenarios demo/fleet/rebuild \
        demo/metrics/wipe demo/grafana/reset demo/grafana/export demo/grafana/import demo/status \
        demo/ai demo/ai/status demo/ai/try demo/ai/remove demo/ai/is-set-up demo/ai/offer

# Every setting evtura.env can hold, in the order `make help` lists them, and
# the ones it only reports as set/not set. Keep in step with
# evtura.env.example (the list of valid names) and FREE_TEXT in
# scripts/env-to-mk.sh.
SETTINGS := OVERLAY_DIR DEPLOYMENT_NAME \
            ACTIVATION_CODE ACTIVATE_TIMEOUT SAMPLE_USERS \
            DB_HOST DB_PORT DB_USER DB_PASSWORD DB_NAME DB_SSL_MODE DB_SERVER_SSL_MODE \
            BUILD_CHANNEL IMAGE_REGISTRY IMAGE_REPOSITORY IMAGE_TAG EVTURA_IMAGE EVTURA_IMAGE_PULL_POLICY \
            KIND_CLUSTER_NAME KIND_CONFIG HOST_PORT_BASE API_HOST_PORT POSTGRES_HOST_PORT \
            ENVOY_PORT_START ENVOY_PORT_END OTEL_PORT_START OTEL_PORT_END \
            GRAFANA_HOST_PORT DEMO_ENVOY_HOST_PORT DEMO_ENVOY_TLS_HOST_PORT HOST_LISTEN_ADDRESS \
            GRAFANA_ADMIN_PASSWORD GRAFANA_ANONYMOUS_ROLE DEMO_WAIT_TIMEOUT DEMO_CONFIGURE DEMO_PUBLISH_TIMEOUT \
            CLAUDE_PLATFORM_WORKSPACE_API_KEY CLAUDE_PLUGIN_DIR DEMO_AI \
            $(if $(PORTAL_V),PORTAL_V) $(if $(PORTAL_M),PORTAL_M)
SECRET_SETTINGS := ACTIVATION_CODE DB_PASSWORD PORTAL_V PORTAL_M GRAFANA_ADMIN_PASSWORD CLAUDE_PLATFORM_WORKSPACE_API_KEY

# $(call shq,<text>): <text> as one single-quoted shell word.
shq = '$(subst ','\'',$(1))'
# $(call setting-source,<name>): where a setting's value came from.
setting-source = $(if $(_ENV_SRC_$(1)),$(_ENV_SRC_$(1)),$(if $(filter command line,$(origin $(1))),command line,$(if $(filter environment%,$(origin $(1))),environment,default)))
# $(call setting-value,<name>): the value to show; secrets only as set/not set.
# EMPTY_SHOWS_<name> is what an empty setting means, where "(empty)" says too little.
EMPTY_SHOWS_DEPLOYMENT_NAME := none (the activation code's name)
setting-value = $(if $(filter $(1),$(SECRET_SETTINGS)),$(if $($(1)),set,not set),$(if $($(1)),$($(1)),$(or $(EMPTY_SHOWS_$(1)),(empty))))

# The settings section is filled in from the settings as resolved for this
# invocation, so `make help BUILD_CHANNEL=production ...` shows exactly what
# `make deploy BUILD_CHANNEL=production ...` would use. Secrets are only reported as
# set/not set, never printed.
help:
	@echo "Evtura on kind"
	@echo ""
	@echo "Getting started"
	@echo "  make check-tools                                    which of the tools this repo needs are installed"
	@echo "  cp evtura.env.example evtura.env                    your settings (gitignored); edit it"
	@echo "  make kind/create                                    local 3-node kind cluster"
	@echo "  make deploy                                         deploy, and activate if ACTIVATION_CODE is set"
	@echo "  make status                                         pods/services in namespace '$(NAMESPACE)'"
	@echo "  make logs                                           Evtura's recent logs, every member (TAIL=<lines>)"
	@echo ""
	@echo "Settings come from $(ENV_FILE)$(if $(wildcard $(ENV_FILE)),, (not found, so all defaults)). Override one for a single"
	@echo "call with NAME=value on the command line. Every name is described in evtura.env.example."
	@echo ""
	@printf '  %-26s %-44s %s\n' SETTING VALUE SOURCE
	@$(foreach v,$(SETTINGS),printf '  %-26s %-44s %s\n' $(v) $(call shq,$(call setting-value,$(v))) $(call shq,$(call setting-source,$(v)));)
	@f=$(call shq,$(_ENV_SRC_ACTIVATION_CODE)); \
	if [ -n "$$f" ] && [ -f "$$f" ]; then \
		m=$$(stat -f %m "$$f" 2>/dev/null || stat -c %Y "$$f"); \
		h=$$(( ($$(date +%s) - m) / 3600 )); \
		if [ "$$h" -ge 24 ]; then \
			echo "  Note: ACTIVATION_CODE is from $$f, last edited $$h hours ago. Codes expire within 24 hours, so it has probably expired."; \
		else \
			echo "  Note: ACTIVATION_CODE is from $$f, last edited $$h hours ago. Codes expire within 24 hours."; \
		fi; \
	fi
	@echo ""
	@echo "Endpoints (kind, via kind-config.yaml port mappings; ports are API_HOST_PORT and POSTGRES_HOST_PORT)"
	@echo "  Evtura API   $(EVTURA_API_URL)   self-signed: curl -k, or trust $(EVTURA_CERT_DIR)/api-ca.crt"
	@echo "  Postgres     localhost:$(POSTGRES_HOST_PORT)"
	@echo "  Envoy/Otel   not mapped to the host:"
	@echo "               kubectl -n $(NAMESPACE) port-forward svc/ext-evtura-envoy $(ENVOY_PORT_START):$(ENVOY_PORT_START)"
	@echo "  Other clusters: LoadBalancer addresses from 'make status'"
	@echo ""
	@echo "Targets"
	@echo "  check-tools                      list the required and optional tools, found or missing"
	@echo "  deploy / redeploy / upgrade      apply with a new bootstrap key and wait for the rollout"
	@echo "  activate                         activate, change the code, or resume after a stop"
	@echo "                                   deploy and activate keep an admin API key in $(API_KEY_FILE),"
	@echo "                                   one per sample user in $(KEYS_DIR)/, and the Evtura toolkit's profiles"
	@echo "  undeploy                         remove the deployment; asks whether to remove the data too"
	@echo "                                   (asks, then confirms; REMOVE_DATA=yes|no and CONFIRM=yes answer ahead)"
	@echo "  certs / regen-certs / config     generate build/ (config runs on every deploy)"
	@echo "  kind/delete                      delete the kind cluster and all its data (asks; CONFIRM=yes answers ahead)"
	@echo "  kind/kubeconfig                  the demo: write build/kubeconfig again from kind"
	@echo "  clean                            delete generated config in build/ (keeps certs)"
	@echo "  distclean                        delete all of build/, certs included"
	@echo ""
	@echo "Demo (OVERLAY_DIR=$(DEMO_OVERLAY)$(if $(DEMO),, - not in use); see https://evtura.ai/docs/getting-started/demo)"
	@echo "  demo/status / demo/urls          everything about the demo / its addresses"
	@echo "  demo/apply / demo/wait           apply the demo's workloads / wait for them (deploy runs both)"
	@echo "  demo/configure / demo/verify     set up Evtura from $(DEMO_OVERLAY)/evtura/ / check it end to end (deploy runs both)"
	@echo "  demo/traffic ROUTE= SHAPE= RATE= PEAK= MIX=  change one route's traffic (PERIOD= REPLICAS= for all)"
	@echo "                                   routes: $(TRAFFIC_ROUTES) (or all); shapes: $(TRAFFIC_SHAPES)"
	@echo "  demo/traffic/show / demo/traffic/stop        each route's settings / silence"
	@echo "  demo/backend/scale BACKEND= N= / demo/backend/kill    break one team's backend"
	@echo "                                   backends: $(DEMO_BACKEND_NAMES)"
	@echo "  demo/envoy/scale N=0..2          lose a proxy"
	@echo "  demo/fault CONFIG= ABORT_PCT= DELAY_PCT= DELAY_MS=   faults on one config's routes, through Evtura"
	@echo "                                   configs: $(FAULT_CONFIGS); demo/fault/clear [CONFIG=]"
	@echo "  demo/reset-scenarios             no faults, starting backends, 2 proxies, starting traffic"
	@echo "  demo/fleet/rebuild               delete and recreate the Envoy fleet's namespace"
	@echo "  demo/reset                       delete what demo/configure made in Evtura (asks)"
	@echo "  demo/metrics/wipe / demo/grafana/reset      start Prometheus / Grafana again empty (asks)"
	@echo "  demo/grafana/export / import     dashboard edits into the repo / the repo's over Grafana's (asks)"
	@echo "  demo/ai                          optional AI validation workflows: costs money, asks once with every step"
	@echo "  demo/ai/status / try / remove    what's set up / watch them decide (asks) / delete them (asks; SKILLS=yes: the skills too)"

# ---------------------------------------------------------------------------
# Cluster lifecycle (kind only)
#
# Optional convenience for spinning up a disposable local cluster to try
# Evtura out on. Not required if you already have a cluster and a
# properly configured kubeconfig - see check-kubeconfig below.
# ---------------------------------------------------------------------------

check-kind:
	@bash scripts/check-tools.sh --require kind

# Uses KIND_CLUSTER_NAME if it detected an active kind context, else falls
# back to a fixed default name ("evtura") - needed since KIND_CLUSTER_NAME
# itself must stay empty (not default to a fixed name) when no kind
# context is active, for kind/load-image's non-kind-cluster detection above
# to keep working. `kind create cluster` errors out if a cluster with this
# name already exists, so check first and skip with a clear message
# instead (mirrors how `certs` below checks for existing cert files before
# regenerating). With the demo, kind writes the cluster's kubeconfig to the
# demo's own file ($(DEMO_KUBECONFIG), see KIND_CLUSTER_NAME above), so the
# user's ~/.kube/config and its current context stay as they were. Without
# the demo, `kind create cluster` switches the current kubectl context to
# `kind-<name>` as a side effect, so the very next `make deploy` picks it up
# automatically via check-kubeconfig/kind/load-image's existing context
# auto-detection - no extra context-switch step needed.
#
# In the tools container (EVTURA_TOOLS_CONTAINER=1), both
# branches then attach the container to the cluster: the kind network, an internal kubeconfig, and localhost
# forwards to the node ports, so the rest of this Makefile works unchanged.
kind/create: check-kind
	@name='$(KIND_CLUSTER_NAME)'; name=$${name:-evtura}; \
	if kind get clusters 2>/dev/null | grep -qx "$$name"; then \
		echo "kind cluster '$$name' already exists, skipping (kubectl context: kind-$$name)."; \
	else \
		bash scripts/kind-ports.sh free || exit 1; \
		bash scripts/kind-ports.sh render $(KIND_CONFIG) $(BUILD_DIR)/kind-config.yaml || exit 1; \
		if [ '$(HOST_LISTEN_ADDRESS)' != 127.0.0.1 ]; then \
			ports="$$(bash scripts/kind-ports.sh forwards | awk '{print $$1}' | tr '\n' ' ' | sed 's/ $$//')"; \
			echo "Warning: HOST_LISTEN_ADDRESS is $(HOST_LISTEN_ADDRESS), not 127.0.0.1: the cluster's ports ($$ports) will be"; \
			echo "reachable from other machines on your network, including Grafana, which needs no login, and Postgres."; \
			confirm='$(CONFIRM)'; \
			if [ "$$confirm" != yes ]; then \
				if [ -t 0 ]; then $(ASK) "Create the cluster with its ports open to the network? [y/N] " && confirm=yes; \
				else echo "There's no terminal to confirm on. Pass CONFIRM=yes to go ahead."; fi; \
			fi; \
			[ "$$confirm" = yes ] || { echo "Stopped. No cluster was created. Leave HOST_LISTEN_ADDRESS unset to keep the ports to this machine."; exit 1; }; \
		fi; \
		kind create cluster --name "$$name" --config $(BUILD_DIR)/kind-config.yaml $(if $(DEMO),--kubeconfig "$(KUBECONFIG)") || exit 1; \
	fi; \
	$(if $(DEMO),$(DEMO_KUBECONFIG_SH) write "$$name" || exit 1;) \
	if [ -n "$$EVTURA_TOOLS_CONTAINER" ]; then $(if $(DEMO),HOST_KUBECONFIG='$(BUILD_DIR)/kubeconfig') bash container/net.sh attach "$$name"; fi
	$(if $(DEMO),@$(MAKE) --no-print-directory kind/kubeconfig/hint)

# How to run kubectl by hand on the demo's cluster. kind/create and demo/urls
# (the end of make deploy) print it.
kind/kubeconfig/hint:
	@echo ""
	@echo "kubectl on the demo's cluster uses its own kubeconfig, not ~/.kube/config. From the top of this folder:"
	@echo '  export KUBECONFIG=$$PWD/$(BUILD_DIR)/kubeconfig'
	@if [ -n "$$EVTURA_TOOLS_CONTAINER" ]; then echo "  (on the host; in this container, kubectl already uses $(BUILD_DIR)/kubeconfig.internal)"; fi

# The demo's kubeconfig, written again from kind: after the cluster was
# deleted or recreated outside make, which check-kubeconfig reports.
kind/kubeconfig: check-demo check-kind
	@$(DEMO_KUBECONFIG_SH) write '$(KIND_CLUSTER_NAME)' && echo "Wrote $(DEMO_KUBECONFIG) for kind cluster '$(KIND_CLUSTER_NAME)'."
	@if [ -n "$$EVTURA_TOOLS_CONTAINER" ]; then HOST_KUBECONFIG='$(BUILD_DIR)/kubeconfig' bash container/net.sh attach '$(KIND_CLUSTER_NAME)'; fi

# The tools container's entrypoint runs this on every start: the network and
# the forwards don't survive a container restart. Does nothing without a
# cluster. Only for the tools container.
container/attach:
	@if [ -z "$$EVTURA_TOOLS_CONTAINER" ]; then echo "container/attach is only for the tools container."; exit 1; fi
	@name='$(KIND_CLUSTER_NAME)'; name=$${name:-evtura}; $(if $(DEMO),HOST_KUBECONFIG='$(BUILD_DIR)/kubeconfig') bash container/net.sh attach "$$name"

# On a kind cluster, checks that API_HOST_PORT and POSTGRES_HOST_PORT are the
# ports the cluster was created with: they're fixed at creation, so a setting
# changed since would send every call to a port nothing answers on. Silent
# when they match, on any other cluster, and when it can't tell (no docker).
kind/check-ports:
	@if [ -n "$(KIND_CLUSTER_NAME)" ]; then \
		bash scripts/kind-ports.sh verify "$(KIND_CLUSTER_NAME)"; \
	else \
		bash scripts/kind-ports.sh check; \
	fi

# Asks first (CONFIRM=yes answers ahead): the cluster's data goes with it.
kind/delete: check-kind
	@name='$(KIND_CLUSTER_NAME)'; name=$${name:-evtura}; \
	if kind get clusters 2>/dev/null | grep -qx "$$name"; then \
		confirm='$(CONFIRM)'; \
		if [ "$$confirm" != yes ]; then \
			echo "y deletes the kind cluster '$$name': all data is wiped, and Evtura then needs reactivating with a new activation code."; \
			if [ -t 0 ]; then $(ASK) "Delete the cluster? [y/N] " && confirm=yes; \
			else echo "There's no terminal to confirm on. Pass CONFIRM=yes to go ahead."; fi; \
		fi; \
		[ "$$confirm" = yes ] || { echo "Stopped. Nothing was deleted."; exit 1; }; \
		kind delete cluster --name "$$name" $(if $(DEMO),--kubeconfig "$(KUBECONFIG)") || exit 1; \
	else \
		echo "No kind cluster named '$$name' found, nothing to delete."; \
	fi; \
	$(if $(DEMO),$(DEMO_KUBECONFIG_SH) remove;) \
	if [ -n "$$EVTURA_TOOLS_CONTAINER" ]; then bash container/net.sh detach; fi

# ---------------------------------------------------------------------------
# Preconditions
# ---------------------------------------------------------------------------

# Every tool this repo uses, found or missing, in one table; fails if a
# required one is missing. Needs no cluster. scripts/check-tools.sh holds the
# list, and the other targets' own tool checks go through it too.
check-tools:
	@bash scripts/check-tools.sh

# The same check for `deploy` and `activate`: silent when every required tool
# is there, the full table when one isn't, so that's found before anything is
# generated or applied.
check-tools/quiet:
	@bash scripts/check-tools.sh --quiet

# With the demo, the cluster is the demo's kind cluster, through its own
# kubeconfig (see KIND_CLUSTER_NAME): it must exist, and the kubeconfig must
# point at it. A demo created before it had its own kubeconfig gets one here.
check-kubeconfig:
	@bash scripts/check-tools.sh --require kubectl
ifeq ($(DEMO),yes)
	@$(DEMO_KUBECONFIG_SH) check '$(KIND_CLUSTER_NAME)'
	@kubectl cluster-info >/dev/null 2>&1 || { \
		echo "Error: kubectl cannot reach the demo's kind cluster '$(KIND_CLUSTER_NAME)' through $(DEMO_KUBECONFIG)."; \
		echo "Is Docker running? make kind/kubeconfig writes the kubeconfig again."; \
		exit 1; \
	}
else
	@if [ -z "$$KUBECONFIG" ] && [ ! -f "$$HOME/.kube/config" ]; then \
		echo "Error: no kubeconfig found. Set \$$KUBECONFIG or configure $$HOME/.kube/config."; \
		exit 1; \
	fi
	@kubectl cluster-info >/dev/null 2>&1 || { \
		echo "Error: kubectl cannot reach a cluster with your current context."; \
		echo "Check that your kubeconfig is pointed at a running (kind) cluster."; \
		exit 1; \
	}
endif

# Guards `redeploy`/`upgrade` (NOT plain `deploy`, which also has to work
# for a from-scratch first deploy) against pushing a change onto a
# StatefulSet whose pods are already unhealthy. Kubernetes' default
# RollingUpdate/OrderedReady strategy refuses to advance past pods that
# aren't Ready, so if the existing pods are already stuck, a new revision
# just sits in the Secret/StatefulSet spec forever without ever reaching a
# pod - this looks exactly like "my change isn't applying" with no error
# from `kubectl apply` or even from `kubectl rollout status` (it just
# times out). Catch it here instead, with a clear diagnosis and fix, so
# you don't have to work that out from scratch again.
#
# FORCE=yes skips this check. You need it for exactly the case this check
# exists to guard against: the pods are ALREADY unhealthy, and the
# redeploy/upgrade you're about to run is itself the fix (e.g. the new
# bootstrap key every deploy brings) - without FORCE=yes you'd be stuck unable
# to apply the very fix that would clear the block.
check-evtura-healthy: check-kubeconfig
	@if [ "$(FORCE)" = "yes" ]; then \
		echo "FORCE=yes - skipping the evtura health preflight check."; \
	elif $(KUBECTL_NS) get statefulset/evtura >/dev/null 2>&1; then \
		total=$$($(KUBECTL_NS) get statefulset/evtura -o jsonpath='{.status.replicas}'); \
		ready=$$($(KUBECTL_NS) get statefulset/evtura -o jsonpath='{.status.readyReplicas}'); \
		ready=$${ready:-0}; \
		if [ -z "$$total" ] || [ "$$ready" != "$$total" ]; then \
			echo "Error: evtura StatefulSet has $$ready/$${total:-0} pods Ready - refusing to roll out a change onto an already-unhealthy deployment."; \
			echo "Kubernetes won't advance a rolling update past unhealthy pods, so this would silently get stuck: the new revision would sit in the Secret/StatefulSet spec but never actually reach a pod."; \
			echo ""; \
			echo "Find out why first: kubectl -n $(NAMESPACE) get pods -l app=evtura ; kubectl -n $(NAMESPACE) logs <pod>"; \
			echo "Once you know why (e.g. a config value like DB_PASSWORD got dropped on an earlier deploy - see the 'config' target comment above - or the admin user has no valid API key left, which the new bootstrap key of a deploy fixes), either fix it and re-run with FORCE=yes (e.g. the same command plus FORCE=yes), or force the existing pods to restart from the *current* StatefulSet spec with e.g.: kubectl -n $(NAMESPACE) delete pod evtura-0"; \
			echo "Delete the LOWEST unhealthy ordinal first, not the highest: OrderedReady pod *creation* is ascending (0, then 1, then 2) even though update *replacement* is descending, so a broken evtura-0 blocks 1 and 2 from ever being recreated, no matter which one you delete."; \
			exit 1; \
		fi; \
	fi

# ---------------------------------------------------------------------------
# Certs
# ---------------------------------------------------------------------------

# Silent when the TLS material is already there, since deploy and undeploy
# both run this every time; it only speaks up when it generates something.
# `make regen-certs` forces new ones.
certs:
	@if [ ! -f "$(EVTURA_CERT_DIR)/api-ca.crt" ]; then \
		bash scripts/generate-evtura-certs.sh $(EVTURA_CERT_DIR); \
	fi
	@if [ ! -f "$(DB_CERT_DIR)/db-ca.crt" ]; then \
		bash scripts/generate-db-certs.sh $(DB_CERT_DIR); \
	fi

regen-certs:
	rm -f $(EVTURA_CERT_DIR)/*.crt $(EVTURA_CERT_DIR)/*.key $(EVTURA_CERT_DIR)/*.srl
	bash scripts/generate-evtura-certs.sh $(EVTURA_CERT_DIR)
	rm -f $(DB_CERT_DIR)/*.crt $(DB_CERT_DIR)/*.key $(DB_CERT_DIR)/*.srl
	bash scripts/generate-db-certs.sh $(DB_CERT_DIR)

# ---------------------------------------------------------------------------
# build/: the kustomize Component that is the only way locally generated
# material reaches the manifests. base/kustomization.yaml lists it under
# `components:`. Everything in it is generated - the whole Component lives
# outside base/ because kustomize only lets a kustomization read files at or
# below its own directory, so its generators/patches have to sit above their
# input files:
#   - kustomization.yaml, the Component itself (written here)
#   - certs/evtura/, certs/db/: TLS material (written by `certs`), consumed
#     by its evtura-tls/db-tls secretGenerators
# and, under settings/, written here from the settings (evtura.env and the
# defaults above):
#   - evtura.env/evtura-secret.env/db.env/db-secret.env, consumed by its
#     configMapGenerator/secretGenerator
#   - evtura-image.yaml, a patch setting EVTURA_IMAGE/EVTURA_IMAGE_PULL_POLICY
#   - service-ports.yaml, a patch adding ENVOY_PORT_START..END to
#     ext-evtura-envoy and OTEL_PORT_START..END to ext-evtura-otel (a Service
#     can't take a port range, so each port is its own entry, targetPort ==
#     port - no containerPort declaration needed on the pod for a numeric
#     targetPort)
# Regenerated from the settings on every call. Values in evtura.env persist
# across calls; a value passed on the command line applies to that one call
# only, so put anything you've overridden in evtura.env rather than passing it
# each time. One that particularly bites if it changes:
#   - DB_PASSWORD, once Postgres has already initialized with it - Postgres
#     only sets the password at first initdb, so this file changing doesn't
#     change Postgres's actual password; you're just telling evtura to
#     authenticate with the wrong one.
# ---------------------------------------------------------------------------

EVTURA_RESERVED_PORTS := 20250 26260 26261

# $(call check-port-range,<label>,<start>,<end>)
define check-port-range
	@start='$(2)'; end='$(3)'; \
	for p in "$$start" "$$end"; do \
		case "$$p" in ''|*[!0-9]*) echo "Error: $(1) port range bound '$$p' is not a number."; exit 1;; esac; \
		if [ "$$p" -lt 1 ] || [ "$$p" -gt 65535 ]; then echo "Error: $(1) port $$p is outside 1-65535."; exit 1; fi; \
	done; \
	if [ "$$start" -gt "$$end" ]; then echo "Error: $(1) port range start $$start is greater than end $$end."; exit 1; fi; \
	for r in $(EVTURA_RESERVED_PORTS); do \
		if [ "$$r" -ge "$$start" ] && [ "$$r" -le "$$end" ]; then echo "Error: $(1) port range $$start-$$end includes $$r, which evtura itself already uses."; exit 1; fi; \
	done
endef

# $(call service-ports-patch,<service name>,<port name prefix>,<start>,<end>)
define service-ports-patch
	echo "apiVersion: v1"; \
	echo "kind: Service"; \
	echo "metadata:"; \
	echo "  name: $(1)"; \
	echo "spec:"; \
	echo "  ports:"; \
	for p in $$(seq $(3) $(4)); do \
		echo "  - name: $(2)-$$p"; \
		echo "    port: $$p"; \
		echo "    targetPort: $$p"; \
		echo "    protocol: TCP"; \
	done
endef

# Creates $(KEYS_DIR)/ (mode 0700) and moves key files there from the repo
# root, where they used to live. Says what it moved, silent otherwise. Every
# target that reads or writes a key file runs it first.
keys-dir:
	@bash scripts/keys-dir.sh $(KEYS_DIR)

# A new bootstrap admin key for this deploy, in $(BOOTSTRAP_KEY_FILE). evtura
# only adds a bootstrap key it hasn't seen before, and then for 24 hours, so a
# key from an earlier deploy may no longer open anything; a new one each time
# is always usable once the pods have started with it. `config` puts whatever
# this file holds in the Secret, so only `deploy` runs this: undeploy and a
# bare `make config` keep the key the pods already have. A new key changes the
# Secret's name, so every deploy is a rolling restart of evtura.
bootstrap-key: keys-dir
	@umask 077; key="$$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"; \
	[ "$${#key}" -eq 64 ] || { echo "Error: could not generate a bootstrap key from /dev/urandom."; exit 1; }; \
	printf '%s\n' "$$key" > $(BOOTSTRAP_KEY_FILE).tmp && mv $(BOOTSTRAP_KEY_FILE).tmp $(BOOTSTRAP_KEY_FILE)

# Values reach the recipe through its environment and are written with
# printf, never pasted into the shell code, so a password can hold quotes, $,
# backticks or anything else printable. ACTIVATION_CODE is exported only for
# the check at the end that it never lands in a generated file.
config: export DB_HOST := $(DB_HOST)
config: export DB_PORT := $(DB_PORT)
config: export DB_USER := $(DB_USER)
config: export DB_PASSWORD := $(DB_PASSWORD)
config: export DB_NAME := $(DB_NAME)
config: export DB_SSL_MODE := $(DB_SSL_MODE)
config: export DB_SERVER_SSL_MODE := $(DB_SERVER_SSL_MODE)
config: export PORTAL_V := $(PORTAL_V)
config: export PORTAL_M := $(PORTAL_M)
config: export ACTIVATION_CODE := $(ACTIVATION_CODE)
config: export GRAFANA_ADMIN_PASSWORD := $(GRAFANA_ADMIN_PASSWORD)
config: keys-dir
	@case '$(GRAFANA_ANONYMOUS_ROLE)' in Editor|Viewer) ;; *) echo "Error: GRAFANA_ANONYMOUS_ROLE must be Editor or Viewer, not '$(GRAFANA_ANONYMOUS_ROLE)'."; exit 1;; esac
	$(call check-port-range,Envoy,$(ENVOY_PORT_START),$(ENVOY_PORT_END))
	$(call check-port-range,Otel,$(OTEL_PORT_START),$(OTEL_PORT_END))
	@if [ '$(ENVOY_PORT_END)' -ge '$(OTEL_PORT_START)' ] && [ '$(OTEL_PORT_END)' -ge '$(ENVOY_PORT_START)' ]; then \
		echo "Error: Envoy port range $(ENVOY_PORT_START)-$(ENVOY_PORT_END) overlaps Otel port range $(OTEL_PORT_START)-$(OTEL_PORT_END)."; \
		exit 1; \
	fi
	@mkdir -p $(SETTINGS_DIR)
	@{ \
		echo "# Generated by 'make config' - do not edit, change your settings in $(ENV_FILE) instead."; \
		echo "apiVersion: kustomize.config.k8s.io/v1alpha1"; \
		echo "kind: Component"; \
		echo "configMapGenerator:"; \
		echo "- name: evtura-env"; \
		echo "  envs:"; \
		echo "  - settings/evtura.env"; \
		echo "- name: db-env"; \
		echo "  envs:"; \
		echo "  - settings/db.env"; \
		echo "secretGenerator:"; \
		echo "- name: evtura-secret-env"; \
		echo "  envs:"; \
		echo "  - settings/evtura-secret.env"; \
		echo "  type: Opaque"; \
		echo "- name: db-secret-env"; \
		echo "  envs:"; \
		echo "  - settings/db-secret.env"; \
		echo "  type: Opaque"; \
		echo "- name: evtura-tls"; \
		echo "  files:"; \
		for f in api-server.crt api-server.key api-ca.crt cluster-ca.crt cluster-client.crt cluster-client.key; do \
			echo "  - certs/evtura/$$f"; \
		done; \
		echo "  type: Opaque"; \
		echo "- name: db-tls"; \
		echo "  files:"; \
		for f in db-ca.crt db-ca.key db-client.crt db-client.key db-server.crt db-server.key; do \
			echo "  - certs/db/$$f"; \
		done; \
		echo "  type: Opaque"; \
		echo "patches:"; \
		echo "- path: settings/evtura-image.yaml"; \
		echo "- path: settings/service-ports.yaml"; \
	} > $(BUILD_DIR)/kustomization.yaml
	@umask 077; for v in DB_HOST DB_PORT DB_USER DB_PASSWORD DB_NAME DB_SSL_MODE DB_SERVER_SSL_MODE PORTAL_V PORTAL_M; do \
		case "$${!v}" in *[[:cntrl:]]*) echo "Error: $$v contains a control character (newline, tab, ...), which an env file can't hold."; exit 1;; esac; \
	done; \
	{ \
		printf 'ENVOY_SERVER_EXPOSED_PORT_RANGES=%s-%s\n' '$(ENVOY_PORT_START)' '$(ENVOY_PORT_END)'; \
	} > $(SETTINGS_DIR)/evtura.env && \
	{ \
		printf 'DB_HOST=%s\n' "$$DB_HOST"; \
		printf 'DB_USER=%s\n' "$$DB_USER"; \
		printf 'DB_PASSWORD=%s\n' "$$DB_PASSWORD"; \
		printf 'DB_NAME=%s\n' "$$DB_NAME"; \
		printf 'DB_SSL_MODE=%s\n' "$$DB_SSL_MODE"; \
		if [ -s $(BOOTSTRAP_KEY_FILE) ]; then printf 'ADMIN_BOOTSTRAP_API_KEY=%s\n' "$$(tr -d '[:space:]' < $(BOOTSTRAP_KEY_FILE))"; fi; \
		if [ -n "$$PORTAL_V" ]; then printf 'PORTAL_V=%s\n' "$$PORTAL_V"; fi; \
		if [ -n "$$PORTAL_M" ]; then printf 'PORTAL_M=%s\n' "$$PORTAL_M"; fi; \
	} > $(SETTINGS_DIR)/evtura-secret.env && \
	{ \
		printf 'DB_HOST=%s\n' "$$DB_HOST"; \
		printf 'DB_PORT=%s\n' "$$DB_PORT"; \
		printf 'DB_NAME=%s\n' "$$DB_NAME"; \
	} > $(SETTINGS_DIR)/db.env && \
	{ \
		printf 'DB_USER=%s\n' "$$DB_USER"; \
		printf 'DB_PASSWORD=%s\n' "$$DB_PASSWORD"; \
		printf 'DB_SERVER_SSL_MODE=%s\n' "$$DB_SERVER_SSL_MODE"; \
	} > $(SETTINGS_DIR)/db-secret.env && \
	chmod 600 $(SETTINGS_DIR)/evtura-secret.env $(SETTINGS_DIR)/db-secret.env
	@if [ $${#ACTIVATION_CODE} -ge 8 ] && grep -rqF -- "$$ACTIVATION_CODE" $(BUILD_DIR)/kustomization.yaml $(SETTINGS_DIR); then \
		echo "Error: ACTIVATION_CODE turned up in a generated file under $(BUILD_DIR)/. It must only ever be sent to the activation API; removing $(SETTINGS_DIR)."; \
		rm -rf $(SETTINGS_DIR); \
		exit 1; \
	fi
	@{ \
		echo "apiVersion: apps/v1"; \
		echo "kind: StatefulSet"; \
		echo "metadata:"; \
		echo "  name: evtura"; \
		echo "spec:"; \
		echo "  template:"; \
		echo "    spec:"; \
		echo "      containers:"; \
		echo "      - name: evtura"; \
		echo "        image: $(EVTURA_IMAGE)"; \
		echo "        imagePullPolicy: $(EVTURA_IMAGE_PULL_POLICY)"; \
	} > $(SETTINGS_DIR)/evtura-image.yaml
	@{ \
		$(call service-ports-patch,ext-evtura-envoy,envoy,$(ENVOY_PORT_START),$(ENVOY_PORT_END)); \
		echo "---"; \
		$(call service-ports-patch,ext-evtura-otel,otel,$(OTEL_PORT_START),$(OTEL_PORT_END)); \
	} > $(SETTINGS_DIR)/service-ports.yaml
	@# The demo overlay's generated settings: a second Component, which
	@# overlays/demo/observability includes. Written whatever OVERLAY_DIR is,
	@# so that the demo overlay always renders.
	@mkdir -p $(DEMO_BUILD_DIR)
	@{ \
		echo "# Generated by 'make config' - do not edit, change your settings in $(ENV_FILE) instead."; \
		echo "apiVersion: kustomize.config.k8s.io/v1alpha1"; \
		echo "kind: Component"; \
		echo "configMapGenerator:"; \
		echo "- name: grafana-env"; \
		echo "  envs:"; \
		echo "  - grafana.env"; \
		echo "secretGenerator:"; \
		echo "- name: grafana-admin"; \
		echo "  envs:"; \
		echo "  - grafana-secret.env"; \
		echo "  type: Opaque"; \
		for store in $(DEMO_STORES); do \
			echo "- name: prometheus-$$store-tls"; \
			echo "  files:"; \
			echo "  - ca.crt=prometheus-$$store/ca.crt"; \
			echo "  - tls.crt=prometheus-$$store/tls.crt"; \
			echo "  - tls.key=prometheus-$$store/tls.key"; \
			echo "  type: Opaque"; \
		done; \
	} > $(DEMO_BUILD_DIR)/kustomization.yaml
	@printf 'GF_AUTH_ANONYMOUS_ORG_ROLE=%s\n' '$(GRAFANA_ANONYMOUS_ROLE)' > $(DEMO_BUILD_DIR)/grafana.env
	@umask 077; case "$$GRAFANA_ADMIN_PASSWORD" in \
		'') echo "Error: GRAFANA_ADMIN_PASSWORD is empty."; exit 1;; \
		*[[:cntrl:]]*) echo "Error: GRAFANA_ADMIN_PASSWORD contains a control character (newline, tab, ...), which an env file can't hold."; exit 1;; \
	esac; \
	printf 'GF_SECURITY_ADMIN_PASSWORD=%s\n' "$$GRAFANA_ADMIN_PASSWORD" > $(DEMO_BUILD_DIR)/grafana-secret.env && \
	chmod 600 $(DEMO_BUILD_DIR)/grafana-secret.env
	@# The demo's TLS material (scripts/generate-demo-certs.sh):
	@# the demo CA and what it signs. Kustomize reads
	@# files only from inside a Component's directory, so each Secret's files
	@# are copied next to its kustomization.yaml.
	@bash scripts/generate-demo-certs.sh $(DEMO_CERT_DIR)
	@# Each metric store's sidecar: its server certificate, and the CA its one
	@# client (its workspace's exporter) is signed by. The old single store's
	@# front (remote-write/) is no longer used.
	@umask 077; rm -rf $(DEMO_BUILD_DIR)/remote-write && \
	for store in $(DEMO_STORES); do \
		mkdir -p $(DEMO_BUILD_DIR)/prometheus-$$store && \
		cp $(DEMO_CERT_DIR)/demo-ca.crt $(DEMO_BUILD_DIR)/prometheus-$$store/ca.crt && \
		cp $(DEMO_CERT_DIR)/prometheus-$$store.crt $(DEMO_BUILD_DIR)/prometheus-$$store/tls.crt && \
		cp $(DEMO_CERT_DIR)/prometheus-$$store.key $(DEMO_BUILD_DIR)/prometheus-$$store/tls.key || exit 1; \
	done
	@# The fleet's: demo-ca (the CA alone, which the traffic generator
	@# trusts), and demo-fleet-tls (the CA and the proxies' client certificate,
	@# for ADS and the receiver). The proxies' other certificates come from
	@# Evtura, with the configs that use them. overlays/demo/envoy-fleet
	@# includes it.
	@umask 077; mkdir -p $(DEMO_BUILD_DIR)/fleet && rm -f $(DEMO_BUILD_DIR)/fleet/admin.crt $(DEMO_BUILD_DIR)/fleet/admin.key && \
		cp $(DEMO_CERT_DIR)/demo-ca.crt $(DEMO_BUILD_DIR)/fleet/ca.crt && \
		cp $(DEMO_CERT_DIR)/fleet-client.crt $(DEMO_BUILD_DIR)/fleet/client.crt && \
		cp $(DEMO_CERT_DIR)/fleet-client.key $(DEMO_BUILD_DIR)/fleet/client.key
	@{ \
		echo "# Generated by 'make config' - do not edit."; \
		echo "apiVersion: kustomize.config.k8s.io/v1alpha1"; \
		echo "kind: Component"; \
		echo "secretGenerator:"; \
		echo "- name: demo-ca"; \
		echo "  files:"; \
		echo "  - ca.crt"; \
		echo "  type: Opaque"; \
		echo "- name: demo-fleet-tls"; \
		echo "  files:"; \
		echo "  - ca.crt"; \
		echo "  - client.crt"; \
		echo "  - client.key"; \
		echo "  type: Opaque"; \
	} > $(DEMO_BUILD_DIR)/fleet/kustomization.yaml

# ---------------------------------------------------------------------------
# Production and beta images are public: the cluster pulls EVTURA_IMAGE
# itself, kind's nodes included, and each node's containerd pulls only its
# own platform. Nothing is pulled or loaded on this machine.
#
# A login-protected image is loaded into a kind cluster for the nodes'
# platform only, from a saved archive: `kind load docker-image` imports every
# platform, and Docker's containerd image store holds only this machine's.
# ---------------------------------------------------------------------------

kind/load-image:
	@[ "$(BUILD_CHANNEL)" = dev ] || exit 0; \
	if [ -z "$(KIND_CLUSTER_NAME)" ]; then \
		echo "Error: BUILD_CHANNEL=$(BUILD_CHANNEL) deploys only to a kind cluster, and the current kubectl context isn't one (expected 'kind-<name>'). Set KIND_CLUSTER_NAME=<name> if detection guessed wrong."; exit 1; \
	fi; \
	bash scripts/check-tools.sh --require kind docker || exit 1; \
	if command -v gh > /dev/null 2>&1; then \
		fix="run once: gh auth refresh -h github.com -s read:packages"; \
		user="$$(gh api user --jq .login 2> /dev/null)" && gh auth token 2> /dev/null | docker login ghcr.io -u "$$user" --password-stdin > /dev/null \
			|| { echo "Error: could not log Docker in to ghcr.io from the GitHub CLI; $$fix"; exit 1; }; \
	else \
		fix="log Docker in: docker login ghcr.io, with a GitHub token that has read:packages"; \
	fi; \
	case "$$(docker exec $(KIND_CLUSTER_NAME)-control-plane uname -m)" in \
		x86_64) arch=amd64;; \
		aarch64|arm64) arch=arm64;; \
		*) echo "Error: could not tell the platform of kind cluster $(KIND_CLUSTER_NAME)'s nodes."; exit 1;; \
	esac; \
	docker pull --platform linux/$$arch $(EVTURA_IMAGE) || { echo "Error: docker pull failed for $(EVTURA_IMAGE); if access was denied, $$fix"; exit 1; }; \
	archive="$$(mktemp)" && trap 'rm -f "$$archive"' EXIT && \
	docker save --platform linux/$$arch -o "$$archive" $(EVTURA_IMAGE) && \
	kind load image-archive "$$archive" --name $(KIND_CLUSTER_NAME)

# ---------------------------------------------------------------------------
# Deploy / undeploy
# ---------------------------------------------------------------------------

# The new bootstrap key makes every apply a rolling restart, and a pod that's
# replaced while it answers drops the call: a created API key would exist but
# its reply, the only place the key appears, would be lost. So this waits for
# the restart to finish before calling the API. With no readiness probes that
# only means the new pods are running, well before they answer, so
# activate/after-deploy still does its own waiting. It's a sub-make
# so that deploy's prerequisites don't inherit the exports below.
#
# With the demo overlay, the same apply also creates the demo's namespaces and
# workloads, and demo/wait then checks they came up. A demo workload that
# doesn't come up fails the deploy, but says that Evtura itself is deployed.
#
# The namespaces and the Services that pin a node port (the ports kind
# publishes: the API, Postgres, Grafana, Envoy's) are applied first. The other
# LoadBalancer Services (ext-evtura-envoy, ext-evtura-otel: 20 ports) get
# theirs picked at random, and in one apply they're created before
# ext-postgres, so now and then one took 30432 first and ext-postgres was
# refused ("provided port is already allocated").
PINNED_FIRST := /(^|\n)kind: Namespace(\n|$$)/ || (/(^|\n)kind: Service(\n|$$)/ && /nodePort: [0-9]/) {if (n++) printf "---\n"; printf "%s\n", $$0}
deploy: check-tools/quiet check-kubeconfig kind/check-ports certs bootstrap-key config kind/load-image
	kubectl kustomize $(OVERLAY_DIR) | awk -v RS='\n---\n' '$(PINNED_FIRST)' | kubectl apply -f -
	kubectl kustomize $(OVERLAY_DIR) | kubectl apply -f -
	$(KUBECTL_NS) rollout status statefulset/evtura --timeout=300s
	@$(MAKE) --no-print-directory activate/after-deploy
	@if [ '$(DEMO)' = yes ]; then \
		fail() { echo ""; echo "Evtura: deployed and activated. Demo: FAILED at $$1 (see above)."; echo "Fix the cause, then resume with:  $$2"; exit 1; }; \
		$(MAKE) --no-print-directory demo/wait || fail demo/wait "make demo/apply demo/wait demo/configure demo/verify"; \
		if [ '$(DEMO_CONFIGURE)' = true ]; then \
			echo ""; echo "Configuring Evtura for the demo..."; \
			$(MAKE) --no-print-directory demo/configure || fail demo/configure "make demo/configure demo/verify"; \
			echo ""; \
			$(MAKE) --no-print-directory demo/verify || { echo ""; echo "Warning: the demo is deployed and configured, but a check above failed. make demo/verify runs the checks again."; }; \
		else \
			echo "DEMO_CONFIGURE=$(DEMO_CONFIGURE): Evtura isn't configured for the demo. make demo/configure does it."; \
		fi; \
		echo ""; \
		$(MAKE) --no-print-directory demo/urls; \
		$(MAKE) --no-print-directory demo/ai/offer; \
	fi

# Submits ACTIVATION_CODE through ext-evtura-api: first activation, changing
# the code, or resuming after a stop. No kubectl and nothing is re-applied.
#
# Then, once the Deployment is active, makes sure $(API_KEY_FILE) holds a
# long-lived admin API key (see the key files above), and sets up the sample
# users and the Evtura toolkit's profiles file (see SAMPLE_USERS above);
# `deploy` does the same through activate/after-deploy.
#
# The script gets the code from its environment and reads the keys from the
# two key files. A $(ACTIVATION_CODE) in a recipe would be expanded into the
# text make hands to `bash -c`, which any process listing shows, so don't
# write one.
activate: export ACTIVATION_CODE := $(ACTIVATION_CODE)
activate: export DEPLOYMENT_NAME := $(DEPLOYMENT_NAME)
activate: check-tools/quiet kind/check-ports keys-dir
	@bash scripts/activate-evtura.sh activate $(EVTURA_API_URL) $(EVTURA_CERT_DIR)/api-ca.crt $(ACTIVATE_TIMEOUT)
	@bash scripts/sample-users.sh $(EVTURA_API_URL) $(EVTURA_CERT_DIR)/api-ca.crt

# With a code, the same call as `activate`, except that a Deployment that's
# already active only gets a warning if it fails: portal codes expire within
# 24 hours, so a stale one on a redeploy mustn't fail the redeploy. With no
# code, it fails if the Deployment is waiting for activation, saying to add
# ACTIVATION_CODE to the settings file and run `make activate`; on a
# Deployment that's already active it says nothing.
activate/after-deploy: export ACTIVATION_CODE := $(ACTIVATION_CODE)
activate/after-deploy: export DEPLOYMENT_NAME := $(DEPLOYMENT_NAME)
activate/after-deploy: keys-dir
	@bash scripts/activate-evtura.sh $(if $(ACTIVATION_CODE),deploy,hint) $(EVTURA_API_URL) $(EVTURA_CERT_DIR)/api-ca.crt $(ACTIVATE_TIMEOUT)
	@bash scripts/sample-users.sh $(EVTURA_API_URL) $(EVTURA_CERT_DIR)/api-ca.crt

# Re-applies the deployment with whatever variable values you pass, and
# waits for the change to actually take effect. Use this to change
# something on an already-running deployment, e.g.
# DB_HOST/DB_NAME/DB_SSL_MODE, etc. Changing the activation code or
# DEPLOYMENT_NAME doesn't need this: `make activate` does it with no rollout.
#
# No special forcing is needed here (unlike `upgrade`, which has to force a
# rollout when EVTURA_IMAGE's tag is unchanged): `config` (a `deploy`
# prerequisite) regenerates evtura.env/evtura-secret.env/db.env/db-secret.env
# from the variables above on every call, and kustomize's
# configMapGenerator/secretGenerator append a content hash to each
# generated resource's name - so changing any value in them changes that
# resource's name too, which kustomize's built-in name-reference rewriting
# then propagates into the StatefulSet/Deployment's secretKeyRef/
# configMapKeyRef fields. That's a genuine manifest text diff, which
# `kubectl apply` alone already turns into a rolling update (verified: a
# changed bootstrap key renders a new evtura-secret-env-<hash> name and
# the StatefulSet's secretKeyRef.name updates to match) - `redeploy` just
# waits for that rollout to actually finish, instead of returning as soon
# as `deploy`'s `kubectl apply` is merely accepted.
#
# Two things this does NOT do: it does not delete the *previous*
# hash-suffixed Secret/ConfigMap (kubectl apply has no built-in prune here)
# - it's orphaned but harmless; clean it up yourself with `kubectl get
# secrets,configmaps -n evtura` if it bothers you. And it can't actually change
# Postgres's existing password via DB_PASSWORD - Postgres only sets that at
# first initdb (see the `config` comment above) - this only takes effect
# for evtura-side values like DB_HOST.
#
# IMPORTANT: `config` regenerates every env file from the settings as
# resolved for THIS invocation - evtura.env, then this call's command line and
# environment. A value you passed on the command line last time and don't pass
# now (most importantly DB_PASSWORD, once Postgres has initialized with it)
# silently reverts to evtura.env's value or the default. Keep such values in
# evtura.env to avoid that. `check-evtura-healthy` below guards
# the *start* of this target (refuses to pile a new rollout onto pods that
# are already unhealthy from a previous mistake like this) but can't catch
# THIS call's own omission before it happens.
redeploy: check-evtura-healthy deploy
	$(KUBECTL_NS) rollout status statefulset/evtura --timeout=300s

# Rolling upgrade: reuses `deploy` (apply the manifest) and then makes sure a
# rollout actually happens.
#
# If EVTURA_IMAGE's tag changed (e.g. IMAGE_TAG=v1.2.3), `deploy`'s
# `kubectl apply` above already rendered a different `image:` string than
# what's live, which on its own triggers the StatefulSet's built-in
# RollingUpdate - nothing more to do here but wait for it.
#
# If EVTURA_IMAGE still ends in :latest, the rendered `image:` string is
# unchanged even though the registry may have a newer digest under that same
# tag. `deploy`'s new bootstrap key already rolls the pods, but `kubectl
# rollout restart` makes sure of it: it patches a restartedAt annotation onto
# the pod template, which bumps the controller revision and drives the same
# rolling-update machinery, so pods get recreated and, with the
# imagePullPolicy: Always that :latest gets by default, pull the tag's
# current build.
#
# Either way, `kubectl rollout status` blocks until the rollout genuinely
# finishes (not just until it's issued), so `make upgrade` only returns
# once the new pods are actually Ready. `check-evtura-healthy` runs first,
# for the same reason it does on `redeploy`: pushing a new revision onto a
# StatefulSet that's already unhealthy just gets silently stuck instead of
# ever reaching a pod.
upgrade: check-evtura-healthy deploy
	@case "$(EVTURA_IMAGE)" in \
		*:latest) \
			echo "EVTURA_IMAGE ends in :latest - forcing a rolling restart so pods pick up the current build of the tag..."; \
			$(KUBECTL_NS) rollout restart statefulset/evtura; \
			;; \
		*) \
			echo "EVTURA_IMAGE is $(EVTURA_IMAGE) - StatefulSet's built-in rolling update already picked up the change."; \
			;; \
	esac
	$(KUBECTL_NS) rollout status statefulset/evtura --timeout=300s

# Removes the deployment. The data is kept unless the user says otherwise:
# db-pvc (the Postgres data) and evtura's per-pod data volumes
# (evtura-data-evtura-N, from the StatefulSet's volumeClaimTemplates) survive,
# and so does the namespace, since deleting it would delete everything still
# in it. The next `make deploy` then comes back with the same users, objects
# and activation. Keeping both kinds of volume together matters: a member's
# Raft state is only meaningful with the database it was created against.
#
# Removing the data as well deletes the PersistentVolumeClaims and the
# namespace. That permanently destroys the database and every member's Raft
# state, and the activation with them.
#
# It shows what's there and asks two questions:
#   1. Remove all data? y removes it, n keeps it. You're undeploying, so the
#      destructive answer is the yes, and the next question checks it.
#   2. Proceed? Spells out exactly what is about to happen for the answer to
#      the first question, and only goes ahead on a yes. n stops with nothing
#      removed.
# Like every question here (ASK below), there's no default: Enter or any
# answer but y or n asks again.
# REMOVE_DATA=yes or REMOVE_DATA=no answers the first ahead of time, and
# CONFIRM=yes the second. With no terminal to ask on, an unanswered first
# question keeps the data, and an unanswered second one stops: nothing is ever
# removed without a yes from a person or an explicit CONFIRM=yes.
#
# The answer is carried from the question to the last step in
# $(BUILD_DIR)/undeploy.skip, which is emptied once it's read. The question
# and the sub-make are separate recipe lines on purpose: make runs any line
# that mentions the sub-make even under `make -n`, so a single block would ask
# and delete on a dry run.
#
# evtura is scaled to zero before the StatefulSet is deleted: deleting a
# StatefulSet terminates all its pods at once, so the members would leave
# the cluster concurrently and some removals could fail for lack of a
# majority, leaving stale member rows behind. Scaling down first removes
# them one at a time (highest ordinal first), so the next deploy starts a
# fresh cluster.
#
# Deleting evtura first matters: kustomize's fixed kind-priority sort
# always renders the postgres Deployment before the evtura StatefulSet
# (independent of file order), so a single `kubectl delete -f -` over the
# whole manifest issues postgres's deletion around the same time as
# evtura's. A Terminating pod is pulled from Service endpoints almost
# immediately - well before its container actually stops - so postgres
# could stop being reachable via its ClusterIP Service seconds into
# teardown, while evtura's graceful shutdown (which needs to write
# cluster-member-removal SQL to that same postgres) can still be running
# for up to terminationGracePeriodSeconds. Deleting evtura on its own
# first, and waiting for it to fully finish, keeps postgres (and every
# other dependency) up for the whole time evtura needs it.
#
# --cascade=foreground is required, not just --wait (the default): a plain
# `kubectl delete statefulset/evtura` only waits for the StatefulSet object
# itself to be removed, which happens near-instantly - its Pods then get
# cleaned up asynchronously by the garbage collector afterwards, on their
# own terminationGracePeriodSeconds, with kubectl having already returned.
# That silently defeats the entire point of deleting evtura first. Foreground
# cascade instead keeps the StatefulSet around (via a finalizer) until its
# Pods have actually finished terminating, so this line only returns once
# evtura's shutdown is genuinely done.
#
# What gets deleted is the rendered manifest (kustomize output), split on the
# "---" document separator kustomize emits between resources; a document is
# left out if its own "kind:" line is StatefulSet (already deleted) or, when
# the data is kept, PersistentVolumeClaim or Namespace. So this stays accurate
# whatever order the resources come in.
undeploy: check-kubeconfig certs config
	@remove='$(REMOVE_DATA)'; confirm='$(CONFIRM)'; \
	: > $(BUILD_DIR)/undeploy.skip; \
	case "$$remove" in ''|yes|no) ;; *) echo "Error: REMOVE_DATA must be yes or no, not '$$remove'."; exit 1;; esac; \
	case "$$confirm" in ''|yes) ;; *) echo "Error: CONFIRM must be yes or left unset, not '$$confirm'."; exit 1;; esac; \
	echo ""; \
	echo "make undeploy removes the Evtura deployment from this cluster."; \
	echo ""; \
	echo "  Context:    $$(kubectl config current-context)"; \
	if kubectl get namespace $(NAMESPACE) >/dev/null 2>&1; then \
		echo "  Namespace:  $(NAMESPACE)"; \
	else \
		echo "  Namespace:  $(NAMESPACE) (not found - nothing seems to be deployed)"; \
	fi; \
	echo ""; \
	if [ -z "$$remove" ]; then \
		if [ -t 0 ]; then \
			echo "y wipes all data, and Evtura then needs reactivating with a new activation code."; \
			if $(ASK) "Remove all data? [y/N] "; then remove=yes; else remove=no; fi; \
		else \
			remove=no; \
			echo "There's no terminal to ask on, so the data is kept. REMOVE_DATA=yes removes it."; \
		fi; \
	fi; \
	echo ""; \
	if [ "$$remove" = yes ]; then \
		echo "About to UNDEPLOY AND REMOVE ALL DATA:"; \
		echo "  - The deployment, its volumes and the $(NAMESPACE) namespace are deleted."; \
		echo "  - The database and every member's Raft state are lost. This can't be undone."; \
		echo "  - Every user, API key and object you created in Evtura goes with them."; \
		if [ '$(DEMO)' = yes ]; then \
			echo "  - The demo's namespaces go too: all metric history, and any Grafana"; \
			echo "    dashboard edits you haven't exported."; \
		fi; \
		echo "  - REACTIVATION NEEDED: the next deploy serves nothing until it's activated"; \
		echo "    again, with a new activation code from the Evtura portal"; \
		echo "    (ACTIVATION_CODE in $(ENV_FILE))."; \
	else \
		echo "About to UNDEPLOY AND KEEP THE DATA:"; \
		echo "  - The deployment is removed. Evtura stops answering."; \
		echo "  - The volumes and the $(NAMESPACE) namespace stay."; \
		if [ '$(DEMO)' = yes ]; then \
			echo "  - So do the demo's namespaces and volumes: metric history and Grafana"; \
			echo "    dashboard edits come back with the next make deploy."; \
		fi; \
		echo "  - The next make deploy comes back with the same users, objects and"; \
		echo "    activation. No new activation code is needed."; \
	fi; \
	echo ""; \
	if [ -z "$$confirm" ]; then \
		if [ -t 0 ]; then \
			$(ASK) "Proceed? [y/N] " && confirm=yes; \
		else \
			echo "There's no terminal to confirm on. Pass CONFIRM=yes to go ahead."; \
		fi; \
	fi; \
	if [ "$$confirm" != yes ]; then \
		echo "Stopped. Nothing was removed."; \
		exit 1; \
	fi; \
	if [ "$$remove" = yes ]; then \
		echo 'StatefulSet' > $(BUILD_DIR)/undeploy.skip; \
	else \
		echo 'StatefulSet|PersistentVolumeClaim|Namespace' > $(BUILD_DIR)/undeploy.skip; \
	fi
	@if [ '$(DEMO)' = yes ]; then \
		echo "Removing the demo's Envoy fleet first, so the proxies aren't left reconnecting to an Evtura that's going away..."; \
		kubectl -n $(FLEET_NAMESPACE) delete statefulset,deployment --all --ignore-not-found --wait=true --timeout=90s; \
	fi
	@echo "Removing evtura first and waiting for it to shut down gracefully before touching its dependencies..."
	$(MAKE) --no-print-directory evtura-scale-to-zero CONFIRM=yes
	$(KUBECTL_NS) delete statefulset/evtura --ignore-not-found --timeout=90s --cascade=foreground
	@skip="$$(cat $(BUILD_DIR)/undeploy.skip 2>/dev/null)"; : > $(BUILD_DIR)/undeploy.skip; \
	[ -n "$$skip" ] || { echo "Error: lost track of whether to keep the data; nothing more was removed."; exit 1; }; \
	kubectl kustomize $(OVERLAY_DIR) | \
		awk -v RS='\n---\n' -v skip="(^|\n)kind: *($$skip)(\n|$$)" 'BEGIN{first=1} $$0 !~ skip {if(!first) printf "---\n"; printf "%s\n", $$0; first=0}' | \
		kubectl delete -f - --ignore-not-found

# Scales evtura to zero and waits for its pods to go, so the members leave
# the cluster one at a time (see `undeploy`). A missing StatefulSet is fine.
# Run on its own, it asks first (CONFIRM=yes answers ahead); undeploy, which
# has already asked, passes CONFIRM=yes.
.PHONY: evtura-scale-to-zero
evtura-scale-to-zero: check-kubeconfig
	$(call demo-confirm,y stops Evtura: it scales to zero and stops answering until the next make deploy. No data is lost.)
	@if $(KUBECTL_NS) get statefulset/evtura >/dev/null 2>&1; then \
		$(KUBECTL_NS) scale statefulset/evtura --replicas=0 || exit 1; \
		echo "Waiting for Evtura's pods to stop, one at a time (up to 300s)..."; \
		for i in $$(seq 1 150); do \
			pods="$$($(KUBECTL_NS) get pods -l app=evtura -o name 2>/dev/null)"; \
			[ -z "$$pods" ] && exit 0; \
			[ $$((i % 8)) -eq 0 ] && echo "        still stopping: $$(echo $$pods | sed 's|pod/||g') ($$((i * 2))s so far)"; \
			sleep 2; \
		done; \
		echo "Error: evtura pods did not terminate within 300s."; exit 1; \
	fi

# ---------------------------------------------------------------------------
# Demo (overlays/demo). See https://evtura.ai/docs/getting-started/demo for what it
# sets up and how to use it.
#
# Each step can be run on its own and run again: a failure says which step
# failed, and running that step again picks up from there. `deploy` runs them
# in order when OVERLAY_DIR is the demo overlay: demo/wait, demo/configure,
# demo/verify.
# ---------------------------------------------------------------------------

comma := ,

# The demo's parts, each a kustomization under $(DEMO_OVERLAY)/ that sets its
# own namespace.
DEMO_PARTS := observability envoy-fleet

# The demo's backends and how many pods each starts with ("<name>:<pods>"),
# one per Envoy cluster: web-frontend (IT Web), sales-api and sales-web
# (Sales), support-api (Support). demo/reset-scenarios puts these back.
DEMO_BACKENDS := web-frontend:2 sales-api:2 sales-web:2 support-api:1
DEMO_BACKEND_NAMES := $(foreach b,$(DEMO_BACKENDS),$(firstword $(subst :, ,$(b))))

# "<namespace>/<kind>/<name>" for every workload demo/wait waits on. The Envoy
# fleet isn't here: it can only be ready once demo/configure has published its
# config, so demo/verify waits for it.
DEMO_WORKLOADS := $(foreach s,$(DEMO_STORES),$(OBS_NAMESPACE)/deployment/prometheus-$(s)) $(OBS_NAMESPACE)/deployment/grafana \
                  $(foreach b,$(DEMO_BACKEND_NAMES),$(FLEET_NAMESPACE)/deployment/$(b)) \
                  $(FLEET_NAMESPACE)/deployment/traffic-gen

DEMO_DASHBOARDS_DIR := $(DEMO_OVERLAY)/observability/dashboards
GRAFANA_URL         := http://localhost:$(GRAFANA_HOST_PORT)

# scripts/demo.sh does the Evtura side, through Evtura's API only: it sends
# the bodies in $(DEMO_OVERLAY)/evtura/*.json in order (configure), deletes
# them (reset), injects faults (fault), and checks everything (verify).
# Settings reach it through the environment.
DEMO_SH  := bash scripts/demo.sh
DEMO_ENV := EVTURA_API_URL='$(EVTURA_API_URL)' EVTURA_CA='$(EVTURA_CERT_DIR)/api-ca.crt' API_KEY_FILE='$(API_KEY_FILE)' \
            DEMO_EVTURA_DIR='$(DEMO_OVERLAY)/evtura' DEMO_STATE_DIR='$(DEMO_BUILD_DIR)' \
            GRAFANA_URL='$(GRAFANA_URL)' \
            DEMO_ENVOY_HOST_PORT='$(DEMO_ENVOY_HOST_PORT)' DEMO_ENVOY_TLS_HOST_PORT='$(DEMO_ENVOY_TLS_HOST_PORT)' \
            DEMO_CA='$(DEMO_CERT_DIR)/demo-ca.crt' DEMO_PUBLISH_TIMEOUT='$(DEMO_PUBLISH_TIMEOUT)'
# $(call demo-annotate,<text>): marks the moment on every demo dashboard.
# Never fails: no Grafana just means no mark.
demo-annotate = $(DEMO_ENV) $(DEMO_SH) annotate "$(1)" || true

# $(ASK) "<question> [y/N] ": asks until the answer is y or n (no default;
# scripts/lib-prompt.sh), and succeeds on y. Every question in this Makefile
# goes through it, worded so that y is the natural next step. CONFIRM is
# cleared for it: the recipes decide themselves what CONFIRM=yes answers.
ASK := CONFIRM= bash scripts/lib-prompt.sh ask

# $(call demo-confirm,<what happens>): asks before something that removes data,
# unless CONFIRM=yes. With no terminal and no CONFIRM=yes, stops.
define demo-confirm
	@echo $(call shq,$(1))
	@confirm='$(CONFIRM)'; \
	if [ "$$confirm" != yes ]; then \
		if [ -t 0 ]; then $(ASK) "Proceed? [y/N] " && confirm=yes; \
		else echo "There's no terminal to confirm on. Pass CONFIRM=yes to go ahead."; fi; \
	fi; \
	[ "$$confirm" = yes ] || { echo "Stopped. Nothing was changed."; exit 1; }
endef

check-demo:
	@if [ '$(DEMO)' != yes ]; then \
		echo "Error: OVERLAY_DIR is $(OVERLAY_DIR), not $(DEMO_OVERLAY), so the demo isn't in use."; \
		echo "Set OVERLAY_DIR=$(DEMO_OVERLAY) in $(ENV_FILE) before make kind/create (the demo's ports are fixed"; \
		echo "when the kind cluster is created), then make deploy. See https://evtura.ai/docs/getting-started/demo"; \
		exit 1; \
	fi

check-demo-tools:
	@bash scripts/check-tools.sh --require jq

# Applies only the demo's parts, not Evtura. `deploy` applies them too, as
# part of the whole overlay.
demo/apply: check-demo check-kubeconfig kind/check-ports config
	@for part in $(DEMO_PARTS); do \
		echo "Applying the demo's $$part..."; \
		kubectl kustomize $(DEMO_OVERLAY)/$$part | kubectl apply -f - || exit 1; \
	done
	@# Earlier versions of the demo had one shared Prometheus. Its workloads go;
	@# its volume stays, in case its history is wanted, until deleted by hand.
	@if $(KUBECTL_OBS) get deployment/prometheus >/dev/null 2>&1; then \
		echo "Removing the shared Prometheus of earlier versions of the demo (one store per workspace now)..."; \
		$(KUBECTL_OBS) delete deployment/prometheus service/prometheus service/prometheus-remote-write --ignore-not-found; \
	fi
	@if $(KUBECTL_OBS) get pvc/prometheus-data >/dev/null 2>&1; then \
		echo "Note: pvc/prometheus-data holds the old shared Prometheus's metrics; nothing uses it now. Delete it with:"; \
		echo "  kubectl -n $(OBS_NAMESPACE) delete pvc/prometheus-data"; \
	fi

# Waits for each demo workload's rollout, up to DEMO_WAIT_TIMEOUT seconds
# each. On a timeout it shows that workload's pods, recent events and logs,
# so the cause is on screen.
demo/wait: check-demo check-kubeconfig
	@for w in $(DEMO_WORKLOADS); do \
		ns="$${w%%/*}"; rest="$${w#*/}"; name="$${rest#*/}"; \
		if ! kubectl -n "$$ns" rollout status "$$rest" --timeout=$(DEMO_WAIT_TIMEOUT)s; then \
			echo ""; \
			echo "Error: $$name in namespace $$ns isn't ready after $(DEMO_WAIT_TIMEOUT)s."; \
			echo ""; \
			echo "Pods:"; \
			kubectl -n "$$ns" get pods -l "app=$$name" -o wide; \
			echo ""; \
			echo "Recent events:"; \
			kubectl -n "$$ns" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15; \
			echo ""; \
			echo "Last log lines:"; \
			kubectl -n "$$ns" logs "$$rest" --all-containers --tail=20 2>/dev/null || true; \
			echo ""; \
			echo "Once fixed, run make demo/wait again (or make demo/apply demo/wait after changing a manifest)."; \
			exit 1; \
		fi; \
	done

# Creates in Evtura whatever of $(DEMO_OVERLAY)/evtura/*.json is missing, in
# order, and waits until Evtura reports all of it live. Run it again to carry
# on after a failure. UPDATE=yes also sends every existing resource's body
# again, to pick up an edited file.
demo/configure: check-demo check-demo-tools kind/check-ports
	@$(DEMO_ENV) $(DEMO_SH) configure $(if $(filter yes,$(UPDATE)),--update)

# End-to-end checks: both proxies connected, everything live, every route
# answering, each workspace's metrics in Prometheus and only its own, and the
# dashboards in Grafana.
demo/verify: export GRAFANA_ADMIN_PASSWORD := $(GRAFANA_ADMIN_PASSWORD)
demo/verify: check-demo check-demo-tools check-kubeconfig kind/check-ports
	@kubectl -n $(FLEET_NAMESPACE) rollout status statefulset/envoy-infra --timeout=$(DEMO_WAIT_TIMEOUT)s
	@s=0; $(DEMO_ENV) $(DEMO_SH) verify || s=1; \
	bash scripts/demo-store-writes.sh $(DEMO_CERT_DIR) $(OBS_NAMESPACE) || s=1; \
	exit $$s

# Deletes everything demo/configure created in Evtura, newest first: the four
# workspaces and everything in them. Evtura itself and the demo's workloads
# stay; make demo/configure creates it all again.
demo/reset: check-demo check-demo-tools kind/check-ports
	$(call demo-confirm,This deletes the demo's four workspaces (infra$(comma) web$(comma) sales$(comma) support) and everything in them from Evtura$(comma) and the AI workflows and AI provider if make demo/ai set them up. Traffic and metrics stop until make demo/configure.)
	@# The AI workflows go first: setting the demo up again would otherwise
	@# send every change through them, each run billed.
	@$(DEMO_AI_ENV) $(DEMO_AI_SH) remove-steps
	@# Evtura doesn't delete an Envoy node while its proxy is connected, so the
	@# fleet stops first and starts again after. Its proxies reconnect once
	@# make demo/configure creates their nodes again.
	@replicas="$$(kubectl -n $(FLEET_NAMESPACE) get statefulset/envoy-infra -o jsonpath='{.spec.replicas}' 2>/dev/null)"; \
	kubectl -n $(FLEET_NAMESPACE) scale statefulset/envoy-infra --replicas=0 >/dev/null 2>&1 && \
		kubectl -n $(FLEET_NAMESPACE) wait --for=delete pod -l app=envoy-infra --timeout=60s >/dev/null 2>&1; \
	$(DEMO_ENV) $(DEMO_SH) reset; rc=$$?; \
	if [ -n "$$replicas" ]; then kubectl -n $(FLEET_NAMESPACE) scale statefulset/envoy-infra --replicas="$$replicas" >/dev/null; fi; \
	if [ "$$rc" = 0 ]; then echo "Done. make demo/configure sets the demo up in Evtura again."; fi; \
	exit "$$rc"

# ---------------------------------------------------------------------------
# The demo's optional AI validation workflows (scripts/demo-ai.sh,
# overlays/demo/evtura-ai/). They use your Claude account and cost money, so nothing here runs unless you ask for it, and every step
# asks first. The key reaches the script through its environment (the
# target-specific exports), never through the recipe's command line.
# ---------------------------------------------------------------------------

DEMO_AI_ENV := $(DEMO_ENV) CLAUDE_PLUGIN_DIR='$(CLAUDE_PLUGIN_DIR)' CONFIRM='$(CONFIRM)' SKILLS='$(SKILLS)' \
               DEMO_AI_CONFIRMED='$(DEMO_AI_CONFIRMED)' \
               ENVOY_PORT_START='$(ENVOY_PORT_START)' ENVOY_PORT_END='$(ENVOY_PORT_END)' \
               OTEL_PORT_START='$(OTEL_PORT_START)' OTEL_PORT_END='$(OTEL_PORT_END)'
DEMO_AI_SH  := bash scripts/demo-ai.sh

demo/ai demo/ai/try demo/ai/remove demo/ai/status: export CLAUDE_PLATFORM_WORKSPACE_API_KEY := $(CLAUDE_PLATFORM_WORKSPACE_API_KEY)

# Sync the Evtura toolkit's skills, create the AI provider and the three workflows.
demo/ai: check-demo check-demo-tools kind/check-ports
	@$(DEMO_AI_ENV) $(DEMO_AI_SH) run

demo/ai/status: check-demo check-demo-tools
	@$(DEMO_AI_ENV) $(DEMO_AI_SH) status

# Five changes the workflows decide on: four rejected, one approved. Billed.
demo/ai/try: check-demo check-demo-tools kind/check-ports
	@$(DEMO_AI_ENV) $(DEMO_AI_SH) try

demo/ai/remove: check-demo check-demo-tools kind/check-ports
	$(call demo-confirm,This deletes the demo's AI workflows and its AI provider from Evtura$(if $(filter yes,$(SKILLS)),$(comma) and the skills make demo/ai uploaded to your Claude workspace). Nothing about it is billed.)
	@$(DEMO_AI_ENV) $(DEMO_AI_SH) remove

demo/ai/is-set-up: check-demo-tools
	@$(DEMO_AI_ENV) $(DEMO_AI_SH) is-set-up

# The end of make deploy: with a key, offer the AI workflows (unless they're
# set up already); without one, a note. Never fails the deploy: Evtura and the
# demo are deployed and checked by now. The key's value never appears in the
# recipe, only whether it's set.
demo/ai/offer:
	@key='$(if $(CLAUDE_PLATFORM_WORKSPACE_API_KEY),set)'; choice='$(DEMO_AI)'; \
	if [ "$$choice" = no ]; then exit 0; fi; \
	echo ""; \
	if [ -z "$$key" ]; then $(DEMO_AI_SH) note; exit 0; fi; \
	if $(MAKE) --no-print-directory -s demo/ai/is-set-up 2>/dev/null; then \
		echo "AI workflows: set up (make demo/ai/status; make demo/ai/remove to delete them)."; exit 0; \
	fi; \
	if [ "$$choice" != yes ]; then \
		if [ ! -t 0 ]; then echo "AI workflows: skipped (no terminal to ask on). DEMO_AI=yes, or make demo/ai, sets them up."; exit 0; fi; \
		$(DEMO_AI_ENV) $(DEMO_AI_SH) offer || { echo "AI workflows: skipped (make demo/ai to set them up)."; exit 0; }; \
		confirmed=yes; \
	fi; \
	if $(MAKE) --no-print-directory demo/ai DEMO_AI_CONFIRMED=$${confirmed:-}; then echo ""; echo "AI workflows: set up."; \
	else echo ""; echo "AI workflows: FAILED (see above); Evtura and the demo are fine. Resume with: make demo/ai"; fi

# The demo's addresses, one line each.
demo/urls: check-demo
	@echo "Demo"
	@printf '  %-11s %s\n' "Dashboards" "http://localhost:$(GRAFANA_HOST_PORT)/dashboards/f/evtura-demo/"
	@printf '  %-11s %s\n' "Envoy" "curl -H 'Host: www.example.com' localhost:$(DEMO_ENVOY_HOST_PORT)/get   (also /sales/get, /support/get)"
	@printf '  %-11s %s\n' "HTTPS" "https://localhost:$(DEMO_ENVOY_TLS_HOST_PORT), CA $(DEMO_CERT_DIR)/demo-ca.crt"
	@printf '  %-11s %s\n' "Evtura API" "curl -K $(API_KEY_FILE:.key=.curlrc) $(EVTURA_API_URL)/api/v1/workspaces"
	@printf '  %-11s %s\n' "kubectl" 'export KUBECONFIG=$$PWD/$(BUILD_DIR)/kubeconfig$(if $(EVTURA_TOOLS_CONTAINER),   (on the host; this container already uses it))'
	@echo "  https://evtura.ai/docs/getting-started/demo has the rest."

# --- Traffic and failure scenarios -----------------------------------------
# Each one marks the moment on every demo dashboard (a Grafana annotation).

TRAFFIC_SHAPES := steady ramp step spike burst sine
TRAFFIC_ROUTES := web sales sales-site support
# traffic-gen.yaml's starting settings, which demo/reset-scenarios puts back.
TRAFFIC_DEFAULTS := WEB_SHAPE=steady WEB_RATE=20 WEB_PEAK- WEB_MIX- \
                    SALES_SHAPE=sine SALES_RATE=8 SALES_PEAK=3 SALES_MIX- \
                    SALES_SITE_SHAPE=spike SALES_SITE_RATE=5 SALES_SITE_PEAK=6 SALES_SITE_MIX- \
                    SUPPORT_SHAPE=steady SUPPORT_RATE=4 SUPPORT_PEAK- SUPPORT_MIX- \
                    PERIOD=10m MIX=get:80,delay:10,404:5,500:5
# The Envoy configs whose routes can carry a fault (demo/fault CONFIG=).
FAULT_CONFIGS := www-edge sales sales-site support

# demo/traffic ROUTE=<route|all> SHAPE= RATE= PEAK= MIX=: changes one route's
# traffic (all: every route's). PERIOD= and REPLICAS= are for the whole
# generator, and need no ROUTE. Only what's given changes. A change restarts
# the generator, which then starts every shape from the beginning.
demo/traffic: export GRAFANA_ADMIN_PASSWORD := $(GRAFANA_ADMIN_PASSWORD)
demo/traffic: check-demo check-kubeconfig
	@set -e; envs=""; desc=""; \
	route='$(ROUTE)'; shape='$(SHAPE)'; rate='$(RATE)'; peak='$(PEAK)'; mix='$(MIX)'; period='$(PERIOD)'; replicas='$(REPLICAS)'; \
	if [ -n "$$shape$$rate$$peak$$mix" ]; then \
		case " $(TRAFFIC_ROUTES) all " in *" $$route "*) ;; *) echo "Error: give ROUTE=, one of $(TRAFFIC_ROUTES) or all, e.g. make demo/traffic ROUTE=sales-site SHAPE=spike"; exit 1;; esac; \
		[ "$$route" = all ] && routes='$(TRAFFIC_ROUTES)' || routes="$$route"; \
		if [ -n "$$shape" ]; then \
			case " $(TRAFFIC_SHAPES) " in *" $$shape "*) ;; *) echo "Error: SHAPE must be one of $(TRAFFIC_SHAPES), not '$$shape'."; exit 1;; esac; \
		fi; \
		if [ -n "$$rate" ]; then case "$$rate" in *[!0-9.]*|.) echo "Error: RATE must be a number of requests per second (0 turns the route off), not '$$rate'."; exit 1;; esac; fi; \
		if [ -n "$$peak" ]; then case "$$peak" in *[!0-9.]*|.|0) echo "Error: PEAK must be a positive number, not '$$peak'."; exit 1;; esac; fi; \
		for r in $$routes; do \
			p="$$(echo "$$r" | tr 'a-z-' 'A-Z_')"; \
			[ -z "$$shape" ] || envs="$$envs $${p}_SHAPE=$$shape"; \
			[ -z "$$rate" ] || envs="$$envs $${p}_RATE=$$rate"; \
			[ -z "$$peak" ] || envs="$$envs $${p}_PEAK=$$peak"; \
			[ -z "$$mix" ] || envs="$$envs $${p}_MIX=$$mix"; \
		done; \
		desc="$$route:"; \
		[ -z "$$shape" ] || desc="$$desc shape=$$shape"; [ -z "$$rate" ] || desc="$$desc rate=$$rate"; \
		[ -z "$$peak" ] || desc="$$desc peak=$$peak"; [ -z "$$mix" ] || desc="$$desc mix=$$mix"; \
	fi; \
	if [ -n "$$period" ]; then \
		case "$$period" in *[0-9]s|*[0-9]m|*[0-9]h) ;; *) echo "Error: PERIOD must look like 90s, 10m or 1h, not '$$period'."; exit 1;; esac; \
		envs="$$envs PERIOD=$$period"; desc="$$desc period=$$period"; \
	fi; \
	if [ -n "$$replicas" ]; then \
		case "$$replicas" in ''|*[!0-9]*) echo "Error: REPLICAS must be a whole number, not '$$replicas'."; exit 1;; esac; \
		[ "$$replicas" -le 10 ] || { echo "Error: REPLICAS is at most 10 here."; exit 1; }; \
		desc="$$desc replicas=$$replicas"; \
	fi; \
	[ -n "$$desc" ] || { echo "Nothing to change. Give ROUTE= with SHAPE= RATE= PEAK= MIX=, or PERIOD= or REPLICAS=, e.g. make demo/traffic ROUTE=sales-site SHAPE=spike PEAK=8"; exit 1; }; \
	if [ -n "$$envs" ]; then kubectl -n $(FLEET_NAMESPACE) set env deployment/traffic-gen $$envs >/dev/null; fi; \
	if [ -n "$$replicas" ]; then kubectl -n $(FLEET_NAMESPACE) scale deployment/traffic-gen --replicas="$$replicas" >/dev/null; fi; \
	echo "traffic-gen: $${desc# }"; \
	$(call demo-annotate,traffic $${desc# })
	@$(MAKE) --no-print-directory demo/traffic/show

# Each route's current settings, from the generator's Deployment.
demo/traffic/show: check-kubeconfig
	@kubectl -n $(FLEET_NAMESPACE) get deployment/traffic-gen \
		-o jsonpath='{.spec.replicas}{"\n"}{range .spec.template.spec.containers[0].env[*]}{.name}{"="}{.value}{"\n"}{end}' 2>/dev/null \
	| awk -F= 'NR == 1 { replicas = $$1; next } { v[$$1] = substr($$0, length($$1) + 2) } \
		END { \
			printf "  traffic-gen: %s %s, period %s, default mix %s\n", replicas, (replicas == 1 ? "replica" : "replicas"), v["PERIOD"], v["MIX"]; \
			n = split("web sales sales-site support", r, " "); \
			for (i = 1; i <= n; i++) { p = toupper(r[i]); gsub("-", "_", p); \
				rate = v[p "_RATE"]; if (rate == "") rate = 10; \
				line = sprintf("    %-11s %-7s %s req/s", r[i], (v[p "_SHAPE"] == "" ? "steady" : v[p "_SHAPE"]), rate); \
				if (rate == 0) line = sprintf("    %-11s off", r[i]); \
				else { if (v[p "_SHAPE"] != "" && v[p "_SHAPE"] != "steady") line = line sprintf(", peak x%s", (v[p "_PEAK"] == "" ? 5 : v[p "_PEAK"])); \
					if (v[p "_MIX"] != "") line = line ", mix " v[p "_MIX"]; } \
				print line } }'

demo/traffic/stop: export GRAFANA_ADMIN_PASSWORD := $(GRAFANA_ADMIN_PASSWORD)
demo/traffic/stop: check-demo check-kubeconfig
	@kubectl -n $(FLEET_NAMESPACE) scale deployment/traffic-gen --replicas=0 >/dev/null && echo "traffic-gen stopped."
	@$(call demo-annotate,traffic stopped)

# demo/backend/scale BACKEND=<backend> N=<n>: how many pods one backend has.
# 0 is an outage of that team's route, 1 is a backend that can't keep up with
# a spike.
demo/backend/scale: export GRAFANA_ADMIN_PASSWORD := $(GRAFANA_ADMIN_PASSWORD)
demo/backend/scale: check-demo check-kubeconfig
	@case ' $(DEMO_BACKEND_NAMES) ' in *' $(BACKEND) '*) [ -n '$(BACKEND)' ] ;; *) false;; esac || \
		{ echo "Error: give BACKEND=, one of $(DEMO_BACKEND_NAMES), e.g. make demo/backend/scale BACKEND=sales-api N=0"; exit 1; }
	@case '$(N)' in ''|*[!0-9]*) echo "Error: give the number of pods, e.g. make demo/backend/scale BACKEND=$(BACKEND) N=1"; exit 1;; esac; \
	[ '$(N)' -le 10 ] || { echo "Error: N is at most 10 here."; exit 1; }
	@kubectl -n $(FLEET_NAMESPACE) scale deployment/$(BACKEND) --replicas=$(N) >/dev/null && echo "$(BACKEND): $(N) $(if $(filter 1,$(N)),pod,pods)."
	@$(call demo-annotate,backend $(BACKEND) scaled to $(N))

# demo/backend/kill [BACKEND=<backend>]: deletes one backend pod at random, of
# that backend or of any, as a crash would. Its Deployment starts a
# replacement.
demo/backend/kill: export GRAFANA_ADMIN_PASSWORD := $(GRAFANA_ADMIN_PASSWORD)
demo/backend/kill: check-demo check-kubeconfig
	@pod="$$(kubectl -n $(FLEET_NAMESPACE) get pods -l $(if $(BACKEND),app=$(BACKEND),demo-role=backend) -o name | awk 'BEGIN{srand()} {p[NR]=$$0} END{if (NR) print p[int(rand()*NR)+1]}')"; \
	[ -n "$$pod" ] || { echo "No backend pods to kill (scaled to 0?)."; exit 1; }; \
	kubectl -n $(FLEET_NAMESPACE) delete "$$pod" --wait=false >/dev/null && echo "Killed $${pod#pod/}."; \
	$(call demo-annotate,backend pod $${pod#pod/} killed)

# demo/envoy/scale N=<0-2>: how many proxies run. There are two Envoy node
# resources (envoy-infra-0 and -1), so at most 2.
demo/envoy/scale: export GRAFANA_ADMIN_PASSWORD := $(GRAFANA_ADMIN_PASSWORD)
demo/envoy/scale: check-demo check-kubeconfig
	@case '$(N)' in 0|1|2) ;; *) echo "Error: give 0, 1 or 2 proxies, e.g. make demo/envoy/scale N=1 (there are two Envoy node resources)."; exit 1;; esac
	@kubectl -n $(FLEET_NAMESPACE) scale statefulset/envoy-infra --replicas=$(N) >/dev/null && echo "envoy-infra: $(N) $(if $(filter 1,$(N)),proxy,proxies)."
	@$(call demo-annotate,Envoy fleet scaled to $(N))

# demo/fault CONFIG=<config> ABORT_PCT=<0-100> DELAY_PCT=<0-100> DELAY_MS=<ms>:
# a fault on the routes of one Envoy config only, through Evtura. www-edge
# lists the fault filter in configurableHttpFilters, so each team sets it on
# its own routes, and nobody else's change. Waits until both proxies have it.
# Unset values are 0 (500ms for DELAY_MS).
demo/fault: export GRAFANA_ADMIN_PASSWORD := $(GRAFANA_ADMIN_PASSWORD)
demo/fault: check-demo check-demo-tools kind/check-ports
	@case ' $(FAULT_CONFIGS) ' in *' $(CONFIG) '*) [ -n '$(CONFIG)' ] ;; *) false;; esac || \
		{ echo "Error: give CONFIG=, one of $(FAULT_CONFIGS), e.g. make demo/fault CONFIG=sales ABORT_PCT=20"; exit 1; }
	@$(DEMO_ENV) $(DEMO_SH) fault '$(CONFIG)' '$(or $(ABORT_PCT),0)' '$(or $(DELAY_PCT),0)' '$(or $(DELAY_MS),500)'
	@$(call demo-annotate,fault on $(CONFIG): abort $(or $(ABORT_PCT),0)%$(comma) delay $(or $(DELAY_PCT),0)%)

# demo/fault/clear [CONFIG=<config>]: no fault on that config, or on any.
demo/fault/clear: export GRAFANA_ADMIN_PASSWORD := $(GRAFANA_ADMIN_PASSWORD)
demo/fault/clear: check-demo check-demo-tools kind/check-ports
	@for c in $(or $(CONFIG),$(FAULT_CONFIGS)); do $(DEMO_ENV) $(DEMO_SH) fault "$$c" 0 0 500 || exit 1; done
	@$(call demo-annotate,faults cleared$(if $(CONFIG), on $(CONFIG)))

# Puts every scenario back: no faults, each backend's starting pods, 2
# proxies, and the traffic generator's starting settings.
demo/reset-scenarios: export GRAFANA_ADMIN_PASSWORD := $(GRAFANA_ADMIN_PASSWORD)
demo/reset-scenarios: check-demo check-demo-tools check-kubeconfig kind/check-ports
	@for c in $(FAULT_CONFIGS); do $(DEMO_ENV) $(DEMO_SH) fault "$$c" 0 0 500 || exit 1; done
	@for b in $(DEMO_BACKENDS); do \
		n="$${b#*:}"; unit=pods; [ "$$n" = 1 ] && unit=pod; \
		kubectl -n $(FLEET_NAMESPACE) scale deployment/$${b%%:*} --replicas="$$n" >/dev/null && echo "$${b%%:*}: $$n $$unit." || exit 1; \
	done
	@kubectl -n $(FLEET_NAMESPACE) scale statefulset/envoy-infra --replicas=2 >/dev/null && echo "envoy-infra: 2 proxies."
	@kubectl -n $(FLEET_NAMESPACE) set env deployment/traffic-gen $(TRAFFIC_DEFAULTS) >/dev/null && \
		kubectl -n $(FLEET_NAMESPACE) scale deployment/traffic-gen --replicas=1 >/dev/null && echo "traffic-gen: starting settings, 1 replica."
	@$(call demo-annotate,scenarios reset)

# --- Rebuilding parts --------------------------------------------------------

# Deletes the whole evtura-envoy-fleet namespace and applies it again. Nothing
# there holds data: the proxies reconnect with the same node ids and get their
# config back from Evtura.
demo/fleet/rebuild: export GRAFANA_ADMIN_PASSWORD := $(GRAFANA_ADMIN_PASSWORD)
demo/fleet/rebuild: check-demo check-kubeconfig kind/check-ports config
	$(call demo-confirm,y deletes the Envoy fleet's namespace ($(FLEET_NAMESPACE)) and creates it again: traffic stops for a minute or two. No data is lost: the proxies get their config back from Evtura.)
	@echo "Deleting the namespace $(FLEET_NAMESPACE) and waiting until it's gone (up to 180s; usually under a minute)..."
	kubectl delete namespace $(FLEET_NAMESPACE) --ignore-not-found --wait=true --timeout=180s
	@kubectl kustomize $(DEMO_OVERLAY)/envoy-fleet | kubectl apply -f -
	@$(MAKE) --no-print-directory demo/wait
	@$(call demo-annotate,Envoy fleet rebuilt)

# Starts every workspace's metric store again with no data (deletes their
# volumes).
demo/metrics/wipe: check-demo check-kubeconfig kind/check-ports config
	$(call demo-confirm,This deletes all metric history: every workspace's store ($(DEMO_STORES)) starts again empty.)
	$(KUBECTL_OBS) scale $(foreach s,$(DEMO_STORES),deployment/prometheus-$(s)) --replicas=0
	@echo "Deleting the stores' volumes and waiting until they're gone (up to 120s)..."
	$(KUBECTL_OBS) delete $(foreach s,$(DEMO_STORES),pvc/prometheus-data-$(s)) --ignore-not-found --wait=true --timeout=120s
	@kubectl kustomize $(DEMO_OVERLAY)/observability | kubectl apply -f - >/dev/null
	@for s in $(DEMO_STORES); do $(KUBECTL_OBS) rollout status deployment/prometheus-$$s --timeout=$(DEMO_WAIT_TIMEOUT)s || exit 1; done

# Starts Grafana again from an empty volume: the repo's dashboards, no UI
# edits, and GRAFANA_ADMIN_PASSWORD as the admin password again.
demo/grafana/reset: check-demo check-kubeconfig kind/check-ports config
	$(call demo-confirm,This deletes Grafana's database: dashboard edits you haven't exported (make demo/grafana/export)$(comma) users and preferences. Grafana starts again with the repo's dashboards.)
	$(KUBECTL_OBS) scale deployment/grafana --replicas=0
	@echo "Deleting Grafana's volume and waiting until it's gone (up to 120s)..."
	$(KUBECTL_OBS) delete pvc/grafana-data --wait=true --timeout=120s
	@kubectl kustomize $(DEMO_OVERLAY)/observability | kubectl apply -f - >/dev/null
	$(KUBECTL_OBS) rollout status deployment/grafana --timeout=$(DEMO_WAIT_TIMEOUT)s

# Grafana's dashboards and the repo's dashboards/*.json: export saves UI edits
# into the files (then review and commit them); import loads the files over
# what's in Grafana, replacing UI edits. scripts/demo-grafana.sh.
demo/grafana/export: export GRAFANA_ADMIN_PASSWORD := $(GRAFANA_ADMIN_PASSWORD)
demo/grafana/export: check-demo check-demo-tools
	@bash scripts/demo-grafana.sh export $(GRAFANA_URL) $(DEMO_DASHBOARDS_DIR)

demo/grafana/import: export GRAFANA_ADMIN_PASSWORD := $(GRAFANA_ADMIN_PASSWORD)
demo/grafana/import: check-demo
	$(call demo-confirm,This replaces the demo dashboards in Grafana with the repo's versions; UI edits to them are lost (make demo/grafana/export saves them first).)
	@bash scripts/demo-grafana.sh import $(GRAFANA_URL) $(DEMO_DASHBOARDS_DIR)

# --- Status -----------------------------------------------------------------

# Everything about the demo in one place: its pods and volumes, whether it
# answers on this machine, each Evtura resource and whether it's live, the
# traffic settings, and what each workspace's metric store holds.
demo/status: export GRAFANA_ADMIN_PASSWORD := $(GRAFANA_ADMIN_PASSWORD)
demo/status: check-demo check-kubeconfig kind/check-ports
	@echo "Envoy fleet ($(FLEET_NAMESPACE))"
	@kubectl -n $(FLEET_NAMESPACE) get statefulset,deployment,pod 2>/dev/null | sed 's/^/  /' || echo "  not deployed"
	@$(MAKE) --no-print-directory demo/traffic/show 2>/dev/null || true
	@echo ""
	@echo "Observability ($(OBS_NAMESPACE))"
	@$(KUBECTL_OBS) get deployment,pod,pvc 2>/dev/null | sed 's/^/  /' || echo "  not deployed"
	@echo ""
	@echo "Answering on this machine"
	@check() { \
		if curl -fsS -o /dev/null --max-time 5 -H "Host: $$3" "$$2"; then r=ok; else r="not answering"; fi; \
		printf '  %-11s %-44s %s\n' "$$1" "$$2$${3:+ (Host: $$3)}" "$$r"; \
	}; \
	check Grafana "http://localhost:$(GRAFANA_HOST_PORT)/api/health"; \
	check Envoy "http://localhost:$(DEMO_ENVOY_HOST_PORT)/get" www.example.com
	@echo ""
	@echo "In Evtura"
	@if command -v jq >/dev/null 2>&1; then $(DEMO_ENV) $(DEMO_SH) status || true; else echo "  (needs jq)"; fi
	@echo ""
	@echo "Volume usage (on kind the volume size isn't enforced; each store is capped by its retention)"
	@usage() { \
		u="$$($(KUBECTL_OBS) exec "deployment/$$1" -c "$$2" -- du -sh "$$3" 2>/dev/null | cut -f1)"; \
		printf '  %-24s %s\n' "$$1" "$${u:-unknown (pod not running?)}"; \
	}; \
	for s in $(DEMO_STORES); do usage "prometheus-$$s" prometheus /prometheus; done; \
	usage grafana grafana /var/lib/grafana
	@echo ""
	@echo "Metric stores, one per workspace (read through Grafana)"
	@if command -v jq >/dev/null 2>&1; then $(DEMO_ENV) $(DEMO_SH) stores || true; else echo "  (needs jq)"; fi

# ---------------------------------------------------------------------------
# Convenience
# ---------------------------------------------------------------------------

# Evtura's recent logs, from every member, each line prefixed with its pod:
# the place to look when a change isn't applied. TAIL sets how many lines
# per member.
TAIL ?= 200
logs: check-kubeconfig
	$(KUBECTL_NS) logs -l app=evtura --prefix --timestamps --tail=$(TAIL) --max-log-requests=10

# Ends with how to reach what's running and a first curl to try. On kind the
# addresses are localhost on API_HOST_PORT and POSTGRES_HOST_PORT; elsewhere they're
# each LoadBalancer Service's external address, once the cluster assigns one.
# The admin key is never printed, only referred to.
status: check-kubeconfig kind/check-ports keys-dir
	$(KUBECTL_NS) get statefulset,deployment,pod,svc,pvc -l 'app in (evtura,postgres)'
	@lb() { \
		a="$$($(KUBECTL_NS) get svc "$$1" -o jsonpath='{.status.loadBalancer.ingress[0].ip}{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null)"; \
		printf '%s' "$${a:-<pending>}"; \
	}; \
	if [ -n "$(KIND_CLUSTER_NAME)" ]; then \
		api=localhost:$(API_HOST_PORT); db=localhost:$(POSTGRES_HOST_PORT); envoy=localhost; otel=localhost; fwd=yes; \
	else \
		api="$$(lb ext-evtura-api):8443"; db="$$(lb ext-postgres):35432"; envoy="$$(lb ext-evtura-envoy)"; otel="$$(lb ext-evtura-otel)"; fwd=; \
	fi; \
	echo ""; \
	echo "Exposed ports"; \
	printf '  %-11s %s\n' "Evtura API" "https://$$api"; \
	printf '  %-11s %s\n' "Postgres" "$$db (TLS)"; \
	if [ -n "$$fwd" ]; then \
		printf '  %-11s %s\n' "Envoy" "ports $(ENVOY_PORT_START)-$(ENVOY_PORT_END), not mapped to this machine; forward one with:"; \
		printf '  %-11s %s\n' "" "kubectl -n $(NAMESPACE) port-forward svc/ext-evtura-envoy $(ENVOY_PORT_START):$(ENVOY_PORT_START)"; \
		printf '  %-11s %s\n' "Otel" "ports $(OTEL_PORT_START)-$(OTEL_PORT_END), not mapped to this machine; forward one with:"; \
		printf '  %-11s %s\n' "" "kubectl -n $(NAMESPACE) port-forward svc/ext-evtura-otel $(OTEL_PORT_START):$(OTEL_PORT_START)"; \
	else \
		printf '  %-11s %s\n' "Envoy" "$$envoy, ports $(ENVOY_PORT_START)-$(ENVOY_PORT_END)"; \
		printf '  %-11s %s\n' "Otel" "$$otel, ports $(OTEL_PORT_START)-$(OTEL_PORT_END)"; \
	fi; \
	echo ""; \
	if [ -s $(API_KEY_FILE) ]; then \
		echo "Try it. $(API_KEY_FILE) holds an admin API key, which make deploy keeps valid, and $(API_KEY_FILE:.key=.curlrc) a curl config file for it."; \
	else \
		echo "Try it. There's no $(API_KEY_FILE) yet: make deploy and make activate write it once the Deployment is active."; \
	fi; \
	echo ""; \
	echo "  # Activation state: not_activated, active or stopped. Answers even before activation."; \
	echo "  curl -K $(API_KEY_FILE:.key=.curlrc) https://$$api/api/v1/activation"; \
	echo ""; \
	echo "  # Once it's active, the rest of the API answers too, for example:"; \
	echo "  curl -K $(API_KEY_FILE:.key=.curlrc) https://$$api/api/v1/workspaces"; \
	if [ -z "$$fwd" ]; then \
		echo ""; \
		echo "  The certificate is issued for localhost, so for another address add -k, or port-forward:"; \
		echo "  kubectl -n $(NAMESPACE) port-forward svc/ext-evtura-api $(API_HOST_PORT):8443"; \
	fi
	@if [ '$(DEMO)' = yes ]; then echo ""; echo "The demo is in use: make demo/status shows its parts, make demo/urls its addresses."; fi

# `clean` only removes what `config` rewrites on every deploy anyway.
# `distclean` also removes the TLS material - regenerated certs won't match
# a Postgres that already initialized with the old ones (see
# https://evtura.ai/docs/getting-started/demo), so that's a separate,
# deliberate step. Neither touches
# $(KEYS_DIR)/: the admin key there is the way into a running Deployment.
clean:
	rm -rf $(SETTINGS_DIR) $(BUILD_DIR)/kustomization.yaml $(DEMO_BUILD_DIR)

distclean:
	rm -rf $(BUILD_DIR)
