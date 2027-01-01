import AppKit
import RigiUI

@MainActor
extension EngineSmokeTest {
    static func exerciseDocumentPlacement(_ session: EngineSession, documents: DocumentList) throws {
        let owner = AppController()
        let preferences = EditorPreferences.shared
        let previousView = preferences.initialView
        preferences.initialView = .fit
        defer {
            preferences.initialView = previousView
            PaletteCenter.shared.closeAll()
        }
        var opened: [ImageDocument] = []
        var windows: [NSWindow] = []
        defer {
            for window in windows { window.orderOut(nil) }
            for doc in opened {
                documents.items.removeAll { $0 === doc }
                var closed = false
                doc.closeImageWhenDrained { closed = true }
                let deadline = Date().addingTimeInterval(10)
                while !closed && Date() < deadline { spin(0.01) }
                check((try? session.info(doc.image)) == nil, "the placement fixture drains before engine shutdown")
            }
        }
        var paletteFrames: [CGRect]?
        for index in 0..<2 {
            let image = try session.newImage(width: 2400, height: 1800)
            let doc = try ImageDocument(session: session, image: image, name: "Placement \(index)")
            opened.append(doc)
            documents.items.append(doc)
            let infoBefore = try session.info(image)
            let undoBefore = try session.undoInfo(image)
            let pixelsBefore = try session.copyPixels(image, merged: true).pixels
            owner.open(doc)
            spin(0.1)
            guard let window = NSApp.windows.first(where: {
                ($0.windowController as? DocumentWindowController)?.imageDocument === doc
            }), let controller = window.windowController as? DocumentWindowController,
            let screen = window.screen else { check(false, "open adopts a real document window"); return }
            windows.append(window)
            let frames = NSApp.windows.filter { $0.isVisible && $0 is ClassicPaletteWindow }.map(\.frame)
            check(!frames.isEmpty, "palette frames exist before initial document fitting")
            let available = DocumentWindowPlacement.availableFrame(in: screen.visibleFrame, avoiding: frames)
            check(available.contains(window.frame), "the initial/cascaded document stays in the available screen area")
            let hasUsableSpace = !frames.contains { $0.intersects(available) }
            check(!hasUsableSpace || frames.allSatisfy { !$0.intersects(window.frame) },
                  "a usable document rectangle avoids every visible palette")
            check(waitForFit(controller), "initial Fit Image uses the placed window's final viewport")
            if let paletteFrames {
                check(frames == paletteFrames, "opening another document preserves all palette positions")
                exerciseScrollerFit(controller, window: window)
            }
            paletteFrames = frames
            let native = try session.info(image)
            let undoAfter = try session.undoInfo(image)
            let pixelsAfter = try session.copyPixels(image, merged: true).pixels
            check(native == infoBefore && undoAfter == undoBefore,
                  "placement and fitting preserve native image info, dirty state and history")
            check(pixelsAfter == pixelsBefore, "placement and fitting preserve all native composite bytes")
        }
    }

    // A scroll bar change can arrive on the last turn of the opening
    // run loop. Let the queued fit run before checking the final geometry.
    private static func waitForFit(_ controller: DocumentWindowController) -> Bool {
        let deadline = Date().addingTimeInterval(1)
        repeat {
            let viewport = controller.scrollView.contentSize
            if controller.canvas.frame.width <= viewport.width + 1,
               controller.canvas.frame.height <= viewport.height + 1 { return true }
            spin(0.01)
        } while Date() < deadline
        return false
    }

    private static func exerciseScrollerFit(_ controller: DocumentWindowController, window: NSWindow) {
        let scroll = controller.scrollView
        scroll.scrollerStyle = .overlay
        scroll.tile()
        // A 360-point viewport fits the 1800-pixel height exactly at 20% (1×) or 40% (2×).
        var frame = window.frame
        let borderWidth = frame.width - scroll.contentSize.width
        frame.size = CGSize(width: 640, height: 360 + frame.height - scroll.contentSize.height)
        window.setFrame(frame, display: true)
        controller.fitImage(nil)
        let fittedHeight = controller.canvas.frame.height
        check(abs(fittedHeight - scroll.contentSize.height) <= 1, "Fit Image fills the overlay viewport")

        scroll.scrollerStyle = .legacy
        scroll.tile()
        check(scroll.contentSize.height < fittedHeight && waitForFit(controller),
              "Fit Image adapts when scroll bars take space after the initial layout")

        let zoom = controller.canvas.zoomPercent
        // At 384 points the width fits exactly at 16% (1×) or 32% (2×).
        frame.size.width = 384 + borderWidth
        window.setFrame(frame, display: true)
        spin()
        check(controller.canvas.zoomPercent == zoom && controller.canvas.frame.width > scroll.contentSize.width,
              "resizing a fitted window keeps its zoom")

        scroll.scrollerStyle = .overlay
        scroll.tile()
        controller.fitImage(nil)
        scroll.scrollerStyle = .legacy
        scroll.tile()
        check(controller.canvas.frame.width > scroll.contentSize.width, "the narrower viewport needs a refit")
        controller.actualPixels(nil)
        spin()
        check(controller.canvas.zoomPercent == ZoomLadder.actualPixels,
              "Actual Pixels overrides a pending refit")
    }
}
