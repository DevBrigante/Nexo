import CoreText
import Foundation
import NexoProtocol

enum Resources {
    private static var isInsideApp: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    static func url(_ file: String, in folder: String = "Fonts") -> URL? {
        if let url = Bundle.main.resourceURL?.appending(path: "\(folder)/\(file)"), exists(url) {
            return url
        }
        // Inside the .app, `Bundle.module` must not be touched: it aborts the process when it does not find the bundle. The app
        // does not even carry it, because it holds the path of the folder where it was built.
        #if NEXO_APP
        return nil
        #else
        guard !isInsideApp, let url = Bundle.module.resourceURL?.appending(path: "\(folder)/\(file)"), exists(url)
        else { return nil }
        return url
        #endif
    }

    static func iconURL(_ file: String) -> URL? {
        url(file, in: "Icons")
    }

    /// Names of the resources that are missing or do not load.
    static func check(
        iconLoader: (String) -> Data? = { file in
            guard let url = iconURL(file) else { return nil }
            return try? Data(contentsOf: url)
        }
    ) -> [String] {
        var licenses = Fonts.licenses
        if isInsideApp { licenses.append("SwiftTerm-LICENSE.txt") }

        var failures = Fonts.files.filter { file in
            guard let url = url(file),
                  let list = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor]
            else { return true }
            return list.isEmpty
        }
        failures += licenses.filter { file in
            guard let url = url(file), let data = try? Data(contentsOf: url) else { return true }
            return data.isEmpty
        }
        let rect = CGRect(origin: .zero, size: CGSize(width: Metrics.Button.roundIcon, height: Metrics.Button.roundIcon))
        failures += Icon.allCases.filter { $0.path(in: rect).isEmpty }.map { "icon-\($0.rawValue)" }

        let checkPixels = Int(Metrics.TerminalFrame.icon)
        let svgFiles = AgentArtwork.requiredFiles + BrandArtwork.requiredFiles
        for file in svgFiles {
            guard let data = iconLoader(file) else {
                failures.append("icon-\(file): missing")
                continue
            }
            switch VectorDrawing.parseResult(data) {
            case .failure(let error):
                failures.append("icon-\(file): \(error)")
            case .success(let drawing):
                guard let image = drawing.render(pixelWidth: checkPixels, pixelHeight: checkPixels),
                      VectorDrawing.hasVisiblePixel(image)
                else {
                    failures.append("icon-\(file): empty")
                    continue
                }
            }
        }

        if isInsideApp {
            failures += checkAppIcon()
            if AppChannel.current == .production {
                let sparkleLicense = Bundle.main.resourceURL?.appending(path: "Sparkle-LICENSE.txt")
                if sparkleLicense.flatMap({ try? Data(contentsOf: $0) })?.isEmpty != false {
                    failures.append("Sparkle-LICENSE.txt")
                }
            }
        }
        return failures
    }

    private static func checkAppIcon() -> [String] {
        var failures: [String] = []
        let expected = BrandArtwork.iconName(for: AppChannel.current)
        let info = Bundle.main.infoDictionary
        if info?["CFBundleIconName"] as? String != expected {
            failures.append("app-icon-name")
        }
        let iconFile = info?["CFBundleIconFile"] as? String
        if iconFile != expected && iconFile != "\(expected).icns" {
            failures.append("app-icon-file")
        }
        if let resources = Bundle.main.resourceURL {
            for file in ["Assets.car", "\(expected).icns"] {
                let url = resources.appending(path: file)
                guard let data = try? Data(contentsOf: url), !data.isEmpty else {
                    failures.append(file)
                    continue
                }
            }
        } else {
            failures.append("Assets.car")
            failures.append("\(expected).icns")
        }
        return failures
    }

    private static func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
    }
}
