#!/bin/bash
# Copyright © 2026 Evtura LLC.
# SPDX-License-Identifier: Apache-2.0

# The demo's optional AI validation workflows.
# Uses the user's Claude account, so it costs money: it asks once, showing
# every step and what each costs, before doing anything.
#
#   run          The preflight (free), then one question with all the steps,
#                then: sync the Evtura toolkit for Claude's skills to the Claude
#                workspace of the API key, then the steps in
#                overlays/demo/evtura-ai/ through demo.sh (the AI provider
#                and three workflows). DEMO_AI_CONFIRMED=yes means the user
#                already said yes (to make deploy's offer), so it doesn't ask.
#   status       What exists: the synced skills and the AI steps. Free.
#   is-set-up    0 if every AI step exists. Free, prints nothing.
#   try          Makes four changes the workflows should reject and one they
#                should approve, and prints each verdict. Billed; asks first.
#   remove       Deletes the AI steps (workflows, then the provider), and
#                with SKILLS=yes the skills this script uploaded. Free.
#   remove-steps The same without asking and without the skills: make
#                demo/reset runs it, so that setting the demo up again isn't
#                billed workflow by workflow.
#   offer        make deploy's question, when the key is set, with the same
#                steps and costs as run's: 0 on yes.
#   note         make deploy's note, when it isn't.
#
# Settings from the environment (the Makefile passes them):
# CLAUDE_PLATFORM_WORKSPACE_API_KEY (secret: only ever in curl config files in
# a private temporary directory, never on a command line or printed),
# CLAUDE_PLUGIN_DIR, CONFIRM, SKILLS, DEMO_AI_CONFIRMED, and the ones demo.sh takes (EVTURA_API_URL,
# EVTURA_CA, API_KEY_FILE, DEMO_STATE_DIR, the port settings). Needs curl, jq,
# openssl, and git to clone the toolkit. Written for the bash 3.2 that macOS
# ships.
set -u
# shellcheck source=lib-prompt.sh
. "$(dirname "$0")/lib-prompt.sh"

CLAUDE_API="https://api.anthropic.com"
CLAUDE_VERSION="2026-10-21"
MODELS="claude-opus-5-5 claude-sonnet-5-5 claude-haiku-5-5"
PLUGIN_REPO="https://github.com/evtura/claude"
AI_DIR="overlays/demo/evtura-ai"
STATE_DIR="${DEMO_STATE_DIR:-build/demo}"
SKILLS_STATE="$STATE_DIR/ai/skills.json"
API="${EVTURA_API_URL:-https://localhost:10440}/api/v1"
CA="${EVTURA_CA:-build/certs/evtura/api-ca.crt}"
KEY_FILE="${API_KEY_FILE:-keys/admin.key}"
REFS="$STATE_DIR/evtura-refs.json"

WORK="$(mktemp -d)" || exit 1
chmod 700 "$WORK"
trap 'rm -rf "$WORK"' EXIT

die() { echo "Error: $*" >&2; exit 1; }

demo_sh() { DEMO_EVTURA_DIR="$AI_DIR" bash scripts/demo.sh "$@"; }

# ask <title> [<label> <text>]...: the block (scripts/lib-prompt.sh), then
# Proceed? [y/N]. 0 on yes.
ask() {
	prompt_block "$@"
	if prompt_yes; then echo ""; return 0; fi
	echo ""
	return 1
}

# --- the Claude API ---------------------------------------------------------------

claude_conf() {
	[ -n "${CLAUDE_PLATFORM_WORKSPACE_API_KEY:-}" ] || die "CLAUDE_PLATFORM_WORKSPACE_API_KEY isn't set. Set it in your settings file (evtura.env) to an API key of a workspace of your Claude organization."
	[ -f "$WORK/claude.conf" ] && return
	{
		printf 'header = "x-api-key: %s"\n' "$CLAUDE_PLATFORM_WORKSPACE_API_KEY"
		printf 'header = "anthropic-version: %s"\n' "$CLAUDE_VERSION"
	} > "$WORK/claude.conf"
}

