import asyncio
import json
import secrets
import socket
import time
from contextlib import AsyncExitStack, asynccontextmanager, nullcontext
from dataclasses import replace
from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path

import jwt
import pytest
import pytest_asyncio
from aiohttp import web
from aiohttp.test_utils import TestClient, TestServer
from yarl import URL

SPEC = spec_from_file_location("livekit_sfu_router", Path(__file__).with_name("livekit-sfu-router.py"))
sfu = module_from_spec(SPEC)
SPEC.loader.exec_module(sfu)

pytestmark = pytest.mark.asyncio
US_IP = "8.8.8.8"
EU_IP = "1.1.1.1"
LIVE_ROOM = "!live:example.org"
LIVE_ALIAS = "NPdzG9eeGDe+o9v96CLLh2Uz0cw6+Hlud0qij9HRb2g"
PREFLIGHT_HEADERS = {
    "Origin": "https://example.org", "Access-Control-Request-Method": "POST",
    "Access-Control-Request-Headers": "content-type",
}


class Peer:
    def __init__(self, name, tmp_path):
        self.name = name
        self.rooms = []
        self.calls = []
        self.jwt_status = 200
        self.jwt_health_status = 200
        self.probe_status = 200
        self.probe_hook = None
        self.jwt_hook = None
        self.secret = secrets.token_hex(32)
        self.key_file = tmp_path / f"{name}.keys"
        self.key_file.write_text(f"\n # comment\n  {name}: {self.secret}\nunused: ignored\n")
        app = web.Application()
        app.router.add_post(sfu.LIST_ROOMS_PATH, self.list_rooms)
        app.router.add_get("/healthz", self.healthz)
        app.router.add_route("*", "/{tail:.*}", self.token)
        self.server = TestServer(app)

    async def healthz(self, _request):
        return web.Response(status=self.jwt_health_status)

    async def list_rooms(self, request):
        assert await request.json() == {}
        scheme, _, token = request.headers["Authorization"].partition(" ")
        assert scheme == "Bearer"
        claims = jwt.decode(token, self.secret, algorithms=["HS256"], issuer=self.name)
        assert claims["video"] == {"roomList": True}
        assert claims["nbf"] <= time.time() < claims["exp"]
        assert claims["exp"] - claims["nbf"] == 35
        if self.probe_hook:
            await self.probe_hook()
        return web.json_response({"rooms": self.rooms}, status=self.probe_status)

    async def token(self, request):
        self.calls.append((request.method, request.raw_path, request.headers, await request.read()))
        if self.jwt_hook:
            await self.jwt_hook()
        if request.method == "OPTIONS":
            return web.Response(status=204, headers={
                "Access-Control-Allow-Origin": request.headers["Origin"],
                "Access-Control-Allow-Methods": request.headers["Access-Control-Request-Method"],
                "Access-Control-Allow-Headers": request.headers["Access-Control-Request-Headers"],
            })
        if self.jwt_status is None:
            request.transport.abort()
            return web.Response()
        return web.Response(status=self.jwt_status, body=self.name.encode(), headers=[
            ("Access-Control-Allow-Origin", "*"),
            ("Connection", "X-Upstream-Only, close"),
            ("X-Upstream-Only", "not end-to-end"),
            ("Set-Cookie", "one=1"), ("Set-Cookie", "two=2"),
        ])

    def region(self, lat, lon, capacity, default=False):
        url = str(self.server.make_url("/"))
        return sfu.Region(self.name, url, url, str(self.key_file), lat, lon, capacity, default)


class Lab:
    def __init__(self, eu, us):
        self.eu = eu
        self.us = us
        self.regions = (eu.region(49.4521, 11.0767, 200, True), us.region(47.6740, -122.1215, 30))

    @asynccontextmanager
    async def router(self, *, media_port=None, **options):
        regions = self.regions if media_port is None else (
            self.regions[0], replace(self.regions[1], media_tcp_host="127.0.0.1", media_tcp_port=media_port),
        )
        config = replace(sfu.Config(regions, geoip_db_path="fixture.mmdb", status_listen_port=0), **options)
        router = sfu.Router(config)
        async with TestClient(TestServer(sfu.create_app(router))) as client:
            yield client, router


