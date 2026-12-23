//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import Foundation
import ReadiumInternal
import ReadiumShared

struct ReadiumCSS {
    var layout: CSSLayout = .init()
    var rsProperties: CSSRSProperties = .init()
    var userProperties: CSSUserProperties = .init()

    /// Base URL of the Readium CSS assets.
    var baseURL: any AbsoluteURL

    var fontFamilyDeclarations: [AnyHTMLFontFamilyDeclaration] = []
}

extension ReadiumCSS {
    mutating func update(with settings: EPUBSettings) {
        layout = settings.cssLayout

        // MARK: - Dynamic RS Properties Update

        //
        // Update `rsProperties.baseFontFamily` based on the `publisherStyles` setting.
        //
        // ## Why This Is Needed
        //
        // ReadiumCSS applies a default base font family to the `html` element via
        // `--RS__baseFontFamily` (defined in ReadiumCSS-before.css as "Iowan Old Style",
        // Palatino, etc.). This default is applied regardless of user preferences.
        //
        // When `publisherStyles` is enabled, users expect to see the publisher's original
        // fonts - including any fonts embedded in the EPUB via @font-face declarations.
        // However, many EPUBs don't explicitly set a font on `html` or `body`; they rely
        // on CSS inheritance and browser defaults. In those cases, Readium's default
        // "Iowan Old Style" takes precedence over the publisher's intended fonts.
        //
        // ## Solution
        //
        // When `publisherStyles` is true, we set `baseFontFamily` to `["inherit"]`, which
        // generates `--RS__baseFontFamily: inherit` in the CSS. This allows the publisher's
        // font declarations (or the browser's default serif) to take effect.
        //
        // When `publisherStyles` is false, we reset to `nil` to restore Readium's default
        // font stack, ensuring consistent typography when user customization is enabled.
        //
        // ## Use Cases
        //
        // 1. **EPUBs with embedded fonts**: Publishers embed custom fonts (e.g., EB Garamond,
        //    Roboto) via @font-face. With `publisherStyles` enabled, these fonts now display
        //    correctly instead of being overridden by "Iowan Old Style".
        //
        // 2. **EPUBs relying on system fonts**: Some EPUBs specify `font-family: serif` or
        //    `font-family: Georgia` on body text. These declarations now take effect when
        //    `publisherStyles` is enabled.
        //
        // 3. **Dynamic toggling**: Users can toggle "Use Publisher Styles" in the reader
        //    settings, and the font change applies immediately without needing to reload
        //    the book or recreate the navigator.
        //
        // 4. **Comparison with Apple Books**: Apple Books shows the publisher's original
        //    fonts when "Original" is selected. This change achieves parity with that
        //    behavior.
        //
        if settings.publisherStyles {
            rsProperties.baseFontFamily = ["inherit"]
        } else {
            rsProperties.baseFontFamily = nil
        }

        userProperties = CSSUserProperties(
            view: settings.scroll ? .scroll : .paged,
            colCount: {
                switch settings.columnCount {
                case .auto: return .auto
                case .one: return .one
                case .two: return .two
                }
            }(),
            pageMargins: settings.pageMargins,
            appearance: {
                switch settings.theme {
                case .light: return nil
                case .dark: return .night
                case .sepia: return .sepia
                }
            }(),
            darkenImages: settings.imageFilter == .darken,
            invertImages: settings.imageFilter == .invert,
            textColor: settings.textColor.map { CSSIntColor($0.rawValue) },
            backgroundColor: settings.backgroundColor.map { CSSIntColor($0.rawValue) },
            fontOverride: settings.fontFamily != nil || settings.textNormalization,
            fontFamily: settings.fontFamily.map(resolveFontStack),
            fontSize: CSSPercentLength(settings.fontSize),
            advancedSettings: !settings.publisherStyles,
            typeScale: settings.typeScale,
            textAlign: {
                switch settings.textAlign {
                case .justify: return .justify
                case .left: return .left
                case .right: return .right
                case .start, .center, .end: return .start
                default: return nil
                }
            }(),
            lineHeight: settings.lineHeight.map { .unitless($0) },
            paraSpacing: settings.paragraphSpacing.map { CSSRemLength($0) },
            paraIndent: settings.paragraphIndent.map { CSSRemLength($0) },
            wordSpacing: settings.wordSpacing.map { CSSRemLength($0) },
            letterSpacing: settings.letterSpacing.map { CSSRemLength($0 / 2) },
            bodyHyphens: settings.hyphens.map { $0 ? .auto : .none },
            ligatures: settings.ligatures.map { $0 ? .common : .none },
            a11yNormalize: settings.textNormalization,
            overrides: [
                "font-weight": settings.fontWeight
                    .map { String(format: "%.0f", (Double(CSSStandardFontWeight.normal.rawValue) * $0).clamped(to: 1 ... 1000)) }
                    ?? "",
            ]
        )
    }

