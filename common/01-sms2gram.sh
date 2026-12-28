#!/bin/sh

source /opt/root/sms2gram/config.conf
INTERFACE_ID="$interface_id"
IP_ID="$id"
MESSAGE_ID="$message_id"
SMS2GRAM_DIR="/opt/root/sms2gram"
SCRIPT="sms2gram.sh"
SCRIPT_VERSION=""
USERAGENT="sms2gram/$SCRIPT_VERSION"
RCI_URL="http://127.0.0.1:79/rci"
PROJECT_URL="https://github.com/spatiumstas/sms2gram"
REMOTE_VERSION=$(curl -s "https://api.github.com/repos/spatiumstas/sms2gram/releases/latest" | grep -Po '"tag_name": "\K.*?(?=")')
RELEASE_NOTES="$PROJECT_URL/releases/tag"
MODEM_PATTERN="UsbQmi[0-9]*|UsbLte[0-9]*"
VK_API_VERSION="5.199"
SMS_FORWARD_LIMIT=335
COMMAND_RESPONSE_LIMIT=3500
SMSTOOLS3_OUTGOING_DIR="/opt/var/spool/sms/outgoing"
CURL_TIMEOUT=10

if [ "${DEBUG:-false}" = "true" ]; then
  exec 19>$LOG_FILE
  BASH_XTRACEFD=19
  set -x
fi

rci_curl() {
  if [ -n "${RCI_TOKEN:-}" ]; then
    curl -A "$USERAGENT" -H "X-Ndma-Tkn: $RCI_TOKEN" "$@"
  else
    curl -A "$USERAGENT" "$@"
  fi
}

rci() {
  local endpoint="$1"
  local body="${2:-}"
  if [ -n "$body" ]; then
    rci_curl -s --header "Content-Type: application/json" --request POST --data "$body" "$RCI_URL/"
  else
    rci_curl -s "$RCI_URL/$endpoint"
  fi
}

curl_with_proxy() {
  if [ -n "${PROXY_INTERFACE:-}" ]; then
    curl -s --max-time "$CURL_TIMEOUT" --interface "$PROXY_INTERFACE" "$@"
  elif [ -n "${PROXY_URL:-}" ]; then
    curl -s --max-time "$CURL_TIMEOUT" -x "$PROXY_URL" "$@"
  else
    curl -s --max-time "$CURL_TIMEOUT" "$@"
  fi
}

ndmc_cli() {
  unset LD_LIBRARY_PATH
  ndmc -c "$@"
}

log() {
  local message="$(date '+%Y-%m-%d %H:%M:%S') [INFO] $*"
  echo "$message" | tee -a "$LOG_FILE"
  logger -p notice -t sms2gram "$*"
}

error() {
  local message="$(date '+%Y-%m-%d %H:%M:%S') [ERROR] $*"
  echo "$message" | tee -a "$LOG_FILE"
  logger -p err -t sms2gram "$*"
}

check_rci_token() {
  [ -z "${RCI_TOKEN:-}" ] && return 0

  if rci_curl -fsS -o /dev/null \
    -H "Accept: application/json" \
    "$RCI_URL/whoami"; then
    return 0
  fi

  error "Токен RCI недействителен или отозван."
}

escape_html() {
  printf '%s' "$1" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g; s/"/\&quot;/g'
}

register_send_failure() {
  local channel="$1"
  local reason="$2"
  local retry_count="$3"
  local max_retries="$4"
  local retry_delay="$5"

  error "Ошибка отправки в $channel: $reason" >&2
  retry_count=$((retry_count + 1))
  if [ $retry_count -lt $max_retries ]; then
    log "Повторная попытка отправки через $retry_delay секунд... (попытка $retry_count из $max_retries)" >&2
    sleep $retry_delay
  fi

  printf '%s' "$retry_count"
}

get_sms_data() {
  ndmc_cli sms "$INTERFACE_ID" list id "$MESSAGE_ID" 2>/dev/null
}

get_model() {
  rci "show/version" | grep -o '"description": "[^"]*"' | cut -d'"' -f4 2>/dev/null
}

set_header() {
  local iface="${1:-$INTERFACE_ID}"
  local model modem_description
  model=$(get_model)
  model=${model:-"[Unknown Model]"}
  modem_description=$(get_modem_description "$iface")
  if [ -n "$modem_description" ]; then
    printf "%s | %s" "$model" "$modem_description"
  else
    printf "%s" "$model"
  fi
}

