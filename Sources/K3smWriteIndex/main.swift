/*
Copyright The k3sm Authors.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

// k3sm-write-index writes the stable release index document for the release
// step. It hashes and sizes the disk image itself, hands every value to
// ReleaseIndexWriter, and writes the result to a new file, mode 0644. It never
// overwrites a file and never signs anything. Exit 0 on success, 1 on a
// refused value or a file error, 2 on a bad command line.

import CryptoKit
import Darwin
import Foundation
import K3smStatus

func fail(_ code: Int32, _ message: String) -> Never {
    FileHandle.standardError.write(Data(("k3sm-write-index: " + message + "\n").utf8))
    exit(code)
}

/// The image's lowercase hex sha256 and size. The path must name a regular
/// file, not a link; a file larger than the index allows is refused before
/// it is read, and one that changes size while it is read is refused.
func measure(_ path: String) -> (sha256: String, size: Int64) {
    let attrs: [FileAttributeKey: Any]
    do {
        attrs = try FileManager.default.attributesOfItem(atPath: path)
    } catch {
        fail(1, "cannot read the image: \(StatusDisplay.errorText(error.localizedDescription))")
    }
    guard (attrs[.type] as? FileAttributeType) == .typeRegular else { fail(1, "the image is not a regular file") }
    let statSize = (attrs[.size] as? NSNumber)?.int64Value ?? -1
    guard statSize >= 1, statSize <= ReleaseIndex.maxImageBytes else {
        fail(1, ReleaseIndexError.imageSize(statSize).description)
    }
    guard let handle = FileHandle(forReadingAtPath: path) else { fail(1, "cannot open the image") }
    defer { try? handle.close() }
    var hasher = SHA256()
    var size: Int64 = 0
    while true {
        let chunk: Data?
        do {
            chunk = try handle.read(upToCount: 1 << 20)
        } catch {
            fail(1, "cannot read the image: \(StatusDisplay.errorText(error.localizedDescription))")
        }
        guard let chunk, !chunk.isEmpty else { break }
        hasher.update(data: chunk)
        size += Int64(chunk.count)
        guard size <= statSize else { fail(1, "the image grew while it was read") }
    }
    guard size == statSize else { fail(1, "the image changed size while it was read") }
    return (hasher.finalize().map { String(format: "%02x", $0) }.joined(), size)
}

/// Writes `data` to a new file at `path`, mode 0644: O_EXCL refuses an
/// existing file or link, and a failed write removes the partial file.
func writeNew(_ data: Data, to path: String) {
    let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
    guard fd >= 0 else {
        let reason = errno == EEXIST ? "it already exists" : String(cString: strerror(errno))
        fail(1, "cannot create the output file: \(reason)")
    }
    var ok = fchmod(fd, 0o644) == 0
    if ok {
        ok = data.withUnsafeBytes { buf -> Bool in
            var off = 0
            while off < buf.count {
                let n = write(fd, buf.baseAddress! + off, buf.count - off)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                off += n
            }
            return true
        }
    }
    if ok { ok = fsync(fd) == 0 }
    let closed = close(fd) == 0
    guard ok, closed else {
        unlink(path)
        fail(1, "cannot write the output file")
    }
}

let args: ReleaseIndexWriter.Arguments
do {
    args = try ReleaseIndexWriter.Arguments.parse(Array(CommandLine.arguments.dropFirst()))
} catch {
    fail(2, error.description + "\n" + ReleaseIndexWriter.Arguments.usage)
}
let image = measure(args.imagePath)
let document: Data
do {
    document = try ReleaseIndexWriter.document(args.input(imageSHA256: image.sha256, imageSize: image.size))
} catch {
    fail(1, "refused: " + error.description)
}
writeNew(document, to: args.outPath)
