"""Private state directory, process lock and stable HAP identifiers."""

import fcntl
import hashlib
import json
import os
from pathlib import Path
import tempfile

from pyhap.characteristic import Characteristic
from pyhap.iid_manager import IIDManager

from .const import DOMAIN


class IdentityError(Exception):
    """Never discard state to recover from an identity error."""


def private(path, directory=False):
    info = path.lstat()
    if (path.is_symlink() or info.st_uid != os.geteuid() or info.st_mode & 0o077
            or not (path.is_dir() if directory else path.is_file())):
        raise IdentityError


def atomic_write(path, payload):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as stream:
        try:
            stream.write(payload)
            stream.flush()
            os.fsync(stream.fileno())
            stream.close()
            os.replace(stream.name, path)
            fd = os.open(path.parent, os.O_DIRECTORY)
            try:
                os.fsync(fd)
            finally:
                os.close(fd)
        finally:
            Path(stream.name).unlink(missing_ok=True)


def allocate(table, key, minimum, excluded=()):
    if key not in table:
        value = max(table.values(), default=minimum - 1) + 1
        while value in excluded:
            value += 1
        if value > 65535:
            raise IdentityError
        table[key] = value
    return table[key]


class StableIIDs(IIDManager):
    def __init__(self, table):
        super().__init__()
        self.table = table

    def get_iid_for_obj(self, obj):
        service = obj.service if isinstance(obj, Characteristic) else obj
        key = f"{service.type_id}/{service.unique_id}"
        if obj is not service:
            key += f"/{obj.type_id}/{obj.unique_id}"
        value = allocate(self.table, key, 1)
        if value in self.objs:
            raise IdentityError
        return value


class Identity:
    def __init__(self, root, entry_id):
        self.base = Path(root) / DOMAIN / entry_id
        self.entry_id = entry_id
        self.path = self.base / "bridge.json"
        self.fd = None
        self.aids = {}
        self.iids = {"1": {}}
        self.hap = None

    def acquire(self, initialized):
        if not initialized:
            self.base.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        private(self.base.parent, directory=True)
        if not initialized:
            self.base.mkdir(mode=0o700, parents=True, exist_ok=True)
        private(self.base, directory=True)
        self.fd = os.open(self.base, os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            fcntl.flock(self.fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            if not initialized and not self.path.exists() and not self.path.is_symlink():
                return
            private(self.path)
            envelope = json.loads(self.path.read_bytes())
            payload = envelope["payload"].encode()
            if hashlib.sha256(payload).hexdigest() != envelope["checksum"]:
                raise IdentityError
            data = json.loads(payload)
            if data["version"] != 1 or data["entry"] != self.entry_id:
                raise IdentityError
            self.aids, self.iids, self.hap = data["aids"], data["iids"], data["hap"]
            if not self.hap or set(self.iids) != {"1", *map(str, self.aids.values())}:
                raise IdentityError
            for table in [self.aids, *self.iids.values()]:
                if (not table or len(set(table.values())) != len(table)
                        or any(type(v) is not int or not 1 <= v <= 65535 for v in table.values())):
                    raise IdentityError
            if {1, 7}.intersection(self.aids.values()):
                raise IdentityError
        except BaseException:
            self.close()
            raise

    def snapshot(self, hap):
        payload = json.dumps({
            "version": 1, "entry": self.entry_id,
            "aids": self.aids, "iids": self.iids, "hap": hap,
        })
        return json.dumps({
            "payload": payload, "checksum": hashlib.sha256(payload.encode()).hexdigest(),
        }).encode()

    def accessory(self, device):
        # The anchor is a real primary source. A wholly replaced device never
        # receives the previous accessory's Home automations.
        ref = next(r for r in device["sources"] if r["id"] == device["anchor"])
        key = json.dumps([ref[k] for k in ("slot", "id", "device", "platform", "config")])
        return allocate(self.aids, key, 2, (7,))

    def manager(self, aid):
        return StableIIDs(self.iids.setdefault(str(aid), {}))

    def close(self):
        if self.fd is not None:
            os.close(self.fd)
            self.fd = None
