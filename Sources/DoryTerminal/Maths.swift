// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Formulas in LaTeX, written with the characters a terminal has: `x^2 \le \frac{1}{2}` becomes x² ≤ 1/2. A command that is not known stays as it is.
struct Maths {
    private let s: [Character], style: Style; private var i = 0, inside: [String] = []
    private init(_ s: [Character], _ style: Style) { self.s = s; self.style = style }
    static func cells(_ formula: some StringProtocol, _ style: Style = []) -> Line {
        var m = Maths(Array(formula), style), all: Line = []
        while m.i < m.s.count { all += m.sequence(); if m.i < m.s.count { all.append(Cell(m.s[m.i], style)); m.i += 1 } }            // a bracket too many
        return all.tidied()
    }

    private static let symbols: [String: String] = {
        let words = """
        alpha α beta β gamma γ delta δ epsilon ε varepsilon ε zeta ζ eta η theta θ vartheta ϑ iota ι kappa κ lambda λ mu μ nu ν xi ξ pi π varpi ϖ rho ρ varrho ϱ sigma σ varsigma ς tau τ upsilon υ phi φ varphi φ chi χ psi ψ omega ω
        Gamma Γ Delta Δ Theta Θ Lambda Λ Xi Ξ Pi Π Sigma Σ Upsilon Υ Phi Φ Psi Ψ Omega Ω times × cdot · div ÷ pm ± mp ∓ ast ∗ star ⋆ circ ∘ bullet • oplus ⊕ ominus ⊖ otimes ⊗ le ≤ leq ≤ leqslant ≤ ge ≥ geq ≥ geqslant ≥ ne ≠ neq ≠
        approx ≈ equiv ≡ sim ∼ simeq ≃ cong ≅ propto ∝ ll ≪ gg ≫ prec ≺ succ ≻ infty ∞ partial ∂ nabla ∇ in ∈ notin ∉ ni ∋ subset ⊂ subseteq ⊆ supset ⊃ supseteq ⊇ cup ∪ cap ∩ bigcup ⋃ bigcap ⋂ setminus ∖ emptyset ∅ varnothing ∅
        forall ∀ exists ∃ nexists ∄ neg ¬ lnot ¬ land ∧ wedge ∧ lor ∨ vee ∨ to → rightarrow → longrightarrow → gets ← leftarrow ← Rightarrow ⇒ Longrightarrow ⇒ implies ⇒ Leftarrow ⇐ impliedby ⇐ iff ⇔ Leftrightarrow ⇔ leftrightarrow ↔
        mapsto ↦ uparrow ↑ downarrow ↓ ldots … dots … dotsc … dotsb … cdots ⋯ vdots ⋮ ddots ⋱ sum ∑ prod ∏ int ∫ iint ∬ iiint ∭ oint ∮ lfloor ⌊ rfloor ⌋ lceil ⌈ rceil ⌉ langle ⟨ rangle ⟩ mid | vert | lvert | rvert | Vert ‖ lVert ‖ rVert ‖
        parallel ∥ nmid ∤ perp ⊥ angle ∠ triangle △ prime ′ ell ℓ hbar ℏ Re ℜ Im ℑ aleph ℵ therefore ∴ because ∵ checkmark ✓ square □ blacksquare ■ top ⊤ bot ⊥ vdash ⊢ models ⊨ lbrace { rbrace } colon : backslash \\
        """.split(whereSeparator: \.isWhitespace).map(String.init)
        return Dictionary(uniqueKeysWithValues: stride(from: 0, to: words.count, by: 2).map { (words[$0], words[$0 + 1]) })
    }()
    /// They stand between two things, with a space on either side.
    private static let between = Set("=<>×·÷±∓∗⋆∘⊕⊖⊗≤≥≠≈≡∼≃≅∝≪≫≺≻∈∉∋⊂⊆⊃⊇∪∩∖∧∨→←↑↓⇒⇐⇔↔↦∥⊥⊢⊨")
    /// These stand for themselves.
    private static let names: Set = ["log", "ln", "lg", "exp", "sin", "cos", "tan", "cot", "sec", "csc", "arcsin", "arccos", "arctan", "sinh", "cosh", "tanh", "max", "min", "sup", "inf", "lim", "limsup", "liminf", "gcd", "lcm", "det", "dim", "ker", "deg", "arg", "Pr", "mod", "bmod"]
    /// What only changes the look or the size.
    private static let looks: Set = ["left", "right", "middle", "big", "Big", "bigg", "Bigg", "bigl", "bigr", "Bigl", "Bigr", "biggl", "biggr", "displaystyle", "textstyle", "limits", "nolimits", "!", "nonumber", "hfill", "hline"]
    private static let boxes: Set = ["text", "textbf", "textit", "textrm", "texttt", "mathrm", "mathbf", "mathit", "mathsf", "mathtt", "mathcal", "mathbb", "mathfrak", "boldsymbol", "bm", "operatorname", "mbox", "boxed", "fbox", "underline", "overbrace", "underbrace", "phantom"]
    private static let accents: [String: Character] = ["overline": "\u{305}", "bar": "\u{304}", "hat": "\u{302}", "widehat": "\u{302}", "tilde": "\u{303}", "widetilde": "\u{303}", "vec": "\u{20D7}", "overrightarrow": "\u{20D7}", "dot": "\u{307}", "ddot": "\u{308}"]
    private static let blackboard: [Character: Character] = ["R": "ℝ", "N": "ℕ", "Z": "ℤ", "Q": "ℚ", "C": "ℂ", "P": "ℙ", "E": "𝔼", "F": "𝔽"]
    private static func table(_ a: String, _ b: String) -> [Character: Character] { Dictionary(uniqueKeysWithValues: zip(a, b)) }
    private static let raised = table("0123456789+-=()abcdefghijklmnoprstuvwxyzABDEGHIJKLMNOPRTUVW′'∗*∘", "⁰¹²³⁴⁵⁶⁷⁸⁹⁺⁻⁼⁽⁾ᵃᵇᶜᵈᵉᶠᵍʰⁱʲᵏˡᵐⁿᵒᵖʳˢᵗᵘᵛʷˣʸᶻᴬᴮᴰᴱᴳᴴᴵᴶᴷᴸᴹᴺᴼᴾᴿᵀᵁⱽᵂ′'**°")
    /// A matrix is written in one line, with commas in its rows and semicolons between them.
    private static let matrices = ["matrix": "[]", "smallmatrix": "[]", "bmatrix": "[]", "pmatrix": "()", "Bmatrix": "{}", "cases": "{}", "vmatrix": "||", "Vmatrix": "‖‖"]
    private static let lowered = table("0123456789+-=()aehijklmnoprstuvxβγρφχ", "₀₁₂₃₄₅₆₇₈₉₊₋₌₍₎ₐₑₕᵢⱼₖₗₘₙₒₚᵣₛₜᵤᵥₓᵦᵧᵨᵩᵪ")
    private static let small = Set(raised.values).union(lowered.values).union("′'!.")

