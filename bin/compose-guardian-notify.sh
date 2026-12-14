#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Shared multi-channel notification dispatcher for Compose Guardian

[ -f /etc/compose-guardian/notify.env ] && source /etc/compose-guardian/notify.env

send_notification() {
    local text="$1"
    python3 - "$text" << 'PY'
import json, os, sys, time, urllib.parse, urllib.request, urllib.error

msg = sys.argv[1]

def post_json(url, payload, headers=None, method="POST"):
    hdrs = {"Content-Type": "application/json", "User-Agent": "Compose-Guardian/1.0"}
    if headers:
        hdrs.update(headers)
    req = urllib.request.Request(url, data=json.dumps(payload).encode("utf-8"), method=method, headers=hdrs)
    urllib.request.urlopen(req, timeout=15)

# 1. Matrix
m_url = os.environ.get("MATRIX_URL", "").rstrip("/")
m_room = os.environ.get("MATRIX_ROOM_ID", "")
m_tok = os.environ.get("MATRIX_TOKEN", "")
if m_url and m_room and m_tok:
    try:
        hdrs = {"Authorization": f"Bearer {m_tok}"}
        if m_room.startswith("#"):
            r = urllib.request.Request(f"{m_url}/_matrix/client/v3/directory/room/{urllib.parse.quote(m_room)}", headers=hdrs)
            m_room = json.loads(urllib.request.urlopen(r, timeout=15).read())["room_id"]
        txn = f"{int(time.time() * 1000)}_{os.getpid()}"
        post_json(f"{m_url}/_matrix/client/v3/rooms/{urllib.parse.quote(m_room)}/send/m.room.message/{txn}",
                  {"msgtype": "m.text", "body": msg}, hdrs, method="PUT")
    except Exception as e:
        print(f"[notify:matrix] error: {e}", file=sys.stderr)

# 2. Discord
d_url = os.environ.get("DISCORD_WEBHOOK_URL", "")
if d_url:
    try:
        post_json(d_url, {"content": msg[:2000]})
    except Exception as e:
        print(f"[notify:discord] error: {e}", file=sys.stderr)

# 3. Slack
s_url = os.environ.get("SLACK_WEBHOOK_URL", "")
if s_url:
    try:
        post_json(s_url, {"text": msg})
    except Exception as e:
        print(f"[notify:slack] error: {e}", file=sys.stderr)

# 4. Telegram
tg_tok = os.environ.get("TELEGRAM_BOT_TOKEN", "")
tg_chat = os.environ.get("TELEGRAM_CHAT_ID", "")
if tg_tok and tg_chat:
    try:
        post_json(f"https://api.telegram.org/bot{tg_tok}/sendMessage",
                  {"chat_id": tg_chat, "text": msg[:4096]})
    except Exception as e:
        print(f"[notify:telegram] error: {e}", file=sys.stderr)

# 5. ntfy
ntfy_url = os.environ.get("NTFY_URL", "")
if ntf_url:
    try:
        hdrs = {"Title": "Compose Guardian", "User-Agent": "Compose-Guardian/1.0"}
        ntfy_tok = os.environ.get("NTFY_TOKEN", "")
        if ntf_tok:
            hdrs["Authorization"] = f"Bearer {ntfy_tok}"
        req = urllib.request.Request(ntfy_url, data=msg.encode("utf-8"), method="POST", headers=hdrs)
        urllib.request.urlopen(req, timeout=15)
    except Exception as e:
        print(f"[notify:ntfy] error: {e}", file=sys.stderr)

# 6. Gotify
got_url = os.environ.get("GOTIFY_URL", "").rstrip("/")
got_tok = os.environ.get("GOTIFY_TOKEN", "")
if got_url and got_tok:
    try:
        post_json(f"{got_url}/message?token={urllib.parse.quote(got_tok)}",
                  {"title": "Compose Guardian", "message": msg, "priority": 5})
    except Exception as e:
        print(f"[notify:gotify] error: {e}", file=sys.stderr)

# 7. Generic JSON Webhook
wh_url = os.environ.get("WEBHOOK_URL", "")
if wh_url:
    try:
        post_json(wh_url, {"title": "Compose Guardian", "message": msg})
    except Exception as e:
        print(f"[notify:webhook] error: {e}", file=sys.stderr)
PY
}
