import MarkdownParser
import MarkdownView
import UIKit
import XCTest
@testable import LodyKit

@MainActor
final class MarkdownLinkTests: XCTestCase {
  // MARK: - Helpers

  private func transformedBlocks(_ markdown: String, streaming: Bool = false) -> [MarkdownBlockNode] {
    let parsed = MarkdownParser().parse(markdown)
    let theme = ChatMarkdownTheme.make(traits: UITraitCollection(userInterfaceStyle: .light), secondary: false)
    let source = MarkdownContent(parserResult: parsed, theme: theme)
    return FileMarkdownView.content(source, streaming: streaming).blocks
  }

  private func paragraphInlines(_ markdown: String, streaming: Bool = false) -> [MarkdownInlineNode] {
    let blocks = transformedBlocks(markdown, streaming: streaming)
    guard blocks.count == 1, case let .paragraph(content) = blocks[0] else {
      XCTFail("Expected single paragraph for \(markdown), got \(blocks)")
      return []
    }
    return content
  }

  private func allLinks(in blocks: [MarkdownBlockNode]) -> [(destination: String, children: [MarkdownInlineNode])] {
    var result: [(String, [MarkdownInlineNode])] = []
    func walkBlocks(_ nodes: [MarkdownBlockNode]) {
      for block in nodes {
        switch block {
        case .paragraph(let content), .heading(_, let content):
          walkInlines(content)
        case .table(_, let rows):
          for row in rows {
            for cell in row.cells {
              walkInlines(cell.content)
            }
          }
        case .blockquote(let children):
          walkBlocks(children)
        case .bulletedList(_, let items), .numberedList(_, _, let items):
          for item in items { walkBlocks(item.children) }
        case .taskList(_, let items):
          for item in items { walkBlocks(item.children) }
        case .codeBlock, .thematicBreak:
          break
        }
      }
    }
    func walkInlines(_ nodes: [MarkdownInlineNode]) {
      for node in nodes {
        switch node {
        case .link(let destination, let children):
          result.append((destination, children))
          walkInlines(children)
        case .emphasis(let children), .strong(let children), .strikethrough(let children), .image(_, let children):
          walkInlines(children)
        case .text, .softBreak, .lineBreak, .code, .html, .math:
          break
        }
      }
    }
    walkBlocks(blocks)
    return result
  }

  private func hasNestedLink(in blocks: [MarkdownBlockNode]) -> Bool {
    func walkInlines(_ nodes: [MarkdownInlineNode], insideLink: Bool) -> Bool {
      for node in nodes {
        switch node {
        case .link(_, let children):
          if insideLink { return true }
          if walkInlines(children, insideLink: true) { return true }
        case .emphasis(let children), .strong(let children), .strikethrough(let children), .image(_, let children):
          if walkInlines(children, insideLink: insideLink) { return true }
        default:
          break
        }
      }
      return false
    }
    func walkBlocks(_ nodes: [MarkdownBlockNode]) -> Bool {
      for block in nodes {
        switch block {
        case .paragraph(let content), .heading(_, let content):
          if walkInlines(content, insideLink: false) { return true }
        case .table(_, let rows):
          for row in rows {
            for cell in row.cells where walkInlines(cell.content, insideLink: false) {
              return true
            }
          }
        default:
          if walkBlocks(block.children) { return true }
        }
      }
      return false
    }
    return walkBlocks(blocks)
  }

  // MARK: - Inline Code Whole-Span URLs

