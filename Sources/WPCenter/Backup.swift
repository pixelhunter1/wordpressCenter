import CryptoKit
import Foundation

/// Backup completo da WP Center, para recuperar tudo noutro Mac: uma imagem de disco do macOS cifrada (AES-256) com
/// - `sites/<id>/`: a exportação de cada site (`exportForWPCenter`) e o seu wp-config.php, que a exportação não leva;
/// - `pastas/`: o resto da pasta dos sites e as pastas extra escolhidas nas Definições;
/// - `live-sites.json`, `skills/`, `preferencias.plist`, `backup.json` (o índice) e a própria app.
/// A imagem abre-se também no Finder, só com a chave, se a app faltar.
/// Os destinos são pastas normais: no iCloud Drive quem envia e apaga na nuvem é o macOS.
struct BackupManifest: Codable {
    struct SiteEntry: Codable, Identifiable {
        let site: Site
        /// Pasta dentro do backup, com o .zip do site e o wp-config.php.
        let directory: String
        let archive: String
        var id: UUID { site.id }
    }
    struct FolderEntry: Codable {
        let path: String
        let archive: String
        /// Estava dentro da pasta dos sites: volta para lá, mesmo que noutro Mac fique noutro sítio.
        let besideSites: Bool
    }

    var format = 1
    var app = Runtime.appVersion
    let date: Date
    var sites: [SiteEntry] = []
    var folders: [FolderEntry] = []
    /// O que devia ter entrado e falhou: a cópia é incompleta e não substitui a anterior.
    var problems: [String] = []
    /// Avisos que não tornam a cópia incompleta (p.ex. o disco externo desligado).
    var notes: [String] = []
}

@MainActor
final class BackupCenter: ObservableObject {
    static let shared = BackupCenter(store: .shared, live: .shared)

    /// O que está a fazer agora; nil quando está parado.
    @Published private(set) var step: String?
    var isBusy: Bool { step != nil }

    private let store: SiteStore
    private let live: LiveStore
    /// Pastas temporárias com uma imagem montada, para as soltar se a app sair a meio.
    private var mounted: Set<URL> = []

    init(store: SiteStore, live: LiveStore) {
        self.store = store
        self.live = live
    }

    // MARK: Chave

    /// Num ficheiro 0600 e não no Porta-chaves, como as outras palavras-passe (ver `LiveStore.password`): a app é assinada
    /// ad hoc e a cópia diária não pode ficar à espera de uma autorização do macOS.
    private var keyFile: URL { store.storage.appendingPathComponent("backup-key") }

