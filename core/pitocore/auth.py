"""Device keys instead of passwords.

A device has two ECDSA P-256 keys. `public_key` opens a session that may only look. `unlock_key` is meant to be
kept behind a fingerprint or PIN on the device; signing with it unlocks files, terminal and control for a while.
P-256 is used because both the Android Keystore and Windows can keep such a key in hardware.
"""
import base64
import binascii
import hashlib
import secrets
import threading
import time

from cryptography.exceptions import InvalidSignature, UnsupportedAlgorithm
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec

from .errors import ApiError, bad

CHALLENGE_SECONDS = 60
SESSION_IDLE = 30 * 60
SESSION_MAX = 12 * 3600
UNLOCK_IDLE = 10 * 60
TERMINAL_RECONNECT = 60
PAIR_SECONDS = 5 * 60


def digest(value):
    return hashlib.sha256(value.encode()).hexdigest()


def message(purpose, machine_id, nonce):
    return f'pitocore/v1/{purpose}/{machine_id}/{nonce}'.encode()


def load_key(text):
    try:
        if not isinstance(text, str) or len(text) > 256:
            raise ValueError
        key = serialization.load_der_public_key(base64.b64decode(text, validate=True))
    except (ValueError, binascii.Error, TypeError, UnsupportedAlgorithm):
        raise bad('The key is not valid', 'bad_key') from None
    if not isinstance(key, ec.EllipticCurvePublicKey) or not isinstance(key.curve, ec.SECP256R1):
        raise bad('The key must be ECDSA P-256', 'bad_key')
    return key


def key_id(key):
    der = key.public_bytes(serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo)
    return base64.b64encode(der).decode('ascii')


def verify(key, signature, data):
    try:
        if len(signature) > 128:
            return False
        key.verify(base64.b64decode(signature, validate=True), data, ec.ECDSA(hashes.SHA256()))
        return True
    except (InvalidSignature, ValueError, binascii.Error, TypeError):
        return False


def check_code(secret, public_key, unlock_key):
    """Six digits shown on both sides, so a person can see that the right device is asking."""
    number = int.from_bytes(hashlib.sha256('\n'.join((secret, public_key, unlock_key)).encode()).digest()[:8], 'big')
    return f'{number % 1_000_000:06d}'