  func testInlineCodePublicURLsBecomeLinksAndKeepCodeStyling() {
    let cases: [(markdown: String, expectedDestination: String, expectedCode: String)] = [
      ("`https://example.com`", "https://example.com", "https://example.com"),
      ("`http://example.com/a?x=1&y=2#sec`", "http://example.com/a?x=1&y=2#sec", "http://example.com/a?x=1&y=2#sec"),
      ("`HTTPS://EXAMPLE.COM/Path`", "HTTPS://EXAMPLE.COM/Path", "HTTPS://EXAMPLE.COM/Path"),
      ("`  https://example.com/trimmed  `", "https://example.com/trimmed", " https://example.com/trimmed "),
      ("`https://zh.example.com/wiki/中文`", "https://zh.example.com/wiki/中文", "https://zh.example.com/wiki/中文"),
      ("`https://github.com/owner/repo/pull/42`", "https://github.com/owner/repo/pull/42", "https://github.com/owner/repo/pull/42"),
      ("`http://192.168.1.10:8080/status`", "http://192.168.1.10:8080/status", "http://192.168.1.10:8080/status"),
      ("`https://[2001:db8::1]/v1`", "https://[2001:db8::1]/v1", "https://[2001:db8::1]/v1"),
      ("`https://example.com:1/ok`", "https://example.com:1/ok", "https://example.com:1/ok"),
      ("`https://example.com:65535/ok`", "https://example.com:65535/ok", "https://example.com:65535/ok"),
      ("`https://0x.org/docs`", "https://0x.org/docs", "https://0x.org/docs"),
    ]

    for streaming in [false, true] {
      for item in cases {
        let inlines = paragraphInlines(item.markdown, streaming: streaming)
        XCTAssertEqual(
          inlines,
          [.link(destination: item.expectedDestination, children: [.code(item.expectedCode)])],
          "Failed for \(item.markdown) (streaming=\(streaming))"
        )
      }
    }

    // Verify GitHub PR URL routes through ChatPullRequestLink.
    let pr = ChatPullRequestLink("https://github.com/owner/repo/pull/42")
    XCTAssertEqual(pr?.repository, "owner/repo")
    XCTAssertEqual(pr?.number, 42)
    XCTAssertNotNil(ChatWebLink.openableURL("https://zh.example.com/wiki/中文"))
    XCTAssertEqual(ChatWebLink.openableURL("HTTPS://EXAMPLE.COM/Path")?.scheme, "https")
  }

  func testInlineCodeURLRenderingKeepsMonospaceAndHighlightColor() {
    let store = ChatMarkdownStore(traits: UITraitCollection(userInterfaceStyle: .light))
    for secondary in [false, true] {
      for streaming in [false, true] {
        let rendered = store.view(
          id: "code-url-\(secondary)-\(streaming)",
          text: "Body `inline` and **`boldcode`** and [`linkedcode`](https://example.com) and `https://example.com/docs`",
          secondary: secondary,
          streaming: streaming,
          width: 320
        )
        let label = (rendered.subviews.first as! FileMarkdownView).textLabelView
        let attributed = label.attributedText
        let bodyRange = (attributed.string as NSString).range(of: "Body")
        let bodyFont = attributed.attribute(.font, at: bodyRange.location, effectiveRange: nil) as? UIFont

        let urlRange = (attributed.string as NSString).range(of: "https://example.com/docs")
        XCTAssertNotEqual(urlRange.location, NSNotFound)
        let urlFont = attributed.attribute(.font, at: urlRange.location, effectiveRange: nil) as? UIFont
        let urlColor = attributed.attribute(.foregroundColor, at: urlRange.location, effectiveRange: nil) as? UIColor
        let urlLink = attributed.attribute(.link, at: urlRange.location, effectiveRange: nil) as? String

        XCTAssertEqual(urlFont?.pointSize, bodyFont?.pointSize)
        XCTAssertEqual(urlFont?.fontDescriptor.symbolicTraits.contains(.traitMonoSpace), true)
        XCTAssertEqual(urlColor, store.theme(secondary: secondary).colors.highlight)
        XCTAssertEqual(urlLink, "https://example.com/docs")

        // Existing ChatContextViewProbe.checkInlineCode invariants stay intact.
        for token in ["inline", "boldcode", "linkedcode"] {
          let range = (attributed.string as NSString).range(of: token)
          XCTAssertNotEqual(range.location, NSNotFound)
          let font = attributed.attribute(.font, at: range.location, effectiveRange: nil) as? UIFont
          let color = attributed.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? UIColor
          XCTAssertEqual(font?.pointSize, bodyFont?.pointSize)
          XCTAssertEqual(font?.fontDescriptor.symbolicTraits.contains(.traitMonoSpace), true)
          let expectedColor: UIColor
          if token == "linkedcode" {
            expectedColor = store.theme(secondary: secondary).colors.highlight
          } else {
            expectedColor = secondary ? .secondaryLabel : .lodyInlineCode
          }
          XCTAssertEqual(color, expectedColor)
        }
      }
    }
  }

