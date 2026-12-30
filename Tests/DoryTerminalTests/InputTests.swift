// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import DoryTerminal

@Suite struct KeyboardTests {
    @Test(arguments: [
        ("a", [Key(.text("a"))]), ("héllo 漢👩‍👧", [Key(.text("héllo 漢👩‍👧"))]), ("\r", [Key(.enter)]), ("\t", [Key(.tab)]), ("\u{7F}", [Key(.backspace)]), ("\u{08}", [Key(.backspace)]), ("\u{01}", [.control("a")]), ("\n", [.control("j")]), ("\u{1F}", [.control("_")]), ("\u{00}", [.control("@")]),
        ("\u{1B}[A", [Key(.up)]), ("\u{1B}OB", [Key(.down)]), ("\u{1B}OM", [Key(.enter)]), ("\u{1B}[H\u{1B}[4~", [Key(.home), Key(.end)]), ("\u{1B}[3~", [Key(.delete)]), ("\u{1B}[1;3D", [Key(.left, alt: true)]), ("\u{1B}[1;5C", [Key(.right, control: true)]), ("\u{1B}[Z", [Key(.tab, shift: true)]),
        ("\u{1B}b", [.alt("b")]), ("\u{1B}é", [.alt("é")]), ("\u{1B}\u{7F}", [Key(.backspace, alt: true)]), ("\u{1B}\r", [Key(.enter, alt: true)]), ("\u{1B}\u{1B}[C", [Key(.right, alt: true)]), ("\u{1B}[13;2u", [Key(.enter, shift: true)]), ("\u{1B}[27;2;13~", [Key(.enter, shift: true)]), ("\u{1B}[99;5u", [.control("c")]), ("\u{1B}[99;5:3u", []),
        ("a\u{1B}[200~one\rtwo\u{1B}[A\u{1B}[201~b", [Key(.text("a")), Key(.pasted("one\rtwo\u{1B}[A")), Key(.text("b"))]), ("\u{1B}[200~\u{1B}[201~", [Key(.pasted(""))]),
        ("\u{1B}]11;rgb:1e1e/1e1e/2e2e\u{1B}\\x", [Key(.background(dark: true)), Key(.text("x"))]), ("\u{1B}]11;rgb:ff/ff/f0\u{07}", [Key(.background(dark: false))]), ("\u{1B}]4;1;red\u{07}", []), ("\u{1B}[<0;12;3M\u{1B}[I\u{1B}[?1;2c", []), ("\u{1B}[15~", []),
    ] as [(String, [Key])]) func keys(_ x: (String, [Key])) {
        var k = Keyboard(); #expect(k.read(x.0.utf8) == x.1); #expect(!k.isWaiting); var one: [Key] = []
        for b in x.0.utf8 {
            for key in k.read([b]) { if case .text(let s) = key.kind, !key.control, !key.alt, case .text(let t)? = one.last?.kind, !one.last!.control, !one.last!.alt { one[one.count - 1].kind = .text(t + s) } else { one.append(key) } }     // letters come one by one
        }
        #expect(one == x.1); #expect(!k.isWaiting)
    }
    @Test func escapeAloneIsAKeyAfterAMoment() {
        var k = Keyboard(); #expect(k.read([0x1B]) == []); #expect(k.isWaiting); #expect(k.idle() == [Key(.escape)]); #expect(!k.isWaiting); #expect(k.read([0x1B, 0x1B]) == []); #expect(k.idle() == [Key(.escape), Key(.escape)]); #expect(k.read([0x1B, 0x5B]) == []); #expect(k.idle() == [.alt("[")])
        #expect(k.read(Array("\u{1B}[200~half".utf8)) == []); #expect(k.idle() == []); #expect(k.read(Array(" and half\u{1B}[201~".utf8)) == [Key(.pasted("half and half"))])                  // the rest of a long text can take its time
    }
    @Test func bytesThatAreNoText() {
        var k = Keyboard(), g = Dice(4); #expect(k.read([0xFF, 0x61, 0xC3, 0x28, 0x62]) == [Key(.text("a(b"))])
        for _ in 0..<3000 { _ = k.read((0..<Int.random(in: 1...12, using: &g)).map { _ in [0x1B, 0x5B, 0x5D, 0x3B, 0x31, 0x7E, 0x4D, 0x07, 0x5C, UInt8.random(in: 0...255, using: &g)].randomElement(using: &g)! }); _ = k.idle() }
    }
    @Test func aLongTextIsReadInOneGo() { var k = Keyboard(); let s = String(repeating: "0123456789", count: 50_000), all = Array("\u{1B}[200~\(s)\u{1B}[201~".utf8), start = Date(); var got: [Key] = []; for i in stride(from: 0, to: all.count, by: 1024) { got += k.read(all[i..<min(all.count, i + 1024)]) }; #expect(got == [Key(.pasted(s))]); #expect(Date().timeIntervalSince(start) < 5) }
}

@Suite struct EditorTests {
    /// The text after some keys, before and after with "|" for the cursor.
    func after(_ start: String, _ keys: [Key], width: Int = 40, history: [String] = []) -> String {
        var e = Editor(history: history); let i = start.firstIndex(of: "|")!; e.set(String(start[..<i])); let n = e.at; e.set(start.replacingOccurrences(of: "|", with: "")); while e.at > n { _ = e.press(Key(.left), width: width) }; for k in keys { _ = e.press(k, width: width) }; return look(e)
    }
    func look(_ e: Editor) -> String { String(e.text[..<e.at]) + "|" + String(e.text[e.at...]) }
    static let left = Key(.left), right = Key(.right), up = Key(.up), down = Key(.down), back = Key(.backspace)

