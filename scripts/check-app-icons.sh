#!/bin/bash
# Checks the compiled app icons across all three channels in dist/: each .icns opens, carries the expected sizes,
# is not the generic macOS app icon, and differs from the other channels. Exports one PNG per channel into the given
# output directory for visual review.
set -euo pipefail

cd "$(dirname "$0")/.."

fail() {
    echo "check-app-icons: $1" >&2
    exit 1
}

[ $# -eq 1 ] || fail "usage: check-app-icons.sh <output-png-dir>"
out_dir=$1
mkdir -p "$out_dir"

check_bundle() {
    local channel=$1 app=$2 icon=$3
    local plist="$app/Contents/Info.plist"
    local actual_name actual_file
    [ -d "$app" ] || fail "app not found for $channel: $app"
    [ -f "$plist" ] || fail "Info.plist not found for $channel: $plist"
    actual_name=$(plutil -extract CFBundleIconName raw -o - "$plist") || fail "CFBundleIconName missing in $app"
    actual_file=$(plutil -extract CFBundleIconFile raw -o - "$plist") || fail "CFBundleIconFile missing in $app"
    [ "$actual_name" = "$icon" ] || fail "wrong CFBundleIconName in $app: $actual_name (expected $icon)"
    [ "$actual_file" = "$icon" ] || fail "wrong CFBundleIconFile in $app: $actual_file (expected $icon)"
    [ -s "$app/Contents/Resources/Assets.car" ] || fail "Assets.car missing or empty in $app"
    [ -s "$app/Contents/Resources/$icon.icns" ] || fail "$icon.icns missing or empty in $app"
}

check_bundle production "dist/Nexo.app" Nexo
check_bundle staging "dist/Nexo Homologação.app" NexoStaging
check_bundle debug "dist/Nexo Debug.app" NexoDebug

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

cat >"$work/check.swift" <<'SWIFT'
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("check-app-icons: \(message)\n".utf8))
    exit(1)
}

func renderRGBA(_ image: CGImage, side: Int) -> [UInt8] {
    var pixels = [UInt8](repeating: 0, count: side * side * 4)
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(
              data: &pixels,
              width: side,
              height: side,
              bitsPerComponent: 8,
              bytesPerRow: side * 4,
              space: space,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          )
    else { fail("could not create comparison bitmap context") }
    context.interpolationQuality = .high
    context.clear(CGRect(x: 0, y: 0, width: side, height: side))
    context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
    return pixels
}

func differingPixelFraction(_ a: [UInt8], _ b: [UInt8], threshold: Int = 8) -> Double {
    guard a.count == b.count, !a.isEmpty else { return 1 }
    let pixelCount = a.count / 4
    var diff = 0
    for i in 0..<pixelCount {
        let base = i * 4
        let dr = abs(Int(a[base]) - Int(b[base]))
        let dg = abs(Int(a[base + 1]) - Int(b[base + 1]))
        let db = abs(Int(a[base + 2]) - Int(b[base + 2]))
        let da = abs(Int(a[base + 3]) - Int(b[base + 3]))
        if max(max(dr, dg), max(db, da)) > threshold {
            diff += 1
        }
    }
    return Double(diff) / Double(pixelCount)
}

let args = CommandLine.arguments
guard args.count == 6 else { fail("expected <out-dir> <prod-icns> <staging-icns> <debug-icns> <catalog-dir>") }
let outDir = URL(filePath: args[1], directoryHint: .isDirectory)
let entries: [(channel: String, name: String, path: String)] = [
    ("production", "Nexo", args[2]),
    ("staging", "NexoStaging", args[3]),
    ("debug", "NexoDebug", args[4]),
]
let catalogDir = URL(filePath: args[5], directoryHint: .isDirectory)

/// macOS draws the icon from Assets.car: it needs the largest size and the light, dark and tinted versions.
func checkCatalog(_ name: String) {
    let url = catalogDir.appending(path: "\(name).json")
    guard let data = try? Data(contentsOf: url),
          let assets = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
    else { fail("unreadable description of Assets.car for \(name)") }
    let own = assets.filter { $0["Name"] as? String == name }
    let largest = own.filter { $0["AssetType"] as? String == "Icon Image" }
        .compactMap { $0["PixelWidth"] as? Int }.max() ?? 0
    guard largest >= 1024 else { fail("the largest \(name) image in Assets.car has \(largest) px, expected 1024") }
    let stacks = own.filter { $0["AssetType"] as? String == "IconImageStack" }
    let appearances = Set(stacks.compactMap { $0["Appearance"] as? String })
    let missing = Set(["NSAppearanceNameAqua", "NSAppearanceNameDarkAqua", "ISAppearanceTintable"])
        .subtracting(appearances).sorted()
    guard missing.isEmpty else { fail("\(name) in Assets.car is missing appearances: \(missing)") }
}

