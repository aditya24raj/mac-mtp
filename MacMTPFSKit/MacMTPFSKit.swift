import ExtensionFoundation
import FSKit

@main
struct MacMTPFSKitExtension: UnaryFileSystemExtension {
    let fileSystem = MTPFileSystem()
}
