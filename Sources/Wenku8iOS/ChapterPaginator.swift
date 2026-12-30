import CoreText
import SwiftUI
import UIKit
import Wenku8Core

/// Splits one chapter into pages that fit the reading area.
///
/// Left/right reading means turning *pages*, not chapters, so the prose has to be
/// measured against the visible height. CoreText's framesetter is used instead of
/// SwiftUI layout because it can report exactly which character range fits in a
/// given box, which is what makes page boundaries stable across sizes.
enum ChapterPaginator {
    /// Gap between paragraphs. Used by CoreText when measuring *and* by the SwiftUI
    /// `VStack` that renders the page, so the two can never drift apart (a mismatch
    /// made CoreText fit one line more than SwiftUI could draw, clipping the last
    /// line of every page).
    /// Default gap between paragraphs. The live value comes from
    /// `ReaderPreferences.paragraphSpacingKey` and is passed through `attributes`.
    static let defaultParagraphSpacing: CGFloat = 18

    /// One page of content.
    struct Page: Identifiable {
        let id: Int
        let blocks: [ChapterContent.Block]
    }

    static func paginate(
        blocks: [ChapterContent.Block],
        size: CGSize,
        fontSize: CGFloat,
        lineSpacing: CGFloat,
        indent: CGFloat,
        textColor: UIColor,
        paragraphSpacing: CGFloat = defaultParagraphSpacing,
        /// Chapter title, laid out on the first page with `titleFont` and the same
        /// first-line indent as the prose.
        title: String = "",
        titleFont: UIFont? = nil
    ) -> [Page] {
        guard size.width > 20, size.height > 20 else {
            return [Page(id: 0, blocks: blocks)]
        }

        // The title is measured as part of the same attributed string the pages are
        // cut from, so a tall bold title can no longer overflow page one.
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var pages: [[ChapterContent.Block]] = []
        var pendingText: [String] = []
        var paraStarts: [Int] = []
        var buffer = NSMutableAttributedString()
        var bufferHasOnlyTitle = false
        if !trimmedTitle.isEmpty {
            let display = indent > 0 ? "\u{3000}\u{3000}" + trimmedTitle : trimmedTitle
            pendingText.append(display)
            paraStarts.append(0)
            bufferHasOnlyTitle = true
            buffer.append(NSAttributedString(
                string: display,
                attributes: attributes(
                    fontSize: fontSize,
                    lineSpacing: lineSpacing,
                    indent: 0,
                    textColor: textColor,
                    paragraphSpacing: paragraphSpacing,
                    fontOverride: titleFont
                )
            ))
            buffer.append(NSAttributedString(
                string: "\n",
                attributes: attributes(
                    fontSize: fontSize,
                    lineSpacing: lineSpacing,
                    indent: 0,
                    textColor: textColor
                )
            ))
        }

        func flushText() {
            // Nothing buffered means there is no page to close.
            guard buffer.length > 0 else { return }
            guard !buffer.string.isEmpty else {
                pendingText = []
                paraStarts = []
                bufferHasOnlyTitle = false
                return
            }
            pages.append(contentsOf: splitAttributed(
                buffer,
                paraStarts: paraStarts,
                size: size,
                fontSize: fontSize,
                lineSpacing: lineSpacing,
                indent: 0,
                textColor: textColor,
                paragraphSpacing: paragraphSpacing
            ))
            pendingText = []
            paraStarts = []
            buffer = NSMutableAttributedString()
            bufferHasOnlyTitle = false
        }

        for block in blocks {
            switch block {
            case .paragraph(let text):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let display = indent > 0 ? "\u{3000}\u{3000}" + trimmed : trimmed
                pendingText.append(display)
                paraStarts.append(buffer.length)
                bufferHasOnlyTitle = false
                buffer.append(attributedParagraph(
                    display,
                    fontSize: fontSize,
                    lineSpacing: lineSpacing,
                    indent: 0,
                    textColor: textColor,
                    paragraphSpacing: paragraphSpacing
                ))
                buffer.append(NSAttributedString(
                    string: "\n",
                    attributes: attributes(
                        fontSize: fontSize,
                        lineSpacing: lineSpacing,
                        indent: 0,
                        textColor: textColor,
                        paragraphSpacing: paragraphSpacing
                    )
                ))
            case .image(let url):
                if buffer.length > 0 {
                    if bufferHasOnlyTitle {
                        // Keep the title with the picture that follows it.
                        pages.append([.paragraph(trimmedTitle), .image(url)])
                        pendingText = []
                        paraStarts = []
                        buffer = NSMutableAttributedString()
                        bufferHasOnlyTitle = false
                        continue
                    }
                    flushText()
                }
                pages.append([.image(url)])
            }
        }
        flushText()

        if pages.isEmpty { pages = [blocks] }
        return pages.enumerated().map { Page(id: $0.offset, blocks: $0.element) }
    }

