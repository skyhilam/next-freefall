import Foundation
import Testing
@testable import FreefallCore

/// `open "name"`: the line instant commands send for "open Safari" and
/// "open the Downloads folder" (src/freefall/instant.py).
@Suite struct OpenCommandTests {
    @Test func parses() throws {
        #expect(CommandParser.parse("open \"Safari\"")?.command == .open(target: "Safari"))
        #expect(CommandParser.parse("open \"~/Projects\"")?.command == .open(target: "~/Projects"))
        #expect(CommandParser.parse("open \"\"")?.command == nil)
        #expect(CommandParser.parse("Open the app and click Send") == nil)  // prose
        let c = Command.open(target: "Safari")
        #expect(c.verb == "open" && c.isMutating && c.point == nil)
        var held = HeldState()
        #expect(try EventPlanner.plan(c, mapping: nil, held: &held).isEmpty)  // no input events
    }

    let home = "/Homes/me"
    let folders: Set<String> = ["/Homes/me", "/Homes/me/Downloads", "/Homes/me/Desktop", "/Homes/me/Projects", "/Applications"]
    let apps: [String: [String]] = [
        "/Applications": ["Safari.app", "Visual Studio Code.app", "Notes.txt"],
        "/System/Applications": ["System Settings.app", "Notes.app"],
        "/System/Applications/Utilities": ["Terminal.app"],
    ]

    func resolve(_ name: String) -> OpenTarget? {
        OpenTarget.resolve(name, home: home, isFolder: { folders.contains($0) }, list: { apps[$0] ?? [] })
    }

    @Test func resolvesFoldersAndApps() {
        #expect(resolve("downloads") == .folder(path: "/Homes/me/Downloads"))
        #expect(resolve("Desktop") == .folder(path: "/Homes/me/Desktop"))
        #expect(resolve("home") == .folder(path: "/Homes/me"))
        #expect(resolve("applications") == .folder(path: "/Applications"))
        #expect(resolve("~/Projects") == .folder(path: "/Homes/me/Projects"))
        #expect(resolve("~") == .folder(path: "/Homes/me"))
        #expect(resolve("safari") == .app(path: "/Applications/Safari.app"))
        #expect(resolve("visual studio code") == .app(path: "/Applications/Visual Studio Code.app"))
        #expect(resolve("System Settings") == .app(path: "/System/Applications/System Settings.app"))
        #expect(resolve("terminal.app") == .app(path: "/System/Applications/Utilities/Terminal.app"))
        #expect(resolve("Notes") == .app(path: "/System/Applications/Notes.app"))  // never Notes.txt
    }

    @Test func refusesFilesMissingThingsAndTraversal() {
        #expect(resolve("Nonexistent") == nil)
        #expect(resolve("") == nil)
        #expect(resolve("~/Projects/../../../etc") == nil)  // standardized, not a known folder
        #expect(resolve("/etc/passwd") == nil)  // only plain folders, never files
        #expect(resolve("~/Downloads/../Desktop") == .folder(path: "/Homes/me/Desktop"))
        #expect(resolve("Utilities/Terminal") == nil)  // app names have no slash
        #expect(resolve("~someone") == nil)
    }

    @Test func resolvesSafePreviewFilesAndNormalizesMacOSScreenshotSpaces() {
        let shotReal = "/Homes/me/Downloads/Screenshot 2026-12-20 at 2.38.52\u{202F}AM.png"
        let docPDF = "/Homes/me/Documents/report.pdf"
        let picHEIC = "/Homes/me/Pictures/photo.heic"
        let deskJPG = "/Homes/me/Desktop/snap.JPG"
        let files: Set<String> = [
            shotReal,
            docPDF,
            picHEIC,
            deskJPG,
            "/Homes/me/Downloads/run.sh",
            "/Homes/me/Downloads/secret.txt",
            "/Homes/me/Downloads/.hidden.png",
            "/Homes/me/Downloads/.ssh/pic.png",
            "/Homes/me/.ssh/pic.png",
            "/Homes/me/Projects/chart.png",
            "/etc/passwd",
        ]
        let entries: [String: [String]] = [
            "/Homes/me/Downloads": [
                "Screenshot 2026-12-20 at 2.38.52\u{202F}AM.png",
                ".hidden.png",
                "run.sh",
                "secret.txt",
            ],
            "/Homes/me/Documents": ["report.pdf"],
            "/Homes/me/Pictures": ["photo.heic"],
            "/Homes/me/Desktop": ["snap.JPG"],
        ]
        func resolveFile(_ name: String, realPath: (String) -> String = { $0 }) -> OpenTarget? {
            OpenTarget.resolve(name, home: home, isFolder: { folders.contains($0) },
                               list: { entries[$0] ?? apps[$0] ?? [] },
                               isFile: { files.contains($0) },
                               realPath: realPath)
        }
        #expect(resolveFile(shotReal) == .previewFile(path: shotReal))
        #expect(resolveFile("~/Downloads/Screenshot 2026-12-20 at 2.38.52 AM.png") == .previewFile(path: shotReal))
        #expect(resolveFile("Downloads/Screenshot 2026-12-20 at 2.38.52 AM.png") == .previewFile(path: shotReal))
        #expect(resolveFile(docPDF) == .previewFile(path: docPDF))
        #expect(resolveFile("~/Pictures/photo.heic") == .previewFile(path: picHEIC))
        #expect(resolveFile("desktop/snap.JPG") == .previewFile(path: deskJPG))
    }

    @Test func refusesUnsafeFilesHiddenPathsAndSymlinkEscapes() {
        let files: Set<String> = [
            "/Homes/me/Downloads/run.sh",
            "/Homes/me/Downloads/secret.txt",
            "/Homes/me/Downloads/.hidden.png",
            "/Homes/me/Downloads/.ssh/pic.png",
            "/Homes/me/.ssh/pic.png",
            "/Homes/me/Projects/chart.png",
            "/Homes/me/Downloads/link.png",
            "/Homes/me/Downloads/link_ssh.png",
            "/etc/passwd",
        ]
        func resolveFile(_ name: String, realPath: (String) -> String = { $0 }) -> OpenTarget? {
            OpenTarget.resolve(name, home: home, isFolder: { folders.contains($0) },
                               list: { _ in [] },
                               isFile: { files.contains($0) },
                               realPath: realPath)
        }
        #expect(resolveFile("/etc/passwd") == nil)
        #expect(resolveFile("~/Downloads/run.sh") == nil)
        #expect(resolveFile("~/Downloads/secret.txt") == nil)
        #expect(resolveFile("~/Downloads/.hidden.png") == nil)
        #expect(resolveFile("~/Downloads/.ssh/pic.png") == nil)
        #expect(resolveFile("~/.ssh/pic.png") == nil)
        #expect(resolveFile("~/Projects/chart.png") == nil)
        // Symlink escaping allowed folders or pointing to non-preview target must be refused.
        let escapedPasswd = resolveFile("~/Downloads/link.png") { $0.hasSuffix("link.png") ? "/etc/passwd" : $0 }
        #expect(escapedPasswd == nil)
        let escapedSSH = resolveFile("~/Downloads/link_ssh.png") {
            $0.hasSuffix("link_ssh.png") ? "/Homes/me/.ssh/id.png" : $0
        }
        #expect(escapedSSH == nil)
    }
}
