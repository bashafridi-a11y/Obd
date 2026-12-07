"""Python port of OBDKit's PID formula language (Sources/OBDKit/PIDParser/Formula.swift).

Kept deliberately identical in grammar and semantics so formulas found with the
analyzer behave the same way inside the iOS app.

    A..Z      data bytes 0..25 (after SID + echoed identifier)
    [n]       data byte n
    {id}      another signal's value (derived signals)
    + - * / % & | ^(xor) << >> ~ ( )
    u8 u16 s16 u16le s16le u24 u32 s32   take a byte INDEX
    s8 s16v bit bits min max abs pow round floor ceil sqrt   take VALUES
"""
from __future__ import annotations

import math
import re
from dataclasses import dataclass
from typing import Callable, Dict, List, Optional, Sequence


class FormulaError(Exception):
    pass


_TOKEN = re.compile(
    r"\s*(?:(?P<hex>0[xX][0-9A-Fa-f]+)|(?P<num>\d+\.?\d*|\.\d+)|(?P<ident>[A-Za-z_][A-Za-z0-9_]*)"
    r"|(?P<named>\{[^}]*\})|(?P<op><<|>>|[-+*/%&|^~()\[\],]))"
)

_FUNCS = {
    "u8": (1, 1), "u16": (1, 1), "s16": (1, 1), "u16le": (1, 1), "s16le": (1, 1),
    "u24": (1, 1), "u32": (1, 1), "s32": (1, 1),
    "s8": (1, 1), "s16v": (1, 1), "bit": (2, 2), "bits": (3, 3),
    "min": (1, 16), "max": (1, 16), "abs": (1, 1), "pow": (2, 2),
    "round": (1, 2), "floor": (1, 1), "ceil": (1, 1), "sqrt": (1, 1),
}
_LEVELS = [{"|"}, {"^"}, {"&"}, {"<<", ">>"}, {"+", "-"}, {"*", "/", "%"}]


def _tokenize(src: str):
    pos, out = 0, []
    src = src.rstrip()
    while pos < len(src):
        m = _TOKEN.match(src, pos)
        if not m or m.end() == pos:
            raise FormulaError(f"unexpected character {src[pos]!r}")
        pos = m.end()
        kind = m.lastgroup
        text = m.group(kind)
        if kind == "hex":
            out.append(("num", float(int(text, 16))))
        elif kind == "num":
            out.append(("num", float(text)))
        elif kind == "named":
            out.append(("named", text[1:-1].strip()))
        else:
            out.append((kind, text))
    return out


Node = Callable[[Sequence[int], Dict[str, float]], float]


def _byte(data: Sequence[int], i: int) -> float:
    if i < 0 or i >= len(data):
        raise FormulaError(f"byte {i} out of range (reply has {len(data)})")
    return float(data[i])


def _signed(x: int, bits: int) -> float:
    return float(x - (1 << bits) if x & (1 << (bits - 1)) else x)


def _be(data, start, count) -> int:
    v = 0
    for k in range(count):
        v = (v << 8) | int(_byte(data, start + k))
    return v


