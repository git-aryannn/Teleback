import asyncio
import json
from unittest.mock import AsyncMock, patch

import pytest
from fastapi import HTTPException
from fastapi.testclient import TestClient

import main


@pytest.fixture
def client(tmp_path, monkeypatch):
    monkeypatch.setenv("BOT_TOKEN", "test_token")
    monkeypatch.setenv("BOT_USERNAME", "teleback_test_bot")
    monkeypatch.setenv("TELEGRAM_API_BASE_URL", "https://api.telegram.org")
    monkeypatch.setenv("WEBHOOK_SECRET", "super-secret")
    monkeypatch.setenv("DATABASE_PATH", str(tmp_path / "test.db"))
    with TestClient(main.app) as c:
        yield c


def test_auth_link_channel_and_remove_flow(client):
    init_res = client.post("/auth/init")
    assert init_res.status_code == 200
    payload = init_res.json()
    token = payload["app_token"]
    assert payload["connect_url"] == f"https://t.me/teleback_test_bot?start={token}"
    assert (
        payload["add_channel_url"]
        == "https://t.me/teleback_test_bot?startchannel&admin=post_messages+delete_messages"
    )
    assert payload["tg_connect_url"] == f"tg://resolve?domain=teleback_test_bot&start={token}"
    assert (
        payload["tg_add_channel_url"]
        == "tg://resolve?domain=teleback_test_bot&startchannel&admin=post_messages+delete_messages"
    )

    ch_res = client.get("/channels", params={"app_token": token})
    assert ch_res.json() == {"linked": False, "tg_user": None, "channels": []}

    bad_wh = client.post("/webhook", json={"message": {"text": f"/start {token}"}})
    assert bad_wh.status_code == 403

    with patch("main.post_to_telegram", new_callable=AsyncMock) as mock_tg:
        mock_tg.return_value = {"ok": True}
        wh_res = client.post(
            "/webhook",
            headers={"X-Telegram-Bot-Api-Secret-Token": "super-secret"},
            json={
                "message": {
                    "text": f"/start {token}",
                    "from": {"id": 4242, "first_name": "Aryan", "username": "aryan_dev"},
                }
            },
        )
        assert wh_res.status_code == 200
        assert wh_res.json() == {"ok": True}
        mock_tg.assert_awaited_once()
        assert mock_tg.call_args.args[0] == "sendMessage"

    ch_res = client.get("/channels", params={"app_token": token})
    assert ch_res.json() == {
        "linked": True,
        "tg_user": {"id": 4242, "first_name": "Aryan", "username": "aryan_dev"},
        "channels": [],
    }

    add_member_res = client.post(
        "/webhook",
        headers={"X-Telegram-Bot-Api-Secret-Token": "super-secret"},
        json={
            "my_chat_member": {
                "chat": {"id": -100123456, "type": "channel", "title": "Camera Roll"},
                "from": {"id": 4242},
                "new_chat_member": {"status": "administrator"},
            }
        },
    )
    assert add_member_res.status_code == 200

    ch_res = client.get("/channels", params={"app_token": token})
    assert ch_res.json() == {
        "linked": True,
        "tg_user": {"id": 4242, "first_name": "Aryan", "username": "aryan_dev"},
        "channels": [{"channel_id": -100123456, "title": "Camera Roll"}],
    }

    kick_res = client.post(
        "/webhook",
        headers={"X-Telegram-Bot-Api-Secret-Token": "super-secret"},
        json={
            "my_chat_member": {
                "chat": {"id": -100123456, "type": "channel", "title": "Camera Roll"},
                "from": {"id": 4242},
                "new_chat_member": {"status": "left"},
            }
        },
    )
    assert kick_res.status_code == 200
    assert client.get("/channels", params={"app_token": token}).json() == {
        "linked": True,
        "tg_user": {"id": 4242, "first_name": "Aryan", "username": "aryan_dev"},
        "channels": [],
    }


def _setup_linked_channel(client):
    token = client.post("/auth/init").json()["app_token"]
    with patch("main.post_to_telegram", new_callable=AsyncMock) as mock_tg:
        mock_tg.return_value = {"ok": True}
        client.post(
            "/webhook",
            headers={"X-Telegram-Bot-Api-Secret-Token": "super-secret"},
            json={"message": {"text": f"/start {token}", "from": {"id": 99}}},
        )
    client.post(
        "/webhook",
        headers={"X-Telegram-Bot-Api-Secret-Token": "super-secret"},
        json={
            "my_chat_member": {
                "chat": {"id": -100999, "type": "channel", "title": "Videos"},
                "from": {"id": 99},
                "new_chat_member": {"status": "administrator"},
            }
        },
    )
    return token, -100999


