"""Offline checks of signed decisions with a software authenticator."""

import contextlib
import hashlib
import json
import zlib
from unittest import mock

import approve
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.asymmetric import ed25519

PAGE = "https://arbiter.example/"


def assertion(
    key,
    raw,
    decision="approve",
    origin="https://arbiter.example",
    rp_id="arbiter.example",
    flags=0x05,
):
    data = b"arbiter:reject\0" + raw if decision == "reject" else raw
    client = json.dumps(
        {
            "type": "webauthn.get",
            "challenge": approve.b64url(hashlib.sha256(data).digest()),
            "origin": origin,
        }
    ).encode()
    auth = hashlib.sha256(rp_id.encode()).digest() + bytes([flags]) + b"\0" * 4
    sig = key.sign(
        auth + hashlib.sha256(client).digest(), ec.ECDSA(hashes.SHA256())
    )
    return {
        "type": decision,
        "id": json.loads(raw)["id"],
        "credentialId": "c1",
        "authenticatorData": approve.b64url(auth),
        "clientDataJSON": approve.b64url(client),
        "signature": approve.b64url(sig),
    }


def check_request(key, keys, decision, expected, expired=False):
    def replies(topic, since, deadline):
        packed = publish.call_args.args[0]["click"].split("#r=")[1]
        raw = zlib.decompress(approve.unb64url(packed), -15)
        valid = assertion(key, raw, decision)
        other = "reject" if decision == "approve" else "approve"
        opposite = assertion(key, raw, other)
        yield {"type": "reject", "id": valid["id"]}
        yield dict(opposite, id="wrong")
        yield dict(valid, type=other)
        yield dict(opposite, signature=valid["signature"])
        if expired:
            clock.time.return_value = deadline
        yield valid

    argv = f"approve.py request --notify test --page {PAGE} --exec -- dummy"
    with (
        mock.patch("sys.argv", argv.split()),
        mock.patch.object(approve, "load_keys", return_value=keys),
        mock.patch.object(approve, "publish") as publish,
        mock.patch.object(approve, "messages", replies),
        mock.patch.object(approve, "time") as clock,
        mock.patch("subprocess.call", return_value=0) as execute,
        contextlib.redirect_stdout(None),
        contextlib.redirect_stderr(None),
    ):
        clock.time.return_value = 100
        assert approve.main() == expected
        if expected == 0:
            execute.assert_called_once_with(["dummy"])
        else:
            execute.assert_not_called()
    print(f"ok   request {decision}, expired={expired}")


def main():
    key = ec.generate_private_key(ec.SECP256R1())
    spki = key.public_key().public_bytes(
        serialization.Encoding.DER,
        serialization.PublicFormat.SubjectPublicKeyInfo,
    )
    keys = {"c1": approve.b64url(spki)}
    ed_spki = (
        ed25519.Ed25519PrivateKey.generate()
        .public_key()
        .public_bytes(
            serialization.Encoding.DER,
            serialization.PublicFormat.SubjectPublicKeyInfo,
        )
    )
    raw = b'{"id":"x","argv":["true"]}'
    approval = assertion(key, raw)
    rejection = assertion(key, raw, "reject")
    cases = {
        "valid approval": (approval, raw, None),
        "valid rejection": (rejection, raw, None),
        "approve→reject": (dict(approval, type="reject"), raw, "challenge"),
        "reject→approve": (dict(rejection, type="approve"), raw, "challenge"),
        "unknown type": (dict(approval, type="other"), raw, "type"),
        "missing type": ({}, raw, "type"),
        "reject without UV": (
            assertion(key, raw, "reject", flags=1),
            raw,
            "verification",
        ),
        "other request": (assertion(key, raw), b"{}", "challenge"),
        "other origin": (
            assertion(key, raw, origin="https://evil.example"),
            raw,
            "origin",
        ),
        "other rpId": (assertion(key, raw, rp_id="evil.example"), raw, "rpId"),
        "no UV": (assertion(key, raw, flags=0x01), raw, "verification"),
        "other key": (
            assertion(ec.generate_private_key(ec.SECP256R1()), raw),
            raw,
            "signature",
        ),
        "missing fields": (
            {"type": "approve", "credentialId": "c1"},
            raw,
            "malformed",
        ),
        "clientData not JSON": (
            dict(assertion(key, raw), clientDataJSON=approve.b64url(b"x")),
            raw,
            "malformed",
        ),
        "short authenticatorData": (
            dict(assertion(key, raw), authenticatorData=approve.b64url(b"x")),
            raw,
            "too short",
        ),
        "bad base64": (
            dict(assertion(key, raw), signature="!!!"),
            raw,
            "signature",
        ),
        "non-P-256 key": (
            assertion(key, raw),
            raw,
            "malformed",
            {"c1": approve.b64url(ed_spki)},
        ),
    }
    for name, (msg, data, want, *case_keys) in cases.items():
        got = approve.verify(msg, data, (case_keys or [keys])[0], PAGE)
        ok = got is None if want is None else (got and want in got)
        print(f"{'ok  ' if ok else 'FAIL'} {name}: {got}")
        assert ok
    check_request(key, keys, "approve", 0)
    check_request(key, keys, "reject", 1)
    for decision in ("approve", "reject"):
        check_request(key, keys, decision, 2, expired=True)


if __name__ == "__main__":
    main()