  func testInlineCodeNonWholeURLsTemplatesAndSchemesRespectContract() {
    let stayCode = [
      "`curl https://example.com`",
      "`open https://example.com now`",
      "`www.example.com`",
      "`www.ts`",
      "`https://example.com/${id}`",
      "`https://example.com/{id}`",
      "`https://example.com/<token>`",
      "`https://example.com/\"quoted\"`",
      "``https://example.com/`tick` ``",
      "`https://example.com/a\\b`",
      "`https://example.com/a^b`",
      "`https://example.com/a|b`",
      "`javascript:alert(1)`",
      "`file:///etc/hosts`",
      "`https://`",
      "`https://...`",
      "`http://host:port/path`",
      "`https://example.com:0/bad`",
      "`https://example.com:65536/bad`",
      "`https://example.com:9223372036854775808/bad`",
      "`https://example.com:99999999999999999999/bad`",
      "`https://[2001:db8::1]:99999999999999999999/bad`",
      "`example.com/readme.md`",
    ]
    for sample in stayCode {
      let links = allLinks(in: transformedBlocks(sample))
      XCTAssertTrue(links.isEmpty, "Unexpected link for \(sample): \(links)")
    }

    // Port bounds apply consistently in both inlineCodeURL and openableURL.
    XCTAssertNotNil(ChatWebLink.openableURL("https://example.com:1/ok"))
    XCTAssertNotNil(ChatWebLink.openableURL("https://example.com:65535/ok"))
    for badPort in [
      "https://example.com:0/bad",
      "https://example.com:65536/bad",
      "https://example.com:9223372036854775808/bad",
      "https://example.com:99999999999999999999/bad",
      "https://[2001:db8::1]:99999999999999999999/bad",
    ] {
      XCTAssertNil(ChatWebLink.inlineCodeURL(badPort), "inlineCodeURL accepted invalid port: \(badPort)")
      XCTAssertNil(ChatWebLink.openableURL(badPort), "openableURL accepted invalid port: \(badPort)")
    }

    // Control characters and NUL inside inline code must never link.
    XCTAssertNil(ChatWebLink.inlineCodeURL("https://example.com/\0path"))
    XCTAssertNil(ChatWebLink.inlineCodeURL("https://example.com/\tpath"))
    XCTAssertNil(ChatWebLink.inlineCodeURL("https://example.com/\u{0007}path"))

    // Markdown file paths in inline code still become ChatFileLink with file icon marker.
    for fileSample in [("`docs/guide.md`", "docs/guide.md"), ("`www.md`", "www.md"), ("`file:///workspace/readme.md`", "file:///workspace/readme.md")] {
      let inlines = paragraphInlines(fileSample.0)
      XCTAssertEqual(inlines.count, 1)
      if case let .link(destination, children) = inlines[0] {
        XCTAssertEqual(destination, fileSample.1)
        XCTAssertEqual(children.count, 2)
        if case let .text(tag) = children[0] {
          XCTAssertTrue(tag.hasPrefix("\u{F0000}lody-file:"))
        } else {
          XCTFail("Expected file icon marker for \(fileSample.0)")
        }
      } else {
        XCTFail("Expected file link for \(fileSample.0), got \(inlines)")
      }
    }
  }

  // MARK: - Loopback Hosts (Scheme B2)

