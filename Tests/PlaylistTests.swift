import Foundation

@main
enum PlaylistTests {
    static func main() throws {
        let base = URL(string: "https://example.test/media/master?id=42")!
        let master = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="English, stereo",DEFAULT=YES,URI="../audio"
        #EXT-X-STREAM-INF:BANDWIDTH=460000,RESOLUTION=320x180,AUDIO="a"
        low/index.m3u8?auth=123
        #EXT-X-STREAM-INF:BANDWIDTH=950000,AVERAGE-BANDWIDTH=800000,RESOLUTION=640x360,FRAME-RATE=29.970,CODECS="avc1.42c01e,mp4a.40.2",AUDIO="a"
        high/index.m3u8
        """
        guard case .master(let choices) = try HLSPlaylist.parse(master, base: base) else { fatalError("expected master") }
        precondition(choices.map(\.label) == ["360p", "180p"])
        precondition(choices[0].audioName == "English, stereo")
        precondition(choices[0].dimensions == "640 × 360")
        precondition(choices[0].averageBandwidth == 800000)
        precondition(choices[0].frameRate == 29.970)
        precondition(choices[0].codecs == "avc1.42c01e,mp4a.40.2")
        precondition(choices[0].audio?.absoluteString == "https://example.test/audio")
        precondition(choices[1].video.absoluteString == "https://example.test/media/low/index.m3u8?auth=123")

        let media = """
        #EXTM3U
        #EXT-X-VERSION:7
        #EXT-X-TARGETDURATION:4
        #EXT-X-MEDIA-SEQUENCE:30
        #EXT-X-MAP:URI="chunk.mp4",BYTERANGE="10@0"
        #EXTINF:3.5,
        #EXT-X-BYTERANGE:20@10
        chunk.mp4
        #EXTINF:3.5,
        #EXT-X-BYTERANGE:16
        chunk.mp4
        #EXT-X-ENDLIST
        """
        func parsed(_ text: String) throws -> MediaPlaylist {
            guard case .media(let list) = try HLSPlaylist.parse(text, base: base) else { fatalError("expected media") }
            return list
        }
        let list = try parsed(media)
        try list.validate()
        let local = list.localFiles(prefix: "video")
        precondition(list.duration == 7)
        precondition(local.files.map(\.name) == ["video-init-0.mp4", "video-0.m4s", "video-1.m4s"])
        precondition(local.files.map { $0.resource.range?.start } == [0, 10, 30])
        precondition(local.files.map { $0.resource.range?.end } == [9, 29, 45])
        precondition(!local.text.contains("chunk.mp4") && !local.text.contains("BYTERANGE"))
        let clip = list.preview(upTo: 2)
        precondition(clip.duration == 3.5 && clip.segments.count == 1 && clip.ended)

        do {
            try parsed(media.replacingOccurrences(of: "#EXT-X-ENDLIST", with: "")).validate()
            fatalError("live playlist was accepted")
        } catch HLSError.live {}
        do {
            let key = "#EXT-X-KEY:METHOD=AES-128,URI=\"key\"\n"
            try parsed(media.replacingOccurrences(of: "#EXTINF:3.5,", with: key + "#EXTINF:3.5,")).validate()
            fatalError("encrypted playlist was accepted")
        } catch HLSError.encrypted {}
        do {
            _ = try parsed(media.replacingOccurrences(of: "16\nchunk.mp4", with: "16\nother.mp4"))
            fatalError("implicit range used a different resource")
        } catch HLSError.range {}
        precondition(webURL("file:///secret") == nil)
        precondition(webURL("https://user:password@example.test/") == nil)
        precondition(webURL("https://example.test/index?x=1#fragment")?.absoluteString == "https://example.test/index?x=1")
        print("HLS playlist tests passed")
    }
}