    /// Up to the end or to a closing bracket.
    private mutating func sequence() -> Line {
        var out: Line = []
        while i < s.count, s[i] != "}" {
            switch s[i] {
            case "\\": command(&out)
            case "{": out += group()
            case "^", "_":
                let up = s[i] == "^"; i += 1; let x = argument().tidied().filter { !$0.isSpace }, small = x.compactMap { (up ? Maths.raised : Maths.lowered)[$0.c] }
                if small.count == x.count { out += small.map { Cell($0, style) } } else { out += Line(up ? "^" : "_", style) + (x.count > 1 ? Line("(", style) + x + Line(")", style) : x) }
            case "~", " ", "\n": if out.last?.isSpace != true { out.append(Cell(" ", style)) }; i += 1
            case "=", "<", ">": var x = ""; while i < s.count, "=<>".contains(s[i]) { x.append(s[i]); i += 1 }; relate(&out, x)
            case "&":
                i += 1; let kind = inside.last ?? ""; if Maths.matrices[kind] != nil { separate(&out, ", ") } else if ["array", "tabular"].contains(kind) { out += Line("  ", style) }
            default: out += Line(String(s[i]), style); i += 1
            }
        }
        return out
    }
    private mutating func group() -> Line { i += 1; let x = sequence(); if i < s.count { i += 1 }; return x }
    /// What a command or a ^ belongs to: the next group, command or character.
    private mutating func argument() -> Line {
        while i < s.count, s[i] == " " { i += 1 }; guard i < s.count, s[i] != "}" else { return [] }
        if s[i] == "{" { return group() }; if s[i] == "\\" { var x: Line = []; command(&x); return x }; i += 1; return Line(String(s[i - 1]), style)
    }
    /// The text of a group, such as the name of an environment
    private mutating func word() -> String { guard i < s.count, s[i] == "{" else { return "" }; return group().string }

