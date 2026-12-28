import Foundation

/// The name Finder shows, without ".app".
///
/// The system remembers an app's name until the date of its folder changes. An app looked at in the middle
/// of a copy can so keep its plain file name, although its translated name has arrived since.
/// When the system gives the plain name, the translation is therefore looked up in the app itself.
func appName(at path: String, info: [String: Any]) -> String {
    let name = withoutAppSuffix(FileManager.default.displayName(atPath: path))
    let fileName = withoutAppSuffix((path as NSString).lastPathComponent)
    guard name == fileName else { return name }
    // Finder ignores the translation when the app was renamed. The short name only counts for an app
    // that says it is translated.
    let shortName = info["LSHasLocalizedDisplayName"] as? Bool == true ? info["CFBundleName"] : nil
    let ownNames = [info["CFBundleDisplayName"], shortName].compactMap { $0 as? String }
    guard ownNames.contains(where: { withoutAppSuffix($0) == fileName }) else { return name }
    return translatedName(ofApp: path, info: info).map(withoutAppSuffix) ?? name
}

func isAppName(_ path: String) -> Bool { path.lowercased().hasSuffix(".app") }

private func withoutAppSuffix(_ name: String) -> String {
    isAppName(name) ? String(name.dropLast(4)) : name
}

private func translatedName(ofApp path: String, info: [String: Any]) -> String? {
    let resources = "\(path)/Contents/Resources"
    // Either one table for all languages, or a file in each language's folder.
    let table = plist("\(resources)/InfoPlist.loctable")
    var languages = table.map { Array($0.keys) } ?? languageFolders(resources)
    // The app's own language has no entry when the plain name is already right.
    languages.append(info["CFBundleDevelopmentRegion"] as? String ?? "en")
    // The system picks an app's language by the one this process runs in.
    for language in Bundle.preferredLocalizations(from: languages, forPreferences: Bundle.main.preferredLocalizations) {
        let strings = table?[language] as? [String: Any] ?? plist("\(resources)/\(language).lproj/InfoPlist.strings")
        for key in ["CFBundleDisplayName-macos", "CFBundleDisplayName"] {
            if let name = strings?[key] as? String, !name.isEmpty { return name }
        }
    }
    return nil
}

private func languageFolders(_ resources: String) -> [String] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: resources)) ?? []
    return names.filter { $0.hasSuffix(".lproj") }.map { String($0.dropLast(6)) }
}

private func plist(_ path: String) -> [String: Any]? {
    guard let data = FileManager.default.contents(atPath: path) else { return nil }
    return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
}
