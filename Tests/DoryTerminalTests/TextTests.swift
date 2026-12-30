// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import DoryTerminal

/// A line with its styles, for example "a «b|bold» word": b(old), d(im), i(talic), u(nderlined), s(truck out), and c(yan) for code.
func look(_ l: Line) -> String {
    let names: [(Style, String)] = [(.bold, "b"), (.dim, "d"), (.italic, "i"), (.underline, "u"), (.strike, "s"), (.cyan, "c"), (.red, "red"), (.yellow, "yellow"), (.green, "green"), (.magenta, "magenta"), (.shade, "shade")]; var out = "", i = 0
    while i < l.count { let s = l[i].style, part = l[i...].prefix { $0.style == s }.map(\.c), n = names.filter { s.contains($0.0) }.map(\.1).joined(); out += n.isEmpty ? String(part) : "«\(n)|\(String(part))»"; i += part.count }; return out
}
func markdown(_ s: String, width: Int = 80) -> [Line] { var m = Markdown(width: width); m.add(s); m.end(); return m.finished() }
func md(_ s: String, width: Int = 80) -> [String] { markdown(s, width: width).map(look) }
/// The same numbers every time.
struct Dice: RandomNumberGenerator { var s: UInt64; init(_ seed: Int) { s = UInt64(seed) }; mutating func next() -> UInt64 { s &+= 0x9E37_79B9_7F4A_7C15; var z = s; z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9; z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB; return z ^ (z >> 31) } }