    /// A mark right after what is before it.
    private mutating func separate(_ out: inout Line, _ mark: String) { out = out.trimmingEnd() + Line(mark, style); while i < s.count, s[i] == " " || s[i] == "\n" { i += 1 } }
    /// A sign between two things. The one in "±5" belongs to the number only.
    private mutating func relate(_ out: inout Line, _ x: String) {
        while i < s.count, s[i] == " " { i += 1 }; let first = out.trimmingEnd().last.map { "([{,:+-".contains($0.c) || Maths.between.contains($0.c) } ?? true
        if !first, out.last?.isSpace == false { out.append(Cell(" ", style)) }; out += Line(x, style); if !(first && "±∓".contains(x)), i < s.count, !"^_})".contains(s[i]) { out.append(Cell(" ", style)) }
    }
    /// The name of the command that comes next.
    private var following: String { i < s.count && s[i] == "\\" ? String(s[(i + 1)...].prefix { $0.isLetter && $0.isASCII }) : "" }

    /// How many factors a part of a fraction has; nil if it is no product. "2ab" has three, and "AB", "dx" and "time" are one each.
    private static func factors(_ x: Line) -> Int? {
        var n = 0, depth = 0, word: [Character] = [], root = false
        func end() { if !word.isEmpty { n += word.count == 2 && word[0] != "d" && word.contains(where: \.isLowercase) ? 2 : 1; word = [] } }
        for (k, c) in x.map(\.c).enumerated() {
            if depth > 0 { depth += c == "(" ? 1 : c == ")" ? -1 : 0; continue }
            if c.isLetter, !small.contains(c), !root { word.append(c); continue }
            end(); if small.contains(c) || c == "∂" { continue }
            switch c {
            case "(": depth = 1; if !root, k == 0 || !"fghPE".contains(x[k - 1].c) { n += 1 }                     // f(x) is one thing
            case "√", "∛", "∜": n += 1; root = true; continue
            case _ where c.isNumber || root: if !root, k == 0 || !x[k - 1].c.isNumber && x[k - 1].c != "." { n += 1 }; if c.isNumber, k + 1 < x.count, x[k + 1].c.isNumber { continue }
            default: return nil
            }
            root = false
        }
        end(); return depth == 0 && n > 0 ? n : nil
    }

