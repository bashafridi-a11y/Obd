import Foundation

/// Compiled PID formula.
///
/// Grammar (C-like precedence, lowest first):
///
///     expr    := xor ( '|' xor )*
///     xor     := and ( '^' and )*          // '^' is XOR, use pow() for powers
///     and     := shift ( '&' shift )*
///     shift   := sum ( ('<<' | '>>') sum )*
///     sum     := product ( ('+' | '-') product )*
///     product := unary ( ('*' | '/' | '%') unary )*
///     unary   := ('-' | '+' | '~') unary | primary
///     primary := number | 0xHEX | A..Z | '[' n ']' | '{' signal_id '}'
///              | name '(' args ')' | '(' expr ')'
///
/// Byte variables: `A`..`Z` = data bytes 0...25 (after SID + echo), `[n]` = byte n.
/// Functions taking a byte *index*: u8 u16 s16 u16le s16le u24 u32 s32.
/// Functions taking a *value*: s8(x) s16v(x) bit(x,n) bits(x,lo,count) min max abs
/// pow round floor ceil sqrt.
///
/// Examples: `(A*256+B)/4`, `u16(0)/4`, `s16(10)/10`, `A-40`, `bit(C,3)`, `{hv_voltage}*{hv_current}/1000`.
public struct Formula: Sendable, Hashable, CustomStringConvertible {
    public let source: String
    let root: Node

    public var description: String { source }

    public init(_ source: String) throws {
        self.source = source
        var parser = Parser(tokens: try Lexer.tokenize(source))
        self.root = try parser.parseExpression()
        guard parser.atEnd else { throw FormulaError.unexpectedToken(parser.peekDescription) }
    }

    /// Highest byte index the formula may read, when statically known (for minLength checks).
    public var maxByteIndex: Int? { root.maxByteIndex }

    /// Signal ids referenced with `{id}`.
    public var referencedSignals: Set<String> { root.referencedSignals }

    public func evaluate(bytes: [UInt8], named: [String: Double] = [:]) throws -> Double {
        let v = try root.eval(Context(bytes: bytes, named: named))
        guard v.isFinite else { throw FormulaError.notFinite }
        return v
    }
}

public enum FormulaError: Error, Sendable, Equatable, CustomStringConvertible {
    case unexpectedCharacter(Character)
    case unexpectedToken(String)
    case unexpectedEnd
    case unknownFunction(String)
    case wrongArgumentCount(String)
    case byteOutOfRange(Int, available: Int)
    case unknownSignal(String)
    case divisionByZero
    case notFinite

    public var description: String {
        switch self {
        case .unexpectedCharacter(let c): return "unexpected character '\(c)'"
        case .unexpectedToken(let t): return "unexpected \(t)"
        case .unexpectedEnd: return "unexpected end of formula"
        case .unknownFunction(let f): return "unknown function \(f)()"
        case .wrongArgumentCount(let f): return "wrong number of arguments for \(f)()"
        case .byteOutOfRange(let i, let n): return "byte \(i) out of range (reply has \(n))"
        case .unknownSignal(let s): return "signal {\(s)} has no value yet"
        case .divisionByZero: return "division by zero"
        case .notFinite: return "result is not finite"
        }
    }
}

// MARK: - AST

struct Context {
    let bytes: [UInt8]
    let named: [String: Double]

    func byte(_ i: Int) throws -> Double {
        guard i >= 0, i < bytes.count else { throw FormulaError.byteOutOfRange(i, available: bytes.count) }
        return Double(bytes[i])
    }
}

