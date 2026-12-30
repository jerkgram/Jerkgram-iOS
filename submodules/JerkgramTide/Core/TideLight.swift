import Foundation

struct TideDissolve {
    static let foreground = 0.34
    static let background = 2 * foreground
    // Let the local metadata reader's 250 ms preview fallback get a turn
    // before fading both surfaces to a placeholder.
    static let coverGrace = 0.30

    private(set) var palette = TidePalette.idle
    private var origin = TidePalette.idle
    private var target = TidePalette.idle
    private var start: Double?
    private var waitingForFrame = false
    var active: Bool { start != nil }

    mutating func change(to next: TidePalette, at time: Double, animated: Bool) {
        guard animated else {
            target = next
            finish()
            return
        }
        guard target != next else { return }
        // A skip halfway through the fade starts at the last displayed frame.
        origin = palette
        target = next
        if origin == next { finish() }
        else { start = time }
    }

    mutating func advance(at time: Double, visible: Bool = true) {
        guard let start else { return }
        // A newly attached Metal layer stays transparent until its first
        // successful drawable. Preparation must not consume the crossfade.
        guard visible else { waitingForFrame = true; return }
        if waitingForFrame {
            waitingForFrame = false
            origin = palette
            self.start = time
            return
        }
        let progress = (time - start) / Self.background
        if progress >= 1 { finish() }
        else { palette = origin.blend(target, progress: progress) }
    }

    mutating func finish() {
        waitingForFrame = false
        start = nil
        palette = target
        origin = target
    }
}

/// A soft light map of the artwork, plus three chromatic lights. The entire
/// per-frame payload fits inline in a Metal command. The first 202 float4s
/// are the original Studio map. Two additional vectors locate its lights.
struct TidePalette: Equatable {
    typealias Color = SIMD4<Float>
    static let grid = 14
    let colors: [Color]

    static let idle = TidePalette(colors: [
        Color(0.25, 0.41, 0.95, 1), Color(0.81, 0.31, 0.56, 1),
        Color(0.14, 0.68, 0.85, 1), Color(0.3, 0.5, 0.7, 0.4)
    ] + Array(repeating: Color(0.08, 0.1, 0.18, 1), count: grid * grid))

    static func sample(_ rgba: [UInt8]) -> TidePalette {
        guard rgba.count >= 4, rgba.count.isMultiple(of: 4) else { return .idle }
        let side = max(1, Int(sqrt(Double(rgba.count / 4))))
        var pixels = [Color]()
        var points = [SIMD2<Float>]()
        points.reserveCapacity(rgba.count / 4)
        pixels.reserveCapacity(rgba.count / 4)
        var gridSum = [Color](repeating: .zero, count: grid * grid)
        var weights = [Float](repeating: 0, count: grid * grid)
        var mean = Color.zero
        for offset in stride(from: 0, to: rgba.count, by: 4) where rgba[offset + 3] > 127 {
            let c = Color(Float(rgba[offset]), Float(rgba[offset+1]), Float(rgba[offset+2]), 255) / 255
            let pos = SIMD2<Float>(Float(offset / 4 % side) + 0.5, Float(offset / 4 / side) + 0.5) / Float(side)
            pixels.append(c)
            points.append(pos)
            mean += c
            let u = pos * Float(grid) - 0.5
            let strength = 0.55 + chroma(c) + 0.5 * high(c)
            // Separable quadratic splat. A bright sign can light a wall
            // without turning the entire cover into its average color.
            for j in max(0, min(grid-1, Int(u.y)-1))...min(grid-1, Int(u.y)+2) {
                for i in max(0, Int(u.x)-1)...min(grid-1, Int(u.x)+2) {
                    let d = u - SIMD2<Float>(Float(i), Float(j))
                    let k = max(0, 1 - (d.x*d.x + d.y*d.y) * 0.24)
                    let w = strength * k * k
                    gridSum[j*grid+i] += c * w
                    weights[j*grid+i] += w
                }
            }
        }
        guard !pixels.isEmpty else { return .idle }
        mean /= Float(pixels.count)
        func high(_ c: Color) -> Float { max(c.x, c.y, c.z) }
        func chroma(_ c: Color) -> Float { high(c) - min(c.x, c.y, c.z) }
        func tint(_ c: Color) -> Color {
            let floor = min(c.x, c.y, c.z)
            let x = c - floor * min(0.94, chroma(c) * 3.6)
            let normalized = x / max(0.055, high(x))
            return Color(normalized.x, normalized.y, normalized.z, 1)
        }
        let tints = pixels.map(tint)
        func separation(_ a: Color, _ b: Color) -> Float {
            let v = a - b
            return v.x*v.x + v.y*v.y + v.z*v.z
        }
        func pick(_ first: Int? = nil, _ second: Int? = nil) -> Int {
            var choice = 0, best: Float = -1
            for i in pixels.indices {
                let c = pixels[i]
                var distance: Float = 1
                if let first { distance = separation(tints[i], tints[first]) }
                if let second { distance = min(distance, separation(tints[i], tints[second])) }
                let score = (0.025 + chroma(c)) * (0.35 + high(c)) * (0.09 + distance)
                if score > best { best = score; choice = i }
            }
            return choice
        }
        let a = pick(), b = pick(a), c = pick(a, b)
        let tintStrength = min(1, max(0, (chroma(pixels[a]) - 0.045) * 4))
        func light(_ i: Int) -> Color {
            let color = tints[i]
            let neutral = Color(0.94, 0.94, 0.94, 1)
            return neutral + (color - neutral) * tintStrength
        }
        var values = [light(a), light(b), light(c), Color(points[a].x, points[a].y, points[b].x, points[b].y)]
        for i in gridSum.indices {
            let pixel = weights[i] > 0 ? gridSum[i] / weights[i] : mean
            values.append(Color(pixel.x, pixel.y, pixel.z, 1))
        }
        return TidePalette(colors: values)
    }