  func testLoopbackHostsSkippedInInlineCodeAndBareAutolinksButPreservedWhenAuthored() {
    let inlineCodeLoopbacks = [
      "`http://localhost:3000`",
      "`http://LOCALHOST:3000/api`",
      "`http://sub.localhost:3000/a`",
      "`http://localhost.:3000/a`",
      "`http://sub.localhost.:3000/a`",
      "`http://127.0.0.1:8080/x`",
      "`http://127.0.0.0/x`",
      "`http://127.1.2.3:9000/x`",
      "`http://127.255.255.255/x`",
      "`http://127.1/x`",
      "`http://0177.0.0.1/x`",
      "`http://0x7f000001/x`",
      "`http://0x7f.0x.0x.0x1/x`",
      "`http://0x/x`",
      "`http://2130706433/x`",
      "`http://0/x`",
      "`http://[::1]:3000/test`",
      "`http://[0:0:0:0:0:0:0:1]:3000/test`",
      "`http://[::127.0.0.1]:3000/x`",
      "`http://[::ffff:127.0.0.1]:3000/x`",
      "`http://[::ffff:7f00:1]:3000/x`",
      "`http://[::ffff:0.0.0.0]:3000/x`",
      "`http://0.0.0.0:8080/a`",
      "`http://[::]:8080/a`",
    ]
    for sample in inlineCodeLoopbacks {
      let links = allLinks(in: transformedBlocks(sample))
      XCTAssertTrue(links.isEmpty, "Loopback inline code should not link: \(sample)")
    }

    let bareLoopbacks = [
      "访问 http://localhost:27320/artboard/1 和 http://127.0.0.1:8080/x",
      "访问 http://sub.localhost:3000/a 和 http://localhost.:3000/a",
      "访问 http://127.1.2.3:8080/x 和 http://0.0.0.0:8080/a",
      "访问 <http://[::1]:3000/test> 和 <http://[0:0:0:0:0:0:0:1]:3000/test>",
      "访问 <http://[::ffff:127.0.0.1]:3000/x> 和 <http://[::]:8080/a>",
      "访问 http://localhost:3000/a。然后",
      "访问 www.localhost/dashboard。然后",
      "访问 http://local%68ost:abc/x 和 http://local%68ost:3000/a^b",
    ]
    for sample in bareLoopbacks {
      let blocks = transformedBlocks(sample)
      let links = allLinks(in: blocks)
      XCTAssertTrue(links.isEmpty, "Bare loopback autolink should downgrade to text: \(sample) -> \(blocks)")
    }

    // Fallback authority extraction and percent-encoded hosts (including pre-iOS 17 strict URLComponents paths).
    for encodedLoopback in [
      "http://local%68ost:abc/x",
      "http://%6cocalhost:abc/x",
      "http://%31%32%37.0.0.1:abc/x",
      "http://local%68ost:3000/a[1]",
      "http://%6cocalhost:3000/a^b",
      "http://%31%32%37.0.0.1:8080/a[1]",
      "http://localhost\\foo",
      "http://0x7f.0x.0x.0x1/x",
      "http://0x/x",
    ] {
      XCTAssertTrue(ChatWebLink.isLoopbackURL(encodedLoopback), "Expected loopback for \(encodedLoopback)")
    }
    XCTAssertTrue(ChatWebLink.isLoopbackHost("local%68ost"))
    XCTAssertTrue(ChatWebLink.isLoopbackHost("%6cocalhost"))
    XCTAssertTrue(ChatWebLink.isLoopbackHost("%31%32%37.0.0.1"))
    XCTAssertTrue(ChatWebLink.isLoopbackHost("[::1%25en0]"))
    XCTAssertTrue(ChatWebLink.isLoopbackHost(":::1"))
    XCTAssertFalse(ChatWebLink.isLoopbackHost("[2001:db8::1%25en0]"))
    XCTAssertFalse(ChatWebLink.isLoopbackURL("https://0x.org/docs"))

    // Bare loopback with CJK punctuation + inline bold still recovers bold formatting.
    let loopbackWithBold = paragraphInlines("访问 http://localhost:3000/a。**重点**")
    XCTAssertEqual(
      loopbackWithBold,
      [.text("访问 "), .text("http://localhost:3000/a"), .text("。"), .strong(children: [.text("重点")])]
    )

    // Explicit authored Markdown link to localhost remains clickable (Scheme B2).
    let authored = paragraphInlines("[管理后台](http://localhost:3000)")
    XCTAssertEqual(
      authored,
      [.link(destination: "http://localhost:3000", children: [.text("管理后台")])]
    )
  }

  // MARK: - Top-Down Traversal & No Nested Links

