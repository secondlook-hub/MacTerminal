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

    static func < (lhs: RemoteFile, rhs: RemoteFile) -> Bool {
        // Directories first, then case-insensitive natural order.
        if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
        return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
    }
}
