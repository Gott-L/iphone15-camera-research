import Foundation
import SwiftUI

struct StyleControls: View {
    @Binding var recipe: StyleRecipe

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .firstTextBaseline) {
                Text("自定义风格").font(.headline)
                Spacer()
                Button("重置") { recipe = StyleRecipe() }
                    .font(.subheadline)
                    .accessibilityHint("恢复自然风格及默认参数")
            }

            presetPicker
            palette
            valueSlider("色调", value: $recipe.tone, range: -1...1, symbol: "circle.lefthalf.filled")
            valueSlider("色彩", value: $recipe.color, range: -1...1, symbol: "paintpalette")
            valueSlider("冷暖", value: $recipe.warmth, range: -1...1, symbol: "thermometer.medium")
            valueSlider("强度", value: $recipe.intensity, range: 0...1, symbol: "slider.horizontal.3")
        }
    }

    private var presetPicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(StylePreset.allCases) { preset in
                    Button {
                        recipe.preset = preset
                    } label: {
                        VStack(spacing: 7) {
                            RoundedRectangle(cornerRadius: 10)
                                .fill(swatch(for: preset))
                                .frame(width: 48, height: 48)
                                .overlay {
                                    if recipe.preset == preset {
                                        Image(systemName: "checkmark.circle.fill")
                                            .font(.title3)
                                            .foregroundStyle(.white)
                                            .shadow(radius: 2)
                                    }
                                }
                            Text(preset.title)
                                .font(.caption)
                                .foregroundStyle(recipe.preset == preset ? Color.accentColor : Color.primary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(
                            recipe.preset == preset ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.07),
                            in: RoundedRectangle(cornerRadius: 14)
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(preset.title)
                    .accessibilityValue(recipe.preset == preset ? "已选中" : "未选中")
                }
            }
            .padding(.vertical, 2)
        }
    }

    private var palette: some View {
        VStack(spacing: 6) {
            HStack {
                Text("明亮")
                Spacer()
                Text("拖动调整色调与色彩")
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            GeometryReader { proxy in
                let width = proxy.size.width
                let height = proxy.size.height
                ZStack {
                    RoundedRectangle(cornerRadius: 18)
                        .fill(LinearGradient(
                            colors: [Color(red: 0.64, green: 0.68, blue: 0.73),
                                     Color(red: 0.92, green: 0.56, blue: 0.40)],
                            startPoint: .leading, endPoint: .trailing
                        ))
                    RoundedRectangle(cornerRadius: 18)
                        .fill(LinearGradient(
                            colors: [.white.opacity(0.42), .clear, .black.opacity(0.58)],
                            startPoint: .top, endPoint: .bottom
                        ))
                    Path { path in
                        path.move(to: CGPoint(x: width / 2, y: 10))
                        path.addLine(to: CGPoint(x: width / 2, y: height - 10))
                        path.move(to: CGPoint(x: 10, y: height / 2))
                        path.addLine(to: CGPoint(x: width - 10, y: height / 2))
                    }
                    .stroke(.white.opacity(0.32), style: StrokeStyle(lineWidth: 1, dash: [3, 4]))

                    Circle()
                        .fill(.white.opacity(0.18))
                        .frame(width: 24, height: 24)
                        .overlay(Circle().stroke(.white, lineWidth: 2.5))
                        .shadow(color: .black.opacity(0.3), radius: 3, y: 1)
                        .position(
                            x: 12 + CGFloat((recipe.normalized.color + 1) / 2) * max(1, width - 24),
                            y: 12 + CGFloat((1 - recipe.normalized.tone) / 2) * max(1, height - 24)
                        )
                }
                .contentShape(RoundedRectangle(cornerRadius: 18))
                .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                    let x = min(1, max(0, (value.location.x - 12) / max(1, width - 24)))
                    let y = min(1, max(0, (value.location.y - 12) / max(1, height - 24)))
                    recipe.color = Double(x) * 2 - 1
                    recipe.tone = 1 - Double(y) * 2
                })
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("二维调色板")
                .accessibilityHint("也可使用下方色调和色彩滑块精确调整")
            }
            .frame(height: 168)

            HStack {
                Text("低彩")
                Spacer()
                Text("浓郁")
                Spacer()
                Text("鲜明")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private func valueSlider(
        _ title: String, value: Binding<Double>, range: ClosedRange<Double>, symbol: String
    ) -> some View {
        VStack(spacing: 3) {
            HStack {
                Label(title, systemImage: symbol)
                Spacer()
                Text(title == "强度"
                     ? String(format: "%.0f%%", value.wrappedValue * 100)
                     : String(format: "%+.0f", value.wrappedValue * 100))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .font(.subheadline)
            Slider(value: value, in: range, step: 0.01)
                .accessibilityLabel(title)
        }
    }

    private func swatch(for preset: StylePreset) -> LinearGradient {
        let colors: [Color]
        switch preset {
        case .natural: colors = [Color(red: 0.64, green: 0.76, blue: 0.65), Color(red: 0.92, green: 0.79, blue: 0.63)]
        case .amber: colors = [Color(red: 0.93, green: 0.71, blue: 0.37), Color(red: 0.57, green: 0.33, blue: 0.21)]
        case .rose: colors = [Color(red: 0.93, green: 0.72, blue: 0.73), Color(red: 0.65, green: 0.48, blue: 0.65)]
        case .contrast: colors = [Color(red: 0.23, green: 0.39, blue: 0.36), Color(red: 0.77, green: 0.40, blue: 0.23)]
        case .cool: colors = [Color(red: 0.57, green: 0.74, blue: 0.83), Color(red: 0.29, green: 0.39, blue: 0.57)]
        case .mono: colors = [.white.opacity(0.85), .black.opacity(0.8)]
        }
        return LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}
