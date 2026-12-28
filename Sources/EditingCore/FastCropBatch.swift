import Foundation

/// A durable, bounded journal for a single explicit batch of screenshot/photo
/// crops. No media bytes, external file paths or Photos identifiers are in it.
/// A platform adapter owns files named only by the generated UUIDs.
public struct FastCropBatch: Codable, Equatable, Sendable {
    public static let maximumItems = 50
    public static let maximumSourceBytes: Int64 = 512 * 1024 * 1024
    public static let maximumItemBytes: Int64 = 64 * 1024 * 1024

    public enum Phase: String, Codable, Sendable {
        case awaitingSource, staged, cropped, noBorder, failed, saving, saved, saveUnknown
        public var finishedScan: Bool {
            switch self {
            case .awaitingSource, .staged: return false
            default: return true
            }
        }
    }

    public struct Item: Identifiable, Codable, Equatable, Sendable {
        public let id: UUID
        public fileprivate(set) var phase: Phase = .awaitingSource
        public fileprivate(set) var bytes: Int64 = 0
        public fileprivate(set) var sourceWidth: Int?
        public fileprivate(set) var sourceHeight: Int?
        public fileprivate(set) var crop: PixelRect?
    }

    public let id: UUID
    public private(set) var items: [Item]
    public init?(count: Int) {
        guard (1...Self.maximumItems).contains(count) else { return nil }
        id=UUID(); items=(0..<count).map { _ in Item(id:UUID()) }
    }

    public var stagedBytes: Int64 { items.reduce(0) { $0 + $1.bytes } }
    public var scannedCount: Int { items.filter { $0.phase.finishedScan }.count }
    public var readyIDs: [UUID] { items.filter { $0.phase == .cropped }.map(\.id) }
    public var stagedIDs: [UUID] { items.filter { $0.phase == .staged }.map(\.id) }
    public var awaitingIDs: [UUID] { items.filter { $0.phase == .awaitingSource }.map(\.id) }

    public func isValid() -> Bool {
        guard (1...Self.maximumItems).contains(items.count), Set(items.map(\.id)).count == items.count else { return false }
        var total:Int64=0
        for item in items {
            guard item.bytes >= 0,item.bytes <= Self.maximumItemBytes,
                  item.bytes <= Self.maximumSourceBytes-total else { return false }
            total += item.bytes
            switch item.phase {
            case .awaitingSource: guard item.bytes==0,item.crop==nil,item.sourceWidth==nil,item.sourceHeight==nil else { return false }
            case .staged: guard item.bytes>0,item.crop==nil,item.sourceWidth==nil,item.sourceHeight==nil else { return false }
            case .cropped,.saving,.saved,.saveUnknown:
                guard item.bytes>0,let w=item.sourceWidth,let h=item.sourceHeight,let r=item.crop,
                      Self.validCrop(r,width:w,height:h) else { return false }
            case .noBorder,.failed:
                guard item.crop==nil else { return false }
            }
        }
        return true
    }

    private static func validCrop(_ rect:PixelRect,width:Int,height:Int)->Bool {
        guard width>0,height>0,width<=4096,height<=4096,
              rect.x>=0,rect.y>=0,rect.width>0,rect.height>0,
              rect.x<width,rect.y<height,rect.width<=width-rect.x,rect.height<=height-rect.y
        else { return false }
        return rect != PixelRect(x:0,y:0,width:width,height:height)
    }

    public mutating func markStaged(_ id:UUID,bytes:Int64)->Bool {
        guard let i=items.firstIndex(where:{$0.id==id}),items[i].phase == .awaitingSource,
              bytes>0,bytes<=Self.maximumItemBytes,bytes<=Self.maximumSourceBytes-stagedBytes else { return false }
        items[i].bytes=bytes;items[i].phase = .staged;return true
    }

    public mutating func markCropped(_ id:UUID,rect:PixelRect,width:Int,height:Int)->Bool {
        guard let i=items.firstIndex(where:{$0.id==id}),items[i].phase == .staged,
              Self.validCrop(rect,width:width,height:height) else { return false }
        items[i].crop=rect;items[i].sourceWidth=width;items[i].sourceHeight=height
        items[i].phase = .cropped;return true
    }

    public mutating func markNoBorder(_ id:UUID)->Bool {
        guard let i=items.firstIndex(where:{$0.id==id}),items[i].phase == .staged else { return false }
        items[i].phase = .noBorder;return true
    }

    public mutating func markFailed(_ id:UUID)->Bool {
        guard let i=items.firstIndex(where:{$0.id==id}),
              items[i].phase == .awaitingSource || items[i].phase == .staged else { return false }
        items[i].phase = .failed;return true
    }

    public mutating func beginSaving(_ ids:[UUID])->Bool {
        let wanted=Set(ids)
        guard !wanted.isEmpty,wanted.count==ids.count,
              wanted.isSubset(of:Set(readyIDs)) else { return false }
        for i in items.indices where wanted.contains(items[i].id) { items[i].phase = .saving }
        return true
    }
    public mutating func finishSaving(_ ids:[UUID],success:Bool)->Bool {
        let wanted=Set(ids), active=Set(items.filter{$0.phase == .saving}.map(\.id))
        guard !wanted.isEmpty,wanted.count==ids.count,wanted==active else { return false }
        for i in items.indices where wanted.contains(items[i].id) { items[i].phase = success ? .saved : .cropped }
        return true
    }

    /// Photos commits can outlive an app process. Never automatically repeat
    /// an interrupted save (that could duplicate previously committed copies).
    public mutating func recoverInterruptedSave() {
        for i in items.indices where items[i].phase == .saving { items[i].phase = .saveUnknown }
    }

    /// Provider items are not a durable authorization. On relaunch only
    /// already-staged inputs can resume; the other selected items need reselect.
    public mutating func loseUnavailableProviders() {
        for i in items.indices where items[i].phase == .awaitingSource { items[i].phase = .failed }
    }

    private enum CodingKeys:String,CodingKey { case id,items }
    public init(from decoder:Decoder)throws {
        let c=try decoder.container(keyedBy:CodingKeys.self)
        id=try c.decode(UUID.self,forKey:.id)
        var values=try c.nestedUnkeyedContainer(forKey:.items)
        if let n=values.count, !(1...Self.maximumItems).contains(n) {
            throw DecodingError.dataCorrupted(.init(codingPath:decoder.codingPath,debugDescription:"Invalid batch size."))
        }
        var result:[Item]=[]
        while !values.isAtEnd {
            guard result.count<Self.maximumItems else {
                throw DecodingError.dataCorrupted(.init(codingPath:decoder.codingPath,debugDescription:"Too many batch inputs."))
            }
            result.append(try values.decode(Item.self))
        }
        items=result
        guard isValid() else { throw DecodingError.dataCorrupted(.init(codingPath:decoder.codingPath,debugDescription:"Invalid batch journal.")) }
    }
    public func encode(to encoder:Encoder)throws {
        var c=encoder.container(keyedBy:CodingKeys.self)
        try c.encode(id,forKey:.id)
        try c.encode(items,forKey:.items)
    }
}
