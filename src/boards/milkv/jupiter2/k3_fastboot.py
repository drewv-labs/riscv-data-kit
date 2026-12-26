#!/usr/bin/env python3
"""Persistent single-handle libusb fastboot flasher for Milk-V Jupiter 2 (SpacemiT K3).

Solves two macOS Apple Silicon XHCI / IOKit quirks that break stock Google `fastboot`:
  1. macOS leaves vendor-specific (`bDeviceClass=0xff`) SpacemiT USB download
     gadgets (`0x361c:0x1001`) unconfigured (`active_cfg=0`), so IOKit never
     publishes an `IOUSBHostInterface` for stock `fastboot`.
  2. Closing and reopening `IOUSBHostInterface` across separate `fastboot` CLI
     processes resets Apple XHCI's host bulk endpoint toggle to `DATA0` while
     SpacemiT's minimal BootROM gadget expects `DATA1`, causing the 2nd CLI
     command's `ReadPipe` to block indefinitely.

Keeping one persistent `libusb` handle open per firmware stage (BootROM -> FSBL
-> U-Boot fastboot server) with explicit per-transfer timeouts and streaming
Android Sparse v1.0 slicing (using `FILL(0)` for zero blocks inside a slice and
`DONT_CARE` for out-of-slice offsets) avoids toggle desync and hangs completely.
"""

from __future__ import annotations

import argparse
import contextlib
import ctypes
import ctypes.util
import json
import os
import struct
import sys
import time
from collections.abc import Iterator
from dataclasses import dataclass
from pathlib import Path
from typing import Protocol

FASTBOOT_CLASS = 0xFF
FASTBOOT_SUBCLASS = 0x42
FASTBOOT_PROTOCOL = 0x03

PREFERRED_VIDS = (0x361C, 0x18D1)

SPARSE_HEADER_MAGIC = 0xED26FF3A
SPARSE_MAJOR_VERSION = 1
SPARSE_MINOR_VERSION = 0
SPARSE_HEADER_SIZE = 28
SPARSE_CHUNK_HEADER_SIZE = 12
SPARSE_BLK_SIZE = 4096

CHUNK_TYPE_RAW = 0xCAC1
CHUNK_TYPE_FILL = 0xCAC2
CHUNK_TYPE_DONT_CARE = 0xCAC3

DEFAULT_MAX_DOWNLOAD_SIZE = 64 * 1024 * 1024
BULK_WRITE_CHUNK = 1024 * 1024
MAX_RAW_CHUNK_BLOCKS = 16384  # 64 MiB per RAW chunk
MAX_FILL_CHUNK_BLOCKS = 32768  # 128 MiB per FILL(0) chunk
MAX_SLICE_LOGICAL_BLOCKS = 131072  # 512 MiB logical span per slice


class FastbootError(RuntimeError):
    """Raised on USB transport or fastboot protocol failure."""


class FastbootProtocolFail(FastbootError):
    """Raised when the target responds with an explicit fastboot FAIL reply."""


class FastbootTransportError(FastbootError):
    """Raised on low-level USB bulk I/O error or timeout."""


class FastbootTransport(Protocol):
    label: str
    max_packet_size: int

    def write(self, data: bytes | memoryview, timeout_ms: int = 30000) -> None: ...

    def read(self, length: int = 4096, timeout_ms: int = 10000) -> bytes: ...

    def close(self) -> None: ...


class _LibusbDeviceDescriptor(ctypes.Structure):
    _fields_ = [
        ("bLength", ctypes.c_uint8),
        ("bDescriptorType", ctypes.c_uint8),
        ("bcdUSB", ctypes.c_uint16),
        ("bDeviceClass", ctypes.c_uint8),
        ("bDeviceSubClass", ctypes.c_uint8),
        ("bDeviceProtocol", ctypes.c_uint8),
        ("bMaxPacketSize0", ctypes.c_uint8),
        ("idVendor", ctypes.c_uint16),
        ("idProduct", ctypes.c_uint16),
        ("bcdDevice", ctypes.c_uint16),
        ("iManufacturer", ctypes.c_uint8),
        ("iProduct", ctypes.c_uint8),
        ("iSerialNumber", ctypes.c_uint8),
        ("bNumConfigurations", ctypes.c_uint8),
    ]


class _LibusbEndpointDescriptor(ctypes.Structure):
    _fields_ = [
        ("bLength", ctypes.c_uint8),
        ("bDescriptorType", ctypes.c_uint8),
        ("bEndpointAddress", ctypes.c_uint8),
        ("bmAttributes", ctypes.c_uint8),
        ("wMaxPacketSize", ctypes.c_uint16),
        ("bInterval", ctypes.c_uint8),
        ("bRefresh", ctypes.c_uint8),
        ("bSynchAddress", ctypes.c_uint8),
        ("extra", ctypes.POINTER(ctypes.c_uint8)),
        ("extra_length", ctypes.c_int),
    ]


