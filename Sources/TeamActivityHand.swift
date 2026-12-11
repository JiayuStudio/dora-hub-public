import SwiftUI

struct TeamHandHeader: View {
    var hand: TeamHandSnapshot
    var channel: Int?
    var compact: Bool
    var body: some View {
        let active=hand.action != nil
        let ink=TeamHandInk.tint(hand.action)
        HStack(spacing:3) {
            Color.clear.frame(width:compact ? 61:77, height:25)
                .anchorPreference(key:TeamWheelAnchors.self,value:.bounds) { ["host-port":$0] }
            VStack(alignment:.leading,spacing:0) {
                HStack(spacing:3) {
                    Text("本机").fontWeight(.semibold)
                    if active, let channel { Text(String(format:"#%02d",channel)).font(.system(size:7.5,weight:.bold,design:.monospaced)).foregroundStyle(ink) }
                    if hand.count>1 { Text("×\(hand.count)").font(.system(size:7.5,weight:.bold,design:.monospaced)).foregroundStyle(ink) }
                }
                if active { Text(hand.label).font(.system(size:compact ? 7.5:8,weight:.semibold)).foregroundStyle(ink) }
            }.fixedSize(horizontal:true,vertical:false)
        }.font(.system(size:10,design:.monospaced)).padding(.horizontal,5).frame(height:28)
            .background(RoundedRectangle(cornerRadius:3).fill(Color(nsColor:.textBackgroundColor).opacity(0.86)))
            .overlay { RoundedRectangle(cornerRadius:3).stroke(active ? ink.opacity(0.68):TeamInstrumentTheme.quiet.opacity(0.5),lineWidth:0.65) }
            .accessibilityElement(children:.ignore).accessibilityLabel(active ? "本机，"+hand.label : "本机")
            .accessibilityValue((channel.map { "线路 "+String($0) } ?? "") + (hand.count>1 ? "，\(hand.count) 个界面调用" : ""))
            .help(active ? "本机界面调用 · "+hand.label+(channel.map { " · 线路 "+String($0) } ?? "") : "本机 · 当前没有观察到电脑界面调用")
    }
}

