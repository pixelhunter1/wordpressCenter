import AppKit
import ServiceManagement

enum LaunchBehavior: String, CaseIterable, Identifiable {
    case none, resume, all
    var id: String { rawValue }
    var title: String {
        switch self {
        case .none: L("Não iniciar nenhum site")
        case .resume: L("Retomar os sites que estavam a correr")
        case .all: L("Iniciar todos os sites")
        }
    }
}

enum QuitBehavior: String, CaseIterable, Identifiable {
    case stop, keep
    var id: String { rawValue }
    var title: String {
        switch self {
        case .stop: L("Parar todos os sites")
        case .keep: L("Manter os sites a correr")
        }
    }
}

/// Navegador, editor ou terminal instalado no Mac.
struct ExternalApp: Identifiable, Hashable {
    let bundleID: String
    let name: String
    var id: String { bundleID }
}

/// Preferências do utilizador (UserDefaults). Chaves usadas também com @AppStorage nas vistas.
enum Prefs {
    static let launchBehaviorKey = "launchBehavior"
    static let quitBehaviorKey = "quitBehavior"
    static let showMenuBarKey = "showMenuBar"
    static let browserKey = "browser"
    static let editorKey = "editor"
    static let terminalKey = "terminal"
    static let defaultEngineKey = "defaultEngine"
    static let defaultVersionKey = "defaultVersion"
    static let defaultPHPKey = "defaultPHP"
    static let defaultAdminUserKey = "defaultAdminUser"
    static let lastRunningSitesKey = "lastRunningSites"
    static let exportDirectoryKey = "exportDirectory"
    static let askExportLocationKey = "askExportLocation"
    static let disabledSkillsKey = "disabledSkills"
    /// Domínio do utilizador na Cloudflare para links de partilha fixos; vazio = link temporário, sem conta.
    static let shareDomainKey = "shareDomain"
    /// Secções da barra lateral abertas ou recolhidas (com muitos sites, recolhe-se a que não se está a usar).
    static let localSitesExpandedKey = "localSitesExpanded"
    static let liveSitesExpandedKey = "liveSitesExpanded"

    static let backupDailyKey = "backupDaily"
    static let backupICloudKey = "backupICloud"
    static let backupFolderKey = "backupFolder"
    static let backupExtraFoldersKey = "backupExtraFolders"
    static let backupKeySavedKey = "backupKeySaved"
    static let backupLastDateKey = "backupLastDate"
    static let backupLastAttemptKey = "backupLastAttempt"
    static let backupIssuesKey = "backupIssues"

    private static var defaults: UserDefaults { .standard }

    static var launchBehavior: LaunchBehavior { LaunchBehavior(rawValue: defaults.string(forKey: launchBehaviorKey) ?? "") ?? .none }
    static var quitBehavior: QuitBehavior { QuitBehavior(rawValue: defaults.string(forKey: quitBehaviorKey) ?? "") ?? .stop }
    static var showsMenuBar: Bool { defaults.bool(forKey: showMenuBarKey) }
    static var shareDomain: String {
        (defaults.string(forKey: shareDomainKey) ?? "").trimmingCharacters(in: .whitespaces).lowercased()
    }

    static var lastRunningSites: [UUID] {
        get { (defaults.stringArray(forKey: lastRunningSitesKey) ?? []).compactMap(UUID.init(uuidString:)) }
        set { defaults.set(newValue.map(\.uuidString), forKey: lastRunningSitesKey) }
    }

    // MARK: Backup

    /// Pasta normal dentro do iCloud Drive: quem envia e apaga na nuvem é o macOS, por isso não é preciso assinatura nem conta na app.
    static let iCloudBackups = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/WP Center Backups")
    static var hasICloudDrive: Bool { FileManager.default.fileExists(atPath: iCloudBackups.deletingLastPathComponent().path) }