    func blend(_ next: TidePalette, progress: Double) -> TidePalette {
        let t = Float(min(1, max(0, progress)))
        if t == 0 { return self }
        if t == 1 { return next }
        let f = t * t * (3 - 2 * t)
        return TidePalette(colors: zip(colors, next.colors).map { $0 + ($1 - $0) * f })
    }

    func uniforms(phase: Double, motion: LabMotion, light: Bool, detail: Bool = true,
                  reading: Double = 0, lights: Bool = false) -> [Color] {
        var result = [Color]()
        result.reserveCapacity(lights ? 204 : 202)
        result.append(contentsOf: colors.prefix(4))
        result.append(Color(Float(phase), Float(motion.bass), Float(motion.level), Float(motion.beat)))
        result.append(Color(light ? 1 : 0, detail ? 1 : 0, Float(min(1, max(0, reading))), 0))
        result.append(contentsOf: colors.dropFirst(4))
        if lights {
            // Frame constants. Compute once on the Metal worker instead
            // of evaluating seven trigonometric expressions per fragment.
            let t = Float(phase)
            let anchor = colors[3]
            let angle = 0.53 * sin(0.171 * t) + 0.63 * (anchor.w - anchor.y)
            let sunX = 0.22 * cos(t * 0.24) + 0.4 * (anchor.x - 0.5)
            let sunY = -0.12 + 0.23 * sin(0.31 * t)
            let moonX = 0.38 * sin(t * 0.19 + 0.8)
            let moonY = 0.17 + 0.22 * cos(0.23 * t)
            let key = colors[0]
            let chroma = max(key.x, key.y, key.z) - min(key.x, key.y, key.z)
            let x = min(1, max(0, (chroma - 0.06) / (0.64 - 0.06)))
            result.append(Color(cos(angle), sin(angle), x * x * (3 - 2 * x), 0))
            result.append(Color(sunX, sunY, moonX, moonY))
        }
        return result
    }
}

