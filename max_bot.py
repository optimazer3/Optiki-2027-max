import argparse
import getpass
import hmac
import json
import logging
import os
import secrets
import sqlite3
import ssl
import tempfile
import threading
import time
from contextlib import closing
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode, urlsplit
from urllib.request import HTTPRedirectHandler, HTTPSHandler, Request, build_opener


API_URL = "https://platform-api2.max.ru"
API_CA_BUNDLE = Path(__file__).with_name("max-api-ca.pem")
BOT_USERNAME = "se13426878_1_bot"
WEBHOOK_PATH = "/max/webhook"
UPDATES = ["bot_started", "message_created"]
WELCOME = (
    "Здравствуйте! Это бот конференции «Оптики 2027». "
    "Напишите свой вопрос здесь. Ответ организаторов придёт в этот чат."
)
UNAVAILABLE = "Сейчас не удалось передать сообщение организаторам. Попробуйте отправить его чуть позже."
LOG = logging.getLogger("optiki-max")


class MaxError(Exception):
    def __init__(self, path, status):
        super().__init__(f"MAX API {path.partition('?')[0]}: {status}")
        self.status = status


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


class MaxAPI:
    def __init__(self, token):
        self.token = token
        tls = ssl.create_default_context()
        tls.load_verify_locations(cafile=API_CA_BUNDLE)
        # Build through the intermediate to the root, including on Python 3.13+.
        if hasattr(ssl, "VERIFY_X509_PARTIAL_CHAIN"):
            tls.verify_flags &= ~ssl.VERIFY_X509_PARTIAL_CHAIN
        self.opener = build_opener(NoRedirect(), HTTPSHandler(context=tls))
        self.next_send = 0.0

    def request(self, path, payload=None):
        data = None if payload is None else json.dumps(payload).encode("utf-8")
        headers = {"Content-Type": "application/json"}
        if self.token:
            headers["Authorization"] = self.token
        request = Request(API_URL + path, data=data, headers=headers)
        try:
            with self.opener.open(request, timeout=7) as response:
                result = json.load(response)
        except HTTPError as error:
            error.close()
            raise MaxError(path, error.code) from None
        except URLError as error:
            raise MaxError(path, str(error.reason)) from None
        except (OSError, ValueError):
            raise MaxError(path, "ошибка соединения или ответа") from None
        if not isinstance(result, dict) or result.get("success") is False:
            raise MaxError(path, "запрос отклонён")
        return result

    def send(self, destination, payload):
        time.sleep(max(0, self.next_send - time.monotonic()))
        self.next_send = time.monotonic() + 0.55
        query = urlencode({**destination, "disable_link_preview": "true"})
        result = self.request("/messages?" + query, payload)
        mid = ((result.get("message") or {}).get("body") or {}).get("mid")
        if not isinstance(mid, str) or not mid:
            raise MaxError("/messages", "нет ID отправленного сообщения")
        return mid


def identifier(value):
    return type(value) is int and -(2**63) <= value < 2**63 and value != 0


def message_payload(body):
    """Return a new message that does not expose the organizer's MAX profile."""
    payload = {}
    text = body.get("text")
    if isinstance(text, str) and text.strip():
        payload["text"] = text

    attachments = []
    for attachment in body.get("attachments") or []:
        kind = attachment.get("type")
        if kind == "share" and payload.get("text"):
            continue  # The URL is already part of the text.
        token = (attachment.get("payload") or {}).get("token")
        if kind not in {"image", "video", "audio", "file"} or not token:
            return None
        attachments.append({"type": kind, "payload": {"token": token}})
    if attachments:
        payload["attachments"] = attachments
    return payload or None


