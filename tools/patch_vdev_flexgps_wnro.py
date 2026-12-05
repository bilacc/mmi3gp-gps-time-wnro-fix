#!/usr/bin/env python3
"""
Standalone SH4 Binary Patcher & Emulator for Audi MMI 3G+ K0942 (HW 41) vdev-flexgps.

Fixes the November 23, 2025 GPS 1024-Week Number Rollover (WNRO) on u-blox ANTARIS 4
(ATR062x / U500.gpb FW 5.00, compiled Apr 12 2006 / GPS Week 1370) without modifying
the GPS receiver flash ROM or ifs-root NOR flash.

How it works:
  1. Redirects resmgr_msgwrite literal pool pointer @ 0x080586d0 (inside flexgps_read)
     from 0x0806af80 -> 0x0804b944.
  2. Places a 4-byte stub (rts; mov #0, r0) at 0x0804b940 (debug-only FlexGPS_Telegramm_Show)
     and a 372-byte SH4-LE wnro_hook at 0x0804b944..0x0804bab4.
  3. Intercepts Harman FlexGpsDrvBody.Daten UBX packets (Typ == 2) in RAM:
       r8 + 0..1 : uint16 timestamp/seq
       r8 + 2    : uint8  ubx_class (0x01 = NAV)
       r8 + 3    : uint8  ubx_id    (0x21 = TIMEUTC, 0x06 = SOL)
       r8 + 4..5 : uint16 ubx_len   (20 or 52)
       r8 + 6    : uint8  CK_A      (Fletcher-8 over r8[2..5] + r8[8..8+ubx_len-1])
       r8 + 7    : uint8  CK_B
       r8 + 8..  : uint8  payload[ubx_len]
     - On UBX-NAV-TIMEUTC (01 21, len=20) with valid flags != 0 and 2005 <= year < 2025:
       adds exact Gregorian +7168 days (+1024 weeks) and recomputes CK_A/CK_B.
     - On UBX-NAV-SOL (01 06, len=52) with 1300 <= week < 2348:
       adds +1024 weeks and recomputes CK_A/CK_B.
  4. Tags startup version string "V8.23" -> "V8.2X" for sloginfo verification.
  5. Exhaustively emulates the assembled SH4 machine code across all 7,305 dates
     (2005-01-01 .. 2024-12-31) plus guard & NAV-SOL tests before writing output.

Usage:
  python patch_vdev_flexgps_wnro.py --self-test
  python patch_vdev_flexgps_wnro.py <stock_vdev-flexgps> <output_vdev-flexgps_wnro>
"""

import datetime
import struct
import sys