def test_upload_auth_and_single_video(client):
    res = client.post(
        "/upload",
        data={"app_token": "missing", "channel_id": "-100999"},
        files=[("files", ("a.jpg", b"123", "image/jpeg"))],
    )
    assert res.status_code == 401

    token, channel_id = _setup_linked_channel(client)

    forbidden = client.post(
        "/upload",
        data={"app_token": token, "channel_id": "-100000"},
        files=[("files", ("a.jpg", b"123", "image/jpeg"))],
    )
    assert forbidden.status_code == 403

    with patch("main.post_to_telegram", new_callable=AsyncMock) as mock_tg:
        mock_tg.return_value = {"ok": True}
        up = client.post(
            "/upload",
            data={"app_token": token, "channel_id": str(channel_id)},
            files=[("files", ("clip.mp4", b"video-bytes", "video/mp4"))],
        )
        assert up.status_code == 200
        assert up.json() == {
            "uploaded": 1,
            "failed": 0,
            "succeeded_files": ["clip.mp4"],
            "failed_files": [],
        }
        assert mock_tg.call_args.args[0] == "sendVideo"
        assert mock_tg.call_args.kwargs["data"]["supports_streaming"] == "true"


def test_upload_album_and_fallback_on_failure(client, monkeypatch):
    token, channel_id = _setup_linked_channel(client)

    with patch("main.post_to_telegram", new_callable=AsyncMock) as mock_tg:
        mock_tg.return_value = {"ok": True}
        up = client.post(
            "/upload",
            data={"app_token": token, "channel_id": str(channel_id)},
            files=[
                ("files", ("p1.jpg", b"img", "image/jpeg")),
                ("files", ("v1.mp4", b"vid", "video/mp4")),
            ],
        )
        assert up.status_code == 200
        assert up.json() == {
            "uploaded": 2,
            "failed": 0,
            "succeeded_files": ["p1.jpg", "v1.mp4"],
            "failed_files": [],
        }
        assert mock_tg.call_args.args[0] == "sendMediaGroup"
        media = json.loads(mock_tg.call_args.kwargs["data"]["media"])
        assert media == [
            {"type": "photo", "media": "attach://file0"},
            {"type": "video", "media": "attach://file1", "supports_streaming": True},
        ]

    sleep_calls = []

    async def fake_sleep(seconds):
        sleep_calls.append(seconds)

    monkeypatch.setattr(asyncio, "sleep", fake_sleep)

    async def fake_post(endpoint, data=None, files=None):
        if endpoint == "sendMediaGroup":
            raise HTTPException(status_code=400, detail="Bad media group")
        if endpoint == "sendVideo":
            raise HTTPException(status_code=400, detail="Oversized video")
        return {"ok": True}

    with patch("main.post_to_telegram", side_effect=fake_post):
        fb = client.post(
            "/upload",
            data={"app_token": token, "channel_id": str(channel_id)},
            files=[
                ("files", ("good.jpg", b"img", "image/jpeg")),
                ("files", ("bad.mp4", b"vid", "video/mp4")),
            ],
        )
        assert fb.status_code == 200
        assert fb.json() == {
            "uploaded": 1,
            "failed": 1,
            "succeeded_files": ["good.jpg"],
            "failed_files": ["bad.mp4"],
        }
        assert sleep_calls == [2]


def test_post_to_telegram_retries_rate_limit(monkeypatch):
    monkeypatch.setenv("BOT_TOKEN", "abc")
    monkeypatch.setenv("TELEGRAM_API_BASE_URL", "http://localhost:8081")

    sleep_calls = []

    async def fake_sleep(seconds):
        sleep_calls.append(seconds)

    monkeypatch.setattr(asyncio, "sleep", fake_sleep)

    class FakeResponse:
        def __init__(self, status_code, body):
            self.status_code = status_code
            self._body = body

        def json(self):
            return self._body

    responses = [
        FakeResponse(429, {"ok": False, "error_code": 429, "parameters": {"retry_after": 3}}),
        FakeResponse(200, {"ok": True, "result": {"message_id": 1}}),
    ]
    called_urls = []

    class FakeAsyncClient:
        def __init__(self, *args, **kwargs):
            pass

        async def __aenter__(self):
            return self

        async def __aexit__(self, *args):
            return False

        async def post(self, url, data=None, files=None):
            called_urls.append(url)
            return responses.pop(0)

    monkeypatch.setattr(main.httpx, "AsyncClient", FakeAsyncClient)

    result = asyncio.run(main.post_to_telegram("sendPhoto", data={"chat_id": "1"}))
    assert result == {"ok": True, "result": {"message_id": 1}}
    assert sleep_calls == [5.0]
    assert called_urls == [
        "http://localhost:8081/botabc/sendPhoto",
        "http://localhost:8081/botabc/sendPhoto",
    ]
