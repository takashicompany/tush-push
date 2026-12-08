#!/bin/bash

# stdinからJSONを読み取る
INPUT=$(cat)

# コマンドとして起動された Codex（`codex exec`。画面を持たない使い捨ての実行）からの呼び出しは通知しない。
# Claude やスクリプトが画像生成などで `codex exec` を起動すると、1回終わるごとに Stop が来て
# 通知が大量に届いてしまうため。フックを起動した Codex は祖先プロセスにいるので、数段さかのぼって見る。
is_codex_exec_ancestor() {
    local pid=$PPID depth=0 args found_codex i w
    while [ -n "$pid" ] && [ "$pid" -gt 1 ] 2>/dev/null && [ $depth -lt 8 ]; do
        args=$(ps -o args= -p "$pid" 2>/dev/null) || return 1
        # 実行ファイル名（先頭の語。node / sh 経由ならその次の語）が codex で、
        # その後の - で始まらない最初の語が exec / e なら codex exec。
        # 引数の途中に「codex exec」という文字があるだけのプロセスは対象にしない
        found_codex=0
        i=0
        for w in $args; do
            i=$((i + 1))
            if [ $found_codex -eq 1 ]; then
                case "$w" in
                    -*) continue ;;
                    exec|e) return 0 ;;
                    *) break ;;
                esac
            fi
            case "${w##*/}" in
                codex) found_codex=1 ;;
                node|bash|sh|zsh) [ $i -eq 1 ] || break ;;
                *) break ;;
            esac
        done
        pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
        depth=$((depth + 1))
    done
    return 1
}
if is_codex_exec_ancestor; then
    exit 0
fi

# コマンドとして起動された Claude Code（`claude -p` / `--print`。画面を持たない使い捨ての実行）からの呼び出しも通知しない。
# スクリプトが `claude -p` を繰り返し起動すると、1回終わるごとに Stop が来て通知が大量に届いてしまうため。
# Claude Code はフックに CLAUDE_CODE_ENTRYPOINT を渡し、画面のある起動では cli、-p では sdk-cli になる（Agent SDK も sdk-*）。
# Codex のフックでは見ない（-p の Claude から起動された Codex は値を引き継ぎうるため）。
if [ "${TUSH_PUSH_RUNTIME:-}" != "codex" ]; then
    case "${CLAUDE_CODE_ENTRYPOINT:-}" in
        sdk-*) exit 0 ;;
    esac
fi

# 認証情報の設定ファイル
CONFIG_FILE="$HOME/.config/tush-push/config.json"

# メッセージテンプレートファイル
GLOBAL_MESSAGES="$HOME/.config/tush-push/messages.json"

# 認証情報の取得（環境変数 → config.json の順で優先）
APP_TOKEN="${PUSHOVER_APP_TOKEN:-}"
USER_KEY="${PUSHOVER_USER_KEY:-}"

if [ -f "$CONFIG_FILE" ]; then
    if [ -z "$APP_TOKEN" ]; then
        APP_TOKEN=$(jq -r '.pushover_app_token // empty' "$CONFIG_FILE" 2>/dev/null)
    fi
    if [ -z "$USER_KEY" ]; then
        USER_KEY=$(jq -r '.pushover_user_key // empty' "$CONFIG_FILE" 2>/dev/null)
    fi
fi

# 送り先（環境変数 → config.json → Pushover の順で優先）
# Pushover と同じ形式で受け取れるサーバー（callsheet 等）に送るときに指定する。
PUSHOVER_API_URL_DEFAULT="https://api.pushover.net/1/messages.json"
API_URL="${TUSH_PUSH_API_URL:-}"
if [ -z "$API_URL" ] && [ -f "$CONFIG_FILE" ]; then
    API_URL=$(jq -r '.api_url // empty' "$CONFIG_FILE" 2>/dev/null)
fi
if [ -z "$API_URL" ]; then
    API_URL="$PUSHOVER_API_URL_DEFAULT"
fi

