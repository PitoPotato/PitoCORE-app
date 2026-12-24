import asyncio
import base64
import json
import sys
import threading
from contextlib import asynccontextmanager
from unittest import skipUnless
from unittest.mock import patch

from aiohttp import WSMsgType
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec

from pitocore.__main__ import main
from pitocore.auth import PAIR_SECONDS, digest
from pitocore.errors import ApiError
from pitocore.group import ADMIT_SECONDS, JOIN_SECONDS, MESSAGE_LIMIT, STATEMENT_LIMIT, Mailboxes
from pitocore.state import State, database
from pitocore.terminal import Terminal
from test_core_auth import CoreTest, key_text, signature


def keys():
    return tuple(ec.generate_private_key(ec.SECP256R1()) for _ in range(2))


def entry(pair):
    return dict(name='Other device', public_key=key_text(pair[0]), unlock_key=key_text(pair[1]))


def signed(data, signer):
    body = data if isinstance(data, str) else json.dumps(data, ensure_ascii=False)
    proof = signer.sign(('pitocore/v1/statement\n' + body).encode(), ec.ECDSA(hashes.SHA256()))
    return dict(body=body, signer=key_text(signer), signature=base64.b64encode(proof).decode())


class GroupTests(CoreTest):
    async def owner(self):
        device = await self.register(('view', 'terminal', 'files'))
        return device, await self.sign_in(device)

    def admit(self, *devices):
        return dict(type='admit', issued=self.now, expires=self.now + ADMIT_SECONDS, devices=list(devices))

    def revoke(self, *public_keys):
        return signed(dict(type='revoke', issued=self.now, public_keys=list(public_keys)), self.unlock_key)

    def machine(self):
        return dict(type='machine', issued=self.now, machine_id=self.state.machine_id,
                    url='https://fixture.example.invalid:8445', name='Fixture máy')

    async def test_forward_exact_statement_with_signer_permissions(self):
        owner, headers = await self.owner()
        known = self.state.device(owner)
        first = keys()
        data = self.admit(entry(first), dict(name='Unchanged', public_key=known['public_key'],
                                            unlock_key=known['unlock_key']))
        envelope = signed(json.dumps(data, ensure_ascii=False, indent=2) + '\n', self.unlock_key)
        for _ in range(2):
            await self.request('POST', '/group', 204, headers=headers, json=envelope)
        machine = signed(self.machine(), self.unlock_key)
        await self.request('POST', '/group', 204, headers=headers, json=machine)
        snapshot = await self.request('GET', '/group', headers=headers)
        self.assertEqual(snapshot['statements'], [envelope, machine])
        devices = {device['id']: device for device in snapshot['devices']}
        self.assertEqual(devices[owner], known)
        new = digest(key_text(first[0]))[:24]
        self.assertEqual(devices[new], dict(entry(first), id=new, permissions=known['permissions'],
                                            created=self.now, seen=None))
        await self.request('POST', '/auth/session', json=await self.credentials(new, key=first[0]))
        self.assertEqual(self.state.audits(1)[0]['device_id'], owner)

    async def test_forged_altered_unknown_expired_and_view_only_signatures(self):
        owner, headers = await self.owner()
        data = self.admit(entry(keys()))
        good = signed(data, self.unlock_key)
        invalid = [
            (dict(good, signature=signed(data, keys()[0])['signature']), 'bad_signature', owner),
            (dict(good, body='{'), 'bad_signature', owner),
            (signed(data, keys()[0]), 'not_permitted', None),
            (signed(dict(data, issued=self.now - 1, expires=self.now), self.unlock_key), 'statement_expired', owner),
        ]
        self.state.run('DELETE FROM pairings')
        self.key, self.unlock_key = keys()
        viewer = await self.register(('view',))
        invalid.append((signed(data, self.unlock_key), 'not_permitted', viewer))
        for envelope, code, signer in invalid:
            with self.subTest(code=code):
                response = await self.request('POST', '/group', 403, headers=headers, json=envelope)
                self.assertEqual(response['error']['code'], code)
                self.assertEqual((self.state.audits(1)[0]['device_id'], self.state.audits(1)[0]['result']), (signer, code))
        self.assertEqual((await self.request('GET', '/group', headers=headers))['statements'], [])
        self.assertEqual(len(self.state.devices()), 2)
        await self.request('POST', '/group', 204, headers=await self.sign_in(viewer), json=good)

    async def test_strict_statement_fields_and_utf8_size(self):
        _, headers = await self.owner()
        device = entry(keys())
        machine = self.machine()
        admit = self.admit(device)
        invalid = [
            '{', '[]', '{"type":"machine","type":"machine"}',
            json.dumps(admit).replace('"name":', '"name":"duplicate","name":'),
            dict(machine, unknown=True), dict(machine, issued=True), dict(machine, issued=1.0),
            dict(machine, issued=-1), dict(machine, issued=2**53), dict(machine, issued=float('nan')),
            dict(machine, machine_id='wrong'), dict(machine, name=' '), dict(machine, name='a' * 61),
            dict(machine, name='bad\nname'), json.dumps(dict(machine, name='\ud800')),
            dict(admit, devices=[]), dict(admit, devices={}), dict(admit, expires=True),
            dict(admit, expires=self.now + ADMIT_SECONDS + 1),
            self.admit(dict(device, permissions=['control'])), self.admit(dict(device, public_key=7)),
            self.admit(dict(device, public_key='not-a-p256-key')),
            self.admit(dict(device, unlock_key=device['public_key'])),
            dict(type='revoke', issued=self.now, public_keys=[]),
            dict(type='revoke', issued=self.now, public_keys=['invalid']),
        ]
        invalid += [dict(machine, url=url) for url in (
            'http://fixture.invalid', 'https://', 'https://a..invalid', 'https://a.invalid:0',
            'https://a.invalid:65536', 'https://a.invalid:', 'https://a.invalid/path', 'https://a.invalid?',
            'https://fixture.invalid#', 'https://user@fixture.invalid', 'https://a.invalid\r',
        )]
        for case, data in enumerate(invalid):
            with self.subTest(case=case):
                await self.request('POST', '/group', 400, headers=headers, json=signed(data, self.unlock_key))
        raw = json.dumps(machine, ensure_ascii=False)
        within = raw + ' ' * (MESSAGE_LIMIT - len(raw.encode()))
        await self.request('POST', '/group', 204, headers=headers, json=signed(within, self.unlock_key))
        await self.request('POST', '/group', 400, headers=headers, json=signed(within + ' ', self.unlock_key))
        envelope = signed(machine, self.unlock_key)
        await self.request('POST', '/group', 400, headers=headers, json=dict(envelope, extra=0))
        await self.request('POST', '/group', 400, headers=headers,
                           data=json.dumps(envelope).replace('"signer":', '"signer":null,"signer":'))
        self.assertEqual(len((await self.request('GET', '/group', headers=headers))['statements']), 1)

    async def test_admission_allows_ten_minutes_clock_skew(self):
        _, headers = await self.owner()
        device = entry(keys())
        data = self.admit(device)
        for skew, expected in ((601, 400), (600, 204)):
            with self.subTest(skew=skew):
                envelope = signed(dict(data, issued=data['issued'] + skew, expires=data['expires'] + skew),
                                  self.unlock_key)
                await self.request('POST', '/group', expected, headers=headers, json=envelope)
                result = await self.request('GET', '/group', headers=headers)
                self.assertEqual(result['statements'], [envelope] if expected == 204 else [])
                self.assertEqual(self.state.device(digest(device['public_key'])[:24]) is not None, expected == 204)

    async def test_revocation_received_before_mixed_admission(self):
        owner, headers = await self.owner()
        allowed, blocked = entry(keys()), entry(keys())
        admit = signed(self.admit(allowed, blocked), self.unlock_key)
        self.now += 60
        revoke = self.revoke(blocked['unlock_key'])
        await self.request('POST', '/group', 204, headers=headers, json=revoke)
        for _ in range(2):
            await self.request('POST', '/group', 204, headers=headers, json=admit)
        snapshot = await self.request('GET', '/group', headers=headers)
        allowed_id = digest(allowed['public_key'])[:24]
        self.assertEqual({device['id'] for device in snapshot['devices']}, {owner, allowed_id})
        self.assertEqual(snapshot['statements'], [revoke, admit])
        self.assertEqual(self.state.audits(1)[0]['result'], 'ok')

    async def test_revocation_marks_block_admission_pairing_rekey_and_signer(self):
        owner, headers = await self.owner()
        await self.unlock(owner, headers)
        new, blocked = keys(), keys()
        hashed = digest('pending-pairing')
        self.state.open_pairing(hashed, ('view',), PAIR_SECONDS)
        self.assertTrue(self.state.claim_pairing(hashed, 'Pending', *map(key_text, blocked), '123456'))
        await self.request('POST', '/group', 204, headers=headers, json=self.revoke(key_text(blocked[0])))
        with self.assertRaises(ApiError) as denied:
            self.state.approve_pairing(hashed)
        self.assertEqual(denied.exception.code, 'revoked_key')
        secret = 'fixture-second-pairing'
        nonce = digest(secret)
        self.state.open_pairing(nonce, ('view',), PAIR_SECONDS)
        pairing = dict(entry(blocked), secret=secret,
                       signature=signature(blocked[0], 'pair', self.state.machine_id, nonce),
                       unlock_signature=signature(blocked[1], 'pair', self.state.machine_id, nonce))
        self.assertEqual((await self.request('POST', '/pair', 403, json=pairing))['error']['code'], 'revoked_key')
        self.assertEqual((await self.request('PUT', '/devices/me/keys', 403, headers=headers,
                                            json=self.rekey_body(owner, blocked)))['error']['code'], 'revoked_key')
        envelope = signed(self.admit(entry(blocked)), self.unlock_key)
        self.assertEqual((await self.request('POST', '/group', 403, headers=headers,
                                            json=envelope))['error']['code'], 'revoked_key')
        self.assertEqual([row['id'] for row in self.state.devices()], [owner])
        admitted = signed(self.admit(entry(new)), self.unlock_key)
        await self.request('POST', '/group', 204, headers=headers, json=admitted)
        await self.request('POST', '/group', 204, headers=headers, json=self.revoke(key_text(new[1])))
        self.assertEqual((await self.request('POST', '/group', 403, headers=headers,
                                            json=admitted))['error']['code'], 'revoked_key')
        removed = signed(self.machine(), new[1])
        self.assertEqual((await self.request('POST', '/group', 403, headers=headers,
                                            json=removed))['error']['code'], 'not_permitted')
        audit = self.state.audits(1)[0]
        self.assertEqual(audit['device_id'], digest(key_text(new[0]))[:24])
        self.assertIsNotNone(self.state.one('SELECT 1 FROM revoked_keys WHERE key=?', key_text(new[0])))

    def rekey_body(self, device, pair):
        return dict(public_key=key_text(pair[0]), unlock_key=key_text(pair[1]),
                    signature=signature(pair[0], 'rekey', self.state.machine_id, device),
                    unlock_signature=signature(pair[1], 'rekey', self.state.machine_id, device))

    async def test_rekey_requires_unlock_and_both_new_proofs(self):
        device = await self.register(('view',))
        headers = await self.sign_in(device)
        before = self.state.device(device)
        new = keys()
        data = self.rekey_body(device, new)
        await self.request('PUT', '/devices/me/keys', 403, headers=headers, json=data)
        await self.unlock(device, headers)
        for proof in ('signature', 'unlock_signature'):
            result = await self.request('PUT', '/devices/me/keys', 403, headers=headers,
                                        json=dict(data, **{proof: 'invalid'}))
            self.assertEqual(result['error']['code'], 'bad_signature')
            self.assertEqual(self.state.device(device), before)
        self.assertEqual(await self.request('PUT', '/devices/me/keys', headers=headers, json=data),
                         {'device_id': device})
        self.assertEqual(self.state.device(device),
                         dict(before, public_key=key_text(new[0]), unlock_key=key_text(new[1])))
        await self.request('GET', '/group', 401, headers=headers)
        await self.request('POST', '/auth/session', 401, json=await self.credentials(device))
        self.key, self.unlock_key = new
        await self.unlock(device, await self.sign_in(device))

    async def test_revocation_matches_an_alternate_key_encoding(self):
        _, headers = await self.owner()
        pair = keys()
        canonical = key_text(pair[0])
        alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
        # The legacy pairing accepts nonzero Base64 pad bits for the same public key.
        alternate = canonical[:-3] + alphabet[alphabet.index(canonical[-3]) + 1] + '=='
        self.assertEqual(base64.b64decode(alternate), base64.b64decode(canonical))
        secret = 'fixture-alternate-key'
        hashed = digest(secret)
        self.state.open_pairing(hashed, ('view',), PAIR_SECONDS)
        await self.request('POST', '/pair', json=dict(
            entry(pair), secret=secret, public_key=alternate,
            signature=signature(pair[0], 'pair', self.state.machine_id, hashed),
            unlock_signature=signature(pair[1], 'pair', self.state.machine_id, hashed)))
        device = self.state.approve_pairing(hashed)
        await self.request('POST', '/group', 204, headers=headers, json=self.revoke(canonical))
        self.assertIsNone(self.state.device(device))
        self.assertIsNotNone(self.state.one('SELECT 1 FROM revoked_keys WHERE key=?', key_text(pair[1])))

    async def test_separate_connection_revocation_wins_over_statement(self):
        owner, _ = await self.owner()
        envelope = signed(self.machine(), self.unlock_key)
        external = State(self.state.folder, self.state.clock)
        self.addCleanup(external.close)
        revoking, finish, writing = (threading.Event() for _ in range(3))
        audit = external._audit

        def hold(*args):
            revoking.set()
            self.assertTrue(finish.wait(5))
            audit(*args)

        def notice(sql):
            if sql == 'BEGIN IMMEDIATE':
                writing.set()

        with patch.object(external, '_audit', side_effect=hold):
            self.state.db.set_trace_callback(notice)
            try:
                removal = asyncio.create_task(asyncio.to_thread(external.revoke, owner))
                self.assertTrue(await asyncio.to_thread(revoking.wait, 5))
                submit = asyncio.create_task(asyncio.to_thread(self.state.apply_statement, envelope))
                self.assertTrue(await asyncio.to_thread(writing.wait, 5))
            finally:
                finish.set()
            try:
                self.assertTrue(await removal)
                with self.assertRaises(ApiError) as denied:
                    await submit
            finally:
                self.state.db.set_trace_callback(None)
        self.assertEqual(denied.exception.code, 'not_permitted')
        self.assertEqual(self.state.group()['statements'], [])

    async def test_statement_limit_and_transaction_rollback(self):
        owner, _ = await self.owner()
        expired = signed(dict(self.admit(entry(keys())), expires=self.now + 1), self.unlock_key)
        self.state.apply_statement(signed(self.machine(), self.unlock_key))
        self.state.apply_statement(expired)
        marked = key_text(keys()[0])
        revocation = self.revoke(marked)
        self.state.apply_statement(revocation)
        self.now += 2
        for number in range(STATEMENT_LIMIT - 2):
            self.state.apply_statement(signed(dict(self.machine(), name=f'Fixture {number}'), self.unlock_key))
        kept = self.state.group()['statements']
        self.assertEqual(len(kept), STATEMENT_LIMIT)
        self.assertEqual(kept[1], revocation)
        self.assertIsNone(self.state.one('SELECT 1 FROM group_statements WHERE body=?', expired['body']))
        self.state.apply_statement(signed(dict(self.machine(), name='Fixture final'), self.unlock_key))
        self.state.apply_statement(signed(dict(self.machine(), name='Fixture last'), self.unlock_key))
        self.assertNotIn(revocation, self.state.group()['statements'])
        self.assertIsNotNone(self.state.one('SELECT 1 FROM revoked_keys WHERE key=?', marked))
        before = self.state.group()
        attempts = self.state.audits(1)

        def failed_audit(*_):
            raise RuntimeError('Fixture failed audit')

        with patch.object(self.state, '_audit', side_effect=failed_audit), self.assertRaises(RuntimeError):
            self.state.apply_statement(self.revoke(key_text(self.key)))
        self.assertEqual(self.state.group(), before)
        self.assertEqual(self.state.audits(1), attempts)
        self.assertIsNone(self.state.one('SELECT 1 FROM revoked_keys WHERE key=?', key_text(self.key)))
        self.assertIsNotNone(self.state.device(owner))

    async def test_previous_schema_keeps_existing_device_usable(self):
        owner, _ = await self.owner()
        before = self.state.device(owner)
        db = database(self.root / 'legacy', 'pitocore.db')
        try:
            with db:
                for table in ('meta', 'devices', 'pairings', 'audit'):
                    db.execute(self.state.one('SELECT sql FROM sqlite_master WHERE name=?', table)['sql'])
                db.execute('INSERT INTO meta VALUES (?,?)', ('machine_id', self.state.machine_id))
                db.execute('INSERT INTO devices VALUES (?,?,?,?,?,?,?)', (
                    owner, before['name'], before['public_key'], before['unlock_key'],
                    json.dumps(before['permissions']), before['created'], before['seen']))
        finally:
            db.close()
        legacy = State(self.root / 'legacy', self.state.clock)
        self.addCleanup(legacy.close)
        self.assertEqual(legacy.machine_id, self.state.machine_id)
        self.assertEqual(legacy.group(), {'statements': [], 'devices': [before]})
        self.assertIsNotNone(legacy.one("SELECT 1 FROM sqlite_master WHERE name='revoked_keys'"))
        auth = type(self.auth)(legacy, self.auth.clock)
        nonce = auth.challenge()
        token, device = auth.open(owner, nonce, signature(self.key, 'session', legacy.machine_id, nonce))
        self.assertEqual(device, before)
        nonce = auth.challenge()
        auth.unlock(digest(token), device, nonce, signature(self.unlock_key, 'unlock', legacy.machine_id, nonce))
        self.assertEqual(auth.require(digest(token), 'terminal')['id'], owner)