class _Parser:
    def __init__(self, tokens):
        self.t, self.p = tokens, 0

    def peek(self):
        return self.t[self.p] if self.p < len(self.t) else (None, None)

    def take(self):
        if self.p >= len(self.t):
            raise FormulaError("unexpected end of formula")
        tok = self.t[self.p]
        self.p += 1
        return tok

    def expr(self, level=0) -> Node:
        if level == len(_LEVELS):
            return self.unary()
        lhs = self.expr(level + 1)
        while self.peek()[0] == "op" and self.peek()[1] in _LEVELS[level]:
            op = self.take()[1]
            rhs = self.expr(level + 1)
            lhs = _binary(op, lhs, rhs)
        return lhs

    def unary(self) -> Node:
        kind, text = self.peek()
        if kind == "op" and text in ("-", "+", "~"):
            self.take()
            inner = self.unary()
            if text == "-":
                return lambda d, n: -inner(d, n)
            if text == "~":
                return lambda d, n: float(~int(inner(d, n)))
            return inner
        return self.primary()

    def primary(self) -> Node:
        kind, text = self.take()
        if kind == "num":
            v = text
            return lambda d, n: v
        if kind == "named":
            name = text

            def named(d, n):
                if name not in n:
                    raise FormulaError(f"signal {{{name}}} has no value yet")
                return n[name]
            return named
        if kind == "op" and text == "(":
            e = self.expr()
            self._expect(")")
            return e
        if kind == "op" and text == "[":
            e = self.expr()
            self._expect("]")
            return lambda d, n: _byte(d, int(e(d, n)))
        if kind == "ident":
            if self.peek() == ("op", "("):
                self.take()
                args: List[Node] = []
                if self.peek() == ("op", ")"):
                    self.take()
                else:
                    while True:
                        args.append(self.expr())
                        k, t = self.take()
                        if (k, t) == ("op", ")"):
                            break
                        if (k, t) != ("op", ","):
                            raise FormulaError(f"unexpected {t}")
                fn = text.lower()
                if fn not in _FUNCS:
                    raise FormulaError(f"unknown function {text}()")
                lo, hi = _FUNCS[fn]
                if not lo <= len(args) <= hi:
                    raise FormulaError(f"wrong number of arguments for {text}()")
                return _call(fn, args)
            if len(text) == 1 and "A" <= text <= "Z":
                idx = ord(text) - 65
                return lambda d, n: _byte(d, idx)
            raise FormulaError(f"unexpected identifier '{text}'")
        raise FormulaError(f"unexpected {text}")

    def _expect(self, sym):
        k, t = self.take()
        if (k, t) != ("op", sym):
            raise FormulaError(f"expected {sym}, got {t}")


def _binary(op, l: Node, r: Node) -> Node:
    def f(d, n):
        a, b = l(d, n), r(d, n)
        if op == "+": return a + b
        if op == "-": return a - b
        if op == "*": return a * b
        if op in ("/", "%") and b == 0:
            raise FormulaError("division by zero")
        if op == "/": return a / b
        if op == "%": return math.fmod(a, b)
        ia, ib = int(a), int(b)
        if op == "&": return float(ia & ib)
        if op == "|": return float(ia | ib)
        if op == "^": return float(ia ^ ib)
        if op == "<<": return float(ia << ib)
        if op == ">>": return float(ia >> ib)
        raise FormulaError(op)
    return f


def _call(fn: str, args: List[Node]) -> Node:
    def f(d, n):
        v = [a(d, n) for a in args]
        i = int(v[0]) if v else 0
        if fn == "u8": return _byte(d, i)
        if fn == "u16": return float(_be(d, i, 2))
        if fn == "s16": return _signed(_be(d, i, 2), 16)
        if fn == "u16le": return _byte(d, i) + 256 * _byte(d, i + 1)
        if fn == "s16le": return _signed(int(_byte(d, i) + 256 * _byte(d, i + 1)), 16)
        if fn == "u24": return float(_be(d, i, 3))
        if fn == "u32": return float(_be(d, i, 4))
        if fn == "s32": return _signed(_be(d, i, 4), 32)
        if fn == "s8": return _signed(int(v[0]) & 0xFF, 8)
        if fn == "s16v": return _signed(int(v[0]) & 0xFFFF, 16)
        if fn == "bit": return float((int(v[0]) >> int(v[1])) & 1)
        if fn == "bits": return float((int(v[0]) >> int(v[1])) & ((1 << int(v[2])) - 1))
        if fn == "min": return min(v)
        if fn == "max": return max(v)
        if fn == "abs": return abs(v[0])
        if fn == "pow": return math.pow(v[0], v[1])
        if fn == "round":
            p = 10 ** (v[1] if len(v) > 1 else 0)
            # Swift's rounded() rounds half away from zero.
            x = v[0] * p
            return math.floor(abs(x) + 0.5) * (1 if x >= 0 else -1) / p
        if fn == "floor": return float(math.floor(v[0]))
        if fn == "ceil": return float(math.ceil(v[0]))
        if fn == "sqrt": return math.sqrt(v[0])
        raise FormulaError(fn)
    return f


@dataclass
class Formula:
    source: str

    def __post_init__(self):
        parser = _Parser(_tokenize(self.source))
        self._root = parser.expr()
        if parser.p != len(parser.t):
            raise FormulaError(f"unexpected {parser.t[parser.p][1]}")

    def evaluate(self, data: Sequence[int], named: Optional[Dict[str, float]] = None) -> float:
        v = self._root(data, named or {})
        if not math.isfinite(v):
            raise FormulaError("result is not finite")
        return v