# 認証情報が未設定ならエラーを出して終了（Pushover 以外の送り先では不要）
if [ "$API_URL" = "$PUSHOVER_API_URL_DEFAULT" ] && { [ -z "$APP_TOKEN" ] || [ -z "$USER_KEY" ]; }; then
    echo "Error: Pushover credentials not configured. Use /tush-push:setup to set up." >&2
    exit 0
fi

# cwdの取得
CWD=$(echo "$INPUT" | jq -r '.cwd // .workdir // .workspace.current_dir // empty' 2>/dev/null)
if [ -z "$CWD" ]; then
    CWD="$PWD"
fi

# 真偽値を on/off/空 に正規化する
normalize_bool() {
    case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
        on|1|true|yes|enable|enabled) echo "on" ;;
        off|0|false|no|disable|disabled) echo "off" ;;
        *) echo "" ;;
    esac
}

# config.json の指定キーの配列に CWD がマッチするか（shell glob対応）
cwd_in_list() {
    local key="$1"
    [ -f "$CONFIG_FILE" ] || return 1
    local pattern
    while IFS= read -r pattern; do
        [ -n "$pattern" ] || continue
        [[ "$CWD" == $pattern ]] && return 0
    done <<EOF
$(jq -r --arg k "$key" '.[$k] // [] | .[]' "$CONFIG_FILE" 2>/dev/null)
EOF
    return 1
}

# イベント種別を取得
normalize_event() {
    case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -d ' _-')" in
        stop) echo "Stop" ;;
        permissionrequest) echo "PermissionRequest" ;;
        *) echo "" ;;
    esac
}

event_config_key() {
    case "$1" in
        Stop) echo "stop" ;;
        PermissionRequest) echo "permission_request" ;;
        *) echo "" ;;
    esac
}

normalize_runtime() {
    case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
        codex) echo "codex" ;;
        claude|claudecode|claude_code) echo "claude" ;;
        *) echo "" ;;
    esac
}

# config.json の指定パスにある真偽値を on/off/空 に正規化して返す。
# jq の `//` は false を null 同様に扱うため使わない。
config_bool() {
    local filter="$1"
    [ -f "$CONFIG_FILE" ] || return 0
    local value
    value=$(jq -r "$filter | if . == null then \"\" else . end" "$CONFIG_FILE" 2>/dev/null)
    normalize_bool "$value"
}

# プロジェクト全体の通知可否。通知すべきなら 0、抑制すべきなら 1。
should_notify_project() {
    local override
    override=$(normalize_bool "${TUSH_PUSH:-}")
    if [ "$override" = "off" ]; then return 1; fi

    # 除外リストは TUSH_PUSH=on より優先する。
    cwd_in_list "disabled_projects" && return 1
    if [ "$override" = "on" ]; then return 0; fi

    # default_enabled に従う（省略時は true = 従来どおり基本ON）
    # 注意: jq の `//` は false を null 同様に扱い false→デフォルト値に化けるため使わない。
    # キー未設定(null)・true は "基本ON"、明示的な false のときだけ "基本OFF"。
    local default_enabled="true"
    if [ -f "$CONFIG_FILE" ]; then
        if [ "$(jq -r '.default_enabled' "$CONFIG_FILE" 2>/dev/null)" = "false" ]; then
            default_enabled="false"
        fi
    fi

    if [ "$default_enabled" = "true" ]; then
        return 0
    else
        # 許可リスト方式: enabled_projects に入っているときだけ通知
        cwd_in_list "enabled_projects" && return 0
        return 1
    fi
}

HOOK_EVENT=$(echo "$INPUT" | jq -r '.hook_event_name // .hookEventName // .event // empty' 2>/dev/null)
if [ -z "$HOOK_EVENT" ]; then
    HOOK_EVENT="${TUSH_PUSH_HOOK_EVENT:-}"
fi
HOOK_EVENT=$(normalize_event "$HOOK_EVENT")
if [ -z "$HOOK_EVENT" ]; then
    exit 0