indirect enum Node: Sendable, Hashable {
    case number(Double)
    case byte(Int)
    case byteAt(Node)
    case named(String)
    case unary(Character, Node)
    case binary(String, Node, Node)
    case call(String, [Node])

    static let functions: [String: ClosedRange<Int>] = [
        "u8": 1...1, "u16": 1...1, "s16": 1...1, "u16le": 1...1, "s16le": 1...1,
        "u24": 1...1, "u32": 1...1, "s32": 1...1,
        "s8": 1...1, "s16v": 1...1, "bit": 2...2, "bits": 3...3,
        "min": 1...16, "max": 1...16, "abs": 1...1, "pow": 2...2,
        "round": 1...2, "floor": 1...1, "ceil": 1...1, "sqrt": 1...1,
    ]

    func eval(_ c: Context) throws -> Double {
        switch self {
        case .number(let v): return v
        case .byte(let i): return try c.byte(i)
        case .byteAt(let n): return try c.byte(Int(try n.eval(c)))
        case .named(let id):
            guard let v = c.named[id] else { throw FormulaError.unknownSignal(id) }
            return v
        case .unary(let op, let n):
            let v = try n.eval(c)
            switch op {
            case "-": return -v
            case "~": return Double(~Int64(v))
            default: return v
            }
        case .binary(let op, let l, let r):
            let a = try l.eval(c), b = try r.eval(c)
            switch op {
            case "+": return a + b
            case "-": return a - b
            case "*": return a * b
            case "/":
                guard b != 0 else { throw FormulaError.divisionByZero }
                return a / b
            case "%":
                guard b != 0 else { throw FormulaError.divisionByZero }
                return a.truncatingRemainder(dividingBy: b)
            case "&": return Double(Int64(a) & Int64(b))
            case "|": return Double(Int64(a) | Int64(b))
            case "^": return Double(Int64(a) ^ Int64(b))
            case "<<": return Double(Int64(a) << Int64(b))
            case ">>": return Double(Int64(a) >> Int64(b))
            default: throw FormulaError.unexpectedToken(op)
            }
        case .call(let name, let args):
            return try Self.invoke(name, args, c)
        }
    }

    private static func invoke(_ name: String, _ args: [Node], _ c: Context) throws -> Double {
        let v = try args.map { try $0.eval(c) }
        func idx(_ k: Int = 0) -> Int { Int(v[k]) }
        func be(_ start: Int, _ count: Int) throws -> UInt64 {
            try (0..<count).reduce(UInt64(0)) { $0 << 8 | UInt64(try c.byte(start + $1)) }
        }
        func signed(_ x: UInt64, bits: Int) -> Double {
            let sign = UInt64(1) << (bits - 1)
            return x & sign != 0 ? Double(Int64(x) - Int64(1 << bits)) : Double(x)
        }
        switch name {
        case "u8": return try c.byte(idx())
        case "u16": return Double(try be(idx(), 2))
        case "s16": return signed(try be(idx(), 2), bits: 16)
        case "u16le": return try c.byte(idx()) + 256 * c.byte(idx() + 1)
        case "s16le": return signed(UInt64(try c.byte(idx()) + 256 * c.byte(idx() + 1)), bits: 16)
        case "u24": return Double(try be(idx(), 3))
        case "u32": return Double(try be(idx(), 4))
        case "s32": return signed(try be(idx(), 4), bits: 32)
        case "s8": return signed(UInt64(Int64(v[0]) & 0xFF), bits: 8)
        case "s16v": return signed(UInt64(Int64(v[0]) & 0xFFFF), bits: 16)
        case "bit": return Double((Int64(v[0]) >> Int64(v[1])) & 1)
        case "bits": return Double((Int64(v[0]) >> Int64(v[1])) & ((1 << Int64(v[2])) - 1))
        case "min": return v.min()!
        case "max": return v.max()!
        case "abs": return Swift.abs(v[0])
        case "pow": return Foundation.pow(v[0], v[1])
        case "round":
            let p = Foundation.pow(10, v.count > 1 ? v[1] : 0)
            return (v[0] * p).rounded() / p
        case "floor": return v[0].rounded(.down)
        case "ceil": return v[0].rounded(.up)
        case "sqrt": return v[0].squareRoot()
        default: throw FormulaError.unknownFunction(name)
        }
    }

    var maxByteIndex: Int? {
        switch self {
        case .number, .named: return nil
        case .byte(let i): return i
        case .byteAt: return nil
        case .unary(_, let n): return n.maxByteIndex
        case .binary(_, let l, let r): return [l.maxByteIndex, r.maxByteIndex].compactMap { $0 }.max()
        case .call(let name, let args):
            let widths = ["u8": 1, "u16": 2, "s16": 2, "u16le": 2, "s16le": 2, "u24": 3, "u32": 4, "s32": 4]
            if let w = widths[name], case .number(let start)? = args.first { return Int(start) + w - 1 }
            return args.compactMap(\.maxByteIndex).max()
        }
    }

    var referencedSignals: Set<String> {
        switch self {
        case .named(let id): return [id]
        case .number, .byte: return []
        case .byteAt(let n), .unary(_, let n): return n.referencedSignals
        case .binary(_, let l, let r): return l.referencedSignals.union(r.referencedSignals)
        case .call(_, let args): return args.reduce(into: Set()) { $0.formUnion($1.referencedSignals) }
        }
    }
}

// MARK: - Lexer

enum Token: Equatable {
    case number(Double)
    case ident(String)
    case named(String)     // {signal_id}
    case op(String)
    case lparen, rparen, lbracket, rbracket, comma
}