  func testAuthoredLinksNeverProduceNestedLinksThroughFormatting() {
    let samples: [(markdown: String, expectedDestination: String)] = [
      ("[`https://a.com`](https://b.com)", "https://b.com"),
      ("[**`https://a.com`**](https://b.com)", "https://b.com"),
      ("[*`docs/a.md`*](https://b.com)", "https://b.com"),
      ("[~~`https://a.com`~~](https://b.com)", "https://b.com"),
      ("[**`docs/a.md`**](https://b.com)", "https://b.com"),
    ]
    for sample in samples {
      let blocks = transformedBlocks(sample.markdown)
      XCTAssertFalse(hasNestedLink(in: blocks), "Nested link found in \(sample.markdown): \(blocks)")
      let links = allLinks(in: blocks)
      XCTAssertEqual(links.count, 1, "Expected exactly one link for \(sample.markdown)")
      XCTAssertEqual(links.first?.destination, sample.expectedDestination)
    }

    // Verify inner `.code` stays `.code` inside formatting inside an authored link (no file marker leaked).
    let boldCodeLink = paragraphInlines("[**`https://a.com`**](https://b.com)")
    XCTAssertEqual(
      boldCodeLink,
      [.link(destination: "https://b.com", children: [.strong(children: [.code("https://a.com")])])]
    )
    let emFileLink = paragraphInlines("[*`docs/a.md`*](https://b.com)")
    XCTAssertEqual(
      emFileLink,
      [.link(destination: "https://b.com", children: [.emphasis(children: [.code("docs/a.md")])])]
    )
  }

  // MARK: - Bare GFM Autolink CJK/Non-ASCII Truncation

