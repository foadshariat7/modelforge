import SwiftUI

/// A horizontal bar showing a used fraction, with optional threshold markers
/// (e.g. the 70% "comfortable" line on the memory budget).
struct UsageBar: View {
    /// 0...1 (values outside are clamped).
    let fraction: Double
    var tint: Color = .accentColor
    var markers: [Double] = []
    var height: CGFloat = 8

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule()
                    .fill(tint.gradient)
                    .frame(width: max(height, width * min(max(fraction, 0), 1)))
                    .opacity(fraction > 0 ? 1 : 0)
                ForEach(markers, id: \.self) { marker in
                    Rectangle()
                        .fill(.secondary)
                        .frame(width: 1.5, height: height + 6)
                        .offset(x: width * min(max(marker, 0), 1) - 0.75)
                }
            }
        }
        .frame(height: height)
        .animation(.easeOut(duration: 0.35), value: fraction)
        .accessibilityElement()
        .accessibilityValue(Text("\(Int((fraction * 100).rounded())) percent"))
    }
}

#Preview {
    VStack(spacing: 20) {
        UsageBar(fraction: 0.42)
        UsageBar(fraction: 0.82, tint: .orange, markers: [0.7])
    }
    .padding()
    .frame(width: 300)
}
