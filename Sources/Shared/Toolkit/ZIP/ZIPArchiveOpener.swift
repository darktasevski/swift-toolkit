//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation

/// An ``ArchiveOpener`` for ZIP resources.
public class ZIPArchiveOpener: CompositeArchiveOpener {
    public init() {
        super.init([
            MinizipArchiveOpener(),
            NonFileZIPArchiveOpener(),
        ])
    }
}

/// Opens the ZIP resources that are not local files, which Minizip cannot read.
///
/// A local file that Minizip refuses is refused here too, so that one library decides how it is read.
private final class NonFileZIPArchiveOpener: ArchiveOpener {
    private let opener = ZIPFoundationArchiveOpener()

    func open(resource: any Resource, format: Format) async -> Result<ContainerAsset, ArchiveOpenError> {
        guard format.conformsTo(.zip) else {
            return .failure(.formatNotSupported(format))
        }
        guard resource.sourceURL?.fileURL == nil else {
            return .failure(.reading(.decoding("The file is not a valid ZIP archive")))
        }
        return await opener.open(resource: resource, format: format)
    }

    func sniffOpen(resource: any Resource) async -> Result<ContainerAsset, ArchiveSniffOpenError> {
        guard resource.sourceURL?.fileURL == nil else {
            return .failure(.reading(.decoding("The file is not a valid ZIP archive")))
        }
        return await opener.sniffOpen(resource: resource)
    }
}