    static var backupDaily: Bool { defaults.bool(forKey: backupDailyKey) }
    static var backupDestinations: [URL] {
        (defaults.bool(forKey: backupICloudKey) ? [iCloudBackups] : [])
            + (defaults.string(forKey: backupFolderKey)?.nonEmpty.map { [URL(fileURLWithPath: $0)] } ?? [])
    }
    static var backupExtraFolders: [URL] {
        get { (defaults.stringArray(forKey: backupExtraFoldersKey) ?? []).map { URL(fileURLWithPath: $0) } }
        set { defaults.set(newValue.map(\.path), forKey: backupExtraFoldersKey) }
    }
    static var backupLastDate: Date? {
        get { defaults.object(forKey: backupLastDateKey) as? Date }
        set { defaults.set(newValue, forKey: backupLastDateKey) }
    }
    static var backupLastAttempt: Date? {
        get { defaults.object(forKey: backupLastAttemptKey) as? Date }
        set { defaults.set(newValue, forKey: backupLastAttemptKey) }
    }
    /// O que correu mal na última cópia; vazio se ficou completa.
    static var backupIssues: [String] {
        get { defaults.stringArray(forKey: backupIssuesKey) ?? [] }
        set { defaults.set(newValue, forKey: backupIssuesKey) }
    }

    /// As preferências que fazem sentido noutro Mac. As do backup ficam de fora: lá ainda não há chave nem destinos confirmados.
    private static let portableKeys = [launchBehaviorKey, quitBehaviorKey, showMenuBarKey, browserKey, editorKey, terminalKey, defaultEngineKey,
                                       defaultVersionKey, defaultPHPKey, defaultAdminUserKey, askExportLocationKey, disabledSkillsKey, shareDomainKey]
    static var portable: [String: Any] {
        Dictionary(uniqueKeysWithValues: portableKeys.compactMap { key in defaults.object(forKey: key).map { (key, $0) } })
    }

    /// Só preenche o que ainda não foi escolhido neste Mac.
    static func addMissing(_ saved: [String: Any]) {
        for key in portableKeys where defaults.object(forKey: key) == nil {
            if let value = saved[key] { defaults.set(value, forKey: key) }
        }
    }

    // MARK: Habilidades

    /// Guardam-se as desligadas, para que habilidades novas venham ligadas.
    static var enabledSkills: Set<String> {
        Set(AgentSkill.all.map(\.id)).subtracting(defaults.stringArray(forKey: disabledSkillsKey) ?? [])
    }

    static func setSkill(_ id: String, enabled: Bool) {
        var disabled = Set(defaults.stringArray(forKey: disabledSkillsKey) ?? [])
        if enabled { disabled.remove(id) } else { disabled.insert(id) }
        defaults.set(disabled.sorted(), forKey: disabledSkillsKey)
    }

    // MARK: Exportações

    /// Pasta das exportações para o cPanel: Descargas por omissão.
    static var exportDirectory: URL {
        get {
            defaults.string(forKey: exportDirectoryKey).map { URL(fileURLWithPath: $0) }
                ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        }
        set { defaults.set(newValue.path, forKey: exportDirectoryKey) }
    }

    static var asksExportLocation: Bool { defaults.bool(forKey: askExportLocationKey) }

    // MARK: Novos sites

    /// Motor e versão por omissão (p.ex. os do servidor cPanel do utilizador).
    static var defaultPHP: String {
        let version = defaults.string(forKey: defaultPHPKey) ?? PHPVersions.bundled
        return PHPVersions.all.contains(version) ? version : PHPVersions.bundled
    }

    static var defaultDatabase: DatabaseConfig {
        var db = DatabaseConfig()
        if let engine = DatabaseEngine(rawValue: defaults.string(forKey: defaultEngineKey) ?? ""), engine.isAvailable {
            db.engine = engine
            db.targetVersion = engine.defaultVersion
        }
        if let version = defaults.string(forKey: defaultVersionKey), db.engine.cpanelVersions.contains(version) {
            db.targetVersion = version
        }
        return db
    }

