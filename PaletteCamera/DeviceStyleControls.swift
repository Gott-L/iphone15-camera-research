import SwiftUI

struct DeviceStyleControls: View {
    @ObservedObject var camera: CameraService
    let testing: Bool
    let compare: () -> Void
    var body: some View {
        VStack(spacing:8) {
            HStack {
                Text("本机原生风格 · 旧版输入实验").font(.caption.bold())
                Spacer()
                Button("关闭") { camera.setDeviceStyle(enabled:false,tone:0,warmth:0) }
            }
            Text("此处验证设备自带的色调/冷暖管线；iPhone 16 新风格仍在单独适配。")
                .font(.caption2).fixedSize(horizontal:false,vertical:true)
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
                Button("暖色测试") { camera.setDeviceStyle(enabled:true,tone:0.65,warmth:0.7) }
                Button("冷色测试") { camera.setDeviceStyle(enabled:true,tone:-0.65,warmth:-0.7) }
                Spacer()
                Text(String(format:"色调 %+.0f · 冷暖 %+.0f",camera.deviceStyleTone*100,camera.deviceStyleWarmth*100)).font(.caption2.monospacedDigit())
            }.font(.caption)
            Text(camera.deviceStyleStatus).font(.caption2).fixedSize(horizontal:false,vertical:true)
            Button(testing ? "正在拍摄原生对照组…" : "自动拍摄原生风格对照组") { compare() }
                .font(.caption.bold()).disabled(testing || !camera.deviceStyleEnabled)
            Text("相机交付的旧版风格原片会保留；尚未提供撤销旧版风格的功能。")
                .font(.caption2).foregroundStyle(.white.opacity(0.75))
        }.foregroundStyle(.white).tint(.yellow).padding(12)
            .background(.black.opacity(0.8),in:RoundedRectangle(cornerRadius:16))
            .disabled(testing)
    }
}
