#!/usr/bin/env python3
"""Write golden fixtures for the Swift port from the Python implementation.

The Swift relay must match the Python relay byte for byte, so every expected
value here is the output of the real Python functions: the reviewed upstream
modules (atameric/ps5-portal-high-bitrate at commit 4430daa) and the
predecessor relay `portal_stepout.py`, run with Scapy 2.6.1 on the same
Command Line Tools Python 3.9 that the old service ran on.

    generate_golden.py --upstream <checkout at 4430daa> \
        --relay <path to portal_stepout.py> --out <fixture folder>

Everything is deterministic; re-running against the same inputs writes the
same files.
"""
import argparse
import base64
import collections
import datetime
import hashlib
import importlib.util
import io
import itertools
import json
import os
import random
import signal
import struct
import sys
import tempfile
import threading
from pathlib import Path

REVIEWED = {
    'portal_auto.py': 'a8f7ab3cfaa217f5bb8e17baba5425fa7200786f697e58f254ecc3613eeeabce',
    'portal_auto_platform.py': 'ec60eeb10a381f9ade6fb60914866a115899badf245632ff156bd44dbbdd7f0c',
    'portal_active_probe.py': '52c2c50d3f81a7cc133a5c3e71ac8ad83156264c3563354baf80584c4a641690',
    'portal_windows_network.py': '1722d6ef45cb08351b397445ba9048f4935ca9f73cdcb6a4ceeba9ded5659642',
    'protocol.py': 'bb12d9545910edac7cd2305babd8850810a9eada1a7edbf4037640fb4baa4780',
}

OWN, PS5_MAC, PORTAL_MAC = '02:00:00:00:00:01', '02:00:00:00:00:02', '02:00:00:00:00:03'
STATE = {'config': {'interface': 'en0', 'ps5_ip': '192.0.2.10', 'portal_ip': '192.0.2.20'},
         'own_mac': OWN, 'ps5_mac': PS5_MAC, 'portal_mac': PORTAL_MAC}


def hexs(data):
    return None if data is None else data.hex()


def enc(value):
    """A protobuf field value: arbitrary-precision varints as strings, bytes as objects."""
    if value is None:
        return None
    if isinstance(value, bytes):
        return {'bytes': value.hex()}
    return str(value)


def varint(x):
    b = bytearray()
    while x > 127:
        b.append((x & 127) | 128)
        x >>= 7
    return bytes(b) + bytes([x])


def field(k, v):
    """One protobuf field, as upstream's tests build them."""
    return varint(k * 8) + varint(v) if isinstance(v, int) else varint(k * 8 + 2) + varint(len(v)) + v


def fixture():
    """The synthetic Portal startup packet from upstream tests/test_probe.py (4430daa).

    Returns (packet, plain, stream, position): the UDP payload, the plaintext it
    stands for, the keystream it is XORed with, and the offset of the ciphertext.
    """
    plain = b' ' * 334 + b'25000' + b' ' * (1721 - 339)
    stream = bytes((i * 19 + 31) % 256 for i in range(len(plain)))
    cipher = bytes(a ^ b for a, b in zip(plain, stream))
    msg = field(1, 0) + field(2, field(1, 20) + field(2, b'synthetic') + field(3, base64.b64encode(cipher)) + field(4, b''))
    data = (7).to_bytes(4, 'big') + b'\0' * 4 + b'\0' + msg[:1200]
    packet = b'\0tagg' + b'\0' * 8 + b'\0\0' + (len(data) + 4).to_bytes(2, 'big') + data
    return packet, plain, stream, packet.index(base64.b64encode(cipher)[:20])


def quality(target):
    """A PS5 CONNECTIONQUALITY message as upstream's observe() parses it."""
    header = bytearray(26)
    header[14] = 1
    return bytes(header) + field(1, 16) + field(17, field(1, target))


def ps5_message(kind, body):
    """A PS5 control message of the given kind."""
    return ps5_raw(field(1, kind) + body)


def ps5_raw(body):
    header = bytearray(26)
    header[14] = 1
    return bytes(header) + body


def checked_upstream(folder):
    for name, digest in REVIEWED.items():
        actual = hashlib.sha256((folder / name).read_bytes()).hexdigest()
        if actual != digest:
            raise SystemExit(f'{name} is not the reviewed upstream file ({actual})')
    sys.path.insert(0, str(folder))