@pytest_asyncio.fixture
async def lab(tmp_path, monkeypatch):
    geoip = {
        US_IP: {"location": {"latitude": 47.6, "longitude": -122.3}},
        EU_IP: {"location": {"latitude": 48.9, "longitude": 2.3}},
    }
    monkeypatch.setattr(sfu.maxminddb, "open_database", lambda _: nullcontext(geoip))
    peers = [Peer(name, tmp_path) for name in ("eu", "us")]
    async with AsyncExitStack() as stack:
        for peer in peers:
            await stack.enter_async_context(peer.server)
        yield Lab(*peers)


async def join(client, room=LIVE_ROOM, ip=US_IP, *, path="/sfu/get"):
    payload = {"room": room} if path == "/sfu/get" else {"room_id": room, "slot_id": "m.call#ROOM"}
    return await client.post(path, json=payload, headers={"X-Real-Ip": ip})


async def status(client, router):
    async with client.session.get(f"http://127.0.0.1:{router.status_port}/status") as response:
        assert response.status == 200
        return await response.json()


@pytest.mark.parametrize(("path", "payload", "alias"), [
    ("/sfu/get", {"room": "!雪:example.org", "room_id": "ignored", "slot_id": "ignored"},
     "FyIaz1+PfVOcFN9I/r7TB2jFa6JS8UyTg/h2VTYC8RA"),
    # MSC4195 upstream test vector.
    ("/get_token", {"room_id": "!roomid:example.com", "slot_id": "slot1234"},
     "O8437W3+jmzMVjoIP3tNwbm+XxHQk2iKpOA7aqw3qSc"),
    ("/get_token", {"room": LIVE_ROOM, "slot_id": "m.call#ROOM"}, None),
    ("/get_token", {"room_id": LIVE_ROOM}, None),
])
async def test_v090_room_alias(path, payload, alias):
    assert sfu.room_alias(path, json.dumps(payload).encode()) == alias


async def test_geoip_uses_trusted_ip_and_defaults_for_unknown(lab):
    async with lab.router() as (client, _):
        for index, (address, forged, expected) in enumerate([
            (f" {US_IP} ", EU_IP, "us"), (EU_IP, US_IP, "eu"),
            ("192.168.1.20", US_IP, "eu"), ("9.9.9.9", US_IP, "eu"),
            ("not-an-ip", US_IP, "eu"), (None, US_IP, "eu"),
        ]):
            headers = {"X-Forwarded-For": forged}
            if address is not None:
                headers["X-Real-Ip"] = address
            response = await client.post("/sfu/get", json={"room": f"!room{index}:example.org"}, headers=headers)
            assert await response.text() == expected


async def test_active_rooms_survive_restart_and_resolve_duplicates(lab):
    async with lab.router() as (client, router):
        assert await (await join(client)).text() == "us"
        assert (await status(client, router))["pinned_room_count"] == 1
    lab.us.rooms = [{"name": LIVE_ALIAS, "num_participants": 1}, {"name": "other", "numParticipants": 3}]
    async with lab.router() as (client, router):
        snapshot = await status(client, router)
        assert snapshot["pinned_room_count"] == 0
        assert snapshot["regions"]["us"]["active_room_count"] == 2
        assert snapshot["regions"]["us"]["participants"] == 4
        assert await (await join(client, ip=EU_IP, path="/get_token")).text() == "us"
        assert (await status(client, router))["pinned_room_count"] == 0
        lab.eu.rooms = [{"name": LIVE_ALIAS, "numParticipants": 1}]
        await router.probe_all()
        assert await (await join(client)).text() == "eu"  # Equal counts: default wins.
        lab.us.rooms[0]["num_participants"] = 2
        await router.probe_all()
        assert await (await join(client, ip=EU_IP)).text() == "us"