class _LibusbInterfaceDescriptor(ctypes.Structure):
    _fields_ = [
        ("bLength", ctypes.c_uint8),
        ("bDescriptorType", ctypes.c_uint8),
        ("bInterfaceNumber", ctypes.c_uint8),
        ("bAlternateSetting", ctypes.c_uint8),
        ("bNumEndpoints", ctypes.c_uint8),
        ("bInterfaceClass", ctypes.c_uint8),
        ("bInterfaceSubClass", ctypes.c_uint8),
        ("bInterfaceProtocol", ctypes.c_uint8),
        ("iInterface", ctypes.c_uint8),
        ("endpoint", ctypes.POINTER(_LibusbEndpointDescriptor)),
        ("extra", ctypes.POINTER(ctypes.c_uint8)),
        ("extra_length", ctypes.c_int),
    ]


class _LibusbInterface(ctypes.Structure):
    _fields_ = [
        ("altsetting", ctypes.POINTER(_LibusbInterfaceDescriptor)),
        ("num_altsetting", ctypes.c_int),
    ]


class _LibusbConfigDescriptor(ctypes.Structure):
    _fields_ = [
        ("bLength", ctypes.c_uint8),
        ("bDescriptorType", ctypes.c_uint8),
        ("wTotalLength", ctypes.c_uint16),
        ("bNumInterfaces", ctypes.c_uint8),
        ("bConfigurationValue", ctypes.c_uint8),
        ("iConfiguration", ctypes.c_uint8),
        ("bmAttributes", ctypes.c_uint8),
        ("MaxPower", ctypes.c_uint8),
        ("interface", ctypes.POINTER(_LibusbInterface)),
        ("extra", ctypes.POINTER(ctypes.c_uint8)),
        ("extra_length", ctypes.c_int),
    ]


@dataclass(frozen=True)
class FastbootDeviceInfo:
    vid: int
    pid: int
    bus: int
    address: int
    config_value: int
    interface_number: int
    ep_in: int
    ep_out: int
    max_packet_size: int

    @property
    def label(self) -> str:
        return f"usb:{self.vid:04x}:{self.pid:04x} (bus={self.bus}, addr={self.address})"


def find_libusb_path() -> str | None:
    candidates = [
        os.environ.get("RVDK_LIBUSB_PATH", ""),
        "/opt/homebrew/lib/libusb-1.0.dylib",
        "/usr/local/lib/libusb-1.0.dylib",
        "/usr/lib/x86_64-linux-gnu/libusb-1.0.so.0",
        "/usr/lib/aarch64-linux-gnu/libusb-1.0.so.0",
        "/usr/lib/riscv64-linux-gnu/libusb-1.0.so.0",
    ]
    for cand in candidates:
        if cand and os.path.isfile(cand):
            return cand
    found = ctypes.util.find_library("usb-1.0")
    return found


def _load_libusb() -> ctypes.CDLL:
    lib_path = find_libusb_path()
    if not lib_path:
        raise FastbootError(
            "Missing libusb-1.0 library required for macOS persistent fastboot. Run: brew install libusb"
        )
    lib = ctypes.CDLL(lib_path)
    lib.libusb_init.argtypes = [ctypes.POINTER(ctypes.c_void_p)]
    lib.libusb_init.restype = ctypes.c_int
    lib.libusb_exit.argtypes = [ctypes.c_void_p]
    lib.libusb_exit.restype = None
    lib.libusb_get_device_list.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.POINTER(ctypes.c_void_p))]
    lib.libusb_get_device_list.restype = ctypes.c_ssize_t
    lib.libusb_free_device_list.argtypes = [ctypes.POINTER(ctypes.c_void_p), ctypes.c_int]
    lib.libusb_free_device_list.restype = None
    lib.libusb_get_device_descriptor.argtypes = [ctypes.c_void_p, ctypes.POINTER(_LibusbDeviceDescriptor)]
    lib.libusb_get_device_descriptor.restype = ctypes.c_int
    lib.libusb_get_config_descriptor.argtypes = [
        ctypes.c_void_p,
        ctypes.c_uint8,
        ctypes.POINTER(ctypes.POINTER(_LibusbConfigDescriptor)),
    ]
    lib.libusb_get_config_descriptor.restype = ctypes.c_int
    lib.libusb_free_config_descriptor.argtypes = [ctypes.POINTER(_LibusbConfigDescriptor)]
    lib.libusb_free_config_descriptor.restype = None
    lib.libusb_get_bus_number.argtypes = [ctypes.c_void_p]
    lib.libusb_get_bus_number.restype = ctypes.c_uint8
    lib.libusb_get_device_address.argtypes = [ctypes.c_void_p]
    lib.libusb_get_device_address.restype = ctypes.c_uint8
    lib.libusb_open.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_void_p)]
    lib.libusb_open.restype = ctypes.c_int
    lib.libusb_close.argtypes = [ctypes.c_void_p]
    lib.libusb_close.restype = None
    lib.libusb_get_configuration.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_int)]
    lib.libusb_get_configuration.restype = ctypes.c_int
    lib.libusb_set_configuration.argtypes = [ctypes.c_void_p, ctypes.c_int]
    lib.libusb_set_configuration.restype = ctypes.c_int
    lib.libusb_claim_interface.argtypes = [ctypes.c_void_p, ctypes.c_int]
    lib.libusb_claim_interface.restype = ctypes.c_int
    lib.libusb_release_interface.argtypes = [ctypes.c_void_p, ctypes.c_int]
    lib.libusb_release_interface.restype = ctypes.c_int
    lib.libusb_reset_device.argtypes = [ctypes.c_void_p]
    lib.libusb_reset_device.restype = ctypes.c_int
    lib.libusb_bulk_transfer.argtypes = [
        ctypes.c_void_p,
        ctypes.c_uint8,
        ctypes.c_void_p,
        ctypes.c_int,
        ctypes.POINTER(ctypes.c_int),
        ctypes.c_uint,
    ]
    lib.libusb_bulk_transfer.restype = ctypes.c_int
    lib.libusb_error_name.argtypes = [ctypes.c_int]
    lib.libusb_error_name.restype = ctypes.c_char_p
    return lib


