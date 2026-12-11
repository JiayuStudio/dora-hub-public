import SwiftUI

struct TeamMovingScale: View, Animatable {
    let layout:TeamWheelGeometry
    var angle:Double
    var animatableData:Double { get { angle } set { angle=newValue } }
    var body:some View {
        Canvas { c,_ in
            let radius=layout.emitterRadius, inside=layout.radius+layout.cardWidth/2
            let arc=asin(min(0.96,(layout.size.height/2+15)/max(1,inside)))*180/Double.pi+0.5
            var hair=Path(),marks=Path()
            for tick in Int(floor((angle-arc)*4))...Int(ceil((angle+arc)*4)) {
                let nominal=Double(tick)/4, shown=nominal-angle, major=tick.isMultiple(of:20)
                let dist=layout.rulerWidth*(major ? 0.56 : tick.isMultiple(of:4) ? 0.35:0.16)
                let a=layout.point(shown,radius:radius-2.3),b=layout.point(shown,radius:radius-2.3-dist)
                if major {
                    marks.move(to:a);marks.addLine(to:b)
                    let p=layout.point(shown,radius:inside+layout.rulerWidth*0.28)
                    var glyph=c;glyph.translateBy(x:p.x,y:p.y);glyph.rotate(by:.degrees(shown))
                    glyph.draw(Text(String(format:"%03d",(Int(nominal)%360+360)%360)).font(.system(size:layout.rulerWidth<24 ? 5.5:7,design:.monospaced)).foregroundColor(TeamInstrumentTheme.annotation),at:.zero)
                } else { hair.move(to:a);hair.addLine(to:b) }
            }
            c.stroke(hair,with:.color(TeamInstrumentTheme.quiet.opacity(0.72)),lineWidth:0.60)
            c.stroke(marks,with:.color(TeamInstrumentTheme.annotation.opacity(0.92)),lineWidth:0.8)
        }.accessibilityHidden(true).allowsHitTesting(false)
    }
}
