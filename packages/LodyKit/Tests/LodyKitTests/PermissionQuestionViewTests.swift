import Foundation
import UIKit
import XCTest
@testable import LodyKit

@MainActor
final class PermissionQuestionViewTests: XCTestCase {
  private static func descendants(_ view: UIView) -> [UIView] {
    [view] + view.subviews.flatMap(descendants)
  }

  private func makeQuestions() throws -> SessionPermission.Questions {
    let json = #"""
    {
      "allowCustomAnswer": true,
      "questions": [
        {
          "id": "visibility",
          "header": "Visibility",
          "question": "Who should see this provider by default?",
          "options": [
            { "label": "All users (Recommended)" },
            { "label": "Developer mode only" }
          ],
          "multiSelect": false
        },
        {
          "id": "scope",
          "header": "Scope",
          "question": "Where should it appear?",
          "options": [
            { "label": "Provider list" },
            { "label": "Onboarding" }
          ],
          "multiSelect": false
        }
      ]
    }
    """#
    return try JSONDecoder().decode(SessionPermission.Questions.self, from: Data(json.utf8))
  }

  private func mount(
    meta: SessionPermission.Questions,
    style: UIUserInterfaceStyle
  ) -> (window: UIWindow, questionView: PermissionQuestionView) {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 640))
    window.overrideUserInterfaceStyle = style
    window.tintColor = LodyAccent.color
    let host = UIViewController()
    host.view.backgroundColor = .lodyGroupedBackground
    let questionView = PermissionQuestionView(meta: meta)
    questionView.frame = host.view.bounds
    questionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    host.view.addSubview(questionView)
    window.rootViewController = host
    window.makeKeyAndVisible()
    window.layoutIfNeeded()
    return (window, questionView)
  }

  private func actionButton(in view: UIView) -> UIButton? {
    Self.descendants(view).compactMap { $0 as? UIButton }.first {
      $0.accessibilityIdentifier == "question-next" || $0.accessibilityIdentifier == "question-submit"
    }
  }

  private func selectFirstOption(in view: UIView) {
    guard let collectionView = Self.descendants(view).compactMap({ $0 as? UICollectionView }).first else {
      XCTFail("Missing question options collection view")
      return
    }
    collectionView.layoutIfNeeded()
    collectionView.delegate?.collectionView?(collectionView, didSelectItemAt: IndexPath(item: 0, section: 0))
  }

  private func luminance(r: CGFloat, g: CGFloat, b: CGFloat) -> CGFloat {
    func linear(_ value: CGFloat) -> CGFloat {
      value <= 0.03928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
  }

  private func contrastRatio(_ first: UIColor, _ second: UIColor, traits: UITraitCollection) -> CGFloat {
    var r1: CGFloat = 0, g1: CGFloat = 0, b1: CGFloat = 0, a1: CGFloat = 0
    var r2: CGFloat = 0, g2: CGFloat = 0, b2: CGFloat = 0, a2: CGFloat = 0
    first.resolvedColor(with: traits).getRed(&r1, green: &g1, blue: &b1, alpha: &a1)
    second.resolvedColor(with: traits).getRed(&r2, green: &g2, blue: &b2, alpha: &a2)
    let l1 = luminance(r: r1, g: g1, b: b1)
    let l2 = luminance(r: r2, g: g2, b: b2)
    return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
  }

  private func renderedButtonTitleContrast(in window: UIWindow, button: UIButton) -> CGFloat {
    button.setNeedsUpdateConfiguration()
    button.updateConfiguration()
    window.layoutIfNeeded()
    let scale: CGFloat = 2
    let format = UIGraphicsImageRendererFormat()
    format.scale = scale
    format.opaque = true
    let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { ctx in
      window.layer.render(in: ctx.cgContext)
    }
    guard let cgImage = image.cgImage else {
      XCTFail("Failed to render window")
      return 1
    }
    let width = cgImage.width
    let height = cgImage.height
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    pixels.withUnsafeMutableBytes { bytes in
      let context = CGContext(
        data: bytes.baseAddress,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
      )!
      context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
    }

    func pixelLuminance(x: Int, y: Int) -> CGFloat {
      let clampedX = max(0, min(width - 1, x))
      let clampedY = max(0, min(height - 1, y))
      let offset = (clampedY * width + clampedX) * 4
      return luminance(
        r: CGFloat(pixels[offset]) / 255,
        g: CGFloat(pixels[offset + 1]) / 255,
        b: CGFloat(pixels[offset + 2]) / 255
      )
    }

    let rect = button.convert(button.bounds, to: window)
    let bgX = Int((rect.minX + 24) * scale)
    let bgY = Int(rect.midY * scale)
    let bgLum = pixelLuminance(x: bgX, y: bgY)

    let minX = Int((rect.minX + rect.width * 0.25) * scale)
    let maxX = Int((rect.minX + rect.width * 0.75) * scale)
    let minY = Int((rect.minY + rect.height * 0.25) * scale)
    let maxY = Int((rect.minY + rect.height * 0.75) * scale)

    var peakContrast: CGFloat = 1
    for py in minY..<maxY {
      for px in minX..<maxX {
        let fgLum = pixelLuminance(x: px, y: py)
        let ratio = (max(fgLum, bgLum) + 0.05) / (min(fgLum, bgLum) + 0.05)
        if ratio > peakContrast { peakContrast = ratio }
      }
    }
    return peakContrast
  }

  func testSubmitButtonContrastAcrossLightDarkAndStates() throws {
    let meta = try makeQuestions()

    let light = UITraitCollection(userInterfaceStyle: .light)
    let dark = UITraitCollection(userInterfaceStyle: .dark)
    let lightHigh = UITraitCollection(traitsFrom: [light, UITraitCollection(accessibilityContrast: .high)])
    let darkHigh = UITraitCollection(traitsFrom: [dark, UITraitCollection(accessibilityContrast: .high)])

    for style in [UIUserInterfaceStyle.light, .dark] {
      let (window, questionView) = mount(meta: meta, style: style)
      let button = try XCTUnwrap(actionButton(in: questionView))
      let config = try XCTUnwrap(button.configuration)
      let bg = try XCTUnwrap(config.baseBackgroundColor)
      let fg = try XCTUnwrap(config.baseForegroundColor)

      for traits in [light, dark, lightHigh, darkHigh] {
        XCTAssertGreaterThanOrEqual(
          contrastRatio(fg, bg, traits: traits),
          7.0,
          "Configured action button colors must meet high contrast"
        )
      }

      // Initially unanswered: Next button is disabled yet its title stays readable on the disabled fill.
      let mode = style == .dark ? "dark" : "light"
      XCTAssertEqual(button.accessibilityIdentifier, "question-next")
      XCTAssertFalse(button.isEnabled)
      let disabledContrast = renderedButtonTitleContrast(in: window, button: button)
      XCTAssertGreaterThanOrEqual(
        disabledContrast,
        1.5,
        "Disabled Next button title must remain legible in \(mode) mode (got \(disabledContrast))"
      )

      // Selecting an option enables Next with high contrast.
      selectFirstOption(in: questionView)
      XCTAssertTrue(button.isEnabled)
      let enabledNextContrast = renderedButtonTitleContrast(in: window, button: button)
      XCTAssertGreaterThanOrEqual(
        enabledNextContrast,
        7.0,
        "Enabled Next button title must have high contrast in \(mode) mode (got \(enabledNextContrast))"
      )

      // Advancing to the final question and selecting an option enables Submit with high contrast.
      button.sendActions(for: .touchUpInside)
      XCTAssertEqual(button.accessibilityIdentifier, "question-submit")
      XCTAssertFalse(button.isEnabled)
      selectFirstOption(in: questionView)
      XCTAssertTrue(button.isEnabled)
      let enabledSubmitContrast = renderedButtonTitleContrast(in: window, button: button)
      XCTAssertGreaterThanOrEqual(
        enabledSubmitContrast,
        7.0,
        "Enabled Submit button title must have high contrast in \(mode) mode (got \(enabledSubmitContrast))"
      )

      // Busy state disables the button and shows its activity indicator.
      questionView.update(busy: true, error: "")
      XCTAssertFalse(button.isEnabled)
      XCTAssertEqual(button.configuration?.showsActivityIndicator, true)
    }
  }
}
