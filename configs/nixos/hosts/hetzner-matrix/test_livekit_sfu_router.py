import asyncio
import json
import secrets
import socket
import time
from contextlib import AsyncExitStack, asynccontextmanager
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
LIVE_ALIAS = "kaGZTaRQRZ2l9ngCvFbx6fqcv3gdNQTex201xBlUwr4"


class Peer:
    def __init__(self, name, tmp_path):
        self.name = name
        self.rooms = []
        self.calls = []
        self.jwt_status = 200
        self.probe_status = 200
        self.probe_hook = None
        self.jwt_hook = None
        self.secret = secrets.token_hex(32)
        self.key_file = tmp_path / f"{name}.keys"
        self.key_file.write_text(f"\n # comment\n  {name}: {self.secret}\nunused: ignored\n")
        app = web.Application()
        app.router.add_post(sfu.LIST_ROOMS_PATH, self.list_rooms)
        app.router.add_route("*", "/{tail:.*}", self.token)
        self.server = TestServer(app)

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
    class GeoIP:
        def __enter__(self):
            return self

        def __exit__(self, *_args):
            pass

        def get(self, address):
            locations = {US_IP: (47.6, -122.3), EU_IP: (48.9, 2.3)}
            if address in locations:
                lat, lon = locations[address]
                return {"location": {"latitude": lat, "longitude": lon}}
            return None

    monkeypatch.setattr(sfu.maxminddb, "open_database", lambda path: GeoIP())
    peers = [Peer(name, tmp_path) for name in ("eu", "us")]
    async with AsyncExitStack() as stack:
        for peer in peers:
            await stack.enter_async_context(peer.server)
        yield Lab(*peers)


async def join(client, room=LIVE_ROOM, ip=US_IP, *, path="/sfu/get", **fields):
    return await client.post(path, json={"room": room, **fields}, headers={"X-Real-Ip": ip})


async def status(client, router):
    async with client.session.get(f"http://127.0.0.1:{router.status_port}/status") as response:
        assert response.status == 200
        return await response.json()


@pytest.mark.parametrize(("path", "payload", "alias"), [
    ("/sfu/get", {"room": "!雪:example.org"}, "rHeMnXmDpmuCsKtO+Hve+4mP+/toEJ540rbomwdQ4dY"),
    ("/get_token", {"room_id": "!slot:example.org", "slot_id": "m.call#SECOND"},
     "aLdYlhShuOP1wfoJWITsVPUj1L7CDVI9zEcgFWFsPig"),
    ("/get_token", {"room": LIVE_ROOM, "room_id": "", "slot_id": None}, LIVE_ALIAS),
])
async def test_go_alias_pins_to_probed_room(lab, path, payload, alias):
    lab.us.rooms = [{"name": alias, "numParticipants": 1}]
    async with lab.router() as (client, _):
        response = await client.post(path, json=payload, headers={"X-Real-Ip": EU_IP})
        assert response.status == 200
        assert await response.text() == "us"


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
    lab.us.rooms = [{"name": LIVE_ALIAS, "num_participants": 0}, {"name": "other", "numParticipants": 3}]
    async with lab.router() as (client, router):
        snapshot = await status(client, router)
        assert snapshot["pinned_room_count"] == 0
        assert snapshot["regions"]["us"]["active_room_count"] == 2
        assert snapshot["regions"]["us"]["participants"] == 3
        assert await (await join(client, ip=EU_IP)).text() == "us"
        lab.eu.rooms = [{"name": LIVE_ALIAS, "numParticipants": 0}]
        await router.probe_all()
        assert await (await join(client)).text() == "eu"  # Equal counts: default wins, even with US cached.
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
            second = asyncio.create_task(join(
                client, ip=EU_IP, path="/get_token", room_id=LIVE_ROOM, slot_id="m.call#ROOM",
            ))
            with pytest.raises(TimeoutError):
                await asyncio.wait_for(second_reached_eu.wait(), 0.1)
        finally:
            release.set()
            responses = await asyncio.gather(first, *([second] if second else []))
        assert [await response.text() for response in responses] == ["us", "us"]
        assert not lab.eu.calls
        assert not router.locks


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
            assert not us["healthy"] and us["media_tcp_ok"] is False
            assert us["last_error"].startswith("Media TCP:")
            assert await (await join(client, "!before:example.org")).text() == "eu"
            server = await asyncio.start_server(media_peer, sock=port)
            async with server, asyncio.timeout(2):
                await media_closed_by_router.wait()
                while not (await status(client, router))["regions"]["us"]["healthy"]:
                    await asyncio.sleep(0.01)
                us = (await status(client, router))["regions"]["us"]
                assert us["media_tcp_ok"] is True
                assert us["consecutive_failures"] == 0
                assert us["last_error"] is None
                assert await (await join(client, "!after:example.org")).text() == "us"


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
            assert snapshot["eu"]["healthy"]
            assert not snapshot["us"]["healthy"]
            assert all(r["last_error"] == "TimeoutError" for r in snapshot.values())
        assert router.session.closed
        with pytest.raises(OSError):
            await asyncio.open_connection("127.0.0.1", router.status_port)

    async with asyncio.timeout(3):
        startup = asyncio.create_task(boot_and_check())
        try:
            await asyncio.wait_for(asyncio.gather(eu_arrived.wait(), us_arrived.wait()), 0.25)
        finally:
            try:
                await startup
            finally:
                release.set()


