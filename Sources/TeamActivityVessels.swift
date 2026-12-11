import SwiftUI

struct TeamReturnChamber {
    var frame:CGRect
    static let fileOutletLevels: [CGFloat] = [0.53, 0.78]

    func fileOutlet(at level: CGFloat) -> CGPoint {
        let x = 0.06 + (0.015 - 0.06) * (level - 0.28) / (0.87 - 0.28)
        return CGPoint(x: frame.minX + x * frame.width, y: frame.minY + level * frame.height)
    }

    var path:Path {
        let r=frame
        func at(_ x:CGFloat,_ y:CGFloat)->CGPoint { CGPoint(x:r.minX+x*r.width,y:r.minY+y*r.height) }
        return Path { p in
            p.move(to:at(0.38,0));p.addLine(to:at(0.62,0));p.addLine(to:at(0.62,0.12))
            p.addLine(to:at(0.94,0.28));p.addLine(to:at(0.985,0.87));p.addLine(to:at(0.89,0.995))
            p.addLine(to:at(0.11,0.995));p.addLine(to:at(0.015,0.87));p.addLine(to:at(0.06,0.28))
            p.addLine(to:at(0.38,0.12));p.closeSubpath()
        }
    }
}

enum TeamVesselInk {
    static func draw(_ c: GraphicsContext, geometry g:TeamInstrumentGeometry, dark:Bool) {
        let frame=g.frame, cabinet=g.tower, flask=g.cone, center=g.center, r=g.radius
        guard frame.width>25 && frame.height>35 else { return }
        let outline=TeamInstrumentTheme.quiet.opacity(dark ? 0.91:0.80)
        let high=dark ? Color(red:0.30,green:0.40,blue:0.47) : .white
        let low=TeamInstrumentTheme.metal
        let face=TeamInstrumentTheme.face
        let glass=TeamInstrumentTheme.glass
        func point(_ x:CGFloat,_ y:CGFloat)->CGPoint { CGPoint(x:x,y:y) }
        func line(_ a:CGPoint,_ b:CGPoint,_ ink:Color,_ w:CGFloat) {
            var p=Path();p.move(to:a);p.addLine(to:b);c.stroke(p,with:.color(ink),style:StrokeStyle(lineWidth:w,lineCap:.round))
        }
        func grad(_ p:Path,_ bounds:CGRect,_ a:Color,_ b:Color) {
            c.fill(p,with:.linearGradient(Gradient(colors:[a,b]), startPoint:point(bounds.minX,bounds.minY),endPoint:point(bounds.maxX,bounds.maxY)))
        }
        func body(_ p:Path,_ bounds:CGRect,_ fill:Color,_ raised:Bool=true) {
            if raised {
                c.fill(p.offsetBy(dx:1.2,dy:2.0),with:.color(.black.opacity(dark ? 0.30:0.11)))
                c.fill(p.offsetBy(dx:0.4,dy:1.1),with:.color(.black.opacity(0.08)))
            }
            grad(p,bounds,fill,low);c.stroke(p,with:.color(outline),lineWidth:0.68)
        }
        func plate(_ b:CGRect,_ radius:CGFloat=0.7) { body(Path(roundedRect:b,cornerRadius:radius),b,face) }
        func screw(_ v:CGPoint,_ size:CGFloat=1.2) {
            let b=CGRect(x:v.x-size,y:v.y-size,width:2*size,height:2*size)
            grad(Path(ellipseIn:b),b,high,low);c.stroke(Path(ellipseIn:b),with:.color(outline),lineWidth:0.45)
            line(point(v.x-size*0.38,v.y+size*0.38),point(v.x+size*0.38,v.y-size*0.38),outline,0.4)
        }
        func pipe(_ p:Path,_ width:CGFloat=3.1) {
            let style=StrokeStyle(lineWidth:width,lineCap:.round,lineJoin:.round)
            c.stroke(p.offsetBy(dx:0.7,dy:1.0),with:.color(.black.opacity(0.13)),style:style)
            c.stroke(p,with:.color(outline),style:style)
            c.stroke(p,with:.color(TeamInstrumentTheme.pipeLining),style:StrokeStyle(lineWidth:max(0.55,width-1.0),lineCap:.round,lineJoin:.round))
        }
        func pipeLine(_ a:CGPoint,_ b:CGPoint,_ w:CGFloat=3) { pipe(Path{p in p.move(to:a);p.addLine(to:b)},w) }
        let round=CGRect(x:center.x-r,y:center.y-r,width:2*r,height:2*r)
        let flange=round.insetBy(dx:-4.5,dy:-4.5)
        body(Path(ellipseIn:flange),flange,high)
        c.stroke(Path(ellipseIn:flange.insetBy(dx:1.3,dy:1.3)),with:.color(high.opacity(0.8)),lineWidth:0.7)
        c.fill(Path(ellipseIn:round),with:.color(glass))
        c.stroke(Path(ellipseIn:round),with:.color(outline),lineWidth:0.8)
        for i in 0..<12 {
            let a=Double(i)*Double.pi/6
            screw(point(center.x+(r+2.4)*cos(a),center.y+(r+2.4)*sin(a)),r>=19 ? 0.95:0.65)
        }
        // Etched graduations stay in the glass even when liquid is empty.
        if r>12 {
            for i in -3...3 {
                let dy=CGFloat(i)*r/4.5, reach=sqrt(r*r-dy*dy)-1.5
                for sign in [-1.0,1.0] {
                    let x=center.x+sign*reach
                    line(point(x,center.y+dy),point(x-sign*(i.isMultiple(of:2) ? 3.6:2),center.y+dy),outline.opacity(0.68),0.48)
                }
            }
        }
        let cx=flask.midX
        pipeLine(point(center.x,round.maxY+4),point(cx,flask.minY+3),max(3,r*0.35))
        let neckWidth=min(22,max(7,flask.width*0.23)),neckHeight=max(2.1,min(4,g.frame.height*0.018))
        let vY=flask.minY-3.5
        plate(CGRect(x:cx-neckWidth*0.5,y:vY-neckHeight-1,width:neckWidth,height:neckHeight))
        plate(CGRect(x:cx-neckWidth*0.60,y:vY+0.5,width:neckWidth*1.2,height:neckHeight))
        if r>14 {
            let wheel=point(cx+neckWidth*0.80,vY-neckHeight*0.6),vr=min(3.4,r*0.13)
            pipeLine(point(cx+neckWidth*0.35,wheel.y),wheel,1.2)
            c.stroke(Path(ellipseIn:CGRect(x:wheel.x-vr,y:wheel.y-vr,width:vr*2,height:vr*2)),with:.color(outline),lineWidth:0.72)
            for i in 0..<3 { let a=Double(i)*2*Double.pi/3;line(wheel,point(wheel.x+vr*cos(a),wheel.y+vr*sin(a)),outline,0.55) }
        }
        let bottle=TeamReturnChamber(frame:flask).path
        body(bottle,flask,high);var inner=c
        inner.clip(to:bottle);let inset=flask.insetBy(dx:2,dy:1.7)
        let insetShape=TeamReturnChamber(frame:inset).path
        inner.fill(insetShape,with:.color(glass));inner.stroke(insetShape,with:.color(high.opacity(0.70)),lineWidth:0.65)
        if flask.height>24 {
            var streak=Path();streak.move(to:point(flask.midX-flask.width*0.11,flask.minY+flask.height*0.18))
            streak.addQuadCurve(to:point(flask.minX+flask.width*0.16,flask.maxY-flask.height*0.12),control:point(flask.minX+flask.width*0.23,flask.midY))
            inner.stroke(streak,with:.color(high.opacity(0.75)),lineWidth:1.35)
            for i in 3...8 {
                let y=flask.minY+flask.height*CGFloat(i)/10, v=CGFloat(i)/10
                let x=TeamReturnChamber(frame:flask).fileOutlet(at:v).x+2
                for (a,sign) in [(x,1.0),(2*cx-x,-1.0)] { line(point(a,y),point(a+sign*(i.isMultiple(of:2) ? 3.5:1.8),y),outline,0.48) }
            }
        }
        let railY=g.output.y
        for (p,y) in [(g.inlet,center.y),(g.flaskOutlet,railY)] {
            pipeLine(p,point(cabinet.minX,y),max(2,neckHeight))
            plate(CGRect(x:cabinet.minX-3,y:y-2.6,width:3,height:5.2))
            plate(CGRect(x:p.x-0.8,y:y-2,width:2.1,height:4))
        }
        // The machinery stays behind the scrollable request cassettes.
        body(Path(roundedRect:cabinet,cornerRadius:1.4),cabinet,face)
        let cap=CGRect(x:cabinet.minX+cabinet.width*0.22,y:max(1,cabinet.minY*0.22),width:cabinet.width*0.56,height:max(2,cabinet.minY*0.75))
        var hood=Path();hood.move(to:point(cap.minX,cap.maxY));hood.addLine(to:point(cap.midX-cap.width*0.17,cap.minY));hood.addLine(to:point(cap.midX+cap.width*0.17,cap.minY));hood.addLine(to:point(cap.maxX,cap.maxY));hood.closeSubpath()
        body(hood,cap,high);plate(CGRect(x:cap.midX-cap.width*0.17,y:cap.minY-0.7,width:cap.width*0.34,height:1.7))
        plate(CGRect(x:cabinet.minX+2,y:cabinet.minY-1.2,width:cabinet.width-4,height:3.0))
        if cabinet.height>50 {
            for i in 0..<3 { let y=cabinet.minY+4.7+CGFloat(i)*2.0;line(point(cabinet.minX+1,y),point(cabinet.maxX-1,y),outline.opacity(0.7),0.5) }
            let x=cabinet.maxX-5.3,startY=cabinet.minY+13
            for offset in [0.0,2.2] {
                var p=Path();p.move(to:point(x-5+offset,startY));p.addQuadCurve(to:point(x+offset,startY+5),control:point(x+offset,startY));p.addLine(to:point(x+offset,cabinet.maxY-3));pipe(p,1.75)
            }
            for y in [0.31,0.59,0.85] {plate(CGRect(x:x-2.5,y:cabinet.minY+cabinet.height*y,width:7.2,height:1.9),0.35)}
            for i in 0..<3 {
                let y=cabinet.maxY-7+CGFloat(i)*1.7
                line(point(cabinet.minX+4,y),point(cabinet.minX+min(21,cabinet.width*0.35),y),outline,0.58)
            }
            screw(point(cabinet.maxX-10,cabinet.minY+16),0.9)
        }
    }
}
