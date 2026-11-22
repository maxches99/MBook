import Foundation

/// Декодирование сущностей. XML-набор плюс весь именованный набор HTML 4: в EPUB они
/// встречаются без объявления в DTD, и валидатор бы на них ругался, а читателю всё равно.
/// Нераспознанная сущность остаётся в тексте как есть.
public enum Entities {
    static let named: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'",
        "nbsp": "\u{00A0}", "ndash": "–", "mdash": "—", "hellip": "…",
        "laquo": "«", "raquo": "»", "ldquo": "\u{201C}", "rdquo": "\u{201D}",
        "lsquo": "\u{2018}", "rsquo": "\u{2019}", "bdquo": "„", "sbquo": "‚",
        "copy": "©", "reg": "®", "trade": "™", "deg": "°", "plusmn": "±",
        "times": "×", "divide": "÷", "frac12": "½", "middot": "·", "bull": "•",
        "dagger": "†", "Dagger": "‡", "prime": "′", "Prime": "″", "shy": "\u{00AD}",
        "ensp": "\u{2002}", "emsp": "\u{2003}", "thinsp": "\u{2009}", "euro": "€",
        "pound": "£", "sect": "§", "para": "¶", "larr": "←", "rarr": "→",
        // Остальной набор HTML 4: латиница с диакритикой, греческий, математика, стрелки.
        "AElig": "\u{00C6}", "Aacute": "\u{00C1}", "Acirc": "\u{00C2}", "Agrave": "\u{00C0}", "Alpha": "\u{0391}",
        "Aring": "\u{00C5}", "Atilde": "\u{00C3}", "Auml": "\u{00C4}", "Beta": "\u{0392}", "Ccedil": "\u{00C7}",
        "Chi": "\u{03A7}", "Delta": "\u{0394}", "ETH": "\u{00D0}", "Eacute": "\u{00C9}", "Ecirc": "\u{00CA}",
        "Egrave": "\u{00C8}", "Epsilon": "\u{0395}", "Eta": "\u{0397}", "Euml": "\u{00CB}", "Gamma": "\u{0393}",
        "Iacute": "\u{00CD}", "Icirc": "\u{00CE}", "Igrave": "\u{00CC}", "Iota": "\u{0399}", "Iuml": "\u{00CF}",
        "Kappa": "\u{039A}", "Lambda": "\u{039B}", "Mu": "\u{039C}", "Ntilde": "\u{00D1}", "Nu": "\u{039D}",
        "OElig": "\u{0152}", "Oacute": "\u{00D3}", "Ocirc": "\u{00D4}", "Ograve": "\u{00D2}", "Omega": "\u{03A9}",
        "Omicron": "\u{039F}", "Oslash": "\u{00D8}", "Otilde": "\u{00D5}", "Ouml": "\u{00D6}", "Phi": "\u{03A6}",
        "Pi": "\u{03A0}", "Psi": "\u{03A8}", "Rho": "\u{03A1}", "Scaron": "\u{0160}", "Sigma": "\u{03A3}",
        "THORN": "\u{00DE}", "Tau": "\u{03A4}", "Theta": "\u{0398}", "Uacute": "\u{00DA}", "Ucirc": "\u{00DB}",
        "Ugrave": "\u{00D9}", "Upsilon": "\u{03A5}", "Uuml": "\u{00DC}", "Xi": "\u{039E}", "Yacute": "\u{00DD}",
        "Yuml": "\u{0178}", "Zeta": "\u{0396}", "aacute": "\u{00E1}", "acirc": "\u{00E2}", "acute": "\u{00B4}",
        "aelig": "\u{00E6}", "agrave": "\u{00E0}", "alefsym": "\u{2135}", "alpha": "\u{03B1}", "and": "\u{2227}",
        "ang": "\u{2220}", "aring": "\u{00E5}", "asymp": "\u{2248}", "atilde": "\u{00E3}", "auml": "\u{00E4}",
        "beta": "\u{03B2}", "brvbar": "\u{00A6}", "cap": "\u{2229}", "ccedil": "\u{00E7}", "cedil": "\u{00B8}",
        "cent": "\u{00A2}", "chi": "\u{03C7}", "circ": "\u{02C6}", "clubs": "\u{2663}", "cong": "\u{2245}",
        "crarr": "\u{21B5}", "cup": "\u{222A}", "curren": "\u{00A4}", "dArr": "\u{21D3}", "darr": "\u{2193}",
        "delta": "\u{03B4}", "diams": "\u{2666}", "eacute": "\u{00E9}", "ecirc": "\u{00EA}", "egrave": "\u{00E8}",
        "empty": "\u{2205}", "epsilon": "\u{03B5}", "equiv": "\u{2261}", "eta": "\u{03B7}", "eth": "\u{00F0}",
        "euml": "\u{00EB}", "exist": "\u{2203}", "fnof": "\u{0192}", "forall": "\u{2200}", "frac14": "\u{00BC}",
        "frac34": "\u{00BE}", "frasl": "\u{2044}", "gamma": "\u{03B3}", "ge": "\u{2265}", "hArr": "\u{21D4}",
        "harr": "\u{2194}", "hearts": "\u{2665}", "iacute": "\u{00ED}", "icirc": "\u{00EE}", "iexcl": "\u{00A1}",
        "igrave": "\u{00EC}", "image": "\u{2111}", "infin": "\u{221E}", "int": "\u{222B}", "iota": "\u{03B9}",
        "iquest": "\u{00BF}", "isin": "\u{2208}", "iuml": "\u{00EF}", "kappa": "\u{03BA}", "lArr": "\u{21D0}",
        "lambda": "\u{03BB}", "lang": "\u{2329}", "lceil": "\u{2308}", "le": "\u{2264}", "lfloor": "\u{230A}",
        "lowast": "\u{2217}", "loz": "\u{25CA}", "lrm": "\u{200E}", "lsaquo": "\u{2039}", "macr": "\u{00AF}",
        "micro": "\u{00B5}", "minus": "\u{2212}", "mu": "\u{03BC}", "nabla": "\u{2207}", "ne": "\u{2260}",
        "ni": "\u{220B}", "not": "\u{00AC}", "notin": "\u{2209}", "nsub": "\u{2284}", "ntilde": "\u{00F1}",
        "nu": "\u{03BD}", "oacute": "\u{00F3}", "ocirc": "\u{00F4}", "oelig": "\u{0153}", "ograve": "\u{00F2}",
        "oline": "\u{203E}", "omega": "\u{03C9}", "omicron": "\u{03BF}", "oplus": "\u{2295}", "or": "\u{2228}",
        "ordf": "\u{00AA}", "ordm": "\u{00BA}", "oslash": "\u{00F8}", "otilde": "\u{00F5}", "otimes": "\u{2297}",
        "ouml": "\u{00F6}", "part": "\u{2202}", "permil": "\u{2030}", "perp": "\u{22A5}", "phi": "\u{03C6}",
        "pi": "\u{03C0}", "piv": "\u{03D6}", "prod": "\u{220F}", "prop": "\u{221D}", "psi": "\u{03C8}",
        "rArr": "\u{21D2}", "radic": "\u{221A}", "rang": "\u{232A}", "rceil": "\u{2309}", "real": "\u{211C}",
        "rfloor": "\u{230B}", "rho": "\u{03C1}", "rlm": "\u{200F}", "rsaquo": "\u{203A}", "scaron": "\u{0161}",
        "sdot": "\u{22C5}", "sigma": "\u{03C3}", "sigmaf": "\u{03C2}", "sim": "\u{223C}", "spades": "\u{2660}",
        "sub": "\u{2282}", "sube": "\u{2286}", "sum": "\u{2211}", "sup": "\u{2283}", "sup1": "\u{00B9}",
        "sup2": "\u{00B2}", "sup3": "\u{00B3}", "supe": "\u{2287}", "szlig": "\u{00DF}", "tau": "\u{03C4}",
        "there4": "\u{2234}", "theta": "\u{03B8}", "thetasym": "\u{03D1}", "thorn": "\u{00FE}", "tilde": "\u{02DC}",
        "uArr": "\u{21D1}", "uacute": "\u{00FA}", "uarr": "\u{2191}", "ucirc": "\u{00FB}", "ugrave": "\u{00F9}",
        "uml": "\u{00A8}", "upsih": "\u{03D2}", "upsilon": "\u{03C5}", "uuml": "\u{00FC}", "weierp": "\u{2118}",
        "xi": "\u{03BE}", "yacute": "\u{00FD}", "yen": "\u{00A5}", "yuml": "\u{00FF}", "zeta": "\u{03B6}",
        "zwj": "\u{200D}", "zwnj": "\u{200C}",
    ]

    public static func decode(_ input: String) -> String {
        // По байтам, а не по графемам: проверка идёт на каждом текстовом узле книги.
        guard input.utf8.contains(UInt8(ascii: "&")) else { return input }
        var result = ""
        result.reserveCapacity(input.count)
        var rest = Substring(input)

        while let ampersand = rest.firstIndex(of: "&") {
            result += rest[rest.startIndex..<ampersand]
            let afterAmpersand = rest.index(after: ampersand)
            guard let semicolon = rest[afterAmpersand...].firstIndex(of: ";"),
                  rest.distance(from: afterAmpersand, to: semicolon) <= 10,
                  let decoded = decodeEntity(String(rest[afterAmpersand..<semicolon]))
            else {
                result.append("&")
                rest = rest[afterAmpersand...]
                continue
            }
            result += decoded
            rest = rest[rest.index(after: semicolon)...]
        }
        result += rest
        return result
    }

    private static func decodeEntity(_ body: String) -> String? {
        if body.hasPrefix("#") {
            let digits = body.dropFirst()
            let value: UInt32?
            if digits.hasPrefix("x") || digits.hasPrefix("X") {
                value = UInt32(digits.dropFirst(), radix: 16)
            } else {
                value = UInt32(digits)
            }
            guard let value, let scalar = Unicode.Scalar(value) else { return nil }
            return String(Character(scalar))
        }
        return named[body]
    }
}
