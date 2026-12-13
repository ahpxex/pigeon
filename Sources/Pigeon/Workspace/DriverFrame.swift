import SwiftUI

extension View {
    /// Names this view for the debug driver: its frame, in points from the
    /// window's top-left corner, is listed by GET /ui/frames so a test can
    /// click it with POST /input/mouse. Compiled out of Release builds
    /// (PIGEON_DRIVER), where this returns the view unchanged.
    @ViewBuilder
    func driverFrame(_ id: String) -> some View {
        #if PIGEON_DRIVER
        background(GeometryReader { proxy in
            let frame = proxy.frame(in: .global)
            Color.clear
                .onAppear { DriverFrames.frames[id] = frame }
                .onChange(of: frame) { DriverFrames.frames[id] = $0 }
                .onDisappear { DriverFrames.frames[id] = nil }
        })
        #else
        self
        #endif
    }
}

#if PIGEON_DRIVER
/// Frames of the views named with `driverFrame`, for GET /ui/frames.
@MainActor
enum DriverFrames {
    static var frames: [String: CGRect] = [:]
}
#endif