async def test_concurrent_cross_endpoint_joins_share_first_placement(lab):
    first_arrived, second_reached_eu, release = asyncio.Event(), asyncio.Event(), asyncio.Event()

    async def hold_first():
        first_arrived.set()
        await release.wait()

    lab.us.jwt_hook = hold_first

    async def mark_eu():
        second_reached_eu.set()

    lab.eu.jwt_hook = mark_eu
    async with lab.router() as (client, router):
        first = asyncio.create_task(join(client))
        second = None
        try:
            await asyncio.wait_for(first_arrived.wait(), 2)
            second = asyncio.create_task(join(client, ip=EU_IP, path="/get_token"))
            with pytest.raises(TimeoutError):
                await asyncio.wait_for(second_reached_eu.wait(), 0.1)
        finally:
            release.set()
            responses = await asyncio.gather(first, *([second] if second else []))
        assert [await response.text() for response in responses] == ["us", "us"]
        assert not lab.eu.calls
        assert not router.locks


async def test_observed_room_joins_overlap_upstream(lab):
    lab.us.rooms = [{"name": LIVE_ALIAS, "numParticipants": 2}]
    both_arrived, release = asyncio.Event(), asyncio.Event()

    async def hold_joins():
        if len(lab.us.calls) == 2:
            both_arrived.set()
        await release.wait()

    lab.us.jwt_hook = hold_joins
    async with lab.router() as (client, _):
        requests = [asyncio.create_task(join(client, ip=EU_IP, path=path)) for path in ("/sfu/get", "/get_token")]
        try:
            await asyncio.wait_for(both_arrived.wait(), 2)
        finally:
            release.set()
            responses = await asyncio.gather(*requests)
        assert [await response.text() for response in responses] == ["us", "us"]


async def test_capacity_limits_new_rooms_but_not_live_or_cached_rooms(lab):
    async with lab.router() as (client, router):
        assert await (await join(client, "!cached:example.org")).text() == "us"
        lab.us.rooms = [{"name": LIVE_ALIAS, "num_participants": 30}]
        await router.probe_all()
        assert await (await join(client, "!new:example.org")).text() == "eu"
        assert await (await join(client, ip=EU_IP)).text() == "us"
        assert await (await join(client, "!cached:example.org", ip=EU_IP)).text() == "us"


async def test_expired_pin_allows_new_placement(lab):
    async with lab.router(room_cache_ttl=0.02) as (client, router):
        assert await (await join(client)).text() == "us"
        await asyncio.sleep(0.03)
        assert (await status(client, router))["pinned_room_count"] == 0
        assert await (await join(client, ip=EU_IP)).text() == "eu"


async def test_observation_retires_pin_even_before_participants_join(lab):
    async with lab.router() as (client, router):
        assert await (await join(client)).text() == "us"
        assert (await status(client, router))["pinned_room_count"] == 1
        lab.us.rooms = [{"name": LIVE_ALIAS, "numParticipants": 0}]
        await router.probe_all()
        assert await (await join(client, ip=EU_IP)).text() == "us"
        assert (await status(client, router))["pinned_room_count"] == 0
        lab.us.rooms.clear()
        await router.probe_all()
        assert await (await join(client, ip=EU_IP)).text() == "eu"


async def test_media_tcp_gate_and_background_recovery(lab):
    media_closed_by_router = asyncio.Event()

    async def media_peer(reader, writer):
        try:
            if await reader.read() == b"":
                media_closed_by_router.set()
        finally:
            writer.close()
            await writer.wait_closed()

    with socket.socket() as port:
        port.bind(("127.0.0.1", 0))  # Reserved, but not listening.
        async with lab.router(media_port=port.getsockname()[1], probe_interval=0.03) as (client, router):
            us = (await status(client, router))["regions"]["us"]
            assert us["livekit_ok"] and us["jwt_ok"] and not us["media_ok"] and not us["ready"]
            assert us["last_error"].startswith("Media TCP:")
            assert await (await join(client, "!before:example.org")).text() == "eu"
            server = await asyncio.start_server(media_peer, sock=port)
            async with server, asyncio.timeout(2):
                await media_closed_by_router.wait()
                while not (await status(client, router))["regions"]["us"]["ready"]:
                    await asyncio.sleep(0.01)
                us = (await status(client, router))["regions"]["us"]
                assert us["media_ok"] and us["media_consecutive_failures"] == 0
                assert us["last_error"] is None
                assert await (await join(client, "!after:example.org")).text() == "us"