def load_relay(path):
    spec = importlib.util.spec_from_file_location('portal_stepout', path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def transform_cases(probe, net, packet):
    from scapy.all import ARP, Ether, IP, TCP, UDP, Raw

    PS5_IP, PORTAL_IP = net.PS5, net.PORTAL
    cases = []

    def udp(payload=b'', src_mac=PORTAL_MAC, dst_mac=OWN, src_ip=PORTAL_IP, dst_ip=PS5_IP, sport=50000, dport=9296):
        return bytes(Ether(src=src_mac, dst=dst_mac) / IP(src=src_ip, dst=dst_ip) / UDP(sport=sport, dport=dport) / Raw(payload))

    def add(name, frame, active=(True, False)):
        for flag in active:
            out, payload, direction, changed = (probe.transform(frame, STATE, flag) or (None, None, None, None))
            cases.append({'name': name, 'active': flag, 'frame': hexs(frame), 'delta': probe.PATCH_DELTA.hex(),
                          'expect': None if out is None else {'out': hexs(out), 'payload': hexs(payload),
                                                              'direction': direction, 'changed': changed}})

    def patched(frame, offset, data):
        return frame[:offset] + data + frame[offset + len(data):]

    for profile, delta in sorted(auto.PROFILES.items()):
        probe.PATCH_DELTA = delta
        add(f'startup request, profile {profile}', udp(packet))
    probe.PATCH_DELTA = auto.PROFILES['100']

    add('controller input', udp(b'controller input'))
    add('PS5 report', udp(quality(97087000), src_mac=PS5_MAC, src_ip=PS5_IP, dst_ip=PORTAL_IP))
    add('9296 as the source port', udp(packet, sport=9296, dport=50000))
    add('other ports', udp(packet, sport=1, dport=2))
    add('empty payload on 9296', udp(b''))
    add('TCP', bytes(Ether(src=PORTAL_MAC, dst=OWN) / IP(src=PORTAL_IP, dst=PS5_IP) / TCP(sport=50000, dport=9296) / Raw(packet)))
    add('ARP', bytes(Ether(src=PORTAL_MAC, dst=OWN) / ARP(psrc=PS5_IP, pdst=PORTAL_IP)))
    add('IPv6', bytes(Ether(src=PORTAL_MAC, dst=OWN, type=0x86dd) / Raw(b'\x60' + b'\0' * 39)))
    add('other destination address', udp(packet, dst_mac='02:00:00:00:00:77'))
    add('PS5 report from the PS5 hardware address', udp(quality(5), src_mac=PS5_MAC, src_ip=PS5_IP, dst_ip=PORTAL_IP))
    add('Portal request from the PS5 hardware address (the source is not checked)', udp(packet, src_mac=PS5_MAC))
    add('unknown source address', udp(packet, src_ip='192.0.2.99'))
    add('unknown destination address', udp(packet, dst_ip='192.0.2.99'))
    for name, frame in (('no bytes', b''), ('14 bytes', b'\0' * 14), ('33 bytes', udp(packet)[:33])):
        add(name, frame)

    base = udp(packet)
    add('IPv4 header of 16 bytes', patched(base, 14, b'\x40'))
    add('IP version 5', patched(base, 14, b'\x55'))
    add('IP options (header of 24 bytes)', _with_options(base))
    add('total length below the header length', patched(base, 16, b'\x00\x13'))
    add('capture shorter than the IP packet', base[:-10])
    add('Ethernet padding after the IP packet', base + b'\0' * 12)
    add('more fragments set', patched(base, 22, b'\x20\x00'))
    add('fragment offset 185', patched(base, 22, b'\x00\xb9'))
    add('do not fragment set', patched(base, 22, b'\x40\x00'))
    add('UDP length below 8', patched(base, 38, b'\x00\x07'))
    add('UDP length beyond the datagram', patched(base, 38, b'\xff\xff'))
    add('UDP length shorter than the IP payload', patched(base, 38, b'\x00\x14'))
    add('UDP length 8', patched(base, 38, b'\x00\x08'))
    add('protocol 1', patched(base, 25, b'\x01'))
    add('protocol 58', patched(base, 25, b'\x3a'))

    rng = random.Random(4430)
    big = bytes(rng.randrange(256) for _ in range(2000))
    add('2000 random bytes on 9296', udp(big))
    add('2000 random bytes from the PS5', udp(big, src_mac=PS5_MAC, src_ip=PS5_IP, dst_ip=PORTAL_IP))
    macs = [OWN, PS5_MAC, PORTAL_MAC, '02:00:00:00:00:77', 'ff:ff:ff:ff:ff:ff']
    ips = [PS5_IP, PORTAL_IP, '192.0.2.99', '255.255.255.255']
    for i in range(260):
        kind = i % 5
        if kind == 0:
            frame = bytes(rng.randrange(256) for _ in range(rng.randrange(0, 70)))
        elif kind == 1:
            frame = bytearray(base)
            for _ in range(rng.randrange(1, 7)):
                frame[rng.randrange(len(frame))] = rng.randrange(256)
            frame = bytes(frame)
        elif kind == 2:
            frame = base[:rng.randrange(0, len(base))]
        elif kind == 3:
            frame = udp(packet, src_mac=rng.choice(macs), dst_mac=rng.choice(macs), src_ip=rng.choice(ips), dst_ip=rng.choice(ips),
                        sport=rng.choice([9296, 50000, 0]), dport=rng.choice([9296, 9302, 1]))
        else:
            frame = bytes(rng.randrange(256) for _ in range(rng.randrange(70, 400)))
        add(f'fuzz {i}', frame, (rng.choice([True, False]),))
    return cases


def _with_options(base):
    """Insert four option bytes into the IP header of a Scapy-built frame."""
    ip = bytearray(base[14:])
    ip[:1] = bytes([ip[0] + 4])
    ip[16:18] = (int.from_bytes(ip[2:4], 'big') + 4).to_bytes(2, 'big')
    return base[:14] + bytes(ip[:20]) + b'\0' * 4 + bytes(ip[20:])


def mutate_cases(probe, packet, position):
    """Edits of whole packets, then every slice the edit can rewrite.

    The edit only looks at 4 (profile 65) or 8 (profiles 100 and 200) base64
    characters, so those are covered exhaustively over the characters that
    matter: the alphabet edges, padding, whitespace and an invalid character.
    """
    cases = []

    def add(name, data, profile):
        probe.PATCH_DELTA = auto.PROFILES[profile]
        out, changed = probe.mutate(data)
        cases.append({'name': name, 'profile': profile, 'data': hexs(data),
                      'expect': {'data': hexs(out), 'changed': changed}})

    for profile in sorted(auto.PROFILES):
        probe.PATCH_DELTA = auto.PROFILES[profile]
        changed, yes = probe.mutate(packet)
        add(f'startup packet, profile {profile}', packet, profile)
        add(f'edited packet again (undoes the edit), profile {profile}', changed, profile)
        add(f'trailing padding, profile {profile}', packet + b'\0' * 40, profile)

    for name, bad in (('empty', b''), ('30 bytes', packet[:30]), ('nonzero bytes 5 to 9', packet[:5] + b'abcd' + packet[9:]),
                      ('length field off by one', packet.replace(b'\xf8\x11', b'\xf7\x11', 1)), ('31 bytes', packet[:31])):
        add(name, bad, '100')
    for name, offset, value in (('data[0] is 1', 0, 1), ('data[13] is 1', 13, 1), ('data[14] is 2', 14, 2), ('data[14] is 1', 14, 1),
                                ('data[21] is 1', 21, 1), ('data[25] is 1', 25, 1), ('tag is not 8', 31, 9), ('version is not 20', 32, 21),
                                ('field wire type 3', 33, 0x0b), ('field 3 wire type 0', 43, 0x18), ('field 3 size 2295', 44, 0xf7),
                                ('field 3 size 2297', 45, 0x12), ('outer wire type 1', 28, 0x09), ('message type is 1', 27, 1)):
        bad = bytearray(packet)
        bad[offset] = value
        add(name, bytes(bad), '100')
    for extra in (447, 451, 452, 453):
        length = position + extra
        cut = bytearray(packet[:length])
        cut[15:17] = (length - 13).to_bytes(2, 'big')
        add(f'packet ending {extra} bytes after the ciphertext starts', bytes(cut), '200')
    pos = position
    template = bytearray(packet[:pos + 452])
    template[15:17] = (len(template) - 13).to_bytes(2, 'big')
    template = bytes(template)
    slices = {'65': [], '100': [], '200': []}
    alphabet = 'A/= -\n'
    for profile in ('65', '100', '200'):
        probe.PATCH_DELTA = auto.PROFILES[profile]
        length = 4 if profile == '65' else 8
        probe.PATCH_DELTA = auto.PROFILES[profile]
        assert probe.mutate(template)[1], 'the template must be editable'
        end = pos + (448 if length == 4 else 452)
        quads = [''.join(combo) for combo in itertools.product(alphabet, repeat=4)]
        samples = list(dict.fromkeys(quads if length == 4 else ['AAAA' + q for q in quads] + [q + 'AAAA' for q in quads]))
        rng = random.Random(profile)
        samples += [''.join(rng.choice(alphabet + 'z09+') for _ in range(length)) for _ in range(1500)]
        for text in samples:
            data = template[:pos + 444] + text.encode() + template[end:]
            out, changed = probe.mutate(data)
            slices[profile].append([text, changed, hexs(out[pos + 444:end])])
    return cases, {'template': hexs(template), 'slice_offset': pos + 444, 'slices': slices}


def observe_cases(probe):
    cases = []

    def add(name, data):
        events = []
        probe.observe(data, events)
        cases.append({'name': name, 'data': hexs(data), 'expect': [{k: enc(v) for k, v in event.items()} for event in events]})

    for target in (0, 1, 999, 97087000, 97_087_000_000, 2**63 - 1, 2**64 + 5, 2**70 - 1, 25_000_000, 36_000_000, 63_100_000, 194_174_000):
        add(f'CONNECTIONQUALITY target {target}', quality(target))
    add('CONNECTIONQUALITY without the target', ps5_message(16, field(18, field(1, 5))))
    add('CONNECTIONQUALITY with a bytes target', ps5_message(16, field(17, field(1, b'abc'))))
    add('CONNECTIONQUALITY with an empty group', ps5_message(16, field(17, b'')))
    add('CONNECTIONQUALITY, field 17 is a varint', ps5_message(16, field(17, 7)))
    add('CONNECTIONQUALITY, field 17 missing', ps5_message(16, b''))
    add('CONNECTIONQUALITY, group is truncated', ps5_message(16, b'\x08' + b'\x80' * 12))
    for version, key, accepted in ((20, 1, 1), (0, 0, 0), (2**70 - 1, 5, 2**64)):
        add(f'BANG {version}/{key}/{accepted}', ps5_message(1, field(3, field(1, version) + field(3, key) + field(4, accepted))))
    add('BANG without optional fields', ps5_message(1, field(3, b'')))
    add('BANG, field 3 missing', ps5_message(1, field(5, b'x')))
    add('BANG, field 3 is a varint', ps5_message(1, field(3, 9)))
    add('BANG, field 3 is truncated', ps5_message(1, b'\x1a\x05\x08'))
    add('BANG with a duplicate field', ps5_message(1, field(3, field(1, 20) + field(1, 21))))
    add('STREAMINFO', ps5_message(13, field(1, b'stream')))
    add('DISCONNECT', ps5_message(8, b''))
    add('unknown kind 99', ps5_message(99, b''))
    add('kind is bytes', ps5_raw(field(1, b'abc')))
    add('empty', b'')
    for length in (26, 27):
        add(f'{length} bytes', quality(50)[:length])
    header = bytearray(quality(50))
    for name, offset, value in (('low nibble of data[0] set', 0, 1), ('data[13] is 1', 13, 1), ('data[14] is 0', 14, 0),
                                ('data[14] is 2', 14, 2), ('data[25] is 1', 25, 1)):
        bad = bytearray(header)
        bad[offset] = value
        add(name, bytes(bad))
    rng = random.Random(9296)
    for i in range(220):
        if i % 3 == 0:
            data = quality(rng.choice([0, 1, 50, rng.randrange(2**40), rng.randrange(2**70)]))
            data = bytearray(data)
            for _ in range(rng.randrange(1, 4)):
                data[rng.randrange(len(data))] = rng.randrange(256)
            data = bytes(data)
        elif i % 3 == 1:
            data = ps5_message(rng.choice([1, 8, 13, 16, 99]), bytes(rng.randrange(256) for _ in range(rng.randrange(0, 24))))
        else:
            data = bytes(rng.randrange(256) for _ in range(rng.randrange(0, 48)))
        add(f'fuzz {i}', data)
    return cases


def protobuf_cases():
    from protocol import fields, readvar
    from portal_active_probe import checksum
    rng = random.Random(4430)
    field_cases = []

    def add_fields(name, data):
        try:
            result = {'ok': {str(k): enc(v) for k, v in fields(data).items()}}
        except (ValueError, TypeError) as exc:
            result = {'error': str(exc)}
        field_cases.append({'name': name, 'data': hexs(data), 'expect': result})

    add_fields('empty', b'')
    add_fields('varint field', b'\x08\x96\x01')
    add_fields('zero field number', b'\x00\x01')
    add_fields('duplicate field', b'\x08\x01\x08\x02')
    add_fields('wire type 3', b'\x0b')
    add_fields('wire type 4', b'\x0c')
    add_fields('wire type 6', b'\x0e')
    add_fields('wire type 7', b'\x0f')
    add_fields('fixed64', b'\x09' + b'\0' * 8)
    add_fields('fixed64 truncated', b'\x09' + b'\0' * 7)
    add_fields('fixed32', b'\x0d' + b'\0' * 4)
    add_fields('fixed32 truncated', b'\x0d' + b'\0' * 3)
    add_fields('bytes field', b'\x12\x03abc')
    add_fields('bytes field truncated', b'\x12\x04abc')
    add_fields('bytes field, empty', b'\x12\x00')
    add_fields('size beyond the data', b'\x12\x80\x80\x80\x80\x01a')
    add_fields('truncated tag', b'\x80')
    add_fields('truncated value', b'\x08\x80')
    add_fields('oversized tag', b'\xff' * 10)
    add_fields('70-bit varint', b'\x08' + b'\xff' * 9 + b'\x7f')
    add_fields('field number 2^63', b'\xff' * 9 + b'\x7f\x01')
    for i in range(260):
        kind = i % 4
        if kind == 0:
            data = b''
            for _ in range(rng.randrange(1, 5)):
                wire = rng.choice([0, 1, 2, 5, 3])
                number = rng.randrange(0, 8)
                if wire == 0:
                    data += field(number, rng.randrange(2**70)) if number else bytes([rng.randrange(256)])
                elif wire == 2:
                    data += field(number, bytes(rng.randrange(256) for _ in range(rng.randrange(0, 12))))
                else:
                    data += varint(number * 8 + wire) + bytes(rng.randrange(256) for _ in range(8 if wire == 1 else 4))
        elif kind == 1:
            data = bytes(rng.randrange(256) for _ in range(rng.randrange(0, 14)))
        else:
            data = b''.join(field(rng.randrange(1, 6), rng.randrange(2**64 if kind == 2 else 2**12)) for _ in range(rng.randrange(1, 6)))
        add_fields(f'fuzz {i}', data)

    read_cases = []

    def add_read(name, data, pos):
        try:
            value, end = readvar(data, pos)
            result = {'value': str(value), 'pos': end}
        except ValueError as exc:
            result = {'error': str(exc)}
        read_cases.append({'name': name, 'data': hexs(data), 'pos': pos, 'expect': result})

    for value in (0, 1, 127, 128, 16383, 16384, 2**32, 2**63 - 1, 2**63, 2**64 - 1, 2**64, 2**69, 2**70 - 1):
        data = b'\xff' + varint(value) + b'\x01'
        add_read(f'value {value}', data, 1)
    add_read('empty', b'', 0)
    add_read('position past the end', b'\x01', 1)
    add_read('position at the end', b'\x01', 1)
    add_read('ten bytes with continuation', b'\x80' * 10, 0)
    add_read('nine bytes with continuation', b'\x80' * 9, 0)
    for i in range(120):
        data = bytes(rng.randrange(256) for _ in range(rng.randrange(0, 14)))
        add_read(f'fuzz {i}', data, rng.randrange(0, len(data) + 1) if data else 0)

    checksum_cases = []

    def add_sum(name, data):
        checksum_cases.append({'name': name, 'data': hexs(data), 'expect': checksum(data)})

    add_sum('empty', b'')
    add_sum('one byte', b'\x01')
    add_sum('all ones, odd length', b'\xff' * 5)
    add_sum('all ones, even length', b'\xff' * 6)
    add_sum('all ff, 20 bytes', b'\xff' * 20)
    add_sum('wraparound', b'\xff\xff\xff\xff\x00\x01')
    for i in range(120):
        add_sum(f'fuzz {i}', bytes(rng.randrange(256) for _ in range(rng.randrange(0, 40))))
    return {'fields': field_cases, 'readvar': read_cases, 'checksum': checksum_cases}


def search_cases(relay):
    from scapy.all import Ether, IP, TCP, UDP, Raw
    cases = []

    def frame(dst='ff:ff:ff:ff:ff:ff', mac=PORTAL_MAC, ip='192.0.2.20', sport=50000, dport=9302, payload=b'SRCH * HTTP/1.1\n'):
        return bytes(Ether(src=mac, dst=dst) / IP(src=ip, dst='255.255.255.255') / UDP(sport=sport, dport=dport) / Raw(payload))

    def add(name, data, mac=PORTAL_MAC, ip='192.0.2.20'):
        cases.append({'name': name, 'frame': hexs(data), 'portal_mac': mac, 'portal_ip': ip, 'expect': relay.is_search(data, mac, ip)})

    add('search', frame())
    add('search with the discovery version', frame(payload=b'SRCH * HTTP/1.1\ndevice-discovery-protocol-version:00030010\n'))
    add('search from another source port', frame(sport=53028))
    add('search to the PS5 only', frame(dst=PS5_MAC))
    add('other destination address', frame(dst='02:00:00:00:00:77'))
    add('other Portal hardware address', frame(mac='02:00:00:00:00:77'))
    add('other Portal address', frame(ip='192.0.2.77'))
    add('port 9296', frame(dport=9296))
    add('port 987', frame(dport=987))
    add('WAKEUP', frame(payload=b'WAKEUP * HTTP/1.1\n'))
    add('search on port 9302 as source', frame(sport=9302, dport=9302))
    add('30 bytes', frame()[:30])
    for length in range(41, 47):
        add(f'{length} bytes', frame(payload=b'SRCH * HTTP/1.1\n')[:length])
    add('SRCH as the payload start only', frame(payload=b'XSRCH'))
    add('empty payload', frame(payload=b''))
    add('TCP', bytes(Ether(src=PORTAL_MAC, dst='ff:ff:ff:ff:ff:ff') / IP(src='192.0.2.20', dst='255.255.255.255') / TCP(sport=50000, dport=9302) / Raw(b'SRCH * HTTP/1.1\n')))
    with_options = bytearray(frame())
    with_options[14] = 0x46
    with_options[16:18] = (int.from_bytes(with_options[16:18], 'big') + 4).to_bytes(2, 'big')
    with_options[24:24] = b'\0' * 4
    with_options = bytes(with_options)
    cases.append({'name': 'IPv4 with options does not match', 'frame': hexs(with_options), 'portal_mac': PORTAL_MAC, 'portal_ip': '192.0.2.20',
                  'expect': relay.is_search(with_options, PORTAL_MAC, '192.0.2.20')})
    add('uppercase hardware address', frame(), mac='02:00:00:00:00:03'.upper())
    rng = random.Random(9302)
    for i in range(120):
        data = bytearray(frame())
        for _ in range(rng.randrange(1, 4)):
            data[rng.randrange(len(data))] = rng.randrange(256)
        add(f'fuzz {i}', bytes(data))
    return cases


def arp_and_filter(auto, net, relay, upstream):
    """ARP frames and the capture filter, taken from a real run() with fake sockets."""
    from scapy.all import IP, UDP, Ether, Raw
    frames = {'portal_redirect': hexs(bytes(auto.portal_arp(STATE, False))), 'portal_repair': hexs(bytes(auto.portal_arp(STATE, True)))}
    filters, sent = [], []

    class Sock:
        def close(self):
            pass

    class Lock:
        def __init__(self, *args, **kwargs):
            pass

        def close(self, *args, **kwargs):
            pass

    class Guard:
        stdin = io.BytesIO()
        stdout = io.BytesIO(b'GUARD_READY\n')

        def __init__(self, *args, **kwargs):
            pass

        def poll(self):
            return None

        def wait(self, timeout=None):
            return 0

    Guard.stdin.close = lambda: None
    listing = 'Hardware Port: USB LAN\nDevice: en0\nEthernet Address: ' + OWN + '\n\nHardware Port: Wi-Fi\nDevice: en7\nEthernet Address: 02:00:00:00:00:07\n'
    real = {name: getattr(net, name) for name in ('require_admin', 'state_for', 'health', 'Lock', 'open_socket', 'receive', 'send')}
    real_list, real_popen = relay.list_ports, relay.subprocess.Popen
    with tempfile.TemporaryDirectory() as tmp:
        runtime = Path(tmp)
        config = runtime / 'auto-config.json'
        config.write_text(json.dumps({'network': STATE['config'], 'profile': '100', 'ps5_mac': PS5_MAC, 'portal_mac': PORTAL_MAC}))
        net.require_admin = lambda: None
        net.state_for = lambda cfg: STATE
        net.health = lambda: None
        net.Lock = Lock
        net.open_socket = lambda filt=None: (filters.append(filt) if filt else None) or Sock()
        net.receive = lambda sock: None
        net.send = lambda sock, fr: sent.append(bytes(fr))
        relay.list_ports = lambda: listing
        relay.subprocess.Popen = Guard
        timer = threading.Timer(0.6, lambda: os.kill(os.getpid(), signal.SIGTERM))
        timer.start()
        try:
            relay.run(config, runtime, None, None, None)
        finally:
            timer.cancel()
            for name, value in real.items():
                setattr(net, name, value)
            relay.list_ports, relay.subprocess.Popen = real_list, real_popen
    assert len(filters) == 1 and sent, 'run() did not open the capture or send the startup repairs'
    arps = [fr for fr in sent if fr[12:14] == b'\x08\x06']
    assert len(arps) == 9, arps  # three pairs at start, three to the PS5 on the way out
    frames['startup_sends'] = [hexs(fr) for fr in arps[:6]]
    return frames, filters[0]


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--upstream', type=Path, required=True, help='checkout of ps5-portal-high-bitrate at 4430daa')
    parser.add_argument('--relay', type=Path, required=True, help='the predecessor portal_stepout.py')
    parser.add_argument('--out', type=Path, required=True)
    args = parser.parse_args()
    import scapy
    checked_upstream(args.upstream)
    global auto, net
    import portal_active_probe as probe
    import portal_auto as auto
    import portal_auto_platform as net
    probe.network = net
    relay = load_relay(args.relay)
    packet, plain, stream, position = fixture()
    probe.PATCH_DELTA = auto.PROFILES['100']
    assert probe.mutate(packet)[1]

    args.out.mkdir(parents=True, exist_ok=True)
    meta = {'upstream': 'https://github.com/atameric/ps5-portal-high-bitrate', 'upstream_commit': '4430daa', 'upstream_files': REVIEWED,
            'python': sys.version.split()[0], 'scapy': scapy.__version__,
            'relay_sha256': hashlib.sha256(args.relay.read_bytes()).hexdigest(), 'state': STATE}
    mutate, slices = mutate_cases(probe, packet, position)
    arps, capture_filter = arp_and_filter(auto, net, relay, args.upstream)
    outputs = {
        'transform.json': {'meta': meta, 'cases': transform_cases(probe, net, packet)},
        'mutate.json': {'meta': meta, 'cases': mutate},
        'mutate_slices.json': {'meta': meta, **slices},
        'observe.json': {'meta': meta, 'cases': observe_cases(probe)},
        'protobuf.json': {'meta': meta, **protobuf_cases()},
        'search.json': {'meta': meta, 'cases': search_cases(relay)},
        'arp.json': {'meta': meta, 'capture_filter': capture_filter, 'frames': arps},
    }
    for name, data in outputs.items():
        (args.out / name).write_text(json.dumps(data, indent=1, sort_keys=True) + '\n', encoding='utf-8')
        print(f'{name}: ' + ', '.join(f'{k}={len(v)}' for k, v in data.items() if isinstance(v, (list, dict)) and k not in ('meta', 'state')))


if __name__ == '__main__':
    main()
