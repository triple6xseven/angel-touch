// SPDX-License-Identifier: MIT
#if DEBUG
import Foundation
@preconcurrency import AVFoundation
import CoreVideo

/// Authored local picture-only diagnostic. Selection boundaries supply real
/// missing adjacent observations, rather than a synthetic AVFoundation error.
/// No source bytes or timestamps are invented by the collector under test.
@MainActor
enum DirectorDiscontinuityQualification {
    private struct Failure:LocalizedError {let message:String;var errorDescription:String?{message}}

    static func run() async throws {
        let url=FileManager.default.temporaryDirectory.appendingPathComponent("director-isolation-"+UUID().uuidString+".mov")
        defer{try? FileManager.default.removeItem(at:url)}
        try await writeMovie(url)
        // 4 Hz sampled A,A,B,B: the actual middle jump has quiet witnesses.
        let positive=try await VideoEvidence.directorTrace(url:url,start:0,duration:1)
        guard positive.frames.count==4,positive.samples.count==4,
              positive.discontinuities.count==1,
              positive.discontinuities[0].before==positive.frames[1].time,
              positive.discontinuities[0].after==positive.frames[2].time,
              positive.samples[2].sceneActivity==nil else {throw Failure(message:"Director isolated transition lost its measured bracket")}
        // Both-edge, left-edge and right-edge selections of the same original.
        // The large change is not evidence that an unmeasured neighbor was quiet.
        for (start,duration,expectedFrames,index) in [(0.25,0.5,2,1),(0.5,0.5,2,0),(0.0,0.75,3,2),(0.25,0.75,3,1)] as [(Double,Double,Int,Int)] {
            let trace=try await VideoEvidence.directorTrace(url:url,start:start,duration:duration)
            guard trace.frames.count==expectedFrames,trace.samples.count==expectedFrames,
                  trace.discontinuities.isEmpty,trace.samples[index].sceneActivity==nil else {
                throw Failure(message:"Director published an isolated jump without both measured neighbors at \(start),\(duration)")
            }
        }
        // A,A,B,A: both large differences are continuing activity according
        // to the pre-existing motion heuristic; this is not flash detection.
        let returning=try await VideoEvidence.directorTrace(url:url,start:1,duration:1)
        guard returning.frames.count==4,returning.samples.count==4,returning.discontinuities.isEmpty,
              returning.samples[2].sceneActivity.map({$0>=0.24})==true,
              returning.samples[3].sceneActivity.map({$0>=0.24})==true else {
            throw Failure(message:"Director isolated-jump gate changed measured continuing motion")
        }
    }

    private static func writeMovie(_ url:URL) async throws {
        let width=160,height=90,fps=32
        let writer=try AVAssetWriter(outputURL:url,fileType:.mov)
        let input=AVAssetWriterInput(mediaType:.video,outputSettings:[AVVideoCodecKey:AVVideoCodecType.h264,
            AVVideoWidthKey:width,AVVideoHeightKey:height,AVVideoCompressionPropertiesKey:[AVVideoAverageBitRateKey:1_000_000]])
        input.expectsMediaDataInRealTime=false
        let adaptor=AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:input,sourcePixelBufferAttributes:[
            kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String:width,kCVPixelBufferHeightKey as String:height])
        guard writer.canAdd(input) else{throw Failure(message:"Director isolation writer input")}
        writer.add(input)
        guard writer.startWriting() else{throw writer.error ?? Failure(message:"Director isolation writer start")}
        writer.startSession(atSourceTime:.zero)
        defer{if writer.status == .writing {writer.cancelWriting()}}
        guard let pool=adaptor.pixelBufferPool else{throw Failure(message:"Director isolation pixel pool")}
        let pattern=[false,false,true,true,false,false,true,false]
        for i in 0..<(fps*2) {
            try Task.checkCancellation()
            let clock=ContinuousClock()
            let deadline=clock.now.advanced(by:.seconds(10))
            while !input.isReadyForMoreMediaData {
                try Task.checkCancellation()
                guard writer.status == .writing,clock.now<deadline else{throw writer.error ?? Failure(message:"Director isolation writer timeout")}
                try await Task.sleep(nanoseconds:5_000_000)
            }
            var allocated:CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil,pool,&allocated)==kCVReturnSuccess,let buffer=allocated,
                  CVPixelBufferLockBaseAddress(buffer,[])==kCVReturnSuccess else{throw Failure(message:"Director isolation frame allocation")}
            do {
                defer{CVPixelBufferUnlockBaseAddress(buffer,[])}
                guard let bytes=CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to:UInt8.self) else{throw Failure(message:"Director isolation frame bytes")}
                let stride=CVPixelBufferGetBytesPerRow(buffer)
                for y in 0..<height {for x in 0..<width {
                    let high=((x/4+y/4).isMultiple(of:2)) != pattern[i/8]
                    let gray:UInt8=high ? 200:40
                    let j=y*stride+x*4;bytes[j]=gray;bytes[j+1]=gray;bytes[j+2]=gray;bytes[j+3]=255
                }}
            }
            guard adaptor.append(buffer,withPresentationTime:CMTime(value:Int64(i),timescale:Int32(fps))) else{throw writer.error ?? Failure(message:"Director isolation frame append")}
        }
        writer.endSession(atSourceTime:CMTime(value:2,timescale:1));input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else{throw writer.error ?? Failure(message:"Director isolation writer finish")}
    }
}
#endif