enum TideLight {
    static let field = """
    float3 pigment(float2 xy, constant float4 *p) {
        float x = 12.98f * (0.5f + 0.49f * sin((xy.x-0.5f)*3.1f));
        float y = 12.98f * (0.5f + 0.49f * sin((xy.y-0.5f)*3.1f));
        int i = 6 + int(x) + int(y)*14;
        float tx = x-float(int(x)), ty = y-float(int(y));
        tx = mix(tx, tx*tx*(3.0f-2.0f*tx), 0.38f);
        ty = mix(ty, ty*ty*(3.0f-2.0f*ty), 0.38f);
        return mix(mix(p[i].xyz,p[i+1].xyz,tx),mix(p[i+14].xyz,p[i+15].xyz,tx),ty);
    }
    float3 tideColor(float2 uv, constant float4 *p) {
        float t=p[4].x, bass=p[4].y, energy=p[4].z, beat=p[4].w;
        float2 q=uv-0.5f;
        float2 rotation = p[202].xy;
        float2 x=float2(q.x*rotation.x-q.y*rotation.y, q.y*rotation.x+q.x*rotation.y);
        // Two moving folds refract different spatial scales of the cover.
        float a=sin(4.4f*x.y+1.5f*x.x+0.38f*t+3.0f*p[3].x);
        float b=cos(3.2f*x.x-1.6f*x.y-0.31f*t+2.8f*p[3].z);
        float2 u=x+float2(a,b)*(0.18f+0.04f*bass);
        float curl=sin(4.3f*u.x-3.1f*u.y+0.26f*t+a);
        float swell=cos(3.2f*u.x+4.0f*u.y-0.32f*t+b);
        float2 r=u+0.14f*float2(swell,curl);
        float2 flow=0.56f*r+0.2f*x;
        float3 deep=pigment(flow+0.5f,p);
        float3 veil=deep;
        if (p[5].y>0.5f) {
            veil=pigment(float2(0.48f-0.47f*r.y+0.13f*b,0.52f+0.33f*r.x+0.2f*swell),p);
        }
        float3 paint=mix(deep,veil,0.37f+0.19f*swell);
        float intensity=dot(paint,float3(0.23f,0.65f,0.12f));
        float floorC=min(paint.x,min(paint.y,paint.z));
        paint=paint-floorC*min(0.93f,5.2f*(max(paint.x,max(paint.y,paint.z))-floorC));
        float2 sun=r-p[203].xy;
        float2 moon=u-p[203].zw;
        float mainLight=exp(-dot(sun,sun)*(7.0f-2.5f*bass));
        float second=exp(-dot(moon,moon)*(8.3f-2.2f*energy));
        float contour = 0.73f*curl+0.68f*swell+0.52f*a-0.31f*b+0.23f*(intensity-0.38f);
        float twine=sin(6.7f*u.x+4.0f*swell-5.8f*u.y+0.39f*t+2.6f*intensity);
        float fold=contour+0.22f*twine+0.18f*(deep.x-veil.z);
        float edge=fold-0.18f;
        float ridge=exp(-6.0f*edge*edge);
        float filament=exp(-110.0f*edge*edge);
        float shade=smoothstep(-1.25f,1.35f,fold);
        float3 key=p[0].xyz, fill=p[1].xyz, rim=p[2].xyz;
        float strength=p[202].z;
        float3 color=paint*paint*(0.14f+1.3f*shade)+paint*0.12f;
        color+=key*key*mainLight*(0.49f+0.82f*shade+0.37f*bass);
        color+=fill*fill*second*(1.15f+0.49f*energy);
        float lace=0.0f;
        if (p[5].y>0.5f) {
            float strand=fold-0.24f+0.09f*twine;
            float echo=strand-0.13f-0.07f*curl;
            lace=(exp(-1950.0f*strand*strand)+0.4f*exp(-910.0f*echo*echo))
                 * smoothstep(0.17f,0.98f,swell*0.5f+0.5f);
        }
        float3 glint=mix(rim*rim,paint,0.25f);
        color*=0.13f+0.87f*shade;
        color+=glint*(ridge*0.18f+filament*0.17f+lace*0.16f)*(0.4f+0.56f*energy+0.31f*beat);
        color*=0.88f+0.24f*twine;
        color+=0.012f+0.018f*paint;
        float fall=1.0f-0.81f*smoothstep(0.41f,1.02f,uv.y);
        // Appearance is constant over a whole draw. Skip the unused
        // lighting transform without dropping either pigment or the lace.
        float reader=p[5].z*smoothstep(0.13f,0.32f,uv.y)*(1.0f-smoothstep(0.54f,0.76f,uv.y));
        if (p[5].x>0.5f) {
            float3 day=0.982f-((1.0f-color/(0.36f+max(color.x,max(color.y,color.z))))*(0.08f+0.37f*shade)*fall);
            day-=glint*(0.038f*filament+0.024f*lace);
            return mix(day,float3(0.985f,0.985f,0.985f),0.22f*reader);
        }
        float3 night=color*fall*(0.24f+1.17f*strength);
        // The reflected light under the transport belongs to this cover.
        float bounce=smoothstep(0.58f,1.0f,uv.y)*(0.60f+0.32f*curl);
        night+=mix(fill,key,0.5f+0.47f*a)*(0.035f+0.105f*strength)*bounce;
        float power=dot(night*night,float3(0.2126f,0.7152f,0.0722f));
        float peak=max(night.x,max(night.y,night.z));
        // A smooth shoulder retains tonal separation on white and grey artwork.
        float ratio=max(power/0.173f,peak*peak*1.03f);
        night*=1.0f/sqrt(sqrt(1.0f+ratio*ratio));
        return night*(1.0f-0.27f*reader);
    }
    """
    static let metal = """
    #include <metal_stdlib>
    using namespace metal;
    struct TideVertex { float4 position [[position]]; float2 uv; };
    vertex TideVertex tideVertex(uint id [[vertex_id]]) {
        float2 uv = float2(float((id << 1) & 2), float(id & 2));
        TideVertex v;
        v.uv = uv;
        v.position = float4(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f, 0.0f, 1.0f);
        return v;
    }
    \(field)
    fragment float4 tideFragment(TideVertex v [[stage_in]], constant float4 *p [[buffer(0)]]) {
        float grain = fract(0.37627f * v.position.x + 0.59431f * v.position.y);
        return float4(tideColor(v.uv, p) + (grain - 0.5f) * 0.012f, 1.0f);
    }
    """
}