    @Test(arguments: [
        ("one two|", [left, left], "one t|wo"), ("one two|", [.control("a")], "|one two"), ("|one two", [.control("e")], "one two|"), ("a\nbc|d\ne", [.control("a")], "a\n|bcd\ne"), ("a\nbc|d\ne", [Key(.end)], "a\nbcd|\ne"), ("one, two.|", [.alt("b"), .alt("b")], "|one, two."), ("|one, two.", [.alt("f"), Key(.right, control: true)], "one, two|."),
        ("one two|", [back], "one tw|"), ("on|e", [Key(.delete), .control("d")], "on|"), ("a-b c.d|", [.control("w")], "a-b |"), ("a-b c.d|", [Key(.backspace, alt: true)], "a-b c.|"), ("one |two three", [.alt("d")], "one | three"), ("one two| three", [.control("u")], "| three"), ("one| two", [.control("k")], "one|"),
        ("a\n|b", [.control("u")], "a|b"), ("a|\nb", [.control("k")], "a|b"), ("one two| three", [.control("u"), .control("e"), .control("y")], " threeone two|"), ("one two three|", [.control("w"), .control("w"), .control("a"), .control("y")], "two three|one "),            // words cut one after the other stay together
        ("ab|c", [.control("t")], "acb|"), ("abc|", [.control("t")], "acb|"), ("a|", [.control("t")], "a|"), ("caf|", [Key(.text("e")), Key(.text("\u{301}")), left], "caf|é"), ("|", [Key(.text("👩")), Key(.text("\u{200D}👧")), back], "|"),
        ("a|b", [Key(.enter, shift: true)], "a\n|b"), ("a|b", [Key(.enter, alt: true)], "a\n|b"), ("a|b", [.control("j")], "a\n|b"), ("a\\|b", [Key(.enter)], "a\n|b"), ("a|", [Key(.pasted("1\r\n2\t3\u{1B}[31m\u{07}"))], "a1\n2    3[31m|"),
        ("x|", [Key(.text("a")), Key(.text("b")), Key(.text(" ")), Key(.text("c")), .control("_")], "xab|"), ("x|", [Key(.text("a")), .control("w"), .control("_"), .control("_")], "x|"), ("x|", [.alt("z"), .alt("z"), .alt("z"), .alt("z")], "|"),
    ] as [(String, [Key], String)]) func readline(_ x: (String, [Key], String)) { #expect(after(x.0, x.1) == x.2) }

    @Test func upAndDownGoByRows() {
        #expect(after("one two three fo|ur", [EditorTests.up], width: 8) == "one two th|ree four"); #expect(after("abcdef\nx\nabcd|ef", [EditorTests.up, EditorTests.up]) == "abcd|ef\nx\nabcdef")           // keeps its column over the short row
        #expect(after("漢字漢字\nabc|", [EditorTests.up]) == "漢|字漢字\nabc"); #expect(after("a|b\ncd", [EditorTests.down, EditorTests.down]) == "ab\nc|d")
    }
    @Test func earlierQuestions() {
        let h = ["first", "second\nwith two lines", "third"], u = EditorTests.up, d = EditorTests.down
        #expect(after("draft|", [u], history: h) == "third|"); #expect(after("draft|", [u, u], history: h) == "second\nwith two lines|"); #expect(after("draft|", [u, u, u], history: h) == "second|\nwith two lines"); #expect(after("draft|", [u, u, u, u, u, u], history: h) == "first|")
        #expect(after("draft|", [u, d], history: h) == "draft|"); #expect(after("draft|", [.control("p"), .control("p"), .control("n"), .control("n"), .control("n")], history: h) == "draft|"); #expect(after("|", [u], history: []) == "|")
        var e = Editor(history: h); _ = e.press(u, width: 40); #expect(e.press(Key(.enter), width: 40) == .sent("third")); #expect(e.isEmpty); #expect(e.press(Key(.enter), width: 40) == .sent(""))
    }
    @Test func searching() {
        let h = ["swift code", "a list of Swift books", "tea"], r = Key.control("r"); func s(_ w: String) -> [Key] { [r] + w.map { Key(.text(String($0))) } }
        #expect(after("x|", s("swi"), history: h) == "a list of |Swift books"); #expect(after("x|", s("swi") + [r], history: h) == "|swift code"); #expect(after("x|", s("swi") + [r, r], history: h) == "|swift code"); #expect(after("x|", s("swi") + [.control("g")], history: h) == "x|"); #expect(after("x|", s("swi") + [Key(.escape), Key(.text("!"))], history: h) == "a list of !|Swift books")
        #expect(after("x|", s("tex") + [EditorTests.back], history: h) == "|tea"); #expect(after("x|", s("nothing"), history: h) != ""); var e = Editor(history: h); for k in s("tea") { _ = e.press(k, width: 40) }; #expect(e.press(Key(.enter), width: 40) == .sent("tea")); #expect(e.search == nil)
        for k in s("tea") { _ = e.press(k, width: 40) }; #expect(DoryTerminalTests.look(e.rows(40, most: 5).lines[0]) == "«uc|tea»")
    }
    @Test func onlyTheRowsAroundTheCursor() {
        var e = Editor(); e.set((1...20).map(String.init).joined(separator: "\n")); let end = e.rows(10, most: 5); #expect(end.lines.map(\.string) == ["16", "17", "18", "19", "20"]); #expect(end.cursor == (4, 2)); #expect(end.hidden == 15)
        for _ in 0..<10 { _ = e.press(EditorTests.up, width: 10) }; let middle = e.rows(10, most: 5); #expect(middle.lines.map(\.string) == ["8", "9", "10", "11", "12"]); #expect(middle.cursor == (2, 2))
    }
    /// Keys in any order leave the cursor where it can be seen, and undo leads back to the beginning.
    @Test func anyKeys() {
        var g = Dice(5), keys: [Key] = "abc_def-jkntuwy".map { Key.control(String($0)) }; keys += "bdfz".map { Key.alt(String($0)) }                             // in small steps: Swift 6.2 gives up on one long sum
        let kinds: [Key.Kind] = [.up, .down, .left, .right, .home, .end, .backspace, .delete, .enter, .tab, .escape]; for k in kinds { keys += [Key(k), Key(k, alt: true), Key(k, shift: true)] }
        for s in ["a", "b ", " ", "漢", "🎉", "\u{301}", "long words here", "\\"] { keys += [Key(.text(s)), Key(.text(s))] }; keys += [Key(.pasted("x\ny z\r\n")), Key.control("r")]
        for _ in 0..<300 {
            var e = Editor(history: ["one", "two\nlines", "漢字 and more words than fit"])
            for _ in 0..<60 {
                let w = Int.random(in: 8...30, using: &g); _ = e.press(keys.randomElement(using: &g)!, width: w); let r = e.rows(w, most: 4); #expect((0...e.text.count).contains(e.at)); #expect(r.lines.indices.contains(r.cursor.line) && r.lines.count <= 4 && r.cursor.column <= w && r.lines.allSatisfy { $0.columns <= w })
            }
        }
    }
    @Test func theHistoryIsAFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dory-\(UUID().uuidString)"), file = folder.appendingPathComponent("history"), h = History(file: file); defer { try? FileManager.default.removeItem(at: folder) }
        #expect(h.read() == []); h.add("a/b \"c\""); h.add("two\nlines 漢"); #expect(h.read() == ["a/b \"c\"", "two\nlines 漢"]); #expect(try String(contentsOf: file, encoding: .utf8) == "\"a/b \\\"c\\\"\"\n\"two\\nlines 漢\"\n")
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)                                                // nobody else's business
        try Data("broken\n\"good\"\n".utf8).write(to: file); #expect(h.read() == ["good"]); for i in 0..<2100 { h.add("\(i)") }; #expect(h.read().count == 1000); #expect(try String(contentsOf: file, encoding: .utf8).split(separator: "\n").count == 1000); #expect(h.read().last == "2099")
        History(file: nil).add("x"); #expect(History(file: nil).read() == [])
    }
}
