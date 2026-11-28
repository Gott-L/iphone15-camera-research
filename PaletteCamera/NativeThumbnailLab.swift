import SwiftUI

struct NativeThumbnailLab:View {
    @Environment(\.dismiss) private var dismiss
    @State private var probe:PaletteThumbnailStyleProbe?
    @State private var contents:Any?
    @State private var report="正在准备原生输出…"
    var body:some View {
        NavigationStack {
            VStack(spacing:18) {
                Text("原生风格缩略图链路").font(.headline)
                Text("此实验仅验证系统输出。收到回调不代表三列已有正确风格画面。")
                    .font(.caption).foregroundStyle(.secondary)
                HStack(spacing:8) {
                    ForEach(0..<3,id:\.self) {index in
                        VStack {
                            NativeThumbnailSurface(contents:contents,rect:probe?.contentsRect(at:UInt(index)) ?? .zero)
                                .frame(width:100,height:100).background(.black)
                            Text(["标准","暖色","冷色"][index]).font(.caption)
                        }
                    }
                }
                ScrollView {Text(report).font(.caption.monospaced()).frame(maxWidth:.infinity,alignment:.leading).textSelection(.enabled)}
            }.padding().navigationTitle("原生风格实验")
                .toolbar {ToolbarItem(placement:.confirmationAction) {Button("完成") {probe?.stop();dismiss()}}}
        }.task {
            try? await Task.sleep(for:.milliseconds(650))
            guard !Task.isCancelled else{return}
            let value=PaletteThumbnailStyleProbe(log:NativeLabLog.write);probe=value;value.start()
            for _ in 0..<120 {
                guard !Task.isCancelled else{break}
                contents=value.contents
                if let data=try? JSONSerialization.data(withJSONObject:value.report,options:[.prettyPrinted,.sortedKeys]),let text=String(data:data,encoding:.utf8) {report=text}
                if value.report["finished"] as? Bool == true {break}
                try? await Task.sleep(for:.milliseconds(200))
            }
        }.onDisappear {probe?.stop()}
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
