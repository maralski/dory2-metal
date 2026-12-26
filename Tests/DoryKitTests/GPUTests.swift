// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import Metal
import Testing
@testable import DoryKit

/// The GPU code is compiled only when the model starts. This finds mistakes in it where there is no model.
@Test func compilesTheGPUCode() throws {
    let device = try #require(MTLCreateSystemDefaultDevice()), library = try device.makeLibrary(source: kernelSource, options: nil), names = library.functionNames
    #expect(names.contains("attention"))
    guard device.supportsFamily(.apple7) else { return }                    // GitHub's virtual Macs can compile it, but not run it
    try GPU().compile(Set(names.map { GPU.Program(name: $0) }))
}
