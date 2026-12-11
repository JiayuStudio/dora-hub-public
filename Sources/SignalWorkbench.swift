import AppKit
import WebKit
import Network
import Vision

typealias SignalPayload = [String:Any]
func finishWork(_ result:SignalPayload) -> Never {
    let data = (try? JSONSerialization.data(withJSONObject:result)) ?? Data()
    FileHandle.standardOutput.write(data)
    exit(result["ok"] as? Bool == true ? 0 : 1)
}

final class WorkbenchButton: NSButton {
    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else {return false};performClick(nil);return true
    }
}

final class Pad: NSObject {
    let entry=NSTextField(string:"")
    let receipt=NSTextField(labelWithString:"READY")
    let button=WorkbenchButton(title:"Apply",target:nil,action:nil)
    let view=NSView(frame:NSRect(x:0,y:0,width:390,height:155))
    var clicks=0
    @objc func apply() { clicks += 1; receipt.stringValue=entry.stringValue }
    func perform(_ actions:[SignalPayload], privateSession:Bool=false) {
        let app=NSApplication.shared
        app.setActivationPolicy(.accessory)
        let panel=NSPanel(contentRect:view.bounds,styleMask:[.titled,.nonactivatingPanel],backing:.buffered,defer:false)
        if privateSession {panel.sharingType = .none;panel.isRestorable=false}
        panel.title="SIGNAL · 本地工具工作台";panel.contentView=view;panel.becomesKeyOnlyIfNeeded=true
        view.wantsLayer=true;view.layer?.backgroundColor=NSColor.white.cgColor
        entry.frame=NSRect(x:18,y:96,width:295,height:30)
        button.frame=NSRect(x:16,y:53,width:90,height:30);button.target=self;button.action=#selector(apply)
        receipt.frame=NSRect(x:18,y:9,width:350,height:37);receipt.font = .systemFont(ofSize:24);receipt.textColor = .black
        [entry,button,receipt].forEach(view.addSubview)
        if !privateSession { panel.orderBack(nil) }
        var ocr=[String](),png:String?,imageSize=0
        for act in actions {
            switch act["op"] as? String {
            case "type":
                guard let text=act["text"] as? String,text.utf8.count<=4000 else {finishWork(["ok":false,"error":"输入无效"])}
                panel.makeFirstResponder(entry)
                if let editor=panel.fieldEditor(true,for:entry) as? NSTextView {
                    editor.selectAll(nil);editor.insertText(text,replacementRange:editor.selectedRange());entry.stringValue=editor.string
                } else {finishWork(["ok":false,"error":"原生输入框未就绪"])}
            case "press":
                guard button.accessibilityPerformPress() else {finishWork(["ok":false,"error":"按钮辅助操作失败"])}
            case "click":
                let center=NSPoint(x:button.bounds.midX,y:button.bounds.midY)
                let point=button.convert(center,to:view)
                guard let hit=view.hitTest(point),hit===button || hit.isDescendant(of:button) else {finishWork(["ok":false,"error":"受控鼠标未命中按钮"])}
                button.performClick(nil)
            case "screenshot","ocr":
                guard let rep=view.bitmapImageRepForCachingDisplay(in:view.bounds) else {finishWork(["ok":false,"error":"截图不可用"])}
                view.displayIfNeeded();view.cacheDisplay(in:view.bounds,to:rep)
                guard let cg=rep.cgImage else {finishWork(["ok":false,"error":"没有图像"])}
                imageSize=cg.width*cg.height
                if act["op"] as? String=="ocr" {
                    let req=VNRecognizeTextRequest();req.recognitionLevel = .fast;req.usesCPUOnly = true
                    do {try VNImageRequestHandler(cgImage:cg).perform([req]);ocr=(req.results ?? []).compactMap{$0.topCandidates(1).first?.string}} catch {finishWork(["ok":false,"error":"Vision OCR 失败"])}
                } else if act["returnImage"] as? Bool==true {png=rep.representation(using:.png,properties:[:])?.base64EncodedString()}
            default: finishWork(["ok":false,"error":"工作台动作不存在"])
            }
        }
        var reply:SignalPayload=["ok":true,"application":"SignalWorkbench/AppKit","scope":"ownedWindow","value":receipt.stringValue,"clicks":clicks,"pixels":imageSize,"ocr":ocr]
        if let png {reply["png"]=png}
        panel.orderOut(nil);finishWork(reply)
    }
}