    var key: String? {
        (try? String(contentsOf: keyFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
    }

    func saveKey(_ key: String) throws {
        try FileManager.default.createDirectory(at: store.storage, withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: keyFile.path, contents: Data(key.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw AppError("Não foi possível guardar a chave do backup.")
        }
        objectWillChange.send()
    }

    /// 24 caracteres em grupos de 4, sem os que se confundem: fácil de copiar à mão para um papel.
    nonisolated static func newKey() -> String {
        let chars = Array("abcdefghjkmnpqrstuvwxyz23456789")
        var rng = SystemRandomNumberGenerator()
        return (0..<6).map { _ in String((0..<4).map { _ in chars.randomElement(using: &rng)! }) }.joined(separator: "-")
    }

    // MARK: Ficheiros

    struct Copy: Identifiable {
        let url: URL
        let name: Name
        let bytes: Int64
        /// Só no iCloud: falso enquanto o macOS ainda está a enviar.
        let uploaded: Bool?
        var id: URL { url }
    }

    /// `WP Center 2026-12-26 14.05.09 [a1b2c3].sparseimage`. As letras identificam a chave: um Mac acabado de instalar, com outra
    /// chave, nunca apaga a cópia que ainda pode ser precisa para o restaurar.
    struct Name: Equatable {
        let stamp: String, keyID: String, complete: Bool

        var file: String { "WP Center \(stamp) [\(keyID)]\(complete ? "" : " incompleto").sparseimage" }

        init(date: Date, key: String, complete: Bool) {
            stamp = Self.formatter.string(from: date)
            keyID = SHA256.hash(data: Data("wpcenter-backup:\(key)".utf8)).prefix(3).map { String(format: "%02x", $0) }.joined()
            self.complete = complete
        }

        init?(file: String) {
            guard let match = file.wholeMatch(of: #/WP Center (\d{4}-\d{2}-\d{2} \d{2}\.\d{2}\.\d{2}) \[([0-9a-f]{6})\]( incompleto)?\.sparseimage/#)
            else { return nil }
            (stamp, keyID, complete) = (String(match.1), String(match.2), match.3 == nil)
        }

        var date: Date? { Self.formatter.date(from: stamp) }

        private static let formatter: DateFormatter = {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyy-MM-dd HH.mm.ss"
            return f
        }()
    }

    nonisolated static func copies(in directory: URL) -> [Copy] {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .isUbiquitousItemKey, .ubiquitousItemIsUploadedKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))) ?? []
        return files.compactMap { url in
            guard let name = Name(file: url.lastPathComponent) else { return nil }
            let values = try? url.resourceValues(forKeys: keys)
            return Copy(url: url, name: name, bytes: Int64(values?.fileSize ?? 0),
                        uploaded: values?.isUbiquitousItem == true ? values?.ubiquitousItemIsUploaded : nil)
        }
        .sorted { $0.name.stamp > $1.name.stamp }
    }

    /// O que a cópia `newest` substitui: as mais antigas feitas com a mesma chave. Uma incompleta só substitui outras
    /// incompletas, para a última cópia boa nunca se perder.
    nonisolated static func replaced(by newest: Name, in names: [Name]) -> [Name] {
        names.filter { $0.keyID == newest.keyID && $0.stamp < newest.stamp && (newest.complete || !$0.complete) }
    }

    /// As cópias que já se podem apagar. No iCloud (`needsUpload`) uma cópia só substitui as anteriores depois de o macOS confirmar
    /// que a enviou: antes disso, a única que sobrevive à perda do Mac ainda é a anterior.
    nonisolated static func disposable(_ copies: [Copy], keyID: String, needsUpload: Bool) -> [Copy] {
        let names = copies.map(\.name)
        let gone = copies.filter { $0.name.keyID == keyID && (!needsUpload || $0.uploaded == true) }.flatMap { replaced(by: $0.name, in: names) }
        return copies.filter { gone.contains($0.name) }
    }

    /// Chamado no fim de cada backup e, para o iCloud, de minuto a minuto até a cópia nova estar enviada.
    private nonisolated static func prune(_ directory: URL, key: String) throws {
        let keyID = Name(date: Date(), key: key, complete: true).keyID
        let needsUpload = directory.resolvingSymlinksInPath().path.contains("/Library/Mobile Documents/")
        for old in disposable(copies(in: directory), keyID: keyID, needsUpload: needsUpload) { try FileManager.default.removeItem(at: old.url) }
    }

    // MARK: Fazer

    struct Result {
        var files: [URL] = []
        var bytes: Int64 = 0
        var manifest: BackupManifest
        /// Destinos onde não foi possível guardar (os outros ficaram feitos).
        var failures: [String] = []
    }

    /// Com as opções das Definições. Guarda o resultado para o ecrã e para a cópia diária.
    @discardableResult
    func runWithPreferences() async throws -> Result {
        Prefs.backupLastAttempt = Date()
        let result: Result
        do {
            guard let key else { throw AppError("Crie primeiro a chave do backup em Definições → Backup.") }
            result = try await run(to: Prefs.backupDestinations, key: key, sitesDirectory: SiteStore.defaultDirectory,
                                   extraFolders: Prefs.backupExtraFolders, preferences: Prefs.portable)
        } catch {
            Prefs.backupIssues = [error.localizedDescription]
            throw error
        }
        let failures = result.manifest.problems + result.failures
        Prefs.backupIssues = failures + result.manifest.notes
        Prefs.backupLastDate = result.manifest.date
        if !failures.isEmpty { throw AppError("O backup ficou incompleto:\n\(failures.joined(separator: "\n"))") }
        return result
    }

    /// Faz a cópia numa pasta temporária, confirma que se lê e só depois a põe em cada destino e apaga a que ela substitui.
    func run(to destinations: [URL], key: String, sitesDirectory: URL, extraFolders: [URL] = [], preferences: [String: Any] = [:],
             date: Date = Date()) async throws -> Result {
        guard !isBusy else { throw AppError("Já está um backup em curso.") }
        guard !store.sites.isEmpty else { throw AppError("Ainda não há sites para guardar.") }
        guard !destinations.isEmpty else { throw AppError("Escolha onde guardar o backup em Definições → Backup.") }
        step = L("A preparar…")
        defer { step = nil }
        let lock = try lockBackups()
        defer { Darwin.close(lock) }
        // Sem isto o Mac podia adormecer a meio, ou o macOS abrandar a app em segundo plano.
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Backup")
        defer { ProcessInfo.processInfo.endActivity(activity) }

        // Antes de copiar gigabytes: há pelo menos um destino disponível?
        let ready = destinations.filter { Self.prepare($0) }
        guard !ready.isEmpty else {
            throw AppError("Nenhum destino do backup está disponível: \(destinations.map(\.path).joined(separator: ", "))")
        }
        Self.removeLeftovers()
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("wpcenter-backup-\(UUID().uuidString)")
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        mounted.insert(scratch)
        defer { try? fm.removeItem(at: scratch); mounted.remove(scratch) } // só a pasta temporária criada aqui

        let others = try Self.looseItems(in: sitesDirectory, sites: store.sites)
        try await Self.requireSpace(for: store.sites.map(\.folder) + others + extraFolders + [Runtime.appBundle.bundleURL], at: scratch)

        let image = scratch.appendingPathComponent("backup.sparseimage"), mount = scratch.appendingPathComponent("imagem")
        try await Self.hdiutil(["create", "-quiet", "-type", "SPARSE", "-encryption", "AES-256", "-stdinpass", "-size", "1t",
                                "-fs", "APFS", "-volname", "WP Center Backup", image.path], key: key)
        try await Self.attach(image, at: mount, key: key)
        let servers = Set(store.databaseServers.keys)
        let manifest: BackupManifest
        do {
            manifest = try await fill(mount, others: others, extraFolders: extraFolders, preferences: preferences, date: date)
            store.stopIdleServers(startedAfter: servers)
            try await Self.detach(mount)
        } catch {
            store.stopIdleServers(startedAfter: servers)
            try? await Self.detach(mount)
            throw error
        }

        step = L("A verificar a cópia…")
        try await Self.attach(image, at: mount, key: key, readOnly: true)
        do { try await Self.verify(manifest, in: mount) } catch { try? await Self.detach(mount); throw error }
        try await Self.detach(mount)

        step = L("A guardar a cópia…")
        var result = Result(bytes: Int64((try? image.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0), manifest: manifest)
        let name = Name(date: date, key: key, complete: manifest.problems.isEmpty)
        for directory in destinations {
            guard ready.contains(directory) else { // só um aviso: ficou guardado no outro destino
                result.manifest.notes.append(L("\(directory.path) não está disponível (disco desligado?)."))
                continue
            }
            do {
                result.files.append(try await Self.place(image, in: directory, as: name))
            } catch {
                result.failures.append("\(directory.path): \(error.localizedDescription)")
            }
        }
        guard !result.files.isEmpty else { throw AppError(verbatim: result.failures.joined(separator: "\n")) }
        for file in result.files { // a cópia nova está guardada: não conseguir apagar a antiga é só um aviso
            do { try Self.prune(file.deletingLastPathComponent(), key: key) } catch {
                result.manifest.notes.append(L("Não foi possível apagar a cópia anterior: \(error.localizedDescription)"))
            }
        }
        return result
    }

    /// Escreve tudo na imagem montada. Um site que falhe não impede os outros: fica em `problems`.
    private func fill(_ mount: URL, others: [URL], extraFolders: [URL], preferences: [String: Any], date: Date) async throws -> BackupManifest {
        let fm = FileManager.default
        var manifest = BackupManifest(date: date)
        let sites = store.sites
        for (index, site) in sites.enumerated() {
            step = L("A copiar \(site.name) (\(index + 1) de \(sites.count))…")
            let directory = mount.appendingPathComponent("sites/\(site.id.uuidString)")
            // shortcut: o SQLite é copiado com o site a correr; se um dia uma cópia vier estragada, usar o `VACUUM INTO` antes.
            do {
                let archive = try await store.exportForWPCenter(site, to: directory)
                try fm.copyItem(at: site.folder.appendingPathComponent("wp-config.php"), to: directory.appendingPathComponent("wp-config.php"))
                manifest.sites.append(.init(site: site, directory: "sites/\(site.id.uuidString)", archive: archive.lastPathComponent))
            } catch {
                manifest.problems.append("\(site.name): \(error.localizedDescription)")
            }
        }
        try fm.createDirectory(at: mount.appendingPathComponent("pastas"), withIntermediateDirectories: true)
        for (index, item) in (others + extraFolders).enumerated() {
            step = L("A copiar \(item.lastPathComponent)…")
            // Uma pasta extra pode estar num disco desligado: avisa, mas os sites ficam guardados na mesma.
            guard fm.fileExists(atPath: item.path) else {
                manifest.notes.append(L("Não entrou no backup: \(item.path) não está disponível (disco desligado?)."))
                continue
            }
            let archive = "pastas/\(index + 1).zip"
            let (status, out) = try await Runtime.exec(URL(fileURLWithPath: "/usr/bin/tar"), [
                "-a", "-cf", mount.appendingPathComponent(archive).path,
                "--exclude", "WP Center ????-??-?? *.sparseimage", // o próprio destino pode estar dentro de uma pasta extra
                "-C", item.deletingLastPathComponent().path, "./\(item.lastPathComponent)",
            ])
            if status != 0 { manifest.problems.append("\(item.path): \(String(out.suffix(300)))") }
            if fm.fileExists(atPath: mount.appendingPathComponent(archive).path) {
                manifest.folders.append(.init(path: item.path, archive: archive, besideSites: index < others.count))
            }
        }

        step = L("A copiar as ligações e as definições…")
        for name in ["live-sites.json", "skills"] {
            let source = store.storage.appendingPathComponent(name)
            if fm.fileExists(atPath: source.path) { try fm.copyItem(at: source, to: mount.appendingPathComponent(name)) }
        }
        for site in live.sites where site.password == nil {
            manifest.notes.append(L("\(site.name): a palavra-passe da ligação está no Porta-chaves e não entra no backup. Ligue o site de novo."))
        }
        try PropertyListSerialization.data(fromPropertyList: preferences, format: .xml, options: 0)
            .write(to: mount.appendingPathComponent("preferencias.plist"))
        let (status, out) = try await Runtime.exec(URL(fileURLWithPath: "/usr/bin/ditto"),
                                                   [Runtime.appBundle.bundlePath, mount.appendingPathComponent("WP Center.app").path])
        if status != 0 { manifest.problems.append("WP Center.app: \(String(out.suffix(300)))") }
        try L("Backup completo do WP Center.\n\n1. Copie \"WP Center.app\" para a pasta Aplicações e abra-a. Se o macOS a bloquear: Definições do Sistema → Privacidade e Segurança → Abrir na mesma.\n2. No WP Center: Ficheiro → Restaurar de um backup…, escolha o ficheiro .sparseimage e escreva a chave.\n")
            .write(to: mount.appendingPathComponent("LEIA-ME.txt"), atomically: true, encoding: .utf8)
        try Self.encoder.encode(manifest).write(to: mount.appendingPathComponent("backup.json"))
        return manifest
    }

    /// Lê a cópia acabada de fazer: o índice e a soma de controlo de cada ficheiro dentro de cada .zip.
    private nonisolated static func verify(_ manifest: BackupManifest, in mount: URL) async throws {
        let saved = try readManifest(in: mount)
        guard saved.sites.map(\.id) == manifest.sites.map(\.id), saved.folders.count == manifest.folders.count else {
            throw AppError("A cópia não ficou bem gravada. Tente de novo.")
        }
        for archive in saved.sites.map({ "\($0.directory)/\($0.archive)" }) + saved.folders.map(\.archive) {
            let (status, out) = try await Runtime.exec(URL(fileURLWithPath: "/usr/bin/unzip"), ["-tqq", mount.appendingPathComponent(archive).path])
            guard status == 0 else { throw AppError("A cópia não ficou bem gravada (\(archive)):\n\(String(out.suffix(300)))") }
        }
    }

    /// Cria a pasta do iCloud na primeira vez. As outras têm de existir: criar uma em /Volumes com o disco desligado
    /// deixava os backups no próprio Mac.
    private nonisolated static func prepare(_ directory: URL) -> Bool {
        let fm = FileManager.default
        if directory == Prefs.iCloudBackups, Prefs.hasICloudDrive {
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        return fm.isWritableFile(atPath: directory.path)
    }

    /// Copia com um nome provisório, confirma o tamanho e só então lhe dá o nome final.
    private nonisolated static func place(_ image: URL, in directory: URL, as name: Name) async throws -> URL {
        try await Task.detached {
            let fm = FileManager.default
            let target = directory.appendingPathComponent(name.file)
            let partial = directory.appendingPathComponent(".\(name.file).parcial")
            defer { try? fm.removeItem(at: partial) } // o nosso ficheiro provisório, se algo falhou
            for file in try fm.contentsOfDirectory(atPath: directory.path)
            where file.hasPrefix(".") && file.hasSuffix(".parcial") && Name(file: String(file.dropFirst().dropLast(8))) != nil {
                try? fm.removeItem(at: directory.appendingPathComponent(file)) // de um backup interrompido
            }
            try fm.copyItem(at: image, to: partial)
            func size(_ url: URL) throws -> Int { try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1 }
            guard try size(partial) == size(image) else { throw AppError("A cópia não ficou bem gravada. Tente de novo.") }
            try fm.moveItem(at: partial, to: target)
            return target
        }.value
    }

    /// O que está na pasta dos sites sem ser um site registado (arquivos, projetos soltos).
    /// Se a pasta existir e não se puder ler, falha: calado, deixava ficheiros de fora sem ninguém saber.
    private nonisolated static func looseItems(in directory: URL, sites: [Site]) throws -> [URL] {
        let fm = FileManager.default, directory = directory.resolvingSymlinksInPath()
        guard fm.fileExists(atPath: directory.path) else { return [] }
        let taken = Set(sites.map { $0.folder.resolvingSymlinksInPath().path })
        return try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent != ".DS_Store" && !taken.contains($0.resolvingSymlinksInPath().path) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// A cópia nunca ocupa mais do que os originais: sem esse espaço livre nem começa. Nos destinos no mesmo disco (iCloud)
    /// o APFS clona a imagem, sem gastar o dobro.
    private nonisolated static func requireSpace(for items: [URL], at directory: URL) async throws {
        let paths = items.map(\.path).filter { FileManager.default.fileExists(atPath: $0) }
        let (_, out) = try await Runtime.exec(URL(fileURLWithPath: "/usr/bin/du"), ["-sk"] + paths)
        let needed = out.split(separator: "\n").compactMap { line in Int64(line.prefix { $0.isNumber }) }.reduce(0, +) * 1024
        let free = try directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage ?? .max
        guard free > needed else {
            throw AppError("Não há espaço livre no Mac para o backup: são precisos \(needed.formatted(.byteCount(style: .file))) e há \(free.formatted(.byteCount(style: .file))).")
        }
    }

    /// Um backup de cada vez, também entre duas cópias da app abertas. O bloqueio acaba sozinho se o processo morrer. Fica na pasta
    /// temporária, ao lado do que `removeLeftovers` apaga.
    private func lockBackups() throws -> Int32 {
        let lock = Darwin.open(FileManager.default.temporaryDirectory.appendingPathComponent("wpcenter-backup.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            if lock >= 0 { Darwin.close(lock) }
            throw AppError("Já está um backup em curso.")
        }
        return lock
    }

    /// Restos de um backup que morreu a meio (falha de energia, app forçada a sair). Chamado já com o bloqueio.
    private nonisolated static func removeLeftovers() {
        let temporary = FileManager.default.temporaryDirectory
        for url in (try? FileManager.default.contentsOfDirectory(at: temporary, includingPropertiesForKeys: nil)) ?? []
        where url.lastPathComponent.hasPrefix("wpcenter-backup-") { discard(url) }
    }

    private nonisolated static func discard(_ scratch: URL) {
        _ = Runtime.output("/usr/bin/hdiutil", ["detach", "-quiet", "-force", scratch.appendingPathComponent("imagem").path])
        try? FileManager.default.removeItem(at: scratch)
    }

    /// Ao sair da app a meio: solta as imagens e apaga a cópia por acabar. Os destinos ficam com a cópia anterior.
    func abort() {
        mounted.forEach(Self.discard)
        mounted.removeAll()
    }

    // MARK: Cópia diária

    /// 20 h e não 24: à mesma hora todos os dias, sem ir atrasando. Depois de uma falha espera 4 h.
    nonisolated static func isDue(last: Date?, attempt: Date?, now: Date = Date()) -> Bool {
        now.timeIntervalSince(last ?? .distantPast) > 20 * 3600 && now.timeIntervalSince(attempt ?? .distantPast) > 4 * 3600
    }

    /// Corre enquanto a app estiver aberta; com ela fechada, a cópia em atraso faz-se ao abrir.
    func runDaily() async {
        try? await Task.sleep(for: .seconds(60)) // deixa a app e os sites arrancarem primeiro
        while !Task.isCancelled {
            if Prefs.backupDaily, !isBusy, Self.isDue(last: Prefs.backupLastDate, attempt: Prefs.backupLastAttempt) {
                do { try await runWithPreferences() } catch {
                    store.errorMessage = L("O backup diário falhou.\n\(error.localizedDescription)")
                }
            }
            if !isBusy, mounted.isEmpty, let key {
                let destinations = Prefs.backupDestinations
                await Task.detached { destinations.forEach { try? Self.prune($0, key: key) } }.value // se falhar, o próximo backup avisa
            }
            try? await Task.sleep(for: .seconds(60))
        }
    }

    // MARK: Restaurar

    struct Opened {
        let directory: URL // pasta temporária com a imagem montada em `imagem`
        let manifest: BackupManifest
        let key: String
        var mount: URL { directory.appendingPathComponent("imagem") }

        var preferences: [String: Any] {
            (try? Data(contentsOf: mount.appendingPathComponent("preferencias.plist")))
                .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] } ?? [:]
        }
    }

    func open(_ file: URL, key: String) async throws -> Opened {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("wpcenter-restore-\(UUID().uuidString)")
        let mount = directory.appendingPathComponent("imagem")
        mounted.insert(directory)
        do {
            // Escrita à mão a partir de um papel: maiúsculas e espaços à volta não contam.
            let key = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            try await Self.attach(file, at: mount, key: key, readOnly: true)
            return Opened(directory: directory, manifest: try Self.readManifest(in: mount), key: key)
        } catch {
            Self.discard(directory)
            mounted.remove(directory)
            throw error
        }
    }

    func close(_ backup: Opened) async {
        try? await Self.detach(backup.mount)
        try? FileManager.default.removeItem(at: backup.directory) // só a pasta temporária criada em `open`
        mounted.remove(backup.directory)
    }

    /// Onde fica o site neste Mac: no sítio de origem, se a pasta que o continha existir, ou na pasta dos sites.
    private static func home(of site: Site, sitesDirectory: URL) -> URL {
        let parent = site.folder.deletingLastPathComponent()
        return FileManager.default.fileExists(atPath: parent.path) ? parent : sitesDirectory
    }

    func exists(_ site: Site, sitesDirectory: URL = SiteStore.defaultDirectory) -> Bool {
        store.sites.contains { $0.id == site.id } || FileManager.default.fileExists(
            atPath: Self.home(of: site, sitesDirectory: sitesDirectory).appendingPathComponent(site.folder.lastPathComponent).path)
    }

    /// Servidores de base de dados de que estes sites precisam e que faltam neste Mac.
    static func missingServers(for sites: [Site]) -> [LocalServer] {
        Set(sites.filter { $0.database.engine.needsServer }.map { LocalServer($0.database) }).filter { !$0.isInstalled }.sorted { $0.title < $1.title }
    }

    static func missingPHP(for sites: [Site]) -> [String] {
        Set(sites.map(\.php)).filter { !PHPVersions.isInstalled($0) }.sorted()
    }

    /// Só acrescenta: um site que já exista volta como cópia, ao lado, e nada do que está neste Mac é substituído.
    /// Devolve o que não foi possível restaurar.
    func restore(_ backup: Opened, sites ids: Set<UUID>, everythingElse: Bool, sitesDirectory: URL = SiteStore.defaultDirectory) async throws -> [String] {
        guard !isBusy else { throw AppError("Já está um backup em curso.") }
        step = L("A preparar…")
        defer { step = nil }
        let fm = FileManager.default
        // Primeiro os que ficam com a sua porta: um site que tenha de mudar não pode ocupar a de outro.
        let picked = backup.manifest.sites.filter { ids.contains($0.id) }
        func keepsPort(_ entry: BackupManifest.SiteEntry) -> Bool {
            SiteStore.isPortFree(entry.site.port) && !store.sites.contains { $0.port == entry.site.port }
        }
        let chosen = picked.filter(keepsPort) + picked.filter { !keepsPort($0) }
        let missing = Self.missingServers(for: chosen.map(\.site))
        guard missing.isEmpty else { throw AppError("Instale primeiro em Definições → Avançado: \(missing.map(\.title).joined(separator: ", "))") }

        var problems: [String] = []
        for (index, entry) in chosen.enumerated() {
            step = L("A restaurar \(entry.site.name) (\(index + 1) de \(chosen.count))…")
            let directory = backup.mount.appendingPathComponent(entry.directory), archive = directory.appendingPathComponent(entry.archive)
            do {
                if exists(entry.site, sitesDirectory: sitesDirectory) {
                    let day = Name(date: backup.manifest.date, key: "", complete: true).stamp.prefix(10)
                    _ = try await store.importSite(from: archive, name: "\(entry.site.name) backup \(day)", into: sitesDirectory)
                } else {
                    let config = try String(contentsOf: directory.appendingPathComponent("wp-config.php"), encoding: .utf8)
                    _ = try await store.importSite(from: archive, name: entry.site.name, into: Self.home(of: entry.site, sitesDirectory: sitesDirectory),
                                                   restoring: (entry.site, config))
                }
            } catch {
                problems.append("\(entry.site.name): \(error.localizedDescription)")
            }
        }
        guard everythingElse else { return problems }

        for folder in backup.manifest.folders {
            let original = URL(fileURLWithPath: folder.path)
            step = L("A restaurar \(original.lastPathComponent)…")
            let parent = folder.besideSites ? sitesDirectory
                : fm.fileExists(atPath: original.deletingLastPathComponent().path) ? original.deletingLastPathComponent()
                : sitesDirectory.appendingPathComponent("Pastas restauradas")
            guard !fm.fileExists(atPath: parent.appendingPathComponent(original.lastPathComponent).path) else { continue }
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            let (status, out) = try await Runtime.exec(URL(fileURLWithPath: "/usr/bin/tar"),
                                                       ["-xkf", backup.mount.appendingPathComponent(folder.archive).path, "-C", parent.path])
            if status != 0 { problems.append("\(folder.path): \(String(out.suffix(300)))") }
        }

        step = L("A restaurar as ligações e as definições…")
        if let data = try? Data(contentsOf: backup.mount.appendingPathComponent("live-sites.json")) {
            live.addMissing(try JSONDecoder().decode([LiveSite].self, from: data))
        }
        let skills = backup.mount.appendingPathComponent("skills"), target = store.storage.appendingPathComponent("skills")
        if fm.fileExists(atPath: skills.path), !fm.fileExists(atPath: target.path) { try fm.copyItem(at: skills, to: target) }
        return problems
    }

    // MARK: hdiutil

    /// A chave vai pelo stdin: nos argumentos via-se na lista de processos.
    private nonisolated static func hdiutil(_ args: [String], key: String) async throws {
        let (status, out) = try await Runtime.exec(URL(fileURLWithPath: "/usr/bin/hdiutil"), args, stdin: Data(key.utf8))
        guard status == 0 else { throw AppError(verbatim: out.nonEmpty ?? "hdiutil: \(status)") }
    }

    /// `-owners off`: noutro Mac o utilizador pode ter outro número e não conseguia ler os ficheiros 0600.
    private nonisolated static func attach(_ image: URL, at mount: URL, key: String, readOnly: Bool = false) async throws {
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        do {
            try await hdiutil(["attach", "-stdinpass", "-nobrowse", "-owners", "off", "-mountpoint", mount.path] + (readOnly ? ["-readonly"] : [])
                + [image.path], key: key)
        } catch {
            throw AppError("Não foi possível abrir o backup. Confirme a chave.\n\(error.localizedDescription)")
        }
    }

    /// Um processo do macOS pode ter ainda um ficheiro aberto: insiste antes de forçar.
    private nonisolated static func detach(_ mount: URL) async throws {
        for force in [[], [], [], ["-force"]] as [[String]] {
            let (status, _) = try await Runtime.exec(URL(fileURLWithPath: "/usr/bin/hdiutil"), ["detach", "-quiet"] + force + [mount.path])
            if status == 0 { return }
            try await Task.sleep(for: .seconds(1))
        }
        throw AppError("Não foi possível fechar a imagem do backup.")
    }

    nonisolated static func readManifest(in mount: URL) throws -> BackupManifest {
        guard let data = try? Data(contentsOf: mount.appendingPathComponent("backup.json")) else {
            throw AppError("Este ficheiro não é um backup do WP Center.")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(BackupManifest.self, from: data)
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.prettyPrinted, .sortedKeys]; return e
    }()
}

extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