    // MARK: - CoreText

    private static func splitAttributed(
        _ attributed: NSAttributedString,
        paraStarts: [Int],
        size: CGSize,
        fontSize: CGFloat,
        lineSpacing: CGFloat,
        indent: CGFloat,
        textColor: UIColor,
        paragraphSpacing: CGFloat
    ) -> [[ChapterContent.Block]] {
        let framesetter = CTFramesetterCreateWithAttributedString(attributed as CFAttributedString)
        let path = CGPath(
            rect: CGRect(origin: .zero, size: size),
            transform: nil
        )

        var pages: [[ChapterContent.Block]] = []
        var location = 0
        let total = attributed.length

        while location < total {
            let range = CFRange(location: location, length: 0)
            let frame = CTFramesetterCreateFrame(framesetter, range, path, nil)
            let visible = CTFrameGetVisibleStringRange(frame)
            let visibleLength = visible.length
            if visibleLength <= 0 { break }

            // Trim the trailing newline/space for display while still advancing strictly
            // forward so a whitespace-only slice can never loop forever.
            var text = (attributed.string as NSString).substring(
                with: NSRange(location: location, length: visibleLength)
            )
            var trimmedLength = visibleLength
            while text.hasSuffix("\n") || text.hasSuffix(" ") {
                text.removeLast()
                trimmedLength -= 1
            }
            if !text.isEmpty {
                pages.append(text
                    .components(separatedBy: "\n")
                    .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                    .map { .paragraph($0) }
                )
            }
            let advance = trimmedLength > 0 ? trimmedLength : visibleLength
            location += max(advance, 1)
            if location >= total { break }
            // Skip the newline the previous page ended on.
            while location < total,
                  (attributed.string as NSString).substring(with: NSRange(location: location, length: 1)) == "\n" {
                location += 1
            }
        }
        return pages
    }

    private static func attributes(
        fontSize: CGFloat,
        lineSpacing: CGFloat,
        indent: CGFloat,
        textColor: UIColor,
        paragraphSpacing: CGFloat = defaultParagraphSpacing,
        fontOverride: UIFont? = nil
    ) -> [NSAttributedString.Key: Any] {
        let style = NSMutableParagraphStyle()
        style.firstLineHeadIndent = indent
        style.lineSpacing = lineSpacing
        style.paragraphSpacing = paragraphSpacing
        style.lineBreakMode = .byWordWrapping
        return [
            .font: fontOverride ?? UIFont.systemFont(ofSize: fontSize),
            .foregroundColor: textColor,
            .paragraphStyle: style,
        ]
    }

    private static func attributedParagraph(
        _ text: String,
        fontSize: CGFloat,
        lineSpacing: CGFloat,
        indent: CGFloat,
        textColor: UIColor,
        paragraphSpacing: CGFloat
    ) -> NSAttributedString {
        NSAttributedString(
            string: text,
            attributes: attributes(
                fontSize: fontSize,
                lineSpacing: lineSpacing,
                indent: indent,
                textColor: textColor,
                paragraphSpacing: paragraphSpacing
            )
        )
    }
}
