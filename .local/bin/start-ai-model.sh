#!/usr/bin/env bash
#
# Start a local LLM server (vLLM, SGLang or llama.cpp) in an isolated Podman container.
# Run with -h for usage. Needs bash 4.4 or newer.

set -euo pipefail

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

readonly LABEL="AI"                # marks our containers; only one runs at a time
readonly SERVED_NAME="local_model" # model name exposed by the API
readonly PORT=8000
readonly BIND_IP="127.0.0.1" # 0.0.0.0 = reachable from the LAN
readonly READY_TIMEOUT=900   # seconds to wait for /health in detached mode
readonly STOP_TIMEOUT=30     # seconds to wait for a clean shutdown with -s
# Clients must send this key (Authorization: Bearer <key>). Empty = anyone can
# connect. Taken from $AI_API_KEY if set, so the key needn't live in this file.
readonly API_KEY="${AI_API_KEY-}"
readonly MIN_DRIVER=580      # oldest driver for the default CUDA 13 images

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
# One setup_<framework> function per framework; a config folder is offered only
# if its function exists. Each sets the image (the config's "# tag:" or a
# CUDA 13 default), picks the quant, adds podman args and builds server_args
# as: model, config flags, fixed flags. The fixed flags come last so a config
# can't override host, port or name. The entrypoint is explicit, so the command
# doesn't depend on the image.
#
# WEIGHTS says which weights each framework loads: gguf (.gguf files) or hf
# (folders with a config.json). A model is offered with a framework only if its
# folder holds that kind, so a GGUF-only model goes to llama_cpp by itself.
# A framework missing here is treated as hf.

declare -Ar WEIGHTS=([vllm]=hf [sglang]=hf [llama_cpp]=gguf)

# shellcheck disable=SC2329 # called as "setup_$framework"
setup_vllm() {
    image="docker.io/vllm/vllm-openai:${tag:-latest}" # CUDA 12.9: v<version>-cu129
    choose_quant
    podman_args+=(
        --env VLLM_SERVER_DEV_MODE=1          # enables sleep, prefix-cache reset, etc.
        --env VLLM_ALLOW_LONG_MAX_MODEL_LEN=1 # allow max_model_len beyond the model's default
        --env VLLM_USE_RUST_FRONTEND=1
        --entrypoint vllm
    )
    server_args=(
        serve "$model_path" "${conf_args[@]}"
        --enable-sleep-mode --served-model-name "$SERVED_NAME"
        --host 0.0.0.0 --port "$PORT"
    )
}

# shellcheck disable=SC2329 # called as "setup_$framework"
setup_sglang() {
    image="docker.io/lmsysorg/sglang:${tag:-latest-cu130-runtime}"
    choose_quant
    podman_args+=(--entrypoint sglang)
    server_args=(
        serve --model-path "$model_path" "${conf_args[@]}"
        --enable-memory-saver --served-model-name "$SERVED_NAME"
        --host 0.0.0.0 --port "$PORT"
    )
}

# shellcheck disable=SC2329 # called as "setup_$framework"
setup_llama_cpp() {
    image="ghcr.io/ggml-org/llama.cpp:${tag:-server-cuda13}"
    choose_quant
    choose_mmproj
    podman_args+=(--entrypoint /app/llama-server)
    server_args=(
        --model "$model_path" "${conf_args[@]}" "${mmproj_args[@]}"
        --alias "$SERVED_NAME"
        --host 0.0.0.0 --port "$PORT"
    )
}

# =============================================================================
# Helpers
# =============================================================================