# claude <method> <path> [curl args...]: the reply in $WORK/claude.reply, the
# status in $CODE.
claude() {
	local method="$1" path="$2"
	shift 2
	claude_conf
	CODE="$(curl -sS -K "$WORK/claude.conf" -X "$method" -o "$WORK/claude.reply" -w '%{http_code}' --max-time 120 \
		"$@" "$CLAUDE_API$path" 2> "$WORK/curl.err")" || CODE=000
	[ "$CODE" = 000 ] && die "the Claude API isn't answering at $CLAUDE_API: $(cat "$WORK/curl.err")"
	return 0
}

claude_error() { jq -r '.error.message // .message // .' "$WORK/claude.reply" 2> /dev/null || cat "$WORK/claude.reply"; }

# --- Evtura's API (try) ----------------------------------------------------------------

evtura() {
	local method="$1" path="$2" body="${3:-}" type=application/json
	[ -f "$WORK/evtura.conf" ] || {
		[ -s "$KEY_FILE" ] || die "no admin API key in $KEY_FILE: run make deploy first."
		printf 'header = "Authorization: Bearer %s"\n' "$(tr -d '\n' < "$KEY_FILE")" > "$WORK/evtura.conf"
	}
	[ "$method" = PATCH ] && type=application/merge-patch+json
	local args=(-sS -K "$WORK/evtura.conf" --cacert "$CA" -H "Content-Type: $type" -X "$method" -o "$WORK/evtura.reply" -w '%{http_code}' --max-time 30)
	[ -n "$body" ] && args+=(--data-binary "@$body")
	CODE="$(curl "${args[@]}" "$API$path" 2> "$WORK/curl.err")" || CODE=000
	[ "$CODE" = 000 ] && die "Evtura's API isn't answering at $API: $(cat "$WORK/curl.err")"
	return 0
}

ref() { jq -r --arg k "$1" '.[$k] // empty' "$REFS" 2> /dev/null; }

# --- preflight ------------------------------------------------------------------------

need_demo() {
	[ -n "$(ref ws:web)" ] && [ -n "$(ref ws:sales)" ] && [ -n "$(ref ws:support)" ] && [ -n "$(ref cfg:www-edge)" ] \
		|| die "the demo isn't set up in Evtura yet. Run make deploy (or make demo/configure) first."
}

check_models() {
	local m missing=""
	for m in $MODELS; do
		claude GET "/v1/models/$m"
		case "$CODE" in
			200) ;;
			401|403) die "the Claude API refused CLAUDE_PLATFORM_WORKSPACE_API_KEY (HTTP $CODE): $(claude_error)";;
			*) missing="$missing $m";;
		esac
	done
	[ -z "$missing" ] || die "these models aren't available to your API key:$missing. The AI provider needs all of $MODELS."
	echo "  ok    Your API key works, and $MODELS are available (checking costs nothing)."
}

# Sets PLUGIN to a checkout of evtura/claude, or to nothing if there's
# none yet (get_plugin then clones it). Asks nothing.
locate_plugin() {
	local dir="${CLAUDE_PLUGIN_DIR:-../claude}"
	PLUGIN_WANTED="$dir"
	if [ ! -d "$dir/skills" ] && [ -d build/claude/skills ]; then dir=build/claude; fi
	if [ -d "$dir/skills" ]; then PLUGIN="$dir"; else PLUGIN=""; fi
}

# Clones the toolkit if locate_plugin found none: the plan the user agreed to
# said so.
get_plugin() {
	local rev
	if [ -z "$PLUGIN" ]; then
		git clone --quiet --depth 1 "$PLUGIN_REPO" build/claude || die "could not clone $PLUGIN_REPO"
		PLUGIN=build/claude
	fi
	rev="$(git -C "$PLUGIN" rev-parse --short HEAD 2> /dev/null)"
	echo "  ok    The Evtura toolkit for Claude: $PLUGIN${rev:+ (commit $rev)}"
}

