//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation
import ReadiumFuzi

extension OPFParser {
    /// Whether a spine `itemref` puts its item in the reading order.
    static func isInReadingOrder(_ itemref: ReadiumFuzi.XMLElement) -> Bool {
        itemref.attr("linear")?.lowercased() != "no"
    }

    /// The `idref`s of the spine's linear `itemref`s, which name the items the spine puts in the
    /// reading order.
    ///
    /// Such an item keeps its own spine position, so it is never consumed as
    /// another item's fallback, whatever the order of their `itemref`s.
    static func readingOrderIds<S: Sequence>(in itemrefs: S) -> Set<String> where S.Element == ReadiumFuzi.XMLElement {
        Set(itemrefs.filter(isInReadingOrder).compactMap { $0.attr("idref") })
    }
}