@pytest.mark.parametrize(("participants", "expected"), [(0, "eu"), (2, "us")])
async def test_only_occupied_rooms_stay_on_region_after_media_failure(lab, participants, expected):
    async with await asyncio.start_server(lambda _, writer: writer.close(), "127.0.0.1", 0) as media:
        async with lab.router(media_port=media.sockets[0].getsockname()[1], probe_interval=60) as (client, router):
            assert await (await join(client, "!before:example.org")).text() == "us"
            media.close()
            await media.wait_closed()
            await router.probe_all()
            assert await (await join(client, "!first-miss:example.org")).text() == "us"

            # Discover the room while TCP is down, not from a previous inventory.
            lab.us.rooms = [{"name": LIVE_ALIAS, "numParticipants": participants}]
            await router.probe_all()
            assert await (await join(client, ip=EU_IP)).text() == expected
            assert await (await join(client, "!before:example.org")).text() == "eu"
            us = (await status(client, router))["regions"]["us"]
            assert us["livekit_ok"] and us["jwt_ok"] and not us["media_ok"] and not us["ready"]
            assert us["participants"] == participants

            lab.eu.jwt_health_status = 503
            await router.probe_all()
            assert (await client.get("/healthz")).status == 503
            assert (await join(client)).status == (200 if participants else 503)


async def test_initial_probes_run_in_parallel_and_time_out(lab):
    eu_arrived, us_arrived, release = asyncio.Event(), asyncio.Event(), asyncio.Event()

    async def hold_probe(arrived):
        arrived.set()
        await release.wait()

    lab.eu.probe_hook = lambda: hold_probe(eu_arrived)
    lab.us.probe_hook = lambda: hold_probe(us_arrived)

    async def boot_and_check():
        async with lab.router(probe_timeout=0.3, geoip_db_path="") as (client, router):
            snapshot = (await status(client, router))["regions"]
            assert not any(r["livekit_ok"] for r in snapshot.values())
            assert all(
                r["jwt_ok"] and r["media_ok"] and r["last_error"] == "ListRooms: TimeoutError"
                for r in snapshot.values()
            )
        assert router.session.closed
        with pytest.raises(OSError):
            await asyncio.open_connection("127.0.0.1", router.status_port)

    async with asyncio.timeout(3), asyncio.TaskGroup() as tasks:
        startup = tasks.create_task(boot_and_check())
        try:
            await asyncio.wait_for(asyncio.gather(eu_arrived.wait(), us_arrived.wait()), 0.25)
            await startup
        finally:
            release.set()


async def test_probe_failure_threshold_ignores_unhealthy_pins(lab):
    lab.eu.probe_status = lab.us.probe_status = 503
    async with lab.router() as (client, router):
        response = await client.get("/healthz")
        assert response.status == 503 and (await response.json())["status"] == "unavailable"
        lab.us.probe_status = 200
        await router.probe_all()
        assert (await client.get("/healthz")).status == 200
        assert await (await join(client)).text() == "us"
        lab.eu.probe_status = 200
        lab.us.probe_status = 503
        await router.probe_all()
        assert (await status(client, router))["regions"]["us"]["livekit_ok"]
        await router.probe_all()
        us = (await status(client, router))["regions"]["us"]
        assert not us["livekit_ok"] and us["consecutive_failures"] == 2
        assert us["last_error"] == "ListRooms HTTP 503"
        assert await (await join(client)).text() == "eu"