build_notification_message() {
  local sender="$1"
  local timestamp="$2"
  local text="$3"
  local iface="$4"
  local style="${5:-plain}"
  local layout="${6:-normal}"
  local command_response="${7:-}"
  local model="🤖"
  local sender_label="📨"
  local date_label="📅"
  local text_label="💬"
  local response_label="➡️"
  local header

  if [ -z "$sender" ] && [ -z "$timestamp" ]; then
    printf '%s' "$text"
    return
  fi

  if [ "$style" = "telegram_html" ]; then
    model="<tg-emoji emoji-id='5258093637450866522'>🤖</tg-emoji>"
    sender_label="<tg-emoji emoji-id='5256143829672672750'>📨</tg-emoji>"
    date_label="<tg-emoji emoji-id='5258105663359294787'>📅</tg-emoji>"
    text_label="<tg-emoji emoji-id='5260535596941582167'>💬</tg-emoji>"
    if [ "$layout" = "compact-command" ]; then
      response_label="<tg-emoji emoji-id='5258215850745275216'>➡️</tg-emoji>"
    fi
  fi

  header=$(set_header "$iface")
  if [ "$style" = "telegram_html" ]; then
    header=$(escape_html "$header")
  fi
  printf '%s %s\n\n' "$model" "$header"

  if [ "$layout" = "compact-command" ]; then
    printf '%s %s\n%s %s\n%s %s' \
      "$sender_label" "$sender" \
      "$date_label" "$timestamp" \
      "$text_label" "$text"
    if [ -n "$command_response" ]; then
      command_response=$(printf '%s' "$command_response" | sed '1s/^[[:space:]]*//')
      printf '\n\n%s%s' "$response_label" "$command_response"
    fi
  else
    printf '%s %s\n%s %s\n\n%s %s' \
      "$sender_label" "$sender" \
      "$date_label" "$timestamp" \
      "$text_label" "$text"
  fi
}

is_at_command() {
  local text="$1"
  echo "$text" | grep -Eiq '^[[:space:]]*at='
}

is_cli_command() {
  local text="$1"
  echo "$text" | grep -Eiq '^[[:space:]]*cli='
}

send_at_command() {
  local iface="$1"
  local text="$2"
  local output=""
  local rc
  local reply
  local cmd

  if [ "${AT_COMMANDS_ENABLED:-false}" != "true" ]; then
    return 1
  fi

  cmd=$(printf '%s' "$text" | sed 's/^[[:space:]]*[aA][tT]=[[:space:]]*//; s/[[:space:]]*$//')
  if [ -z "$cmd" ]; then
    log "Получена пустая AT-команда."
    return 1
  fi

  log "Получена AT-команда: $cmd"
  delete_sms
  output=$(ndmc_cli interface "$iface" tty send "$cmd" 2>&1 | sanitize_command_output)
  output=$(truncate_command_response "$output")
  reply=$(printf "AT-команда: %s\nИнтерфейс: %s" "$cmd" "$iface")
  send_notification "$sender" "$timestamp" "$reply" "$iface" "compact-command" "$output"
  rc=$?
  if [ $rc -ne 0 ]; then
    local at_json pending_text
    pending_text=$(printf "AT-команда: %s\nИнтерфейс: %s" "$cmd" "$iface")
    at_json=$(jq -n --arg sender "$sender" --arg timestamp "$timestamp" --arg text "$pending_text" \
      --arg layout "compact-command" --arg response "$output" \
      '{"sender": $sender, "timestamp": $timestamp, "text": $text, "notification_layout": $layout, "notification_response": $response}')
    save_pending_message "$at_json"
  fi
  return 0
}

send_cli_command() {
  local iface="$1"
  local text="$2"
  local output=""
  local rc
  local reply
  local cmd

  if [ "${CLI_COMMANDS_ENABLED:-0}" != "1" ] && [ "${CLI_COMMANDS_ENABLED:-0}" != "2" ]; then
    return 1
  fi

  cmd=$(printf '%s' "$text" | sed 's/^[[:space:]]*[cC][lL][iI]=[[:space:]]*//; s/[[:space:]]*$//')
  if [ -z "$cmd" ]; then
    log "Получена пустая CLI-команда."
    return 1
  fi

  log "Получена CLI-команда: $cmd"
  delete_sms
  output=$(ndmc_cli "$cmd" 2>&1 | sanitize_command_output)
  if [ "${CLI_COMMANDS_ENABLED:-0}" = "2" ]; then
    log "Сохраняю конфигурацию после выполнения CLI-команды."
    ndmc_cli "system configuration save" >/dev/null 2>&1
  fi
  output=$(truncate_command_response "$output")

  reply=$(printf "CLI-команда: %s" "$cmd")
  send_notification "$sender" "$timestamp" "$reply" "$iface" "compact-command" "$output"
  rc=$?
  if [ $rc -ne 0 ]; then
    local cli_json pending_text
    pending_text=$(printf "CLI-команда: %s" "$cmd")
    cli_json=$(jq -n --arg sender "$sender" --arg timestamp "$timestamp" --arg text "$pending_text" \
      --arg layout "compact-command" --arg response "$output" \
      '{"sender": $sender, "timestamp": $timestamp, "text": $text, "notification_layout": $layout, "notification_response": $response}')
    save_pending_message "$cli_json"
  fi
  return 0
}

get_modem_description() {
  local iface="${1:-$INTERFACE_ID}"
  if [ -z "$iface" ]; then
    echo ""
    return
  fi
  rci "show/interface/$iface" | grep -o '"description": "[^"]*"' | cut -d'"' -f4 2>/dev/null
}