    private mutating func command(_ out: inout Line) {
        i += 1; guard i < s.count else { return }
        var name = String(s[i]); i += 1; if name.first!.isLetter { while i < s.count, s[i].isLetter, s[i].isASCII { name.append(s[i]); i += 1 } }
        func bracketed(_ x: Line) -> Line { Line("(", style) + x + Line(")", style) }
        /// Words need a space before them, as LaTeX does without.
        func add(_ x: Line) { if let a = out.last?.c, a.isLetter || a.isNumber || a == ")" { out.append(Cell(" ", style)) }; out += x }
        switch name {
        case "frac", "dfrac", "tfrac", "cfrac":
            let above = argument().tidied(), below = argument().tidied(), x = (Maths.factors(above) != nil ? above : bracketed(above)) + Line("/", style) + (Maths.factors(below) == 1 ? below : bracketed(below))
            let before = out.last?.c, after = i < s.count ? s[i] : " ", next = following
            if let c = before, c.isNumber, !Maths.small.contains(c), (above + below).allSatisfy({ $0.c.isNumber }) { out.append(Cell(" ", style)); out += x; return }                       // 2 1/3
            let touched = before.map { $0.isLetter || $0.isNumber || $0 == ")" } ?? false || after.isLetter || after.isNumber || after == "(" || Maths.symbols[next]?.first?.isLetter == true || ["sqrt", "left"].contains(next)
            out += touched ? bracketed(x) : x
        case "binom", "dbinom", "tbinom": let n = argument().tidied(), k = argument().tidied(); add(Line("C(", style) + n + Line(", ", style) + k + Line(")", style))
        case "sqrt":
            var root = "√"; if i < s.count, s[i] == "[" { let from = i + 1; while i < s.count, s[i] != "]" { i += 1 }; let n = String(s[from..<i]); i += 1; root = n == "3" ? "∛" : n == "4" ? "∜" : String(n.compactMap { Maths.raised[$0] }) + "√" }
            let x = argument().tidied(); out += Line(root, style) + (x.allSatisfy { $0.c.isNumber && !Maths.small.contains($0.c) } || x.count == 1 ? x : bracketed(x))
        case "pmod": out += Line(out.last?.isSpace ?? true ? "(mod " : " (mod ", style) + argument().tidied() + Line(")", style)
        case "begin": let kind = word(); inside.append(kind); if ["array", "tabular"].contains(kind) { _ = argument() } else if let b = Maths.matrices[kind] { out += Line(String(b.first!), style) }
        case "end": let kind = word(); _ = inside.popLast(); if let b = Maths.matrices[kind] { out = out.trimmingEnd() + Line(String(b.last!), style) }
        case "\\":
            if i < s.count, s[i] == "[" { while i < s.count, s[i] != "]" { i += 1 }; i += 1 }
            if Maths.matrices[inside.last ?? ""] != nil { separate(&out, "; "); if following == "end" { out.removeLast(2) } } else { out.append(Cell("\n", style)) }
        case ",", ";", ":", " ", ">": out.append(Cell(" ", style))
        case "quad": out += Line("  ", style)
        case "qquad": out += Line("    ", style)
        case "|": out += Line("‖", style)
        case _ where Maths.boxes.contains(name):
            var x = argument(); if name == "mathbb" { x = x.map { Cell(Maths.blackboard[$0.c] ?? $0.c, $0.style) } }; if ["boxed", "textbf", "mathbf"].contains(name) { x = x.adding(.bold) }
            if name == "operatorname" { add(x) } else { out += out.last?.isSpace == true ? Line(x.drop { $0.isSpace }) : x }
        case _ where Maths.accents[name] != nil: let x = argument(); out += x.count == 1 || name == "overline" ? x.map { Cell(Character(String($0.c) + String(Maths.accents[name]!)), $0.style) } : x
        case _ where Maths.looks.contains(name): if i < s.count, s[i] == ".", name != "displaystyle" { i += 1 }                         // \left. is no bracket at all
        case _ where Maths.names.contains(name): add(Line(name, style)); if i < s.count, s[i].isLetter || s[i].isNumber || s[i] == "\\" { out.append(Cell(" ", style)) }
        default:
            guard let x = Maths.symbols[name] else {
                out += Line(name.first!.isLetter ? "\\" + name : name, style); if name.first!.isLetter { while i < s.count, s[i] == "{" { out += Line("{", style) + group() + Line("}", style) } }; return
            }
            if name == "mid" || Maths.between.contains(x.first!) { return relate(&out, x) }
            out += Line(x, style); if !"∑∏∫∬∭∮…⋯⋮⋱∴∵✓⌋⌉⟩".contains(x), let next = s[i...].firstIndex(where: { $0 != " " }), s[next].isLetter { i = next }                                  // πr, ∂f, ∠ABC
        }
    }
}

private extension [Cell] {
    /// Without empty lines, and without spaces at the ends of lines or inside brackets.
    func tidied() -> Line {
        func plain(_ l: ArraySlice<Cell>) -> Line { let l = Line(l.drop { $0.isSpace }).trimmingEnd(); return l.indices.filter { !l[$0].isSpace || !"([{⌊⌈⟨".contains(l[$0 - 1].c) && !")]},⌋⌉⟩".contains(l[$0 + 1].c) }.map { l[$0] } }
        return Line(split { $0.c == "\n" }.map(plain).filter { !$0.isEmpty }.joined(separator: [Cell("\n")]))
    }
}
