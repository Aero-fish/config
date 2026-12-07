#!/usr/bin/env bash
#
# Start a local LLM server (vLLM or SGLang) in an isolated Podman container.
# Run with -h for usage.

set -euo pipefail
shopt -s nullglob

# =============================================================================
# Configuration
# =============================================================================

readonly MODELS_DIR="$HOME/workspace/ai/ai_models"
readonly TEMPLATES_DIR="$HOME/.config/ai/templates"
readonly CONFIGS_DIR="$HOME/.config/ai/framework_config"

# Mount points inside the container
readonly CTR_MODEL="/model"
readonly CTR_TEMPLATES="/templates"
readonly CTR_CACHE="/root/.cache"

readonly LABEL="AI"               # marks our containers; only one runs at a time
readonly SERVED_NAME="local_model" # model name exposed by the API
readonly PORT=8000
readonly BIND_IP="127.0.0.1" # 0.0.0.0 = reachable from the LAN
readonly READY_TIMEOUT=900   # seconds to wait for /health in detached mode
readonly STOP_TIMEOUT=30     # seconds to wait for a clean shutdown with -s

# Hardening
readonly READ_ONLY=true # read-only image filesystem; false if a framework must write elsewhere
readonly PIDS_LIMIT=4096

# Internal network: containers on it have no internet access.
# If you change the subnet, remove the old network once: podman network rm ai_internal
readonly NET="ai_internal" # also the bridge interface name: max 15 characters
readonly NET_SUBNET="192.168.211.0/24"
readonly NET_GATEWAY="192.168.211.254"
readonly NET_IP="192.168.211.1"
readonly NET_MAC="44:33:22:11:00:01"

# =============================================================================
# Frameworks
# =============================================================================
# One setup_<framework> function per supported framework. It sets the image
# (the config's "# tag:" or its own default), adds framework-specific podman
# args and builds server_args. A config folder is offered only if its function
# exists. server_args order: model, config flags, then fixed flags, so a config
# can't override host, port or name. The entrypoint is set explicitly, so the
# command doesn't depend on what the image defines.

# shellcheck disable=SC2329 # called as "setup_$framework"
setup_vllm() {
    image="docker.io/vllm/vllm-openai:${tag:-latest}"
    podman_args+=(
        --env VLLM_SERVER_DEV_MODE=1          # enables sleep, prefix-cache reset, etc.
        --env VLLM_ALLOW_LONG_MAX_MODEL_LEN=1 # allow max_model_len beyond the model's default
        --env VLLM_USE_RUST_FRONTEND=1
        --entrypoint vllm
    )
    server_args=(
        serve "$CTR_MODEL"
        "${conf_args[@]}"
        --enable-sleep-mode --served-model-name "$SERVED_NAME"
        --host 0.0.0.0 --port "$PORT"
    )
}

# shellcheck disable=SC2329 # called as "setup_$framework"
setup_sglang() {
    image="docker.io/lmsysorg/sglang:${tag:-latest-runtime}"
    podman_args+=(--entrypoint sglang)
    server_args=(
        serve --model-path "$CTR_MODEL"
        "${conf_args[@]}"
        --enable-memory-saver --served-model-name "$SERVED_NAME"
        --host 0.0.0.0 --port "$PORT"
    )
}

# =============================================================================
# Helpers
# =============================================================================

show_help() {
    local me
    me="$(basename "$0")"
    cat <<EOF
Start a local LLM server (vLLM or SGLang) in an isolated Podman container.

Usage:
  $me [-d] [-n] [-u] [framework] [model]
  $me -s
  $me -h

Options:
  -d  Run detached; notify once the server answers /health
      (stops waiting after ${READY_TIMEOUT}s; the container keeps running).
  -n  Dry run: print the podman command instead of running it.
  -u  Pull the image first if the registry has a newer one
      (by default an image already on disk is used as is).
      Mostly useful for configs without a pinned tag.
  -s  Stop and remove the running model container. No other options.
  -h  Show this help.

Arguments:
  framework, model  Optional fzf queries. If exactly one entry matches,
                    it is picked without a menu, so this also works
                    without a terminal (e.g. from a keybinding).

Examples:
  $me                   pick framework and model from menus
  $me -d sglang qwen3   start detached, no menus if the match is unique
  $me -n vllm           preview the command for a vLLM model
  $me -u vllm           update the vLLM image, then start

Files:
  $CONFIGS_DIR/<framework>/<author>_<model>.conf
      Server flags in shell syntax ("#" starts a comment). The model path,
      host, port and served name are added by this script. Configs are
      trusted: \$ and backticks are expanded. Use TEMPLATE_PATH to refer
      to $TEMPLATES_DIR inside the container.
      An optional first line "# tag: <image tag>" pins the framework
      version, e.g. "# tag: v0.11.2" or "## tag:v0.11.2". Without it, the framework's default
      tag is used (latest for vllm, latest-runtime for sglang).
  $MODELS_DIR/<author>_<model>/
      Model weights. Only configs with downloaded weights are listed.

The API is served at http://$BIND_IP:$PORT/v1 as model "$SERVED_NAME".
EOF
}