enum TeamHandInk {
    static func tint(_ action:TeamHostAction?) -> Color {
        switch action {
        case .observe: return TeamInstrumentTheme.blue
        case .operate: return TeamInstrumentTheme.amber
        case .access: return TeamInstrumentTheme.delegate
        default: return TeamInstrumentTheme.quiet
        }
    }
    static func draw(_ hand:TeamHandSnapshot, in box:CGRect, at date:Date, context:GraphicsContext, reduced:Bool) {
        guard box.width>=12 && box.height>=12 else { return }
        let active=hand.action != nil, reach=hand.extensionAt(date,reduced:reduced)
        let modelWidth:CGFloat=78, modelHeight:CGFloat=27
        let scale=min(box.width/modelWidth,box.height/modelHeight)
        var c=context; c.translateBy(x:box.midX-modelWidth*scale/2,y:box.midY-modelHeight*scale/2); c.scaleBy(x:scale,y:scale)
        let metal=TeamInstrumentTheme.annotation, dark=TeamInstrumentTheme.quiet, ink=tint(hand.action)
        let bright=Color(nsColor:.textBackgroundColor), x=modelWidth-19
        func line(_ p:CGPoint,_ q:CGPoint,_ color:Color,_ width:CGFloat) {
            var l=Path();l.move(to:p);l.addLine(to:q)
            c.stroke(l,with:.color(color),style:StrokeStyle(lineWidth:width,lineCap:.round,lineJoin:.round))
        }
        func pt(_ x:Double,_ y:Double)->CGPoint { CGPoint(x:x,y:y) }
        func dot(_ p:CGPoint,_ r:CGFloat,_ color:Color) {
            c.fill(Path(ellipseIn:CGRect(x:p.x-r,y:p.y-r,width:r*2,height:r*2)),with:.color(color))
        }
        func plate(_ rect:CGRect,_ radius:CGFloat,_ color:Color) {
            let p=Path(roundedRect:rect,cornerRadius:radius)
            c.fill(p.offsetBy(dx:0.6,dy:0.9),with:.color(.black.opacity(0.19)))
            c.fill(p,with:.color(color)); c.stroke(p,with:.color(metal),lineWidth:0.75)
        }
        // Bevel, foot, I/O jack and inset screen form a single fixed chassis.
        plate(CGRect(x:x+0.5,y:4.1,width:17.4,height:13.1),1.55,bright)
        let window=Path(roundedRect:CGRect(x:x+2.0,y:5.8,width:14.3,height:8.7),cornerRadius:0.6)
        c.fill(window,with:.color((reach>0.87 ? ink:dark).opacity(reach>0.87 ? 0.21:0.12)))
        c.stroke(window,with:.color(dark.opacity(0.72)),lineWidth:0.53)
        line(pt(x+9.2,18),pt(x+9.2,20.8),metal,1.65)
        line(pt(x+5.2,21),pt(x+13.2,21),metal,1.22)
        dot(pt(x+14.3,15.9),0.55,reach>0.90 ? ink:dark)
        do {
            let dock=pt(x-0.1,13.8)
            plate(CGRect(x:x-1.9,y:dock.y-2.25,width:2.7,height:4.6),0.45,bright)
            let base=pt(8.5,22.1)
            // Inverse kinematics keeps joint lengths fixed and seats the plug on the port.
            let wrist=pt(27.8+(dock.x-6.3-27.8)*reach,25.4+(dock.y-25.4)*reach-0.9*sin(.pi*reach))
            let dx=wrist.x-base.x, dy=wrist.y-base.y, d=max(0.1,hypot(dx,dy)), l1=23.9,l2=23.7
            let u=min(l1,(l1*l1-l2*l2+d*d)/(2*d)),h=sqrt(max(0,l1*l1-u*u))
            let elbow=pt(base.x+u*dx/d+h*dy/d,base.y+u*dy/d-h*dx/d)
            // Folded arm clears the top of the panel, with a constant-length deployed pose.
            func rod(_ a:CGPoint,_ b:CGPoint,_ thick:CGFloat) {
                line(pt(a.x+0.6,a.y+1.1),pt(b.x+0.6,b.y+1.1),.black.opacity(0.18),thick+0.7)
                line(a,b,metal,thick); line(a,b,bright,thick-1.5); line(a,b,ink.opacity(0.75),0.82)
            }
            plate(CGRect(x:3,y:21,width:12,height:2.8),0.7,bright)
            rod(base,elbow,4.6); rod(elbow,wrist,3.7)
            for (p,r) in [(base,3.0),(elbow,2.7),(wrist,1.85)] {
                dot(p,r,metal);dot(p,r-0.75,bright);dot(p,r*0.38,ink)
            }
            line(wrist,pt(wrist.x+3.7,wrist.y),metal,2.8)
            let fingerGap=1.7-0.55*reach
            for sign in [-1.0,1.0] {
                line(pt(wrist.x+3.3,wrist.y+sign*fingerGap),pt(wrist.x+6.2,wrist.y+sign*fingerGap),ink,0.85)
            }
            if active && reach>0.87 {
                let t=reduced ? 0.45 : date.timeIntervalSince(hand.started)
                let px=x+2.8, py=6.9
                if hand.action == .observe {
                    let scan=px+2+(0.5+0.5*cos(t*4.9))*8.8
                    line(pt(scan,py),pt(scan,py+6.1),ink,1.0)
                    line(pt(px+0.9,py+0.9),pt(px+3.0,py+0.9),metal,0.6)
                } else {
                    let offset = reduced ? 0 : sin(t*3.0)*0.65
                    var cursor=Path(); cursor.move(to:pt(px+4+offset,py+0.4));cursor.addLine(to:pt(px+4.4+offset,py+6.4));cursor.addLine(to:pt(px+6.1+offset,py+4.8));cursor.addLine(to:pt(px+9.0+offset,py+4.9));cursor.closeSubpath()
                    c.fill(cursor,with:.color(ink))
                }
                if !reduced, let shot = hand.contactJet(at:date) {
                    for i in -1...1 {
                        let a=pt(dock.x-7.0,dock.y+Double(i)*1.55), b=pt(dock.x+3.5,dock.y+Double(i)*0.30)
                        let from=shot.fromScreen ? b:a, to=shot.fromScreen ? a:b
                        func along(_ t:Double)->CGPoint {pt(from.x+(to.x-from.x)*t,from.y+(to.y-from.y)*t)}
                        let h=along(shot.progress), tail=along(max(0,shot.progress-0.44))
                        line(pt(tail.x+0.5,tail.y+0.75),pt(h.x+0.5,h.y+0.75),.black.opacity(0.30),1.05)
                        line(tail,h,ink,i==0 ? 1.3:0.75)
                        if i==0 { dot(h,0.72,bright) }
                    }
                }
                dot(dock,1.1,ink)
            }
        }
    }
}
