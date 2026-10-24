# seshat telegram bot

Capture and browse seshat tasks from Telegram. Long-polling: it opens **no
inbound port** and makes only outbound HTTPS calls to `api.telegram.org`.

## Config

`-config <path>`, else `$SESHAT_BOT_CONFIG`, else `~/.config/seshat/bot.json`.
Mode `0600` — it holds the bot token *and* every user's seshat token and key.
`seshat-bot -version` prints the build-time version (`seshat-bot v0.1.0` on a
release binary, `seshat-bot dev` otherwise) and exits.

```json
{
  "bot_token": "123456:ABC-DEF…",
  "server_url": "http://127.0.0.1:8799",
  "utc_offset": "+03:00",
  "users": {
    "123456789": { "token": "<seshat token>", "key": "<64 hex characters>" }
  }
}
```

`users` maps a Telegram numeric user id to that user's seshat token — the value
returned by the server's `/api/admin/users/add` — and to the `key` from that
user's own client `config.json`. Anyone not in this map gets no reply at all.
Find your id by messaging `@userinfobot`. The bot refuses to start if a key is
missing or is not 64 hex characters. If a user has tasks and none of them opens
with their key, the bot tells them so and logs their Telegram id. If their
account is still empty, have them add one task from their client first: on an
empty account the bot cannot tell a wrong key.

**Privacy:** the bot holds each user's token and encryption key, which together
open the whole account: whoever runs the bot can read and change every task of
every user in `users`, so end-to-end encryption does not protect a bot user from
the bot's operator. Telegram stores every message in the chat in cleartext, the
lists and cards the bot sends included. `/start` says so. The only privacy from
the bot operator is a separate account used from the CLI only.

## BotFather settings

- **Disable group joins** (`/setjoingroups` → Disable).
- Leave privacy mode on.

These are defence in depth: the code refuses any chat that is not `private`,
which is the authoritative check because it is in version control.

## Docker

The bot ships as `ghcr.io/m-fedorov-s/seshat-bot`, an optional service in
the server's compose stack. Put the config above at `secrets/bot.json`
next to `compose.yaml`, with `"server_url": "http://seshat:8799"`, hand
the file to the container's UID 65532 instead of keeping it `0600` as
yourself, and start it with `docker compose --profile bot up -d`: step 4
of [`docker/README.md`](../../docker/README.md) has the exact commands.
**`bot.json` holds every user's seshat token and key in cleartext, and a
leaked one cannot be rotated.**

## systemd

```ini
[Unit]
Description=seshat telegram bot
After=network-online.target seshat-server.service

[Service]
ExecStart=/usr/local/bin/seshat-bot
Environment=SESHAT_BOT_CONFIG=/etc/seshat/bot.json
Restart=on-failure
RestartSec=5s
User=seshat

[Install]
WantedBy=multi-user.target
```

## Usage

- Any message becomes a task. First line is the title; anything after the first
  newline is the description.
- `/list` — open tasks, five roots per page. A task that no root reaches (one
  on a cycle) is listed at the top level too, and a task whose data cannot be
  read shows as `(unreadable)`: its card offers only Delete.
- `/find <text>` — substring search over open task titles.

Edits are per-field through the card's inline keyboard. Buttons are held in
memory, so **a restart expires every previously rendered button** — the bot says
so and asks you to `/list` again.