def _err_name(lib: ctypes.CDLL, rc: int) -> str:
    raw = lib.libusb_error_name(rc)
    return raw.decode("ascii", errors="replace") if raw else f"ERR({rc})"


def _inspect_device(lib: ctypes.CDLL, dev: ctypes.c_void_p) -> FastbootDeviceInfo | None:
    dd = _LibusbDeviceDescriptor()
    if lib.libusb_get_device_descriptor(dev, ctypes.byref(dd)) != 0:
        return None
    for cfg_idx in range(dd.bNumConfigurations):
        cfg_ptr = ctypes.POINTER(_LibusbConfigDescriptor)()
        if lib.libusb_get_config_descriptor(dev, cfg_idx, ctypes.byref(cfg_ptr)) != 0 or not cfg_ptr:
            continue
        try:
            cfg = cfg_ptr.contents
            for i in range(cfg.bNumInterfaces):
                intf = cfg.interface[i]
                for j in range(intf.num_altsetting):
                    alt = intf.altsetting[j]
                    if (
                        alt.bInterfaceClass == FASTBOOT_CLASS
                        and alt.bInterfaceSubClass == FASTBOOT_SUBCLASS
                        and alt.bInterfaceProtocol == FASTBOOT_PROTOCOL
                    ):
                        ep_in = 0
                        ep_out = 0
                        max_pkt = 512
                        for k in range(alt.bNumEndpoints):
                            ep = alt.endpoint[k]
                            if (ep.bmAttributes & 0x03) != 0x02:
                                continue
                            if ep.bEndpointAddress & 0x80:
                                ep_in = ep.bEndpointAddress
                                max_pkt = max(max_pkt, int(ep.wMaxPacketSize))
                            else:
                                ep_out = ep.bEndpointAddress
                        if ep_in and ep_out:
                            return FastbootDeviceInfo(
                                vid=int(dd.idVendor),
                                pid=int(dd.idProduct),
                                bus=int(lib.libusb_get_bus_number(dev)),
                                address=int(lib.libusb_get_device_address(dev)),
                                config_value=int(cfg.bConfigurationValue),
                                interface_number=int(alt.bInterfaceNumber),
                                ep_in=ep_in,
                                ep_out=ep_out,
                                max_packet_size=max_pkt,
                            )
        finally:
            lib.libusb_free_config_descriptor(cfg_ptr)
    return None


def _rank_device(info: FastbootDeviceInfo) -> tuple[int, int, int]:
    try:
        vid_rank = PREFERRED_VIDS.index(info.vid)
    except ValueError:
        vid_rank = len(PREFERRED_VIDS)
    return (vid_rank, info.bus, info.address)


_LIBUSB_DLL: ctypes.CDLL | None = None
_LIBUSB_CTX: ctypes.c_void_p | None = None


def _get_libusb() -> tuple[ctypes.CDLL, ctypes.c_void_p]:
    """Return a single process-wide (libusb DLL, libusb_context) pair.

    Avoids macOS libusb `darwin_exit()` deadlocks caused by repeatedly spawning
    and tearing down the `org.libusb.device-hotplug` CFRunLoop thread across
    USB 2.0 -> USB 3.0 SuperSpeed re-enumerations.
    """
    global _LIBUSB_DLL, _LIBUSB_CTX
    if _LIBUSB_DLL is None:
        _LIBUSB_DLL = _load_libusb()
    if _LIBUSB_CTX is None:
        ctx = ctypes.c_void_p()
        rc = _LIBUSB_DLL.libusb_init(ctypes.byref(ctx))
        if rc != 0:
            raise FastbootError(f"libusb_init failed: {_err_name(_LIBUSB_DLL, rc)}")
        _LIBUSB_CTX = ctx
    return _LIBUSB_DLL, _LIBUSB_CTX


def detect_fastboot_devices() -> list[FastbootDeviceInfo]:
    """Enumerate fastboot-class USB devices strictly via descriptor inspection (no bulk I/O)."""
    lib, ctx = _get_libusb()
    found: list[FastbootDeviceInfo] = []
    devs = ctypes.POINTER(ctypes.c_void_p)()
    cnt = lib.libusb_get_device_list(ctx, ctypes.byref(devs))
    try:
        for i in range(max(cnt, 0)):
            info = _inspect_device(lib, devs[i])
            if info is not None:
                found.append(info)
    finally:
        if cnt >= 0:
            lib.libusb_free_device_list(devs, 1)
    found.sort(key=_rank_device)
    return found