get_sim_status() {
  local result=""
  local attempts=0
  local max_attempts=5

  while [ $attempts -lt $max_attempts ] && [ -z "$result" ]; do
    attempts=$((attempts + 1))
    result=$(rci "show/interface/$IP_ID" | jq -r '.sim // empty' | head -n1)
    if [ -z "$result" ] && [ $attempts -lt $max_attempts ]; then
      sleep 5
    fi
  done
  result=$(printf '%s' "$result" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
  echo "$result"
}

format_timestamp() {
  local raw="$1"
  local mon_name day time year mon hh mm ss
  local y2 m2 d2 t2

  if [ -z "$raw" ]; then
    return
  fi

  if printf '%s' "$raw" | grep -Eq '^[0-9]{2}-[0-9]{2}-[0-9]{2}[[:space:]][0-9]{2}:[0-9]{2}(:[0-9]{2})?$'; then
    y2=$(printf '%s' "$raw" | cut -d' ' -f1 | cut -d'-' -f1)
    m2=$(printf '%s' "$raw" | cut -d' ' -f1 | cut -d'-' -f2)
    d2=$(printf '%s' "$raw" | cut -d' ' -f1 | cut -d'-' -f3)
    t2=$(printf '%s' "$raw" | cut -d' ' -f2)
    printf '%s.%s.%s %s\n' "$d2" "$m2" "$y2" "$t2"
    return
  fi

  set -- $raw
  mon_name="$2"
  day="$3"
  time="$4"
  year="$5"

  case "$mon_name" in
  Jan) mon="01" ;;
  Feb) mon="02" ;;
  Mar) mon="03" ;;
  Apr) mon="04" ;;
  May) mon="05" ;;
  Jun) mon="06" ;;
  Jul) mon="07" ;;
  Aug) mon="08" ;;
  Sep) mon="09" ;;
  Oct) mon="10" ;;
  Nov) mon="11" ;;
  Dec) mon="12" ;;
  *) mon="" ;;
  esac

  day=$(printf '%s' "$day" | sed 's/^[[:space:]]*//')
  hh=${time%%:*}
  mm=${time#*:}
  ss=${mm#*:}
  mm=${mm%%:*}

  if [ -z "$hh" ] || [ -z "$mm" ] || [ -z "$mon" ]; then
    echo "$raw"
    return
  fi

  printf '%02d.%s.%s %s:%s:%s\n' "$day" "$mon" "$year" "$hh" "$mm" "$ss"
}

mark_sms_read() {
  if [ -z "$INTERFACE_ID" ] || [ -z "$MESSAGE_ID" ]; then
    return
  fi
  rci "" "[{\"sms\":{\"read\":[{\"interface\":\"$INTERFACE_ID\",\"id\":\"$MESSAGE_ID\"}]}}]" >/dev/null 2>&1
}

delete_sms() {
  if [ -z "$INTERFACE_ID" ] || [ -z "$MESSAGE_ID" ]; then
    return
  fi
  rci "" "[{\"sms\":{\"delete\":[{\"interface\":\"$INTERFACE_ID\",\"id\":\"$MESSAGE_ID\"}]}}]" >/dev/null 2>&1
}

check_sim_card() {
  if [ "${REBOOT_SIM_IF_INVALID:-0}" = "0" ] || [ -z "$IP_ID" ]; then
    return
  fi

  local sim_status=$(get_sim_status)
  if printf '%s' "$sim_status" | grep -Eq '^(NOT_INSERTED|INVALID)$'; then

    if [ "${REBOOT_SIM_IF_INVALID:-0}" = "1" ]; then
      error "Статус SIM-карты $sim_status. Перезагружаю модем..."
      rci "" "[{\"interface\":{\"usb\":{\"power-cycle\":{\"pause\":2000}},\"name\":\"$IP_ID\"}}]" >/dev/null 2>&1
    elif [ "${REBOOT_SIM_IF_INVALID:-0}" = "2" ]; then
      error "Статус SIM-карты $sim_status. Перезагружаю роутер..."
      rci "" "[{\"system\":{\"reboot\":{}}}]" >/dev/null 2>&1
    fi
    exit
  fi
}

check_black_list() {
  local sender="$1"
  local normalized

  normalized=$(printf '%s' "$BLACK_LIST" |
    tr ',' '\n' |
    sed 's/^[ \t]*//;s/[ \t]*$//' |
    sed '/^$/d')

  if [ -z "$normalized" ]; then
    return
  fi

  if printf '%s\n' "$normalized" | grep -Fx -- "$sender" >/dev/null 2>&1; then
    log "Отправитель $sender в чёрном списке. Удаляю SMS и пропускаю отправку уведомления."
    delete_sms
    exit
  fi
}

check_white_list() {
  local sender="$1"
  local normalized

  normalized=$(printf '%s' "$WHITE_LIST" |
    tr ',' '\n' |
    sed 's/^[ \t]*//;s/[ \t]*$//' |
    sed '/^$/d')

  if [ -z "$normalized" ]; then
    return
  fi

  if ! printf '%s\n' "$normalized" | grep -Fx -- "$sender" >/dev/null 2>&1; then
    log "Отправитель $sender не в белом списке. Пропускаю отправку уведомления."
    exit
  fi
}

check_text_black_list() {
  local text="$1"
  local normalized

  normalized=$(printf '%s' "$TEXT_BLACK_LIST" |
    tr ',' '\n' |
    sed 's/^[ \t]*//;s/[ \t]*$//' |
    sed '/^$/d')

  if [ -z "$normalized" ]; then
    return
  fi

  while IFS= read -r pattern; do
    if echo "$text" | grep -Fqi -- "$pattern"; then
      log "Текст сообщения соответствует чёрному списку по шаблону '$pattern'. Удаляю SMS и пропускаю отправку уведомления."
      delete_sms
      exit
    fi
  done <<EOF
$normalized
EOF
}

check_text_white_list() {
  local text="$1"
  local normalized

  normalized=$(printf '%s' "$TEXT_WHITE_LIST" |
    tr ',' '\n' |
    sed 's/^[ \t]*//;s/[ \t]*$//' |
    sed '/^$/d')

  if [ -z "$normalized" ]; then
    return
  fi

  while IFS= read -r pattern; do
    if echo "$text" | grep -Fqi -- "$pattern"; then
      return 0
    fi
  done <<EOF
$normalized
EOF
  return 1
}

check_reboot_key() {
  local text="$1"

  if [ -n "${REBOOT_KEY:-}" ] && echo "$text" | grep -Fqi -- "$REBOOT_KEY"; then
    log "Обнаружено слово "$text". Удаляю SMS и ухожу в перезагрузку."
    delete_sms
    rci "" "[{\"system\":{\"reboot\":{}}}]" >/dev/null 2>&1
    exit
  fi
}

clean_log() {
  local max_size=524288

  if [ ! -f "$LOG_FILE" ]; then
    touch "$LOG_FILE"
  fi

  local current_size=$(wc -c <"$LOG_FILE")
  if [ $current_size -gt $max_size ]; then
    sed -i '1,100d' "$LOG_FILE"
    log "Лог-файл был обрезан на первые 100 строк."
  fi
}

parse_sms() {
  local sms_data="$1"
  local sender timestamp text

  sender=$(echo "$sms_data" | awk '/from:/ {print $2}')
  timestamp=$(echo "$sms_data" | awk '/timestamp:/ {print substr($0, index($0,$2))}')
  text=$(echo "$sms_data" | awk '
        BEGIN {text=""; in_text_section=0}
        /text:/ {
            text=substr($0, index($0,$2))
            in_text_section=1
            next
        }
        /^[[:space:]]+/ {
            if (in_text_section) {
                text=text " " $0
            }
            next
        }
        END {
            gsub(/[[:space:]]+/, " ", text)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", text)
            print text
        }')

  jq -n --arg sender "$sender" --arg timestamp "$timestamp" --arg text "$text" \
    '{"sender": $sender, "timestamp": $timestamp, "text": $text}'
}

parse_smstools3() {
  local sms_file="$1"
  local sender timestamp text

  sender=$(grep -m1 '^From:' "$sms_file" | sed 's/^From:[[:space:]]*//')
  timestamp=$(grep -m1 '^Received:' "$sms_file" | sed 's/^Received:[[:space:]]*//')
  timestamp=$(format_timestamp "$timestamp")
  text=$(sed -e '1,/^$/d' "$sms_file")

  jq -n --arg sender "$sender" --arg timestamp "$timestamp" --arg text "$text" \
    '{"sender": $sender, "timestamp": $timestamp, "text": $text}'
}

is_ipk_installed() {
  [ -n "$(opkg status "$1" 2>/dev/null)" ]
}

process_incoming_message() {
  local sender="$1"
  local timestamp="$2"
  local text="$3"
  local sms_json="$4"
  local finalize_on_success="${5:-0}"
  local process_commands="${6:-0}"

  if [ -z "$text" ]; then
    error "Получено пустое или несуществующее сообщение"
    return
  fi

  log "Получено сообщение от $sender: $text"

  check_black_list "$sender"
  check_white_list "$sender"

  if [ "$process_commands" = "1" ]; then
    if is_cli_command "$text" && send_cli_command "$INTERFACE_ID" "$text"; then
      return
    fi
    if is_at_command "$text" && send_at_command "$INTERFACE_ID" "$text"; then
      return
    fi
  fi

  check_text_black_list "$text"
  if ! check_text_white_list "$text"; then
    log "Текст сообщения не соответствует белому списку. Удаляю SMS и пропускаю отправку уведомления."
    delete_sms
    exit
  fi
  check_reboot_key "$text"

  if ! send_notification "$sender" "$timestamp" "$text"; then
    if has_active_notifier; then
      save_pending_message "$sms_json"
    fi
  elif [ "$finalize_on_success" = "1" ]; then
    finalize_delivery
  fi
}

handle_smstools3() {
  local sms_file="$1"
  local sms_json sender text timestamp

  if [ ! -f "$sms_file" ]; then
    error "smstools3: Файл сообщения не найден: $sms_file"
    return
  fi

  sms_json=$(parse_smstools3 "$sms_file")
  if [ -z "$sms_json" ]; then
    error "smstools3: Ошибка парсинга файла: $sms_file"
    return
  fi

  sender=$(echo "$sms_json" | jq -r '.sender')
  text=$(echo "$sms_json" | jq -r '.text')
  timestamp=$(echo "$sms_json" | jq -r '.timestamp')

  process_incoming_message "$sender" "$timestamp" "$text" "$sms_json" "0"
}

is_telegram_enabled() {
  [ -n "${BOT_TOKEN:-}" ] && [ -n "${CHAT_ID:-}" ]
}

is_vk_enabled() {
  [ -n "${VK_TOKEN:-}" ] && [ -n "${VK_CHAT_ID:-}" ]
}

is_sms_forward_enabled() {
  [ -n "${SMS_FORWARD_TO:-}" ]
}

is_ntfy_enabled() {
  [ -n "${NTFY_URL:-}" ]
}

text_len_chars() {
  local text="$1"
  printf '%s' "$text" | jq -R -s 'explode | length'
}

truncate_text_chars() {
  local text="$1"
  local max_chars="$2"
  printf '%s' "$text" | jq -R -r -s --argjson n "$max_chars" 'explode | .[:$n] | implode'
}

sanitize_command_output() {
  local esc
  esc=$(printf '\033')
  sed "s|${esc}\[[0-9;?]*[A-Za-z]||g" |
    tr -d '\000-\010\013\014\016-\037\177'
}

truncate_command_response() {
  local text="$1"
  local text_length

  text_length=$(text_len_chars "$text")
  if [ "$text_length" -gt "$COMMAND_RESPONSE_LIMIT" ]; then
    log "Ответ команды обрезан до $COMMAND_RESPONSE_LIMIT символов." >&2
    truncate_text_chars "$text" "$COMMAND_RESPONSE_LIMIT"
  else
    printf '%s' "$text"
  fi
}

has_active_notifier() {
  is_telegram_enabled || is_vk_enabled || is_sms_forward_enabled || is_ntfy_enabled
}

finalize_delivery() {
  if [ "${MARK_READ_MESSAGE_AFTER_SEND:-false}" = "true" ] && [ -n "$INTERFACE_ID" ] && [ -n "$MESSAGE_ID" ]; then
    mark_sms_read
  fi
  if [ "${DELETE_MESSAGE_AFTER_SEND:-false}" = "true" ] && [ -n "$INTERFACE_ID" ] && [ -n "$MESSAGE_ID" ]; then
    delete_sms
  fi
}

version_to_number() {
  local ver="$1"
  local a b c d

  set -- $(printf '%s' "$ver" | sed 's/[^0-9]/ /g')
  a=${1:-0}; b=${2:-0}; c=${3:-0}; d=${4:-0}
  printf '%d' "$(( (a * 16777216) + (b * 65536) + (c * 256) + d ))"
}

is_update_available() {
  local local_num remote_num

  if [ -z "$SCRIPT_VERSION" ] || [ -z "$REMOTE_VERSION" ]; then
    return 1
  fi

  local_num=$(version_to_number "$SCRIPT_VERSION")
  remote_num=$(version_to_number "$REMOTE_VERSION")
  [ "$remote_num" -gt "$local_num" ]
}

get_release_keyboard() {
  local update_button_text

  if ! is_update_available; then
    return 0
  fi

  if [ "${AUTO_UPDATE:-true}" = "true" ]; then
    update_button_text="Что нового в версии $REMOTE_VERSION"
  else
    update_button_text="Доступно обновление $REMOTE_VERSION"
  fi

  jq -cn \
    --arg update_button_text "$update_button_text" \
    --arg url "$RELEASE_NOTES/$REMOTE_VERSION" \
    --arg project_url "$PROJECT_URL" \
    '{inline_keyboard: [
      [{
        text: "Поставить звезду",
        icon_custom_emoji_id: "5258185631355378853",
        url: $project_url
      }],
      [{
        text: $update_button_text,
        icon_custom_emoji_id: "5424818078833715060",
        style: "primary",
        url: $url
      }]
    ]}'
}

