// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import AVFoundation
import AudioToolbox
import CoreVideo
import EditingCore

/// Own one bounded intermediate and one derived file. The editor commits
/// only after the actual reversed file passes independent track validation.
@MainActor
enum ReverseCopyMedia {
    struct Result { let project:Project;let imported:MediaAsset }
    static func create(project:Project,selectedClipID:UUID) async throws -> Result {
        let plan=try ReverseCopyPlan(project:project,selectedClipID:selectedClipID)
        let fm=FileManager.default
        let folder=fm.temporaryDirectory.appendingPathComponent("Angel-Reverse-"+UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:folder,withIntermediateDirectories:false)
        defer {try? fm.removeItem(at:folder)}
        // Both movies are short, encoded and local; reserve disk headroom
        // before any export rather than keeping raw frames of the full clip.
        let free=try folder.resourceValues(forKeys:[.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        if let free,free<128*1024*1024 {throw ReverseNative.Failure(detail:"Reverse copy needs at least 128 MB of available storage.")}
        // Check the ORIGINAL track before the SDR intermediate can convert
        // HDR/unsupported color metadata and hide an incompatible source.
        let original=try MediaPipeline.mediaURL(for:plan.isolated.assets[0])
        let source=AVURLAsset(url:original)
        let sourceTracks=try await source.loadTracks(withMediaType:.video)
        guard sourceTracks.count==1,let track=sourceTracks.first else {throw ReverseCopyError.unsupportedClip}
        _ = try ReverseNative.sdrColor(try await track.load(.formatDescriptions))
        let prepared=try await MediaPipeline.prepare(plan.isolated,fullResolutionStills:true)
        let item=prepared.makePlayerItem()
        let forward=folder.appendingPathComponent("Forward.mp4")
        let destination=folder.appendingPathComponent("Reverse.mp4")
        try await MediaPipeline.export(prepared,to:forward)
        try Task.checkCancellation()
        // Audio comes from the prepared native composition (not a second
        // AAC decode/re-encode of the forward intermediate).
        let job=ReverseNative.Job(forward:forward,destination:destination,
                                  wave:folder.appendingPathComponent("Reversed.wav"),
                                  source:item.asset,mix:item.audioMix,timePitch:prepared.timePitch,
                                  plan:plan)
        let worker=Task.detached(priority:.userInitiated){try await ReverseNative.render(job)}
        try await withTaskCancellationHandler(operation:{try await worker.value},onCancel:{worker.cancel()})
        withExtendedLifetime(prepared) {}
        try Task.checkCancellation()
        let imported=try await MediaPipeline.importFile(destination)
        do {
            try Task.checkCancellation()
            return Result(project:try plan.completing(with:imported),imported:imported)
        } catch {try? MediaPipeline.discardUncommittedImport(imported);throw error}
    }
}

private enum ReverseNative {
    struct Failure:LocalizedError {
        let detail:String
        var errorDescription:String?{detail}
    }
    struct Job:@unchecked Sendable {
        let forward:URL
        let destination:URL
        let wave:URL
        let source:AVAsset
        let mix:AVAudioMix?
        let timePitch:AVAudioTimePitchAlgorithm?
        let plan:ReverseCopyPlan
    }
    static let videoFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    static let pcm:[String:Any]=[
        AVFormatIDKey:kAudioFormatLinearPCM, AVSampleRateKey:48_000,
        AVNumberOfChannelsKey:2,AVLinearPCMBitDepthKey:16,
        AVLinearPCMIsFloatKey:false,AVLinearPCMIsBigEndianKey:false,AVLinearPCMIsNonInterleaved:false
    ]

    static func tick(_ frame:Int)->CMTime {
        CMTime(value:Int64(frame)*ReverseCopyPlan.frameTicks,timescale:Project.timescale)
    }
    static func frameIndex(_ time:CMTime)throws->Int {
        let sample=CMTimeConvertScale(time,timescale:30,method:.roundHalfAwayFromZero)
        guard sample.isNumeric,let n=Int(exactly:sample.value),
              abs((time-CMTime(value:sample.value,timescale:30)).seconds)<=0.001 else {
            throw Failure(detail:"Reverse needs a complete, aligned 30 fps source render.")
        }
        return n
    }
    static func pcmIndex(_ time:CMTime)throws->Int {
        let sample=CMTimeConvertScale(time,timescale:48_000,method:.roundHalfAwayFromZero)
        guard sample.isNumeric,let n=Int(exactly:sample.value) else {throw ReverseCopyError.invalidPCM}
        return n
    }

    /// The mixed source is already timeline-relative. Gaps are zeros; any
    /// missing *expected* audible interval rejects the operation.
    private static func makeWave(_ job:Job) async throws -> Bool {
        let tracks=try await job.source.loadTracks(withMediaType:.audio)
        guard !tracks.isEmpty else {return false}
        let duration=CMTime(value:job.plan.duration,timescale:Project.timescale)
        let frames=Int(job.plan.duration*80)
        var reversed=try ReverseStereoPCM(frameCount:frames)
        var expected:[Range<Int>]=[]
        for track in tracks {
            guard let native=track as? AVCompositionTrack else {throw ReverseCopyError.invalidPCM}
            for segment in native.segments where !segment.isEmpty {
                let t=segment.timeMapping.target
                let low=max(0,try pcmIndex(t.start)),high=min(frames,try pcmIndex(CMTimeRangeGetEnd(t)))
                if high>low {expected.append(low..<high)}
            }
        }
        guard !expected.isEmpty else {return false}
        let reader=try AVAssetReader(asset:job.source)
        reader.timeRange=CMTimeRange(start:.zero,duration:duration)
        let output=AVAssetReaderAudioMixOutput(audioTracks:tracks,audioSettings:pcm)
        output.audioMix=job.mix
        if let algorithm=job.timePitch {output.audioTimePitchAlgorithm=algorithm}
        output.alwaysCopiesSampleData=false
        guard reader.canAdd(output) else {throw ReverseCopyError.invalidPCM}
        reader.add(output)
        guard reader.startReading() else {throw reader.error ?? ReverseCopyError.invalidPCM}
        defer {if reader.status == .reading {reader.cancelReading()}}
        while let sample=autoreleasepool(invoking:{output.copyNextSampleBuffer()}) {
            try Task.checkCancellation()
            guard let format=CMSampleBufferGetFormatDescription(sample),
                  let formatInfo=CMAudioFormatDescriptionGetStreamBasicDescription(format),
                  let block=CMSampleBufferGetDataBuffer(sample) else {throw ReverseCopyError.invalidPCM}
            let stream=formatInfo.pointee, count=CMSampleBufferGetNumSamples(sample)
            let bytes=CMBlockBufferGetDataLength(block)
            guard stream.mSampleRate==48_000,stream.mFormatID==kAudioFormatLinearPCM,
                  stream.mChannelsPerFrame==2,stream.mBitsPerChannel==16,stream.mBytesPerFrame==4,
                  stream.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0,
                  stream.mFormatFlags & (kAudioFormatFlagIsFloat|kAudioFormatFlagIsBigEndian|kAudioFormatFlagIsNonInterleaved)==0,
                  count>0,count<=ReverseStereoPCM.maximumFrames,bytes==count*4 else {throw ReverseCopyError.invalidPCM}
            var data=Data(count:bytes)
            let copied=data.withUnsafeMutableBytes { raw -> OSStatus in
                guard let address=raw.baseAddress else {return -1}
                return CMBlockBufferCopyDataBytes(block,atOffset:0,dataLength:bytes,destination:address)
            }
            guard copied==noErr else {throw ReverseCopyError.invalidPCM}
            let rawStart=try pcmIndex(CMSampleBufferGetPresentationTimeStamp(sample))
            guard rawStart >= -frames, rawStart <= frames*2 else {throw ReverseCopyError.invalidPCM}
            let start=CMSampleBufferGetOutputPresentationTimeStamp(sample)
            let effectiveDuration=CMSampleBufferGetOutputDuration(sample)
            guard effectiveDuration.isNumeric,effectiveDuration > .zero else {throw ReverseCopyError.invalidPCM}
            let low=max(rawStart,try pcmIndex(start))
            let high=min(rawStart+count,try pcmIndex(start+effectiveDuration))
            guard high>=low else {throw ReverseCopyError.invalidPCM}
            try reversed.insert(data,rawStart:rawStart,validStart:low,validEnd:high)
        }
        guard reader.status == .completed else {throw reader.error ?? ReverseCopyError.incompleteAudio}
        // Tolerate at most a single PCM sample per physical segment edge
        // (CMTime rounding), never an omitted tail, interior gap or lane.
        for range in expected {
            guard reversed.covers(min(range.upperBound,range.lowerBound+1),max(range.lowerBound+1,range.upperBound-1)) else {throw ReverseCopyError.incompleteAudio}
        }
        try reversed.waveData().write(to:job.wave,options:.atomic)
        return true
    }

    /// Decode one bounded, half-open chunk forward. No repeated random
    /// per-frame image requests, no full-clip frame array, no gap substitution.
    private static func chunk(_ range:Range<Int>,source:AVAsset,track:AVAssetTrack,width:Int,height:Int)throws->[CVPixelBuffer] {
        let reader=try AVAssetReader(asset:source)
        reader.timeRange=CMTimeRange(start:tick(range.lowerBound),end:tick(range.upperBound))
        let output=AVAssetReaderTrackOutput(track:track,outputSettings:[kCVPixelBufferPixelFormatTypeKey as String:videoFormat])
        output.alwaysCopiesSampleData=false
        guard reader.canAdd(output) else {throw Failure(detail:"Reverse video decoder unavailable.")}
        reader.add(output)
        guard reader.startReading() else {throw reader.error ?? Failure(detail:"Reverse video reader could not start.")}
        defer {if reader.status == .reading {reader.cancelReading()}}
        var frames:[CVPixelBuffer]=[]
        frames.reserveCapacity(range.count)
        var budget=0
        while let frame = try autoreleasepool(invoking:{ () throws -> (Int,CVPixelBuffer)? in
            guard let sample=output.copyNextSampleBuffer() else {return nil}
            let index=try frameIndex(CMSampleBufferGetPresentationTimeStamp(sample))
            guard let buffer=CMSampleBufferGetImageBuffer(sample) else {throw Failure(detail:"Missing reverse frame.")}
            return (index,buffer)
        }) {
            try Task.checkCancellation()
            if !range.contains(frame.0) {continue} // native preroll is not part of this half-open chunk
            let buffer=frame.1
            guard frame.0==range.lowerBound+frames.count,
                  CVPixelBufferGetWidth(buffer)==width,CVPixelBufferGetHeight(buffer)==height,
                  CVPixelBufferGetPixelFormatType(buffer)==videoFormat,
                  CVPixelBufferGetPlaneCount(buffer)==2 else {throw Failure(detail:"Reverse source has a missing, duplicate or unsupported frame.")}
            for plane in 0..<2 {budget+=CVPixelBufferGetBytesPerRowOfPlane(buffer,plane)*CVPixelBufferGetHeightOfPlane(buffer,plane)}
            guard budget<=32*1024*1024,frames.count<ReverseCopyPlan.chunkFrames else {throw Failure(detail:"Reverse exceeded its video buffer budget.")}
            frames.append(buffer)
        }
        guard reader.status == .completed,frames.count==range.count else {
            throw reader.error ?? Failure(detail:"Reverse source chunk had \(frames.count) of \(range.count) required frames.")
        }
        return frames
    }

    static func sdrColor(_ formats:[CMFormatDescription]) throws -> [String:Any] {
        guard !formats.isEmpty else {throw ReverseCopyError.invalidCopy}
        var color:[String:Any]=[:]
        let colorKeys:[(CFString,String,Set<String>)]=[
            (kCMFormatDescriptionExtension_ColorPrimaries,AVVideoColorPrimariesKey,[AVVideoColorPrimaries_ITU_R_709_2]),
            (kCMFormatDescriptionExtension_TransferFunction,AVVideoTransferFunctionKey,[AVVideoTransferFunction_ITU_R_709_2,AVVideoTransferFunction_IEC_sRGB]),
            (kCMFormatDescriptionExtension_YCbCrMatrix,AVVideoYCbCrMatrixKey,[AVVideoYCbCrMatrix_ITU_R_709_2])
        ]
        for (key,outputKey,allowed) in colorKeys {
            let values=formats.compactMap{CMFormatDescriptionGetExtension($0,extensionKey:key) as? String}
            guard (values.isEmpty || values.count==formats.count),Set(values).count<=1,values.allSatisfy({allowed.contains($0)}) else {
                throw Failure(detail:"Reverse currently accepts a consistent SDR render only.")
            }
            if let value=values.first {color[outputKey]=value}
        }
        // A conventional H.264 source may omit SDR metadata. Treat
        // missing tags as the explicit Rec.709 fallback; do not make that
        // assumption for untagged HEVC or other potentially HDR codecs.
        if color.count<3 {
            guard formats.allSatisfy({CMFormatDescriptionGetMediaSubType($0)==kCMVideoCodecType_H264}) else {
                throw Failure(detail:"Reverse requires explicit SDR color metadata for this codec.")
            }
            if color[AVVideoColorPrimariesKey]==nil {color[AVVideoColorPrimariesKey]=AVVideoColorPrimaries_ITU_R_709_2}
            if color[AVVideoTransferFunctionKey]==nil {color[AVVideoTransferFunctionKey]=AVVideoTransferFunction_ITU_R_709_2}
            if color[AVVideoYCbCrMatrixKey]==nil {color[AVVideoYCbCrMatrixKey]=AVVideoYCbCrMatrix_ITU_R_709_2}
        }
        return color
    }

    private static func verifyAudio(_ asset:AVAsset,track:AVAssetTrack,duration:CMTime)async throws {
        let span=try await track.load(.timeRange)
        let padding=0.024 // one AAC packet at 48 kHz plus timestamp rounding
        guard span.start.isNumeric,span.duration.isNumeric,
              abs(span.start.seconds)<=padding,
              abs((CMTimeRangeGetEnd(span)-duration).seconds)<=padding else {throw ReverseCopyError.incompleteAudio}
        let reader=try AVAssetReader(asset:asset)
        reader.timeRange=CMTimeRange(start:.zero,duration:duration)
        let output=AVAssetReaderTrackOutput(track:track,outputSettings:pcm)
        output.alwaysCopiesSampleData=false
        guard reader.canAdd(output) else {throw ReverseCopyError.invalidPCM}
        reader.add(output)
        guard reader.startReading() else {throw reader.error ?? ReverseCopyError.incompleteAudio}
        defer {if reader.status == .reading {reader.cancelReading()}}
        var end=0.0,seen=false
        while let sample=autoreleasepool(invoking:{output.copyNextSampleBuffer()}) {
            try Task.checkCancellation()
            let start=CMSampleBufferGetOutputPresentationTimeStamp(sample).seconds
            let length=CMSampleBufferGetOutputDuration(sample).seconds
            guard start.isFinite,length.isFinite,length>0,start<=end+padding,
                  start+length>=end-padding else {throw ReverseCopyError.incompleteAudio}
            end=max(end,start+length);seen=true
        }
        guard reader.status == .completed,seen,abs(end-duration.seconds)<=padding else {throw ReverseCopyError.incompleteAudio}
    }

    static func render(_ job:Job) async throws {
        try Task.checkCancellation()
        let source=AVURLAsset(url:job.forward,options:[AVURLAssetPreferPreciseDurationAndTimingKey:true])
        let videoTracks=try await source.loadTracks(withMediaType:.video)
        let width=job.plan.isolated.canvasWidth,height=job.plan.isolated.canvasHeight
        let duration=CMTime(value:job.plan.duration,timescale:Project.timescale)
        guard videoTracks.count==1,let video=videoTracks.first else {throw ReverseCopyError.invalidCopy}
        let size=try await video.load(.naturalSize)
        let transform=try await video.load(.preferredTransform)
        let formats=try await video.load(.formatDescriptions)
        guard size==CGSize(width:width,height:height),transform == .identity,!formats.isEmpty else {
            throw Failure(detail:"Reverse requires an upright, normalized source render.")
        }
        let color=try sdrColor(formats)
        let hasAudio=try await makeWave(job)
        let writer=try AVAssetWriter(outputURL:job.destination,fileType:.mp4)
        writer.movieTimeScale=Project.timescale
        writer.shouldOptimizeForNetworkUse=true
        var settings:[String:Any]=[
            AVVideoCodecKey:AVVideoCodecType.h264,AVVideoWidthKey:width,AVVideoHeightKey:height,
            AVVideoCompressionPropertiesKey:[
                AVVideoAverageBitRateKey:min(24_000_000,max(2_000_000,width*height*7)),
                AVVideoExpectedSourceFrameRateKey:30,AVVideoMaxKeyFrameIntervalKey:60,
                AVVideoAllowFrameReorderingKey:false
            ]
        ]
        if color.count==3 {settings[AVVideoColorPropertiesKey]=color}
        guard writer.canApply(outputSettings:settings,forMediaType:.video) else {throw Failure(detail:"Reverse video encoder unavailable.")}
        let input=AVAssetWriterInput(mediaType:.video,outputSettings:settings)
        input.expectsMediaDataInRealTime=false
        input.mediaTimeScale=Project.timescale
        let adaptor=AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:input,sourcePixelBufferAttributes:[
            kCVPixelBufferPixelFormatTypeKey as String:videoFormat,kCVPixelBufferWidthKey as String:width,kCVPixelBufferHeightKey as String:height
        ])
        guard writer.canAdd(input) else {throw ReverseCopyError.invalidCopy}
        writer.add(input)
        var soundReader:AVAssetReader?,soundOutput:AVAssetReaderTrackOutput?,soundInput:AVAssetWriterInput?
        if hasAudio {
            let asset=AVURLAsset(url:job.wave)
            let audioTracks=try await asset.loadTracks(withMediaType:.audio)
            guard let track=audioTracks.first else {throw ReverseCopyError.invalidPCM}
            let reader=try AVAssetReader(asset:asset)
            let output=AVAssetReaderTrackOutput(track:track,outputSettings:pcm)
            output.alwaysCopiesSampleData=false
            let aac:[String:Any]=[AVFormatIDKey:kAudioFormatMPEG4AAC,AVSampleRateKey:48_000,AVNumberOfChannelsKey:2,AVEncoderBitRateKey:192_000]
            let audio=AVAssetWriterInput(mediaType:.audio,outputSettings:aac)
            audio.expectsMediaDataInRealTime=false
            guard reader.canAdd(output),writer.canApply(outputSettings:aac,forMediaType:.audio),writer.canAdd(audio) else {throw ReverseCopyError.invalidPCM}
            reader.add(output);writer.add(audio)
            guard reader.startReading() else {throw reader.error ?? ReverseCopyError.invalidPCM}
            soundReader=reader;soundOutput=output;soundInput=audio
        }
        var published=false
        defer {
            if let soundReader,soundReader.status == .reading {soundReader.cancelReading()}
            if !published {
                if writer.status == .writing {writer.cancelWriting()}
                try? FileManager.default.removeItem(at:job.destination)
            }
        }
        guard writer.startWriting() else {throw writer.error ?? ReverseCopyError.invalidCopy}
        writer.startSession(atSourceTime:.zero)
        var chunks=job.plan.chunks.makeIterator(),frames:[CVPixelBuffer]=[],emitted=0
        var videoDone=false,audioDone = !hasAudio
        var last=ProcessInfo.processInfo.systemUptime
        while !videoDone || !audioDone {
            try Task.checkCancellation()
            guard writer.status == .writing else {throw writer.error ?? ReverseCopyError.invalidCopy}
            var progress=false
            if !videoDone,input.isReadyForMoreMediaData {
                if frames.isEmpty,let next=chunks.next() {frames=try chunk(next,source:source,track:video,width:width,height:height)}
                if let frame=frames.popLast() {
                    guard adaptor.append(frame,withPresentationTime:tick(emitted)) else {throw writer.error ?? ReverseCopyError.invalidCopy}
                    emitted+=1
                } else {
                    guard emitted==job.plan.frameCount else {throw ReverseCopyError.invalidCopy}
                    input.markAsFinished();videoDone=true
                }
                progress=true
            }
            if !audioDone,let audio=soundInput,let output=soundOutput,audio.isReadyForMoreMediaData {
                if let sample=autoreleasepool(invoking:{output.copyNextSampleBuffer()}) {
                    guard audio.append(sample) else {throw writer.error ?? ReverseCopyError.invalidPCM}
                } else {
                    guard soundReader?.status == .completed else {throw soundReader?.error ?? ReverseCopyError.incompleteAudio}
                    audio.markAsFinished();audioDone=true
                }
                progress=true
            }
            if progress {last=ProcessInfo.processInfo.systemUptime}
            else {
                guard ProcessInfo.processInfo.systemUptime-last<45 else {throw Failure(detail:"Reverse encoding stopped making progress.")}
                try await Task.sleep(for:.milliseconds(5))
            }
        }
        try Task.checkCancellation()
        writer.endSession(atSourceTime:duration)
        await writer.finishWriting()
        try Task.checkCancellation()
        guard writer.status == .completed else {throw writer.error ?? ReverseCopyError.invalidCopy}
        // Re-open encoded output. Count actual compressed samples on the
        // intended 30fps clock; a callback alone cannot prove complete media.
        let result=AVURLAsset(url:job.destination,options:[AVURLAssetPreferPreciseDurationAndTimingKey:true])
        let resultVideo=try await result.loadTracks(withMediaType:.video)
        let resultSound=try await result.loadTracks(withMediaType:.audio)
        let resultDuration=try await result.load(.duration)
        guard resultVideo.count==1,let resultTrack=resultVideo.first,resultSound.count==(hasAudio ? 1:0),
              abs((resultDuration-duration).seconds)<=1.0/30,
              try await resultTrack.load(.naturalSize)==CGSize(width:width,height:height),
              try await resultTrack.load(.preferredTransform) == .identity else {throw ReverseCopyError.invalidCopy}
        let check=try AVAssetReader(asset:result)
        let compressed=AVAssetReaderTrackOutput(track:resultTrack,outputSettings:nil)
        guard check.canAdd(compressed) else {throw ReverseCopyError.invalidCopy}
        check.add(compressed)
        guard check.startReading() else {throw check.error ?? ReverseCopyError.invalidCopy}
        defer {if check.status == .reading {check.cancelReading()}}
        var index=0
        while let sample=autoreleasepool(invoking:{compressed.copyNextSampleBuffer()}) {
            try Task.checkCancellation()
            guard try frameIndex(CMSampleBufferGetPresentationTimeStamp(sample))==index else {throw ReverseCopyError.invalidCopy}
            index+=1
        }
        guard check.status == .completed,index==job.plan.frameCount else {throw ReverseCopyError.invalidCopy}
        if let track=resultSound.first {try await verifyAudio(result,track:track,duration:duration)}
        published=true
    }
}
