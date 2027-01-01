import Foundation

extension ZipArchive {
    /// Unflagged names can be UTF-8 too. Fall back to the original ZIP character set
    /// only when the bytes are not valid UTF-8 and bit 11 does not require it.
    static func decodeName(_ bytes: Data, flags: UInt16) throws -> String {
        if let name = String(data: bytes, encoding: .utf8) { return name }
        guard flags & 0x0800 == 0 else { throw ReadError.notAnArchive }
        var name = String.UnicodeScalarView()
        for byte in bytes {
            name.append(byte < 128 ? Unicode.Scalar(byte) : cp437[Int(byte) - 128])
        }
        return String(name)
    }

    // The upper half of IBM code page 437, indexed by byte. The lower half is ASCII.
    private static let cp437 = Array((
        "ÇüéâäàåçêëèïîìÄÅÉæÆôöòûùÿÖÜ¢£¥₧ƒ" +
        "áíóúñÑªº¿⌐¬½¼¡«»░▒▓│┤╡╢╖╕╣║╗╝╜╛┐" +
        "└┴┬├─┼╞╟╚╔╩╦╠═╬╧╨╤╥╙╘╒╓╫╪┘┌█▄▌▐▀" +
        "αßΓπΣσµτΦΘΩδ∞φε∩≡±≥≤⌠⌡÷≈°∙·√ⁿ²■\u{00a0}"
    ).unicodeScalars)
}