    /// nil quando o utilizador não definiu nenhum.
    static var customAdminUser: String? {
        let user = defaults.string(forKey: defaultAdminUserKey)?.trimmingCharacters(in: .whitespaces) ?? ""
        return user.isEmpty ? nil : user
    }

    // MARK: Aplicações

    /// Só aparecem os instalados. Os de IA abrem a pasta como projeto (o Claude no separador Code, o ChatGPT no Codex).
    static let knownEditors = [
        ExternalApp(bundleID: "com.microsoft.VSCode", name: "Visual Studio Code"),
        ExternalApp(bundleID: "com.todesktop.230313mzl4w4u92", name: "Cursor"),
        ExternalApp(bundleID: "com.exafunction.windsurf", name: "Windsurf"),
        ExternalApp(bundleID: "com.google.antigravity", name: "Antigravity"),
        ExternalApp(bundleID: "dev.kiro.desktop", name: "Kiro"),
        ExternalApp(bundleID: "com.anthropic.claudefordesktop", name: "Claude"),
        ExternalApp(bundleID: "com.openai.codex", name: "ChatGPT (Codex)"),
        ExternalApp(bundleID: "dev.zed.Zed", name: "Zed"),
        ExternalApp(bundleID: "com.sublimetext.4", name: "Sublime Text"),
        ExternalApp(bundleID: "com.jetbrains.PhpStorm", name: "PhpStorm"),
        ExternalApp(bundleID: "com.panic.Nova", name: "Nova"),
    ]
    static let knownTerminals = [
        ExternalApp(bundleID: "com.apple.Terminal", name: "Terminal"),
        ExternalApp(bundleID: "com.googlecode.iterm2", name: "iTerm"),
        ExternalApp(bundleID: "dev.warp.Warp-Stable", name: "Warp"),
        ExternalApp(bundleID: "com.mitchellh.ghostty", name: "Ghostty"),
    ]

    static func installed(_ apps: [ExternalApp]) -> [ExternalApp] {
        apps.filter { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0.bundleID) != nil }
    }

    /// Todos os navegadores que o macOS conhece para abrir páginas web.
    static var browsers: [ExternalApp] {
        var seen = Set<String>()
        return NSWorkspace.shared.urlsForApplications(toOpen: URL(string: "https://wordpress.org")!).compactMap { url in
            guard let id = Bundle(url: url)?.bundleIdentifier, seen.insert(id).inserted else { return nil }
            return ExternalApp(bundleID: id, name: FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: ""))
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static var preferredEditor: ExternalApp? {
        let editors = installed(knownEditors)
        return editors.first { $0.bundleID == defaults.string(forKey: editorKey) } ?? editors.first
    }

    /// Abre com a aplicação escolhida; sem escolha (ou se já não existir), usa a predefinição do sistema.
    private static func open(_ urls: [URL], with bundleID: String?) {
        if let bundleID, !bundleID.isEmpty, let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        } else {
            urls.forEach { NSWorkspace.shared.open($0) }
        }
    }

    static func openInBrowser(_ url: URL) { open([url], with: defaults.string(forKey: browserKey)) }
    static func openInTerminal(_ folder: URL) { open([folder], with: defaults.string(forKey: terminalKey) ?? "com.apple.Terminal") }
    static func openInEditor(_ folder: URL) {
        // Uma pasta aberta no Claude vai para o Cowork; este é o link do "New Claude Code Session Here" do Finder.
        if preferredEditor?.bundleID == "com.anthropic.claudefordesktop",
           let path = folder.path.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
           let url = URL(string: "claude://code/new?folder=\(path)") {
            NSWorkspace.shared.open(url)
            return
        }
        open([folder], with: preferredEditor?.bundleID)
    }

    // MARK: Abrir ao iniciar sessão

    static var opensAtLogin: Bool { SMAppService.mainApp.status == .enabled }
    static var loginNeedsApproval: Bool { SMAppService.mainApp.status == .requiresApproval }

    static func setOpensAtLogin(_ on: Bool) throws {
        if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
    }
}