class LibusbTransport:
    """Persistent single-handle libusb bulk transport for one fastboot stage."""

    def __init__(self, lib: ctypes.CDLL, handle: ctypes.c_void_p, info: FastbootDeviceInfo) -> None:
        self._lib = lib
        self._handle: ctypes.c_void_p | None = handle
        self.info = info
        self.label = info.label
        self.max_packet_size = info.max_packet_size

    @classmethod
    def open_first(cls, timeout_s: float = 15.0) -> LibusbTransport:
        lib, ctx = _get_libusb()
        deadline = time.monotonic() + max(timeout_s, 0.5)
        last_err = "no fastboot USB device found"
        while True:
            devs = ctypes.POINTER(ctypes.c_void_p)()
            cnt = lib.libusb_get_device_list(ctx, ctypes.byref(devs))
            candidates: list[tuple[FastbootDeviceInfo, ctypes.c_void_p]] = []
            try:
                for i in range(max(cnt, 0)):
                    info = _inspect_device(lib, devs[i])
                    if info is not None:
                        candidates.append((info, devs[i]))
                candidates.sort(key=lambda pair: _rank_device(pair[0]))
                for info, dev in candidates:
                    handle = ctypes.c_void_p()
                    rc_open = lib.libusb_open(dev, ctypes.byref(handle))
                    if rc_open != 0:
                        last_err = f"libusb_open({info.label}): {_err_name(lib, rc_open)}"
                        continue
                    cur_cfg = ctypes.c_int(-1)
                    rc_gcfg = lib.libusb_get_configuration(handle, ctypes.byref(cur_cfg))
                    if rc_gcfg != 0 or cur_cfg.value != info.config_value:
                        rc_scfg = lib.libusb_set_configuration(handle, info.config_value)
                        if rc_scfg != 0:
                            last_err = f"libusb_set_configuration({info.label}): {_err_name(lib, rc_scfg)}"
                            lib.libusb_close(handle)
                            continue
                    rc_claim = lib.libusb_claim_interface(handle, info.interface_number)
                    if rc_claim != 0:
                        last_err = f"libusb_claim_interface({info.label}): {_err_name(lib, rc_claim)}"
                        lib.libusb_close(handle)
                        continue
                    lib.libusb_free_device_list(devs, 1)
                    return cls(lib, handle, info)
            except Exception:
                if cnt >= 0:
                    lib.libusb_free_device_list(devs, 1)
                raise
            if cnt >= 0:
                lib.libusb_free_device_list(devs, 1)
            if time.monotonic() >= deadline:
                raise FastbootError(f"Timed out waiting for fastboot USB device ({last_err})")
            time.sleep(0.25)

    def write(self, data: bytes | memoryview, timeout_ms: int = 30000) -> None:
        if self._handle is None:
            raise FastbootError("USB transport already closed")
        view = memoryview(data)
        total = len(view)
        offset = 0
        while offset < total:
            chunk = bytes(view[offset : offset + BULK_WRITE_CHUNK])
            buf = (ctypes.c_ubyte * len(chunk)).from_buffer_copy(chunk)
            transferred = ctypes.c_int(0)
            rc = self._lib.libusb_bulk_transfer(
                self._handle,
                self.info.ep_out,
                buf,
                len(chunk),
                ctypes.byref(transferred),
                timeout_ms,
            )
            if rc != 0:
                raise FastbootTransportError(f"USB bulk OUT failed at {offset}/{total}: {_err_name(self._lib, rc)}")
            if transferred.value <= 0:
                raise FastbootTransportError(f"USB bulk OUT transferred 0 bytes at {offset}/{total}")
            offset += transferred.value

    def read(self, length: int = 4096, timeout_ms: int = 10000) -> bytes:
        if self._handle is None:
            raise FastbootTransportError("USB transport already closed")
        buf_len = max(length, 4096, self.max_packet_size)
        buf = (ctypes.c_ubyte * buf_len)()
        transferred = ctypes.c_int(0)
        rc = self._lib.libusb_bulk_transfer(
            self._handle,
            self.info.ep_in,
            buf,
            buf_len,
            ctypes.byref(transferred),
            timeout_ms,
        )
        if rc != 0:
            raise FastbootTransportError(f"USB bulk IN failed: {_err_name(self._lib, rc)}")
        return bytes(buf[: transferred.value])

    def reset_usb(self) -> int:
        if self._handle is None:
            return -1
        return int(self._lib.libusb_reset_device(self._handle))

    def close(self) -> None:
        if self._handle is not None:
            with contextlib.suppress(Exception):
                self._lib.libusb_release_interface(self._handle, self.info.interface_number)
            with contextlib.suppress(Exception):
                self._lib.libusb_close(self._handle)
            self._handle = None


