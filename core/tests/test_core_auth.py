import base64
import tempfile
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, patch

from aiohttp.test_utils import TestClient, TestServer
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec

from pitocore.auth import PAIR_SECONDS, SESSION_IDLE, SESSION_MAX, UNLOCK_IDLE, Auth, check_code, digest, message
from pitocore.config import Config, PERMISSIONS
from pitocore.errors import ApiError
from pitocore.http import create_app
from pitocore.metrics import Metrics
from pitocore.state import State


def key_text(key):
    der = key.public_key().public_bytes(serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo)
    return base64.b64encode(der).decode()


def signature(key, purpose, machine, nonce):
    return base64.b64encode(key.sign(message(purpose, machine, nonce), ec.ECDSA(hashes.SHA256()))).decode()


class TestMetrics(Metrics):
    def measure(self):
        return self.clock(), {'ts': self.wall(), 'cpu': 0, 'ram': {'percent': 0}}, []


class CoreTest(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.enterContext(patch('pitocore.app_update.WindowsDesktop.registry', return_value=None))
        power_off = self.enterContext(patch('pitocore.battery.power_off', AsyncMock(
            side_effect=AssertionError('A core test must never reach the real power-off function'))))
        self.addCleanup(power_off.assert_not_awaited)
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name).resolve()
        self.now = 1000
        self.config = self.settings()
        self.state = State(self.config.data_dir, lambda: self.now)
        self.addCleanup(self.state.close)
        self.auth = Auth(self.state, lambda: self.now)
        options = {'metrics': TestMetrics(30)} | self.app_options()
        app = create_app(self.config, self.state, auth=self.auth, **options)
        self.client = TestClient(TestServer(app))
        self.addAsyncCleanup(self.client.close)
        await self.client.start_server()
        self.key, self.unlock_key = (ec.generate_private_key(ec.SECP256R1()) for _ in range(2))

    def settings(self):
        return Config(self.root / 'private', roots=(self.root,), update_source='')

    def app_options(self):
        return {}

    async def request(self, method, path, expected=200, **options):
        response = await self.client.request(method, '/api/v1' + path, **options)
        self.assertEqual(response.status, expected, (method, path))
        return await response.json() if response.content_type == 'application/json' else None

    def pairing(self, permissions=PERMISSIONS):
        secret = 'synthetic-pairing-secret'
        nonce = digest(secret)
        machine = self.state.machine_id
        self.state.open_pairing(nonce, permissions, PAIR_SECONDS)
        return dict(secret=secret, name='Test device', public_key=key_text(self.key),
                    unlock_key=key_text(self.unlock_key), signature=signature(self.key, 'pair', machine, nonce),
                    unlock_signature=signature(self.unlock_key, 'pair', machine, nonce))

    async def register(self, permissions=PERMISSIONS):
        data = self.pairing(permissions)
        await self.request('POST', '/pair', json=data)
        return self.state.approve_pairing(digest(data['secret']))

    async def challenge(self):
        return (await self.request('POST', '/auth/challenge'))['nonce']

    async def credentials(self, device, purpose='session', key=None, machine=None, nonce=None):
        nonce = nonce or await self.challenge()
        return dict(device_id=device, nonce=nonce, signature=signature(
            key or self.key, purpose, machine or self.state.machine_id, nonce))

    async def sign_in(self, device):
        result = await self.request('POST', '/auth/session', json=await self.credentials(device))
        return {'Authorization': 'Bearer ' + result['token']}

    async def unlock(self, device, headers):
        await self.request('POST', '/auth/unlock', headers=headers,
                           json=await self.credentials(device, 'unlock', self.unlock_key))


