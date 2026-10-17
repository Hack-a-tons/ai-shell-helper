#!/usr/bin/env bash
# Translates natural language to shell commands via OpenRouter, OpenAI or Google Vertex AI.

cd "$(dirname $0)"

VERBOSE=0
DEBUG=0

# --- Parse flags ---
ARGS=()
for arg in "$@"; do
    case "$arg" in
        -v|--verbose) VERBOSE=1 ;;
        -d|--debug) DEBUG=1 ;;
        *) ARGS+=("$arg") ;;
    esac
done
set -- "${ARGS[@]}"

if [ "$DEBUG" -eq 1 ]; then
    set -x
fi

# --- Load .env ---
ENV_CONTENT=$(cat ../.env)
eval "$(echo "$ENV_CONTENT" | grep -E '^[A-Z_]+=' | sed 's/^/export /')"

AI_PROVIDER="${AI_PROVIDER:-openai}"

if [ "$VERBOSE" -eq 1 ]; then
    echo >&2 "Provider: $AI_PROVIDER"
    echo >&2 "Model: ${AI_MODEL:-${1:-gpt-4.1}}"
fi

# Validate message
if [ -z "$2" ]; then
    echo >&2 "Usage: $0 <model> <message> [working_dir] [-v]"
    exit 1
fi

# $3 is the user's working directory
WORK_DIR="${3:-$PWD}"
MESSAGE="Current directory: ${WORK_DIR}\nQuery: ${2//$'\n'/\\n}"

SYSTEM_PROMPT="You are an expert at translating natural language to shell commands for a zsh shell on macOS. Respond ONLY with a single, executable shell command. Prefer simple one-liners over multi-line scripts. Use find, sed, or mv for file operations. Never include explanations, markdown, color codes, or escape sequences. If the request is unclear or not related to shell commands, respond with 'echo Please provide a specific command request'."

# --- Extract command from response ---
extract_command() {
    local response="$1"
    local provider="$2"
    local cmd
    if command -v jq >/dev/null 2>&1; then
        if [ "$provider" = "vertex" ]; then
            cmd=$(echo "$response" | jq -r '.candidates[0].content.parts[0].text // empty' 2>/dev/null)
        else
            cmd=$(echo "$response" | jq -r '.choices[0].message.content // empty' 2>/dev/null)
        fi
    fi
    if [ -z "$cmd" ]; then
        if [ "$provider" = "vertex" ]; then
            cmd=$(echo "$response" | sed -n 's/.*"text": *"\([^"]*\)".*/\1/p' | head -1)
        else
            cmd=$(echo "$response" | sed -n 's/.*"content": *"\([^"]*\)".*/\1/p' | head -1)
        fi
    fi
    # Some chat models wrap the command in tool-call markup despite the system
    # prompt (e.g. <|tool_call_start|>[bash(command='pwd')]<|tool_call_end|>).
    # Unwrap the common shapes back to the bare command.
    if [[ "$cmd" == *"<|tool_call"* || "$cmd" == *"<tool_call"* || "$cmd" == *"<function"* ]]; then
        inner=$(echo "$cmd" | sed -n -e "s/.*command=['\"]\([^'\"]*\)['\"].*/\1/p" -e 's/.*"command": *"\([^"]*\)".*/\1/p' | head -1)
        [ -n "$inner" ] && cmd="$inner"
    fi
    echo "$cmd" | sed 's/^`//; s/`$//; s/^[[:space:]]*//; s/[[:space:]]*$//'
}

# ============================================================
# OpenAI (Azure)
# ============================================================
if [ "$AI_PROVIDER" = "openai" ]; then
    if [ -z "$OPENAI_API_KEY" ] || [ -z "$OPENAI_ENDPOINT" ]; then
        echo >&2 "Missing OPENAI_API_KEY or OPENAI_ENDPOINT in .env"
        exit 1
    fi

    MODEL="${1:-gpt-4.1}"

    if [ "$VERBOSE" -eq 1 ]; then
        echo >&2 "--- Request ---"
        echo >&2 "POST $OPENAI_ENDPOINT/openai/deployments/$MODEL/chat/completions?api-version=$AZURE_API_VERSION"
        echo >&2 "Body: {\"messages\":[{\"role\":\"system\",\"content\":\"...\"},{\"role\":\"user\",\"content\":\"$MESSAGE\"}]}"
        echo >&2 ""
    fi

    RESPONSE=$(curl -s "$OPENAI_ENDPOINT/openai/deployments/$MODEL/chat/completions?api-version=$AZURE_API_VERSION" \
        -H "Content-Type: application/json" \
        -H "api-key: $OPENAI_API_KEY" \
        -d "{\"messages\":[{\"role\":\"system\",\"content\":\"$SYSTEM_PROMPT\"},{\"role\":\"user\",\"content\":\"$MESSAGE\"}]}")

    if [ "$VERBOSE" -eq 1 ]; then
        echo >&2 "--- Response ---"
        echo >&2 "$RESPONSE"
        echo >&2 ""
    fi

    extract_command "$RESPONSE" "openai"