let compareSide = 256
// actool stops the .icns at 128@2x. The larger sizes are in Assets.car, checked above.
let expectedSides: Set<Int> = [16, 32, 128, 256]

var genericRect = CGRect(x: 0, y: 0, width: compareSide, height: compareSide)
let genericNSImage = NSWorkspace.shared.icon(for: UTType.applicationBundle)
guard let genericCGImage = genericNSImage.cgImage(forProposedRect: &genericRect, context: nil, hints: nil) else {
    fail("could not load generic macOS application icon for comparison")
}
let genericPixels = renderRGBA(genericCGImage, side: compareSide)

var renderedByChannel: [(channel: String, pixels: [UInt8])] = []

for entry in entries {
    checkCatalog(entry.name)
    let url = URL(filePath: entry.path)
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
        fail("could not open \(entry.name).icns")
    }
    let count = CGImageSourceGetCount(source)
    guard count > 0 else {
        fail("\(entry.name).icns contains no images")
    }

    var sizes: Set<Int> = []
    var largestImage: CGImage?
    var largestSide = 0

    for index in 0..<count {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int
        else { fail("unreadable image properties at index \(index) in \(entry.name).icns") }
        guard w > 0, w == h else {
            fail("non-square icon representation \(w)x\(h) in \(entry.name).icns")
        }
        sizes.insert(w)
        if w > largestSide {
            guard let img = CGImageSourceCreateImageAtIndex(source, index, nil) else {
                fail("could not decode \(w)x\(h) image in \(entry.name).icns")
            }
            largestSide = w
            largestImage = img
        }
    }

    let sortedSizes = sizes.sorted()
    print("check-app-icons: \(entry.name).icns sizes: \(sortedSizes.map { "\($0)x\($0)" }.joined(separator: ", "))")
    let missingSizes = expectedSides.subtracting(sizes).sorted()
    guard missingSizes.isEmpty else {
        fail("\(entry.name).icns is missing expected sizes: \(missingSizes)")
    }
    guard let largest = largestImage else {
        fail("no decodable representation in \(entry.name).icns")
    }

    let pixels = renderRGBA(largest, side: compareSide)
    let opaqueCount = stride(from: 3, to: pixels.count, by: 4).filter { pixels[$0] > 0 }.count
    guard opaqueCount > compareSide * compareSide / 4 else {
        fail("\(entry.name).icns looks empty (opaque pixels: \(opaqueCount))")
    }
    let diffFromGeneric = differingPixelFraction(pixels, genericPixels)
    guard diffFromGeneric > 0.05 else {
        fail("\(entry.name).icns matches the generic macOS app icon (diff: \(diffFromGeneric))")
    }

    let pngURL = outDir.appending(path: "\(entry.name).png")
    guard let dest = CGImageDestinationCreateWithURL(pngURL as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        fail("could not create PNG destination at \(pngURL.path)")
    }
    CGImageDestinationAddImage(dest, largest, nil)
    guard CGImageDestinationFinalize(dest) else {
        fail("could not write PNG for \(entry.name)")
    }
    renderedByChannel.append((entry.channel, pixels))
}

for i in renderedByChannel.indices {
    for j in renderedByChannel.indices where j > i {
        let a = renderedByChannel[i]
        let b = renderedByChannel[j]
        let diff = differingPixelFraction(a.pixels, b.pixels)
        print(String(format: "check-app-icons: %@ vs %@ pixel diff: %.2f%%", a.channel, b.channel, diff * 100))
        guard diff > 0.01 else {
            fail("channels \(a.channel) and \(b.channel) produced indistinguishable icons (diff: \(diff))")
        }
    }
}

print("app-icons: ok")
SWIFT

describe_catalog() {
    xcrun assetutil --info "$1/Contents/Resources/Assets.car" >"$work/$2.json" ||
        fail "could not read Assets.car in $1"
}

describe_catalog "dist/Nexo.app" Nexo
describe_catalog "dist/Nexo Homologação.app" NexoStaging
describe_catalog "dist/Nexo Debug.app" NexoDebug

swift "$work/check.swift" \
    "$out_dir" \
    "dist/Nexo.app/Contents/Resources/Nexo.icns" \
    "dist/Nexo Homologação.app/Contents/Resources/NexoStaging.icns" \
    "dist/Nexo Debug.app/Contents/Resources/NexoDebug.icns" \
    "$work"

for png in Nexo.png NexoStaging.png NexoDebug.png; do
    [ -s "$out_dir/$png" ] || fail "expected PNG preview not written: $out_dir/$png"
done
