import AppKit
import ServiceManagement

@main
struct Replika {
    @MainActor
    static func main() {
        let args = CommandLine.arguments
        if args.count == 2 && (args[1] == "--enable-login-item" || args[1] == "--login-item-status") {
            do {
                let service = SMAppService.mainApp
                if args[1] == "--enable-login-item", service.status == .notRegistered || service.status == .notFound {
                    try service.register()
                }
                switch service.status {
                case .enabled: print("Login item: enabled")
                case .requiresApproval: print("Login item: requires approval")
                case .notRegistered: print("Login item: not registered")
                case .notFound: print("Login item: application not found")
                @unknown default: print("Login item: unknown status")
                }
            } catch {
                report(error)
            }
            return
        }
        if args.count == 3 && args[1] == "--verify-localizations" {
            do {
                let translations = try AppLanguage.loadTranslations(from: URL(fileURLWithPath: args[2]))
                print("Verified \(translations.count) languages.")
            } catch {
                report(error)
            }
            return
        }
        if args.count == 3 && args[1] == "--make-app-icon" {
            do {
                try IconArtwork.writeAppIcon(to: URL(fileURLWithPath: args[2]))
            } catch {
                report(error)
            }
            return
        }
        if args.count == 2 || args.count == 3, args[1] == "--verify-codex" {
            do {
                let mode: RewriteMode = args.last == "compose" ? .compose : .edit
                print(try CodexCLI.rewrite(
                    String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self),
                    prompt: AppLanguage.resolve("").prompt(for: mode),
                    tone: .informal,
                    mode: mode
                ))
            } catch {
                report(error)
            }
            return
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let controller = PanelController()
        app.delegate = controller
        withExtendedLifetime(controller) { app.run() }
    }

    @MainActor
    static func makeMainMenu(_ language: AppLanguage) -> NSMenu {
        let menu = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: language.appName)
        appMenu.addItem(withTitle: language.text(.quit), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        menu.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: language.text(.editMenu))
        edit.addItem(withTitle: language.text(.undo), action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: language.text(.redo), action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: language.text(.cut), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: language.text(.copy), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: language.text(.paste), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: language.text(.selectAll), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        menu.addItem(editItem)
        return menu
    }

    private static func report(_ error: Error) -> Never {
        FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
        exit(1)
    }
}