# ============================================================
# OpenRouter (free models, OpenAI-compatible API)
# ============================================================
elif [ "$AI_PROVIDER" = "openrouter" ]; then
    # Key resolution: OPENROUTER_API_KEY from .env wins; otherwise reuse the
    # key already stored by llm.sh in ~/.llm_config (outside this repo, so no
    # secret ever has to live in the public checkout).
    if [ -z "$OPENROUTER_API_KEY" ] && [ -f "$HOME/.llm_config" ]; then
        # shellcheck disable=SC1090
        . "$HOME/.llm_config" 2>/dev/null
        OPENROUTER_API_KEY="${OPENROUTER_API_KEY:-$OR_API_KEY}"
    fi
    if [ -z "$OPENROUTER_API_KEY" ]; then
        echo >&2 "Missing OPENROUTER_API_KEY in .env (or run '~/bin/llm.sh key add <key>' to reuse its key)"
        exit 1
    fi

    MODEL="${1:-${AI_MODEL:-openrouter/free}}"

    if [ "$VERBOSE" -eq 1 ]; then
        echo >&2 "--- Request ---"
        echo >&2 "POST https://openrouter.ai/api/v1/chat/completions (model: $MODEL)"
        echo >&2 "Body: {\"model\":\"$MODEL\",\"messages\":[{\"role\":\"system\",\"content\":\"...\"},{\"role\":\"user\",\"content\":\"$MESSAGE\"}]}"
        echo >&2 ""
    fi

    RESPONSE=$(curl -s "https://openrouter.ai/api/v1/chat/completions" \
        -H "Content-Type: application/json" \
        -H "Authorization: Bearer $OPENROUTER_API_KEY" \
        -H "HTTP-Referer: https://github.com/Hack-a-tons/ai-shell-helper" \
        -H "X-Title: ai-shell-helper" \
        -d "{\"model\":\"$MODEL\",\"messages\":[{\"role\":\"system\",\"content\":\"$SYSTEM_PROMPT\"},{\"role\":\"user\",\"content\":\"$MESSAGE\"}]}")

    if [ "$VERBOSE" -eq 1 ]; then
        echo >&2 "--- Response ---"
        echo >&2 "$RESPONSE"
        echo >&2 ""
    fi

    # Usage stats to stderr (stdout stays the bare command): serving model,
    # token counts and exact cost, explain.sh-style.
    if command -v jq >/dev/null 2>&1 && echo "$RESPONSE" | jq -e '.usage' >/dev/null 2>&1; then
        SERVING_MODEL=$(echo "$RESPONSE" | jq -r '.model // empty')
        [ -z "$SERVING_MODEL" ] && SERVING_MODEL="$MODEL"
        IN_TOKENS=$(echo "$RESPONSE" | jq -r '.usage.prompt_tokens // 0')
        OUT_TOKENS=$(echo "$RESPONSE" | jq -r '.usage.completion_tokens // 0')
        REQ_COST=$(echo "$RESPONSE" | jq -r '.usage.cost // 0')
        if [ "$REQ_COST" = "0" ]; then COST_LABEL="free"; else COST_LABEL="\$$REQ_COST"; fi
        echo >&2 "Usage (OpenRouter: exact cost):"
        echo >&2 "  $SERVING_MODEL: 1 call, $IN_TOKENS in / $OUT_TOKENS out tokens ($COST_LABEL)"
    fi

    extract_command "$RESPONSE" "openai"