# plan <title> [<intro>]: the one question's block. Every step, from the
# skills to the last workflow, with what it does and what it costs: the
# provider's and workflows' texts are their step files' confirm blocks
# (overlays/demo/evtura-ai/*.json), with {{env:NAME}} filled in.
plan() {
	local title="$1" intro="${2:-}" count text x
	local args=()
	[ -n "$intro" ] && args+=("" "$intro")
	if [ -n "$PLUGIN" ]; then
		count="$(find "$PLUGIN/skills" -mindepth 2 -maxdepth 2 -name SKILL.md | wc -l | tr -d ' ')"
		text="Sync the Evtura skills. Uploads the $count skills in $PLUGIN/skills to the Claude workspace of your API key, as custom skills."
	else
		text="Sync the Evtura skills. There's no checkout of the Evtura toolkit for Claude at $PLUGIN_WANTED (CLAUDE_PLUGIN_DIR), so this first clones the public repo $PLUGIN_REPO into build/claude, then uploads its skills to the Claude workspace of your API key, as custom skills."
	fi
	args+=("1." "$text A skill already there under the same name gets a new version only if it changed; nothing else in the workspace is touched. Anyone with access to that workspace can see and use them.
Cost: uploading isn't billed. The skills cost tokens only when a workflow runs.")
	while IFS= read -r -d '' x; do args+=("$x"); done < <(jq -j -s '
		def fill: gsub("\\{\\{env:(?<n>[A-Za-z_]+)\\}\\}"; env[.n] // "?");
		def cap: (.[0:1] | ascii_upcase) + .[1:];
		[.[][] | select(.confirm) | .confirm] | to_entries[]
		| "\(.key + 2).\u0000\(.value.title | sub("^Step [0-9]+ of [0-9]+: "; "") | cap). \(.value.what | fill)\nCost: \(.value.cost | fill)\u0000"
		' "$AI_DIR"/*.json)
	args+=(Note "Steps already in Evtura are left as they are. Checking your key and models costs nothing.")
	args+=(Undo "make demo/ai/remove (SKILLS=yes deletes the skills too)")
	prompt_block "$title" "${args[@]}"
}

# --- skills --------------------------------------------------------------------------

# A skill folder's frontmatter field.
front() { sed -n "s/^$2:[[:space:]]*//p" "$1/SKILL.md" | head -n 1 | sed 's/^["'"'"']//; s/["'"'"']$//'; }

# The files of a skill folder, relative to it, in a stable order.
skill_files() { ( cd "$1" && find . -type f ! -name '.*' | sed 's|^\./||' | LC_ALL=C sort ); }

skill_hash() {
	( cd "$1" && skill_files . | while IFS= read -r f; do printf '%s\n' "$f"; cat "$f"; done ) | openssl dgst -sha256 | awk '{print $NF}'
}

# Every custom skill in the workspace, as {display_name: id}, all pages.
remote_skills() {
	local page="" all='{}'
	while :; do
		claude GET "/v1/skills?source=custom&limit=100${page:+&page=$page}"
		[ "$CODE" = 200 ] || die "listing your workspace's skills: HTTP $CODE $(claude_error)"
		all="$(jq -c --argjson all "$all" '$all + ([.data[]? | {(.display_name): .id}] | add // {})' "$WORK/claude.reply")"
		page="$(jq -r '.next_page // empty' "$WORK/claude.reply")"
		[ -n "$page" ] && [ "$(jq -r '.has_more // true' "$WORK/claude.reply")" != false ] || break
	done
	printf '%s' "$all"
}

# upload <create|version> <skill dir> <name> [<skill id>]
upload() {
	local how="$1" dir="$2" name="$3" id="${4:-}" args=() f path
	while IFS= read -r f; do
		args+=(-F "files[]=@$dir/$f;filename=$name/$f")
	done < <(skill_files "$dir")
	if [ "$how" = create ]; then path=/v1/skills; else path="/v1/skills/$id/versions"; fi
	claude POST "$path" "${args[@]}"
	case "$CODE" in 2??) ;; *) die "uploading the skill $name: HTTP $CODE $(claude_error)";; esac
}

sync_skills() {
	local dirs=() d name desc hash id remote state count created=0 updated=0 same=0 size
	for d in "$PLUGIN"/skills/*/; do
		[ -f "$d/SKILL.md" ] && dirs+=("${d%/}")
	done
	count="${#dirs[@]}"
	[ "$count" -gt 0 ] || die "no skills in $PLUGIN/skills"

	for d in "${dirs[@]}"; do
		name="$(front "$d" name)"; desc="$(front "$d" description)"
		[[ "$name" =~ ^[a-z0-9-]{1,64}$ ]] || die "$d: its name '$name' isn't 1-64 lowercase letters, digits and hyphens, which the Claude API requires"
		[ -n "$desc" ] && [ "${#desc}" -le 1024 ] || die "$d: its description is empty or longer than 1024 characters, which the Claude API refuses"
		size="$(du -sk "$d" | awk '{print $1}')"
		[ "$size" -lt 30000 ] || die "$d is ${size}KB, over the Claude API's 30MB limit"
	done

	mkdir -p "$(dirname "$SKILLS_STATE")"
	[ -s "$SKILLS_STATE" ] || echo '{}' > "$SKILLS_STATE"
	remote="$(remote_skills)"
	for d in "${dirs[@]}"; do
		name="$(front "$d" name)"
		hash="$(skill_hash "$d")"
		id="$(jq -r --arg n "$name" '.[$n].id // empty' "$SKILLS_STATE")"
		[ -n "$id" ] && [ "$(jq -r --arg i "$id" 'to_entries | map(select(.value == $i)) | length' <<< "$remote")" = 0 ] && id=""
		[ -n "$id" ] || id="$(jq -r --arg n "$name" '.[$n] // empty' <<< "$remote")"
		if [ -z "$id" ]; then
			upload create "$d" "$name"
			id="$(jq -r '.id' "$WORK/claude.reply")"
			created=$((created + 1)); state="created"
		elif [ "$(jq -r --arg n "$name" '.[$n].hash // empty' "$SKILLS_STATE")" = "$hash" ]; then
			same=$((same + 1)); state="unchanged"
		else
			upload version "$d" "$name" "$id"
			updated=$((updated + 1)); state="new version"
		fi
		jq --arg n "$name" --arg i "$id" --arg h "$hash" '.[$n] = {id: $i, hash: $h}' "$SKILLS_STATE" > "$WORK/state" && mv "$WORK/state" "$SKILLS_STATE"
		printf '  %-12s %s\n' "$state" "$name"
	done
	echo "  Skills: $created created, $updated updated, $same unchanged."
}

delete_skills() {
	local name id v
	[ -s "$SKILLS_STATE" ] || { echo "  No skills recorded in $SKILLS_STATE: nothing to delete."; return 0; }
	for name in $(jq -r 'keys[]' "$SKILLS_STATE"); do
		id="$(jq -r --arg n "$name" '.[$n].id' "$SKILLS_STATE")"
		claude GET "/v1/skills/$id/versions?limit=100"
		for v in $(jq -r '.data[]?.version // empty' "$WORK/claude.reply"); do
			claude DELETE "/v1/skills/$id/versions/$v"
		done
		claude DELETE "/v1/skills/$id"
		case "$CODE" in
			2??|404) printf '  deleted  skill %s\n' "$name"
				jq --arg n "$name" 'del(.[$n])' "$SKILLS_STATE" > "$WORK/state" && mv "$WORK/state" "$SKILLS_STATE";;
			*) echo "  FAILED   skill $name: HTTP $CODE $(claude_error)" >&2;;
		esac
	done
}

# --- try ----------------------------------------------------------------------------

# try_one <expected approved|rejected> <what> <path> <body json>
try_one() {
	local want="$1" what="$2" path="$3" uuid queue t status message got
	printf '%s' "$4" > "$WORK/try.json"
	echo ""
	echo "  $what (expected: $want)"
	evtura POST "$path" "$WORK/try.json"
	case "$CODE" in 2??) ;; *) echo "    Evtura refused the request itself: HTTP $CODE $(jq -r '.message // .' "$WORK/evtura.reply")"; TRY_BAD=1; return;; esac
	uuid="$(jq -r '.uuid' "$WORK/evtura.reply")"; queue="$(jq -r '.queueUuid' "$WORK/evtura.reply")"
	t=0
	wait_start
	while :; do
		evtura GET "$path/$uuid/queue/$queue"
		status="$(jq -r '.status // empty' "$WORK/evtura.reply")"
		message="$(jq -r '.statusMessage // empty' "$WORK/evtura.reply")"
		case "$status" in done|failed|error|aborted) break;; esac
		waiting "the workflow's verdict (${status:-queued}${message:+: $message})" 300s
		t=$((t + 2)); [ "$t" -le 300 ] || { echo "    still $status after 300s: $message"; TRY_BAD=1; return; }
		sleep 2
	done
	if [ "$status" = done ]; then got=approved; else got=rejected; fi
	echo "    $got${message:+: $message}"
	evtura GET "/validation/workflow/runs?queueUuid=$queue"
	jq -r '.items[]? // .[]? | "    run \(.runUuid) (\(.definitionName // "?")): \(.status)"' "$WORK/evtura.reply" 2> /dev/null | head -n 3
	[ "$got" = "$want" ] || TRY_BAD=1
	if [ "$got" = approved ]; then
		evtura DELETE "$path/$uuid"
		echo "    (deleted again)"
	fi
}

try() {
	local infra web sales support edge
	need_demo
	demo_sh exists || die "the AI workflows aren't set up: run make demo/ai first."
	ask "Try the workflows: five changes they decide on" \
		What "Makes five changes in Evtura so you can watch the workflows decide: four they should reject, and one they should approve (deleted again afterwards). Each verdict is printed." \
		Cost "Billed to your Claude account: five workflow runs, two Claude Haiku 5.5 checks (an Envoy server, an Otel receiver) and three Claude Sonnet 5.5 checks (three attached configs)." || { echo "Nothing changed."; return 0; }
	infra="$(ref ws:infra)"; sales="$(ref ws:sales)"; support="$(ref ws:support)"; edge="$(ref cfg:www-edge)"
	TRY_BAD=""
	try_one rejected "An Envoy server in infra on port 19000" /envoy/servers \
		"{\"workspace\":\"$infra\",\"name\":\"try-port-19000\",\"address\":\"0.0.0.0\",\"port\":19000,\"tls\":{\"insecure\":true},\"accessKeys\":[\"try-key\"]}"
	try_one rejected "An Otel receiver in infra on 0.0.0.0:5000" /otel/configs \
		"{\"workspace\":\"$infra\",\"name\":\"try-receiver-5000\",\"component\":{\"componentType\":\"receiver\",\"identifier\":\"otlp\",\"data\":{\"protocols\":{\"grpc\":{\"endpoint\":\"0.0.0.0:5000\"}}}}}"
	try_one rejected "Support attaching /sales/discount to www.example.com" /envoy/configs \
		"{\"workspace\":\"$support\",\"kind\":\"attached\",\"parent\":\"$edge\",\"name\":\"try-support-sales-path\",\"resources\":[{\"type\":\"evtura.v1.RouteSet\",\"data\":{\"name\":\"try-sales-discount\",\"parentVirtualHost\":\"rc-www/www-vh\",\"routes\":[{\"match\":{\"prefix\":\"/sales/discount\"},\"direct_response\":{\"status\":200}}]}}]}"
	try_one rejected "Sales attaching a virtual host for shop.example.org" /envoy/configs \
		"{\"workspace\":\"$sales\",\"kind\":\"attached\",\"parent\":\"$edge\",\"name\":\"try-sales-other-domain\",\"resources\":[{\"type\":\"envoy.config.route.v3.VirtualHost\",\"data\":{\"name\":\"rc-www/try-shop\",\"domains\":[\"shop.example.org\"],\"routes\":[{\"match\":{\"prefix\":\"/\"},\"direct_response\":{\"status\":200}}]}}]}"
	try_one approved "Support attaching /support/faq to www.example.com" /envoy/configs \
		"{\"workspace\":\"$support\",\"kind\":\"attached\",\"parent\":\"$edge\",\"name\":\"try-support-faq\",\"resources\":[{\"type\":\"evtura.v1.RouteSet\",\"data\":{\"name\":\"try-support-faq\",\"parentVirtualHost\":\"rc-www/www-vh\",\"routes\":[{\"match\":{\"path\":\"/support/faq\"},\"direct_response\":{\"status\":200}}]}}]}"
	echo ""
	if [ -z "$TRY_BAD" ]; then
		echo "Every workflow decided as expected. Each run's stages, with their inputs and outputs: GET $API/validation/workflow/runs?queueUuid=<queue uuid>, then .../runs/<run uuid>."
	else
		echo "At least one verdict wasn't the expected one (above). An AI verdict is judgement: read its detail, and the run's stages for the full picture."
		return 1
	fi
}

# --- commands -------------------------------------------------------------------------

run() {
	need_demo
	check_models
	locate_plugin
	if [ "${DEMO_AI_CONFIRMED:-}" != yes ]; then
		plan "Set up the AI validation workflows"
		if ! prompt_yes; then echo "Nothing was set up."; return 1; fi
		echo ""
	fi
	get_plugin
	sync_skills
	echo ""
	DEMO_CONFIRMED=yes demo_sh configure
}

case "${1:-}" in
	run) run;;
	status)
		if [ -s "$SKILLS_STATE" ]; then echo "Skills synced to your Claude workspace: $(jq 'length' "$SKILLS_STATE") ($SKILLS_STATE)"; else echo "Skills synced to your Claude workspace: none recorded"; fi
		demo_sh status;;
	is-set-up) demo_sh exists > /dev/null 2>&1;;
	offer)
		locate_plugin
		plan "Set up AI validation workflows too?" \
			"Your settings have a Claude Platform API key, so the demo can also set up AI validation workflows: Claude checks Envoy server and Otel receiver ports, and the domains and paths teams expose on IT Web's listener. Yes does all of the steps below, without asking again."
		CONFIRM='' prompt_yes "Set up AI workflows too? [y/N] ";;
	note)
		prompt_block "AI validation workflows aren't enabled" \
			What "They can't be enabled until a Claude Platform API key is provided. Set CLAUDE_PLATFORM_WORKSPACE_API_KEY in ${ENV_FILE:-evtura.env} to an API key for a workspace of your Claude organization, then run make demo/ai. See https://evtura.ai/docs/getting-started/demo" \
			Cost "Using them costs money: your Claude account pays for every workflow run." \
			Silence "DEMO_AI=no";;
	try) try;;
	remove)
		demo_sh reset
		if [ "${SKILLS:-}" = yes ]; then delete_skills; else echo "  The skills stay on your Claude workspace; SKILLS=yes deletes them too."; fi;;
	remove-steps)
		[ -n "$(ref ai:claude-demo)$(ref wf:envoy-server-ports)$(ref wf:otel-receiver-ports)$(ref wf:web-exposure-policy)" ] \
			|| demo_sh exists > /dev/null 2>&1 || exit 0
		echo "Removing the AI workflows first, so that setting the demo up again isn't billed:"
		demo_sh reset;;
	*) sed -n '5,30p' "$0" | sed 's/^# \{0,1\}//'; exit 2;;
esac
