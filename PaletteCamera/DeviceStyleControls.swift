import SwiftUI

struct DeviceStyleControls: View {
    @ObservedObject var camera: CameraService
    let testing: Bool
    let close: () -> Void
    var body: some View {
        VStack(spacing:8) {
            HStack {
                Text("色调与冷暖").font(.caption.bold())
                Spacer()
                Button("收起",action:close)
            }
            Text("拖动调整，拍摄后保留当前效果。")
                .font(.caption2).foregroundStyle(.white.opacity(0.75))
            GeometryReader { geometry in
                let size=geometry.size
                ZStack {
                    RoundedRectangle(cornerRadius:12).fill(LinearGradient(colors:[.blue.opacity(0.65),.orange.opacity(0.8)],startPoint:.leading,endPoint:.trailing))
                    RoundedRectangle(cornerRadius:12).fill(LinearGradient(colors:[.white.opacity(0.4),.clear,.black.opacity(0.75)],startPoint:.top,endPoint:.bottom))
                    Circle().stroke(.white,lineWidth:2).frame(width:20,height:20)
                        .position(x:10+CGFloat((camera.deviceStyleWarmth+1)/2)*(size.width-20),
                                  y:10+CGFloat((1-camera.deviceStyleTone)/2)*(size.height-20))
                }.contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance:0).onChanged { value in
                        let warmth=Double(min(1,max(0,(value.location.x-10)/max(1,size.width-20))))*2-1
                        let tone=1-Double(min(1,max(0,(value.location.y-10)/max(1,size.height-20))))*2
                        camera.setDeviceStyle(enabled:true,tone:tone,warmth:warmth)
                    })
                    .accessibilityLabel("本机原生色调冷暖二维盘")
            }.frame(height:105)
            HStack {
                Button("标准") { camera.setDeviceStyle(enabled:true,tone:0,warmth:0) }
                Button("暖色") { camera.setDeviceStyle(enabled:true,tone:0.65,warmth:0.7) }
                Button("冷色") { camera.setDeviceStyle(enabled:true,tone:-0.65,warmth:-0.7) }
                Spacer()
                Text(String(format:"色调 %+.0f · 冷暖 %+.0f",camera.deviceStyleTone*100,camera.deviceStyleWarmth*100)).font(.caption2.monospacedDigit())
            }.font(.caption)
            if !camera.deviceStylePreviewAccepted {
                Text("正在准备风格预览…").font(.caption2).foregroundStyle(.yellow)
            }
        }.foregroundStyle(.white).tint(.yellow).padding(12)
            .background(.black.opacity(0.8),in:RoundedRectangle(cornerRadius:16))
            .disabled(testing)
    }
}