fi
EVENT_KEY=$(event_config_key "$HOOK_EVENT")

RUNTIME="${TUSH_PUSH_RUNTIME:-}"
if [ -z "$RUNTIME" ] && [ -n "${CLAUDE_PLUGIN_ROOT:-}" ]; then
    RUNTIME="claude"
fi
RUNTIME=$(normalize_runtime "$RUNTIME")
if [ -z "$RUNTIME" ]; then
    RUNTIME="codex"
fi

# runtime/event 別の通知可否。未設定なら許可、false/off なら抑制。
# notify_runtime_events.<runtime>.<event> は最も具体的な上書きとして扱う。
should_notify_runtime_event() {
    local runtime_event_setting event_setting runtime_setting
    runtime_event_setting=$(config_bool ".notify_runtime_events.$RUNTIME.$EVENT_KEY")
    if [ "$runtime_event_setting" = "on" ]; then return 0; fi
    if [ "$runtime_event_setting" = "off" ]; then return 1; fi

    event_setting=$(config_bool ".notify_events.$EVENT_KEY")
    if [ "$event_setting" = "off" ]; then return 1; fi

    runtime_setting=$(config_bool ".notify_runtimes.$RUNTIME")
    if [ "$runtime_setting" = "off" ]; then return 1; fi

    return 0
}

if ! should_notify_project; then
    exit 0
fi
if ! should_notify_runtime_event; then
    exit 0
fi

# フォルダ名を取得
FOLDER_NAME=$(basename "$CWD")

# transcript_pathを取得
TRANSCRIPT_PATH=$(echo "$INPUT" | jq -r '.transcript_path // .transcriptPath // empty' 2>/dev/null)

# ホスト名を取得
HOSTNAME_VAL=$(hostname -s 2>/dev/null || hostname)

# 使用するテンプレートファイルを決定（ローカル → グローバル → デフォルト）
LOCAL_CODEX_MESSAGES="$CWD/.codex/tush-push/messages.json"
LOCAL_CLAUDE_MESSAGES="$CWD/.claude/tush-push/messages.json"

MESSAGES_FILE=""
if [ "$RUNTIME" = "claude" ]; then
    if [ -f "$LOCAL_CLAUDE_MESSAGES" ]; then
        MESSAGES_FILE="$LOCAL_CLAUDE_MESSAGES"
    elif [ -f "$LOCAL_CODEX_MESSAGES" ]; then
        MESSAGES_FILE="$LOCAL_CODEX_MESSAGES"
    fi
else
    if [ -f "$LOCAL_CODEX_MESSAGES" ]; then
        MESSAGES_FILE="$LOCAL_CODEX_MESSAGES"
    elif [ -f "$LOCAL_CLAUDE_MESSAGES" ]; then
        MESSAGES_FILE="$LOCAL_CLAUDE_MESSAGES"
    fi
fi
if [ -z "$MESSAGES_FILE" ] && [ -f "$GLOBAL_MESSAGES" ]; then
    MESSAGES_FILE="$GLOBAL_MESSAGES"
fi

# テンプレートのキーから値を取得（イベント種別.フィールド形式）
# 引数: $1 = event key (stop / permission_request), $2 = field (title / message), $3 = default
get_template() {
    local event="$1"
    local field="$2"
    local default="$3"
    local value=""
    if [ -n "$MESSAGES_FILE" ]; then
        value=$(jq -r --arg e "$event" --arg f "$field" '.[$e][$f] // empty' "$MESSAGES_FILE" 2>/dev/null)
    fi
    if [ -z "$value" ]; then
        value="$default"
    fi
    echo "$value"
}

# プレースホルダ展開
# 引数: $1 = テンプレート文字列
expand_placeholders() {
    local template="$1"
    local result="$template"
    result="${result//\{project\}/$FOLDER_NAME}"
    result="${result//\{cwd\}/$CWD}"
    result="${result//\{response\}/$RESPONSE_TEXT}"
    result="${result//\{hostname\}/$HOSTNAME_VAL}"
    result="${result//\{event\}/$HOOK_EVENT}"
    result="${result//\{tool_name\}/$TOOL_NAME}"
    result="${result//\{tool_input\}/$TOOL_INPUT_SUMMARY}"
    echo "$result"
}

