import SwiftUI

/// Light glass orb with flowing orbital filaments; no video, downloads or remote assets.
struct RayWaveOrb: View {
    enum Mode { case idle, standby, listening, thinking, speaking }
    var mode: Mode
    var level: Double = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    private var speed: Double {
        switch mode {
        case .idle: return 0.28
        case .standby: return 0.48
        case .listening: return 1.15
        case .thinking: return 1.50
        case .speaking: return 1.85
        }
    }
    private var energy: Double {
        switch mode {
        case .idle: return 0.20
        case .standby: return 0.30
        case .listening: return 0.34 + min(1,max(0,level))*0.66
        case .thinking: return 0.58
        case .speaking: return 0.78
        }
    }
    var body: some View {
        TimelineView(.animation(minimumInterval:1.0/30.0, paused:reduceMotion || scenePhase != .active)) { timeline in
            let t = reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy:600)*speed
            Canvas { context,size in
                let d = min(size.width,size.height)
                let c = CGPoint(x:size.width/2,y:size.height/2)
                let r = d*0.36
                let disk = CGRect(x:c.x-r,y:c.y-r,width:r*2,height:r*2)
                let teal = Color(red:0.15,green:0.77,blue:0.73)
                let azure = Color(red:0.23,green:0.49,blue:0.94)
                let ink = Color(red:0.10,green:0.24,blue:0.32)
                let glow = Path(ellipseIn:CGRect(x:c.x-d*0.48,y:c.y-d*0.48,width:d*0.96,height:d*0.96))
                context.fill(glow,with:.radialGradient(Gradient(colors:[teal.opacity(0.13),azure.opacity(0.055),.clear]),center:c,startRadius:0,endRadius:d*0.48))
                let sphere = Path(ellipseIn:disk)
                context.fill(sphere,with:.radialGradient(Gradient(colors:[.white,Color(red:0.98,green:0.995,blue:1),Color(red:0.84,green:0.94,blue:0.97)]),center:CGPoint(x:c.x-r*0.32,y:c.y-r*0.42),startRadius:0,endRadius:r*1.65))
                // All filaments share one circular centre and identical X/Y scale.
                // Small radial waves preserve the spherical silhouette in every mode.
                for k in 0..<16 {
                    let q = Double(k)/15
                    let phase = q*2*Double.pi
                    var path = Path()
                    for step in 0...128 {
                        let theta = Double(step)/128*2*Double.pi
                        let ripple = sin(theta*3 + t + phase)*0.033 + cos(theta*5-t*0.74+phase)*0.015
                        let breathing = 0.012*sin(t*0.65+phase)
                        let radius = Double(r)*(1.00 + 0.12*q + breathing + ripple*(0.55+energy))
                        let x = Double(c.x) + radius*cos(theta)
                        let y = Double(c.y) + radius*sin(theta)
                        if step == 0 { path.move(to:CGPoint(x:x,y:y)) } else { path.addLine(to:CGPoint(x:x,y:y)) }
                    }
                    path.closeSubpath()
                    context.stroke(path,with:.linearGradient(Gradient(colors:[teal.opacity(0.16+0.19*q),azure.opacity(0.14+0.20*q),ink.opacity(0.17)]),startPoint:CGPoint(x:c.x-r,y:c.y-r),endPoint:CGPoint(x:c.x+r,y:c.y+r)),style:StrokeStyle(lineWidth:k%5 == 0 ? 1.55 : 0.7,lineCap:.round,lineJoin:.round))
                }
                // A faint circular rim anchors the moving mesh without flattening it.
                let rimRadius = r*1.17
                let rim = Path(ellipseIn:CGRect(x:c.x-rimRadius,y:c.y-rimRadius,width:rimRadius*2,height:rimRadius*2))
                context.stroke(rim,with:.linearGradient(Gradient(colors:[teal.opacity(0.18),azure.opacity(0.12),ink.opacity(0.06)]),startPoint:CGPoint(x:c.x-rimRadius,y:c.y-rimRadius),endPoint:CGPoint(x:c.x+rimRadius,y:c.y+rimRadius)),lineWidth:0.7)
                // A single elegant dark waveform inside the luminous center.
                var inside = context
                inside.clip(to:sphere)
                for k in 0..<4 {
                    var wave = Path()
                    let phase = Double(k)*0.45
                    for step in 0...100 {
                        let u = Double(step)/100
                        let envelope = pow(max(0,sin(.pi*u)),0.8)
                        let y = Double(c.y) + Double(r)*envelope*(0.12*sin(u*2*Double.pi-0.7)+0.20*(0.35+energy)*sin(u*3*Double.pi+t+phase)+Double(k)*0.052-0.075)
                        let x = Double(c.x-r)+Double(r*2)*u
                        if step == 0 { wave.move(to:CGPoint(x:x,y:y)) } else { wave.addLine(to:CGPoint(x:x,y:y)) }
                    }
                    inside.stroke(wave,with:.linearGradient(Gradient(colors:[ink.opacity(0.18),k==1 ? ink : teal.opacity(0.8),azure.opacity(0.22)]),startPoint:CGPoint(x:disk.minX,y:c.y),endPoint:CGPoint(x:disk.maxX,y:c.y)),style:StrokeStyle(lineWidth:k==1 ? 3.4 : 1.15,lineCap:.round,lineJoin:.round))
                }
                context.stroke(sphere,with:.color(Color.white.opacity(0.85)),lineWidth:1.2)
            }
        }.shadow(color:Color(red:0.17,green:0.56,blue:0.61).opacity(0.13),radius:20,x:0,y:5)
    }
}