  func testBareAutolinkTruncatesCJKPunctuationAndPreservesUnicodePathsAndBalancedBrackets() {
    XCTAssertEqual(
      paragraphInlines("见 https://example.com/a。然后"),
      [.text("见 "), .link(destination: "https://example.com/a", children: [.text("https://example.com/a")]), .text("。然后")]
    )
    XCTAssertEqual(
      paragraphInlines("见 https://example.com/a，然后"),
      [.text("见 "), .link(destination: "https://example.com/a", children: [.text("https://example.com/a")]), .text("，然后")]
    )
    XCTAssertEqual(
      paragraphInlines("见 https://example.com/a）后"),
      [.text("见 "), .link(destination: "https://example.com/a", children: [.text("https://example.com/a")]), .text("）后")]
    )
    XCTAssertEqual(
      paragraphInlines("（https://example.com/a）"),
      [.text("（"), .link(destination: "https://example.com/a", children: [.text("https://example.com/a")]), .text("）")]
    )

    // Swallowed inline formatting after Chinese punctuation is recovered without losing text or literalizing markers.
    XCTAssertEqual(
      paragraphInlines("见 https://example.com/a。**重点**"),
      [.text("见 "), .link(destination: "https://example.com/a", children: [.text("https://example.com/a")]), .text("。"), .strong(children: [.text("重点")])]
    )
    XCTAssertEqual(
      paragraphInlines("见 https://example.com/a。**重点** 和 \\*字面\\*"),
      [
        .text("见 "),
        .link(destination: "https://example.com/a", children: [.text("https://example.com/a")]),
        .text("。"),
        .strong(children: [.text("重点")]),
        .text(" 和 *字面*"),
      ]
    )
    // An unclosed marker in the autolink tail must not steal an escaped delimiter later in nextText.
    XCTAssertEqual(
      paragraphInlines("见 https://example.com/a。*未闭合 和 x\\*y"),
      [
        .text("见 "),
        .link(destination: "https://example.com/a", children: [.text("https://example.com/a")]),
        .text("。*未闭合"),
        .text(" 和 x*y"),
      ]
    )
    XCTAssertEqual(
      paragraphInlines("见 https://example.com/a。*斜体*"),
      [.text("见 "), .link(destination: "https://example.com/a", children: [.text("https://example.com/a")]), .text("。"), .emphasis(children: [.text("斜体")])]
    )
    XCTAssertEqual(
      paragraphInlines("见 https://example.com/a。~~删除~~"),
      [.text("见 "), .link(destination: "https://example.com/a", children: [.text("https://example.com/a")]), .text("。"), .strikethrough(children: [.text("删除")])]
    )
    XCTAssertEqual(
      paragraphInlines("见 https://example.com/a。~单波浪~"),
      [.text("见 "), .link(destination: "https://example.com/a", children: [.text("https://example.com/a")]), .text("。"), .strikethrough(children: [.text("单波浪")])]
    )
    XCTAssertEqual(
      paragraphInlines("见 https://example.com/a。`https://example.com/b`"),
      [
        .text("见 "),
        .link(destination: "https://example.com/a", children: [.text("https://example.com/a")]),
        .text("。"),
        .link(destination: "https://example.com/b", children: [.code("https://example.com/b")]),
      ]
    )
    XCTAssertEqual(
      paragraphInlines("见 https://example.com/a、https://example.com/b"),
      [
        .text("见 "),
        .link(destination: "https://example.com/a", children: [.text("https://example.com/a")]),
        .text("、"),
        .link(destination: "https://example.com/b", children: [.text("https://example.com/b")]),
      ]
    )
    XCTAssertEqual(
      paragraphInlines("见 https://example.com/a，http://localhost:3000/b"),
      [
        .text("见 "),
        .link(destination: "https://example.com/a", children: [.text("https://example.com/a")]),
        .text("，"),
        .text("http://localhost:3000/b"),
      ]
    )

    // Non-ASCII letters in URL paths remain intact.
    XCTAssertEqual(
      paragraphInlines("见 https://zh.example.com/wiki/中文 页面"),
      [.text("见 "), .link(destination: "https://zh.example.com/wiki/中文", children: [.text("https://zh.example.com/wiki/中文")]), .text(" 页面")]
    )
    XCTAssertEqual(
      paragraphInlines("见 https://zh.example.com/wiki/中文。然后"),
      [.text("见 "), .link(destination: "https://zh.example.com/wiki/中文", children: [.text("https://zh.example.com/wiki/中文")]), .text("。然后")]
    )

    // Balanced parentheses stay; unbalanced trailing parenthesis is trimmed.
    let balanced = allLinks(in: transformedBlocks("https://example.com/path(1)"))
    XCTAssertEqual(balanced.map(\.destination), ["https://example.com/path(1)"])
    XCTAssertEqual(
      paragraphInlines("见 https://example.com/path(1)。然后"),
      [.text("见 "), .link(destination: "https://example.com/path(1)", children: [.text("https://example.com/path(1)")]), .text("。然后")]
    )
    XCTAssertEqual(
      paragraphInlines("(https://example.com/path)"),
      [.text("("), .link(destination: "https://example.com/path", children: [.text("https://example.com/path")]), .text(")")]
    )
    XCTAssertEqual(
      paragraphInlines("见 (https://example.com/path)。然后"),
      [.text("见 ("), .link(destination: "https://example.com/path", children: [.text("https://example.com/path")]), .text(")。然后")]
    )

    // Percent-encoded destination truncation works when suffix matches and refuses when it does not.
    let encodedSource = MarkdownContent(
      blocks: [.paragraph(content: [.link(destination: "https://example.com/a%E3%80%82%E7%84%B6%E5%90%8E", children: [.text("https://example.com/a。然后")])])],
      rendered: [:],
      highlightMaps: [:]
    )
    XCTAssertEqual(
      FileMarkdownView.content(encodedSource).blocks,
      [.paragraph(content: [.link(destination: "https://example.com/a", children: [.text("https://example.com/a")]), .text("。然后")])]
    )
    XCTAssertNil(ChatWebLink.truncateAutolinkDestination("https://example.com/unmatched", tail: "。然后"))
  }

  // MARK: - Block Containers, Fences & Escaped Text

