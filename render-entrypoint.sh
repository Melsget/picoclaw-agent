#!/bin/sh
set -eu

: "${GEMINI_API_KEY:?Missing GEMINI_API_KEY}"
: "${TELEGRAM_BOT_TOKEN:?Missing TELEGRAM_BOT_TOKEN}"
: "${TELEGRAM_USER_ID:?Missing TELEGRAM_USER_ID}"

case "$TELEGRAM_USER_ID" in
    *[!0-9]*|"")
        echo "Invalid TELEGRAM_USER_ID"
        exit 1
        ;;
esac

mkdir -p /root/.picoclaw/workspace

cat > /root/.picoclaw/config.json <<EOF
{
  "version": 3,
  "agents": {
    "defaults": {
      "workspace": "/root/.picoclaw/workspace",
      "model_name": "gemini-main",
      "model_fallbacks": [
        "gemini-backup"
      ],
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
EOF

cat > /root/.picoclaw/.security.yml <<EOF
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
EOF

chmod 600 /root/.picoclaw/.security.yml

echo "Primary model: Gemini 3.5 Flash-Lite"
echo "Backup model: Gemini 3.8 Flash"
echo "Thinking level: LOW"
echo "Starting PicoClaw..."

exec picoclaw gateway
