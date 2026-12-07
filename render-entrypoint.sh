#!/bin/sh
set -eu
umask 077

: "${GEMINI_API_KEY:?Missing GEMINI_API_KEY}"
: "${TELEGRAM_BOT_TOKEN:?Missing TELEGRAM_BOT_TOKEN}"
: "${TELEGRAM_USER_ID:?Missing TELEGRAM_USER_ID}"
: "${SUPABASE_URL:?Missing SUPABASE_URL}"
: "${SUPABASE_SERVICE_ROLE_KEY:?Missing SUPABASE_SERVICE_ROLE_KEY}"

case "$TELEGRAM_USER_ID" in
    *[!0-9]*|"")
        echo "Invalid TELEGRAM_USER_ID"
        exit 1
        ;;
esac

case "$SUPABASE_URL" in
    https://*) ;;
    *)
        echo "SUPABASE_URL must begin with https://"
        exit 1
        ;;
esac

SUPABASE_URL="${SUPABASE_URL%/}"

PICO_HOME="/root/.picoclaw"
WORKSPACE="$PICO_HOME/workspace"

STATE_TMP="/tmp/picoclaw-state-sync"

BUCKET="picoclaw-state"
OBJECT_PATH="runtime/workspace.tar.gz"

RESTORE_URL="$SUPABASE_URL/storage/v1/object/authenticated/$BUCKET/$OBJECT_PATH"
UPLOAD_URL="$SUPABASE_URL/storage/v1/object/$BUCKET/$OBJECT_PATH"

mkdir -p "$WORKSPACE" "$STATE_TMP"

RESTORED_WORKSPACE=0

# --------------------------------------------------
# RESTORE WORKSPACE FROM SUPABASE
# --------------------------------------------------

restore_workspace() {
    RESTORE_BODY="$STATE_TMP/restore-response.bin"
    RESTORE_LIST="$STATE_TMP/restore-list.txt"

    echo "[state] Checking Supabase for saved workspace..."

    if ! HTTP_CODE="$(curl -sS --connect-timeout 10 --max-time 120 \
        -H "apikey: $SUPABASE_SERVICE_ROLE_KEY" \
        -H "Authorization: Bearer $SUPABASE_SERVICE_ROLE_KEY" \
        -o "$RESTORE_BODY" -w '%{http_code}' \
        "$RESTORE_URL")"; then

        echo "[state] ERROR: Could not contact Supabase."
        exit 1
    fi

    # Supabase can return HTTP 400 for a missing Storage object.
    # NoSuchKey means this is a fresh installation.
    if grep -Eiq '"code"[[:space:]]*:[[:space:]]*"NoSuchKey"|"message"[[:space:]]*:[[:space:]]*"Object not found"' "$RESTORE_BODY"; then
        echo "[state] No previous backup. First startup."
        rm -f "$RESTORE_BODY"
        return 0
    fi

    case "$HTTP_CODE" in
        200)
            if ! tar -tzf "$RESTORE_BODY" > "$RESTORE_LIST"; then
                echo "[state] ERROR: Invalid workspace archive."
                exit 1
            fi

            if grep -Eq '(^/|(^|/)\.\.(/|$))' "$RESTORE_LIST"; then
                echo "[state] ERROR: Unsafe archive paths."
                exit 1
            fi

            if grep -Ev '^workspace(/|$)' "$RESTORE_LIST" | grep -q .; then
                echo "[state] ERROR: Unexpected archive contents."
                exit 1
            fi

            if ! tar -xzf "$RESTORE_BODY" -C "$PICO_HOME"; then
                echo "[state] ERROR: Workspace extraction failed."
                exit 1
            fi

            RESTORED_WORKSPACE=1

            echo "[state] Restored workspace from Supabase."
            ;;

        *)
            echo "[state] ERROR: Supabase restore failed. HTTP $HTTP_CODE"
            cat "$RESTORE_BODY"
            exit 1
            ;;
    esac

    rm -f "$RESTORE_BODY" "$RESTORE_LIST"
}