class FastbootSession:
    """Fastboot protocol driver operating over a single persistent transport handle."""

    def __init__(self, transport: FastbootTransport) -> None:
        self.transport = transport

    def _read_response(self, cmd_label: str, timeout_ms: int = 15000) -> tuple[str, str]:
        while True:
            raw = self.transport.read(4096, timeout_ms=timeout_ms)
            if len(raw) < 4:
                raise FastbootError(f"{cmd_label}: truncated fastboot reply ({raw!r})")
            tag = raw[:4].decode("ascii", errors="replace")
            msg = raw[4:].decode("utf-8", errors="replace").strip("\x00")
            if tag in ("INFO", "TEXT"):
                if msg:
                    print(f"  [TARGET:{tag}] {msg}", flush=True)
                continue
            if tag in ("OKAY", "DATA"):
                return (tag, msg)
            if tag == "FAIL":
                raise FastbootProtocolFail(f"{cmd_label}: FAIL {msg}")
            raise FastbootError(f"{cmd_label}: unexpected reply {tag!r} ({msg!r})")

    def command(self, cmd: str, timeout_ms: int = 15000) -> tuple[str, str]:
        self.transport.write(cmd.encode("ascii"), timeout_ms=min(timeout_ms, 10000))
        return self._read_response(cmd, timeout_ms=timeout_ms)

    def getvar(self, name: str, timeout_ms: int = 5000) -> str | None:
        try:
            tag, val = self.command(f"getvar:{name}", timeout_ms=timeout_ms)
        except FastbootProtocolFail:
            return None
        if tag != "OKAY":
            return None
        return val.strip()

    def download(self, payload: bytes | memoryview, *, label: str = "", timeout_ms: int = 120000) -> None:
        size = len(payload)
        tag, hex_len = self.command(f"download:{size:08x}", timeout_ms=10000)
        if tag != "DATA":
            raise FastbootError(f"download({label or size}): expected DATA, got {tag} {hex_len}")
        try:
            accepted = int(hex_len, 16)
        except ValueError as exc:
            raise FastbootError(f"download({label or size}): invalid DATA length {hex_len!r}") from exc
        if accepted != size:
            raise FastbootError(f"download({label or size}): target requested {accepted} bytes, sent {size}")
        self.transport.write(payload, timeout_ms=30000)
        fin_tag, fin_msg = self._read_response(f"download-done:{label or size}", timeout_ms=timeout_ms)
        if fin_tag != "OKAY":
            raise FastbootError(f"download({label or size}): expected OKAY, got {fin_tag} {fin_msg}")

    def stage_file(self, path: Path) -> None:
        data = path.read_bytes()
        self.download(data, label=path.name)

    def flash_file(self, partition: str, path: Path, max_download_bytes: int) -> None:
        size = path.stat().st_size
        t0 = time.monotonic()
        if size <= max_download_bytes:
            self.download(path.read_bytes(), label=f"{partition}:{path.name}")
            self.command(f"flash:{partition}", timeout_ms=300000)
            elapsed = max(time.monotonic() - t0, 0.001)
            mib = size / (1024 * 1024)
            if mib >= 1.0:
                print(f"    flashed {partition} ({mib:.1f} MiB in {elapsed:.1f}s, {mib / elapsed:.1f} MiB/s)", flush=True)
            return

        total_mib = size / (1024 * 1024)
        for slice_idx, _start_blk, end_blk, total_blks, sparse_buf in iter_sparse_slices(
            path, max_download_bytes=max_download_bytes
        ):
            self.download(sparse_buf, label=f"{partition}[{slice_idx}]")
            self.command(f"flash:{partition}", timeout_ms=300000)
            done_mib = min(total_mib, (end_blk * SPARSE_BLK_SIZE) / (1024 * 1024))
            pct = (end_blk / max(total_blks, 1)) * 100.0
            elapsed = max(time.monotonic() - t0, 0.001)
            print(
                f"    [{partition}] slice {slice_idx}: {done_mib:.1f} / {total_mib:.1f} MiB "
                f"({pct:.1f}%, wire={len(sparse_buf) / (1024 * 1024):.1f} MiB, {done_mib / elapsed:.1f} MiB/s)",
                flush=True,
            )


def _pack_chunk_header(chunk_type: int, chunk_blocks: int, data_len: int) -> bytes:
    return struct.pack("<2H2I", chunk_type, 0, chunk_blocks, SPARSE_CHUNK_HEADER_SIZE + data_len)