@pytest.mark.parametrize("failure", [500, None, "timeout"])
async def test_new_room_falls_back_and_pins_to_eu(lab, failure):
    released = asyncio.Event()
    async with lab.router(upstream_timeout=0.15) as (client, router):
        if failure == "timeout":
            lab.us.jwt_hook = released.wait
        else:
            lab.us.jwt_status = failure
        try:
            assert await (await join(client)).text() == "eu"
            assert await (await join(client)).text() == "eu"
        finally:
            released.set()
        assert len(lab.us.calls) == 1
        assert len(lab.eu.calls) == 2
        assert (await status(client, router))["pinned_room_count"] == 1


@pytest.mark.parametrize("expected_status", [502, 504])
async def test_gateway_errors_have_cors(lab, expected_status):
    released = asyncio.Event()
    async with lab.router(upstream_timeout=0.15) as (client, _):
        if expected_status == 502:
            lab.eu.jwt_status = None
        else:
            lab.eu.jwt_hook = released.wait
        try:
            response = await client.post("/get_token", json={}, headers={"Origin": "https://example.org"})
            assert response.status == expected_status
            assert response.headers.get("Access-Control-Allow-Origin") == "*"
            assert response.headers.get("Vary") == "Origin"
        finally:
            released.set()


async def test_observed_room_does_not_fail_over_on_token_failure(lab):
    lab.us.rooms = [{"name": LIVE_ALIAS, "numParticipants": 3}]
    lab.us.jwt_health_status = 503
    async with lab.router() as (client, router):
        regions = (await (await client.get("/healthz")).json())["regions"]
        assert regions["us"] == {"livekit_ok": True, "jwt_ok": False, "media_ok": True, "ready": False}
        response = await join(client, ip=EU_IP)
        assert response.status == 503
        assert response.headers.get("Access-Control-Allow-Origin") == "*"
        assert not lab.us.calls and not lab.eu.calls
        assert await (await join(client, "!new:example.org")).text() == "eu"

        lab.us.jwt_health_status = 200
        await router.probe_all()
        for failure in (500, None):
            lab.us.jwt_status = failure
            assert (await join(client, ip=EU_IP)).status == 503
        assert len(lab.us.calls) == 2 and len(lab.eu.calls) == 1


@pytest.mark.parametrize("upstream_status", [401, 403])
async def test_client_errors_do_not_fail_over(lab, upstream_status):
    lab.us.jwt_status = upstream_status
    async with lab.router() as (client, router):
        response = await join(client)
        assert response.status == upstream_status
        assert await response.text() == "us"
        assert not lab.eu.calls
        assert (await status(client, router))["pinned_room_count"] == 0


async def test_forwarding_preserves_request_and_end_to_end_response(lab):
    async with lab.router() as (client, _):
        raw = b' { "room" : "!live:example.org" }\n'
        path = URL("/sfu/get?name=a%2Fb&x=1&x=2", encoded=True)
        safe_headers = {
            "Content-Type": "application/json", "Authorization": "Bearer fixture-value",
            "Accept": "application/json", "Origin": "https://example.org", "User-Agent": "TestRTC/1",
        }
        response = await client.post(
            path, data=raw, headers={**safe_headers, "X-Real-Ip": US_IP, "Cookie": "private=1", "X-Test": "omit"},
        )
        assert response.status == 200 and await response.text() == "us"
        method, path_qs, headers, body = lab.us.calls[0]
        assert (method, path_qs, body) == ("POST", str(path), raw)
        assert {name: headers[name] for name in safe_headers} == safe_headers
        assert not {"X-Real-Ip", "Cookie", "X-Test"}.intersection(headers)
        assert response.headers["Access-Control-Allow-Origin"] == "*"
        assert response.headers.getall("Set-Cookie") == ["one=1", "two=2"]
        assert "X-Upstream-Only" not in response.headers


