import asyncio
import hmac
import json
import logging
import os
import secrets
import sqlite3
import time
from contextlib import asynccontextmanager, contextmanager
from typing import Iterator, List, Tuple

import httpx
from dotenv import load_dotenv
from fastapi import FastAPI, File, Form, HTTPException, Request, UploadFile

load_dotenv()

logger = logging.getLogger("teleback")
logging.basicConfig(level=logging.INFO)


def _bot_token() -> str:
    return os.getenv("BOT_TOKEN", "").strip()


def _bot_username() -> str:
    return os.getenv("BOT_USERNAME", "").strip().lstrip("@")


def _tg_api_url() -> str:
    base = os.getenv("TELEGRAM_API_BASE_URL", "https://api.telegram.org").strip().rstrip("/")
    return f"{base}/bot{_bot_token()}"


def _webhook_secret() -> str:
    return os.getenv("WEBHOOK_SECRET", "").strip()


def _db_path() -> str:
    return os.getenv("DATABASE_PATH", "app.db").strip() or "app.db"


@contextmanager
def get_db() -> Iterator[sqlite3.Connection]:
    conn = sqlite3.connect(_db_path(), timeout=15.0)
    conn.row_factory = sqlite3.Row
    try:
        yield conn
        conn.commit()
    finally:
        conn.close()


def init_db() -> None:
    db_file = _db_path()
    parent = os.path.dirname(db_file)
    if parent:
        os.makedirs(parent, exist_ok=True)
    with get_db() as conn:
        conn.execute("PRAGMA journal_mode=WAL")
        conn.execute(
            """
            CREATE TABLE IF NOT EXISTS users (
                app_token TEXT PRIMARY KEY,
                tg_user_id INTEGER,
                tg_first_name TEXT,
                tg_username TEXT,
                created_at INTEGER
            )
            """
        )
        existing_cols = {
            row["name"] for row in conn.execute("PRAGMA table_info(users)").fetchall()
        }
        if "tg_first_name" not in existing_cols:
            conn.execute("ALTER TABLE users ADD COLUMN tg_first_name TEXT")
        if "tg_username" not in existing_cols:
            conn.execute("ALTER TABLE users ADD COLUMN tg_username TEXT")
        conn.execute(
            """
            CREATE TABLE IF NOT EXISTS channels (
                channel_id INTEGER,
                tg_user_id INTEGER,
                title TEXT,
                PRIMARY KEY (channel_id, tg_user_id)
            )
            """
        )


@asynccontextmanager
async def lifespan(_: FastAPI):
    init_db()
    yield


app = FastAPI(title="Teleback API", version="1.0.0", lifespan=lifespan)


async def post_to_telegram(
    endpoint: str,
    data: dict | None = None,
    files: list | None = None,
) -> dict:
    if not _bot_token():
        raise HTTPException(status_code=500, detail="BOT_TOKEN is not configured")

    url = f"{_tg_api_url()}/{endpoint}"
    max_attempts = 4  # initial attempt + up to 3 retries

    async with httpx.AsyncClient(timeout=httpx.Timeout(300.0, connect=30.0)) as client:
        for attempt in range(max_attempts):
            try:
                res = await client.post(url, data=data, files=files)
            except httpx.HTTPError as exc:
                raise HTTPException(status_code=502, detail=f"Telegram request failed: {exc}") from exc

            try:
                body = res.json()
            except ValueError as exc:
                raise HTTPException(
                    status_code=502,
                    detail=f"Invalid JSON from Telegram (HTTP {res.status_code})",
                ) from exc

            if body.get("ok"):
                return body

            retry_after = body.get("parameters", {}).get("retry_after")
            if (res.status_code == 429 or retry_after is not None) and retry_after is not None:
                if attempt < max_attempts - 1:
                    await asyncio.sleep(float(retry_after) + 2)
                    continue
                raise HTTPException(status_code=429, detail=body)

            raise HTTPException(status_code=400, detail=body)

    raise HTTPException(status_code=429, detail="Telegram rate limit exceeded")