class SH4Asm:
    def __init__(self, base_va: int):
        self.base_va = base_va
        self.items = []

    def label(self, name): self.items.append(("label", name))
    def align(self, n): self.items.append(("align", n))
    def raw(self, b: bytes): self.items.append(("raw", b))
    def word16(self, val): self.items.append(("raw", struct.pack("<H", val & 0xFFFF)))
    def word32(self, val): self.items.append(("raw", struct.pack("<I", val & 0xFFFFFFFF)))
    def emit(self, fn): self.items.append(("insn", fn))

    def nop(self): self.word16(0x0009)
    def rts(self): self.word16(0x000B)
    def mov_r(self, rm, rn): self.word16(0x6003 | (rn << 8) | (rm << 4))
    def mov_imm(self, imm, rn):
        assert -128 <= imm <= 127
        self.word16(0xE000 | (rn << 8) | (imm & 0xFF))
    def add_imm(self, imm, rn):
        assert -128 <= imm <= 127
        self.word16(0x7000 | (rn << 8) | (imm & 0xFF))
    def add_r(self, rm, rn): self.word16(0x300C | (rn << 8) | (rm << 4))
    def sub_r(self, rm, rn): self.word16(0x3008 | (rn << 8) | (rm << 4))
    def or_r(self, rm, rn): self.word16(0x200B | (rn << 8) | (rm << 4))
    def tst_r(self, rm, rn): self.word16(0x2008 | (rn << 8) | (rm << 4))
    def tst_imm_r0(self, imm): self.word16(0xC800 | (imm & 0xFF))
    def cmp_eq_imm(self, imm):
        assert -128 <= imm <= 127
        self.word16(0x8800 | (imm & 0xFF))
    def cmp_gt(self, rm, rn): self.word16(0x3007 | (rn << 8) | (rm << 4))
    def cmp_hs(self, rm, rn): self.word16(0x3002 | (rn << 8) | (rm << 4))
    def cmp_pl(self, rn): self.word16(0x4015 | (rn << 8))
    def extu_b(self, rm, rn): self.word16(0x600C | (rn << 8) | (rm << 4))
    def extu_w(self, rm, rn): self.word16(0x600D | (rn << 8) | (rm << 4))
    def shll8(self, rn): self.word16(0x4018 | (rn << 8))
    def shlr8(self, rn): self.word16(0x4019 | (rn << 8))
    def push(self, rm): self.word16(0x2F06 | (rm << 4))
    def pop(self, rn): self.word16(0x60F6 | (rn << 8))
    def movb_ld(self, rm, rn): self.word16(0x6000 | (rn << 8) | (rm << 4))
    def movb_ld_post(self, rm, rn): self.word16(0x6004 | (rn << 8) | (rm << 4))
    def movb_ld_disp(self, disp, rm):
        assert 0 <= disp <= 15
        self.word16(0x8400 | (rm << 4) | disp)
    def movb_st_disp(self, disp, rn):
        assert 0 <= disp <= 15
        self.word16(0x8000 | (rn << 4) | disp)
    def movb_ld_r0(self, rm, rn): self.word16(0x000C | (rn << 8) | (rm << 4))
    def movw_ld_disp(self, disp, rm):
        assert 0 <= disp <= 30 and disp % 2 == 0
        self.word16(0x8500 | (rm << 4) | (disp // 2))
    def jmp(self, rn): self.word16(0x402B | (rn << 8))

    def bt(self, lbl):
        def f(pc, labels):
            d = (labels[lbl] - (pc + 4)) // 2
            assert -128 <= d <= 127, f"bt {lbl} out of range: {d}"
            return struct.pack("<H", 0x8900 | (d & 0xFF))
        self.emit(f)

    def bf(self, lbl):
        def f(pc, labels):
            d = (labels[lbl] - (pc + 4)) // 2
            assert -128 <= d <= 127, f"bf {lbl} out of range: {d}"
            return struct.pack("<H", 0x8B00 | (d & 0xFF))
        self.emit(f)

    def bra(self, lbl):
        def f(pc, labels):
            d = (labels[lbl] - (pc + 4)) // 2
            assert -2048 <= d <= 2047, f"bra {lbl} out of range: {d}"
            return struct.pack("<H", 0xA000 | (d & 0xFFF))
        self.emit(f)

    def movw_pc(self, lbl, rn):
        def f(pc, labels):
            tgt = labels[lbl]
            assert tgt % 2 == 0 and tgt >= pc + 4
            d = (tgt - (pc + 4)) // 2
            assert 0 <= d <= 255
            return struct.pack("<H", 0x9000 | (rn << 8) | d)
        self.emit(f)

    def movl_pc(self, lbl, rn):
        def f(pc, labels):
            tgt = labels[lbl]
            base = (pc + 4) & ~3
            assert tgt % 4 == 0 and tgt >= base
            d = (tgt - base) // 4
            assert 0 <= d <= 255
            return struct.pack("<H", 0xD000 | (rn << 8) | d)
        self.emit(f)

    def mova(self, lbl):
        def f(pc, labels):
            tgt = labels[lbl]
            base = (pc + 4) & ~3
            assert tgt % 4 == 0 and tgt >= base
            d = (tgt - base) // 4
            assert 0 <= d <= 255
            return struct.pack("<H", 0xC700 | d)
        self.emit(f)

    def assemble(self):
        labels = {}
        pc = self.base_va
        for kind, arg in self.items:
            if kind == "label":
                labels[arg] = pc
            elif kind == "align":
                rem = pc % arg
                if rem:
                    pc += arg - rem
            elif kind == "raw":
                pc += len(arg)
            elif kind == "insn":
                pc += 2
        out = bytearray()
        pc = self.base_va
        for kind, arg in self.items:
            if kind == "label":
                continue
            elif kind == "align":
                rem = pc % arg
                if rem:
                    pad = arg - rem
                    out.extend(b"\x09\x00" * (pad // 2) if pad % 2 == 0 else b"\x00" * pad)
                    pc += pad
            elif kind == "raw":
                out.extend(arg)
                pc += len(arg)
            elif kind == "insn":
                b = arg(pc, labels)
                out.extend(b)
                pc += len(b)
        return bytes(out), labels


def build_hook_blob():
    a = SH4Asm(0x0804B940)
    a.rts()
    a.mov_imm(0, 0)

    a.label("wnro_hook")
    a.push(8); a.push(9); a.push(10); a.push(11); a.push(12); a.push(13)

    a.tst_r(5, 5); a.bt("done_mid")
    a.mov_imm(44, 0); a.cmp_hs(0, 6); a.bf("done_mid")
    a.movw_ld_disp(4, 5); a.extu_w(0, 0); a.cmp_eq_imm(2); a.bf("done_mid")

    a.mov_r(5, 8); a.add_imm(16, 8)
    a.movb_ld_disp(2, 8); a.cmp_eq_imm(0x01); a.bf("done_mid")

    a.mov_r(8, 9); a.add_imm(8, 9)

    a.movb_ld_disp(5, 8); a.extu_b(0, 10); a.shll8(10)
    a.movb_ld_disp(4, 8); a.extu_b(0, 0); a.or_r(0, 10)

    a.movb_ld_disp(3, 8)
    a.cmp_eq_imm(0x21); a.bt("handle_timeutc")
    a.cmp_eq_imm(0x06); a.bt("handle_navsol")
    a.label("done_mid")
    a.bra("done"); a.nop()

    a.label("handle_navsol")
    a.mov_r(10, 0); a.cmp_eq_imm(52); a.bf("done_mid")
    a.mov_imm(76, 0); a.cmp_hs(0, 6); a.bf("done_mid")
    a.movb_ld_disp(9, 9); a.extu_b(0, 11); a.shll8(11)
    a.movb_ld_disp(8, 9); a.extu_b(0, 0); a.or_r(0, 11)
    a.movw_pc("c_1300", 1); a.cmp_hs(1, 11); a.bf("done_mid")
    a.movw_pc("c_2348", 1); a.cmp_hs(1, 11); a.bt("done_mid")
    a.movw_pc("c_1024", 1); a.add_r(1, 11)
    a.mov_r(11, 0); a.movb_st_disp(8, 9); a.shlr8(0); a.movb_st_disp(9, 9)
    a.bra("recalc_ck"); a.nop()

    a.label("handle_timeutc")
    a.mov_r(10, 0); a.cmp_eq_imm(20); a.bf("done")
    a.mov_r(9, 1); a.add_imm(19, 1); a.movb_ld(1, 0); a.tst_imm_r0(0x07); a.bt("done")
    a.movb_ld_disp(13, 9); a.extu_b(0, 11); a.shll8(11)
    a.movb_ld_disp(12, 9); a.extu_b(0, 0); a.or_r(0, 11)
    a.movw_pc("c_2005", 1); a.cmp_hs(1, 11); a.bf("done")
    a.movw_pc("c_2025", 1); a.cmp_hs(1, 11); a.bt("done")
    a.movb_ld_disp(14, 9); a.extu_b(0, 12)
    a.movb_ld_disp(15, 9); a.extu_b(0, 2)
    a.cmp_pl(12); a.bf("done")
    a.mov_imm(12, 0); a.cmp_gt(0, 12); a.bt("done")
    a.cmp_pl(2); a.bf("done")
    a.mov_imm(31, 0); a.cmp_gt(0, 2); a.bt("done")

    a.movw_pc("c_7168", 13)
    a.mova("month_lut"); a.mov_r(0, 1)

    a.label("day_loop")
    a.mov_r(12, 0); a.add_imm(-1, 0); a.movb_ld_r0(1, 3)
    a.mov_r(12, 0); a.cmp_eq_imm(2); a.bf("no_leap")
    a.mov_r(11, 0); a.tst_imm_r0(3); a.bf("no_leap")
    a.add_imm(1, 3)
    a.label("no_leap")
    a.sub_r(2, 3); a.add_imm(1, 3)
    a.cmp_hs(3, 13); a.bf("day_done")
    a.sub_r(3, 13)
    a.mov_imm(1, 2)
    a.add_imm(1, 12)
    a.mov_r(12, 0); a.cmp_eq_imm(13); a.bf("day_loop")
    a.mov_imm(1, 12); a.add_imm(1, 11)
    a.bra("day_loop"); a.nop()

    a.label("day_done")
    a.add_r(13, 2)
    a.mov_r(11, 0); a.movb_st_disp(12, 9); a.shlr8(0); a.movb_st_disp(13, 9)
    a.mov_r(12, 0); a.movb_st_disp(14, 9)
    a.mov_r(2, 0); a.movb_st_disp(15, 9)

    a.label("recalc_ck")
    a.mov_r(8, 1); a.add_imm(2, 1)
    a.mov_imm(4, 2); a.mov_imm(0, 3); a.mov_imm(0, 11)
    a.label("ck_hdr_loop")
    a.movb_ld_post(1, 0); a.extu_b(0, 0)
    a.add_r(0, 3); a.extu_b(3, 3)
    a.add_r(3, 11); a.extu_b(11, 11)
    a.add_imm(-1, 2); a.cmp_pl(2); a.bt("ck_hdr_loop")
    a.mov_r(9, 1); a.mov_r(10, 2)
    a.label("ck_pay_loop")
    a.movb_ld_post(1, 0); a.extu_b(0, 0)
    a.add_r(0, 3); a.extu_b(3, 3)
    a.add_r(3, 11); a.extu_b(11, 11)
    a.add_imm(-1, 2); a.cmp_pl(2); a.bt("ck_pay_loop")
    a.mov_r(3, 0); a.movb_st_disp(6, 8)
    a.mov_r(11, 0); a.movb_st_disp(7, 8)

    a.label("done")
    a.pop(13); a.pop(12); a.pop(11); a.pop(10); a.pop(9); a.pop(8)
    a.movl_pc("c_resmgr_msgwrite", 0)
    a.jmp(0); a.nop()

    a.align(4)
    a.label("c_resmgr_msgwrite"); a.word32(0x0806AF80)
    a.label("month_lut"); a.raw(bytes([31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]))
    a.label("c_1300"); a.word16(1300)
    a.label("c_2348"); a.word16(2348)
    a.label("c_1024"); a.word16(1024)
    a.label("c_2005"); a.word16(2005)
    a.label("c_2025"); a.word16(2025)
    a.label("c_7168"); a.word16(7168)

    blob, labels = a.assemble()
    assert len(blob) <= 384 and labels["wnro_hook"] == 0x0804B944
    return blob


def emu_sh4(code_va, code_bytes, mem_buf_va, mem_buf: bytearray, r4, r5, r6, r7):
    stack_base = 0x70000000
    stack = bytearray(4096)
    regs = [0] * 16
    regs[4], regs[5], regs[6], regs[7] = r4, r5, r6, r7
    regs[8:14] = [0x8888, 0x9999, 0xAAAA, 0xBBBB, 0xCCCC, 0xDDDD]
    regs[15] = stack_base + 2048
    T = 0
    pc = code_va

    def rd8(addr):
        if code_va <= addr < code_va + len(code_bytes):
            return code_bytes[addr - code_va]
        if mem_buf_va <= addr < mem_buf_va + len(mem_buf):
            return mem_buf[addr - mem_buf_va]
        if stack_base <= addr < stack_base + len(stack):
            return stack[addr - stack_base]
        raise RuntimeError(f"Unmapped rd8 0x{addr:08x}")

    def wr8(addr, v):
        if mem_buf_va <= addr < mem_buf_va + len(mem_buf):
            mem_buf[addr - mem_buf_va] = v & 0xFF; return
        if stack_base <= addr < stack_base + len(stack):
            stack[addr - stack_base] = v & 0xFF; return
        raise RuntimeError(f"Unmapped wr8 0x{addr:08x}")

    def rd16(addr):
        assert addr % 2 == 0
        return rd8(addr) | (rd8(addr + 1) << 8)

    def rd32(addr):
        assert addr % 4 == 0
        return rd8(addr) | (rd8(addr + 1) << 8) | (rd8(addr + 2) << 16) | (rd8(addr + 3) << 24)

    def wr32(addr, v):
        assert addr % 4 == 0
        for k in range(4):
            wr8(addr + k, (v >> (8 * k)) & 0xFF)

    s8 = lambda v: v - 256 if v >= 128 else v
    s16 = lambda v: v - 65536 if v >= 32768 else v
    s32 = lambda v: v - (1 << 32) if v >= (1 << 31) else v

    def exec_one(cur_pc, w):
        nonlocal T
        op, n, m, d4, d8 = (w >> 12) & 0xF, (w >> 8) & 0xF, (w >> 4) & 0xF, w & 0xF, w & 0xFF
        if w == 0x0009: return cur_pc + 2, None
        if op == 0xE: regs[n] = s8(d8) & 0xFFFFFFFF; return cur_pc + 2, None
        if op == 0x7: regs[n] = (regs[n] + s8(d8)) & 0xFFFFFFFF; return cur_pc + 2, None
        if op == 0x6:
            sub = w & 0xF
            if sub == 3: regs[n] = regs[m]
            elif sub == 0xC: regs[n] = regs[m] & 0xFF
            elif sub == 0xD: regs[n] = regs[m] & 0xFFFF
            elif sub == 0: regs[n] = s8(rd8(regs[m])) & 0xFFFFFFFF
            elif sub == 4: regs[n] = s8(rd8(regs[m])) & 0xFFFFFFFF; regs[m] = (regs[m] + 1) & 0xFFFFFFFF
            elif sub == 6: regs[n] = rd32(regs[m]); regs[m] = (regs[m] + 4) & 0xFFFFFFFF
            else: raise NotImplementedError(hex(w))
            return cur_pc + 2, None
        if op == 0x2:
            sub = w & 0xF
            if sub == 6: regs[n] = (regs[n] - 4) & 0xFFFFFFFF; wr32(regs[n], regs[m])
            elif sub == 8: T = 1 if (regs[n] & regs[m]) == 0 else 0
            elif sub == 0xB: regs[n] = (regs[n] | regs[m]) & 0xFFFFFFFF
            else: raise NotImplementedError(hex(w))
            return cur_pc + 2, None
        if op == 0x3:
            sub = w & 0xF
            if sub == 0xC: regs[n] = (regs[n] + regs[m]) & 0xFFFFFFFF
            elif sub == 8: regs[n] = (regs[n] - regs[m]) & 0xFFFFFFFF
            elif sub == 2: T = 1 if (regs[n] & 0xFFFFFFFF) >= (regs[m] & 0xFFFFFFFF) else 0
            elif sub == 7: T = 1 if s32(regs[n]) > s32(regs[m]) else 0
            else: raise NotImplementedError(hex(w))
            return cur_pc + 2, None
        if op == 0x4:
            sub = w & 0xFF
            if sub == 0x15: T = 1 if s32(regs[n]) > 0 else 0; return cur_pc + 2, None
            if sub == 0x18: regs[n] = (regs[n] << 8) & 0xFFFFFFFF; return cur_pc + 2, None
            if sub == 0x19: regs[n] = (regs[n] >> 8) & 0xFFFFFFFF; return cur_pc + 2, None
            if sub == 0x2B: return regs[n], ("delay", cur_pc + 2)
            raise NotImplementedError(hex(w))
        if op == 0x0 and (w & 0xF) == 0xC:
            regs[n] = s8(rd8((regs[0] + regs[m]) & 0xFFFFFFFF)) & 0xFFFFFFFF
            return cur_pc + 2, None
        if op == 0x8:
            sub = (w >> 8) & 0xF
            if sub == 0x4: regs[0] = s8(rd8((regs[m] + d4) & 0xFFFFFFFF)) & 0xFFFFFFFF; return cur_pc + 2, None
            if sub == 0x0: wr8((regs[m] + d4) & 0xFFFFFFFF, regs[0]); return cur_pc + 2, None
            if sub == 0x5: regs[0] = s16(rd16((regs[m] + d4 * 2) & 0xFFFFFFFF)) & 0xFFFFFFFF; return cur_pc + 2, None
            if sub == 0x8: T = 1 if regs[0] == (s8(d8) & 0xFFFFFFFF) else 0; return cur_pc + 2, None
            if sub == 0x9: return (cur_pc + 4 + s8(d8) * 2) if T else (cur_pc + 2), None
            if sub == 0xB: return (cur_pc + 4 + s8(d8) * 2) if not T else (cur_pc + 2), None
            raise NotImplementedError(hex(w))
        if op == 0xA:
            disp = w & 0xFFF
            if disp >= 2048: disp -= 4096
            return cur_pc + 4 + disp * 2, ("delay", cur_pc + 2)
        if op == 0xC:
            sub = (w >> 8) & 0xF
            if sub == 0x7: regs[0] = ((cur_pc + 4) & ~3) + d8 * 4; return cur_pc + 2, None
            if sub == 0x8: T = 1 if (regs[0] & d8) == 0 else 0; return cur_pc + 2, None
            raise NotImplementedError(hex(w))
        if op == 0x9:
            regs[n] = s16(rd16(cur_pc + 4 + d8 * 2)) & 0xFFFFFFFF; return cur_pc + 2, None
        if op == 0xD:
            regs[n] = rd32(((cur_pc + 4) & ~3) + d8 * 4); return cur_pc + 2, None
        raise NotImplementedError(hex(w))

    for _ in range(50000):
        if pc == 0x0806AF80:
            break
        next_pc, delay = exec_one(pc, rd16(pc))
        if delay:
            _, d2 = exec_one(delay[1], rd16(delay[1]))
            assert d2 is None
        pc = next_pc
    assert pc == 0x0806AF80
    assert (regs[4], regs[5], regs[6], regs[7]) == (r4, r5, r6, r7)
    assert regs[8:14] == [0x8888, 0x9999, 0xAAAA, 0xBBBB, 0xCCCC, 0xDDDD]
    assert regs[15] == stack_base + 2048


def ubx_ck(data: bytes) -> bytes:
    a_ck = b_ck = 0
    for b in data:
        a_ck = (a_ck + b) & 0xFF
        b_ck = (b_ck + a_ck) & 0xFF
    return bytes([a_ck, b_ck])


def verify_ndr_checksum(pkt: bytes) -> bool:
    r8 = pkt[16:]
    ubx_len = struct.unpack_from("<H", r8, 4)[0]
    return bytes(r8[6:8]) == ubx_ck(r8[2:6] + r8[8:8 + ubx_len])


def posix_cksum(data: bytes):
    tbl = []
    for i in range(256):
        c = i << 24
        for _ in range(8):
            c = (((c << 1) ^ 0x04C11DB7) if (c & 0x80000000) else (c << 1)) & 0xFFFFFFFF
        tbl.append(c)
    crc = 0
    for b in data:
        crc = ((crc << 8) ^ tbl[((crc >> 24) ^ b) & 0xFF]) & 0xFFFFFFFF
    n = len(data)
    while n > 0:
        crc = ((crc << 8) ^ tbl[((crc >> 24) ^ (n & 0xFF)) & 0xFF]) & 0xFFFFFFFF
        n >>= 8
    return (~crc) & 0xFFFFFFFF, len(data)


def self_test(blob: bytes):
    def mk_timeutc(y, m, d, valid=7, typ=2):
        pay = bytearray(20)
        struct.pack_into("<H", pay, 12, y)
        pay[14], pay[15], pay[19] = m, d, valid
        hdr4 = bytes([0x01, 0x21, 20, 0])
        h = b"\x34\x12" + hdr4 + ubx_ck(hdr4 + bytes(pay)) + bytes(pay)
        return bytearray(struct.pack("<IHHII", len(h), typ, 0, 0, 999) + h)

    def mk_navsol(wk, typ=2):
        pay = bytearray(52)
        struct.pack_into("<H", pay, 8, wk & 0xFFFF)
        hdr4 = bytes([0x01, 0x06, 52, 0])
        h = b"\x78\x56" + hdr4 + ubx_ck(hdr4 + bytes(pay)) + bytes(pay)
        return bytearray(struct.pack("<IHHII", len(h), typ, 0, 0, 999) + h)

    d, end = datetime.date(2005, 1, 1), datetime.date(2024, 12, 31)
    n = 0
    while d <= end:
        pkt = mk_timeutc(d.year, d.month, d.day)
        emu_sh4(0x0804B944, blob[4:], 0x20000000, pkt, 1, 0x20000000, len(pkt), 0)
        exp = d + datetime.timedelta(weeks=1024)
        got = (struct.unpack_from("<H", pkt, 36)[0], pkt[38], pkt[39])
        assert got == (exp.year, exp.month, exp.day) and verify_ndr_checksum(pkt)
        d += datetime.timedelta(days=1)
        n += 1
    for wk in (1299, 1300, 1370, 1424, 2347, 2348, 2448):
        pkt = mk_navsol(wk)
        emu_sh4(0x0804B944, blob[4:], 0x20000000, pkt, 1, 0x20000000, len(pkt), 0)
        got = struct.unpack_from("<H", pkt, 32)[0]
        assert got == (wk + 1024 if 1300 <= wk < 2348 else wk) and verify_ndr_checksum(pkt)
    print(f"[PASS] SH4 emulation verified all {n} dates (2005..2024) + UBX-NAV-SOL + ndr checksums.")


def main():
    blob = build_hook_blob()
    if len(sys.argv) == 2 and sys.argv[1] == "--self-test":
        self_test(blob)
        return
    if len(sys.argv) != 3:
        print("Usage:")
        print("  python patch_vdev_flexgps_wnro.py --self-test")
        print("  python patch_vdev_flexgps_wnro.py <stock_vdev-flexgps> <out_vdev-flexgps_wnro>")
        sys.exit(1)

    self_test(blob)
    data = bytearray(open(sys.argv[1], "rb").read())
    assert len(data) == 344064, f"Unexpected vdev-flexgps size: {len(data)}"
    assert struct.unpack_from("<I", data, 0x186D0)[0] == 0x0806AF80
    assert data[0x0B940:0x0B944] == b"\x86\x2f\x48\x24"
    assert data[0x48FA4:0x48FAA] == b"V8.23\x00"

    data[0x0B940:0x0B940 + len(blob)] = blob
    rem = 384 - len(blob)
    data[0x0B940 + len(blob):0x0B940 + 384] = b"\x09\x00" * (rem // 2)
    struct.pack_into("<I", data, 0x186D0, 0x0804B944)
    data[0x48FA4:0x48FAA] = b"V8.2X\x00"

    with open(sys.argv[2], "wb") as f:
        f.write(data)
    ck, sz = posix_cksum(bytes(data))
    print(f"[PASS] Wrote {sys.argv[2]} (POSIX cksum = {ck} {sz})")


if __name__ == "__main__":
    main()