# --------------------------------------------------
# DETECT WORKSPACE CHANGES
# --------------------------------------------------

workspace_fingerprint() {
    find "$WORKSPACE" -type f \
        -exec stat -c '%n|%s|%y' {} \; 2>/dev/null |
        LC_ALL=C sort |
        cksum |
        awk '{print $1 ":" $2}'
}

# --------------------------------------------------
# UPLOAD WORKSPACE BACKUP
# --------------------------------------------------

sync_workspace() {
    CURRENT_FINGERPRINT="$(workspace_fingerprint)" || return 1

    SAVED_FINGERPRINT=""

    if [ -f "$STATE_TMP/last-fingerprint" ]; then
        SAVED_FINGERPRINT="$(cat "$STATE_TMP/last-fingerprint")"
    fi

    if [ "$CURRENT_FINGERPRINT" = "$SAVED_FINGERPRINT" ]; then
        return 0
    fi

    UPLOAD_ARCHIVE="$STATE_TMP/workspace-upload.tar.gz"
    UPLOAD_RESPONSE="$STATE_TMP/upload-response.txt"

    if ! tar -czf "$UPLOAD_ARCHIVE" -C "$PICO_HOME" workspace; then
        echo "[state] WARNING: Could not create workspace archive."
        rm -f "$UPLOAD_ARCHIVE"
        return 1
    fi

    if ! tar -tzf "$UPLOAD_ARCHIVE" >/dev/null; then
        echo "[state] WARNING: Archive validation failed."
        rm -f "$UPLOAD_ARCHIVE"
        return 1
    fi

    ARCHIVE_SIZE="$(wc -c < "$UPLOAD_ARCHIVE" | tr -d ' ')"

    if [ "$ARCHIVE_SIZE" -gt 52428800 ]; then
        echo "[state] ERROR: Workspace backup exceeds 50 MB."
        rm -f "$UPLOAD_ARCHIVE"
        return 1
    fi

    if ! HTTP_CODE="$(curl -sS --connect-timeout 10 --max-time 120 \
        -X POST \
        -H "apikey: $SUPABASE_SERVICE_ROLE_KEY" \
        -H "Authorization: Bearer $SUPABASE_SERVICE_ROLE_KEY" \
        -H "Content-Type: application/gzip" \
        -H "x-upsert: true" \
        --data-binary "@$UPLOAD_ARCHIVE" \
        -o "$UPLOAD_RESPONSE" -w '%{http_code}' \
        "$UPLOAD_URL")"; then

        echo "[state] WARNING: Supabase upload network error."
        rm -f "$UPLOAD_ARCHIVE"
        return 1
    fi

    case "$HTTP_CODE" in
        2[0-9][0-9])
            printf '%s\n' "$CURRENT_FINGERPRINT" \
                > "$STATE_TMP/last-fingerprint.tmp"

            mv "$STATE_TMP/last-fingerprint.tmp" \
                "$STATE_TMP/last-fingerprint"

            echo "[state] Workspace backup saved ($ARCHIVE_SIZE bytes)."

            rm -f "$UPLOAD_ARCHIVE" "$UPLOAD_RESPONSE"
            ;;

        *)
            echo "[state] WARNING: Supabase upload returned HTTP $HTTP_CODE:"
            cat "$UPLOAD_RESPONSE"

            rm -f "$UPLOAD_ARCHIVE" "$UPLOAD_RESPONSE"
            return 1
            ;;
    esac
}

# --------------------------------------------------
# CLEAN SHUTDOWN AND FINAL BACKUP
# --------------------------------------------------

cleanup() {
    trap - EXIT INT TERM

    echo "[state] Shutting down; saving final workspace snapshot..."

    if [ -n "${APP_PID:-}" ] && kill -0 "$APP_PID" 2>/dev/null; then
        kill -TERM "$APP_PID" 2>/dev/null || true
        wait "$APP_PID" 2>/dev/null || true
    fi

    sync_workspace || echo "[state] WARNING: Final backup failed."

    rm -rf "$STATE_TMP"
}

