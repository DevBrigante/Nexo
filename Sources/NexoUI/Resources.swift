import CoreText
import Foundation

enum Resources {
    private static var isInsideApp: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    static func url(_ file: String) -> URL? {
        if let url = Bundle.main.resourceURL?.appending(path: "Fonts/\(file)"), exists(url) {
            return url
        }
        // Inside the .app, `Bundle.module` must not be touched: it aborts the process when it does not find the bundle.
        guard !isInsideApp, let url = Bundle.module.resourceURL?.appending(path: "Fonts/\(file)"), exists(url)
        else { return nil }
        return url
    }

    /// Names of the resources that are missing or do not load.
    static func check() -> [String] {
        let fonts = ["InterVariable.ttf", "JetBrainsMono-Variable.ttf"]
        var licenses = ["Inter-LICENSE.txt", "JetBrainsMono-LICENSE.txt"]
        if isInsideApp { licenses.append("SwiftTerm-LICENSE.txt") }

        var failures = fonts.filter { file in
            guard let url = url(file),
                  let list = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor]
            else { return true }
            return list.isEmpty
        }
        failures += licenses.filter { file in
            guard let url = url(file), let data = try? Data(contentsOf: url) else { return true }
            return data.isEmpty
        }
        let rect = CGRect(origin: .zero, size: Metrics.Toolbar.size)
        failures += Icon.allCases.filter { $0.path(in: rect).isEmpty }.map { "icon-\($0.rawValue)" }
        return failures
    }

    private static func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
    }
}