def iter_sparse_slices(
    file_path: Path,
    *,
    max_download_bytes: int,
    blk_sz: int = SPARSE_BLK_SIZE,
) -> Iterator[tuple[int, int, int, int, bytes]]:
    """Yield Android Sparse v1.0 slices fitting strictly inside `max_download_bytes`.

    - Blocks before `start_blk` and after `end_blk` use `DONT_CARE` so previous
      slices are preserved untouched.
    - All-zero blocks inside `[start_blk, end_blk)` use `FILL(0x00000000)` so
      stale data on dirty UFS is explicitly zeroed while keeping USB wire traffic
      minimal.
    """
    file_size = file_path.stat().st_size
    if file_size == 0:
        return
    total_blks = (file_size + blk_sz - 1) // blk_sz
    zero_blk = b"\x00" * blk_sz
    # Keep comfortable overhead margin below max_download_bytes
    slice_budget = min(max_download_bytes - 65536, max(blk_sz * 16, (max_download_bytes * 7) // 8))
    if slice_budget < blk_sz * 4:
        slice_budget = max(blk_sz * 4, max_download_bytes - 4096)

    slice_idx = 0
    cur_blk = 0

    with file_path.open("rb") as fh:
        while cur_blk < total_blks:
            slice_idx += 1
            start_blk = cur_blk
            chunks: list[bytes] = []
            wire_bytes = SPARSE_HEADER_SIZE + 2 * SPARSE_CHUNK_HEADER_SIZE

            if start_blk > 0:
                chunks.append(_pack_chunk_header(CHUNK_TYPE_DONT_CARE, start_blk, 0))

            run_kind: str | None = None  # "raw" or "fill"
            run_blocks = 0
            raw_parts: list[bytes] = []

            def _flush_run(target_chunks: list[bytes]) -> None:
                nonlocal run_kind, run_blocks, raw_parts, wire_bytes
                if run_kind == "raw" and run_blocks > 0:
                    payload = b"".join(raw_parts)
                    target_chunks.append(_pack_chunk_header(CHUNK_TYPE_RAW, run_blocks, len(payload)))
                    target_chunks.append(payload)
                    wire_bytes += SPARSE_CHUNK_HEADER_SIZE + len(payload)
                elif run_kind == "fill" and run_blocks > 0:
                    target_chunks.append(_pack_chunk_header(CHUNK_TYPE_FILL, run_blocks, 4))
                    target_chunks.append(b"\x00\x00\x00\x00")
                    wire_bytes += SPARSE_CHUNK_HEADER_SIZE + 4
                run_kind = None
                run_blocks = 0
                raw_parts = []

            while cur_blk < total_blks and (cur_blk - start_blk) < MAX_SLICE_LOGICAL_BLOCKS:
                blk = fh.read(blk_sz)
                if not blk:
                    break
                if len(blk) < blk_sz:
                    blk = blk.ljust(blk_sz, b"\x00")

                if blk == zero_blk:
                    if run_kind == "raw":
                        _flush_run(chunks)
                    if run_kind == "fill" and run_blocks >= MAX_FILL_CHUNK_BLOCKS:
                        _flush_run(chunks)
                    if run_kind is None and wire_bytes + SPARSE_CHUNK_HEADER_SIZE + 4 > slice_budget:
                        fh.seek(cur_blk * blk_sz)
                        break
                    run_kind = "fill"
                    run_blocks += 1
                else:
                    pending_raw_cost = (
                        (run_blocks + 1) * blk_sz + SPARSE_CHUNK_HEADER_SIZE
                        if run_kind == "raw"
                        else blk_sz + SPARSE_CHUNK_HEADER_SIZE
                    )
                    if run_kind == "fill":
                        _flush_run(chunks)
                    if wire_bytes + pending_raw_cost > slice_budget and (cur_blk > start_blk):
                        _flush_run(chunks)
                        fh.seek(cur_blk * blk_sz)
                        break
                    if run_kind == "raw" and run_blocks >= MAX_RAW_CHUNK_BLOCKS:
                        _flush_run(chunks)
                    run_kind = "raw"
                    run_blocks += 1
                    raw_parts.append(blk)

                cur_blk += 1

            _flush_run(chunks)
            end_blk = cur_blk
            if end_blk < total_blks:
                chunks.append(_pack_chunk_header(CHUNK_TYPE_DONT_CARE, total_blks - end_blk, 0))

            # Count chunk headers (each RAW/FILL pushes header + data, DONT_CARE pushes header only)
            # Track exact chunk count by rebuilding cleanly:
            total_chunks = 0
            idx = 0
            while idx < len(chunks):
                ctype = struct.unpack_from("<H", chunks[idx], 0)[0]
                total_chunks += 1
                idx += 1 if ctype == CHUNK_TYPE_DONT_CARE else 2

            hdr = struct.pack(
                "<I4H4I",
                SPARSE_HEADER_MAGIC,
                SPARSE_MAJOR_VERSION,
                SPARSE_MINOR_VERSION,
                SPARSE_HEADER_SIZE,
                SPARSE_CHUNK_HEADER_SIZE,
                blk_sz,
                total_blks,
                total_chunks,
                0,
            )
            yield (slice_idx, start_blk, end_blk, total_blks, hdr + b"".join(chunks))


def resolve_part_json(stage_dir: Path, size_str: str) -> Path | None:
    direct = stage_dir / f"partition_{size_str}.json"
    if direct.is_file():
        return direct
    if size_str.endswith("M") and size_str[:-1].isdigit():
        sz_mb = int(size_str[:-1])
        while sz_mb >= 1:
            cand = stage_dir / f"partition_{sz_mb}M.json"
            if cand.is_file():
                return cand
            sz_mb //= 2
    return None


def parse_max_download_size(raw: str | None) -> int:
    if not raw:
        return DEFAULT_MAX_DOWNLOAD_SIZE
    text = raw.strip().lower()
    try:
        val = int(text, 16) if text.startswith("0x") or any(c in "abcdef" for c in text) else int(text, 10)
    except ValueError:
        return DEFAULT_MAX_DOWNLOAD_SIZE
    return val if val >= 4 * 1024 * 1024 else DEFAULT_MAX_DOWNLOAD_SIZE


def _flash_part_table(
    session: FastbootSession,
    stage_dir: Path,
    var_name: str,
    phase_label: str,
    max_download_bytes: int,
) -> None:
    size_val = session.getvar(var_name, timeout_ms=5000)
    if not size_val or size_val.lower() == "null":
        print(f"[WARN] Target reported {var_name}='{size_val or '<empty>'}'; skipping {phase_label} phase.", flush=True)
        return
    part_json = resolve_part_json(stage_dir, size_val)
    if part_json is None:
        raise FastbootError(f"No matching partition table found in {stage_dir} for {var_name}='{size_val}'.")
    doc = json.loads(part_json.read_text(encoding="utf-8"))
    fmt = str(doc.get("format") or "").strip()
    if not fmt:
        raise FastbootError(f"Missing 'format' field in {part_json}.")

    print(f"[RVDK:JUPITER2-FASTBOOT] Flashing {phase_label} ({var_name}={size_val} -> {part_json.name})...", flush=True)
    session.flash_file(fmt, part_json, max_download_bytes)
    for part in doc.get("partitions") or []:
        name = str(part.get("name") or "").strip()
        img = str(part.get("image") or "").strip()
        if not name or not img:
            continue
        cand1 = stage_dir / img
        cand2 = stage_dir / Path(img).name
        resolved = cand1 if cand1.is_file() else cand2
        if not resolved.is_file():
            raise FastbootError(f"Missing partition payload for '{name}': {resolved}")
        print(f"[RVDK:JUPITER2-FASTBOOT]   -> flash {name} ({resolved.name})", flush=True)
        session.flash_file(name, resolved, max_download_bytes)
    print(f"  [OK] Completed {phase_label} flash ({var_name}={size_val})", flush=True)


def _open_and_probe(
    probe_var: str,
    *,
    initial_delay_s: float = 0.0,
    timeout_s: float = 25.0,
) -> tuple[LibusbTransport, FastbootSession, str | None]:
    """Open fastboot USB handle and verify bulk I/O responds (retrying transient re-enumeration IO errors)."""
    if initial_delay_s > 0:
        time.sleep(initial_delay_s)
    deadline = time.monotonic() + max(timeout_s, 3.0)
    last_err: Exception | None = None
    while True:
        remaining = max(deadline - time.monotonic(), 1.0)
        transport = LibusbTransport.open_first(timeout_s=remaining)
        time.sleep(0.3)
        session = FastbootSession(transport)
        try:
            val = session.getvar(probe_var, timeout_ms=3000)
            return transport, session, val
        except FastbootTransportError as exc:
            last_err = exc
            transport.close()
            if time.monotonic() >= deadline:
                raise FastbootTransportError(f"Probe '{probe_var}' failed after re-enumeration: {last_err}") from exc
            time.sleep(0.5)


def run_flash(stage_dir: Path, *, nor_only: bool, blk_only: bool, skip_ec: bool) -> None:
    fsbl_bin = stage_dir / "factory" / "FSBL.bin"
    if not fsbl_bin.is_file():
        fsbl_bin = stage_dir / "FSBL.bin"
    uboot_itb = stage_dir / "u-boot.itb"
    if not fsbl_bin.is_file() or not uboot_itb.is_file():
        raise FastbootError(f"Missing FSBL.bin or u-boot.itb in {stage_dir}")

    transport = LibusbTransport.open_first(timeout_s=15.0)
    time.sleep(0.25)
    session = FastbootSession(transport)
    try:
        print(f"[RVDK:JUPITER2-FASTBOOT] Opened persistent libusb handle: {transport.label}", flush=True)
        try:
            ver_brom = session.getvar("version-brom", timeout_ms=3000)
        except FastbootTransportError:
            print("[WARN] Initial probe timed out/errored; issuing USB bus reset...", flush=True)
            transport.reset_usb()
            transport.close()
            try:
                transport, session, ver_brom = _open_and_probe("version-brom", initial_delay_s=1.2, timeout_s=10.0)
            except FastbootTransportError as exc:
                raise FastbootError(
                    "Target USB gadget is unresponsive after USB reset. Power-cycle Jupiter 2 into clean FDL mode "
                    "(unplug PWR USB-C, hold middle FDL button, plug PWR USB-C back in, release FDL) and re-run."
                ) from exc

        # Stage 1: BootROM -> stage FSBL.bin -> continue
        if ver_brom:
            print(f"[RVDK:JUPITER2-FASTBOOT] BootROM detected (version-brom={ver_brom}); staging FSBL.bin into RAM...", flush=True)
            session.stage_file(fsbl_bin)
            session.command("continue", timeout_ms=5000)
            transport.close()

            transport, session, fsbl_ver = _open_and_probe("version", initial_delay_s=2.0, timeout_s=25.0)
            print(f"[RVDK:JUPITER2-FASTBOOT] Reconnected in FSBL stage: {transport.label} (version={fsbl_ver or 'unknown'})", flush=True)

        # Stage 2: FSBL (has no mtd-size/blk-size yet) -> optional super-speed -> stage u-boot.itb -> continue
        mtd_probe = session.getvar("mtd-size", timeout_ms=4000)
        blk_probe = session.getvar("blk-size", timeout_ms=4000)
        if not mtd_probe and not blk_probe:
            print("[RVDK:JUPITER2-FASTBOOT] FSBL stage active (storage not initialized yet); preparing RAM u-boot.itb...", flush=True)
            try:
                session.command("oem speed:super-speed", timeout_ms=2500)
            except FastbootError as exc:
                print(f"[WARN] Optional 'oem speed:super-speed' note: {exc}", flush=True)

            time.sleep(0.8)
            reopen_fsbl = False
            try:
                _ = session.getvar("version", timeout_ms=2000)
            except FastbootTransportError:
                reopen_fsbl = True
            if reopen_fsbl:
                transport.close()
                transport, session, _ = _open_and_probe("version", initial_delay_s=0.8, timeout_s=20.0)
                print(f"[RVDK:JUPITER2-FASTBOOT] Reconnected after speed switch: {transport.label}", flush=True)

            print("[RVDK:JUPITER2-FASTBOOT] Staging temporary RAM u-boot.itb fastboot server...", flush=True)
            session.stage_file(uboot_itb)
            session.command("continue", timeout_ms=5000)
            transport.close()

            print("[RVDK:JUPITER2-FASTBOOT] Waiting for RAM U-Boot USB re-enumeration (click Allow if macOS prompts)...", flush=True)
            transport, session, uboot_ver = _open_and_probe("version", initial_delay_s=2.5, timeout_s=45.0)
            print(f"[RVDK:JUPITER2-FASTBOOT] Connected to RAM U-Boot fastboot server: {transport.label} (version={uboot_ver or 'unknown'})", flush=True)
        else:
            print(
                f"[RVDK:JUPITER2-FASTBOOT] Target already in RAM U-Boot fastboot server "
                f"(mtd-size={mtd_probe or 'none'}, blk-size={blk_probe or 'none'}); proceeding directly.",
                flush=True,
            )

        ec_bin = stage_dir / "ec.bin"
        if not skip_ec and ec_bin.is_file():
            print("[RVDK:JUPITER2-FASTBOOT] Staging optional EC firmware (ec.bin)...", flush=True)
            try:
                session.stage_file(ec_bin)
                session.command("oem ec:flash", timeout_ms=180000)
            except FastbootError as exc:
                print(f"[WARN] Optional EC firmware update skipped/failed: {exc}", flush=True)

        max_dl = parse_max_download_size(session.getvar("max-download-size", timeout_ms=5000))
        print(f"[RVDK:JUPITER2-FASTBOOT] Target max-download-size: {max_dl // (1024 * 1024)} MiB", flush=True)

        if not blk_only:
            _flash_part_table(session, stage_dir, "mtd-size", "SPI NOR MTD", max_dl)
        else:
            print("[SKIP] Skipping SPI NOR MTD flash (--blk-only)", flush=True)

        if not nor_only:
            _flash_part_table(session, stage_dir, "blk-size", "UFS/Block GPT", max_dl)
        else:
            print("[SKIP] Skipping UFS/Block GPT flash (--nor-only)", flush=True)

        print("[RVDK:JUPITER2-FASTBOOT] Rebooting Milk-V Jupiter 2...", flush=True)
        try:
            session.command("reboot", timeout_ms=5000)
        except FastbootError as exc:
            print(f"[WARN] Reboot command note: {exc}", flush=True)
    finally:
        transport.close()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Persistent libusb fastboot flasher for Milk-V Jupiter 2 (SpacemiT K3)")
    sub = parser.add_subparsers(dest="cmd", required=True)
    sub.add_parser("detect", help="Detect fastboot-class USB devices without bulk I/O")

    p_flash = sub.add_parser("flash", help="Execute full K3 BootROM -> FSBL -> U-Boot -> MTD/GPT flash")
    p_flash.add_argument("--stage-dir", required=True, type=Path)
    p_flash.add_argument("--nor-only", action="store_true")
    p_flash.add_argument("--blk-only", action="store_true")
    p_flash.add_argument("--skip-ec", action="store_true")

    args = parser.parse_args(argv)
    try:
        if args.cmd == "detect":
            devs = detect_fastboot_devices()
            if not devs:
                return 1
            for dev in devs:
                print(dev.label)
            return 0
        if args.cmd == "flash":
            run_flash(
                args.stage_dir,
                nor_only=bool(args.nor_only),
                blk_only=bool(args.blk_only),
                skip_ec=bool(args.skip_ec),
            )
            return 0
    except FastbootError as exc:
        print(f"[RVDK:FATAL] {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
