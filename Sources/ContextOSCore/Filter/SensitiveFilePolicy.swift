import Foundation

/// Conservative filename protection, independent of a project's ignore rules.
/// This is not a detector for secrets embedded inside otherwise allowed source.
public enum SensitiveFilePolicy {
    private static let names: Set<String> = [
        ".env", ".envrc", ".netrc", ".npmrc", ".pypirc", "id_rsa", "id_dsa",
        "id_ecdsa", "id_ed25519", "credentials", "credentials.json", "credentials.yml",
        "credentials.yaml", "auth.json", "token.json", "tokens.json", "secrets.json",
        "secrets.yml", "secrets.yaml", "secrets.toml", "secrets.ini",
        "application_default_credentials.json", ".git-credentials", ".dockercfg", ".pgpass", ".htpasswd",
        ".vault-token", ".boto", ".s3cfg", ".dev.vars", "terraform.tfstate", "terraform.tfstate.backup",
        "kubeconfig", "wp-config.php",
        "secret.json", "secret.yml", "secret.yaml", "secret.toml", "secret.ini",
        "env.production", "env.prod", "env.staging", "env.local"
    ]
    private static let suffixes = [".pem", ".key", ".p12", ".pfx", ".jks", ".keystore", ".mobileprovision", ".env",
                                   ".p8", ".gpg", ".kdbx", ".ovpn", ".tfvars", ".keychain", ".keychain-db", ".ppk",
                                   ".tfstate", ".tfstate.backup", ".tfvars.json"]
    private static let directories: Set<String> = [".ssh", ".aws", ".gnupg", ".contextos-backups",
                                           ".kube", ".docker", ".azure", ".terraform", ".password-store"]

    public static func isSensitivePath(_ path: String) -> Bool {
        let parts = path.replacingOccurrences(of: "\\", with: "/").lowercased().split(separator: "/").map(String.init)
        if parts.contains(where: { directories.contains($0) }) { return true }
        guard let name = parts.last else { return false }
        // `.env.production`, `.env-production`, `.env_local`.
        if [".env.", ".env-", ".env_"].contains(where: { name.hasPrefix($0) }) { return true }
        // Google's OAuth client download: `client_secret_<id>.json`.
        if name.hasSuffix(".json"), name.hasPrefix("client_secret") || name.hasPrefix("client-secret") { return true }
        if names.contains(name) || suffixes.contains(where: { name.hasSuffix($0) }) { return true }
        if ["json", "yaml", "yml", "toml", "ini", "conf", "txt"].contains((name as NSString).pathExtension) {
            return name.hasPrefix("service-account") || name.hasPrefix("service_account")
                || name.hasSuffix("-credentials.json") || name.hasSuffix("_credentials.json")
                || name.hasPrefix("secrets.")
        }
        return false
    }

    /// A project folder is refused only for a credential *directory* on its
    /// path. The file names above say nothing about a folder: `credentials/` or
    /// `shop.env/` is an ordinary project or module.
    static func isSensitiveRoot(_ root: URL) -> Bool {
        root.path.lowercased().split(separator: "/").contains { directories.contains(String($0)) }
    }

    private static let referenceToken = try! NSRegularExpression(pattern: #"[^\s\"'<>`,;:()\[\]{}=]+"#)
    private static let asciiRun = try! NSRegularExpression(pattern: #"[\x21-\x7E]+"#)

    /// Do not echo excluded filenames from a request into MCP diagnostics or
    /// persist them in the local usage log. No original contents are logged.
    public static func redactingReferences(in text: String) -> String {
        let ns = text as NSString
        var result = text
        for match in referenceToken.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            guard let length = sensitiveLength(of: ns.substring(with: match.range)),
                  let range = Range(NSRange(location: match.range.location, length: length), in: result) else { continue }
            result.replaceSubrange(range, with: "[민감 파일]")
        }
        return result
    }

    /// How much of `token`, from its start, names a sensitive file; nil when
    /// none does. A particle or punctuation written against the name
    /// (`.env를`, `credentials.json.`) is not part of it.
    private static func sensitiveLength(of token: String) -> Int? {
        func names(_ text: String) -> Bool {
            isSensitivePath(text.trimmingCharacters(in: CharacterSet(charactersIn: "@*#&|!")))
        }
        func ending(_ text: String) -> String {
            var text = text
            while let last = text.last, ".?!~…。*|&#".contains(last) { text.removeLast() }
            return text
        }
        let ns = token as NSString
        for run in asciiRun.matches(in: token, range: NSRange(location: 0, length: ns.length)).reversed() {
            let name = ending(ns.substring(with: run.range))
            if !name.isEmpty, names(name) { return run.range.location + name.utf16.count }
        }
        // A name with other letters inside it (`service-account-운영.json`).
        let whole = ending(token)
        return names(whole) ? whole.utf16.count : nil
    }
}