enum Lexer {
    static func tokenize(_ s: String) throws -> [Token] {
        var tokens: [Token] = []
        let chars = Array(s)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch.isWhitespace { i += 1; continue }

            if ch.isNumber || (ch == "." && i + 1 < chars.count && chars[i + 1].isNumber) {
                if ch == "0", i + 1 < chars.count, chars[i + 1] == "x" || chars[i + 1] == "X" {
                    var j = i + 2
                    while j < chars.count, chars[j].isHexDigit { j += 1 }
                    guard j > i + 2, let v = UInt64(String(chars[(i + 2)..<j]), radix: 16) else {
                        throw FormulaError.unexpectedCharacter(ch)
                    }
                    tokens.append(.number(Double(v))); i = j; continue
                }
                var j = i
                while j < chars.count, chars[j].isNumber || chars[j] == "." { j += 1 }
                guard let v = Double(String(chars[i..<j])) else { throw FormulaError.unexpectedCharacter(ch) }
                tokens.append(.number(v)); i = j; continue
            }

            if ch.isLetter || ch == "_" {
                var j = i
                while j < chars.count, chars[j].isLetter || chars[j].isNumber || chars[j] == "_" { j += 1 }
                tokens.append(.ident(String(chars[i..<j]))); i = j; continue
            }

            if ch == "{" {
                guard let close = chars[i...].firstIndex(of: "}") else { throw FormulaError.unexpectedEnd }
                tokens.append(.named(String(chars[(i + 1)..<close]).trimmingCharacters(in: .whitespaces)))
                i = close + 1; continue
            }

            if i + 1 < chars.count, (ch == "<" && chars[i + 1] == "<") || (ch == ">" && chars[i + 1] == ">") {
                tokens.append(.op(String([ch, ch]))); i += 2; continue
            }

            switch ch {
            case "+", "-", "*", "/", "%", "&", "|", "^", "~": tokens.append(.op(String(ch)))
            case "(": tokens.append(.lparen)
            case ")": tokens.append(.rparen)
            case "[": tokens.append(.lbracket)
            case "]": tokens.append(.rbracket)
            case ",": tokens.append(.comma)
            default: throw FormulaError.unexpectedCharacter(ch)
            }
            i += 1
        }
        return tokens
    }
}

// MARK: - Parser

struct Parser {
    let tokens: [Token]
    var pos = 0

    init(tokens: [Token]) { self.tokens = tokens }

    var atEnd: Bool { pos >= tokens.count }
    var peekDescription: String { atEnd ? "end" : "\(tokens[pos])" }

    mutating func next() throws -> Token {
        guard pos < tokens.count else { throw FormulaError.unexpectedEnd }
        defer { pos += 1 }
        return tokens[pos]
    }

    func peekOp(_ ops: Set<String>) -> String? {
        guard pos < tokens.count, case .op(let o) = tokens[pos], ops.contains(o) else { return nil }
        return o
    }

    mutating func expect(_ t: Token) throws {
        let got = try next()
        guard got == t else { throw FormulaError.unexpectedToken("\(got)") }
    }

    mutating func parseExpression() throws -> Node {
        try binaryLevel(0)
    }

    static let levels: [Set<String>] = [["|"], ["^"], ["&"], ["<<", ">>"], ["+", "-"], ["*", "/", "%"]]

    mutating func binaryLevel(_ level: Int) throws -> Node {
        guard level < Self.levels.count else { return try parseUnary() }
        var lhs = try binaryLevel(level + 1)
        while let op = peekOp(Self.levels[level]) {
            pos += 1
            let rhs = try binaryLevel(level + 1)
            lhs = .binary(op, lhs, rhs)
        }
        return lhs
    }

    mutating func parseUnary() throws -> Node {
        if let op = peekOp(["-", "+", "~"]) {
            pos += 1
            return .unary(Character(op), try parseUnary())
        }
        return try parsePrimary()
    }

    mutating func parsePrimary() throws -> Node {
        switch try next() {
        case .number(let v):
            return .number(v)
        case .named(let id):
            return .named(id)
        case .lparen:
            let e = try parseExpression()
            try expect(.rparen)
            return e
        case .lbracket:
            let e = try parseExpression()
            try expect(.rbracket)
            if case .number(let v) = e { return .byte(Int(v)) }
            return .byteAt(e)
        case .ident(let name):
            if pos < tokens.count, tokens[pos] == .lparen {
                pos += 1
                var args: [Node] = []
                if pos < tokens.count, tokens[pos] == .rparen {
                    pos += 1
                } else {
                    while true {
                        args.append(try parseExpression())
                        let t = try next()
                        if t == .rparen { break }
                        guard t == .comma else { throw FormulaError.unexpectedToken("\(t)") }
                    }
                }
                let fn = name.lowercased()
                guard let arity = Node.functions[fn] else { throw FormulaError.unknownFunction(name) }
                guard arity.contains(args.count) else { throw FormulaError.wrongArgumentCount(name) }
                return .call(fn, args)
            }
            if name.count == 1, let s = name.unicodeScalars.first, (65...90).contains(s.value) {
                return .byte(Int(s.value) - 65)
            }
            throw FormulaError.unexpectedToken("identifier '\(name)'")
        case let t:
            throw FormulaError.unexpectedToken("\(t)")
        }
    }
}