on_signal() {
    SIGNAL_EXIT_CODE="$1"
    cleanup
    exit "$SIGNAL_EXIT_CODE"
}

# --------------------------------------------------
# STARTUP RESTORE
# --------------------------------------------------

restore_workspace

# Remember the fingerprint of a successfully restored backup.
if [ "$RESTORED_WORKSPACE" = "1" ]; then
    workspace_fingerprint > "$STATE_TMP/last-fingerprint"
fi

# Save an initial snapshot before accepting messages.
if ! sync_workspace; then
    echo "[state] ERROR: Initial backup failed."
    echo "[state] Refusing to start without persistent storage."
    exit 1
fi

# --------------------------------------------------
# PICOLAW CONFIGURATION
# --------------------------------------------------

cat > "$PICO_HOME/config.json" <<EOF_CONFIG
{
  "version": 3,
  "agents": {
    "defaults": {
      "workspace": "/root/.picoclaw/workspace",
      "model_name": "gemini-main",
      "model_fallbacks": ["gemini-backup"],
      "max_tokens": 8192,
      "temperature": 0.7,
      "max_tool_iterations": 10
    }
  },
  "model_list": [
    {
      "model_name": "gemini-main",
      "provider": "gemini",
      "model": "gemini-3.5-flash-lite",
      "thinking_level": "low",
      "tool_schema_transform": "simple",
      "extra_body": {
        "generationConfig": {
          "maxOutputTokens": 8192,
          "temperature": 0.7,
          "thinkingConfig": {
            "thinkingLevel": "LOW",
            "includeThoughts": false
          }
        }
      }
    },
    {
      "model_name": "gemini-backup",
      "provider": "gemini",
      "model": "gemini-3.8-flash",
      "thinking_level": "low",
      "tool_schema_transform": "simple",
      "extra_body": {
        "generationConfig": {
          "maxOutputTokens": 8192,
          "temperature": 0.7,
          "thinkingConfig": {
            "thinkingLevel": "LOW",
            "includeThoughts": false
          }
        }
      }
    }
  ],
  "channel_list": {
    "telegram": {
      "enabled": true,
      "type": "telegram",
      "allow_from": ["${TELEGRAM_USER_ID}"],
      "settings": {
        "token": ""
      }
    }
  },
  "tools": {
    "web": {
      "enabled": true,
      "provider": "auto",
      "duckduckgo": {
        "enabled": true,
        "max_results": 5
      }
    },
    "exec": {
      "enabled": false
    }
  },
  "gateway": {
    "host": "0.0.0.0",
    "port": 10000,
    "log_level": "info"
  }
}
EOF_CONFIG

cat > "$PICO_HOME/.security.yml" <<EOF_SECURITY
model_list:
  gemini-main:
    api_keys:
      - "${GEMINI_API_KEY}"

  gemini-backup:
    api_keys:
      - "${GEMINI_API_KEY}"

channel_list:
  telegram:
    settings:
      token: "${TELEGRAM_BOT_TOKEN}"
EOF_SECURITY

chmod 600 "$PICO_HOME/.security.yml"

echo "PicoClaw workspace persistence: Supabase Storage enabled."
echo "Primary: Gemini 3.5 Flash-Lite"
echo "Backup: Gemini 3.8 Flash"
echo "Starting PicoClaw..."

# --------------------------------------------------
# RUN GATEWAY AND BACK UP EVERY 30 SECONDS
# --------------------------------------------------

trap cleanup EXIT
trap 'on_signal 143' TERM
trap 'on_signal 130' INT

picoclaw gateway &
APP_PID=$!

SYNC_ELAPSED=0

while kill -0 "$APP_PID" 2>/dev/null; do
    sleep 5

    SYNC_ELAPSED=$((SYNC_ELAPSED + 5))

    if [ "$SYNC_ELAPSED" -ge 30 ]; then
        sync_workspace || echo "[state] WARNING: Backup failed; it will retry."
        SYNC_ELAPSED=0
    fi
done

set +e
wait "$APP_PID"
APP_STATUS=$?
set -e

exit "$APP_STATUS"