    func resolveFontStack(of fontFamily: FontFamily) -> [String] {
        var fonts: [String] = [fontFamily.rawValue]

        let alternates = fontFamilyDeclarations
            .first { $0.fontFamily == fontFamily }?
            .alternates ?? []

        fonts.append(contentsOf: alternates.flatMap(resolveFontStack))

        return fonts
    }
}

extension ReadiumCSS: HTMLInjectable {
    func willInject(in html: String) -> String {
        // Removes any dir attributes in html/body. The tags are found first and the attribute inside
        // each: one pattern for both takes quadratic time when an attribute is missing.
        let source = html as NSString
        let result = NSMutableString(capacity: source.length)
        var copied = 0
        for tag in rootTagRegex.matches(in: html, range: NSRange(location: 0, length: source.length)) {
            guard let dir = dirRegex.matches(in: html, range: tag.range).last?.range else {
                continue
            }
            result.append(source.substring(with: NSRange(location: copied, length: dir.location - copied)))
            copied = dir.upperBound
        }
        result.append(source.substring(from: copied))
        return result as String
    }

    /// https://github.com/readium/readium-css/blob/develop/docs/CSS06-stylesheets_order.md
    func injections(for html: String) throws -> [HTMLInjection] {
        var inj: [HTMLInjection] = []
        inj.append(.meta(name: "viewport", content: "width=device-width, height=device-height, initial-scale=1.0"))
        inj.append(contentsOf: styleInjections(for: html))
        inj.append(cssPropertiesInjection())
        inj.append(contentsOf: dirInjection())
        inj.append(contentsOf: langInjections(for: html))
        return inj
    }

    /// Injects the Readium CSS stylesheets and font face declarations.
    private func styleInjections(for html: String) -> [HTMLInjection] {
        var inj: [HTMLInjection] = []

        let hasStyles = hasStyles(html)
        var stylesheetsFolder = baseURL
        if let folder = layout.stylesheets.folder {
            stylesheetsFolder = stylesheetsFolder.appendingPath(folder, isDirectory: true)
        }

        inj.append(.stylesheetLink(
            href: stylesheetsFolder.appendingPath("ReadiumCSS-before.css", isDirectory: false).string,
            prepend: true
        ))
        if !hasStyles {
            inj.append(.stylesheetLink(href: stylesheetsFolder.appendingPath("ReadiumCSS-default.css", isDirectory: false).string))
        }
        inj.append(.stylesheetLink(href: stylesheetsFolder.appendingPath("ReadiumCSS-after.css", isDirectory: false).string))

        // Fix Readium CSS issue with the positioning of <audio> elements.
        // https://github.com/readium/readium-css/issues/94
        // https://github.com/readium/r2-navigator-kotlin/issues/193
        inj.append(.style("audio[controls] { width: revert; height: revert; }"))

        return inj
    }

    /// Returns whether the given `html` has any CSS styles.
    ///
    /// https://github.com/readium/readium-css/blob/develop/docs/CSS06-stylesheets_order.md#append-if-there-is-no-authors-styles
    private func hasStyles(_ html: String) -> Bool {
        html.localizedCaseInsensitiveContains("<link ")
            || html.localizedCaseInsensitiveContains(" style=")
            || html.localizedCaseInsensitiveContains("</style>")
    }

    /// Injects the current Readium CSS properties inline in `html`.
    ///
    /// We inject them instead of using JavaScript to make sure they are taken into account during
    /// the first layout pass.
    private func cssPropertiesInjection() -> HTMLInjection {
        .styleAttribute(
            on: .html,
            css: (rsProperties.css() ?? "") + (userProperties.css() ?? "")
        )
    }

    /// Inject the `dir` attribute in `html` and `body`.
    ///
    /// https://github.com/readium/readium-css/blob/develop/docs/CSS16-internationalization.md#direction
    private func dirInjection() -> [HTMLInjection] {
        guard let rtl = layout.stylesheets.htmlDir.isRTL else {
            return []
        }

        return [
            .dirAttribute(on: .html, rtl: rtl),
            .dirAttribute(on: .body, rtl: rtl),
        ]
    }

    /// Injects the `xml:lang` attribute in `html` and `body`.
    ///
    /// https://github.com/readium/readium-css/blob/develop/docs/CSS16-internationalization.md#language
    private func langInjections(for html: String) -> [HTMLInjection] {
        let langAttrs = ["xml:lang", "lang"]
        guard
            let language = layout.language,
            !HTMLElement.html.hasAttribute(anyOf: langAttrs, in: html)
        else {
            return []
        }

        if
            let bodyLang = HTMLElement.body.attribute(firstOf: langAttrs, in: html),
            !bodyLang.isEmpty
        {
            return [
                .langAttribute(on: .html, language: Language(code: .bcp47(bodyLang))),
            ]
        } else {
            return [
                .langAttribute(on: .html, language: language),
                .langAttribute(on: .body, language: language),
            ]
        }
    }
}

private let rootTagRegex = try! NSRegularExpression(
    pattern: "<(?:html|body)[^>]*",
    options: .caseInsensitive
)

private let dirRegex = try! NSRegularExpression(
    pattern: "\\sdir=[\"']\\w*[\"']",
    options: .caseInsensitive
)
