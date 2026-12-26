import Foundation

extension String {
    /// The text's lines as `grep`, editors and the index count them: split at
    /// every line feed, with the carriage return of a CRLF ending left out.
    ///
    /// Not `split(separator: "\n")`: to Swift `"\r\n"` is one `Character`,
    /// which is not `"\n"`, so a file saved with CRLF endings came back as a
    /// single line — the prompt's name search counted one hit for the whole
    /// file, and a function body taken by the index's line numbers was not
    /// found at all.
    func sourceLines() -> [Substring] {
        utf8.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).map { line in
            Substring(line.last == UInt8(ascii: "\r") ? line.dropLast() : line)
        }
    }

    /// `sourceLines()` with secret values masked while the text is still whole.
    /// A line number put in front, a cut at a length cap or a slice without its
    /// `BEGIN` line each hide a secret's shape from `SecretMasker`, so whatever
    /// is numbered, cut or sliced must come from these lines. The masker keeps
    /// the line count; should it ever not, each line is masked alone.
    func maskedSourceLines() -> [Substring] {
        let lines = sourceLines()
        let (safe, count) = SecretMasker.mask(self)
        guard count > 0 else { return lines }
        let masked = safe.sourceLines()
        return masked.count == lines.count ? masked : lines.map { Substring(SecretMasker.masked(String($0))) }
    }
}
