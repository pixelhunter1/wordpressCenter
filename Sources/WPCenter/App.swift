import AppKit
import SwiftUI

@main
enum Main {
    static func main() {
        if URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent == "wpc" {
            // Como `wpc` o processo não tem o identificador da app: lê as mesmas preferências que ela.
            UserDefaults.standard.addSuite(named: "local.wpcenter")
            Task { @MainActor in exit(await CLI.run()) }
            CFRunLoopRun() // não dispatchMain(): o WebKit do `wpc screenshot` precisa do run loop principal
        }
        if CommandLine.arguments.contains("--selftest") {
            Task { @MainActor in exit(await SelfTest.run() ? 0 : 1) }
            dispatchMain()
        }
        WPCenterApp.main()
    }
}

struct WPCenterApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @StateObject private var store = SiteStore.shared
    @AppStorage(Prefs.showMenuBarKey) private var showMenuBar = false

    var body: some Scene {
        WindowGroup("WP Center", id: "main") {
            ContentView()
                .environmentObject(store)
                .environmentObject(LiveStore.shared)
                .frame(minWidth: 860, minHeight: 560)
                // wpcenter://ligar…: o WordPress devolve a ligação aprovada. Vai para a janela aberta, sem abrir outra.
                .onOpenURL { LiveStore.shared.handle($0) }
                .handlesExternalEvents(preferring: ["wpcenter"], allowing: ["*"])
        }
        .defaultSize(width: 1040, height: 740)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {
                MainWindowButton(title: "Novo site…", request: .newSite).keyboardShortcut("n")
                MainWindowButton(title: "Importar site…", request: .importSites)
                MainWindowButton(title: "Restaurar de um backup…", request: .restoreBackup)
                Divider()
                MainWindowButton(title: "Ligar site live…", request: .connectLive)
            }
            CommandGroup(replacing: .appSettings) { MainWindowButton(title: "Definições…", request: .settings).keyboardShortcut(",") }
            SiteCommands()
            CommandGroup(replacing: .help) { MainWindowButton(title: "Versões de bases de dados do cPanel", request: .cpanel) }
        }

        MenuBarExtra("WP Center", systemImage: "globe", isInserted: $showMenuBar) {
            MenuBarContent().environmentObject(store)
        }
    }
}

/// Menu na barra de menus: estado de cada site e ações rápidas.
private struct MenuBarContent: View {
    @EnvironmentObject var store: SiteStore
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if store.sites.isEmpty {
            Text("Ainda não há sites")
        }
        ForEach(store.sites) { site in
            let running = store.isRunning(site)
            Menu {
                if running {
                    Button("Parar") { store.stop(site) }
                } else {
                    Button("Iniciar") { Task { await store.start(site) } }
                }
                Button("Abrir site") { Prefs.openInBrowser(site.url) }
                Button("Abrir WP Admin") { Task { await store.openAdmin(site) } }
                ShareMenuItems(site: site)
                Button("Abrir no editor") { Prefs.openInEditor(site.folder) }
            } label: {
                let state = running ? L("a correr") : L("parado")
                Label(store.shares[site.id] != nil ? L("\(site.name)  ·  \(state)  ·  partilhado") : "\(site.name)  ·  \(state)",
                      systemImage: running ? "circle.fill" : "circle")
            }
        }
        Divider()
        Button("Ver emails (Mailpit)") { Task { await store.openMail() } }
        Button("Abrir o WP Center") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        MainWindowButton(title: "Definições…", request: .settings).keyboardShortcut(",")
        Divider()
        Button("Sair do WP Center") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Com o ícone na barra de menus, fechar a janela não fecha a app.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !Prefs.showsMenuBar }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in await SiteStore.shared.applyLaunchBehavior() }
        Task { @MainActor in await SkillUpdater.shared.updateInBackground() }
        Task { @MainActor in await BackupCenter.shared.runDaily() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            BackupCenter.shared.abort()
            SiteStore.shared.prepareToQuit()
        }
    }
}

