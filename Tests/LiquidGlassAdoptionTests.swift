import AppKit
import SwiftUI
import Testing
@testable import XcodeSwitcher

/// The recorder retains its AppKit glass background; SwiftUI glass effects are
/// also available on macOS 26+. Exercise the actual recorder subviews here.
@MainActor
@Suite("Liquid Glass 适配")
struct LiquidGlassAdoptionTests {
    /// Matches by type name so the check itself does not require macOS 26, which
    /// would make the "no glass on older systems" expectation unverifiable.
    private func glassSubviews(of view: NSView) -> [NSView] {
        view.subviews.filter { String(describing: type(of: $0)) == "NSGlassEffectView" }
    }

    private func makeRecorder() -> ShortcutRecorderNSView {
        ShortcutRecorderNSView(frame: NSRect(x: 0, y: 0, width: 220, height: 28))
    }

    @Test("安装玻璃背景前后：macOS 26+ 有且仅有 1 个，更早系统为 0")
    func recorderUsesGlassBackgroundOnlyWhenAvailable() {
        let view = makeRecorder()
        #expect(glassSubviews(of: view).isEmpty, "安装前不应有玻璃视图")

        view.installGlassBackgroundIfAvailable()

        if #available(macOS 26.0, *) {
            #expect(glassSubviews(of: view).count == 1)
        } else {
            #expect(glassSubviews(of: view).isEmpty)
        }
    }

    @Test("重复安装不会叠加玻璃视图")
    func installingGlassIsIdempotent() {
        let view = makeRecorder()
        view.installGlassBackgroundIfAvailable()
        view.installGlassBackgroundIfAvailable()
        view.installGlassBackgroundIfAvailable()
        #expect(glassSubviews(of: view).count <= 1)
    }

    @Test("降低透明度移除材质，恢复后只安装一层背景并保留录制状态")
    func transparencyChangesReconcileBackground() {
        let view = makeRecorder()
        view.installGlassBackgroundIfAvailable()
        view.isRecording = true
        for _ in 0..<3 {
            view.updateAppearance(reduceTransparency: true, increasedContrast: false)
            #expect(view.subviews.count == 1, "实心模式只保留文字子视图")
            #expect(view.isRecording)
            #expect(view.accessibilityValue() != nil)
            view.updateAppearance(reduceTransparency: false, increasedContrast: false)
            #expect(view.subviews.count == 2, "恢复后只有文字和一层材质")
        }
        if #available(macOS 26.0, *) {
            #expect((glassSubviews(of: view).first as? NSGlassEffectView)?.tintColor != nil)
        }
    }

    @Test("增强对比度边界随设置实时更新，禁用状态可访问")
    func contrastAndDisabledStateUpdate() {
        let view = makeRecorder()
        view.updateAppearance(reduceTransparency: true, increasedContrast: true)
        #expect(view.layer?.borderWidth == 1)
        view.updateAppearance(reduceTransparency: true, increasedContrast: false)
        #expect(view.layer?.borderWidth == 0.5)
        view.isEnabled = false
        #expect(!view.isAccessibilityEnabled())
        #expect(!view.accessibilityPerformPress())
        view.isEnabled = true
        #expect(view.isAccessibilityEnabled())
    }

    @Test("操作行随可用宽度在横排与纵排之间切换")
    func actionRowFitsNarrowAndWideContainers() {
        func height(at width: CGFloat) -> CGFloat {
            let host = NSHostingView(rootView: AdaptiveActionRow {
                Color.clear.frame(width: 180, height: 28)
                Color.clear.frame(width: 180, height: 28)
            }.frame(width: width))
            return host.fittingSize.height
        }
        #expect(height(at: 400) == 28)
        #expect(height(at: 300) == 66)
    }

    @Test("录制状态用玻璃着色表达，而不是重绘背景")
    func recordingTintsGlassSurface() throws {
        let view = makeRecorder()
        view.installGlassBackgroundIfAvailable()
        guard #available(macOS 26.0, *) else { return }
        let glass = try #require(glassSubviews(of: view).first as? NSGlassEffectView)
        #expect(glass.tintColor == nil)

        view.isRecording = true
        #expect(glass.tintColor != nil, "录制时应给玻璃加上强调色")

        view.isRecording = false
        #expect(glass.tintColor == nil)
    }

    @Test("控件自身是可访问元素，标签不单独暴露")
    func recorderExposesSingleAccessibilityElement() {
        let view = makeRecorder()
        #expect(view.accessibilityRole()?.rawValue == "AXButton")
        // accessibilityLabel() already returns String?; a cast here is a no-op
        // and fails the build under -warnings-as-errors.
        #expect(view.accessibilityLabel()?.isEmpty == false)
        #expect(view.accessibilityValue() != nil)
    }

    @Test("覆盖标签不吞掉点击")
    func passthroughLabelIgnoresHitTesting() {
        let label = PassthroughLabel(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
        #expect(label.hitTest(NSPoint(x: 50, y: 10)) == nil)
    }
}
