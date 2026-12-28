#import "NativeReaderFixtures.h"

@interface STReaderTestPage : PDFPage
@property(nonatomic, weak) STReaderTestDocument *owner;
@end
@interface STReaderTestDocument ()
@property(nonatomic) NSUInteger textReads;
@end
@implementation STReaderTestDocument
- (instancetype)init { if ((self = [super init])) _availablePages = 3; return self; }
- (NSUInteger)pageCount { return self.availablePages; }
- (BOOL)isLocked { return NO; }
- (NSDictionary *)documentAttributes { return @{ PDFDocumentTitleAttribute: self.providedTitle ?: @"Fixture" }; }
- (PDFPage *)pageAtIndex:(NSUInteger)index {
    if (index >= self.availablePages) return nil;
    STReaderTestPage *page = [STReaderTestPage new];
    page.owner = self;
    return page;
}
@end
@interface STFailedEditDocument : STReaderTestDocument
@end
@implementation STFailedEditDocument
- (BOOL)isEncrypted { return NO; }
- (BOOL)allowsCommenting { return YES; }
- (PDFPage *)pageAtIndex:(NSUInteger)index { [NSException raise:NSInternalInconsistencyException format:@"Controlled page failure"]; return nil; }
- (NSData *)dataRepresentation { [NSException raise:NSInternalInconsistencyException format:@"Controlled export failure"]; return nil; }
@end

NSError *STTestPDFEditException(BOOL exportData) {
    @try {
        NSError *error = nil;
        STPDFReader *reader = [STPDFReader openDocument:[STFailedEditDocument new] error:&error];
        if (exportData) [reader editedDataWithError:&error];
        else {
            STPDFMarkup *mark = [STPDFMarkup new];
            mark.kind = @"draw";
            mark.points = @[[NSValue valueWithPoint:NSZeroPoint], [NSValue valueWithPoint:NSMakePoint(1,1)]];
            mark.color = NSColor.redColor;
            mark.width = 0.006;
            [reader addMarkup:mark page:0 turns:0 error:&error];
        }
        return reader.failure == error ? error : nil;
    } @catch (NSException *exception) {
        return [NSError errorWithDomain:@"TestNativeExceptionEscaped" code:1 userInfo:nil];
    }
}
@implementation STReaderTestPage
- (NSString *)string {
    self.owner.textReads++;
    if (self.owner.failsText) [NSException raise:NSInternalInconsistencyException format:@"Controlled PDF text failure"];
    return self.owner.scanned ? @"" : @"中文 😀 é page";
}
- (NSRect)boundsForBox:(PDFDisplayBox)box {
    if (self.owner.failsThumbnail) [NSException raise:NSInternalInconsistencyException format:@"Controlled PDF thumbnail failure"];
    return NSMakeRect(0, 0, 100, 100);
}
@end

@interface STReaderFailingData : NSData
@end
@implementation STReaderFailingData
- (NSUInteger)length { [NSException raise:NSInternalInconsistencyException format:@"Controlled rich text read failure"]; return 0; }
- (const void *)bytes { static const char byte = '{'; return &byte; }
@end

@implementation STReaderTestImage
- (CGImageRef)copyThumbnailWithMaximumSide:(NSUInteger)side {
    _reads++;
    [NSException raise:NSInternalInconsistencyException format:@"Controlled image thumbnail failure"];
    return NULL;
}
@end

NSError *STTestRichTextException(void) {
    @try {
        NSError *error;
        [STDocumentReader richData:[STReaderFailingData new] type:NSRTFTextDocumentType maxCharacters:100 error:&error];
        return error;
    } @catch (NSException *exception) {
        // A broken production boundary reports a test failure, without unwinding Swift or terminating the process.
        return [NSError errorWithDomain:@"TestNativeExceptionEscaped" code:1 userInfo:nil];
    }
}

NSError *STTestImageOpenException(void) {
    @try {
        NSError *error;
        [STImageReader openData:[STReaderFailingData new] byteLimit:100 pixelLimit:100 frameLimit:1 error:&error];
        return error;
    } @catch (NSException *exception) {
        return [NSError errorWithDomain:@"TestNativeExceptionEscaped" code:1 userInfo:nil];
    }
}

NSError *STTestImageMetadataException(void) {
    @try {
        NSError *error;
        [STImageReader metadataFromData:[STReaderFailingData new] typeHint:nil error:&error];
        return error;
    } @catch (NSException *exception) {
        return [NSError errorWithDomain:@"TestNativeExceptionEscaped" code:1 userInfo:nil];
    }
}

@interface STReaderFailingXML : NSXMLParser
@end
@implementation STReaderFailingXML
- (BOOL)parse {
    [NSException raise:NSInternalInconsistencyException format:@"Controlled XML parsing failure"];
    return NO;
}
@end

NSError *STTestXMLBoundary(void (NS_NOESCAPE ^operation)(NSXMLParser *parser)) {
    @try {
        operation([[STReaderFailingXML alloc] initWithData:[NSData data]]);
        return nil;
    } @catch (NSException *exception) {
        return [NSError errorWithDomain:@"TestNativeExceptionEscaped" code:1 userInfo:nil];
    }
}

NSError *STTestXMLException(void) {
    @try {
        NSError *error;
        [STXMLReader parse:[[STReaderFailingXML alloc] initWithData:[NSData data]] error:&error];
        return error;
    } @catch (NSException *exception) {
        return [NSError errorWithDomain:@"TestNativeExceptionEscaped" code:1 userInfo:nil];
    }
}