class Auth:
    def __init__(self, state, clock=time.monotonic):
        self.state, self.clock = state, clock
        self.nonces, self.sessions = {}, {}
        self.lock = threading.RLock()
        self.on_access_change = None

    def access_changed(self):
        notify = self.on_access_change
        if notify is not None:
            notify()

    def challenge(self):
        with self.lock:
            now = self.clock()
            while self.nonces and next(iter(self.nonces.values())) <= now:
                del self.nonces[next(iter(self.nonces))]
            if len(self.nonces) >= 1000:
                raise ApiError(429, 'busy', 'Too many sign-in attempts. Try again in a minute.')
            nonce = secrets.token_urlsafe(32)
            self.nonces[nonce] = now + CHALLENGE_SECONDS
            return nonce

    def _spend(self, nonce):
        with self.lock:
            expires = self.nonces.pop(nonce, None)
            return expires is not None and expires > self.clock()

    def pair(self, secret, name, public_key, unlock_key, signature, unlock_signature):
        name = ' '.join(name.split())[:60]
        if not name or not name.isprintable():
            raise bad('The device needs a name')
        hashed = digest(secret)
        pairing = self.state.pairing(hashed)
        if not pairing or pairing['status'] != 'open':
            raise ApiError(403, 'pairing_closed', 'This pairing code has expired or was already used')
        public, unlock = load_key(public_key), load_key(unlock_key)
        if public.public_numbers() == unlock.public_numbers():
            raise bad('The two keys must differ', 'bad_key')
        data = message('pair', self.state.machine_id, hashed)
        if not verify(public, signature, data) or not verify(unlock, unlock_signature, data):
            self.state.audit({'id': None, 'name': name}, 'device.pair', name, 'bad_signature')
            raise ApiError(403, 'bad_signature', 'The device could not prove its keys')
        code = check_code(secret, public_key, unlock_key)
        if not self.state.claim_pairing(hashed, name, public_key, unlock_key, code):
            raise ApiError(403, 'pairing_closed', 'This pairing code has expired or was already used')
        return code

    def pair_status(self, secret):
        row = self.state.pairing(digest(secret))
        if not row:
            raise ApiError(403, 'pairing_closed', 'This pairing code has expired')
        return {'status': row['status'], 'device_id': row['device_id']}

    def open(self, device_id, nonce, signature):
        device = self._spend(nonce) and self.state.device(device_id)
        if not device or not verify(load_key(device['public_key']), signature,
                                    message('session', self.state.machine_id, nonce)):
            raise ApiError(401, 'sign_in_failed', 'This device could not sign in')
        with self.lock:
            if not self.state.seen(device):
                raise ApiError(401, 'sign_in_failed', 'This device could not sign in')
            now = self.clock()
            self.sessions = {t: s for t, s in self.sessions.items() if not self._over(s, now)}
            if len(self.sessions) >= 4096:
                raise ApiError(429, 'busy', 'Too many sessions')
            token = secrets.token_urlsafe(32)
            self.sessions[digest(token)] = {'device_id': device_id, 'start': now, 'used': now,
                                            'keys': (device['public_key'], device['unlock_key']),
                                            'unlocked': None, 'locks': 0, 'terminal_drops': {}}
        return token, device

    def _over(self, session, now):
        return now - session['used'] >= SESSION_IDLE or now - session['start'] >= SESSION_MAX

    def _session(self, key):
        session, now = self.sessions.get(key), self.clock()
        device = session and not self._over(session, now) and self.state.device(session['device_id'])
        if not device or session['keys'] != (device['public_key'], device['unlock_key']):
            self.sessions.pop(key, None)
            raise ApiError(401, 'signed_out', 'Sign in again')
        return session, device, now

    def unlock(self, key, device, nonce, signature):
        if not self._spend(nonce) or not verify(load_key(device['unlock_key']), signature,
                                                message('unlock', self.state.machine_id, nonce)):
            raise ApiError(403, 'unlock_failed', 'The unlock was not accepted')
        with self.lock:
            session, _, now = self._session(key)
            session['unlocked'] = now
        self.access_changed()

    def rekey(self, key, public_key, unlock_key, signature, unlock_signature):
        public, unlock = load_key(public_key), load_key(unlock_key)
        if key_id(public) == key_id(unlock):
            raise bad('The two keys must differ', 'bad_key')
        with self.lock:
            session, device, now = self._session(key)
            if not self._unlocked(session, now):
                raise ApiError(403, 'locked', 'Unlock with your fingerprint or PIN first')
            data = message('rekey', self.state.machine_id, device['id'])
            if not verify(public, signature, data) or not verify(unlock, unlock_signature, data):
                raise ApiError(403, 'bad_signature', 'The device could not prove its keys')
            if self.state.rekey(device, public_key, unlock_key):
                for token, active in tuple(self.sessions.items()):
                    if active['device_id'] == device['id']:
                        del self.sessions[token]
            else:
                session['unlocked'] = now

    def lock_session(self, key):
        with self.lock:
            session, _, _ = self._session(key)
            session['unlocked'] = None
            session['locks'] += 1
            session['terminal_drops'].clear()
        self.access_changed()

    def close(self, key):
        with self.lock:
            self.sessions.pop(key, None)
        self.access_changed()

    def require(self, key, permission=None, touch=True, *, unlock=True):
        with self.lock:
            session, device, now = self._session(key)
            if permission and permission not in device['permissions']:
                raise ApiError(403, 'not_permitted', 'This device does not have that permission')
            if unlock and permission not in (None, 'view'):
                if not self._unlocked(session, now):
                    raise ApiError(403, 'locked', 'Unlock with your fingerprint or PIN first')
                if touch:
                    session['unlocked'] = now
            if touch:
                session['used'] = now
            return device

    def event_access(self, key):
        with self.lock:
            session, device, now = self._session(key)
            permissions = device['permissions']
            if 'view' not in permissions:
                raise ApiError(403, 'not_permitted', 'This device cannot view events')
            allowed = {'agent_notices'} if 'agents' in permissions else set()
            expires = min(session['used'] + SESSION_IDLE, session['start'] + SESSION_MAX)
            if self._unlocked(session, now):
                allowed.update(set(permissions) & {'agents', 'terminal'})
                expires = min(expires, session['unlocked'] + UNLOCK_IDLE)
            return allowed, max(0, expires - now)

    @staticmethod
    def _unlocked(session, now):
        unlocked = session['unlocked']
        return unlocked is not None and now - unlocked < UNLOCK_IDLE

    def terminal_ticket(self, key, target):
        with self.lock:
            session, device, now = self._session(key)
            if 'terminal' not in device['permissions']:
                raise ApiError(403, 'not_permitted', 'This device does not have that permission')
            unlocked = self._unlocked(session, now)
            expires, instance = session['terminal_drops'].get(target, (now, None))
            if not unlocked and expires <= now:
                raise ApiError(403, 'locked', 'Unlock with your fingerprint or PIN first')
            if unlocked:
                session['unlocked'] = now
            session['used'] = now
            return session['locks'], device, None if unlocked else instance

    def terminal_dropped(self, key, ticket, target, instance):
        with self.lock:
            session = self.sessions.get(key)
            now = self.clock()
            if not session or session['locks'] != ticket or self._over(session, now):
                return
            drops = session['terminal_drops']
            for previous in [name for name, drop in drops.items() if drop[0] <= now or name == target]:
                del drops[previous]
            if len(drops) >= 32:
                del drops[next(iter(drops))]
            drops[target] = (now + TERMINAL_RECONNECT, instance)

    def terminal_activity(self, key, ticket, activity):
        with self.lock:
            session, device, now = self._session(key)
            if session['locks'] != ticket or 'terminal' not in device['permissions']:
                raise ApiError(403, 'locked', 'The terminal was locked')
            if activity in ('input', 'unlock_status'):
                if not self._unlocked(session, now):
                    return False
                if activity == 'input':
                    session['unlocked'] = now
            if activity in ('input', 'output'):
                session['used'] = now
            return True

    def port_access(self, key, ticket=None, sent=False):
        with self.lock:
            session, device, now = self._session(key)
            if ('ports' not in device['permissions'] or not self._unlocked(session, now)
                    or ticket is not None and session['locks'] != ticket):
                raise ApiError(403, 'locked', 'The tunnel was locked')
            if sent:
                session['unlocked'] = session['used'] = now
            expires = min(session['used'] + SESSION_IDLE, session['start'] + SESSION_MAX,
                          session['unlocked'] + UNLOCK_IDLE)
            return session['locks'], expires - now
