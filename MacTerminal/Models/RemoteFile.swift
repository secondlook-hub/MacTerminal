import Foundation

/// A single entry in a remote directory, as reported by the SFTP server.
struct RemoteFile: Identifiable, Hashable {
    var id: String { path }
    let name: String
    /// Absolute remote path (POSIX, always "/"-separated).
    let path: String
    let isDirectory: Bool
    let isSymlink: Bool
    let size: Int64
    /// The raw permission/type column from `ls -l` (e.g. "drwxr-xr-x"), for display.
    let permissions: String
    /// Owner / group columns from `ls -l`, for display and tooltips.
    let owner: String
    let group: String
    /// The raw date column from `ls -l` (e.g. "Dec  9 12:34" or "Nov 10  2024").
    let modified: String

    /// Human-readable size, blank for directories.
    var sizeText: String {
        guard !isDirectory else { return "—" }
        let bytes = Double(size)
        if bytes < 1024 { return "\(size) B" }
        let units = ["KB", "MB", "GB", "TB"]
        var value = bytes / 1024
        var idx = 0
        while value >= 1024, idx < units.count - 1 { value /= 1024; idx += 1 }
        return String(format: value >= 100 ? "%.0f %@" : "%.1f %@", value, units[idx])
    }

    static func name(_ lhs: RemoteFile, _ rhs: RemoteFile) -> Bool {
        // Directories first, then case-insensitive natural order.
        if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
        return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
    }

    static func < (lhs: RemoteFile, rhs: RemoteFile) -> Bool { name(lhs, rhs) }
}