# ============================================================
# Google Vertex AI (Gemini)
# ============================================================
elif [ "$AI_PROVIDER" = "vertex" ]; then
    if [ -z "$VERTEX_AI_PROJECT" ] || [ -z "$AI_MODEL" ]; then
        echo >&2 "Missing VERTEX_AI_PROJECT or AI_MODEL in .env"
        exit 1
    fi

    VERTEX_AI_LOCATION="${VERTEX_AI_LOCATION:-global}"
    GOOGLE_APPLICATION_CREDENTIALS="${GOOGLE_APPLICATION_CREDENTIALS:-.config/service-account-key.json}"

    # Resolve relative path from repo root
    if [[ "$GOOGLE_APPLICATION_CREDENTIALS" != /* ]]; then
        GOOGLE_APPLICATION_CREDENTIALS="../$GOOGLE_APPLICATION_CREDENTIALS"
    fi

    if [ ! -f "$GOOGLE_APPLICATION_CREDENTIALS" ]; then
        echo >&2 "Service account key not found: $GOOGLE_APPLICATION_CREDENTIALS"
        exit 1
    fi

    # Extract service account credentials
    CLIENT_EMAIL=$(grep '"client_email"' "$GOOGLE_APPLICATION_CREDENTIALS" | sed 's/.*: *"\(.*\)".*/\1/')
    PRIVATE_KEY=$(sed -n '/"private_key":/,/-----END PRIVATE KEY-----/p' "$GOOGLE_APPLICATION_CREDENTIALS" | sed 's/.*"private_key": *"//; s/".*//;' | sed 's/\\n/\n/g')

    # Build JWT
    now=$(date +%s)
    exp=$((now + 3600))
    header=$(printf '{"alg":"RS256","typ":"JWT"}' | base64 | tr '+/' '-_' | tr -d '=')
    payload=$(printf '{"iss":"%s","scope":"https://www.googleapis.com/auth/cloud-platform","aud":"https://oauth2.googleapis.com/token","iat":%d,"exp":%d}' "$CLIENT_EMAIL" "$now" "$exp" | base64 | tr '+/' '-_' | tr -d '=')
    signature=$(printf '%s.%s' "$header" "$payload" | openssl dgst -sha256 -sign <(echo "$PRIVATE_KEY") | base64 | tr '+/' '-_' | tr -d '=')
    assertion="${header}.${payload}.${signature}"

    if [ "$VERBOSE" -eq 1 ]; then
        echo >&2 "--- JWT ---"
        echo >&2 "Client: $CLIENT_EMAIL"
        echo >&2 ""
    fi

    # Exchange JWT for access token
    token_response=$(curl -s -X POST "https://oauth2.googleapis.com/token" \
        -d "grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Ajwt-bearer" \
        -d "assertion=$assertion")

    access_token=$(echo "$token_response" | sed -n 's/.*"access_token":"\([^"]*\)".*/\1/p')

    if [ -z "$access_token" ]; then
        echo >&2 "Failed to obtain access token"
        [ "$VERBOSE" -eq 1 ] && echo >&2 "Response: $token_response"
        exit 1
    fi

    # Call Vertex AI
    if [ "$VERTEX_AI_LOCATION" = "global" ]; then
        vertex_url="https://aiplatform.googleapis.com/v1/projects/${VERTEX_AI_PROJECT}/locations/global/publishers/google/models/${AI_MODEL}:generateContent"
    else
        vertex_url="https://${VERTEX_AI_LOCATION}-aiplatform.googleapis.com/v1/projects/${VERTEX_AI_PROJECT}/locations/${VERTEX_AI_LOCATION}/publishers/google/models/${AI_MODEL}:generateContent"
    fi

    if [ "$VERBOSE" -eq 1 ]; then
        echo >&2 "--- Request ---"
        echo >&2 "POST $vertex_url"
        echo >&2 "Body: {\"contents\":[{\"role\":\"user\",\"parts\":[{\"text\":\"$MESSAGE\"}]}],...}"
        echo >&2 ""
    fi

    RESPONSE=$(curl -s "$vertex_url" \
        -H "Content-Type: application/json" \
        -H "Authorization: Bearer $access_token" \
        -d "{
            \"contents\": [{\"role\": \"user\", \"parts\": [{\"text\": \"$MESSAGE\"}]}],
            \"systemInstruction\": {\"parts\": [{\"text\": \"$SYSTEM_PROMPT\"}]},
            \"generationConfig\": {\"temperature\": 0, \"maxOutputTokens\": 4096}
        }")

    if [ "$VERBOSE" -eq 1 ]; then
        echo >&2 "--- Response ---"
        echo >&2 "$RESPONSE"
        echo >&2 ""
    fi

    extract_command "$RESPONSE" "vertex"

else
    echo >&2 "Unknown AI_PROVIDER: $AI_PROVIDER (expected 'openrouter', 'openai' or 'vertex')"
    exit 1
fi