class JoinTests(CoreTest):
    async def test_mailbox_request_reply_claim_expiry_and_public_limit(self):
        device = await self.register()
        headers = await self.sign_in(device)
        path = '/join/' + digest('fixture-mailbox')
        request = {'body': 'request with exact spacing ', 'mac': digest('fixture-request-mac')}
        reply = {'body': 'reply\n', 'mac': digest('fixture-reply-mac')}
        missing = await self.request('GET', path, 404)
        self.assertEqual(await self.request('POST', path, 404, json=request), missing)
        await self.request('PUT', path, 401, json=reply)
        await self.request('PUT', path, 403, headers=headers)
        await self.unlock(device, headers)
        await self.request('PUT', path, 204, headers=headers)
        await self.request('POST', path, 400, json=dict(request, body='é' * (MESSAGE_LIMIT // 2 + 1)))
        await self.request('POST', path, 413, data='a' * 65537)
        await self.request('POST', path, 204, json=request)
        await self.request('POST', path, 409, json=request)
        await self.request('PUT', path, 204, headers=headers, json=reply)
        self.assertEqual(await self.request('GET', path), {'request': request, 'reply': reply})
        self.now += JOIN_SECONDS
        self.assertEqual(await self.request('GET', path, 404), missing)
        self.assertEqual(await self.request('POST', path, 404, json=request), missing)
        await self.request('PUT', path, 204, headers=headers, json=reply)
        self.assertEqual(await self.request('GET', path), {'request': None, 'reply': reply})

    async def test_mailbox_caps_and_owner_isolation(self):
        boxes = Mailboxes(lambda: self.now)
        for device in range(8):
            for mailbox in range(8):
                boxes.put(digest(f'{device}:{mailbox}'), device, {})
            with self.assertRaises(ApiError) as per_device:
                boxes.put(digest(f'{device}:extra'), device, {})
            self.assertEqual(per_device.exception.code, 'mailbox_full')
        with self.assertRaises(ApiError) as globally:
            boxes.put(digest('extra'), 'another device', {})
        self.assertEqual(globally.exception.code, 'mailbox_full')
        with self.assertRaises(ApiError) as other_owner:
            boxes.put(digest('0:0'), 1, {})
        self.assertEqual(other_owner.exception.code, 'not_found')
        self.now += JOIN_SECONDS
        boxes.put(digest('extra'), 'another device', {})
        self.assertEqual(len(boxes.boxes), 1)


class FakeTerminal:
    def __init__(self):
        self.replaced = asyncio.Event()
        self.detached = asyncio.Event()

    async def sessions(self):
        return []

    async def check(self, session):
        return session

    @asynccontextmanager
    async def client(self, session, cols, rows):
        try:
            yield self
        finally:
            self.detached.set()

    async def read(self):
        await asyncio.Future()

    async def relay(self, master, ws, authorize):
        return await Terminal.relay_io(None, ws, authorize, stream=master)


class GroupLiveTests(CoreTest):
    def app_options(self):
        self.terminal = FakeTerminal()
        return {'terminal': self.terminal}

    async def test_revocation_ends_terminal_and_event_stream(self):
        owner = await self.register()
        owner_headers = await self.sign_in(owner)
        target_keys = keys()
        admission = dict(type='admit', issued=self.now, expires=self.now + 300, devices=[entry(target_keys)])
        await self.request('POST', '/group', 204, headers=owner_headers, json=signed(admission, self.unlock_key))
        target = digest(key_text(target_keys[0]))[:24]
        target_token = await self.request('POST', '/auth/session', json=await self.credentials(target, key=target_keys[0]))
        target_headers = {'Authorization': 'Bearer ' + target_token['token']}
        await self.request('POST', '/auth/unlock', headers=target_headers,
                           json=await self.credentials(target, 'unlock', target_keys[1]))
        async with (
            self.client.ws_connect('/api/v1/terminal/sessions/1/attach', headers=target_headers) as terminal,
            self.client.ws_connect('/api/v1/events', headers=target_headers) as events,
        ):
            self.assertEqual((await events.receive_json(timeout=2))['type'], 'reset')
            revoke = dict(type='revoke', issued=self.now, public_keys=[key_text(target_keys[0])])
            await self.request('POST', '/group', 204, headers=owner_headers, json=signed(revoke, self.unlock_key))
            self.assertEqual((await terminal.receive(timeout=2)).type, WSMsgType.CLOSE)
            async with asyncio.timeout(2):
                while (event := await events.receive()).type == WSMsgType.TEXT:
                    pass
            self.assertEqual((event.type, event.data), (WSMsgType.CLOSE, 4001))
        self.assertEqual(terminal.close_code, 4001)
        self.assertTrue(self.terminal.detached.is_set())
        await self.request('GET', '/group', 401, headers=target_headers)
        await self.request('DELETE', f'/devices/{owner}', 403, headers=owner_headers)
        await self.unlock(owner, owner_headers)
        await self.request('DELETE', f'/devices/{owner}', 204, headers=owner_headers)
        await self.request('GET', '/group', 401, headers=owner_headers)

    @skipUnless(sys.platform == 'win32', 'Windows observes CLI writes through the database')
    async def test_cli_revocation_wakes_idle_event_stream(self):
        device = await self.register()
        headers = await self.sign_in(device)
        async with self.client.ws_connect('/api/v1/events', headers=headers) as events:
            self.assertEqual((await events.receive_json(timeout=2))['type'], 'reset')
            with patch('pitocore.config.Config.load', return_value=self.config), patch('builtins.print'):
                self.assertEqual(await asyncio.to_thread(main, ['revoke', device]), 0)
            async with asyncio.timeout(5):
                while (event := await events.receive()).type == WSMsgType.TEXT:
                    pass
            self.assertEqual((event.type, event.data), (WSMsgType.CLOSE, 4001))