class SupportBot:
    def __init__(self, api, database, setup_code):
        self.api = api
        self.database = database
        self.setup_code = setup_code
        self.lock = threading.Lock()
        with closing(sqlite3.connect(database)) as db:
            db.executescript("""
                CREATE TABLE IF NOT EXISTS support_chat (
                    singleton INTEGER PRIMARY KEY CHECK(singleton = 1),
                    chat_id INTEGER NOT NULL
                );
                CREATE TABLE IF NOT EXISTS processed (
                    event_id TEXT PRIMARY KEY
                );
                CREATE TABLE IF NOT EXISTS routes (
                    chat_id INTEGER NOT NULL,
                    group_mid TEXT NOT NULL,
                    user_id INTEGER NOT NULL,
                    PRIMARY KEY (chat_id, group_mid)
                );
            """)

    def handle(self, update):
        if not self.lock.acquire(timeout=3):
            return False
        try:
            with closing(sqlite3.connect(self.database)) as db, db:
                self.handle_event(db, update)
            return True
        finally:
            self.lock.release()

    def handle_event(self, db, update):
        kind = update.get("update_type")
        if kind == "bot_started":
            user = update.get("user") or {}
            user_id = user.get("user_id")
            timestamp = update.get("timestamp")
            if not identifier(user_id) or user.get("is_bot") or type(timestamp) is not int:
                return
            event_id = f"start:{user_id}:{timestamp}"
            if not self.processed(db, event_id):
                self.say({"user_id": user_id}, WELCOME)
                self.record(db, event_id)
            return

        if kind != "message_created":
            return
        message = update.get("message") or {}
        sender = message.get("sender") or {}
        recipient = message.get("recipient") or {}
        body = message.get("body") or {}
        mid = body.get("mid")
        user_id = sender.get("user_id")
        if not identifier(user_id) or sender.get("is_bot") or not isinstance(mid, str) or not mid:
            return
        event_id = "message:" + mid
        if self.processed(db, event_id):
            return

        row = db.execute("SELECT chat_id FROM support_chat WHERE singleton = 1").fetchone()
        support_chat = row[0] if row else None
        chat_type = recipient.get("chat_type")
        if chat_type == "dialog":
            self.participant(db, support_chat, user_id, mid, body.get("text"))
        elif chat_type == "chat" and identifier(recipient.get("chat_id")):
            chat_id = recipient["chat_id"]
            if support_chat is None:
                self.connect_group(db, chat_id, user_id, body.get("text"))
            elif support_chat == chat_id:
                self.organizer(db, chat_id, message, body)
        else:
            return
        self.record(db, event_id)

    @staticmethod
    def processed(db, event_id):
        return db.execute("SELECT 1 FROM processed WHERE event_id = ?", (event_id,)).fetchone() is not None

    @staticmethod
    def record(db, event_id):
        db.execute("INSERT INTO processed VALUES (?)", (event_id,))

    def private_group(self, chat_id):
        try:
            chat = self.api.request(f"/chats/{chat_id}")
        except MaxError as error:
            if error.status in (403, 404):
                return None
            raise
        if chat.get("type") == "chat" and chat.get("status") == "active" and chat.get("is_public") is False:
            return chat
        return None

    def connect_group(self, db, chat_id, user_id, text):
        if not isinstance(text, str) or not text.startswith("/setup "):
            return
        code = text.removeprefix("/setup ").strip().encode("utf-8")
        if not hmac.compare_digest(code, self.setup_code.encode("ascii")):
            return
        chat = self.private_group(chat_id)
        if not chat or chat.get("owner_id") != user_id:
            return
        self.api.send({"chat_id": chat_id}, {"text": (
            "Чат организаторов подключён. Чтобы ответить участнику, выберите «Ответить» "
            "на пересланном ботом сообщении и напишите ответ."
        )})
        db.execute("INSERT INTO support_chat VALUES (1, ?)", (chat_id,))

    def participant(self, db, support_chat, user_id, mid, text):
        destination = {"user_id": user_id}
        if isinstance(text, str) and text.strip() == "/start":
            self.say(destination, WELCOME)
            return
        if support_chat is None or not self.private_group(support_chat):
            self.say(destination, UNAVAILABLE)
            return
        try:
            group_mid = self.api.send({"chat_id": support_chat}, {
                "text": "Сообщение участника",
                "link": {"type": "forward", "mid": mid},
            })
        except MaxError as error:
            if error.status not in (400, 403, 404):
                raise
            self.say(destination, UNAVAILABLE)
            return
        db.execute("INSERT INTO routes VALUES (?, ?, ?)", (support_chat, group_mid, user_id))

    def organizer(self, db, chat_id, message, body):
        link = message.get("link") or {}
        if link.get("type") != "reply":
            return
        quoted_mid = (link.get("message") or {}).get("mid")
        route = db.execute("SELECT user_id FROM routes WHERE chat_id = ? AND group_mid = ?",
                           (chat_id, quoted_mid)).fetchone()
        if not route or not self.private_group(chat_id):
            return
        payload = message_payload(body)
        if payload is None:
            self.alert(chat_id, body["mid"], "Ответ не отправлен. Попробуйте ответить текстом или прикрепить обычный файл.")
            return
        try:
            self.api.send({"user_id": route[0]}, payload)
        except MaxError as error:
            if error.status not in (400, 403, 404):
                raise
            self.alert(chat_id, body["mid"], "Ответ не доставлен участнику. Проверьте вложение или отправьте ответ текстом.")

    def say(self, destination, text):
        try:
            self.api.send(destination, {"text": text})
        except MaxError as error:
            if error.status not in (403, 404):
                raise

    def alert(self, chat_id, mid, text):
        self.api.send({"chat_id": chat_id}, {"text": text, "link": {"type": "reply", "mid": mid}})