async def _upload_single(
    channel_id: int,
    filename: str,
    content: bytes,
    content_type: str,
) -> None:
    is_video = content_type.startswith("video/")
    endpoint = "sendVideo" if is_video else "sendPhoto"
    field = "video" if is_video else "photo"
    data = {"chat_id": str(channel_id)}
    if is_video:
        data["supports_streaming"] = "true"

    await post_to_telegram(
        endpoint,
        data=data,
        files=[(field, (filename, content, content_type))],
    )


@app.get("/health")
def health() -> dict:
    return {"ok": True}


@app.post("/auth/init")
def init_auth() -> dict:
    bot_username = _bot_username()
    if not bot_username:
        raise HTTPException(status_code=500, detail="BOT_USERNAME is not configured")

    token = secrets.token_urlsafe(16)
    created_at = int(time.time())
    with get_db() as conn:
        conn.execute(
            "INSERT INTO users (app_token, tg_user_id, created_at) VALUES (?, NULL, ?)",
            (token, created_at),
        )

    return {
        "app_token": token,
        "connect_url": f"https://t.me/{bot_username}?start={token}",
        "add_channel_url": (
            f"https://t.me/{bot_username}?startchannel&admin=post_messages+delete_messages"
        ),
        "tg_connect_url": f"tg://resolve?domain={bot_username}&start={token}",
        "tg_add_channel_url": (
            f"tg://resolve?domain={bot_username}&startchannel&admin=post_messages+delete_messages"
        ),
    }


@app.post("/webhook")
async def telegram_webhook(req: Request) -> dict:
    expected_secret = _webhook_secret()
    if expected_secret:
        provided_secret = req.headers.get("X-Telegram-Bot-Api-Secret-Token", "")
        if not hmac.compare_digest(provided_secret, expected_secret):
            raise HTTPException(status_code=403, detail="Invalid webhook secret")

    update = await req.json()

    if "message" in update:
        msg = update["message"]
        text = (msg.get("text") or "").strip()
        sender = msg.get("from") or {}
        if text.startswith("/start ") and "id" in sender:
            token = text.split(maxsplit=1)[1].strip()
            tg_user_id = sender["id"]
            tg_first_name = sender.get("first_name")
            tg_username = sender.get("username")
            with get_db() as conn:
                cur = conn.execute(
                    """
                    UPDATE users
                    SET tg_user_id = ?, tg_first_name = ?, tg_username = ?
                    WHERE app_token = ?
                    """,
                    (tg_user_id, tg_first_name, tg_username, token),
                )
            if cur.rowcount > 0:
                try:
                    await post_to_telegram(
                        "sendMessage",
                        data={
                            "chat_id": str(tg_user_id),
                            "text": (
                                "Your Telegram account is now linked to Teleback! "
                                "Return to the app and tap 'Connect Your Telegram Channel' "
                                "to add your backup channel."
                            ),
                        },
                    )
                except HTTPException as exc:
                    logger.warning("Failed to send /start confirmation: %s", exc.detail)

    if "my_chat_member" in update:
        event = update["my_chat_member"]
        chat = event.get("chat") or {}
        if chat.get("type") == "channel":
            tg_user_id = event["from"]["id"]
            channel_id = chat["id"]
            title = chat.get("title") or "Untitled Channel"
            status = (event.get("new_chat_member") or {}).get("status")

            with get_db() as conn:
                if status == "administrator":
                    conn.execute(
                        """
                        INSERT INTO channels (channel_id, tg_user_id, title)
                        VALUES (?, ?, ?)
                        ON CONFLICT(channel_id, tg_user_id)
                        DO UPDATE SET title = excluded.title
                        """,
                        (channel_id, tg_user_id, title),
                    )
                elif status in ("left", "kicked", "member", "restricted"):
                    conn.execute(
                        "DELETE FROM channels WHERE channel_id = ? AND tg_user_id = ?",
                        (channel_id, tg_user_id),
                    )

    return {"ok": True}