/// `WP Center.app/Contents/MacOS/WPCenter --selftest` — percorre o caminho real de ponta a ponta numa pasta temporária.
@MainActor
enum SelfTest {
    static func run() async -> Bool {
        var failures = 0
        func check(_ ok: Bool, _ label: String) {
            print(ok ? "✓" : "✗", label)
            if !ok { failures += 1 }
        }

        // Catálogo: as versões do seletor têm de ser exatamente a união da tabela do cPanel.
        let mysql = Set(CPanelSupportRow.all.flatMap(\.mysql)), maria = Set(CPanelSupportRow.all.flatMap(\.mariadb))
        check(mysql == Set(DatabaseEngine.mysql.cpanelVersions), "versões MySQL = tabela cPanel")
        check(maria == Set(DatabaseEngine.mariadb.cpanelVersions), "versões MariaDB = tabela cPanel")
        check(DatabaseConfig.isValidIdentifier("cpuser_wp1") && !DatabaseConfig.isValidIdentifier("x`; DROP"), "validação do nome da BD")
        check(SiteStore.slug("Olá Mundo!") == "ola-mundo", "slug da pasta")
        // Sites live: o endereço escrito vira a raiz do WordPress em https; http só para este Mac.
        let origin = { (text: String) in (try? LiveStore.origin(from: text))?.absoluteString }
        check(origin("loja.pt/wp-admin/") == "https://loja.pt" && origin(" https://x.pt/blog/wp-login.php ") == "https://x.pt/blog"
              && origin("http://loja.pt") == nil && origin("http://localhost:8080") == "http://localhost:8080",
              "endereço de site live → raiz em https")
        // Ligar um site live: a palavra-passe só se aceita do site que se está a ligar, nunca de outro para onde a página foi desviada.
        let approval = { (query: String) in
            try? LiveStore.credentials(in: URL(string: "wpcenter://ligar?pedido=N1&\(query)&user_login=Ana+Reis&password=ab%20cd")!,
                                       nonce: "N1", restBase: "https://www.loja.pt/wp-json")
        }
        let good = approval("site_url=http%3A%2F%2Floja.pt%2Fwp")
        check(good?.0 == "Ana Reis" && good?.1 == "ab cd" && approval("site_url=https%3A%2F%2Foutra.pt") == nil
              && approval("site_url=https%3A%2F%2Floja.pt&site_url=https%3A%2F%2Foutra.pt") == nil
              && approval("site_url=https%3A%2F%2Floja.pt.outra.pt") == nil && approval("x=1") == nil,
              "autorização de site live só do próprio site")
        check(LiveStore.isSameSite(URL(string: "https://ação.pt/wp-admin/")!, "https://xn--ao-siap.pt/?rest_route=")
              && !LiveStore.isSameSite(URL(string: "http://localhost:8901")!, "http://localhost:8902/wp-json"),
              "sites live comparados por domínio (também com acentos) e porta")
        // Sites guardados antes da escolha de PHP (sem phpVersion) usam o PHP incluído na app.
        let legacy = Site(name: "x", path: "/tmp/x", port: 1, adminPassword: "p", wpVersion: "7", database: DatabaseConfig())
        var legacyJSON = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy)) as! [String: Any]
        legacyJSON["phpVersion"] = nil
        let decoded = try? JSONDecoder().decode(Site.self, from: JSONSerialization.data(withJSONObject: legacyJSON))
        check(decoded?.php == PHPVersions.bundled && (try? decoded?.phpExecutable()) == Runtime.php,
              "site antigo sem versão de PHP usa o PHP incluído")
        check(AgentSkill.all.allSatisfy { FileManager.default.fileExists(atPath: Runtime.skills.appendingPathComponent("\($0.id)/SKILL.md").path) },
              "todas as habilidades do catálogo vêm na app")
        check(AgentSkill.all.allSatisfy { SiteStore.shared.skillDigests()[$0.id]?.count == 64 },
              "cada habilidade do catálogo tem o seu carimbo")

        // Atualizações das habilidades: a regra das duas fontes e os patches, sem tocar na rede.
        do {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("wpcenter-skills-\(UUID().uuidString)")
            let updatedSkills = root.appendingPathComponent("skills")
            try FileManager.default.createDirectory(at: updatedSkills.appendingPathComponent("wp-rest-api"), withIntermediateDirectories: true)
            try "novo".write(to: updatedSkills.appendingPathComponent("wp-rest-api/SKILL.md"), atomically: true, encoding: .utf8)

            var manifest = try SkillUpdater.bundleManifest()
            manifest.fetchedAt = "2999-01-01T00:00:00Z"
            try SkillUpdater.write(manifest, to: updatedSkills.appendingPathComponent("upstreams.json"))
            let newer = SiteStore(storage: root)
            check(newer.skillSource("wp-rest-api").path.hasPrefix(updatedSkills.path)
                  && newer.skillSource("wp-center").path.hasPrefix(Runtime.skills.path),
                  "a cópia atualizada ganha ao pacote; a skill da app continua a vir do pacote")

            manifest.fetchedAt = "2000-01-01T00:00:00Z"
            try SkillUpdater.write(manifest, to: updatedSkills.appendingPathComponent("upstreams.json"))
            let older = SiteStore(storage: root)
            check(older.skillSource("wp-rest-api").path.hasPrefix(Runtime.skills.path)
                  && !FileManager.default.fileExists(atPath: updatedSkills.path),
                  "um pacote mais recente ganha, e a cópia velha é deitada fora")

            let staging = root.appendingPathComponent("staging")
            try FileManager.default.createDirectory(at: staging.appendingPathComponent("wp-performance/scripts"), withIntermediateDirectories: true)
            try "const out = spawnSync(\"wp\", args, { encoding: \"utf8\" });\n"
                .write(to: staging.appendingPathComponent("wp-performance/scripts/perf_inspect.mjs"), atomically: true, encoding: .utf8)
            try SkillUpdater.applyPatches(to: staging.appendingPathComponent("wp-performance"), id: "wp-performance")
            try SkillUpdater.applyPatches(to: staging.appendingPathComponent("wp-performance"), id: "wp-performance") // a segunda vez não pode estragar nem falhar
            let inspect = try String(contentsOf: staging.appendingPathComponent("wp-performance/scripts/perf_inspect.mjs"), encoding: .utf8)
            check(inspect.contains("spawnSync(\"wpc\""),
                  "depois de uma atualização, a app volta a aplicar as correções locais")

            let same = SkillUpdater.changedFiles(from: Runtime.skills.appendingPathComponent("wp-center"),
                                                 to: Runtime.skills.appendingPathComponent("wp-center"))
            check(!same.changed && same.files == 0, "uma skill igual a si mesma não conta como alterada")

            // O motor que a atualização traz só é aceite com o digest da linha certa do engine-checksums.txt da skill.
            let sums = "# comentário\n0.1.22 impeccable-darwin-x64 aaa\n0.1.22 impeccable-darwin-arm64 BBB\r\n"
            check(SkillUpdater.engineDigest(in: sums, version: "0.1.22", asset: "impeccable-darwin-arm64") == "bbb"
                  && SkillUpdater.engineDigest(in: sums, version: "0.1.19", asset: "impeccable-darwin-arm64") == nil,
                  "o digest do motor vem da linha da versão e do asset certos")

            // Regressão: o Studio muda as skills de pasta; acha-se pelo nome, a mais próxima do caminho antigo.
            let moved = FileManager.default.temporaryDirectory.appendingPathComponent("wpc-moved-\(UUID().uuidString)")
            for folder in ["packages/agent/core/skills/x", "plugins/other/skills/x"] {
                try? FileManager.default.createDirectory(at: moved.appendingPathComponent(folder), withIntermediateDirectories: true)
                try? "x".write(to: moved.appendingPathComponent(folder + "/SKILL.md"), atomically: true, encoding: .utf8)
            }
            check(SkillUpdater.locate("packages/agent/node/skills/x", in: moved)?.path.hasSuffix("packages/agent/core/skills/x") == true
                  && SkillUpdater.locate("packages/agent/node/skills/y", in: moved) == nil,
                  "uma skill que mudou de pasta no upstream é encontrada pelo nome")
            try? FileManager.default.removeItem(at: moved)

            // Regressão: o enumerador devolve /private/var/… para uma raiz em /var/… — uma cópia igual à origem na
            // pasta temporária (onde os tarballs são abertos) não pode parecer toda diferente.
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent("wpcenter-skill-copy-\(UUID().uuidString)")
            try FileManager.default.copyItem(at: Runtime.skills.appendingPathComponent("wp-center"), to: copy)
            let copied = SkillUpdater.changedFiles(from: Runtime.skills.appendingPathComponent("wp-center"), to: copy)
            check(!copied.changed && copied.files == 0,
                  "uma cópia igual à origem, na pasta temporária, não conta como alterada")
            try? FileManager.default.removeItem(at: copy)

            // E uma cópia ainda sem os nossos patches, depois de corrigida, tem de ficar igual à do pacote — é isso
            // que faz a verificação dizer "sem alterações" numa skill que temos patch.
            let rules = try JSONDecoder().decode(SkillPatchRules.self,
                                                 from: Data(contentsOf: Runtime.skills.appendingPathComponent("patches.json")))
            let unpatched = root.appendingPathComponent("unpatched/wp-performance")
            try FileManager.default.createDirectory(at: unpatched.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: Runtime.skills.appendingPathComponent("wp-performance"), to: unpatched)
            for rule in rules.patches where rule.skill == "wp-performance" {
                let file = unpatched.appendingPathComponent(rule.file)
                let text = try String(contentsOf: file, encoding: .utf8)
                try text.replacingOccurrences(of: rule.replace, with: rule.find).write(to: file, atomically: true, encoding: .utf8)
            }
            try SkillUpdater.applyPatches(to: unpatched, id: "wp-performance")
            let converged = SkillUpdater.changedFiles(from: Runtime.skills.appendingPathComponent("wp-performance"), to: unpatched)
            check(!converged.changed && converged.files == 0,
                  "depois dos patches, uma cópia do upstream fica igual à do pacote")

            // Regressão: `check()` corrige a cópia que trouxe do GitHub e `apply()` volta a corrigir o destino — a
            // mesma regra corre duas vezes na mesma atualização. Uma regra que apaga texto (`replace` vazio) não tem
            // como provar que já foi aplicada, e a segunda passagem rebentava com "já não encontra o que corrige":
            // por isso não é aceite, e todas as outras têm de aguentar a segunda passagem sem mudar um byte.
            check(rules.patches.allSatisfy { !$0.replace.isEmpty },
                  "nenhuma regra local apaga texto sem âncora à volta")
            for id in Set(rules.patches.map(\.skill)).sorted() {
                let twice = root.appendingPathComponent("twice/\(id)")
                try FileManager.default.createDirectory(at: twice.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: Runtime.skills.appendingPathComponent(id), to: twice)
                do {
                    try SkillUpdater.applyPatches(to: twice, id: id)
                    let again = SkillUpdater.changedFiles(from: Runtime.skills.appendingPathComponent(id), to: twice)
                    check(!again.changed && again.files == 0,
                          "a correção local de \(id) pode ser aplicada duas vezes")
                } catch {
                    check(false, "a correção local de \(id) pode ser aplicada duas vezes: \(error.localizedDescription)")
                }
                try? FileManager.default.removeItem(at: twice)
            }

            try? FileManager.default.removeItem(at: root)
        } catch {
            check(false, "atualizações das habilidades: \(error.localizedDescription)")
        }
        let ident = SiteStore.cpanelStyleIdentifier(), pass = SiteStore.strongPassword()
        check(ident.hasPrefix("wpc_") && ident.count <= 32 && DatabaseConfig.isValidIdentifier(ident)
              && ident.filter { $0 == "_" }.count == 1 && ident != SiteStore.cpanelStyleIdentifier(),
              "nome/utilizador da BD aleatório no formato cPanel (≤ 32)")
        check(pass.count == 24 && pass.contains(where: \.isUppercase) && pass.contains(where: \.isLowercase)
              && pass.contains(where: \.isNumber) && pass.contains(where: { !$0.isLetter && !$0.isNumber })
              && !pass.contains("'") && !pass.contains("\\"), "palavra-passe forte com 4 tipos de caracteres")
        check(SiteStore.wpConfig(for: DatabaseConfig(engine: .mysql, name: "a", user: "u", password: "p'x\\")).contains("'p\\'x\\\\'"),
              "wp-config escapa palavras-passe")
        check(SiteStore.wpConfig(for: DatabaseConfig(engine: .sqlite)).contains("define( 'AUTOMATIC_UPDATER_DISABLED', true );"),
              "wp-config desliga as atualizações automáticas")
        // Importação: só as constantes da ligação mudam no wp-config do Local; o resto fica.
        let localConfig = "<?php\ndefine( 'DB_NAME', 'local' );\ndefine('DB_HOST','localhost');\n$table_prefix = 'xy_';\n"
        let imported = SiteStore.addingLocalDefaults(to: SiteStore.settingDatabase(
            DatabaseConfig(engine: .mysql, host: "127.0.0.1", port: 3321, name: "wpc_a", user: "wpc_b", password: "p'1"), in: localConfig))
        check(imported.contains("define( 'DB_NAME', 'wpc_a' )") && imported.contains("define( 'DB_HOST', '127.0.0.1:3321' )")
              && imported.contains("$table_prefix = 'xy_'") && imported.contains("define( 'AUTOMATIC_UPDATER_DISABLED', true );")
              && imported.contains("define( 'WP_ENVIRONMENT_TYPE', 'local' );") && !imported.contains("'local' );\ndefine('DB_HOST'"),
              "importação ajusta o wp-config e mantém o resto")
        let carried = SiteStore.addingSettings(
            ["WP_DEBUG": true, "WP_POST_REVISIONS": 5, "SMTP": "a'b\\c", "DB_NAME": "original", "WP_HOME": "http://x", "MULTISITE": true,
             "WP_DEBUG_LOG": "/Users/x/debug.log", "WP_CACHE_KEY_SALT": "original", "MAU');x(": "x"], to: SiteStore.wpConfig(for: DatabaseConfig(engine: .sqlite)))
        check(carried.contains("define( 'WP_DEBUG', true );") && !carried.contains("'WP_DEBUG', false") && carried.contains("define( 'WP_POST_REVISIONS', 5 );")
              && carried.contains(#"define( 'SMTP', 'a\'b\\c' );"#) && carried.contains("'WP_CACHE_KEY_SALT'") && !carried.contains("'original'")
              && !["WP_HOME", "MULTISITE", "WP_DEBUG_LOG", "MAU"].contains(where: carried.contains),
              "cópia leva as definições próprias, sem as que a prendiam ao original")
        check(!SiteStore.settingDatabase(DatabaseConfig(engine: .mysql, name: "novo"), in: "define('DB_PASSWORD', 'a\\'b\"c');").contains("b\"c"),
              "importação troca também palavras-passe com aspas")
        check(SiteStore.phpVersion("8.2.27") == "8.2" && SiteStore.phpVersion("7.4.1") == PHPVersions.bundled,
              "versão de PHP do site de origem")

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("wpcenter-selftest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) } // só a pasta temporária criada aqui
        let store = SiteStore(storage: tmp.appendingPathComponent("support"))

        // App e `wpc` gravam o mesmo sites.json: nenhum apaga da lista o site que o outro criou.
        let shared = tmp.appendingPathComponent("shared")
        let app = SiteStore(storage: shared), cli = SiteStore(storage: shared)
        func stub(_ name: String) -> Site {
            Site(name: name, path: shared.appendingPathComponent(name).path, port: 1, adminPassword: "p", wpVersion: "7", database: DatabaseConfig(engine: .sqlite))
        }
        try? FileManager.default.createDirectory(at: shared.appendingPathComponent("a"), withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: shared.appendingPathComponent("b"), withIntermediateDirectories: true)
        try? app.add(stub("a"))
        try? cli.add(stub("b")) // o cli leu antes de "a" existir: ao gravar tem de o manter
        app.adoptForeignSites()
        check(Set(SiteStore(storage: shared).sites.map(\.name)) == ["a", "b"] && app.sites.map(\.name) == ["a", "b"],
              "sites criados pelo wpc com a app aberta não se perdem")

        // MySQL: porta fechada → erro limpo, sem rebentar.
        var db = DatabaseConfig(engine: .mysql, targetVersion: "8.4", port: 1, name: "teste_wp", user: "x")
        let probe = try? await DatabaseProbe.run(db, create: false)
        check(probe?.ok == false && probe?.verdict(for: db).ok == false, "teste de ligação MySQL falha de forma controlada")
        db.name = "bad name"
        check((try? await DatabaseProbe.run(db, create: false)) == nil, "nome de BD inválido é rejeitado")

        // SQLite sempre; MariaDB/MySQL geridos para cada versão já instalada no Mac.
        var configs = [DatabaseConfig(engine: .sqlite, targetVersion: "")]
        for (engine, versions) in LocalServer.homebrewVersions {
            for v in versions {
                let server = LocalServer(DatabaseConfig(engine: engine, targetVersion: v))
                guard server.isInstalled else { continue }
                // Um servidor já ativo pertence à app em uso: não lhe criamos bases de dados de teste.
                guard SiteStore.isPortFree(server.port) else {
                    print("— \(server.title): já está a correr, ignorado")
                    check((try? await store.ensureRunning(server)) == nil, "o servidor \(server.title) da app não é reutilizado pelo teste")
                    continue
                }
                configs.append(DatabaseConfig(engine: engine, targetVersion: v))
            }
        }
        for config in configs { await siteRoundTrip(store, in: tmp, config, check) }
        await importRoundTrip(store, in: tmp, check)
        await backupRoundTrip(store, in: tmp, check)
        // SQLite: a exportação da WP Center leva a base de dados dentro do site e mantém o motor.
        do {
            // A pasta "wp" também é o início de "wpcenter.json", que a exportação não pode mudar de nome.
            let sqlite = try await store.create(name: "WP", in: tmp, adminUser: "origem", adminPassword: "Origem-pw1",
                                                database: DatabaseConfig(engine: .sqlite, targetVersion: ""))
            await wpcenterRoundTrip(store, sqlite, in: tmp, check)
        } catch {
            check(false, "criar site SQLite para exportar: \(error.localizedDescription)")
        }
        // Outras versões de PHP já instaladas com o Homebrew: um site SQLite com cada uma.
        for php in PHPVersions.all where php != PHPVersions.bundled && PHPVersions.isInstalled(php) {
            await siteRoundTrip(store, in: tmp, DatabaseConfig(engine: .sqlite, targetVersion: ""), php: php, check)
        }

        print(failures == 0 ? "\nTudo OK" : "\n\(failures) falha(s)")
        // Espera que os servidores fechem antes de a pasta deles ser apagada: o MySQL ficava preso a encher o disco.
        let servers = Array(store.databaseServers.values)
        store.stopAll()
        servers.forEach { $0.waitUntilExit() }
        return failures == 0
    }

    /// Criar, arrancar, pedir páginas, parar.
    private static func siteRoundTrip(_ store: SiteStore, in tmp: URL, _ config: DatabaseConfig, php: String = PHPVersions.bundled,
                                      _ check: (Bool, String) -> Void) async {
        let label = (config.engine == .sqlite ? "SQLite" : LocalServer(config).title.trimmingCharacters(in: .whitespaces))
            + (php == PHPVersions.bundled ? "" : " PHP \(php)")
        print("— \(label)")
        do {
            let site = try await store.create(name: "Selftest \(label)", in: tmp, adminUser: "selftest",
                                              adminPassword: "Selftest-pw1", database: config, php: php)
            if config.engine == .sqlite {
                check(FileManager.default.fileExists(atPath: site.path + "/wp-content/database/.ht.sqlite"), "site SQLite instalado")
            } else {
                let probe = try await DatabaseProbe.run(site.database, create: false)
                check(probe.engine == config.engine && probe.version == config.targetVersion && (probe.tables ?? 0) > 0,
                      "tabelas criadas em \(probe.engine?.title ?? "?") \(probe.version ?? "?")")
                check(site.database.name.hasPrefix("wpc_") && site.database.user.hasPrefix("wpc_")
                      && site.database.user != site.adminUser && site.database.password != site.adminPassword,
                      "BD com utilizador e palavra-passe próprios, separados do login")
                let incompatible = try await store.collation(site, convert: false)
                check(incompatible.isEmpty, "sem colações exclusivas do MySQL 8")
            }
            check(FileManager.default.fileExists(atPath: site.path + "/WPCENTER.md"), "ficheiros para agentes criados")
            check(FileManager.default.fileExists(atPath: site.path + "/.claude/skills/wp-center/SKILL.md")
                  && FileManager.default.fileExists(atPath: site.path + "/.agents/skills/wp-center/SKILL.md"),
                  "habilidade wp-center copiada para o site novo")
            store.syncSkills(for: site, enabled: Set(AgentSkill.all.map(\.id)).subtracting(["rank-me-up"]))
            let skillExists = { (path: String) in FileManager.default.fileExists(atPath: site.path + path) }
            check(skillExists("/.claude/skills/wp-rest-api/SKILL.md") && skillExists("/.agents/skills/wp-rest-api/SKILL.md")
                  && !skillExists("/.claude/skills/rank-me-up") && !skillExists("/.agents/skills/rank-me-up"),
                  "habilidade desligada sai do site; as ativas ficam")

            // Atualização: uma skill editada e com carimbo antigo é substituída, e a edição fica guardada ao lado.
            let bundled = site.folder.appendingPathComponent(".claude/skills/wp-rest-api")
            try "editado pelo utilizador".write(to: bundled.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
            try "carimbo antigo".write(to: bundled.appendingPathComponent(skillStampFileName), atomically: true, encoding: .utf8)
            store.syncSkills(for: site, enabled: Set(AgentSkill.all.map(\.id)))
            let backup = site.folder.appendingPathComponent(".wpcenter/skills-anteriores/wp-rest-api")
            check((try? String(contentsOf: backup.appendingPathComponent("SKILL.md"), encoding: .utf8)) == "editado pelo utilizador"
                  && (try? String(contentsOf: bundled.appendingPathComponent(skillStampFileName), encoding: .utf8))
                        == SiteStore.shared.skillDigests()["wp-rest-api"]
                  && (try? String(contentsOf: bundled.appendingPathComponent("SKILL.md"), encoding: .utf8))
                        == (try? String(contentsOf: Runtime.skills.appendingPathComponent("wp-rest-api/SKILL.md"), encoding: .utf8)),
                  "skill editada fica guardada ao lado e o site recebe a versão do pacote")
            let agents = site.folder.appendingPathComponent("AGENTS.md"), guide = site.folder.appendingPathComponent("WPCENTER.md")
            try "editado".write(to: agents, atomically: true, encoding: .utf8)
            try "antigo".write(to: guide, atomically: true, encoding: .utf8)
            store.writeAgentFiles(for: site)
            check((try? String(contentsOf: agents, encoding: .utf8)) == "editado"
                  && (try? String(contentsOf: guide, encoding: .utf8))?.contains("wpc login-url") == true,
                  "WPCENTER.md é reescrito pela app; o AGENTS.md editado fica")

            // Ferramentas para agentes (wpc context / wpc flush).
            let tool = { (action: String) in
                try await Runtime.php([Runtime.wpCli.path, "eval-file", Runtime.tools.path], cwd: site.folder,
                                      env: ["WPCENTER_ACTION": action, "WPCENTER_JSON": "1"], using: site.phpExecutable())
            }
            // Aqui stdout e stderr vêm juntos (no PHP 8.5 o WP-CLI avisa antes do JSON); o `wpc` separa-os.
            let output = try await tool("context")
            let context = try JSONSerialization.jsonObject(with: Data(output[(output.range(of: "{\n")?.lowerBound ?? output.startIndex)...].utf8)) as? [String: Any]
            check(context?["url"] as? String == site.url.absoluteString && context?["plugins"] != nil && context?["content"] != nil,
                  "wpc context descreve o site")
            check(try await tool("flush").contains("transients"), "wpc flush limpa as caches")

            // Cartões Estado e Espaço.
            let health = try await store.health(site)
            check(!health.debug, "estado lido do WordPress (debug desligado)")
            let backups = site.folder.appendingPathComponent("wp-content/wpvividbackups")
            try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
            for (name, age) in [("x_wpvivid-aaa111_2026-10-01_backup_all.part001.zip", 200.0), ("x_wpvivid-aaa111_2026-10-01_backup_all.part002.zip", 200),
                                ("x_wpvivid-bbb222_2026-10-16_backup_all.zip", 0)] {
                let file = backups.appendingPathComponent(name)
                try Data(count: 4096).write(to: file)
                try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: file.path)
            }
            let space = SiteStore.space(of: site.folder, sqlite: config.engine == .sqlite, databaseDir: store.databaseDir(of: site))
            check(space.backupSets.map(\.id) == ["wpvivid-bbb222", "wpvivid-aaa111"] && space.backupSets[1].files.count == 2
                  && space.plugins > 0 && space.backups > 0 && (space.database ?? 0) > 0,
                  "espaço por partes e backups WPvivid agrupados, o mais recente primeiro")
            try FileManager.default.removeItem(at: backups)
            await store.start(site, detached: true) // como o `wpc start`
            var status = 0, body = ""
            for _ in 0..<40 where status != 200 {
                try await Task.sleep(for: .milliseconds(250))
                if let (data, resp) = try? await URLSession.shared.data(from: site.url) {
                    status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    body = String(decoding: data, as: UTF8.self)
                }
            }
            check(status == 200 && body.contains("<title>Selftest"), "página inicial responde 200 (HTTP \(status))")
            if status != 200 || !body.contains("<title>Selftest") { print(body.prefix(600)) }
            let login = try? await URLSession.shared.data(from: site.url.appendingPathComponent("wp-login.php"))
            check((login?.1 as? HTTPURLResponse)?.statusCode == 200, "wp-login.php responde 200")
            let poweredBy = (login?.1 as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Powered-By") ?? ""
            check(poweredBy.hasPrefix("PHP/\(php == PHPVersions.bundled ? Runtime.phpVersion : php + ".")"),
                  "o servidor usa o PHP do site (\(poweredBy))")

            // Emails: o wp_mail() chega ao Mailpit (o incluído na app ou um que já esteja a correr).
            let subject = "selftest-\(UUID().uuidString)"
            try await Runtime.php([Runtime.wpCli.path, "eval", "wp_mail('teste@exemplo.test', '\(subject)', 'corpo');"], cwd: site.folder)
            var delivered = false
            for _ in 0..<20 where !delivered {
                let search = SiteStore.mailpitUI.appendingPathComponent("api/v1/search").appending(queryItems: [.init(name: "query", value: subject)])
                delivered = (try? await URLSession.shared.data(from: search)).map { String(decoding: $0.0, as: UTF8.self).contains(subject) } ?? false
                if !delivered { try await Task.sleep(for: .milliseconds(250)) }
            }
            check(delivered, "wp_mail() chega ao Mailpit")

            check(!SiteStore.isPortFree(site.port), "porta em uso é detetada")

            // Link de partilha: um pedido com o Host do túnel (como o cloudflared faz) recebe o endereço público, sem localhost.
            let shared = Runtime.output("/usr/bin/curl", ["-s", "-H", "Host: teste-wpc.trycloudflare.com", "http://127.0.0.1:\(site.port)/"])
            check(shared.contains("https://teste-wpc.trycloudflare.com") && !shared.contains("localhost:\(site.port)"),
                  "pelo link de partilha o site usa o endereço público")
            let owned = Runtime.output("/usr/bin/curl", ["-s", "-H", "Host: teste-wp.exemplo.pt", "-H", "CF-Ray: 1",
                                                         "http://127.0.0.1:\(site.port)/"])
            let plain = Runtime.output("/usr/bin/curl", ["-s", "-H", "Host: teste-wp.exemplo.pt", "http://127.0.0.1:\(site.port)/"])
            check(owned.contains("https://teste-wp.exemplo.pt") && !owned.contains("localhost:\(site.port)")
                  && !plain.contains("https://teste-wp.exemplo.pt"),
                  "pelo link fixo num domínio próprio o site usa esse endereço, só com o cabeçalho da Cloudflare")
            check(SiteStore.shareHost(for: "Olá Mundo!", domain: "exemplo.pt") == "ola-mundo-wp.exemplo.pt", "endereço fixo de partilha")

            // O link de partilha não pode dar a base de dados, registos, notas dos agentes nem os sites das pastas ao lado.
            try "x".write(to: site.folder.appendingPathComponent("wp-content/debug.log"), atomically: true, encoding: .utf8)
            let code = { (path: String) in
                Runtime.output("/usr/bin/curl", ["-s", "--path-as-is", "-o", "/dev/null", "-w", "%{http_code}", "http://127.0.0.1:\(site.port)\(path)"])
            }
            let secret = ["/WPCENTER.md", "/.claude/skills/wp-center/SKILL.md", "/wp-content/debug.log", "/WP-CONTENT/Debug.LOG", "//wp-content/debug.log",
                          "/..%2f\(site.folder.lastPathComponent)%2fwp-login.php"]
                + (config.engine == .sqlite ? ["/wp-content/database/.ht.sqlite", "/wp-content/databa%C5%BFe/.ht.sqlite"] : [])
            let leaked = secret.filter { code($0) != "403" }
            let missing = ["/license.txt", "/wp-includes/css/dashicons.min.css", "/wp-login.php", "/wp-json/"].filter { code($0) != "200" }
            check(leaked.isEmpty && missing.isEmpty, "ficheiros internos recusados e o resto servido \(leaked + missing)")

            // Entrada automática: o código entra uma vez; reutilizado, é recusado.
            let loginURL = try await store.adminLoginURL(site)
            let viaShare = Runtime.output("/usr/bin/curl", ["-s", "-o", "/dev/null", "-w", "%{redirect_url}",
                                                            "-H", "CF-Connecting-IP: 203.0.113.9", loginURL.absoluteString])
            check(viaShare.contains("wp-login.php"), "entrada automática recusa pedidos vindos do link de partilha")
            let first = try await URLSession(configuration: .ephemeral).data(from: loginURL)
            check(first.1.url?.absoluteString.hasSuffix("/wp-admin/") == true && String(decoding: first.0, as: UTF8.self).contains("action=logout"),
                  "WP Admin entra com sessão iniciada")
            let again = try await URLSession(configuration: .ephemeral).data(from: loginURL)
            check(again.1.url?.path.hasSuffix("wp-login.php") == true, "o mesmo código não serve duas vezes")

            let validBefore = await store.credentialsAreValid(site)
            check(validBefore == true, "credenciais guardadas são válidas")
            try await store.resetAccess(site)
            let updated = store.sites.first { $0.id == site.id }!
            let validAfter = await store.credentialsAreValid(updated)
            check(updated.adminPassword != site.adminPassword && validAfter == true,
                  "repor acesso gera e guarda uma palavra-passe nova")

            try await store.rename(updated, to: "Renomeado Ção", updateWordPress: true)
            let title = try await Runtime.php([Runtime.wpCli.path, "option", "get", "blogname"], cwd: site.folder)
            check(store.sites.first { $0.id == site.id }?.name == "Renomeado Ção" && title == "Renomeado Ção",
                  "mudar nome atualiza a app e o título no WordPress")

            // Parar a partir de "outro processo" (como `wpc stop` com o site iniciado pela app, ou vice-versa).
            let other = SiteStore(storage: store.storage)
            check(other.isRunning(site), "outro processo vê o site a correr")
            other.stop(site)
            try await Task.sleep(for: .milliseconds(800))
            check(!isListening(port: site.port), "parar termina o servidor e os workers")
            // Os pedidos HTTP acima deixam ligações em TIME_WAIT: o site tem de aparecer parado na mesma.
            check(!store.isRunning(site) && !other.isRunning(site), "site aparece parado logo após parar")
            if config.engine == .sqlite, php == PHPVersions.bundled { await shareTunnels(store, site, in: tmp, check) }
        } catch {
            check(false, "criar site: \(error.localizedDescription)")
        }
    }

    /// Partilha com um cloudflared a fingir (nada sai do Mac), sem e com domínio próprio: cancelar a meio, criar outra vez e
    /// carregar duas vezes deixam um só túnel, e nenhum depois de terminar.
    private static func shareTunnels(_ store: SiteStore, _ site: Site, in tmp: URL, _ check: (Bool, String) -> Void) async {
        let fake = tmp.appendingPathComponent("cloudflared"), pids = tmp.appendingPathComponent("cloudflared.pids")
        try? "#!/bin/sh\ncase \"$*\" in *create*|*route*) sleep 0.5; exit 0;; esac\necho $$ >> '\(pids.path)'\nexec sleep 60\n"
            .write(to: fake, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        let open = {
            ((try? String(contentsOf: pids, encoding: .utf8)) ?? "").split(separator: "\n").compactMap { pid_t($0) }.filter { kill($0, 0) == 0 }.count
        }
        let defaults = UserDefaults.standard, arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain) }
        for domain in ["", "exemplo.pt"] {
            // Só neste processo: a preferência gravada do utilizador não muda.
            defaults.setVolatileDomain(arguments.merging([Prefs.shareDomainKey: domain]) { $1 }, forName: UserDefaults.argumentDomain)
            async let cancelled: Void = store.share(site, using: fake, cert: fake)
            try? await Task.sleep(for: .milliseconds(200))
            store.stopSharing(site)
            async let again: Void = store.share(site, using: fake, cert: fake)
            async let twice: Void = store.share(site, using: fake, cert: fake)
            try? await Task.sleep(for: .seconds(2))
            let during = open()
            store.stopSharing(site)
            _ = await (cancelled, again, twice)
            try? await Task.sleep(for: .milliseconds(300))
            check(during == 1 && open() == 0 && store.shares.isEmpty,
                  "partilha\(domain.isEmpty ? "" : " com domínio próprio"): um só túnel, e nenhum depois de terminar (\(during), \(open()))")
        }
        store.stop(site)
    }

    /// Um export no formato do Studio (wp-content, wp-config.php, sql/, meta.json), feito a partir de um site MySQL/MariaDB:
    /// importado, tem o endereço novo (também escapado e em https), responde e entra no wp-admin.
    private static func importRoundTrip(_ store: SiteStore, in tmp: URL, _ check: (Bool, String) -> Void) async {
        print("— Importação de ficheiro (formato Studio)")
        guard let config = configsForImport(store).first else { print("— sem MariaDB/MySQL livre, ignorado"); return }
        do {
            let original = try await store.create(name: "Selftest Origem", in: tmp, adminUser: "origem", adminPassword: "Origem-pw1",
                                                  database: config)
            // JSON dentro de JSON (Breakdance), https, e uma porta que só começa igual e não pode ser trocada.
            let esc = "\\\\\\/", oldHost = "localhost:\(original.port)"
            let mixed = { (host: String) in "a http:\(esc)\(esc)\(host)/x b https://\(host) c http://\(oldHost)0" }
            try await Runtime.php([Runtime.wpCli.path, "option", "update", "wpc_teste", mixed(oldHost)], cwd: original.folder)

            let export = tmp.appendingPathComponent("export")
            try FileManager.default.createDirectory(at: export.appendingPathComponent("sql"), withIntermediateDirectories: true)
            let server = LocalServer(original.database)
            let dump = ["mysqldump", "mariadb-dump"].compactMap { server.prefix?.appendingPathComponent("bin/\($0)") }
                .first { FileManager.default.isExecutableFile(atPath: $0.path) }!
            _ = try await Runtime.exec(dump, ["--no-defaults", "--socket=\(server.socket)", "-uroot",
                                              "--result-file=\(export.path)/sql/export.sql", original.database.name])
            try FileManager.default.copyItem(at: original.folder.appendingPathComponent("wp-content"), to: export.appendingPathComponent("wp-content"))
            try FileManager.default.copyItem(at: original.folder.appendingPathComponent("wp-config.php"), to: export.appendingPathComponent("wp-config.php"))
            try #"{"siteUrl":"x","phpVersion":"8.4"}"#.write(to: export.appendingPathComponent("meta.json"), atomically: true, encoding: .utf8)
            let zip = tmp.appendingPathComponent("Selftest Importado-2026-10-16-23-18.zip")
            _ = try await Runtime.exec(URL(fileURLWithPath: "/usr/bin/tar"),
                                       ["-a", "-cf", zip.path, "-C", export.path, "wp-content", "wp-config.php", "sql", "meta.json"])
            check(SiteStore.siteName(for: zip) == "Selftest Importado", "nome sugerido a partir do ficheiro")

            let site = try await store.importSite(from: zip, name: SiteStore.siteName(for: zip), into: tmp.appendingPathComponent("importados"),
                                                 database: config)
            let replaced = try await Runtime.php([Runtime.wpCli.path, "option", "get", "wpc_teste"], cwd: site.folder)
            check(replaced == mixed("localhost:\(site.port)").replacingOccurrences(of: "https://", with: "http://"),
                  "URLs escapadas e https trocadas; outras portas ficam (\(replaced))")
            check(site.database.name != original.database.name && site.database.engine.needsServer, "base de dados nova no servidor gerido")
            check(site.adminUser == "origem" && !site.adminPassword.isEmpty, "administrador do site de origem com palavra-passe nova")
            await store.start(site)
            var status = 0
            for _ in 0..<40 where status != 200 {
                try await Task.sleep(for: .milliseconds(250))
                status = ((try? await URLSession.shared.data(from: site.url))?.1 as? HTTPURLResponse)?.statusCode ?? 0
            }
            check(status == 200, "site importado responde 200")
            let valid = await store.credentialsAreValid(site)
            check(valid == true, "credenciais do site importado são válidas")
            store.stop(site)

            // Um wp-config que calcula a ligação em vez de a escrever ficava ligado à base de dados original.
            let before = try await Runtime.php([Runtime.wpCli.path, "option", "get", "home"], cwd: original.folder)
            let computed = try String(contentsOf: export.appendingPathComponent("wp-config.php"), encoding: .utf8)
                .replacing(#/define\( 'DB_(\w+)', ('[^']*') \)/#) { "define( 'DB_\($0.1)', trim( \($0.2) ) )" }
            try computed.write(to: export.appendingPathComponent("wp-config.php"), atomically: true, encoding: .utf8)
            let risky = tmp.appendingPathComponent("calculado.zip")
            _ = try await Runtime.exec(URL(fileURLWithPath: "/usr/bin/tar"),
                                       ["-a", "-cf", risky.path, "-C", export.path, "wp-content", "wp-config.php", "sql", "meta.json"])
            let refused = (try? await store.importSite(from: risky, name: "Calculado", into: tmp.appendingPathComponent("importados"), database: config)) == nil
            let after = try await Runtime.php([Runtime.wpCli.path, "option", "get", "home"], cwd: original.folder)
            let originalValid = await store.credentialsAreValid(original)
            check(computed.contains("trim( '\(original.database.name)' )") && refused && before == after && originalValid == true
                  && !FileManager.default.fileExists(atPath: tmp.appendingPathComponent("importados/calculado").path),
                  "importação que tocaria na base de dados original é recusada, e o original fica igual")

            await wpcenterRoundTrip(store, original, in: tmp, check)
            await wpvividImport(store, original, in: tmp, check)
        } catch {
            check(false, "importar site: \(error.localizedDescription)")
        }
    }

    /// Um backup WPvivid feito à mão como o do servidor (zips por parte do site, repartidos em .part001/.part002):
    /// escolhida só a primeira parte, entra tudo, com o endereço novo, e responde.
    private static func wpvividImport(_ store: SiteStore, _ original: Site, in tmp: URL, _ check: (Bool, String) -> Void) async {
        print("— Importar backup WPvivid")
        do {
            let fm = FileManager.default
            let src = tmp.appendingPathComponent("vivid-src"), out = tmp.appendingPathComponent("vivid")
            try fm.createDirectory(at: src, withIntermediateDirectories: true)
            try fm.createDirectory(at: out, withIntermediateDirectories: true)
            let prefix = "exemplo.pt_wpvivid-1a2b3c4d5e6f7_2026-10-17-10-00_backup_"
            let tar = { (args: [String]) async throws in
                let (status, output) = try await Runtime.exec(URL(fileURLWithPath: "/usr/bin/tar"), ["-a", "-cf"] + args)
                if status != 0 { throw AppError(verbatim: output) }
            }
            let server = LocalServer(original.database)
            let dump = ["mysqldump", "mariadb-dump"].compactMap { server.prefix?.appendingPathComponent("bin/\($0)") }
                .first { fm.isExecutableFile(atPath: $0.path) }!
            _ = try await Runtime.exec(dump, ["--no-defaults", "--socket=\(server.socket)", "-uroot",
                                              "--result-file=\(src.path)/\(prefix)db.sql", original.database.name])
            try await tar(["\(src.path)/\(prefix)db.zip", "-C", src.path, "\(prefix)db.sql"])
            let content = original.folder.appendingPathComponent("wp-content").path
            try await tar(["\(src.path)/\(prefix)core.zip", "--exclude", "./wp-content", "-C", original.folder.path, "."])
            try await tar(["\(src.path)/\(prefix)plugin.zip", "-C", content, "plugins"])
            try await tar(["\(src.path)/\(prefix)themes.zip", "-C", content, "themes"])
            try await tar(["\(src.path)/\(prefix)content.zip", "--exclude", "./plugins", "--exclude", "./themes", "-C", content, "."])
            try #"{"php_version":"8.4.1","home_url":"https://exemplo.pt"}"#
                .write(to: src.appendingPathComponent("wpvivid_package_info.json"), atomically: true, encoding: .utf8)
            let part1 = out.appendingPathComponent("\(prefix)all.part001.zip")
            try await tar([part1.path, "-C", src.path, "wpvivid_package_info.json", "\(prefix)db.zip", "\(prefix)core.zip"])
            try await tar([out.appendingPathComponent("\(prefix)all.part002.zip").path, "-C", src.path, "wpvivid_package_info.json",
                           "\(prefix)plugin.zip", "\(prefix)themes.zip", "\(prefix)content.zip"])

            let peek = ExportOrigin.peek(part1)
            check(peek.origin == .wpvivid && peek.name == "exemplo.pt", "backup reconhecido como WPvivid (\(peek.name))")
            let site = try await store.importSite(from: part1, name: "Selftest WPvivid", into: tmp.appendingPathComponent("vivid-importados"),
                                                   database: DatabaseConfig(engine: original.database.engine, targetVersion: original.database.targetVersion))
            let plugins = { (dir: String) in Set((try? fm.contentsOfDirectory(atPath: dir + "/plugins")) ?? []) }
            check(!plugins(content).isEmpty && plugins(site.path + "/wp-content") == plugins(content)
                  && fm.fileExists(atPath: site.path + "/wp-content/mu-plugins") && !fm.fileExists(atPath: site.path + "/sql")
                  && !fm.fileExists(atPath: site.path + "/wpvivid_package_info.json"),
                  "as duas partes entram, cada zip no sítio certo e sem restos do backup")
            let value = try await Runtime.php([Runtime.wpCli.path, "option", "get", "wpc_ida_volta"], cwd: site.folder)
            check(value == "\(site.url.absoluteString)/x", "WPvivid: endereço trocado (\(value))")
            let revisions = try await Runtime.php([Runtime.wpCli.path, "eval", "echo WP_POST_REVISIONS;"], cwd: site.folder)
            check(revisions == "7", "WPvivid: definições próprias do wp-config.php mantidas (\(revisions))")
            await store.start(site)
            var status = 0
            for _ in 0..<40 where status != 200 {
                try await Task.sleep(for: .milliseconds(250))
                status = ((try? await URLSession.shared.data(from: site.url))?.1 as? HTTPURLResponse)?.statusCode ?? 0
            }
            let valid = await store.credentialsAreValid(site)
            check(status == 200 && valid == true, "WPvivid: site responde 200 e entra com a palavra-passe nova")
            store.stop(site)
        } catch {
            check(false, "importar backup WPvivid: \(error.localizedDescription)")
        }
    }

    /// Exportar para outra WP Center e importar de volta: mesmo motor, endereço novo, responde e entra.
    private static func wpcenterRoundTrip(_ store: SiteStore, _ original: Site, in tmp: URL, _ check: (Bool, String) -> Void) async {
        let label = original.database.engine.title
        print("— Exportar e importar entre WP Centers (\(label))")
        do {
            // Definições próprias; o WP_HOME prendia a cópia ao endereço do original.
            let configFile = original.folder.appendingPathComponent("wp-config.php")
            let before = try String(contentsOf: configFile, encoding: .utf8)
                .replacingOccurrences(of: "define( 'WP_DEBUG', false );", with: """
                    $db_password = 'SEGREDO';
                    define( 'WP_DEBUG', true );
                    define( 'WP_DEBUG_DISPLAY', false );
                    define( 'WP_DEBUG_LOG', true );
                    define( 'WP_POST_REVISIONS', 7 );
                    define( 'WPC_TEXTO', "l'água" );
                    define( 'WP_HOME', '\(original.url.absoluteString)' );
                    """)
                // Outro prefixo no SQLite: sem SQL no ficheiro, a cópia só o sabe pelo wp-config.
                .replacingOccurrences(of: "$table_prefix = 'wp_';", with: "$table_prefix = '\(original.database.engine == .sqlite ? "xy_" : "wp_")';")
            try before.write(to: configFile, atomically: true, encoding: .utf8)
            if original.database.engine == .sqlite {
                try await Runtime.php([Runtime.wpCli.path, "core", "install", "--url=\(original.url.absoluteString)", "--title=x", "--skip-email",
                                       "--admin_user=\(original.adminUser)", "--admin_password=\(original.adminPassword)", "--admin_email=a@localhost.test"],
                                      cwd: original.folder)
            }
            try await Runtime.php([Runtime.wpCli.path, "option", "update", "wpc_ida_volta", "\(original.url.absoluteString)/x"], cwd: original.folder)
            let file = try await store.exportForWPCenter(original, to: tmp.appendingPathComponent("exportacoes"))
            let peek = ExportOrigin.peek(file)
            check(peek.origin == .wpcenter && peek.name == original.name, "\(label): ficheiro reconhecido como WP Center (\(peek.name))")
            let entries = Runtime.output("/usr/bin/zipinfo", ["-1", file.path]).split(separator: "\n")
            check(entries.contains("site/wp-login.php") && !entries.contains("site/wp-config.php"),
                  "\(label): o ficheiro não leva o wp-config.php (palavra-passe da base de dados e chaves)")
            let marker = Runtime.output("/usr/bin/unzip", ["-p", file.path, "wpcenter.json"])
            check(marker.contains("WPC_TEXTO") && !marker.contains("SEGREDO") && (original.database.password.isEmpty || !marker.contains(original.database.password)),
                  "\(label): o ficheiro leva as definições próprias sem a palavra-passe da base de dados")
            let copy = try await store.importSite(from: file, name: "\(original.name) Cópia", into: tmp.appendingPathComponent("copias"))
            check(copy.database.engine == original.database.engine && copy.database.targetVersion == original.database.targetVersion
                  && copy.php == original.php, "\(label): mesmo motor, versão e PHP")
            let value = try await Runtime.php([Runtime.wpCli.path, "option", "get", "wpc_ida_volta"], cwd: copy.folder)
            check(value == "\(copy.url.absoluteString)/x", "\(label): endereço trocado na cópia (\(value))")
            await store.start(copy)
            var status = 0
            for _ in 0..<40 where status != 200 {
                try await Task.sleep(for: .milliseconds(250))
                status = ((try? await URLSession.shared.data(from: copy.url))?.1 as? HTTPURLResponse)?.statusCode ?? 0
            }
            let valid = await store.credentialsAreValid(copy)
            check(status == 200 && valid == true, "\(label): cópia responde 200 e entra com a palavra-passe nova")
            store.stop(copy)

            let dup = try await store.duplicate(original, name: "\(original.name) Duplicado")
            let dupValue = try await Runtime.php([Runtime.wpCli.path, "option", "get", "wpc_ida_volta"], cwd: dup.folder)
            check(dup.folder.deletingLastPathComponent().standardizedFileURL == original.folder.deletingLastPathComponent().standardizedFileURL
                  && dup.database.engine == original.database.engine && dupValue == "\(dup.url.absoluteString)/x",
                  "\(label): duplicar cria a cópia ao lado do original, com o mesmo motor e endereço novo")

            for site in [copy, dup] {
                let own = try await Runtime.php([Runtime.wpCli.path, "eval", "echo json_encode([WP_DEBUG, WP_DEBUG_DISPLAY, WP_DEBUG_LOG, WP_POST_REVISIONS, bin2hex(WPC_TEXTO), defined('WP_HOME')]);"], cwd: site.folder)
                check(own == #"[true,false,true,7,"6c27c3a1677561",false]"#, "\(label): a cópia mantém as definições próprias do wp-config.php (\(own))")
            }
            check(try String(contentsOf: configFile, encoding: .utf8) == before, "\(label): o wp-config.php do original não muda")
            let home = try await Runtime.php([Runtime.wpCli.path, "option", "get", "home"], cwd: original.folder)
            let originalValid = await store.credentialsAreValid(original)
            check(home == original.url.absoluteString && originalValid == true, "\(label): o original fica igual depois de exportar e duplicar")
        } catch {
            check(false, "\(label): exportar/importar entre WP Centers: \(error.localizedDescription)")
        }
    }

    /// Backup completo e restauro "noutro Mac": outra pasta de estado, sem a pasta de origem dos sites.
    private static func backupRoundTrip(_ store: SiteStore, in tmp: URL, _ check: (Bool, String) -> Void) async {
        print("— Backup completo e restauro")
        let fm = FileManager.default
        typealias Name = BackupCenter.Name
        let key = BackupCenter.newKey(), day = Date(timeIntervalSince1970: 1_790_000_000)
        func name(_ days: Double, key: String = key, complete: Bool = true) -> Name { Name(date: day.addingTimeInterval(days * 86400), key: key, complete: complete) }
        check(Name(file: name(0).file) == name(0) && Name(file: name(0, complete: false).file) == name(0, complete: false)
              && Name(file: "WP Center.sparseimage") == nil && Name(file: name(0).file + " cópia") == nil, "nomes dos backups reconhecidos")
        let all = [name(-1), name(-2, complete: false), name(-3, key: "outra"), name(1)]
        check(BackupCenter.replaced(by: name(0), in: all) == [name(-1), name(-2, complete: false)]
              && BackupCenter.replaced(by: name(0, complete: false), in: all) == [name(-2, complete: false)],
              "a cópia nova só substitui as anteriores da mesma chave; uma incompleta nunca apaga uma boa")
        func copy(_ name: Name, _ uploaded: Bool?) -> BackupCenter.Copy { .init(url: tmp.appendingPathComponent(name.file), name: name, bytes: 1, uploaded: uploaded) }
        func disposable(_ uploaded: Bool?, needsUpload: Bool) -> [Name] {
            BackupCenter.disposable([copy(name(0), uploaded), copy(name(-1), true), copy(name(-2), true), copy(name(-1, key: "outra"), true)],
                                    keyID: name(0).keyID, needsUpload: needsUpload).map(\.name)
        }
        check(disposable(false, needsUpload: true) == [name(-2)] && disposable(nil, needsUpload: true) == [name(-2)]
              && disposable(true, needsUpload: true) == [name(-1), name(-2)] && disposable(nil, needsUpload: false) == [name(-1), name(-2)],
              "no iCloud a cópia anterior só se apaga depois de a nova estar enviada")
        let now = Date()
        check(BackupCenter.isDue(last: nil, attempt: nil) && BackupCenter.isDue(last: now.addingTimeInterval(-86400), attempt: now.addingTimeInterval(-86400))
              && !BackupCenter.isDue(last: now.addingTimeInterval(-3600), attempt: nil) && !BackupCenter.isDue(last: nil, attempt: now.addingTimeInterval(-3600)),
              "backup diário: uma vez por dia, e 4 h de espera depois de falhar")
        do {
            let root = tmp.appendingPathComponent("backup"), home = root.appendingPathComponent("Sites"), extra = root.appendingPathComponent("Código")
            let destination = root.appendingPathComponent("destino")
            for folder in [home, extra, destination] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
            // As bases de dados são as do servidor do teste: a porta é fixa por versão e não pode haver dois.
            func storage(_ name: String) throws -> URL {
                let url = root.appendingPathComponent(name)
                try fm.createDirectory(at: url, withIntermediateDirectories: true)
                try? fm.createDirectory(at: store.storage.appendingPathComponent("Databases"), withIntermediateDirectories: true)
                try fm.createSymbolicLink(at: url.appendingPathComponent("Databases"), withDestinationURL: store.storage.appendingPathComponent("Databases"))
                return url
            }
            let originStorage = try storage("estado-origem"), origin = SiteStore(storage: originStorage)
            var configs = [DatabaseConfig(engine: .sqlite, targetVersion: "")]
            for engine in [DatabaseEngine.mariadb, .mysql] {
                if let config = configsForImport(store).first(where: { $0.engine == engine }) {
                    try await store.ensureRunning(LocalServer(config))
                    configs.append(config)
                }
            }
            for config in configs {
                let site = try await origin.create(name: "Loja \(config.engine.title)", in: home, adminUser: "origem", adminPassword: "Origem-pw1", database: config)
                try await Runtime.php([Runtime.wpCli.path, "option", "update", "wpc_backup", "\(site.url.absoluteString)/ação"], cwd: site.folder)
                let config = site.folder.appendingPathComponent("wp-config.php")
                try String(contentsOf: config, encoding: .utf8).replacingOccurrences(of: "define( 'WP_DEBUG', false );",
                    with: "define( 'WP_DEBUG', false );\ndefine( 'WP_HOME', '\(site.url.absoluteString)' ); // só meu").write(to: config, atomically: true, encoding: .utf8)
                try fm.createDirectory(at: site.folder.appendingPathComponent("wp-content/uploads/.oculta"), withIntermediateDirectories: true)
                try "é".write(to: site.folder.appendingPathComponent("wp-content/uploads/.oculta/ação.txt"), atomically: true, encoding: .utf8)
            }
            try fm.createDirectory(at: home.appendingPathComponent("-solta/.git"), withIntermediateDirectories: true)
            try "projeto".write(to: home.appendingPathComponent("-solta/.git/HEAD"), atomically: true, encoding: .utf8)
            try fm.createSymbolicLink(atPath: home.appendingPathComponent("-solta/atalho").path, withDestinationPath: ".git/HEAD")
            try "código".write(to: extra.appendingPathComponent("main.swift"), atomically: true, encoding: .utf8)
            let live = LiveStore(storage: originStorage)
            live.addMissing([LiveSite(name: "Cliente", url: URL(string: "https://exemplo.test")!, restBase: "https://exemplo.test/wp-json", user: "ana", password: "abcd efgh")])

            let foreign = destination.appendingPathComponent("fotografias.zip"), other = destination.appendingPathComponent(name(-1, key: "outra").file)
            let old = destination.appendingPathComponent(name(-1).file)
            for file in [foreign, other, old] { try Data("x".utf8).write(to: file) }
            let missing = root.appendingPathComponent("disco desligado")
            let result = try await BackupCenter(store: origin, live: live).run(to: [destination, missing], key: key, sitesDirectory: home, extraFolders: [extra, missing], date: day)
            let file = destination.appendingPathComponent(name(0).file)
            check(result.manifest.problems.isEmpty && result.failures.isEmpty && result.manifest.notes.count == 2 && result.files == [file],
                  "backup completo, com aviso do que não estava ligado \(result.manifest.problems + result.failures)")
            let kept = try fm.contentsOfDirectory(atPath: destination.path).count
            check(!fm.fileExists(atPath: old.path) && fm.fileExists(atPath: foreign.path) && fm.fileExists(atPath: other.path) && kept == 3, "só a cópia anterior desta chave é apagada")
            check(Runtime.output("/usr/bin/hdiutil", ["isencrypted", file.path]).contains("encrypted: YES")
                  && !fm.fileExists(atPath: missing.path), "a cópia fica cifrada, e um disco desligado não vira uma pasta no Mac")

            // Um site que já não se lê: a cópia fica marcada e a boa não se perde.
            let brokenStore = SiteStore(storage: root.appendingPathComponent("estado-partido"))
            try brokenStore.add(Site(name: "Perdido", path: root.appendingPathComponent("não existe").path, port: 1, adminPassword: "p", wpVersion: "7",
                                     database: DatabaseConfig(engine: .sqlite)))
            let broken = try await BackupCenter(store: brokenStore, live: live).run(to: [destination], key: key, sitesDirectory: root.appendingPathComponent("vazia"),
                                                                                    date: day.addingTimeInterval(86400))
            check(broken.manifest.problems.count == 1 && broken.files.first?.lastPathComponent == name(1, complete: false).file && fm.fileExists(atPath: file.path),
                  "backup incompleto fica assinalado e não apaga o último completo")

            // "Outro Mac": os sites, a pasta de código e o estado desapareceram.
            let lost = root.appendingPathComponent("perdido")
            try fm.moveItem(at: home, to: lost)
            try fm.removeItem(at: extra)
            let targetStorage = try storage("estado-novo"), target = SiteStore(storage: targetStorage), targetLive = LiveStore(storage: targetStorage)
            let center = BackupCenter(store: target, live: targetLive), newHome = root.appendingPathComponent("Sites novos")
            check((try? await center.open(file, key: "errada")) == nil, "sem a chave certa o backup não abre")
            let opened = try await center.open(file, key: " \(key.uppercased())\n")
            check(opened.manifest.sites.map(\.id) == origin.sites.map(\.id) && BackupCenter.missingServers(for: origin.sites).isEmpty, "o índice traz os sites todos")
            // A porta do primeiro site fica ocupada: tem de vir com outro endereço.
            let squatter = Process()
            squatter.executableURL = Runtime.php
            squatter.arguments = ["-S", "127.0.0.1:\(origin.sites[0].port)", "-t", destination.path]
            squatter.standardOutput = FileHandle.nullDevice
            squatter.standardError = FileHandle.nullDevice
            try squatter.run()
            defer { squatter.terminate() }
            for _ in 0..<40 where SiteStore.isPortFree(origin.sites[0].port) { try await Task.sleep(for: .milliseconds(100)) }
            let problems = try await center.restore(opened, sites: Set(origin.sites.map(\.id)), everythingElse: true, sitesDirectory: newHome)
            check(problems.isEmpty && target.sites.count == origin.sites.count, "restauro sem falhas \(problems)")
            for (index, before) in origin.sites.enumerated() {
                guard let after = target.sites.first(where: { $0.id == before.id }) else { check(false, "\(before.name): voltou"); continue }
                check(after.name == before.name && after.adminPassword == before.adminPassword && after.php == before.php
                      && (index == 0 ? after.port != before.port : after.port == before.port), "\(before.name): mesmo nome, palavra-passe, PHP e porta (se estiver livre)")
                let source = lost.appendingPathComponent(before.folder.lastPathComponent)
                let differences = Runtime.output("/usr/bin/diff", ["-rq", "-x", "WPCENTER.md", "-x", "wp-config.php", "-x", "database", source.path, after.path])
                check(differences.isEmpty, "\(before.name): os ficheiros são iguais \(differences.prefix(300))")
                let value = try await Runtime.php([Runtime.wpCli.path, "option", "get", "wpc_backup"], cwd: after.folder)
                let config = try String(contentsOf: after.folder.appendingPathComponent("wp-config.php"), encoding: .utf8)
                let salt = try String(contentsOf: source.appendingPathComponent("wp-config.php"), encoding: .utf8).split(separator: "\n").first { $0.contains("'AUTH_KEY'") }
                check(value == "\(after.url.absoluteString)/ação" && config.contains("'\(after.url.absoluteString)' ); // só meu") && salt.map { config.contains($0) } == true,
                      "\(before.name): conteúdo, definições e chaves do wp-config.php (\(value))")
                await target.start(after)
                var status = 0
                for _ in 0..<40 where status != 200 {
                    try await Task.sleep(for: .milliseconds(250))
                    status = ((try? await URLSession.shared.data(from: after.url))?.1 as? HTTPURLResponse)?.statusCode ?? 0
                }
                let valid = await target.credentialsAreValid(after)
                check(status == 200 && valid == true, "\(before.name): responde 200 e entra com a palavra-passe de sempre")
                target.stop(after)
            }
            check(targetLive.sites == live.sites && targetLive.sites.first?.password == "abcd efgh" && LiveStore(storage: targetStorage).sites == live.sites,
                  "as ligações aos sites live voltam com a palavra-passe")
            check((try? String(contentsOf: newHome.appendingPathComponent("-solta/atalho"), encoding: .utf8)) == "projeto"
                  && (try? String(contentsOf: extra.appendingPathComponent("main.swift"), encoding: .utf8)) == "código", "as outras pastas voltam")
            // Outra vez, com tudo já no sítio: só acrescenta uma cópia ao lado.
            let first = target.sites[0]
            let again = try await center.restore(opened, sites: [first.id], everythingElse: true, sitesDirectory: newHome)
            check(again.isEmpty && target.sites.count == origin.sites.count + 1 && target.sites.last?.folder != first.folder && target.sites.last?.id != first.id
                  && targetLive.sites.count == 1, "restaurar um site que já existe cria uma cópia ao lado \(again)")
            await center.close(opened)
            check(!fm.fileExists(atPath: opened.directory.path), "a imagem é fechada no fim")
        } catch {
            check(false, "backup e restauro: \(error.localizedDescription)")
        }
    }

    /// Servidores instalados e livres, ou já arrancados por este teste (um ativo de outra forma pertence à app em uso).
    private static func configsForImport(_ store: SiteStore) -> [DatabaseConfig] {
        [DatabaseEngine.mariadb, .mysql].flatMap { engine in
            (LocalServer.homebrewVersions[engine] ?? []).reversed().map { DatabaseConfig(engine: engine, targetVersion: $0) }
        }
        .filter { LocalServer($0).isInstalled && (SiteStore.isPortFree(LocalServer($0).port) || store.databaseServers[LocalServer($0)] != nil) }
    }

    private static func isListening(port: Int) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-f", "127.0.0.1:\(port)"]
        p.standardOutput = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
        return p.terminationStatus == 0
    }
}