def webhook_handler(bot, secret):
    class Handler(BaseHTTPRequestHandler):
        def setup(self):
            self.request.settimeout(10)
            super().setup()

        def respond(self, status):
            self.send_response(status)
            self.send_header("Content-Length", "0")
            if self.command == "POST" and self.path == WEBHOOK_PATH:
                self.send_header("X-Optiki-Max-Webhook", "ready")
            self.end_headers()

        def do_GET(self):
            self.respond(200 if self.path == "/health" else 404)

        def do_POST(self):
            if self.path != WEBHOOK_PATH:
                self.respond(404)
                return
            received = self.headers.get("X-Max-Bot-Api-Secret", "").encode("utf-8")
            if not hmac.compare_digest(received, secret.encode("ascii")):
                self.respond(403)
                return
            try:
                length = int(self.headers.get("Content-Length", "0"))
                if not 0 < length <= 1024 * 1024:
                    self.respond(413)
                    return
                event = json.loads(self.rfile.read(length))
                if not isinstance(event, dict):
                    raise ValueError
            except (OSError, ValueError):
                self.respond(400)
                return
            try:
                complete = bot.handle(event)
            except (MaxError, sqlite3.Error) as error:
                LOG.warning("Повтор обработки вебхука: %s", error)
                complete = False
            self.respond(200 if complete else 503)

        def log_message(self, *_):
            pass

    return Handler


def validate_webhook_url(url):
    parts = urlsplit(url)
    if parts.scheme != "https" or not parts.hostname or parts.port is not None or parts.path != WEBHOOK_PATH or (
        parts.username or parts.password or parts.query or parts.fragment
    ):
        raise ValueError(f"Ожидается HTTPS-адрес вида https://example.ru{WEBHOOK_PATH}")
    return url


def configure(path):
    if path.exists():
        raise ValueError("Файл конфигурации уже существует.")
    url = validate_webhook_url(input("Публичный HTTPS-адрес вебхука: ").strip())
    token = getpass.getpass("Токен MAX: ").strip()
    if not token:
        raise ValueError("Пустой токен MAX.")
    check_profile(MaxAPI(token))
    setup_code = secrets.token_urlsafe(18)
    settings = {"token": token, "url": url, "webhook_secret": secrets.token_urlsafe(32), "setup_code": setup_code}
    fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as file:
        json.dump(settings, file, indent=2)
        file.write("\n")
    print(f"Команда для владельца закрытой группы MAX: /setup {setup_code}")


def check_profile(api):
    profile = api.request("/me")
    if profile.get("username") != BOT_USERNAME:
        raise ValueError(f"Токен должен принадлежать боту @{BOT_USERNAME}.")


def check_api():
    try:
        MaxAPI("").request("/me")
    except MaxError as error:
        if error.status not in (401, 403):
            raise
    print("HTTPS-соединение с MAX API проверено.")


def subscribe(api, settings, url=None, check_only=False):
    url = validate_webhook_url(url or settings["url"])
    check_profile(api)
    subscriptions = api.request("/subscriptions").get("subscriptions") or []
    if any(entry.get("url") != url for entry in subscriptions):
        raise ValueError("У бота уже настроен вебхук на другом адресе. Проверьте действующую интеграцию.")
    if check_only:
        return
    api.request("/subscriptions", {"url": url, "secret": settings["webhook_secret"],
                                  "update_types": UPDATES})
    print("Вебхук MAX подключён.")


def save_webhook_url(path, settings, url):
    pending = None
    try:
        with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent, delete=False) as file:
            pending = Path(file.name)
            json.dump({**settings, "url": url}, file, indent=2)
            file.write("\n")
        pending.replace(path)
    finally:
        if pending is not None:
            pending.unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description="Бот конференции «Оптики 2027» для MAX")
    parser.add_argument("command", choices=("check-api", "configure", "serve", "subscribe"))
    parser.add_argument("--config", default=Path("config.json"), type=Path)
    parser.add_argument("--database", default=Path("max-support.sqlite3"), type=Path)
    parser.add_argument("--port", default=8097, type=int)
    parser.add_argument("--webhook-url")
    parser.add_argument("--check-only", action="store_true")
    args = parser.parse_args()
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(message)s")
    try:
        if args.command == "check-api":
            check_api()
            return
        if args.command == "configure":
            configure(args.config)
            return
        settings = json.loads(args.config.read_text(encoding="utf-8"))
        api = MaxAPI(settings["token"])
        if args.command == "subscribe":
            url = args.webhook_url or settings["url"]
            subscribe(api, settings, url, args.check_only)
            if not args.check_only and url != settings["url"]:
                save_webhook_url(args.config, settings, url)
            return
        bot = SupportBot(api, args.database, settings["setup_code"])
        handler = webhook_handler(bot, settings["webhook_secret"])
        with ThreadingHTTPServer(("127.0.0.1", args.port), handler) as server:
            LOG.info("Вебхук MAX запущен на 127.0.0.1:%s", args.port)
            server.serve_forever()
    except (MaxError, OSError, ValueError, KeyError) as error:
        parser.exit(1, f"Ошибка: {error}\n")
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