  func testBlockContainersFencesAndEscapedTextPreserveSemantics() {
    let document = """
    ## `https://example.com/heading`

    > Quoted `https://example.com/quote`

    - Bullet `https://example.com/bullet`
    - [x] Task `https://example.com/task`

    1. Numbered `https://example.com/num`

    | Col |
    | --- |
    | `https://example.com/cell` |

    ---

    ```swift
    let url = "https://example.com/fenced"
    let local = "http://localhost:3000"
    ```

    https\\://example.com/escaped and \\`docs/escaped.md\\` and \\[label\\]\\(https\\://example.com/escaped-link\\)
    """

    for streaming in [false, true] {
      let blocks = transformedBlocks(document, streaming: streaming)
      let links = allLinks(in: blocks).map(\.destination)
      XCTAssertEqual(
        links,
        [
          "https://example.com/heading",
          "https://example.com/quote",
          "https://example.com/bullet",
          "https://example.com/task",
          "https://example.com/num",
          "https://example.com/cell",
        ],
        "streaming=\(streaming)"
      )
      XCTAssertTrue(blocks.contains { block in
        if case let .codeBlock(fence, content) = block {
          return fence == "swift" && content.contains("https://example.com/fenced")
        }
        return false
      })
      XCTAssertTrue(blocks.contains(.thematicBreak))
    }

    // Inline math, ruby, image, and inline HTML survive top-down traversal without loss.
    let rich = "Before <ruby>Tokyo<rt>toh-kee-oh</rt></ruby> and $x+y$ and ![alt](https://example.com/a.png) and <span>raw</span>"
    let richInlines = paragraphInlines(rich)
    XCTAssertTrue(richInlines.contains { node in
      if case let .text(text) = node { return MarkdownRuby.decode(text)?.base == "Tokyo" }
      return false
    })
    XCTAssertTrue(richInlines.contains { node in
      if case let .math(content, _) = node { return content == "x+y" }
      return false
    })
    XCTAssertTrue(richInlines.contains { node in
      if case let .text(text) = node { return text == "\u{F0000}lody-image:https://example.com/a.png" }
      return false
    })
    XCTAssertTrue(richInlines.contains { node in
      if case let .text(text) = node { return text == "\u{F0000}lody-html:<span>" }
      return false
    })
  }

  // MARK: - VoiceOver Custom Actions

  func testFileActionsIncludeHTTPFileAndMermaidLinksAndExcludeDowngradedLoopback() {
    let markdown = """
    ```mermaid
    graph TD
      A --> B
    ```

    Open `https://example.com/code`, [Docs](https://example.com/docs), [](https://example.com/empty), [管理后台](http://localhost:3000), `docs/report.md`, http://localhost:27320/artboard/1, [Overflow](https://example.com:9223372036854775808/x), and [Bad](javascript:alert(1)).
    """
    let theme = ChatMarkdownTheme.make(traits: UITraitCollection(userInterfaceStyle: .light), secondary: false)
    let content = FileMarkdownView.content(MarkdownContent(markdown: markdown, theme: theme), streaming: false)
    let view = FileMarkdownView()
    var tapped: [String] = []
    view.linkHandler = { payload, _, _ in
      switch payload {
      case .url(let url): tapped.append(url.absoluteString)
      case .string(let value): tapped.append(value)
      }
    }

    let actions = view.fileActions(content)
    let names = actions.map(\.name)
    XCTAssertTrue(names.first?.hasSuffix("Mermaid") == true, "Expected Mermaid action first: \(names)")
    XCTAssertEqual(
      Array(names.dropFirst()),
      [
        "https://example.com/code",
        "Docs",
        "https://example.com/empty",
        "管理后台",
        "docs/report.md",
      ]
    )
    XCTAssertFalse(names.contains { $0.contains("27320") || $0 == "Bad" || $0 == "Overflow" })

    // Executing each non-Mermaid action routes the exact href through linkHandler.
    for action in actions.dropFirst() {
      let handler = action.actionHandler
      XCTAssertNotNil(handler)
      _ = handler?(action)
    }
    XCTAssertEqual(
      tapped,
      [
        "https://example.com/code",
        "https://example.com/docs",
        "https://example.com/empty",
        "http://localhost:3000",
        "docs/report.md",
      ]
    )

    // Verify ChatMarkdownStore + ChatMarkdownView surfaces the same actions and routes onLink.
    let store = ChatMarkdownStore(traits: UITraitCollection(userInterfaceStyle: .light))
    let chatView = store.view(
      id: "voiceover-links",
      text: "Check `https://example.com/one` and http://localhost:3000/ignored and [Admin](http://localhost:3000)",
      secondary: false,
      streaming: false,
      width: 320
    )
    var routed: [String] = []
    chatView.onLink = { routed.append($0) }
    XCTAssertEqual(chatView.fileActions.map(\.name), ["https://example.com/one", "Admin"])
    for action in chatView.fileActions {
      _ = action.actionHandler?(action)
    }
    XCTAssertEqual(routed, ["https://example.com/one", "http://localhost:3000"])
  }
}
