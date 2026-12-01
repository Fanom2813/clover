// Isolated nanoui shader experiment; does not create or measure a Clover window.
// swiftc -O tools/metal_bench.swift -o /tmp/metal-bench
// /tmp/metal-bench source|library <shader.metal|shader.metallib>
import Foundation
import Metal

let args = CommandLine.arguments
guard args.count == 3, ["source", "library"].contains(args[1]) else {
    fatalError("usage: metal-bench source|library <file>")
}
guard let device = MTLCreateSystemDefaultDevice() else { fatalError("No Metal device") }
let start = DispatchTime.now().uptimeNanoseconds
let library: MTLLibrary
if args[1] == "source" {
    library = try device.makeLibrary(source: String(contentsOfFile: args[2], encoding: .utf8), options: nil)
} else {
    library = try device.makeLibrary(URL: URL(fileURLWithPath: args[2]))
}
let loaded = DispatchTime.now().uptimeNanoseconds
for (name, source) in [("fs", MTLBlendFactor.one), ("fs", .zero), ("fs_glass", .one)] {
    let descriptor = MTLRenderPipelineDescriptor()
    descriptor.vertexFunction = library.makeFunction(name: "vs")
    descriptor.fragmentFunction = library.makeFunction(name: name)
    let attachment = descriptor.colorAttachments[0]!
    attachment.pixelFormat = .bgra8Unorm
    attachment.isBlendingEnabled = true
    attachment.sourceRGBBlendFactor = source
    attachment.sourceAlphaBlendFactor = source
    attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
    attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
    _ = try device.makeRenderPipelineState(descriptor: descriptor)
}
let end = DispatchTime.now().uptimeNanoseconds
print(String(format: "%@ library_ms=%.3f pipelines_ms=%.3f total_ms=%.3f device=%@", args[1], Double(loaded-start)/1e6, Double(end-loaded)/1e6, Double(end-start)/1e6, device.name))
