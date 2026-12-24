import Foundation

/// The running app's version (`MARKETING_VERSION` in project.yml), as exported files and backups name it.
/// Nil when the bundle has none: the format allows null, and a number written here would go stale.
enum AppVersion {
    static var current: String? { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String }
}