@Suite struct MarkdownTests {
    @Test func answersOfTheModel() {
        #expect(md("It depends:\n\n- **Philosophical:** Meaning is *made*.\n- **Biological:** Genes go on.\n\nWhat do *you* think?") == ["It depends:", "", "• «b|Philosophical:» Meaning is «i|made».", "• «b|Biological:» Genes go on.", "", "What do «i|you» think?"])
        #expect(md("## Step 1: Install\nRun `brew install x`:\n```bash\nbrew install x\n```\n---\nDone.") == ["«b|Step 1: Install»", "", "Run «c|brew install x»:", "", "«c|brew install x»", "", "«d|────────────────────────────────────────»", "", "Done."])
    }
    @Test(arguments: [
        ("**a** *b* ***c*** __d__ _e_ ~~f~~", "«b|a» «i|b» «bi|c» «b|d» «i|e» «s|f»"), ("**a *b* c**", "«b|a »«bi|b»«b| c»"), ("*(Example: `x`)*", "«i|(Example: »«ic|x»«i|)»"),
        ("snake_case_name and __init__.py", "snake_case_name and «b|init».py"), ("2*3*4 = 24, x**2 + y**2, a * b * c", "2*3*4 = 24, x**2 + y**2, a * b * c"), ("**not closed and *neither", "**not closed and *neither"),
        ("**“重要”**的词", "«b|“重要”»的词"), ("这是**重点**内容", "这是«b|重点»内容"), ("**Note:**text", "**Note:**text"), ("\\*no\\* \\_no\\_ \\# \\q", "*no* _no_ # \\q"),
        ("`` a ` b `` and `**x**` and ` y `", "«c|a ` b» and «c|**x**» and «c|y»"), ("`open", "`open"), ("[Swift](https://swift.org \"home\")", "«u|Swift»«d| (https://swift.org)»"), ("<https://swift.org> and [https://a.b](https://a.b)", "«u|https://swift.org» and «u|https://a.b»"),
        ("![a cat](cat.png)", "«u|a cat»«d| (cat.png)»"), ("[x] [1] array[0](1)", "[x] [1] array«u|0»«d| (1)»"), ("**[bold](u)**", "«bu|bold»«bd| (u)»"), ("a &amp; b &lt;c&gt; &#8364; &x; &nosuch;", "a & b <c> € &x; &nosuch;"), ("List<String> and 3 < 4 > 2 <b>x</b>", "List<String> and 3 < 4 > 2 <b>x</b>"),
    ]) func inline(_ x: (String, String)) { #expect(md(x.0) == [x.1]) }
    @Test func lineBreaksStay() { #expect(md("Roses are red  \nViolets are blue\\\nSugar<br>and<br/>you") == ["Roses are red", "Violets are blue", "Sugar", "and", "you"]) }

    @Test func lists() {
        #expect(md("- a\n  - b\n    - c\n      - d\n- e") == ["• a", "  ◦ b", "    ▪ c", "      ▪ d", "• e"])
        #expect(md("1. a\n   - b\n2. c\n   text of c\n\n   more of c") == ["1. a", "   • b", "2. c", "   text of c", "", "   more of c"])
        #expect(md("1. a\n1. b\n1. c") == ["1. a", "2. b", "3. c"]); #expect(md("3) a\n4) b") == ["3) a", "4) b"]); #expect(md("1. a\n\n```\nx\n```\n\n2. b") == ["1. a", "", "«c|x»", "", "2. b"])
        #expect(md("- [ ] open\n- [x] done\n1. [X] both") == ["☐ open", "☑ done", "1. ☑ both"]); #expect(md("* a\n\n* b") == ["• a", "", "• b"]); #expect(md("- a\nstill a\n\nno longer") == ["• a", "  still a", "", "no longer"])
        #expect(md("1. a\n  - b, not far enough\n10. c\n   - d, neither") == ["1. a", "   • b, not far enough", "10. c", "    • d, neither"])                       // CommonMark would end the list
        #expect(md("The year\n1984. was a book") == ["The year", "1984. was a book"]); #expect(md("-no list\n1.no list") == ["-no list", "1.no list"])
    }
    @Test func code() {
        #expect(md("```swift\nlet a = \"**x**\"\n\n    b | c\n- d\n```") == ["«c|let a = \"**x**\"»", "", "«c|    b | c»", "«c|- d»"]); #expect(md("~~~\n```\n~~~") == ["«c|```»"]); #expect(md("```\nnever closed") == ["«c|never closed»"])
        #expect(md("a\n```\n```\nb") == ["a", "", "b"]); #expect(md("a\n```") == ["a"]); #expect(md("```\n\n```\na") == ["", "", "a"]); #expect(md("- ```\n  ```\n- b") == ["•", "• b"])
        #expect(md("1. Run:\n   ```sh\n   ls -l\n     more\n   ```\n2. Look") == ["1. Run:", "", "   «c|ls -l»", "   «c|  more»", "", "2. Look"]); #expect(md("1. Run:\n```sh\nls\n```") == ["1. Run:", "", "«c|ls»"])
        #expect(md("text\n\n    indented\n    code\n\n    more") == ["text", "", "«c|indented»", "«c|code»", "", "«c|more»"]); #expect(md("a ``` b") == ["a ``` b"])
        let long = String(repeating: "x", count: 100); #expect(md("```\n\(long)\n```", width: 20) == ["«c|\(long)»"])                                                           // not broken, so that it can be copied
    }
    @Test func quotesHeadingsRules() {
        #expect(md("> one\ntwo\n> > three\n\nfour") == ["«d|▎ »«i|one»", "«d|▎ »«i|two»", "«d|▎ ▎ »«i|three»", "", "four"]); #expect(md("> - a\n>   b") == ["«d|▎ »• «i|a»", "«d|▎ »  «i|b»"])
        #expect(md("# One #\n### Three\n#no\nTitle\n===\nSub\n---") == ["«bu|One»", "", "«b|Three»", "", "«bu|#no»", "«bu|Title»", "", "«b|Sub»"]); #expect(md("***\n- - -\n_ _") == ["«d|" + String(repeating: "─", count: 40) + "»", "", "«d|" + String(repeating: "─", count: 40) + "»", "", "_ _"])
    }
    @Test func tables() {
        #expect(markdown("| Name | Size |\n|:--|--:|\n| **a** | 10 |\n| `x \\| y` | 7 | more |\n| b |\nNo row.").map(\.string) == ["┌───────┬──────────┐", "│ Name  │     Size │", "├───────┼──────────┤", "│ a     │       10 │", "│ x | y │ 7 | more │", "│ b     │          │", "└───────┴──────────┘", "", "No row."])
        #expect(markdown("a | b\n--|--\n`x|y` | z").map(\.string) == ["┌─────┬───┐", "│ a   │ b │", "├─────┼───┤", "│ x|y │ z │", "└─────┴───┘"]); #expect(md("a | b\nno table") == ["a | b", "no table"]); #expect(md("| only | words |") == ["| only | words |"])
        let wide = markdown("| Language | What it is good for |\n|---|---|\n| Swift | apps, servers and the command line |\n| C | 操作系统和嵌入式设备 |", width: 34)
        #expect(wide.map(\.string) == ["┌──────────┬─────────────────────┐", "│ Language │ What it is good for │", "├──────────┼─────────────────────┤", "│ Swift    │ apps, servers and   │", "│          │ the command line    │", "├──────────┼─────────────────────┤", "│ C        │ 操作系统和嵌入式设  │", "│          │ 备                  │", "└──────────┴─────────────────────┘"])
        #expect(markdown("| a | b | c |\n|---|---|---|\n| unbelievably | long | words |", width: 20).allSatisfy { $0.columns <= 20 })
    }
    @Test func formulas() {
        #expect(md("So \\(x^2 = 4\\) and $y$.") == ["So x² = 4 and y."]); #expect(md("It costs $5 and $10, or $1,000.") == ["It costs $5 and $10, or $1,000."]); #expect(md("Then\n\\[\nx = 1\n- 2\n\\]\nDone") == ["Then", "  x = 1 - 2", "Done"])
        #expect(md("We get $$a = \\frac{1}{2}$$ here.") == ["We get", "  a = 1/2", "here."]); #expect(md("- \\(a*b*c\\)\n- `\\(a\\)`") == ["• a*b*c", "• «c|\\(a\\)»"])
    }
    /// The model could repeat something it has read, and no text may give the terminal orders.
    @Test func noOrdersForTheTerminal() {
        for s in ["\u{1B}[31mred", "a\u{1B}]0;title\u{07}b", "`\u{1B}[2J`", "```\n\u{1B}[2J\r\n```", "| \u{9B}1m |\n|---|", "&#27;[2J", "\\(\u{1B}c\\)", "[x](\u{1B}[1m)", "# \u{08}\u{7F}", "a\rb\u{2028}c\u{85}d"] {
            #expect(!markdown(s).contains { $0.contains { c in c.c.unicodeScalars.contains { $0.properties.generalCategory == .control } } }, "\(s.debugDescription)")
        }
    }

    // MARK: while it is being written

    static let sample = "# Title\n\nSome **bold** and `code` with \\(x^2\\).\nNext line\n\n1. one\n   - nested *item*\n   - more\n\n   ```py\n   a = 1\n\n   b = 2\n   ```\n2. two\n\n| a | b |\n|---|:-:|\n| `x|y` | **z** |\n| 2 | 3 |\n\n> quoted\n> text\n\n---\n\\[\n\\frac{a}{b}\n\\]\nEnd [link](http://a.b/c) 漢字かな 🎉.\n"
    /// However the text is cut into pieces, the lines are the same, and those that were finished once stay as they are.
    @Test func piecesMakeNoDifference() {
        var g = Dice(1); let marks = ["**", "*", "_", "`", "```\n", "```", "- ", "1. ", "> ", "# ", "| a | b |\n", "|---|---|\n", "|", "\n", "\n\n", "    ", "  ", "word ", "漢字", "\\(", "\\)", "$$", "\\[", "[a](b)", "~~", "---\n", "\r", "\r\n", "\u{2028}", "\\", "&amp;", "x^2", "<br>", "🎉", "2*3"]
        for text in [MarkdownTests.sample] + (0..<400).map({ _ in (0..<Int.random(in: 1...25, using: &g)).map { _ in marks.randomElement(using: &g)! }.joined() }) {
            let whole = markdown(text, width: 30)
            for most in [1, 7] {
                var m = Markdown(width: 30), lines: [Line] = [], rest = Substring(text); while !rest.isEmpty { let n = Int.random(in: 1...most, using: &g); m.add(rest.prefix(n)); rest = rest.dropFirst(n); lines += m.finished(); _ = m.open() }
                m.end(); #expect(lines + m.finished() == whole, "\(text.debugDescription)")
            }
        }
    }
    /// What has begun already looks as it will when it is complete.
    @Test func theOpenPart() {
        func open(_ s: String) -> [String] { var m = Markdown(width: 80); m.add(s); return (m.finished() + m.open()).map(look) }
        #expect(open("a **bo") == ["a «b|bo»"]); #expect(open("a **bold*") == ["a «b|bold»"]); #expect(open("a *") == ["a"]); #expect(open("`le") == ["«c|le»"]); #expect(open("[Swift](https://sw") == ["«u|Swift»«d| (https://sw)»"])
        #expect(open("x\n\n-") == ["x"]); #expect(open("x\n\n- **A") == ["x", "", "• «b|A»"]); #expect(open("x\n\n##") == ["x"]); #expect(open("x\n\n## He") == ["x", "", "«b|He»"]); #expect(open("\\(\\fra") == [""]); #expect(open("\\(x^2 + \\al") == ["x² +"])
        #expect(open("```sw") == []); #expect(open("```\nlet a") == ["«c|let a»"]); #expect(open("| a | b |\n|---|---|\n| 1 | 2 |\n| 3").count == 5)                              // a row comes as a whole
    }
    @Test func noLineIsTooWide() {
        for width in [12, 30, 77] { for l in markdown(MarkdownTests.sample.replacingOccurrences(of: "Some", with: "Some words that go on and on, with a very-long-compound-word and 中文字符混在其中"), width: width) { #expect(l.columns <= width) } }
    }
}

@Suite struct TextTests {
    @Test(arguments: [("a", 1), ("漢", 2), ("か", 2), ("한", 2), ("🎉", 2), ("❤️", 2), ("👨‍👩‍👧", 2), ("é", 1), ("e\u{301}", 1), ("•", 1), ("│", 1), ("😀", 2), ("（", 2), ("\u{200B}", 0), ("✓", 1), ("☑", 1), ("◉", 1), ("❯", 1)]) func columns(_ x: (String, Int)) { #expect(Character(x.0).columns == x.1) }
    @Test func wrapping() {
        func rows(_ s: String, _ w: Int) -> [String] { Line(s).wrapped(w).map(\.string) }
        #expect(rows("one two three", 7) == ["one two", "three"]); #expect(rows("one two three", 8) == ["one two", "three"]); #expect(rows("abcdefgh", 3) == ["abc", "def", "gh"]); #expect(rows("a man-in-the-middle", 9) == ["a man-in-", "the-", "middle"])
        #expect(rows("你好，世界。", 6) == ["你好，", "世界。"]); #expect(rows("他说“你好”。", 8) == ["他说“你", "好”。"]); #expect(rows("", 5) == [""]); #expect(rows("ab cd", 1) == ["a", "b", "c", "d"])
        var g = Dice(2)
        for _ in 0..<500 {
            let l = Line(String((0..<Int.random(in: 0...60, using: &g)).map { _ in "ab  -漢，。(é🎉".randomElement(using: &g)! })), w = Int.random(in: 2...20, using: &g), rows = l.breaks(w)
            #expect(rows.first!.lowerBound == 0 && rows.last!.upperBound == l.count && zip(rows, rows.dropFirst()).allSatisfy { $0.upperBound == $1.lowerBound }); #expect(rows.allSatisfy { Line(l[$0]).trimmingEnd().columns <= w })
        }
    }
    @Test(arguments: [
        ("x_1^2 + \\sqrt{x+1}", "x₁² + √(x+1)"), ("\\frac{-b \\pm \\sqrt{b^2 - 4ac}}{2a}", "(-b ± √(b² - 4ac))/(2a)"), ("\\frac{dy}{dx}=\\frac{n(n+1)}{2}", "dy/dx = n(n+1)/2"), ("2\\frac{1}{3}", "2 1/3"), ("\\frac12\\pi r^2", "(1/2)πr²"), ("\\sum_{i=1}^{n} i", "∑ᵢ₌₁ⁿ i"),
        ("e^{i\\pi} \\neq 0", "e^(iπ) ≠ 0"), ("10\\ln y\\le5", "10 ln y ≤ 5"), ("x=\\pm5", "x = ±5"), ("\\boxed{42}", "42"), ("90^\\circ", "90°"), ("\\text{if } x > 0", "if x > 0"), ("\\left(\\tfrac12\\right)^{n-1}", "(1/2)ⁿ⁻¹"), ("A = \\begin{pmatrix} 1 & 2 \\\\ 3 & 4 \\end{pmatrix}", "A = (1, 2; 3, 4)"),
        ("\\begin{aligned} x &= 1 \\\\ y &= 2 \\end{aligned}", "x = 1\ny = 2"), ("\\nosuch{x}", "\\nosuch{x}"), ("\\mathbb{R}^n", "ℝⁿ"), ("P(A \\mid B)", "P(A | B)"), ("a \\equiv b \\pmod{7}", "a ≡ b (mod 7)"), ("\\{1, \\ldots, n\\}", "{1, …, n}"), ("\\frac{1", "1/()"), ("}x{", "}x"), ("", ""),
    ]) func maths(_ x: (String, String)) { #expect(Maths.cells(x.0).string == x.1) }
}
