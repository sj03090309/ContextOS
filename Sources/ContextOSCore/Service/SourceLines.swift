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
}
