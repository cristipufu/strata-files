import Foundation
import Testing
@testable import StrataSupport

struct TextEncodingPreviewTests {
    private let chinese = Data([0xD6, 0xD0, 0xCE, 0xC4, 0xB2, 0xE2, 0xCA, 0xD4])

    @Test func readsChineseTextWithoutChangingBytes() throws {
        let tree = try TestTree()
        let url = tree.url("sample.TXT")
        for (suffix, expected) in [(Data(), "中文测试"), (Data([0xE6, 0x67]), "中文测试鎔"),
                                   (Data([0x95, 0x32, 0x82, 0x36]), "中文测试𠀀")] {
            let data = chinese + suffix
            try data.write(to: url)
            let file = try TextFile.read(url)
            #expect(file.text == expected)
            #expect(!file.isTruncated)
            #expect(try Data(contentsOf: url) == data)
        }
    }

    @Test func detectsTraditionalChineseJapaneseAndKorean() throws {
        let tree = try TestTree()
        let url = tree.url("sample.txt")
        // Fixed bytes keep the fixtures independent of the decoder.
        let samples: [(String, [UInt8])] = [
            // big5
            ("繁體中文", [0xC1, 0x63, 0xC5, 0xE9, 0xA4, 0xA4, 0xA4, 0xE5]),
            // cp932
            ("髙橋さんは今日も元気です。", [0xEE, 0xE0, 0x8B, 0xB4, 0x82, 0xB3, 0x82, 0xF1, 0x82, 0xCD, 0x8D, 0xA1,
                0x93, 0xFA, 0x82, 0xE0, 0x8C, 0xB3, 0x8B, 0x43, 0x82, 0xC5, 0x82, 0xB7,
                0x81, 0x42]),
            // shift_jis
            ("こんにちは", [0x82, 0xB1, 0x82, 0xF1, 0x82, 0xC9, 0x82, 0xBF, 0x82, 0xCD]),
            // euc_jp
            ("こんにちは", [0xA4, 0xB3, 0xA4, 0xF3, 0xA4, 0xCB, 0xA4, 0xC1, 0xA4, 0xCF]),
            // iso2022_jp
            ("こんにちは", [0x1B, 0x24, 0x42, 0x24, 0x33, 0x24, 0x73, 0x24, 0x4B, 0x24, 0x41, 0x24,
                0x4F, 0x1B, 0x28, 0x42]),
            // euc_kr
            ("안녕하세요", [0xBE, 0xC8, 0xB3, 0xE7, 0xC7, 0xCF, 0xBC, 0xBC, 0xBF, 0xE4]),
            // cp949
            ("뷁을 포함한 한국어 문서입니다.", [0x94, 0xEE, 0xC0, 0xBB, 0x20, 0xC6, 0xF7, 0xC7, 0xD4, 0xC7, 0xD1, 0x20,
                0xC7, 0xD1, 0xB1, 0xB9, 0xBE, 0xEE, 0x20, 0xB9, 0xAE, 0xBC, 0xAD, 0xC0,
                0xD4, 0xB4, 0xCF, 0xB4, 0xD9, 0x2E]),
        ]
        for (expected, bytes) in samples {
            try Data(bytes).write(to: url)
            #expect(try TextFile.read(url).text == expected)
            #expect(try Data(contentsOf: url) == Data(bytes))
            if !bytes.contains(0x1B) {
                try Data(bytes + bytes).write(to: url)
                let prefix = try TextFile.read(url, limit: bytes.count + 1)
                #expect(prefix.text == expected)
                #expect(prefix.isTruncated)
            }
        }
    }

    @Test func keepsWesternSymbolsWithAndWithoutAnEncodingHint() throws {
        let tree = try TestTree()
        let url = tree.url("price.txt")
        for sentence in ["The price is £10.00", "3½ miles", "Add ½ cup of milk and ½ cup of water."] {
            let data = try #require(sentence.data(using: .windowsCP1252))
            try data.write(to: tree.url("untagged.txt"))
            #expect(try TextFile.read(tree.url("untagged.txt")).text == sentence)
            try sentence.write(to: url, atomically: true, encoding: .windowsCP1252)
            #expect(try TextFile.read(url).text == sentence)
            #expect(try Data(contentsOf: url) == data)
        }

        // These four bytes also spell a valid GBK greeting. Respect the declared code page.
        let western = "ÄãºÃ"
        try western.write(to: url, atomically: true, encoding: .windowsCP1252)
        #expect(try TextFile.read(url).text == western)
    }

    @Test func readsPastASCIIAndTheEndOfTheDetectionSample() throws {
        let tree = try TestTree()
        let url = tree.url("novel.txt")
        let intro = String(repeating: "Title ", count: 2_000)
        let chapter = String(repeating: "中文测试", count: 2_000)
        let bytes = Data((0..<2_000).flatMap { _ in chinese })
        // The sample ends in the middle of a character. The preview still has the whole file.
        let data = Data(intro.utf8) + chinese + Data([0x41]) + bytes
        try data.write(to: url)
        let file = try TextFile.read(url)
        #expect(file.text == intro + "中文测试A" + chapter)
        #expect(!file.isTruncated)
        #expect(try Data(contentsOf: url) == data)
    }