class PairingTests(CoreTest):
    async def test_claim_reuse_approval_and_revocation(self):
        data = self.pairing()
        code = await self.request('POST', '/pair', json=data)
        self.assertEqual(code['code'], check_code(data['secret'], data['public_key'], data['unlock_key']))
        self.assertEqual(await self.request('POST', '/pair/status', json={'secret': data['secret']}),
                         {'status': 'claimed', 'device_id': None})
        self.assertEqual(self.state.devices(), [])
        await self.request('POST', '/pair/approve', 404, json=data)
        await self.request('POST', '/pair', 403, json=data)
        device = self.state.approve_pairing(digest(data['secret']))
        self.assertEqual((await self.request('POST', '/pair/status', json={'secret': data['secret']}))['device_id'],
                         device)
        headers = await self.sign_in(device)
        self.assertTrue(self.state.revoke(device))
        await self.request('GET', '/audit', 401, headers=headers)
        await self.request('POST', '/auth/session', 401, json=await self.credentials(device))

    async def test_expired_pairing(self):
        data = self.pairing()
        self.now += PAIR_SECONDS
        await self.request('POST', '/pair', 403, json=data)
        await self.request('POST', '/pair/status', 403, json={'secret': data['secret']})

    async def test_wrong_signature_and_swapped_keys(self):
        data = self.pairing()
        await self.request('POST', '/pair', 403, json=dict(data, signature=data['unlock_signature']))
        await self.request('POST', '/pair', 403,
                           json=dict(data, public_key=data['unlock_key'], unlock_key=data['public_key']))
        await self.request('POST', '/pair', json=data)
        device = self.state.approve_pairing(digest(data['secret']))
        await self.request('POST', '/auth/session', 401, json=await self.credentials(device, key=self.unlock_key))
        headers = await self.sign_in(device)
        await self.request('POST', '/auth/unlock', 403, headers=headers, json=await self.credentials(device, 'unlock'))

class SessionTests(CoreTest):
    async def test_replay_purpose_machine_and_nonce_expiry(self):
        device = await self.register()
        creds = await self.credentials(device)
        await self.request('POST', '/auth/session', json=creds)
        await self.request('POST', '/auth/session', 401, json=creds)
        for options in ({'purpose': 'unlock'}, {'machine': 'other-machine'}):
            invalid = await self.credentials(device, **options)
            await self.request('POST', '/auth/session', 401, json=invalid)
        expired = await self.credentials(device)
        self.now += 60
        await self.request('POST', '/auth/session', 401, json=expired)

    async def test_idle_and_max_lifetimes(self):
        device = await self.register()
        headers = await self.sign_in(device)
        self.now += SESSION_IDLE
        await self.request('GET', '/audit', 401, headers=headers)
        headers = await self.sign_in(device)
        for _ in range(SESSION_MAX // 1200 - 1):
            self.now += 1200
            await self.request('GET', '/audit', headers=headers)
        self.now += 1200
        await self.request('GET', '/audit', 401, headers=headers)

    async def test_unlock_idle_lock_and_sign_out(self):
        device = await self.register()
        headers = await self.sign_in(device)
        key = digest(headers['Authorization'].split()[1])
        self.assertIn(key, self.auth.sessions)
        await self.unlock(device, headers)
        self.auth.require(key, 'files')
        self.now += UNLOCK_IDLE
        await self.request('GET', '/audit', headers=headers)
        with self.assertRaisesRegex(ApiError, 'Unlock'):
            self.auth.require(key, 'files')
        await self.unlock(device, headers)
        await self.request('POST', '/auth/lock', 204, headers=headers)
        with self.assertRaisesRegex(ApiError, 'Unlock'):
            self.auth.require(key, 'control')
        await self.request('DELETE', '/auth/session', 204, headers=headers)
        await self.request('GET', '/audit', 401, headers=headers)

    async def test_hello_origin_and_json_limit(self):
        self.assertEqual(await self.request('GET', '/hello'), {'api': 1, 'machine_id': self.state.machine_id})
        await self.request('GET', '/hello', 403, headers={'Origin': 'null'})
        await self.request('POST', '/pair', 413, json={'secret': 'a' * 65536})