async def test_invalid_json_and_missing_room_go_default_and_body_is_bounded(lab):
    async def oversized_chunks():
        yield b"x" * sfu.MAX_BODY_BYTES
        yield b"x"

    async with lab.router() as (client, router):
        for raw in [b"not JSON", b"{}", b"[]", b'{"room": 42}', b" " * sfu.MAX_BODY_BYTES]:
            response = await client.post("/sfu/get", data=raw, headers={"X-Real-Ip": US_IP})
            assert await response.text() == "eu"
            assert lab.eu.calls[-1][3] == raw
        response = await client.post("/sfu/get", data=b"x" * (sfu.MAX_BODY_BYTES + 1))
        assert response.status == 413
        assert response.headers.get("Access-Control-Allow-Origin") == "*"
        response = await client.post("/get_token", data=oversized_chunks())
        assert response.status == 413
        assert response.headers.get("Access-Control-Allow-Origin") == "*"
        assert len(lab.eu.calls) == 5 and not lab.us.calls
        assert (await status(client, router))["pinned_room_count"] == 0


async def test_health_preflight_and_private_status(lab):
    lab.us.rooms = [{"name": LIVE_ALIAS, "numParticipants": 3}]
    async with lab.router() as (client, router):
        response = await client.get("/healthz")
        assert response.status == 200 and (await response.json())["status"] == "ok"
        assert (await client.get("/status")).status == 404
        assert (await client.options("/status")).status == 404
        assert (await client.post("/delegate_delayed_leave")).status == 404
        assert (await client.post("/sfu_webhook")).status == 404
        response = await client.options("/get_token?pref=1", headers={**PREFLIGHT_HEADERS, "X-Real-Ip": US_IP})
        assert response.status == 204
        assert response.headers["Access-Control-Allow-Origin"] == "https://example.org"
        assert response.headers["Access-Control-Allow-Methods"] == "POST"
        assert response.headers["Access-Control-Allow-Headers"] == "content-type"
        assert lab.eu.calls[0][:2] == ("OPTIONS", "/get_token?pref=1") and not lab.us.calls
        await join(client)
        telemetry = await status(client, router)
        assert telemetry["pinned_room_count"] == 0
        us = telemetry["regions"]["us"]
        assert isinstance(us.pop("last_probe_ok_ts"), float)
        assert us == {
            "livekit_ok": True, "jwt_ok": True, "media_ok": True, "ready": True, "default": False,
            "participants": 3, "max_participants": 30, "active_room_count": 1,
            "consecutive_failures": 0, "media_consecutive_failures": 0, "last_error": None,
        }
        assert telemetry["regions"]["eu"]["default"] is True
        assert all(value not in json.dumps(telemetry) for value in (LIVE_ROOM, LIVE_ALIAS, US_IP, EU_IP))


async def test_jwt_outage_falls_back_to_healthy_issuer(lab):
    lab.eu.jwt_health_status = 503
    async with lab.router() as (client, router):
        assert (await client.options("/sfu/get", headers=PREFLIGHT_HEADERS)).status == 204
        assert lab.us.calls[0][:2] == ("OPTIONS", "/sfu/get")
        assert await (await client.post("/get_token", json={})).text() == "us"
        assert await (await join(client, ip=EU_IP)).text() == "us"
        assert not lab.eu.calls

        lab.us.jwt_health_status = 503
        await router.probe_all()
        response = await client.get("/healthz")
        assert response.status == 503 and (await response.json())["status"] == "unavailable"
        assert response.headers.get("Access-Control-Allow-Origin") == "*"
        response = await join(client, "!neither:example.org")
        assert response.status == 503
        assert response.headers.get("Access-Control-Allow-Origin") == "*"
        assert (await client.options("/sfu/get", headers=PREFLIGHT_HEADERS)).status == 204
        assert lab.eu.calls[0][:2] == ("OPTIONS", "/sfu/get")

        lab.eu.jwt_health_status = 204
        await router.probe_all()
        assert await (await join(client, "!recovered:example.org")).text() == "eu"
