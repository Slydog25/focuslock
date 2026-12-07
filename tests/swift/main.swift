// Copyright (C) 2026 Slydog25. SPDX-License-Identifier: GPL-3.0-only
// Test runner for src/Core.swift. Built by tests/run.sh with: swiftc src/Core.swift tests/swift/main.swift
//   core-tests check FIXTURE_DIR   Run the fixture tests and the Swift-only tests
//   core-tests domain|phrase       Read escaped inputs on stdin, print one result per line
//   core-tests phase               Read "FOCUS BREAK START NOW" lines, print "PHASE ROUND END"
// Escapes in inputs: \t \n \r \\ \uXXXX, the same as tests/cli.zsh.
import Foundation

func unescape(_ s: String) -> String {
    var out = ""
    var chars = Array(s)[...]
    while let c = chars.popFirst() {
        guard c == "\\", let next = chars.popFirst() else { out.append(c); continue }
        switch next {
        case "t": out.append("\t")
        case "n": out.append("\n")
        case "r": out.append("\r")
        case "\\": out.append("\\")
        case "u":
            let hex = String(chars.prefix(4))
            if hex.count == 4, let v = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(v) {
                out.unicodeScalars.append(scalar)
                chars = chars.dropFirst(4)
            } else {
                out.append("\\u")
            }
        default: out.append("\\"); out.append(next)
        }
    }
    return out
}

func domainResult(_ input: String) -> String { FocusLockCore.normaliseDomain(input) ?? "-" }

func phaseResult(_ fields: [String]) -> String? {
    let n = fields.compactMap { Double($0) }
    guard n.count == 4 else { return nil }
    let p = Pomodoro(focus: n[0], brk: n[1], rounds: 1, start: Date(timeIntervalSince1970: n[2]))
    let r = p.phase(at: Date(timeIntervalSince1970: n[3]))
    return "\(r.isBreak ? "break" : "focus") \(r.round) \(Int(r.phaseEnd.timeIntervalSince1970.rounded()))"
}

/// Lines of a file without blank lines and # comments. Splits on "\n" only, so a lone "\r"
/// stays part of its line just as zsh's read keeps it.
func fixtureLines(_ path: String) -> [String] {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
        FileHandle.standardError.write(Data("Can't read \(path)\n".utf8))
        exit(2)
    }
    return text.components(separatedBy: "\n").filter { !$0.isEmpty && !$0.hasPrefix("#") }
}

var total = 0
var failures = 0
func expect(_ name: String, _ input: String, _ got: String, _ want: String) {
    total += 1
    if got != want {
        failures += 1
        print("FAIL \(name): input \(input.debugDescription)\n  got:  \(got.debugDescription)\n  want: \(want.debugDescription)")
    }
}

func checkPairs(_ kind: String, _ path: String, _ f: (String) -> String) {
    for line in fixtureLines(path) {
        let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let raw = unescape(parts[0])
        let want = unescape(parts.count > 1 ? parts[1] : "")
        expect(kind, raw, f(raw), want)
    }
}

