import SwiftUI

struct CameraStyleControls: View {
    @Binding var selection: CameraStyleSelection
    let close: () -> Void
    let reset: () -> Void
    let disable: () -> Void

    private static let names = [
        "Standard": "标准", "WarmAuthentic": "暖色", "GoldWarm": "金色", "Cool": "冷色",
        "Colorful": "鲜明", "StarkBW": "高反差黑白", "LongGray": "柔灰",
        "Earthy": "大地色", "Neutral": "中性", "BlushWarm": "暖粉", "BrightPop": "明亮",
        "CloudCover": "云影", "DreamyHues": "梦幻", "TanWarm": "暖棕", "UrbanCool": "都市冷色"
    ]

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Picker("摄影风格", selection: $selection.cast) {
                    ForEach(SoftwareStyleModel.casts, id: \.self) { cast in
                        Text(Self.names[cast, default: cast]).tag(cast)
                    }
                }
                .pickerStyle(.menu)
                .lineLimit(1)
                .layoutPriority(1)
                Spacer()
                Button("重置", action: reset)
                Button("关闭风格", action: disable)
                Button(action: close) { Image(systemName: "chevron.down") }
                    .accessibilityLabel("收起摄影风格")
            }.font(.subheadline)
            GeometryReader { geometry in
                let width = geometry.size.width
                let height = geometry.size.height
                ZStack {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(LinearGradient(colors: [.teal.opacity(0.75), .gray, .orange], startPoint: .leading, endPoint: .trailing))
                    RoundedRectangle(cornerRadius: 10)
                        .fill(LinearGradient(colors: [.white.opacity(0.55), .clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom))
                    Circle().stroke(.white, lineWidth: 2).frame(width: 22, height: 22)
                        .position(x: 11 + (width - 22) * CGFloat((selection.color + 1) / 2),
                                  y: 11 + (height - 22) * CGFloat((1 - selection.tone) / 2))
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                    selection.color = Double(min(1, max(0, (drag.location.x - 11) / max(1, width - 22)))) * 2 - 1
                    selection.tone = 1 - Double(min(1, max(0, (drag.location.y - 11) / max(1, height - 22)))) * 2
                })
                .accessibilityLabel("摄影风格二维调色板")
            }.frame(height: 106)
            HStack {
                Text("色调 \(Int(selection.tone * 100))")
                Spacer()
                Text("颜色 \(Int(selection.color * 100))")
                Spacer()
                Text("强度")
                Slider(value: $selection.intensity, in: 0...1).frame(width: 76)
                    .accessibilityLabel("摄影风格强度")
            }.font(.caption.monospacedDigit())
        }.padding(12).background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 14))
    }
}
