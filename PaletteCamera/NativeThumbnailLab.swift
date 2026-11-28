import SwiftUI

struct NativeThumbnailLab:View {
    @Environment(\.dismiss) private var dismiss
    @State private var probe:PaletteThumbnailStyleProbe?
    @State private var contents:Any?
    @State private var report="正在准备原生输出…"
    @State private var selected=0
    @State private var ready=false
    var body:some View {
        NavigationStack {
            VStack(spacing:18) {
                Text("原生风格缩略图链路").font(.headline)
                Text("同一完整画面依次切换标准、暖色和冷色。需对照画面判断风格是否生效。")
                    .font(.caption).foregroundStyle(.secondary)
                NativeThumbnailSurface(contents:contents,rect:CGRect(x:0,y:0,width:1,height:1))
                    .frame(width:280,height:280).background(.black)
                HStack(spacing:8) {
                    ForEach(0..<3,id:\.self) {index in
                        Button(["标准","暖色","冷色"][index]) {selected=index;probe?.selectStyle(at:UInt(index))}
                            .buttonStyle(.bordered).tint(selected==index ? .yellow : .secondary)
                            .accessibilityLabel("缩略图实验"+["标准","暖色","冷色"][index])
                    }
                }.disabled(!ready)
                ScrollView {Text(report).font(.caption.monospaced()).frame(maxWidth:.infinity,alignment:.leading).textSelection(.enabled)}
            }.padding().navigationTitle("原生风格实验")
                .toolbar {ToolbarItem(placement:.confirmationAction) {Button("完成") {probe?.stop();dismiss()}}}
        }.task {
            UIApplication.shared.isIdleTimerDisabled=true
            try? await Task.sleep(for:.milliseconds(650))
            guard !Task.isCancelled else{return}
            let value=PaletteThumbnailStyleProbe(log:NativeLabLog.write);probe=value;value.start()
            for _ in 0..<350 {
                guard !Task.isCancelled else{break}
                contents=value.contents
                ready=value.report["running"] as? Bool == true && value.report["finished"] as? Bool != true
                if let data=try? JSONSerialization.data(withJSONObject:value.report,options:[.prettyPrinted,.sortedKeys]),let text=String(data:data,encoding:.utf8) {report=text}
                if value.report["finished"] as? Bool == true {break}
                try? await Task.sleep(for:.milliseconds(200))
            }
        }.onDisappear {probe?.stop();UIApplication.shared.isIdleTimerDisabled=false}
    }
}
private struct NativeThumbnailSurface:UIViewRepresentable {
    let contents:Any?
    let rect:CGRect
    func makeUIView(context:Context)->UIView {UIView()}
    func updateUIView(_ view:UIView,context:Context) {
        view.layer.contents=contents;view.layer.contentsRect=rect;view.layer.contentsGravity = .resizeAspect
    }
}
