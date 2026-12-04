"""Register-level driver for the FPGA frame buffer, transmit engine and BER
tester, on top of a `bus` with one method:

    bus.run(ops) -> results

ops is a list of JSON-friendly lists, executed in order in one go:
    ["w", addr, value]                 write one 32-bit word
    ["wn", addr, [v0, v1, ...]]        write consecutive words
    ["r", addr, n]                     read n words            -> [v0, ...]
    ["wait", addr, mask, value, ms]    poll until (reg & mask) == value
                                                               -> [reg, 1 if met else 0]
    ["sleep", ms]
results holds one entry per "r" and "wait" op, in order.

Two buses exist: AgentBus (HTTP to pynq_agent/agent.py on the board) and the
cocotb one in sim/test_txrx.py, so the same checks run against the RTL
simulation and the hardware.
"""
import http.client
import json
import os
import socket
import time
import urllib.parse

# ---- frame buffer ------------------------------------------------------------
CTRL, STATUS, FRAME_LEN = 0x000, 0x004, 0x008
CAP_ENTRIES, CAP_STEPS, HW_CONFIG = 0x00C, 0x010, 0x014
FEATURES, SRC_ID = 0x018, 0x01C
TX_CTRL, TX_CFG, TX_LEN, TX_STATUS = 0x020, 0x024, 0x028, 0x02C
TX_DELAY, TX_STOP, TX_POST = 0x030, 0x034, 0x038
RX_CFG, RX_SPLIT, PINS = 0x040, 0x044, 0x048
BER = 0x100
IN_BUF, TX_BUF, OUT_BUF, TX_CAP = 0x400, 0x500, 0x800, 0x1000
UNMAPPED = 0xDEADBEEF

CTRL_TRIGGER, CTRL_SOFT_RESET, CTRL_NO_RST, CTRL_TX_START = 1, 2, 4, 8
ST_BUSY, ST_DONE, ST_ABORTED = 1, 2, 4
TXS_BUSY, TXS_DONE, TXS_ON, TXS_OVF, TXS_WDOG, TXS_STOP, TXS_CHAIN = 1, 2, 4, 8, 16, 32, 64
CAP_MAX = 4096


def tx_cfg(rate=0, rs=0, rand=0, bypass=0, first=1, stay=0, chain=0, pattern=0xFF, gap=0):
    return (rate & 7) | (int(bool(rs)) << 3) | (int(bool(rand)) << 4) | (int(bool(bypass)) << 5) \
        | (int(bool(first)) << 6) | (int(bool(stay)) << 7) | (int(bool(chain)) << 8) \
        | ((pattern & 0xFF) << 16) | ((gap & 0xFF) << 24)


def words_le(data):
    data = bytes(data)
    data += b"\0" * (-len(data) % 4)
    return [int.from_bytes(data[i:i + 4], "little") for i in range(0, len(data), 4)]


def bytes_le(words, n=None):
    out = b"".join(int(w).to_bytes(4, "little") for w in words)
    return out if n is None else out[:n]