show_help() {
    local me="${0##*/}" key_note="none, anyone who can reach the port can connect (set AI_API_KEY to require one)"
    if [[ -n "$API_KEY" ]]; then key_note="required (Authorization: Bearer <key>)"; fi
    cat <<EOF
Start a local LLM server (vLLM, SGLang or llama.cpp) in an isolated Podman container.

Usage:
  $me [-d] [-n] [-u] [framework] [model] [quant] [-- server flags...]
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
  framework, model, quant
      Optional fzf queries. If exactly one entry matches, it is picked
      without a menu, so this also works without a terminal (e.g. from a
      keybinding). Models are offered only under frameworks that can load
      their weights: .gguf files for llama_cpp, config.json folders for
      vllm and sglang. The framework can be left out: if the first word
      matches no framework, it is the model, and the framework is detected
      from the weights (a quant query helps pick it). quant picks
      one of several quants in a model folder: a .gguf file (llama_cpp) or
      a folder with a config.json (vllm, sglang).
  -- server flags...
      One-off server flags, added after the config's flags (so they win).

Examples:
  $me                         pick everything from menus
  $me qwen4                   framework detected from the weights (GGUF -> llama_cpp)
  $me qwen4 q4_k_m            same, with a quant
  $me -d sglang qwen3         start detached, no menus if the match is unique
  $me -n vllm                 preview the command for a vLLM model
  $me -u vllm                 update the vLLM image, then start
  $me llama_cpp qwen3 q4_k_m  start a specific GGUF quant
  $me vllm qwen3 -- --max-model-len 65536
                              try a flag without editing the config

Files:
  $CONFIGS_DIR/<framework>/<author>_<model>.conf
      Server flags in shell syntax ("#" starts a comment). The model path,
      host, port, served name (and mmproj, see below) are added by this
      script. Configs are trusted: \$ and backticks are expanded. Use
      TEMPLATE_PATH to refer to $TEMPLATES_DIR inside the container.
      Whole-line comments can hold directives (not expanded):
        # tag: <image tag>   pins the framework version, e.g. v0.11.2
        # env: NAME=value    sets an environment variable in the container
                             (one per line; overrides the script's own)
      Without a tag, the default CUDA 13 tag
      is used: latest (vllm), latest-cu130-runtime (sglang), server-cuda13
      (llama_cpp). Pinned CUDA 13 tags look like v0.5.10.post1-cu130-runtime
      (sglang) and server-cuda13-b<build> (llama_cpp).
  $MODELS_DIR/<author>_<model>/
      Model weights. Only configs whose folder holds weights the framework
      can load are listed.
      A folder can hold several quants, also in subfolders, e.g. GGUFs
      (Q4_K_M, Q8_0...) next to FP8/ and NVFP4/ safetensors folders.
      llama_cpp lists .gguf files (split models by their first part, without
      mmproj, LoRA and engram files); vllm and sglang list folders with a
      config.json.
      llama_cpp adds an mmproj file if there is one (F16 preferred) unless
      the config has --mmproj <file> or --no-mmproj.

The API is served at http://$BIND_IP:$PORT/v1 as model "$SERVED_NAME".
API key: $key_note.
EOF
}

log() { printf '%s\n' "$*" >&2; }

# Log, and show as a desktop notification if possible (fails quietly without a desktop).
notify() {
    log "$*"
    if command -v notify-send >/dev/null; then notify-send "$*" 2>/dev/null || true; fi
}

die() {
    notify "$*"
    exit 1
}

usage_error() {
    show_help >&2
    exit 2
}

# choose VAR PROMPT QUERY ENTRY...
# Sets VAR to one of the entries. A unique match is picked without fzf's UI,
# so no terminal is needed. Exits quietly if the menu is cancelled, and with an
# error if nothing matches or a menu is needed but there is no terminal.
# shellcheck disable=SC2034 # choice_ is a nameref to the caller's VAR
choose() {
    local -n choice_="$1"
    local prompt="$2" query="$3" matches
    shift 3
    matches="$(printf '%s\n' "$@" | fzf --exact --filter="$query")" || (($? == 1)) || die "fzf failed"
    [[ -n "$matches" ]] || die "Nothing matches '$query'"
    if [[ "$matches" != *$'\n'* ]]; then
        choice_="$matches"
        return
    fi
    { : </dev/tty; } 2>/dev/null ||
        die "${prompt%:}: several entries${query:+ match \"$query\"}, and no terminal for a menu"
    choice_="$(fzf --exact --reverse --no-multi --query="$query" --prompt="$prompt " <<<"$matches")" ||
        exit $(($? == 130 ? 0 : 1)) # 130 = cancelled
}

# matches_any QUERY ENTRY...
# True if fzf matches the query against at least one entry.
matches_any() {
    local query="$1"
    shift
    printf '%s\n' "$@" | fzf --exact --filter="$query" >/dev/null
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
    local opt args=()
    # Everything after the first "--" is passed to the server as is.
    while (($# > 0)) && [[ "$1" != -- ]]; do
        args+=("$1")
        shift
    done
    if (($# > 0)); then
        shift
        extra_args=("$@")
    fi
    set -- "${args[@]}"

    # Options may come before, between or after the queries ("qwen4 -d").
    args=()
    while (($# > 0)); do
        OPTIND=1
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
        if (($# > 0)); then
            args+=("$1")
            shift
        fi
    done
    set -- "${args[@]}"
    (($# <= 3)) || usage_error
    if $stop && { $detach || $dry_run || [[ "$pull" == newer ]] || (($# + ${#extra_args[@]} > 0)); }; then
        usage_error
    fi
    framework_query="${1-}" model_query="${2-}" quant_query="${3-}"
}

# A dry run only reads configs and prints, so it needs neither podman nor a GPU.
check_deps() {
    local cmd deps=()
    if ! $dry_run; then deps+=(podman); fi
    if ! $stop; then deps+=(fzf); fi
    if $detach && ! $dry_run; then deps+=(curl); fi
    for cmd in "${deps[@]}"; do
        command -v "$cmd" >/dev/null || die "Missing dependency: $cmd"
    done
    if ! $dry_run; then
        podman info >/dev/null 2>&1 || die "podman is not working (see: podman info)"
    fi
}

# remove_containers [stopped]
# Stops and removes all our containers, or with "stopped" only those not
# running. Fails if there are none.
remove_containers() {
    local ids filters=(--filter "label=$LABEL")
    if [[ "${1-}" == stopped ]]; then filters+=(--filter status=created --filter status=exited); fi
    ids="$(podman container ls -aq "${filters[@]}")" || die "Could not list containers"
    [[ -n "$ids" ]] || return 1
    # shellcheck disable=SC2086 # one hex ID per line
    podman rm --force --time "$STOP_TIMEOUT" $ids >/dev/null ||
        die "Could not remove the '$LABEL' container"
}

# All images need an NVIDIA GPU, passed through with CDI. Check for the CDI
# device, since that is what podman needs, not just for the card.
check_gpu() {
    local driver
    command -v nvidia-ctk >/dev/null ||
        die "nvidia-ctk not found: install the NVIDIA Container Toolkit"
    # Here-string, not a pipe: grep -q exiting early would fail the pipe (pipefail).
    grep -qx 'nvidia.com/gpu=all' <<<"$(nvidia-ctk cdi list 2>/dev/null)" ||
        die "No CDI spec for the GPU. Run: sudo nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml"
    # Warn only: a config may pin an older CUDA 12 tag.
    driver="$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -n1)" || true
    if [[ "$driver" =~ ^([0-9]+) ]] && ((BASH_REMATCH[1] < MIN_DRIVER)); then
        log "Warning: driver $driver is older than $MIN_DRIVER, which the default CUDA 13 images need"
    fi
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

    podman network exists "$NET" ||
        podman network create --internal --driver=bridge \
            --subnet="$NET_SUBNET" --gateway="$NET_GATEWAY" \
            --interface-name="$NET" "$NET" >/dev/null ||
        die "Could not create the podman network $NET"
}

# scan_model ID
# Finds a model folder's weights with one find and caches them in quant_cache,
# one entry per line, under "gguf/ID", "hf/ID" and "mmproj/ID" (paths relative
# to the folder):
#   gguf:   .gguf files; split models by their first part (-00001-of-0000N);
#           mmproj, LoRA and separate engram (n-gram table) files are left out.
#   hf:     the model folder ("./") and its subfolders one level down, if they
#           have a config.json.
#   mmproj: vision projectors (*mmproj*.gguf).
scan_model() {
    local id="$1" path name gguf="" hf="" mmproj=""
    [[ -z "${quant_cache["hf/$id"]+set}" ]] || return 0
    while IFS= read -r path; do
        name="${path##*/}" name="${name,,}"
        if [[ "$name" == config.json ]]; then
            # At most one folder down ("./" or "fp8/"), like the old -maxdepth 2.
            if [[ "$path" != */*/* ]]; then hf+="./${path%config.json}"$'\n'; fi
        elif [[ "$name" == *mmproj* ]]; then
            mmproj+="$path"$'\n'
        elif [[ ! "$name" =~ (^|[-_.])(lora|engram)[-_.] ]] &&
            [[ ! "$name" =~ -[0-9]{5}-of-[0-9]{5}\.gguf$ || "$name" == *-00001-of-* ]]; then
            gguf+="$path"$'\n'
        fi
    done < <(find -L "$MODELS_DIR/$id" -type f \( -iname '*.gguf' -o -name config.json \) \
        -printf '%P\n' 2>/dev/null | sort)
    quant_cache["gguf/$id"]="$gguf" quant_cache["hf/$id"]="$hf" quant_cache["mmproj/$id"]="$mmproj"
}

# quants_of KIND ID ARRAY
# Sets ARRAY to the model's quants of one kind (gguf, hf or mmproj).
# shellcheck disable=SC2034 # out_ is a nameref to the caller's ARRAY
quants_of() {
    local -n out_="$3"
    scan_model "$2"
    mapfile -t out_ < <(printf '%s' "${quant_cache["$1/$2"]}")
}

# Sets entries to every "<framework>/<author>_<model>" that can be started:
# the framework has a setup_ function, the config exists and the model folder
# holds weights of the framework's kind (see WEIGHTS). Both menus use it, so a
# model with only GGUFs is never offered under vllm or sglang. Also sets
# frameworks to every framework with a setup_ function, for error messages.
find_entries() {
    local dir fw path conf
    for dir in "$CONFIGS_DIR"/*/; do
        dir="${dir%/}" fw="${dir##*/}"
        declare -F "setup_$fw" >/dev/null || continue
        frameworks+=("$fw")
        for path in "$dir"/*.conf; do
            conf="${path##*/}" conf="${conf%.conf}"
            [[ -f "$path" && -d "$MODELS_DIR/$conf" ]] || continue
            scan_model "$conf"
            [[ -n "${quant_cache["${WEIGHTS[$fw]-hf}/$conf"]}" ]] || continue
            entries+=("$fw/$conf")
        done
    done
    ((${#frameworks[@]} > 0)) || die "No supported framework folder in $CONFIGS_DIR"
    ((${#entries[@]} > 0)) ||
        die "No config in $CONFIGS_DIR has weights its framework can load in $MODELS_DIR"
}

# Offers only frameworks with at least one model they can load. If the first
# word matches no framework, the framework was left out ("$me qwen4 q4_k_m"):
# the words move over to model and quant, and choose_model detects it.
choose_framework() {
    local entry fw available=()
    local -A seen=()
    for entry in "${entries[@]}"; do
        fw="${entry%%/*}"
        if [[ -z "${seen[$fw]-}" ]]; then
            seen[$fw]=1
            available+=("$fw")
        fi
    done
    if [[ -n "$framework_query" ]] && ! matches_any "$framework_query" "${available[@]}"; then
        # A framework that exists but has nothing to load: say so, don't
        # treat its name as a model.
        if matches_any "$framework_query" "${frameworks[@]}"; then
            die "No ${framework_query} config has weights it can load in $MODELS_DIR"
        fi
        [[ -z "$quant_query" ]] || die "Nothing matches '$framework_query'"
        quant_query="$model_query" model_query="$framework_query" framework_query=""
        return
    fi
    choose framework "Choose a framework:" "$framework_query" "${available[@]}"
}

# Offers the chosen framework's models, or every model if the framework is
# still to be detected.
choose_model() {
    local entry conf models=()
    local -A seen=()
    for entry in "${entries[@]}"; do
        conf="${entry#*/}"
        [[ -z "$framework" || "${entry%%/*}" == "$framework" ]] || continue
        if [[ -z "${seen[$conf]-}" ]]; then
            seen[$conf]=1
            models+=("$conf")
        fi
    done

    choose model_id "Choose a model:" "$model_query" "${models[@]}" # "<author>_<model>"
    # ":" would split podman's -v source:target:options.
    [[ "$model_id" != *:* ]] || die "Model name must not contain ':': $model_id"
    if [[ -z "$framework" ]]; then detect_framework; fi
    conf_file="$CONFIGS_DIR/$framework/$model_id.conf"
}

# Picks the framework for model_id from those with a config for it and weights
# they can load. A quant query narrows them ("qwen4 q4_k_m" -> llama_cpp,
# "qwen4 fp8" -> vllm or sglang). A menu opens only if several remain.
detect_framework() {
    local entry fw fws=() kept=() quants=()
    for entry in "${entries[@]}"; do
        if [[ "${entry#*/}" == "$model_id" ]]; then fws+=("${entry%%/*}"); fi
    done
    if [[ -n "$quant_query" ]]; then
        for fw in "${fws[@]}"; do
            quants_of "${WEIGHTS[$fw]-hf}" "$model_id" quants
            if matches_any "$quant_query" "${quants[@]}"; then kept+=("$fw"); fi
        done
        if ((${#kept[@]} > 0)); then fws=("${kept[@]}"); fi
    fi
    choose framework "Choose a framework:" "" "${fws[@]}"
    log "Framework: $framework (detected from the weights)"
}

# Lets the user pick one of the framework's quants and sets model_path to it
# inside the container.
choose_quant() {
    local kind="${WEIGHTS[$framework]-hf}" quant quants=()
    quants_of "$kind" "$model_id" quants
    ((${#quants[@]} > 0)) || die "No $kind weights in $MODELS_DIR/$model_id"

    choose quant "Choose a quant:" "$quant_query" "${quants[@]}"
    model_path="$CTR_MODEL/${quant#./}"
    model_path="${model_path%/}"
}

# Sets mmproj_args to the vision projector nearest the chosen quant (same
# folder, then each parent, then anywhere), unless the config sets one or
# --no-mmproj. In a folder, prefers F16 (fast on any GPU) over BF16/F32.
choose_mmproj() {
    local arg file dir pick="" files=() here=()
    for arg in "${conf_args[@]}"; do
        case "$arg" in -mm | --mmproj | --mmproj=* | -mmu | --mmproj-url | --mmproj-url=* | --no-mmproj) return 0 ;; esac
    done
    quants_of mmproj "$model_id" files
    ((${#files[@]} > 0)) || return 0
    dir="${model_path#"$CTR_MODEL"/}"
    while :; do
        [[ "$dir" == */* ]] && dir="${dir%/*}" || dir=""
        here=()
        for file in "${files[@]}"; do
            if [[ "$file" == "${dir:+$dir/}${file##*/}" ]]; then here+=("$file"); fi
        done
        ((${#here[@]} > 0)) && break
        [[ -n "$dir" ]] || { here=("${files[@]}"); break; }
    done
    for file in "${here[@]}"; do
        pick="$file"
        if [[ "${file^^}" == *[!B]F16.GGUF ]]; then break; fi
    done # falls back to the last file
    mmproj_args=(--mmproj "$CTR_MODEL/$pick")
}

# Sets conf_args (config flags, then the -- flags), env_args and tag.
read_config() {
    local line value

    # Parse with bash's own rules: "#" starts a comment (whole line or trailing),
    # but not inside quotes or mid-word. Newlines are kept so a trailing comment
    # ends at its own line, and ")" gets its own line so a comment can't hide
    # it. Globbing is off, so [ ] * ? stay literal. Configs are trusted: $ and
    # backticks are expanded, but in a subshell, so a config can't change this
    # script's variables. The subshell prints "ok" first, so a parse error (no
    # output) is told apart from an empty config.
    mapfile -d '' conf_args < <(
        set -f
        eval "args=(
$(<"$conf_file")
)" && printf '%s\0' ok "${args[@]}"
    )
    [[ "${conf_args[0]-}" == ok ]] || die "Could not parse $conf_file"
    conf_args=("${conf_args[@]:1}" "${extra_args[@]}")
    conf_args=("${conf_args[@]//TEMPLATE_PATH/$CTR_TEMPLATES}")

    # Directives: whole-line comments "# tag: <value>" and "# env: NAME=value",
    # any number of "#", spaces optional. Values are taken literally.
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[[:space:]]*#+[[:space:]]*(tag|env):[[:space:]]*(.*[^[:space:]])[[:space:]]*$ ]] || continue
        value="${BASH_REMATCH[2]}"
        case "${BASH_REMATCH[1]}" in
        tag)
            [[ -z "$tag" ]] || die "More than one tag in $conf_file"
            [[ "$value" =~ ^[[:alnum:]_][[:alnum:]_.-]{0,127}$ ]] || die "Invalid image tag '$value' in $conf_file"
            tag="$value"
            ;;
        env)
            [[ "$value" =~ ^[[:alpha:]_][[:alnum:]_]*= ]] || die "Invalid env '$value' in $conf_file (want NAME=value)"
            env_args+=(--env "${value//TEMPLATE_PATH/$CTR_TEMPLATES}")
            ;;
        esac
    done <"$conf_file"
}

# Adds what every framework gets after its setup: the config's env (last, so
# it overrides the script's) and the API key (last, so a config can't drop it).
add_common_args() {
    podman_args+=("${env_args[@]}")
    if [[ -n "$API_KEY" ]]; then server_args+=(--api-key "$API_KEY"); fi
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

# One flag per line, the image and the server command on their own lines,
# values quoted only when needed, the API key hidden.
print_command() {
    local args=("${podman_args[@]}" "$image" "${server_args[@]}") image_at=${#podman_args[@]}
    local out="podman" arg prev="" i
    for i in "${!args[@]}"; do
        arg="${args[i]}"
        if [[ "$prev" == --api-key ]]; then arg="<hidden>"; fi
        if [[ "$arg" == --api-key=* ]]; then arg="--api-key=<hidden>"; fi
        if [[ "$arg" == -* ]] || ((i == image_at || i == image_at + 1)); then out+=$' \\\n   '; fi
        out+=" $(fmt_arg "$arg")"
        prev="${args[i]}"
    done
    printf '%s\n' "$out"
}

# Starts the container in the background, then waits until the server answers
# or the container dies.
run_detached() {
    local url="http://${BIND_IP/#0.0.0.0/127.0.0.1}:$PORT" state
    podman "${podman_args[@]}" "$image" "${server_args[@]}" >/dev/null ||
        die "Could not start $container"
    log "Waiting for $container on $url (up to ${READY_TIMEOUT}s)..."
    SECONDS=0
    while ((SECONDS < READY_TIMEOUT)); do
        # The header comes from stdin, so the key isn't in curl's command line.
        if curl -sf --noproxy '*' --max-time 5 -H @- -o /dev/null "$url/health" \
            <<<"${API_KEY:+Authorization: Bearer $API_KEY}"; then
            notify "$container ready at $url/v1"
            return
        fi
        state="$(podman container inspect --format '{{.State.Status}}' "$container" 2>/dev/null)" || true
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
framework_query="" model_query="" quant_query=""
declare -A quant_cache=() # scan_model's results
framework="" model_id="" model_path="" conf_file="" tag="" container="" cache_dir="" image=""
entries=() frameworks=() extra_args=() conf_args=() env_args=() mmproj_args=() podman_args=() server_args=()

main() {
    parse_args "$@"
    check_deps
    if $stop; then
        if remove_containers; then
            notify "Stopped the '$LABEL' container"
        else
            notify "No container with label '$LABEL'"
        fi
        return
    fi

    if ! $dry_run; then prepare_host; fi
    find_entries
    choose_framework
    choose_model
    read_config
    build_podman_args
    "setup_$framework"
    add_common_args

    if $dry_run; then
        print_command
        return
    fi

    mkdir -p "$TEMPLATES_DIR" "$cache_dir"
    remove_containers stopped || true # left by earlier detached runs
    if ! $detach; then
        exec podman "${podman_args[@]}" "$image" "${server_args[@]}"
    fi
    run_detached
}

main "$@"
