import Foundation

extension ModuleConfiguration {
    /// Reads only indexed root config files, bounded, through the no-follow
    /// access layer. A missing or unparseable file contributes nothing.
    static func load(access: ProjectFileAccess, indexed: (String) -> Bool) -> ModuleConfiguration {
        var configuration = ModuleConfiguration.none
        for name in typeScriptFiles where indexed(name) {
            guard let data = try? access.read(name, maximumBytes: maximumBytes), let parsed = typeScript(data) else { continue }
            configuration.baseURL = parsed.baseURL
            configuration.aliases = parsed.aliases
            break
        }
        if indexed("go.mod"), let data = try? access.read("go.mod", maximumBytes: maximumBytes),
           let text = String(data: data, encoding: .utf8) {
            configuration.goModule = goModule(text)
        }
        return configuration
    }
}