log() {
    printf '%s\n' "$*" >&2
}

# Log, and show as a desktop notification if possible.
notify() {
    log "$*"
    if command -v notify-send >/dev/null; then
        notify-send "$*" 2>/dev/null || true # best effort: fails without a desktop session
    fi
}

die() {
    notify "$*"
    exit 1
}

usage_error() {
    show_help >&2
    exit 2
}

# True if a terminal is available for fzf's menu.
have_tty() {
    { : </dev/tty; } 2>/dev/null
}

# Single-choice menu over stdin; prints the choice. $2 is an optional query:
# a unique match is picked without fzf's UI, so no terminal is needed.
# Fails if cancelled (130), if nothing matches, or if the query is ambiguous
# and there is no terminal for a menu.
pick() {
    local prompt="$1" query="${2-}" matches
    if [[ -z "$query" ]]; then
        fzf --exact --reverse --no-multi --select-1 --prompt="$prompt "
        return
    fi
    matches="$(fzf --exact --filter="$query")" || true
    [[ -n "$matches" ]] || { notify "Nothing matches '$query'"; return 1; }
    if [[ "$matches" != *$'\n'* ]]; then
        printf '%s\n' "$matches"
        return
    fi
    have_tty || { notify "'$query' matches more than one entry"; return 1; }
    fzf --exact --reverse --no-multi --query="$query" --prompt="$prompt " <<<"$matches"
}

# Exit after a failed pick: quietly if the menu was cancelled, else with an error.
pick_failed() {
    if (($1 == 130)); then exit 0; fi
    exit 1
}

# IDs of all our containers, running or not.
labelled_containers() {
    podman container ls -aq --filter "label=$LABEL"
}

# Quote an argument for display only when it needs it.
fmt_arg() {
    if [[ "$1" =~ ^[[:alnum:]_./:=,@%+-]+$ ]]; then
        printf '%s' "$1"
    else
        printf '%s' "${1@Q}"
    fi
}

# =============================================================================
# Steps
# =============================================================================