# Pushover通知を送信する関数
send_notification() {
    local title="$1"
    local message="$2"
    local response
    # Pushover 以外の送り先には、実行元（claude / codex）を source として付ける
    local extra=()
    if [ "$API_URL" != "$PUSHOVER_API_URL_DEFAULT" ]; then
        extra=(--form-string "source=$RUNTIME")
    fi
    response=$(curl -s -o /dev/null -w "%{http_code}" -m 15 \
        --form-string "token=$APP_TOKEN" \
        --form-string "user=$USER_KEY" \
        --form-string "title=$title" \
        --form-string "message=$message" \
        "${extra[@]}" \
        "$API_URL")

    if [ "$response" -ne 200 ]; then
        echo "Error: $API_URL returned HTTP $response" >&2
    fi
}

# プレースホルダ用変数の初期化
RESPONSE_TEXT=""
TOOL_NAME=""
TOOL_INPUT_SUMMARY=""

# PermissionRequest: バックグラウンドで10秒待機後に通知
if [ "$HOOK_EVENT" = "PermissionRequest" ]; then
    TOOL_NAME=$(echo "$INPUT" | jq -r '.tool_name // .toolName // empty' 2>/dev/null)
    TOOL_INPUT_SUMMARY=$(echo "$INPUT" | jq -r '.tool_input // .toolInput // {} | to_entries | map(.key + ": " + (.value | tostring)) | join(", ")' 2>/dev/null)
    TOOL_INPUT_SUMMARY=$(echo "$TOOL_INPUT_SUMMARY" | cut -c1-100)

    TITLE_TPL=$(get_template "permission_request" "title" "【承認要求】{project}")
    MESSAGE_TPL=$(get_template "permission_request" "message" "{tool_name}
{tool_input}")

    TITLE=$(expand_placeholders "$TITLE_TPL")
    MESSAGE=$(expand_placeholders "$MESSAGE_TPL")

    (
        # transcript_pathの現在の行数を記録
        INITIAL_LINES=0
        if [ -n "$TRANSCRIPT_PATH" ] && [ -f "$TRANSCRIPT_PATH" ]; then
            INITIAL_LINES=$(wc -l < "$TRANSCRIPT_PATH" | tr -d ' ')
        fi

        # 10秒待機
        sleep 10

        # 行数を再チェック
        CURRENT_LINES=0
        if [ -n "$TRANSCRIPT_PATH" ] && [ -f "$TRANSCRIPT_PATH" ]; then
            CURRENT_LINES=$(wc -l < "$TRANSCRIPT_PATH" | tr -d ' ')
        fi

        # transcript_path がない場合は状態確認できないため通知する。
        # ある場合は行数が変化していなければ通知（まだ承認待ち）。
        if [ -z "$TRANSCRIPT_PATH" ] || [ "$INITIAL_LINES" -eq "$CURRENT_LINES" ]; then
            send_notification "$TITLE" "$MESSAGE"
        fi
    ) &
    disown
    exit 0
fi

# Stop: payload の last_assistant_message を使用
RESPONSE_TEXT=$(echo "$INPUT" | jq -r '.last_assistant_message // .lastAssistantMessage // .assistant_message // "" | gsub("\\s+"; " ") | ltrimstr(" ") | .[0:100]' 2>/dev/null)
if [ -z "$RESPONSE_TEXT" ]; then
    RESPONSE_TEXT="応答が完了しました"
fi

TITLE_TPL=$(get_template "stop" "title" "【作業完了】{project}")
MESSAGE_TPL=$(get_template "stop" "message" "{response}")

TITLE=$(expand_placeholders "$TITLE_TPL")
MESSAGE=$(expand_placeholders "$MESSAGE_TPL")

send_notification "$TITLE" "$MESSAGE"

exit 0
