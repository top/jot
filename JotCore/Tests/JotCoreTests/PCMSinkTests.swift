// Copyright 2026 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import AVFoundation
import XCTest
@testable import JotCore

/// The live preview is fed raw samples: right length, right bytes, right order.
final class PCMSinkTests: XCTestCase {

    /// 16kHz mono Int16 interleaved — the format the engine converts to and
    /// what the segmenter expects.
    private func makeFormat() -> AVAudioFormat {
        AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    }

    private func makeBuffer(frames: AVAudioFrameCount, fill: Int16 = 0) -> AVAudioPCMBuffer {
        let format = makeFormat()
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        if let channel = buffer.int16ChannelData {
            for index in 0..<Int(frames) { channel[0][index] = fill }
        }
        return buffer
    }

    /// Two bytes per frame, exactly.
    func testByteCountIsExactlyTwoPerFrame() throws {
        for frames in [AVAudioFrameCount(1), 160, 1024, 1664, 2048, 8000] {
            let bytes = try XCTUnwrap(AudioCaptureEngine.pcmBytes(from: makeBuffer(frames: frames)))
            XCTAssertEqual(bytes.count, Int(frames) * 2)
        }
    }

    /// Content must survive the round trip: a silent chunk and a loud chunk are
    /// different bytes. Guards against a version that reports a plausible length
    /// while emitting zeros.
    func testBytesCarryTheSamplesNotJustTheLength() throws {
        let quiet = try XCTUnwrap(AudioCaptureEngine.pcmBytes(from: makeBuffer(frames: 64, fill: 0)))
        let loud = try XCTUnwrap(AudioCaptureEngine.pcmBytes(from: makeBuffer(frames: 64, fill: 12_000)))
        XCTAssertEqual(quiet.count, loud.count)
        XCTAssertNotEqual(quiet, loud, "the sink must carry samples, not just a byte count")
        XCTAssertTrue(quiet.allSatisfy { $0 == 0 })
    }

    /// Little-endian, because that is what the API is promised: 12_000 = 0x2EE0,
    /// so the low byte comes first on every Apple silicon and Intel Mac.
    func testSamplesAreLittleEndian() throws {
        let bytes = try XCTUnwrap(AudioCaptureEngine.pcmBytes(from: makeBuffer(frames: 2, fill: 12_000)))
        XCTAssertEqual([UInt8](bytes), [0xE0, 0x2E, 0xE0, 0x2E])
    }

    /// A format the sink cannot read returns nil rather than empty Data —
    /// empty would read as silence.
    func testNonInt16BufferReturnsNil() throws {
        let float = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: float, frameCapacity: 128)!
        buffer.frameLength = 128
        XCTAssertNil(AudioCaptureEngine.pcmBytes(from: buffer),
                     "a non-Int16 buffer must be nil, never empty Data")
    }
}