    @Test func readsExtendedCharactersAfterTheDetectionSample() throws {
        let tree = try TestTree()
        let url = tree.url("chapter.txt")
        let samples: [(CFStringEncodings, String, String)] = [
            (.GB_18030_2000, "中文测试", "鎔𠀀"),
            (.dosChineseTrad, "繁體中文", "碁"),
            (.dosJapanese, "こんにちは", "髙"),
            (.dosKorean, "안녕하세요", "뷁"),
        ]
        for (cf, intro, suffix) in samples {
            let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(UInt32(cf.rawValue)))
            let text = String(repeating: intro, count: 1_025) + suffix
            try #require(text.data(using: encoding)).write(to: url)
            #expect(try TextFile.read(url).text == text)
        }
    }

    @Test func cutsJapaneseTextInsideAShiftAndItsClosingEscape() throws {
        let tree = try TestTree()
        let url = tree.url("japanese.txt")
        let bytes = Data([0x1B, 0x24, 0x42, 0x24, 0x33, 0x24, 0x73, 0x24, 0x4B, 0x1B, 0x28, 0x42])
        try bytes.write(to: url)
        for (limit, expected) in [(6, "こ"), (8, "こん"), (10, "こんに"), (11, "こんに")] {
            #expect(try TextFile.read(url, limit: limit).text == expected)
        }
        try (bytes + Data([0x0A]) + bytes).write(to: url)
        #expect(try TextFile.read(url, limit: bytes.count + 3).text == "こんに")
    }

    @Test func doesNotDropACompleteGBKCharacterAsAnInvalidUTF8Prefix() throws {
        let tree = try TestTree()
        let url = tree.url("novel.txt")
        try (Data("abc".utf8) + Data([0xF4, 0x90, 0x41])).write(to: url)
        // F4 90 cannot start a Unicode scalar. A short untagged sample may be ambiguous, but must survive.
        let file = try TextFile.read(url, limit: 5)
        #expect(file.isTruncated)
        #expect(file.text.hasPrefix("abc") && file.text.count > 3)
    }

    @Test func respectsEncodingHintsButNeverOverridesABOM() throws {
        let tree = try TestTree()
        let url = tree.url("tagged.txt")
        func tag(_ value: String) throws {
            let bytes = Array(value.utf8)
            let result = bytes.withUnsafeBytes {
                setxattr(url.path, "com.apple.TextEncoding", $0.baseAddress, $0.count, 0, 0)
            }
            try #require(result == 0)
        }

        try Data([0xBA, 0xDD, 0xC6, 0xC1, 0xCA]).write(to: url)
        try tag("cp932;1056")
        #expect(try TextFile.read(url).text == "ｺﾝﾆﾁﾊ")

        // These GBK bytes are also valid UTF-8. Only an explicit hint should change the interpretation.
        let ambiguous = Data([0xD0, 0xA1, 0xCB, 0xB5])
        try ambiguous.write(to: url, options: .atomic)
        let utf8 = String(decoding: ambiguous, as: UTF8.self)
        #expect(try TextFile.read(url).text == utf8)
        try tag("GB18030;1586")
        #expect(try TextFile.read(url).text == "小说")
        try tag("GB18030;0")
        #expect(try TextFile.read(url).text == utf8)
        try tag(String(repeating: "x", count: 256))
        #expect(try TextFile.read(url).text == utf8)
        for tail in [Data([0xD6, 0xD0]), Data([0x95, 0x32, 0x82, 0x36])] {
            try (ambiguous + tail).write(to: url)
            try tag("GB18030;1586")
            for cut in 1..<tail.count {
                #expect(try TextFile.read(url, limit: ambiguous.count + cut).text == "小说")
            }
        }
        try (Data([0xEF, 0xBB, 0xBF]) + ambiguous).write(to: url)
        try tag("GB18030;1586")
        #expect(try TextFile.read(url).text == utf8)
    }

    @Test func dropsOnlyIncompleteCharactersAtThePreviewLimit() throws {
        let tree = try TestTree()
        let url = tree.url("sample.txt")
        for tail in [Data([0xE6, 0x67]), Data([0x95, 0x32, 0x82, 0x36])] {
            try (chinese + tail).write(to: url)
            for cut in 1..<tail.count {
                let file = try TextFile.read(url, limit: chinese.count + cut)
                #expect(file.text == "中文测试")
                #expect(file.isTruncated)
            }
        }
        try (chinese + Data([13, 10]) + chinese).write(to: url)
        #expect(try TextFile.read(url, limit: 12).text == "中文测试\n")
    }

    @Test func keepsUnicodeWesternAndBinaryHandling() throws {
        let tree = try TestTree()
        let url = tree.url("test.txt")
        let utf8 = Data("中文𠀀".utf8)
        for data in [utf8, Data([0xEF, 0xBB, 0xBF]) + utf8] {
            try data.write(to: url)
            #expect(try TextFile.read(url).text == "中文𠀀")
            #expect(try TextFile.read(url, limit: data.count - 1).text == "中文")
        }
        try Data([0xFF, 0xFE, 0x2D, 0x4E]).write(to: url)
        #expect(try TextFile.read(url).text == "中")
        try Data([0x43, 0x61, 0x66, 0xE9, 0x20, 0x61, 0x75, 0x20, 0x6C, 0x61, 0x69, 0x74]).write(to: url)
        #expect(try TextFile.read(url).text == "Café au lait")
        try Data([0, 0xD6, 0xD0]).write(to: url)
        #expect(throws: TextFile.NotText.self) { try TextFile.read(url) }
        let ansi = "\u{1B}[31mHello\u{1B}[0m"
        try Data(ansi.utf8).write(to: url)
        #expect(try TextFile.read(url).text == ansi)
        let other = tree.url("sample.csv")
        try chinese.write(to: other)
        #expect(try TextFile.read(other).text == String(data: chinese, encoding: .windowsCP1252))
    }
}