func checkSwiftOnly() {
    // Pomodoro.parse reads the file the CLI writes
    let p = Pomodoro.parse("1500 300 4 1765000000\n")
    expect("parse", "valid", p.map { "\(Int($0.focus)) \(Int($0.brk)) \($0.rounds) \(Int($0.start.timeIntervalSince1970))" } ?? "nil",
           "1500 300 4 1765000000")
    for bad in ["", "1500 300 4", "0 300 4 1", "1500 -1 4 1", "1500 300 0 1", "a b c d", "1500 300 4 1 extra"] {
        expect("parse", bad, Pomodoro.parse(bad) == nil ? "nil" : "parsed", "nil")
    }
    // Every second of a 25/5x4 session: phases alternate and the end only moves forward
    let s = Pomodoro(focus: 1500, brk: 300, rounds: 4, start: Date(timeIntervalSince1970: 0))
    var lastEnd = 0.0, ok = true
    for t in stride(from: 0, to: 6900, by: 1) {
        let r = s.phase(at: Date(timeIntervalSince1970: Double(t)))
        let end = r.phaseEnd.timeIntervalSince1970
        if end < lastEnd || end <= Double(t) || r.round < 1 || r.round > 4 { ok = false; break }
        lastEnd = end
    }
    expect("phase-monotonic", "25/5x4", ok ? "ok" : "broken", "ok")

    // Update check: is the latest release newer than the running version?
    for (cand, cur, want) in [("v1.1", "1.0", true), ("1.0", "1.0", false), ("v1.0.0", "1.0", false),
                              ("v1.0.1", "1.0", true), ("v1.10", "1.9", true), ("v1.9", "1.10", false),
                              ("v2", "1.99.99", true), ("v1.2-beta", "1.1", true), ("garbage", "1.0", false)] {
        expect("newer", "\(cand) vs \(cur)", "\(FocusLockCore.isNewerVersion(cand, than: cur))", "\(want)")
    }

    // Messages attributedBody: a hand-built typedstream blob, short and with a 2-byte length
    func blob(_ text: String) -> Data {
        let utf8 = Array(text.utf8)
        var b: [UInt8] = [0x04, 0x0B] + Array("streamtyped".utf8) + [0x81, 0xE8, 0x03, 0x84, 0x01, 0x40, 0x84, 0x84, 0x84, 0x12]
        b += Array("NSAttributedString".utf8) + [0x00, 0x84, 0x84, 0x08] + Array("NSObject".utf8) + [0x00, 0x85, 0x92, 0x84, 0x84, 0x84, 0x08]
        b += Array("NSString".utf8) + [0x01, 0x94, 0x84, 0x01, 0x2B]
        if utf8.count < 0x80 { b.append(UInt8(utf8.count)) } else { b += [0x81, UInt8(utf8.count & 0xFF), UInt8(utf8.count >> 8)] }
        return Data(b + utf8 + [0x86, 0x84, 0x02, 0x69, 0x49, 0x01])
    }
    let long = String(repeating: "12345 ", count: 60) + "caf\u{E9} \u{1F600}"
    for text in ["hello", "", long] {
        expect("attributedBody", String(text.prefix(20)), FocusLockCore.attributedBodyText(blob(text)) ?? "nil", text)
    }
    for bad in [Data(), Data("streamtyped".utf8), blob("hello").prefix(40)] {
        expect("attributedBody", "bad \(bad.count) bytes", FocusLockCore.attributedBodyText(Data(bad)) ?? "nil", "nil")
    }
    #if os(macOS)
    // Blobs as the system archives them (Messages uses the same format)
    for text in ["open sesame 12345", long] {
        let data = NSArchiver.archivedData(withRootObject: NSAttributedString(string: text))
        expect("attributedBody-archiver", String(text.prefix(20)), FocusLockCore.attributedBodyText(data) ?? "nil", text)
    }
    #endif
}

let args = CommandLine.arguments
switch args.count > 1 ? args[1] : "" {
case "check":
    let dir = args.count > 2 ? args[2] : "tests/fixtures"
    checkPairs("domain", dir + "/domains.tsv", domainResult)
    checkPairs("phrase", dir + "/phrases.tsv", FocusLockCore.normalisePhrase)
    for line in fixtureLines(dir + "/pomodoro.tsv") {
        let f = line.split(separator: " ").map(String.init)
        expect("phase", f.prefix(4).joined(separator: " "), phaseResult(Array(f.prefix(4))) ?? "bad line",
               f.dropFirst(4).joined(separator: " "))
    }
    checkSwiftOnly()
    print("Swift core: \(total - failures)/\(total) passed")
    exit(failures == 0 ? 0 : 1)
case "domain", "phrase", "phase":
    let mode = args[1]
    while let line = readLine(strippingNewline: true) {
        switch mode {
        case "domain": print(domainResult(unescape(line)))
        case "phrase": print(FocusLockCore.normalisePhrase(unescape(line)))
        default: print(phaseResult(line.split(separator: " ").map(String.init)) ?? "bad line")
        }
    }
default:
    FileHandle.standardError.write(Data("Usage: core-tests check [DIR] | domain | phrase | phase\n".utf8))
    exit(2)
}
