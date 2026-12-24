"""Signed device-group messages and temporary join mailboxes."""
import base64
import json
import re
import time
from urllib.parse import urlsplit

from .auth import key_id, load_key, verify
from .errors import ApiError, bad, missing

MESSAGE_LIMIT = 16 * 1024
ADMIT_SECONDS = 30 * 86400
ADMIT_CLOCK_SKEW = 10 * 60
STATEMENT_LIMIT = 500
STATEMENT_PREFIX = b'pitocore/v1/statement\n'
JOIN_SECONDS = 300
JOIN_PER_DEVICE = 8
JOIN_TOTAL = 64
HEX_ID = re.compile(r'[0-9a-f]{64}')
MACHINE_ID = re.compile(r'[0-9a-f]{32}')
HOST_LABEL = re.compile(r'[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?')
ORIGIN = re.compile(r'https://(\[[0-9a-fA-F:.]+\]|[a-zA-Z0-9.-]+)(?::[0-9]{1,5})?', re.I)


def json_object(raw):
    def pairs(items):
        obj = {}
        for name, value in items:
            if name in obj:
                raise ValueError
            obj[name] = value
        return obj

    def invalid_constant(_):
        raise ValueError

    try:
        obj = json.loads(raw, object_pairs_hook=pairs, parse_constant=invalid_constant)
    except (ValueError, RecursionError):
        raise bad('Expected a JSON object with unique field names') from None
    if not isinstance(obj, dict):
        raise bad('Expected a JSON object')
    return obj


def fields(obj, *names):
    if not isinstance(obj, dict) or obj.keys() != set(names):
        raise bad('Missing or unexpected fields')


def text(value, limit):
    if not isinstance(value, str) or not value or len(value) > limit:
        raise bad('Expected a nonempty string within the size limit')
    try:
        encoded = value.encode('utf-8')
    except UnicodeError:
        raise bad('Expected valid UTF-8') from None
    if len(encoded) > limit:
        raise bad('The string exceeds the size limit')
    return encoded


def key(value):
    public = load_key(value)
    if not standard_base64(value):
        raise bad('The key must use standard Base64', 'bad_key')
    return public


def standard_base64(value):
    try:
        return base64.b64encode(base64.b64decode(value, validate=True)).decode('ascii') == value
    except ValueError:
        return False


def timestamp(value):
    if type(value) is not int or not 0 <= value <= 2**53 - 1:
        raise bad('Expected a nonnegative integer Unix timestamp')
    return value


def name(value):
    text(value, 240)
    if len(value) > 60 or not value.strip() or not value.isprintable():
        raise bad('Expected a printable name of at most 60 characters')


def https_origin(value):
    text(value, 2048)
    match = ORIGIN.fullmatch(value)
    if match:
        host = match[1]
        try:
            if urlsplit(value).port != 0 and (host.startswith('[') or (
                    len(host.rstrip('.')) <= 253 and all(HOST_LABEL.fullmatch(label)
                                                       for label in host.removesuffix('.').split('.')))):
                return
        except ValueError:
            pass
    raise bad('Expected an HTTPS origin')


def key_list(value):
    if not isinstance(value, list) or not value:
        raise bad('Expected a nonempty list')
    return value


def statement(envelope, public, now):
    fields(envelope, 'body', 'signer', 'signature')
    raw = text(envelope['body'], MESSAGE_LIMIT)
    text(envelope['signature'], 128)
    if not standard_base64(envelope['signature']) or not verify(public, envelope['signature'], STATEMENT_PREFIX + raw):
        raise ApiError(403, 'bad_signature', 'The statement signature was not accepted')
    data = json_object(envelope['body'])
    kind = data.get('type')
    if kind == 'admit':
        fields(data, 'type', 'issued', 'expires', 'devices')
        issued, expires = timestamp(data['issued']), timestamp(data['expires'])
        if not 0 < expires - issued <= ADMIT_SECONDS:
            raise bad('The admission must expire within 30 days of issue')
        if expires <= now:
            raise ApiError(403, 'statement_expired', 'The admission has expired')
        if issued > now + ADMIT_CLOCK_SKEW:
            raise bad('The admission was issued more than ten minutes in the future')
        used = set()
        for device in key_list(data['devices']):
            fields(device, 'name', 'public_key', 'unlock_key')
            name(device['name'])
            for value in (device['public_key'], device['unlock_key']):
                identity = key_id(key(value))
                if identity in used:
                    raise bad('Admission keys must be distinct', 'bad_key')
                used.add(identity)
    elif kind == 'revoke':
        fields(data, 'type', 'issued', 'public_keys')
        timestamp(data['issued'])
        for value in key_list(data['public_keys']):
            key(value)
    elif kind == 'machine':
        fields(data, 'type', 'issued', 'machine_id', 'url', 'name')
        timestamp(data['issued'])
        if not isinstance(data['machine_id'], str) or not MACHINE_ID.fullmatch(data['machine_id']):
            raise bad('Expected a machine id')
        https_origin(data['url'])
        name(data['name'])
    else:
        raise bad('Unknown statement type')
    return data


class Mailboxes:
    # Route handlers use these methods on the event loop, without awaiting a mutation.
    def __init__(self, clock=time.monotonic):
        self.clock = clock
        self.boxes = {}

    def expire(self):
        now = self.clock()
        for id_, box in tuple(self.boxes.items()):
            if box['expires'] <= now:
                del self.boxes[id_]
        return now

    def lookup(self, id_):
        self.expire()
        if not HEX_ID.fullmatch(id_) or id_ not in self.boxes:
            raise missing('Mailbox not found')
        return self.boxes[id_]

    @staticmethod
    def message(data):
        fields(data, 'body', 'mac')
        text(data['body'], MESSAGE_LIMIT)
        if not isinstance(data['mac'], str) or not HEX_ID.fullmatch(data['mac']):
            raise bad('Expected a hex mailbox MAC')
        return data

    def put(self, id_, owner, data):
        if not HEX_ID.fullmatch(id_):
            raise missing('Mailbox not found')
        now = self.expire()
        box = self.boxes.get(id_)
        if box is not None and box['owner'] != owner:
            raise missing('Mailbox not found')
        reply = self.message(data) if data else None
        if box is None:
            if len(self.boxes) >= JOIN_TOTAL or sum(b['owner'] == owner for b in self.boxes.values()) >= JOIN_PER_DEVICE:
                raise ApiError(429, 'mailbox_full', 'Too many open mailboxes')
            box = self.boxes[id_] = {'owner': owner, 'expires': now + JOIN_SECONDS, 'request': None, 'reply': None}
        if reply is not None:
            box['reply'] = reply

    def post(self, id_, data):
        message = self.message(data)
        box = self.lookup(id_)
        if box['request'] is not None:
            raise ApiError(409, 'mailbox_claimed', 'The mailbox already has a request')
        box['request'] = message

    def get(self, id_):
        box = self.lookup(id_)
        return {'request': box['request'], 'reply': box['reply']}