final class VaultDocument: NSObject, WKURLSchemeHandler {
    let content: Data
    let url = URL(string:"signal-vault://document/" + UUID().uuidString)!
    init(_ html: String) {
        let meta = "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; style-src 'unsafe-inline'; form-action 'none'; base-uri 'none'\">"
        content=Data((meta+html).utf8)
    }
    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard task.request.url == url else {task.didFailWithError(URLError(.resourceUnavailable));return}
        task.didReceive(URLResponse(url:url,mimeType:"text/html",expectedContentLength:content.count,textEncodingName:"utf-8"))
        task.didReceive(content);task.didFinish()
    }
    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}

final class LocalPage: NSObject,WKNavigationDelegate {
    var web:WKWebView!
    var listener:NWListener!
    var link:URL!
    var fields=SignalPayload()
    func start(_ data:SignalPayload) throws {
        fields=data
        let config=WKWebViewConfiguration();config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically=false
        let preferences=WKWebpagePreferences();preferences.allowsContentJavaScript=false;config.defaultWebpagePreferences=preferences
        if data["privateSession"] as? Bool == true {
            let document = VaultDocument(data["html"] as? String ?? "")
            config.setURLSchemeHandler(document, forURLScheme:"signal-vault")
            web=WKWebView(frame:NSRect(x:0,y:0,width:600,height:430),configuration:config)
            web.navigationDelegate=self;link=document.url;web.load(URLRequest(url:document.url));return
        }
        web=WKWebView(frame:NSRect(x:0,y:0,width:600,height:430),configuration:config);web.navigationDelegate=self
        let params=NWParameters.tcp;params.requiredLocalEndpoint = .hostPort(host:"127.0.0.1",port:.any)
        listener=try NWListener(using:params)
        let html=Data((data["html"] as? String ?? "").utf8)
        listener.newConnectionHandler={conn in
            conn.start(queue:.main);conn.receive(minimumIncompleteLength:1,maximumLength:8000){_,_,_,_ in
                var content=Data("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; form-action 'none'; frame-src 'none'; base-uri 'none'\r\nConnection: close\r\nContent-Length: \(html.count)\r\n\r\n".utf8)
                content.append(html);conn.send(content:content,completion:.contentProcessed{_ in conn.cancel()})
            }
        }
        listener.stateUpdateHandler={status in
            if case .ready=status,let port=self.listener.port {self.link=URL(string:"http://127.0.0.1:\(port)/");self.web.load(URLRequest(url:self.link))}
            if case .failed=status {finishWork(["ok":false,"error":"本机网页服务启动失败"])}
        }
        listener.start(queue:.main)
    }
    func webView(_ webView:WKWebView,decidePolicyFor navigationAction:WKNavigationAction,decisionHandler:@escaping(WKNavigationActionPolicy)->Void){
        decisionHandler(navigationAction.request.url==link ? .allow:.cancel)
    }
    func webView(_ webView:WKWebView,didFinish navigation:WKNavigation!) {
        let selectors=[fields["selector"] as? String ?? "body",fields["click"] as? String ?? ""]
        let encoded=String(decoding:(try? JSONSerialization.data(withJSONObject:selectors)) ?? Data("[]".utf8),as:UTF8.self)
        let js="(()=>{const [s,c]=\(encoded);if(c){const e=document.querySelector(c);if(!e)return null;e.click()}const e=document.querySelector(s);return e?{text:e.innerText||e.textContent,checked:!!e.checked,tag:e.tagName}:null})()"
        web.evaluateJavaScript(js,in:nil,in:.defaultClient){result in
            switch result {case .success(let value):
                guard let obj=value as? SignalPayload else {finishWork(["ok":false,"error":"DOM 元素缺失"])}
                finishWork(["ok":true,"origin":self.link.scheme=="signal-vault" ? "private-document" : "localhost","dom":obj,"storage":"ephemeral"])
            case .failure:finishWork(["ok":false,"error":"DOM 查询失败"])}
        }
    }
}
@main struct WorkbenchMain {
    static func main() {
        do { try PublicEdition.prepare() } catch { fputs((error.localizedDescription + "\n"), stderr); exit(78) }
        let app=NSApplication.shared;app.setActivationPolicy(.accessory)
        guard let req=(try? JSONSerialization.jsonObject(with:FileHandle.standardInput.readDataToEndOfFile())) as? SignalPayload else {finishWork(["ok":false,"error":"工作台请求无效"])}
        if req["tool"] as? String=="computer" {let pad=Pad();withExtendedLifetime(pad){pad.perform(req["actions"] as? [SignalPayload] ?? [],privateSession:req["privateSession"] as? Bool == true)}}
        let page=LocalPage()
        do {try page.start(req);DispatchQueue.main.asyncAfter(deadline:.now()+20){finishWork(["ok":false,"error":"本机页面超时"])};withExtendedLifetime(page){app.run()}}
        catch {finishWork(["ok":false,"error":"本机浏览器启动失败"])}
    }
}