async def test_probe_failure_threshold_ignores_unhealthy_pins(lab):
    lab.eu.probe_status = 503
    async with lab.router() as (client, router):
        snapshot = (await status(client, router))["regions"]
        assert snapshot["eu"]["healthy"] and snapshot["eu"]["consecutive_failures"] == 1
        assert await (await join(client)).text() == "us"
        lab.eu.probe_status = 200
        lab.us.probe_status = 503
        await router.probe_all()
        assert (await status(client, router))["regions"]["us"]["healthy"]
        await router.probe_all()
        us = (await status(client, router))["regions"]["us"]
        assert not us["healthy"] and us["consecutive_failures"] == 2
        assert us["last_error"] == "ListRooms HTTP 503"
        assert await (await join(client)).text() == "eu"


@pytest.mark.parametrize("failure", [500, None, "timeout"])
async def test_failover_retries_and_repins_once(lab, failure):
    released = asyncio.Event()
    async with lab.router(upstream_timeout=0.15) as (client, router):
        assert await (await join(client)).text() == "us"
        if failure == "timeout":
            lab.us.jwt_hook = released.wait
        else:
            lab.us.jwt_status = failure
        try:
            assert await (await join(client)).text() == "eu"
            assert await (await join(client)).text() == "eu"
        finally:
            released.set()
        assert len(lab.us.calls) == 2
        assert len(lab.eu.calls) == 2
        assert (await status(client, router))["pinned_room_count"] == 1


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
        response = await client.post("/get_token", data=oversized_chunks())
        assert response.status == 413
        assert len(lab.eu.calls) == 5 and not lab.us.calls
        assert (await status(client, router))["pinned_room_count"] == 0


async def test_health_preflight_and_private_status(lab):
    lab.us.rooms = [{"name": LIVE_ALIAS, "numParticipants": 3}]
    async with lab.router() as (client, router):
        response = await client.get("/healthz")
        assert response.status == 200 and await response.json() == {"status": "ok"}
        assert (await client.get("/status")).status == 404
        assert (await client.options("/status")).status == 404
        response = await client.options("/get_token?pref=1", headers={
            "Origin": "https://example.org", "Access-Control-Request-Method": "POST",
            "Access-Control-Request-Headers": "content-type", "X-Real-Ip": US_IP,
        })
        assert response.status == 204
        assert response.headers["Access-Control-Allow-Origin"] == "https://example.org"
        assert response.headers["Access-Control-Allow-Methods"] == "POST"
        assert response.headers["Access-Control-Allow-Headers"] == "content-type"
        assert lab.eu.calls[0][:2] == ("OPTIONS", "/get_token?pref=1") and not lab.us.calls
        await join(client)
        telemetry = await status(client, router)
        assert telemetry["pinned_room_count"] == 1
        us = telemetry["regions"]["us"]
        assert isinstance(us.pop("last_probe_ok_ts"), float)
        assert us == {
            "healthy": True, "default": False, "participants": 3, "max_participants": 30,
            "active_room_count": 1, "media_tcp_ok": None, "consecutive_failures": 0, "last_error": None,
        }
        assert telemetry["regions"]["eu"]["default"] is True
        assert all(value not in json.dumps(telemetry) for value in (LIVE_ROOM, LIVE_ALIAS, US_IP, EU_IP))