send_to_telegram() {
  local sender="$1"
  local timestamp="$2"
  local text="$3"
  local iface="$4"
  local layout="${5:-normal}"
  local command_response="${6:-}"
  local escaped_sender escaped_timestamp escaped_text escaped_response
  local message reply_markup
  local retry_count=0
  local max_retries=3
  local retry_delay=5

  escaped_sender=$(escape_html "$sender")
  escaped_timestamp=$(escape_html "$timestamp")
  escaped_text=$(escape_html "$text")
  escaped_response=$(escape_html "$command_response")
  message=$(build_notification_message "$escaped_sender" "$escaped_timestamp" "$escaped_text" "$iface" "telegram_html" "$layout" "$escaped_response")
  reply_markup=$(get_release_keyboard)

  local chat_id="${CHAT_ID%%_*}"
  local topic_id="${CHAT_ID#*_}"

  if [ "$chat_id" = "$CHAT_ID" ]; then
    topic_id=""
  fi

  local payload
  if [ -n "$topic_id" ]; then
    payload=$(jq -n --arg text "$message" --argjson chat_id "$chat_id" --argjson topic_id "$topic_id" \
      '{chat_id: $chat_id, message_thread_id: $topic_id, parse_mode: "HTML", text: $text}')
  else
    payload=$(jq -n --arg text "$message" --argjson chat_id "$CHAT_ID" \
      '{chat_id: $chat_id, parse_mode: "HTML", text: $text}')
  fi

  if [ -n "$reply_markup" ]; then
    payload=$(printf '%s' "$payload" | jq --argjson reply_markup "$reply_markup" \
      '. + {reply_markup: $reply_markup}')
  fi

  while [ $retry_count -lt $max_retries ]; do
    local response
    local reason=""
    response=$(curl_with_proxy -X POST "https://api.telegram.org/bot$BOT_TOKEN/sendMessage" \
      -H "Content-Type: application/json" \
      -d "$payload")

    if [ -z "$response" ]; then
      reason="Пустой ответ сервера, проверьте подключение к интернету, или задайте PROXY_INTERFACE/PROXY_URL"
    elif echo "$response" | grep -q '"ok":true'; then
      log "Сообщение от $sender отправлено в Telegram."
      return 0
    else
      reason="$response"
    fi

    if [ -n "$reason" ]; then
      retry_count=$(register_send_failure "Telegram" "$reason" "$retry_count" "$max_retries" "$retry_delay")
    fi
  done

  return 1
}

