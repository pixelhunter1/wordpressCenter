import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Definições → Backup: a chave, os destinos, a cópia diária e as cópias que existem.
struct BackupSettings: View {
    @EnvironmentObject var store: SiteStore
    @ObservedObject private var center = BackupCenter.shared
    @AppStorage(Prefs.backupDailyKey) private var daily = false
    @AppStorage(Prefs.backupICloudKey) private var iCloud = false
    @AppStorage(Prefs.backupFolderKey) private var folder = ""
    @AppStorage(Prefs.backupKeySavedKey) private var keySaved = false
    @State private var extraFolders = Prefs.backupExtraFolders
    @State private var copies: [BackupCenter.Copy] = []
    @State private var error: String?

    private var ready: Bool { keySaved && (iCloud || !folder.isEmpty) && center.key != nil }

    var body: some View {
        Form {
            Section {
                if let key = center.key {
                    LabeledContent("Chave do backup") { SecretText(value: key, what: L("chave do backup")) }
                }
                Toggle("Já guardei a chave fora deste Mac", isOn: $keySaved)
            } header: {
                Text("Chave")
            } footer: {
                Text("As cópias levam palavras-passe e dados dos sites, por isso são cifradas. Guarde a chave no telemóvel, num gestor de palavras-passe ou em papel: sem ela ninguém consegue abrir o backup, nem o WP Center.")
            }

            Section {
                Toggle("iCloud Drive", isOn: $iCloud).disabled(!iCloud && !Prefs.hasICloudDrive)
                LabeledContent("Outra pasta") {
                    HStack {
                        Text(folder.isEmpty ? L("Nenhuma") : folder).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                        if !folder.isEmpty { Button("Remover") { folder = "" } }
                        Button("Escolher…") { if let url = chooseFolder() { folder = url.path } }
                    }
                }
            } header: {
                Text("Guardar em")
            } footer: {
                Text("No iCloud Drive, a pasta chama-se WP Center Backups e é o macOS que a envia. Fica só a cópia mais recente em cada destino: a anterior é apagada depois de a nova estar completa, verificada e, no iCloud, enviada.")
            }

            Section {
                ForEach(extraFolders, id: \.self) { url in
                    LabeledContent(url.lastPathComponent) {
                        HStack {
                            Text(url.deletingLastPathComponent().path).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                            Button("Remover") { setExtraFolders(extraFolders.filter { $0 != url }) }
                                .accessibilityLabel("Remover \(url.lastPathComponent)")
                        }
                    }
                }
                Button("Acrescentar pasta…") {
                    if let url = chooseFolder(), !extraFolders.contains(url) { setExtraFolders(extraFolders + [url]) }
                }
            } header: {
                Text("Incluir também")
            } footer: {
                Text("Todos os sites locais, as bases de dados, as ligações aos sites live, as definições e a app entram sempre. Aqui junta pastas de outros sítios, como o código de um projeto. O conteúdo dos sites live não entra: está nos servidores.")
            }

            Section {
                Toggle("Fazer um backup por dia", isOn: $daily).disabled(!daily && !ready)
                LabeledContent {
                    if let step = center.step {
                        HStack(spacing: 6) { ProgressView().controlSize(.small); Text(step).foregroundStyle(.secondary) }
                    } else {
                        Button("Fazer backup agora", action: run).disabled(!ready)
                    }
                } label: {
                    Text("Último backup")
                    Text(Prefs.backupLastDate.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? L("Ainda não há nenhum"))
                }
                if let error {
                    ErrorText(error)
                } else if !center.isBusy {
                    ForEach(Prefs.backupIssues, id: \.self) { Banner(text: $0) }
                }
            } header: {
                Text("Cópia")
            } footer: {
                Text(ready ? "Com o WP Center fechado, a cópia do dia faz-se quando o voltar a abrir. Os sites podem continuar a correr."
                           : "Para começar, escolha onde guardar e confirme que guardou a chave.")
            }

            Section("Cópias guardadas") {
                if copies.isEmpty { Text("Ainda não há nenhuma").foregroundStyle(.secondary) }
                ForEach(copies) { copy in
                    LabeledContent {
                        HStack {
                            Text(copy.bytes, format: .byteCount(style: .file)).foregroundStyle(.secondary)
                            Button("Mostrar no Finder") { NSWorkspace.shared.activateFileViewerSelecting([copy.url]) }
                        }
                    } label: {
                        Text(copy.name.date?.formatted(date: .abbreviated, time: .shortened) ?? copy.name.stamp)
                        Text(state(of: copy))
                    }
                }
                Button("Restaurar de um backup…") { store.windowRequest = .restoreBackup }.disabled(center.isBusy)
            }
        }
        .formStyle(.grouped)
        .task {
            // A chave nasce aqui, na primeira visita. Uma que já exista nunca muda: as cópias feitas com ela deixavam de abrir.
            if center.key == nil {
                keySaved = false
                do { try center.saveKey(BackupCenter.newKey()) } catch { self.error = error.localizedDescription }
            }
            while !Task.isCancelled { // o estado do envio para o iCloud vai mudando
                let destinations = Prefs.backupDestinations
                copies = await Task.detached { destinations.flatMap { BackupCenter.copies(in: $0) } }.value
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func state(of copy: BackupCenter.Copy) -> String {
        let place = switch copy.uploaded {
        case true?: L("Enviada para o iCloud")
        case false?: L("A enviar para o iCloud…")
        case nil: copy.url.deletingLastPathComponent().path
        }
        return copy.name.complete ? place : L("Incompleta  ·  \(place)")
    }

    private func setExtraFolders(_ folders: [URL]) {
        extraFolders = folders
        Prefs.backupExtraFolders = folders
    }

    private func chooseFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func run() {
        error = nil
        Task {
            do {
                try await center.runWithPreferences()
                announce("Backup concluído")
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

/// Ficheiro → Restaurar de um backup…: escolher o ficheiro, escrever a chave e escolher o que volta.
struct RestoreBackupView: View {
    @EnvironmentObject var store: SiteStore
    @ObservedObject private var center = BackupCenter.shared
    @Environment(\.dismiss) private var dismiss

    @State private var file: URL?
    @State private var key = ""
    @State private var backup: BackupCenter.Opened?
    @State private var chosen: Set<UUID> = []
    @State private var everythingElse = true
    @State private var working = false
    @State private var installing = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "Restaurar de um backup", subtitle: "Nada do que já está neste Mac é substituído nem apagado.")
            Form {
                if let backup { contents(of: backup) } else { source }
            }
            .formStyle(.grouped)
            .textFieldStyle(.roundedBorder)
            SheetFooter {
                if let step = center.step {
                    ProgressView().controlSize(.small)
                    Text(step).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                } else if let error {
                    ErrorText(error).font(.callout).lineLimit(5).textSelection(.enabled)
                }
                Spacer()
                Button("Cancelar") { finish() }.keyboardShortcut(.cancelAction).disabled(working)
                if let backup {
                    Button("Restaurar") { restore(backup) }
                        .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                        .disabled(working || installing || (chosen.isEmpty && !everythingElse) || !missingServers(in: backup).isEmpty)
                } else {
                    Button("Abrir", action: open)
                        .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                        .disabled(working || file == nil || key.isEmpty)
                }
            }
        }
        .frame(width: 580, height: 520)
        .interactiveDismissDisabled()
    }

    @ViewBuilder private var source: some View {
        Section {
            LabeledContent("Ficheiro") {
                HStack {
                    Text(file?.lastPathComponent ?? L("Nenhum ficheiro escolhido")).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                    Button("Escolher…", action: chooseFile).disabled(working)
                }
            }
            TextField("Chave", text: $key, prompt: Text(verbatim: "xxxx-xxxx-xxxx-xxxx-xxxx-xxxx")).autocorrectionDisabled().disabled(working)
        } footer: {
            Text("Se o ficheiro estiver só no iCloud, o macOS descarrega-o primeiro e pode demorar.")
        }
    }

    @ViewBuilder private func contents(of backup: BackupCenter.Opened) -> some View {
        let missing = missingServers(in: backup), php = BackupCenter.missingPHP(for: chosenSites(in: backup))
        if !missing.isEmpty || !php.isEmpty {
            Section {
                Banner(text: L("Faltam neste Mac: \((missing.map(\.title) + php.map { "PHP \($0)" }).joined(separator: ", "))"))
                Button(action: { install(missing, php) }) {
                    if installing { HStack(spacing: 6) { ProgressView().controlSize(.small); Text("A instalar…") } } else { Text("Instalar com o Homebrew") }
                }
                .disabled(installing || working)
            }
        }
        Section {
            ForEach(backup.manifest.sites) { entry in
                Toggle(isOn: Binding(get: { chosen.contains(entry.id) }, set: { if $0 { chosen.insert(entry.id) } else { chosen.remove(entry.id) } })) {
                    Text(entry.site.name)
                    if center.exists(entry.site) { Text("Já existe neste Mac: volta como uma cópia, ao lado") }
                }
            }
        } header: {
            Text("Sites de \(backup.manifest.date.formatted(date: .long, time: .shortened))")
        }
        .disabled(working)
        Section {
            Toggle("Ligações aos sites live, definições e outras pastas", isOn: $everythingElse).disabled(working)
        } footer: {
            Text("Só entra o que ainda não existir neste Mac.")
        }
        if !backup.manifest.problems.isEmpty { Section("Não entrou neste backup") { ForEach(backup.manifest.problems, id: \.self) { Text($0) } } }
    }

    private func chosenSites(in backup: BackupCenter.Opened) -> [Site] { backup.manifest.sites.map(\.site).filter { chosen.contains($0.id) } }
    private func missingServers(in backup: BackupCenter.Opened) -> [LocalServer] { BackupCenter.missingServers(for: chosenSites(in: backup)) }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "sparseimage") ?? .diskImage]
        panel.directoryURL = Prefs.backupDestinations.first ?? (Prefs.hasICloudDrive ? Prefs.iCloudBackups.deletingLastPathComponent() : nil)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        file = url
        error = nil
        // Neste Mac a chave já se conhece; noutro, escreve-se.
        if key.isEmpty, let saved = center.key, let name = BackupCenter.Name(file: url.lastPathComponent),
           name.keyID == BackupCenter.Name(date: Date(), key: saved, complete: true).keyID { key = saved }
    }

    private func open() {
        guard let file else { return }
        perform {
            let opened = try await center.open(file, key: key)
            chosen = Set(opened.manifest.sites.filter { !center.exists($0.site) }.map(\.id))
            backup = opened
        }
    }

    private func install(_ servers: [LocalServer], _ php: [String]) {
        installing = true
        error = nil
        Task {
            defer { installing = false }
            do {
                for server in servers { try await store.install(server) }
                for version in php { try await store.installPHP(version) }
            } catch { self.error = error.localizedDescription }
        }
    }

    private func restore(_ backup: BackupCenter.Opened) {
        perform {
            let all = chosen.count == backup.manifest.sites.count
            let problems = try await center.restore(backup, sites: chosen, everythingElse: everythingElse)
            if everythingElse { Prefs.addMissing(backup.preferences) }
            guard problems.isEmpty else {
                // Tentar de novo só repete o que falhou: os que já voltaram ficariam em duplicado.
                chosen = Set(backup.manifest.sites.filter { chosen.contains($0.id) && !center.exists($0.site) }.map(\.id))
                throw AppError(verbatim: problems.joined(separator: "\n"))
            }
            // Num Mac novo os backups continuam com a mesma chave, mas só se voltou tudo: a próxima cópia substitui esta.
            if all, everythingElse, !UserDefaults.standard.bool(forKey: Prefs.backupKeySavedKey) {
                try center.saveKey(backup.key)
                UserDefaults.standard.set(true, forKey: Prefs.backupKeySavedKey)
            }
            announce("Backup restaurado")
            finish()
        }
    }

    private func perform(_ work: @escaping () async throws -> Void) {
        working = true
        error = nil
        Task {
            defer { working = false }
            do { try await work() } catch { self.error = error.localizedDescription }
        }
    }

    private func finish() {
        if let backup { Task { await center.close(backup) } }
        dismiss()
    }
}