@app.get("/channels")
def get_channels(app_token: str) -> dict:
    with get_db() as conn:
        row = conn.execute(
            "SELECT tg_user_id, tg_first_name, tg_username FROM users WHERE app_token = ?",
            (app_token,),
        ).fetchone()
        if not row or row["tg_user_id"] is None:
            return {"linked": False, "tg_user": None, "channels": []}

        rows = conn.execute(
            "SELECT channel_id, title FROM channels WHERE tg_user_id = ? ORDER BY title COLLATE NOCASE ASC",
            (row["tg_user_id"],),
        ).fetchall()

    return {
        "linked": True,
        "tg_user": {
            "id": row["tg_user_id"],
            "first_name": row["tg_first_name"],
            "username": row["tg_username"],
        },
        "channels": [{"channel_id": r["channel_id"], "title": r["title"]} for r in rows],
    }


@app.post("/upload")
async def upload_media(
    app_token: str = Form(...),
    channel_id: int = Form(...),
    files: List[UploadFile] = File(...),
) -> dict:
    with get_db() as conn:
        user_row = conn.execute(
            "SELECT tg_user_id FROM users WHERE app_token = ?",
            (app_token,),
        ).fetchone()
        if not user_row or user_row["tg_user_id"] is None:
            raise HTTPException(status_code=401, detail="Telegram account is not linked")

        allowed = conn.execute(
            "SELECT 1 FROM channels WHERE channel_id = ? AND tg_user_id = ?",
            (channel_id, user_row["tg_user_id"]),
        ).fetchone()
        if not allowed:
            raise HTTPException(status_code=403, detail="Channel is not linked to this account")

    if not files:
        raise HTTPException(status_code=400, detail="At least one file is required")
    if len(files) > 10:
        raise HTTPException(status_code=400, detail="Maximum 10 files allowed per batch")

    items: List[Tuple[str, bytes, str]] = []
    for idx, upload in enumerate(files):
        content = await upload.read()
        filename = upload.filename or f"media_{idx}"
        content_type = upload.content_type or "application/octet-stream"
        items.append((filename, content, content_type))

    if len(items) == 1:
        filename, content, content_type = items[0]
        await _upload_single(channel_id, filename, content, content_type)
        return {
            "uploaded": 1,
            "failed": 0,
            "succeeded_files": [filename],
            "failed_files": [],
        }

    media_payload = []
    multipart_files = []
    for idx, (filename, content, content_type) in enumerate(items):
        attach_name = f"file{idx}"
        is_video = content_type.startswith("video/")
        media_item: dict = {
            "type": "video" if is_video else "photo",
            "media": f"attach://{attach_name}",
        }
        if is_video:
            media_item["supports_streaming"] = True
        media_payload.append(media_item)
        multipart_files.append((attach_name, (filename, content, content_type)))

    try:
        await post_to_telegram(
            "sendMediaGroup",
            data={"chat_id": str(channel_id), "media": json.dumps(media_payload)},
            files=multipart_files,
        )
        return {
            "uploaded": len(items),
            "failed": 0,
            "succeeded_files": [name for name, _, _ in items],
            "failed_files": [],
        }
    except HTTPException as exc:
        if exc.status_code == 429:
            raise

    succeeded: List[str] = []
    failed: List[str] = []
    for idx, (filename, content, content_type) in enumerate(items):
        if idx > 0:
            await asyncio.sleep(2)
        try:
            await _upload_single(channel_id, filename, content, content_type)
            succeeded.append(filename)
        except HTTPException:
            failed.append(filename)

    return {
        "uploaded": len(succeeded),
        "failed": len(failed),
        "succeeded_files": succeeded,
        "failed_files": failed,
    }