def cap_entries(words, n):
    """Capture words -> n 4-bit entries."""
    return [(words[e // 8] >> (4 * (e % 8))) & 0xF for e in range(n)]


class Plan:
    """A batch of ops with handles to the results."""

    def __init__(self):
        self.ops = []
        self._n = 0
        self.results = None

    def w(self, addr, value):
        self.ops.append(["w", addr, int(value) & 0xFFFFFFFF])

    def wn(self, addr, values):
        self.ops.append(["wn", addr, [int(v) & 0xFFFFFFFF for v in values]])

    def r(self, addr, n=1):
        self.ops.append(["r", addr, n])
        self._n += 1
        return self._n - 1

    def wait(self, addr, mask, value, ms=2000):
        self.ops.append(["wait", addr, mask, value, ms])
        self._n += 1
        return self._n - 1

    def sleep(self, ms):
        self.ops.append(["sleep", ms])

    def run(self, bus):
        self.results = bus.run(self.ops)
        assert len(self.results) == self._n, (len(self.results), self._n)
        return self.results

    def __getitem__(self, handle):
        return self.results[handle]


class TimeoutFlag(Exception):
    pass


def _waited(res, what):
    if not res[1]:
        raise TimeoutFlag(f"timeout waiting for {what} (register = 0x{res[0]:08x})")
    return res[0]


class FrameBuf:
    def __init__(self, bus):
        self.bus = bus

    # ------------------------------------------------------------------ identity
    def identify(self):
        p = Plan()
        h = p.r(HW_CONFIG, 3)            # HW_CONFIG, FEATURES, SRC_ID
        b = p.r(BER + 0x04)
        p.run(self.bus)
        hw, feat, src = p[h]
        st = p[b][0]
        info = {"hw_config": hw, "valid": (hw >> 30) == 1,
                "k": hw & 0xF, "d": (hw >> 4) & 0xFF,
                "g0": (hw >> 12) & 0x1FF, "g1": (hw >> 21) & 0x1FF,
                "has_tx": feat != UNMAPPED and bool(feat & 1),
                "ber_lanes_status": (st >> 8) & 0xFF, "ber_k": (st >> 16) & 0xF}
        if info["has_tx"]:
            info.update({"features": feat, "dbg": bool(feat >> 1 & 1), "wm": (feat >> 4) & 0xF,
                         "lanes": (feat >> 8) & 0xFF, "ber_wm": (feat >> 16) & 0xF,
                         "ber_txpar": bool(feat >> 20 & 1), "variant": (feat >> 24) & 0xFF,
                         "src_id": src})
        return info

    # ------------------------------------------------------------------ resets
    def soft_reset(self):
        """rst_n to the chip, frame controller and transmit engine to idle
        (Mode 0, transmitter off). Registers keep their values."""
        p = Plan()
        p.w(CTRL, CTRL_SOFT_RESET)
        p.w(CTRL, 0)
        p.w(RX_CFG, 0)
        p.w(TX_DELAY, 0)
        p.w(TX_STOP, 0)
        p.run(self.bus)

    # ------------------------------------------------------------------ decode
    @staticmethod
    def plan_decode(p, frame, no_rst=False, ms=2000):
        """One Mode 1 frame (<= 256 bytes of packed symbols). Returns a handle
        pair for decode_result()."""
        assert 1 <= len(frame) <= 256
        p.w(FRAME_LEN, len(frame))
        p.wn(IN_BUF, words_le(frame))
        p.w(CTRL, CTRL_TRIGGER | (CTRL_NO_RST if no_rst else 0))
        hw = p.wait(STATUS, ST_BUSY | ST_DONE, ST_DONE, ms)
        ho = p.r(OUT_BUF, 64)
        return hw, ho

    @staticmethod
    def decode_result(p, handles):
        hw, ho = handles
        st = _waited(p[hw], "decode done")
        n = (st >> 8) & 0xFF
        return bytes_le(p[ho], n)

    def decode(self, frame, no_rst=False):
        p = Plan()
        h = self.plan_decode(p, frame, no_rst)
        p.run(self.bus)
        return self.decode_result(p, h)

    def decode_stream(self, data, first_no_rst=False):
        """A stream longer than one buffer: 256-byte pieces, the first with a
        rst_n pulse (unless first_no_rst), the rest carrying on."""
        p = Plan()
        hs = [self.plan_decode(p, data[i:i + 256], no_rst=(first_no_rst or i > 0))
              for i in range(0, len(data), 256)]
        p.run(self.bus)
        return b"".join(self.decode_result(p, h) for h in hs)

    # ------------------------------------------------------------------ transmit
    @staticmethod
    def plan_tx(p, data, cfg, delay=0, stop=0, n_cap=CAP_MAX, with_decode=None, ms=3000,
                rx_cfg=None):
        """One transmit run. with_decode: None, or (frame, no_rst): a decode of
        `frame` is triggered by the same CTRL write as the run (the run then
        starts `delay` clocks into it and cuts it short). With cfg's chain bit a
        decode of the frame in INPUT_BUF follows the run. Returns handles for
        tx_result()."""
        assert len(data) <= 256
        chain = bool(cfg >> 8 & 1)
        p.w(TX_CFG, cfg)
        p.w(TX_LEN, len(data))
        p.w(TX_DELAY, delay)
        p.w(TX_STOP, stop)
        if rx_cfg is not None:
            p.w(RX_CFG, rx_cfg)
        if data:
            p.wn(TX_BUF, words_le(data))
        if with_decode is not None:
            frame, no_rst = with_decode
            p.w(FRAME_LEN, len(frame))
            p.wn(IN_BUF, words_le(frame))
            p.w(CTRL, CTRL_TRIGGER | CTRL_TX_START | (CTRL_NO_RST if no_rst else 0))
        else:
            p.w(TX_CTRL, 1)
        h = {"tx": p.wait(TX_STATUS, TXS_BUSY | TXS_DONE, TXS_DONE, ms)}
        if chain or with_decode is not None:
            h["fc"] = p.wait(STATUS, ST_BUSY | ST_DONE, ST_DONE, ms)
            h["out"] = p.r(OUT_BUF, 64)
        h["regs"] = p.r(TX_STATUS, 4)        # TX_STATUS, TX_DELAY, TX_STOP, TX_POST
        h["split"] = p.r(RX_SPLIT)
        h["cap"] = p.r(TX_CAP, (min(n_cap, CAP_MAX) + 7) // 8) if n_cap else None
        return h

    @staticmethod
    def tx_result(p, h):
        _waited(p[h["tx"]], "transmit run done")
        st = p[h["regs"]][0]
        res = {"status": st, "nsym": (st >> 8) & 0x1FFF, "nbytes": (st >> 21) & 0x1FF,
               "tx_on": bool(st & TXS_ON), "ovf": bool(st & TXS_OVF), "wdog": bool(st & TXS_WDOG),
               "stopped": bool(st & TXS_STOP), "chained": bool(st & TXS_CHAIN),
               "post": [(p[h["regs"]][3] >> (8 * i)) & 0xFF for i in range(4)],
               "split": p[h["split"]][0] & 0x1FF}
        if h["cap"] is not None:
            words = p[h["cap"]]
            res["cap"] = cap_entries(words, min(res["nsym"], 8 * len(words)))
        if "fc" in h:
            fst = _waited(p[h["fc"]], "decode done")
            n = (fst >> 8) & 0xFF
            res["fc_status"] = fst
            res["out"] = bytes_le(p[h["out"]], n)
        return res

    def tx(self, data, cfg, **kw):
        p = Plan()
        h = self.plan_tx(p, data, cfg, **kw)
        p.run(self.bus)
        return self.tx_result(p, h)

    def tx_off(self):
        p = Plan()
        p.w(TX_CTRL, 2)
        p.run(self.bus)

    # ------------------------------------------------------------------ BER tester
    def ber_start(self, thresh, maxbits=0, maxerrs=0, seed=0x12345678):
        p = Plan()
        p.w(BER + 0x08, thresh)
        p.w(BER + 0x0C, maxbits & 0xFFFFFFFF)
        p.w(BER + 0x10, maxbits >> 32)
        p.w(BER + 0x14, maxerrs)
        p.w(BER + 0x18, seed)
        p.w(BER + 0x00, 1)
        p.run(self.bus)

    def ber_read(self, snapshot=False, stop=False):
        """Counters of the last snapshot (taken when a run finishes, or now
        with snapshot/stop)."""
        p = Plan()
        if stop:
            p.w(BER + 0x00, 2)
        elif snapshot:
            p.w(BER + 0x00, 4)
        h = p.r(BER + 0x04)
        hc = p.r(BER + 0x20, 10)
        p.run(self.bus)
        st, v = p[h][0], p[hc]
        u64 = lambda i: v[i] | (v[i + 1] << 32)
        return {"running": bool(st & 1), "finished": bool(st & 2),
                "lanes": (st >> 8) & 0xFF, "k": (st >> 16) & 0xF,
                "bits": u64(0), "errs": u64(2), "flips": u64(4), "chbits": u64(6), "cycles": u64(8)}


def local_address_for(host):
    """This machine's address on the same /24 as host, or None. Requests are
    sent from it, so they leave by the direct link to the board even when a VPN
    or another adapter claims the route (what `ping -S` does)."""
    try:
        want = socket.gethostbyname(host).rsplit(".", 1)[0]
        for addr in socket.gethostbyname_ex(socket.gethostname())[2]:
            if addr.rsplit(".", 1)[0] == want:
                return addr
    except OSError:
        pass
    return None


class AgentBus:
    """HTTP client for pynq_agent/agent.py. A request that fails in transport
    (no connection, connection lost) is sent again; register operations carry
    an id, and the agent answers a repeated id from its record instead of
    running the operations twice."""

    RETRY_WAITS = (0.3, 1.0, 3.0, 6.0, 10.0)

    def __init__(self, url, token="", owner=None, timeout=120, source="auto"):
        self.url, self.token, self.owner, self.timeout = url.rstrip("/"), token, owner, timeout
        u = urllib.parse.urlsplit(self.url)
        self.host, self.port = u.hostname, u.port or 80
        self.source = local_address_for(self.host) if source == "auto" else (source or None)
        self.calls = 0
        self.retries = 0
        self._nonce = f"{os.getpid()}-{int(time.time() * 1000)}"
        self._seq = 0

    def _once(self, method, path, body, headers, timeout):
        conn = http.client.HTTPConnection(self.host, self.port, timeout=5,
                                          source_address=(self.source, 0) if self.source else None)
        try:
            conn.connect()
            conn.sock.settimeout(timeout)
            conn.request(method, path, body=body, headers=headers)
            r = conn.getresponse()
            return r.status, r.read()
        finally:
            conn.close()

    def call(self, path, payload=None, timeout=None):
        body = None if payload is None else json.dumps(payload).encode()
        headers = {"Content-Type": "application/json", "X-Agent-Token": self.token}
        if self.owner:
            headers["X-Agent-Owner"] = self.owner
        method = "POST" if body is not None else "GET"
        for attempt in range(len(self.RETRY_WAITS) + 1):
            try:
                status, data = self._once(method, path, body, headers, timeout or self.timeout)
                break
            except (OSError, http.client.HTTPException) as e:
                if attempt == len(self.RETRY_WAITS):
                    raise RuntimeError(f"agent {path}: no answer after {attempt + 1} attempts: {e}") from None
                self.retries += 1
                time.sleep(self.RETRY_WAITS[attempt])
        if status != 200:
            try:
                msg = json.loads(data).get("error", f"HTTP {status}")
            except Exception:
                msg = f"HTTP {status}"
            raise RuntimeError(f"agent {path}: {msg}")
        return json.loads(data)

    def run(self, ops):
        self.calls += 1
        self._seq += 1
        return self.call("/regs", {"ops": ops, "id": f"{self._nonce}-{self._seq}"})["results"]
