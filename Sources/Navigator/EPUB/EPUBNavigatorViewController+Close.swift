//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation

public extension EPUBNavigatorViewController {
    /// Permanently stops the navigator reading its publication, whether or
    /// not it is still on screen. Returns once no request from its web views
    /// is being served and no served resource is retained; a later request
    /// fails.
    ///
    /// `Publication.close()` does not do this: a resource the navigator has
    /// already been handed keeps its own handle on the publication's file.
    func close() async {
        await viewModel.server.close()
    }
}
