//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

// Whether a `<link>` stylesheet's load is over: it has a sheet, or the publication's
// Content-Security-Policy refused it, and a refused link never gets one. Every wait that polls
// `link.sheet` asks this. `stylesheetSources` is the policy's list from Swift, each source as a
// URL's `protocol` reads; null where no policy applies, which refuses nothing.
export function isStylesheetSettled(link, stylesheetSources) {
  return link.sheet !== null || isRefusedByPolicy(link, stylesheetSources);
}

function isRefusedByPolicy(link, stylesheetSources) {
  if (stylesheetSources === null) {
    return false;
  }
  try {
    return !stylesheetSources.includes(new URL(link.href).protocol);
  } catch {
    return false;
  }
}
