import Foundation
import Vision
import XCTest

/// A device-only test bridge, scoped to the system Photos app. It accepts no code,
/// URLs, shell commands, library deletion or sharing actions.
final class PaletteDeviceUITests:XCTestCase {
    private var photos=XCUIApplication(bundleIdentifier:"com.apple.mobileslideshow")
    private var targetName = "com.apple.mobileslideshow"
    private let blocked=["删除","共享","分享","发送","购买","订阅","移除","Delete","Share","Send","Purchase"]
    func testNativeCameraStyleShutter() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.activate()
        let shutter = app.buttons["按当前原生风格拍照"]
        if !shutter.exists {
            app.buttons["更多"].tap()
            app.buttons["iPhone 16 原生风格实验"].tap()
        }
        XCTAssertTrue(shutter.waitForExistence(timeout: 12))
        let picker = app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", "摄影风格选取器")
        ).firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 8))
        let previous = String(describing: picker.value) + picker.label
        picker.swipeLeft()
        let changed = NSPredicate { _, _ in
            picker.exists && String(describing: picker.value) + picker.label != previous
        }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: changed, object: nil)], timeout: 5), .completed)
        shutter.tap()
        XCTAssertTrue(app.staticTexts["已保存 · 原片已归档"].waitForExistence(timeout: 18))
    }
    func testPhotosControlBridge() throws {
        try runEditorBridge()
    }

    // An opt-in test run for inspecting the Photos actions offered by Shortcuts
    // on the connected OS version. Never execute the user's existing shortcuts.
    func testShortcutsCatalogBridge() throws {
        photos = XCUIApplication(bundleIdentifier: "com.apple.shortcuts")
        targetName = "com.apple.shortcuts"
        try runEditorBridge()
    }

    private func acceptShortcutsWelcome() throws {
        let screen = XCUIScreen.main.screenshot()
        guard let pixels = screen.image.cgImage else { throw failure("Missing display image") }
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        request.recognitionLevel = .accurate
        try VNImageRequestHandler(cgImage: pixels).perform([request])
        let words = (request.results ?? []).compactMap { row in
            row.topCandidates(1).first.map { ($0.string, row.boundingBox) }
        }
        guard words.contains(where: { $0.0.contains("欢迎使用") && $0.0.contains("快捷指令") }),
              words.contains(where: { $0.0.contains("关闭快捷指令") }) else {
            throw failure("Shortcuts welcome screen absent")
        }
        let matches = words.filter { $0.0 == "接受并继续" }
        guard matches.count == 1, let frame = matches.first?.1 else { throw failure("Consent button absent") }
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let button = system.buttons["接受并继续"]
        if button.exists && button.isHittable { button.tap(); return }
        let point = CGVector(dx: frame.midX, dy: 1 - frame.midY)
        system.coordinate(withNormalizedOffset: point).tap()
    }
    func testPaletteControlBridge() throws {
        photos = XCUIApplication()
        targetName = "PaletteCamera"
        photos.activate()
        try runEditorBridge()
    }
    private func runEditorBridge() throws {
        continueAfterFailure=true;executionTimeAllowance=1800
        let root=FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0].appendingPathComponent("PhotosControl",isDirectory:true)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let ready:[String:Any]=["stage":"photos_control_ready","bundle":targetName,"version":4]
        try write(ready,to:root.appendingPathComponent("ready.json"))
        var last="";let deadline=Date().addingTimeInterval(1500)
        while Date()<deadline {
            let file=root.appendingPathComponent("command.json")
            if let size=try? file.resourceValues(forKeys:[.fileSizeKey]).fileSize,size<=8192,
               let data=try? Data(contentsOf:file),let c=try? JSONSerialization.jsonObject(with:data) as? [String:Any],
               let id=c["id"] as? String,id != last,id.count<=80 {
                last=id
                do {
                    var result=try perform(c);result["commandID"]=id;result["stage"]="photos_control_result"
                    try write(result,to:root.appendingPathComponent("result-"+id+".json"))
                    if c["action"] as? String == "finish" {return}
                } catch {
                    try write(["stage":"photos_control_result","commandID":id,"error":error.localizedDescription],to:root.appendingPathComponent("result-"+id+".json"))
                }
            }
            RunLoop.current.run(until:Date().addingTimeInterval(0.25))
        }
    }
    private func perform(_ c:[String:Any]) throws -> [String:Any] {
        let action=c["action"] as? String ?? ""
        if action=="finish" {return ["finished":true]}
        if targetName == "com.apple.shortcuts", action == "acceptShortcutsWelcome" {
            try acceptShortcutsWelcome()
            return ["action":action, "dispatched":true]
        }
        if targetName == "com.apple.shortcuts", action == "searchPhotoActions" {
            guard photos.state == .runningForeground else { throw failure("Shortcuts must be foreground") }
            let field = photos.searchFields.firstMatch
            guard field.exists, field.isHittable else { throw failure("Search field absent") }
            field.tap()
            field.typeText("照片")
            return ["action":action, "dispatched":true]
        }
        if action=="launch" {photos.activate();return state()}
        guard photos.state == .runningForeground else{throw failure("System Photos must be foreground")}
        switch action {
        case "state":return state()
        case "tapLabel","holdLabel","setSlider":
            let label=c["label"] as? String ?? ""
            guard !label.isEmpty,!blocked.contains(where:{label.localizedCaseInsensitiveContains($0)}) else{throw failure("Action label outside photo editing scope")}
            let matches=photos.descendants(matching:.any).matching(NSPredicate(format:"label == %@ OR identifier == %@",label,label))
            let index=c["index"] as? Int ?? 0
            guard index>=0,index<matches.count else{throw failure("Observed element absent")}
            let element=matches.element(boundBy:index)
            guard element.exists,element.isHittable else{throw failure("Observed element not hittable")}
            if action=="holdLabel" {element.press(forDuration:1.5)}
            else if action=="setSlider" {
                guard element.elementType == .slider,let value=c["value"] as? Double,value.isFinite,(0...1).contains(value) else{throw failure("Valid slider/value required")}
                element.adjust(toNormalizedSliderPosition:value)
            } else {element.tap()}
        case "tapPoint","holdPoint","drag":
            func coordinate(_ x:String,_ y:String) throws -> XCUICoordinate {
                guard let a=c[x] as? Double,let b=c[y] as? Double,a.isFinite,b.isFinite,(0...1).contains(a),(0...1).contains(b) else{throw failure("Bounded screen coordinates required")}
                return photos.coordinate(withNormalizedOffset:CGVector(dx:a,dy:b))
            }
            let start=try coordinate("x","y")
            if action=="drag" {start.press(forDuration:0.1,thenDragTo:try coordinate("endX","endY"))}
            else if action=="holdPoint" { start.press(forDuration: 2.2) }
            else {start.tap()}
        case "swipe":
            switch c["direction"] as? String {
            case "up":photos.swipeUp()
            case "down":photos.swipeDown()
            case "left":photos.swipeLeft()
            case "right":photos.swipeRight()
            default:throw failure("Unsupported swipe")
            }
        case "screenshot":
            let root=FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0].appendingPathComponent("PhotosControl")
            let name="screen-"+(c["id"] as? String ?? UUID().uuidString)+".png"
            try photos.screenshot().pngRepresentation.write(to:root.appendingPathComponent(name),options:.atomic)
            return ["screenshot":name,"scope":"System Photos UI; not exported original media"]
        default:throw failure("Unsupported command")
        }
        return ["action": action, "dispatched": true]
    }
    private func state()->[String:Any] {
        var rows:[[String:Any]]=[]
        for element in photos.descendants(matching:.any).allElementsBoundByIndex.prefix(160) where element.exists {
            let f=element.frame
            rows.append(["label":String(element.label.prefix(240)),"identifier":String(element.identifier.prefix(240)),
                "type":element.elementType.rawValue,"hittable":element.isHittable,"enabled":element.isEnabled,
                "value":String(describing:element.value ?? ""),"frame":[f.origin.x,f.origin.y,f.width,f.height]])
        }
        return ["bundle":targetName,"applicationState":photos.state.rawValue,"elements":rows]
    }
    private func write(_ value:[String:Any],to url:URL) throws {
        try JSONSerialization.data(withJSONObject:value,options:[.sortedKeys,.prettyPrinted]).write(to:url,options:.atomic)
    }
    private func failure(_ reason:String)->NSError {NSError(domain:"PalettePhotosControl",code:1,userInfo:[NSLocalizedDescriptionKey:reason])}
}