send_to_vk() {
  local sender="$1"
  local timestamp="$2"
  local text="$3"
  local iface="$4"
  local layout="${5:-normal}"
  local command_response="${6:-}"
  local peer_id
  local retry_count=0
  local max_retries=3
  local retry_delay=5
  local message

  peer_id=$(printf '%s' "${VK_CHAT_ID:-}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
  if ! printf '%s' "$peer_id" | grep -Eq '^[0-9]+$'; then
    error "Некорректный VK_CHAT_ID='${VK_CHAT_ID:-}'."
    return 2
  fi

  message=$(build_notification_message "$sender" "$timestamp" "$text" "$iface" "plain" "$layout" "$command_response")

  while [ $retry_count -lt $max_retries ]; do
    local response
    local reason=""

    response=$(curl_with_proxy -X POST "https://api.vk.com/method/messages.send" \
      --data-urlencode "access_token=$VK_TOKEN" \
      --data-urlencode "v=$VK_API_VERSION" \
      --data-urlencode "peer_id=$peer_id" \
      --data-urlencode "random_id=0" \
      --data-urlencode "message=$message")

    if [ -z "$response" ]; then
      reason="Пустой ответ сервера, проверьте подключение к интернету."
    elif echo "$response" | jq -e '.response' >/dev/null 2>&1; then
      log "Сообщение от $sender отправлено VK."
      return 0
    else
      reason="$response"
    fi

    if [ -n "$reason" ]; then
      retry_count=$(register_send_failure "VK" "$reason" "$retry_count" "$max_retries" "$retry_delay")
    fi
  done

  return 1
}

send_to_ntfy() {
  local sender="$1"
  local timestamp="$2"
  local text="$3"
  local iface="$4"
  local layout="${5:-normal}"
  local command_response="${6:-}"
  local retry_count=0
  local max_retries=3
  local retry_delay=5
  local message response

  if [ -z "${NTFY_URL:-}" ]; then
    return 2
  fi

  message=$(build_notification_message "$sender" "$timestamp" "$text" "$iface" "plain" "$layout" "$command_response")

  while [ $retry_count -lt $max_retries ]; do
    local reason=""
    response=$(curl_with_proxy -X POST -d "$message" "$NTFY_URL")

    if [ -z "$response" ]; then
      reason="Пустой ответ сервера, проверьте подключение к интернету."
    elif echo "$response" | jq -e '.id and .topic' >/dev/null 2>&1; then
      log "Сообщение от $sender отправлено в ntfy."
      return 0
    else
      reason="$response"
    fi

    if [ -n "$reason" ]; then
      retry_count=$(register_send_failure "ntfy" "$reason" "$retry_count" "$max_retries" "$retry_delay")
    fi
  done

  return 1
}

send_to_sms_forward() {
  local sender="$1"
  local timestamp="$2"
  local text="$3"
  local iface="$4"
  local layout="${5:-normal}"
  local command_response="${6:-}"
  local to
  local sms_iface
  local base_message
  local message_len
  local message
  local payload
  local single_line_message
  local single_line_tried=0
  local response
  local http_code
  local body
  local retry_count=0
  local max_retries=3
  local retry_delay=5
  local queue_ts
  local queue_file

  to=$(printf '%s' "${SMS_FORWARD_TO:-}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
  if [ -z "$to" ]; then
    return 2
  fi

  sms_iface="${iface:-$INTERFACE_ID}"

  if [ "$SMS_FORWARD_BACKEND" != "smstools3" ] && [ -z "$sms_iface" ]; then
    if [ -z "$sender" ] && [ -z "$timestamp" ]; then
      return 0
    fi
    error "Не получен интерфейс модема для SMS-переадресации."
    return 2
  fi

  base_message=$(build_notification_message "$sender" "$timestamp" "$text" "$sms_iface" "plain" "$layout" "$command_response")
  message=$(printf '%s' "$base_message" | jq -R -r -s \
    'explode | map(select(. != 65279 and (. >= 32 or . == 9 or . == 10 or . == 13) and (. < 127 or . > 159))) | implode')
  message_len=$(printf '%s' "$message" | jq -R -s 'explode | map(if . > 65535 then 2 else 1 end) | add // 0')
  if [ "$message_len" -gt "$SMS_FORWARD_LIMIT" ]; then
    message=$(printf '%s' "$message" | jq -R -r -s --argjson n "$SMS_FORWARD_LIMIT" \
      'explode | reduce .[] as $c ({len: 0, done: false, out: []}; if .done then . else ($c | if . > 65535 then 2 else 1 end) as $w | if .len + $w <= $n then {len: (.len + $w), done: false, out: (.out + [$c])} else .done = true end end) | .out | implode')
    log "SMS-переадресация: сообщение обрезано до $SMS_FORWARD_LIMIT символов."
  fi

  if [ "$SMS_FORWARD_BACKEND" = "smstools3" ]; then
    if ! mkdir -p "$SMSTOOLS3_OUTGOING_DIR" >/dev/null 2>&1; then
      error "smstools3: Не удалось создать каталог очереди: $SMSTOOLS3_OUTGOING_DIR"
      return 1
    fi

    queue_ts=$(date '+%Y%m%d%H%M%S')
    queue_file="$SMSTOOLS3_OUTGOING_DIR/${queue_ts}_$$.queue"

    if cat >"$queue_file" <<EOF
To: $to
Alphabet: UTF

$message
EOF
    then
      if [ -n "$sender" ]; then
        log "smstools3: Сообщение от $sender добавлено в очередь: $queue_file"
      else
        log "smstools3: Сообщение добавлено в очередь: $queue_file"
      fi
      return 0
    fi

    error "smstools3: Ошибка SMS-переадресации: не удалось записать $queue_file"
    return 1
  fi

  payload=$(jq -n --arg iface "$sms_iface" --arg to "$to" --arg message "$message" \
    '[{"sms":{"send":{"interface":$iface,"to":$to,"message":$message}}}]')

  while [ $retry_count -lt $max_retries ]; do
    local reason=""
    response=$(rci_curl -sS -w '\n%{http_code}' --header "Content-Type: application/json" --request POST --data "$payload" "$RCI_URL/" 2>&1)
    http_code=$(printf '%s' "$response" | tail -n 1)
    body=$(printf '%s' "$response" | sed '$d')

    if [ "$single_line_tried" -eq 0 ] && echo "$body" | grep -qi 'invalid argument'; then
      single_line_tried=1
      single_line_message=$(printf '%s' "$message" | tr '\r' '\n' | awk 'length($0) { printf "%s%s", (sep ? " " : ""), $0; sep=1 }')
      if [ "$single_line_message" != "$message" ]; then
        payload=$(jq -n --arg iface "$sms_iface" --arg to "$to" --arg message "$single_line_message" \
          '[{"sms":{"send":{"interface":$iface,"to":$to,"message":$message}}}]')
        continue
      fi
    fi

    if [ -z "$body" ]; then
      reason="Пустой ответ RCI (HTTP ${http_code:-unknown})"
    elif [ "$http_code" != "200" ] || echo "$body" | grep -qi 'error'; then
      reason="HTTP ${http_code:-unknown}: $body"
    else
      log "Сообщение от $sender переслано на $to через $sms_iface."
      return 0
    fi

    retry_count=$(register_send_failure "SMS-переадресация" "$reason" "$retry_count" "$max_retries" "$retry_delay")
  done

  return 1
}

send_to_channel() {
  local enabled_fn="$1"
  local sender_fn="$2"
  local sender="$3"
  local timestamp="$4"
  local text="$5"
  local iface="$6"
  local layout="${7:-normal}"
  local command_response="${8:-}"

  if "$enabled_fn"; then
    attempted=$((attempted + 1))
    if "$sender_fn" "$sender" "$timestamp" "$text" "$iface" "$layout" "$command_response"; then
      success=0
    fi
  fi
}

send_notification() {
  local sender="$1"
  local timestamp="$2"
  local text="$3"
  local iface="$4"
  local layout="${5:-normal}"
  local command_response="${6:-}"
  local attempted=0
  local success=1

  send_to_channel is_telegram_enabled send_to_telegram "$sender" "$timestamp" "$text" "$iface" "$layout" "$command_response"
  send_to_channel is_vk_enabled send_to_vk "$sender" "$timestamp" "$text" "$iface" "$layout" "$command_response"
  send_to_channel is_sms_forward_enabled send_to_sms_forward "$sender" "$timestamp" "$text" "$iface" "$layout" "$command_response"
  send_to_channel is_ntfy_enabled send_to_ntfy "$sender" "$timestamp" "$text" "$iface" "$layout" "$command_response"

  if [ $attempted -eq 0 ]; then
    error "Не настроены каналы уведомлений."
    return 2
  fi

  return $success
}

save_pending_message() {
  local sms_json="$1"
  local text msg_id iface

  if ! echo "$sms_json" | jq empty 2>/dev/null; then
    error "Ошибка: Некорректный JSON: $sms_json"
    return
  fi

  text=$(echo "$sms_json" | jq -r '.text')

  if [ -z "$text" ]; then
    error "Пустое сообщение не будет сохранено в очередь."
    return
  fi

  sms_json=$(echo "$sms_json" | jq --arg iface "$INTERFACE_ID" '. + {interface: $iface}')
  msg_id=$(echo "$sms_json" | jq -r '.message_id // empty')
  iface=$(echo "$sms_json" | jq -r '.interface // empty')
  if [ ! -f "$PENDING_FILE" ] || [ ! -s "$PENDING_FILE" ]; then
    echo "[]" >"$PENDING_FILE"
  fi

  if ! jq empty "$PENDING_FILE" 2>/dev/null; then
    error "Файл очереди повреждён. Перезаписываем с новым сообщением."
    echo "[$sms_json]" >"$PENDING_FILE"
    return
  fi

  local current_queue
  current_queue=$(cat "$PENDING_FILE")

  if [ -n "$msg_id" ] && [ -n "$iface" ]; then
    if echo "$current_queue" | jq -e --arg id "$msg_id" --arg iface "$iface" \
      'any(.[]; .message_id == $id and .interface == $iface)' >/dev/null 2>&1; then
      log "Сообщение уже есть в очереди (interface=$iface, message_id=$msg_id). Пропускаю добавление."
      return
    fi
  fi

  local updated_queue
  updated_queue=$(echo "$current_queue" | jq --argjson msg "$sms_json" '. + [$msg]')

  if [ $? -eq 0 ]; then
    echo "$updated_queue" >"$PENDING_FILE"
    log "Сообщение сохранено в очередь: $sms_json"
  else
    error "Ошибка обновления очереди сообщений."
  fi
}

send_pending_messages() {
  if ! has_active_notifier; then
    return
  fi
  if [ ! -f "$PENDING_FILE" ] || [ ! -s "$PENDING_FILE" ]; then
    echo "[]" >"$PENDING_FILE"
    return
  fi

  local pending
  pending=$(cat "$PENDING_FILE")

  if [ "$(echo "$pending" | jq length)" -eq 0 ]; then
    return
  fi

  echo "$pending" | jq -c '.[]' | {
    local seen_keys=""
    while read -r message; do
      local sender text timestamp_raw timestamp iface layout command_response queue_len remaining msg_id key
      sender=$(echo "$message" | jq -r '.sender')
      text=$(echo "$message" | jq -r '.text')
      timestamp_raw=$(echo "$message" | jq -r '.timestamp')
      iface=$(echo "$message" | jq -r '.interface')
      layout=$(echo "$message" | jq -r '.notification_layout // "normal"')
      command_response=$(echo "$message" | jq -r '.notification_response // empty')
      command_response=$(printf '%s' "$command_response" | sanitize_command_output)
      command_response=$(truncate_command_response "$command_response")
      msg_id=$(echo "$message" | jq -r '.message_id // empty')

      if [ -n "$msg_id" ] && [ -n "$iface" ]; then
        key="${iface}|${msg_id}"
        case " $seen_keys " in
          *" $key "*) continue ;;
        esac
        seen_keys="$seen_keys $key"
      fi

      timestamp=$(format_timestamp "$timestamp_raw")
      queue_len=$(echo "$pending" | jq length)
      remaining=$((queue_len - 1))

      log "Отправка сохранённого сообщения от $sender ($timestamp) (в очереди $remaining)..."
      if send_notification "$sender" "$timestamp" "$text" "$iface" "$layout" "$command_response"; then
        if [ -n "$msg_id" ]; then
          pending=$(echo "$pending" | jq --arg id "$msg_id" --arg iface "$iface" \
            'del(.[] | select(.message_id == $id and .interface == $iface))')
        else
          pending=$(echo "$pending" | jq --arg s "$sender" --arg t "$text" --arg ts "$timestamp_raw" \
            'del(.[] | select(.sender == $s and .text == $t and .timestamp == $ts))')
        fi
        echo "$pending" >"$PENDING_FILE"
      else
        log "Не удалось отправить сообщение от $sender."
      fi
    done
  }

  pending=$(cat "$PENDING_FILE")
  if [ "$(echo "$pending" | jq length)" -eq 0 ]; then
    echo "[]" >"$PENDING_FILE"
  fi
}

main() {
  local sms_data
  local sms_json
  local sender text timestamp
  clean_log
  check_rci_token

  case "$1" in
  RECEIVED)
    SMS_FORWARD_BACKEND="smstools3"
    if ! is_ipk_installed "smstools3"; then
      error "Пакет smstools3 не установлен."
      return 1
    fi
    if [ -z "$2" ]; then
      error "smstools3: Не передан путь к файлу сообщения."
      return 1
    fi
    send_pending_messages
    handle_smstools3 "$2"
    return
    ;;
  SENT | FAILED | REPORT | CALL)
    return
    ;;
  esac

  if [ -n "$INTERFACE_ID" ] && [ -n "$MESSAGE_ID" ]; then
    log "Запуск скрипта. INTERFACE_ID=$INTERFACE_ID, MESSAGE_ID=$MESSAGE_ID"
  fi

  send_pending_messages
  if [ $# -gt 1 ]; then
    local CUSTOM_MESSAGE="$2"
    send_notification "" "" "$CUSTOM_MESSAGE"
    return
  fi

  if ! echo "$IP_ID" | grep -qE "$MODEM_PATTERN" && ! echo "$INTERFACE_ID" | grep -qE "$MODEM_PATTERN"; then
    return
  fi

  check_sim_card
  if [ -z "$INTERFACE_ID" ] || [ -z "$MESSAGE_ID" ]; then
    return
  fi

  sms_data=$(get_sms_data)
  if [ -z "$sms_data" ]; then
    error "Не удалось получить данные SMS с ID $MESSAGE_ID."
    return
  fi

  sms_json=$(parse_sms "$sms_data")
  if [ -z "$sms_json" ]; then
    error "Ошибка парсинга SMS."
    return
  fi

  sender=$(echo "$sms_json" | jq -r '.sender')
  text=$(echo "$sms_json" | jq -r '.text')
  timestamp=$(echo "$sms_json" | jq -r '.timestamp')

  timestamp=$(format_timestamp "$timestamp")

  sms_json=$(echo "$sms_json" | jq --arg id "$MESSAGE_ID" '. + {message_id: $id}')
  process_incoming_message "$sender" "$timestamp" "$text" "$sms_json" "1" "1"

  if [ "${DEBUG:-false}" = "true" ]; then
    exec 19>&-
  fi
}

check_update() {
  if [ "${AUTO_UPDATE:-true}" != "true" ]; then
    return 0
  fi

  if is_update_available; then
    log "Доступна новая версия: $REMOTE_VERSION. Обновляюсь..."
    exec "$SMS2GRAM_DIR/$SCRIPT" "script_update" "silent"
  fi
}

main "$@"
check_update