parse_args() {
    local opt
    while getopts "dnush" opt; do
        case "$opt" in
        d) detach=true ;;
        n) dry_run=true ;;
        u) pull=newer ;;
        s) stop=true ;;
        h) show_help; exit 0 ;;
        *) usage_error ;;
        esac
    done
    shift $((OPTIND - 1))
    (($# <= 2)) || usage_error
    if $stop && { $detach || $dry_run || [[ "$pull" == newer ]] || (($# > 0)); }; then
        usage_error
    fi
    framework_query="${1-}"
    model_query="${2-}"
}

# A dry run only reads configs and prints, so it needs neither podman nor a GPU.
check_deps() {
    local cmd deps=()
    if ! $dry_run; then deps+=(podman); fi
    if ! $stop; then deps+=(fzf); fi
    if $detach; then deps+=(curl); fi
    for cmd in "${deps[@]}"; do
        command -v "$cmd" >/dev/null || die "Missing dependency: $cmd"
    done
    if ! $dry_run; then
        podman info >/dev/null 2>&1 || die "podman is not working (see: podman info)"
    fi
}

stop_containers() {
    local ids
    mapfile -t ids < <(labelled_containers)
    if ((${#ids[@]} == 0)); then
        notify "No container with label '$LABEL'"
        return
    fi
    podman stop --time "$STOP_TIMEOUT" "${ids[@]}" >/dev/null
    podman rm --ignore "${ids[@]}" >/dev/null
    notify "Stopped the '$LABEL' container"
}

# Both images need an NVIDIA GPU, passed through with CDI. Check for the CDI
# device, since that is what podman needs, not just for the card.
check_gpu() {
    command -v nvidia-ctk >/dev/null ||
        die "nvidia-ctk not found: install the NVIDIA Container Toolkit"
    grep -qx 'nvidia.com/gpu=all' <<<"$(nvidia-ctk cdi list 2>/dev/null)" ||
        die "No CDI spec for the GPU. Run: sudo nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml"
}

# Checks the host and creates the network. Runs before any menu, so nothing
# fails after you've chosen. Skipped in a dry run, so you can preview a config
# while a model is running or without a GPU.
prepare_host() {
    local running
    check_gpu

    running="$(podman container ls --filter "label=$LABEL" --format '{{.Names}}')"
    [[ -z "$running" ]] || die "Already running: $running (stop it with -s)"

    if command -v ss >/dev/null && [[ -n "$(ss -Hltn "sport = :$PORT")" ]]; then
        die "Port $PORT is already in use (see: ss -ltnp 'sport = :$PORT')"
    fi

    if ! podman network exists "$NET"; then
        podman network create --internal --driver=bridge \
            --subnet="$NET_SUBNET" --gateway="$NET_GATEWAY" \
            --interface-name="$NET" "$NET" >/dev/null
    fi
}

# Offers only config folders that have a setup_<framework> function.
choose_framework() {
    local path dir frameworks=()
    [[ -d "$CONFIGS_DIR" ]] || die "Config dir not found: $CONFIGS_DIR"
    for path in "$CONFIGS_DIR"/*/; do
        dir="$(basename "$path")"
        if declare -F "setup_$dir" >/dev/null; then frameworks+=("$dir"); fi
    done
    ((${#frameworks[@]} > 0)) || die "No supported framework folder in $CONFIGS_DIR"

    framework="$(printf '%s\n' "${frameworks[@]}" | pick "Choose a framework:" "$framework_query")" ||
        pick_failed $?
}

# Offers only configs whose model weights are downloaded.
choose_model() {
    local path conf configs=()
    for path in "$CONFIGS_DIR/$framework"/*.conf; do
        conf="$(basename "$path")"
        if [[ -f "$path" && -d "$MODELS_DIR/${conf%.conf}" ]]; then configs+=("$conf"); fi
    done
    ((${#configs[@]} > 0)) || die "No $framework config has a matching model in $MODELS_DIR"

    conf="$(printf '%s\n' "${configs[@]}" | pick "Choose a model:" "$model_query")" ||
        pick_failed $?
    model_id="${conf%.conf}" # "<author>_<model>"
    # ":" would split podman's -v source:target:options.
    [[ "$model_id" != *:* ]] || die "Model name must not contain ':': $model_id"
    conf_file="$CONFIGS_DIR/$framework/$conf"
}

# Sets conf_args and tag from the chosen config.
read_config() {
    local first_line

    # Parse with bash's own rules: "#" starts a comment (whole line or trailing),
    # but not inside quotes or mid-word, so JSON/URLs are safe. Newlines are
    # kept so a trailing comment ends at its own line. Configs are trusted:
    # $ and backticks in them are expanded.
    eval "conf_args=(
$(<"$conf_file")
)" # ")" on its own line, so a comment on the last config line can't hide it
    conf_args=("${conf_args[@]//TEMPLATE_PATH/$CTR_TEMPLATES}")

    # Optional first line "# tag: <image tag>": any number of "#", spaces
    # optional ("## tag:v1" works too). Being a comment, the parsing above
    # ignores it. Empty = framework default.
    tag=""
    IFS= read -r first_line <"$conf_file" || true
    if [[ "$first_line" =~ ^#+[[:space:]]*tag:[[:space:]]*(.*[^[:space:]])[[:space:]]*$ ]]; then
        tag="${BASH_REMATCH[1]}"
        [[ "$tag" =~ ^[[:alnum:]_][[:alnum:]_.-]{0,127}$ ]] || die "Invalid image tag '$tag' in $conf_file"
    fi
}

build_podman_args() {
    # Podman names allow [a-zA-Z0-9_.-] and start with a letter or digit (the
    # framework name does); replace anything else.
    container="${framework}_${model_id//[^[:alnum:]_.-]/-}"
    cache_dir="$HOME/.cache/$framework"
    podman_args=(
        run --init --pull="$pull"
        --cap-drop=all --security-opt=no-new-privileges
        --pids-limit="$PIDS_LIMIT"
        --shm-size=0 # 0 = no limit on /dev/shm (needed for tensor parallel)
        --detach-keys=ctrl-q
        --name "$container" --label "$LABEL"
        --network "$NET" --ip "$NET_IP" --mac-address "$NET_MAC"
        -p "$BIND_IP:$PORT:$PORT"
        --device nvidia.com/gpu=all
        -v "$MODELS_DIR/$model_id:$CTR_MODEL:ro"
        -v "$TEMPLATES_DIR:$CTR_TEMPLATES:ro"
        -v "$cache_dir:$CTR_CACHE"
        # No internet on this network: stop Hugging Face libraries from trying (and timing out).
        --env HF_HUB_OFFLINE=1 --env TRANSFORMERS_OFFLINE=1
        # Keep compile caches in the persistent cache volume.
        --env TRITON_CACHE_DIR="$CTR_CACHE/triton"
        --env TORCHINDUCTOR_CACHE_DIR="$CTR_CACHE/torchinductor"
        --env CUDA_CACHE_PATH="$CTR_CACHE/nv"
    )
    if $READ_ONLY; then
        # Podman keeps /tmp, /run and /dev writable. /root is a tmpfs for other
        # writes to $HOME; exec is allowed since JIT-compiled kernels load from it.
        # shellcheck disable=SC2054 # commas are tmpfs mount options
        podman_args+=(--read-only --tmpfs /root:rw,exec,nosuid,nodev)
    fi
    # Attach a terminal only if there is one (not when started from a keybinding).
    if [[ -t 0 && -t 1 ]]; then podman_args+=(-it); fi
    if $detach; then
        podman_args+=(-d) # no --rm: if startup fails, "podman logs" still works
    else
        podman_args+=(--rm)
    fi
}

# One flag per line, the image on its own line, values quoted only when needed.
print_command() {
    local nl=$' \\\n   ' out="podman" arg i
    for arg in "${podman_args[@]}"; do
        if [[ "$arg" == -* ]]; then out+="$nl"; fi
        out+=" $(fmt_arg "$arg")"
    done
    out+="$nl $(fmt_arg "$image")"
    for i in "${!server_args[@]}"; do
        arg="${server_args[i]}"
        if ((i == 0)) || [[ "$arg" == -* ]]; then out+="$nl"; fi
        out+=" $(fmt_arg "$arg")"
    done
    printf '%s\n' "$out"
}

# Removes stopped containers left by earlier detached runs (none is running).
remove_stale_containers() {
    local ids
    mapfile -t ids < <(labelled_containers)
    if ((${#ids[@]} > 0)); then podman rm "${ids[@]}" >/dev/null; fi
}

# Starts the container in the background, then waits until the server answers
# or the container dies.
run_detached() {
    local host="$BIND_IP" url state
    if [[ "$host" == 0.0.0.0 ]]; then host=127.0.0.1; fi
    url="http://$host:$PORT"

    podman "${podman_args[@]}" "$image" "${server_args[@]}" >/dev/null
    log "Waiting for $container on $url (up to ${READY_TIMEOUT}s)..." >&2
    SECONDS=0
    while ((SECONDS < READY_TIMEOUT)); do
        if curl -sf --max-time 5 -o /dev/null "$url/health"; then
            notify "$container ready at $url/v1"
            return
        fi
        state="$(podman container inspect --format '{{.State.Status}}' "$container" 2>/dev/null || true)"
        [[ "$state" == running ]] || die "$container stopped during startup, see: podman logs $container"
        sleep 2
    done
    die "$container not ready after ${READY_TIMEOUT}s; still running (see: podman logs $container, stop with -s)"
}

# =============================================================================
# Main
# =============================================================================

# State shared between the steps
detach=false dry_run=false stop=false pull=missing
framework_query="" model_query=""
framework="" model_id="" conf_file="" tag="" container="" cache_dir="" image=""
conf_args=() podman_args=() server_args=()

main() {
    parse_args "$@"
    check_deps
    if $stop; then
        stop_containers
        return
    fi

    if ! $dry_run; then prepare_host; fi
    choose_framework
    choose_model
    read_config
    build_podman_args
    "setup_$framework"

    if $dry_run; then
        print_command
        return
    fi

    mkdir -p "$TEMPLATES_DIR" "$cache_dir"
    remove_stale_containers
    if ! $detach; then
        exec podman "${podman_args[@]}" "$image" "${server_args[@]}"
    fi
    run_detached
}

main "$@"
