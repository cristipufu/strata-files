#import "NativeReadersInternal.h"
#import "NativeReadError.h"
#import "NativeBitmap.h"
#import <PDFKit/PDFKit.h>
#import <math.h>

@interface STExtractedDocument ()
@property(nonatomic, copy) NSString *text;
@property(nonatomic, nullable, copy) NSString *title;
@property(nonatomic, copy) NSArray<NSNumber *> *pageStarts;
@property(nonatomic) NSInteger pageCount;
@property(nonatomic) BOOL truncated;
@property(nonatomic, copy) NSArray<NSNumber *> *scannedPageIndexes;
@end
@implementation STExtractedDocument
- (instancetype)init {
    if ((self = [super init])) { _text = @""; _pageStarts = @[]; _scannedPageIndexes = @[]; }
    return self;
}
@end

static NSString *STBoundedText(NSString *text, NSUInteger limit) {
    if (text.length <= limit) return text;
    NSUInteger end = limit ? [text rangeOfComposedCharacterSequenceAtIndex:limit].location : 0;
    return [text substringToIndex:end];
}

static STExtractedDocument *STRichText(NSAttributedString *string, NSDictionary *attributes, NSUInteger limit) {
    if (!string) return nil;
    STExtractedDocument *result = [STExtractedDocument new];
    result.text = STBoundedText(string.string, limit);
    result.truncated = result.text.length < string.length;
    id title = attributes[NSTitleDocumentAttribute];
    if ([title isKindOfClass:NSString.class]) result.title = title;
    return result;
}

static STDecodedImage *STPDFThumbnail(PDFPage *page) {
    NSRect bounds = [page boundsForBox:kPDFDisplayBoxMediaBox];
    if (!isfinite(bounds.origin.x) || !isfinite(bounds.origin.y) || !isfinite(bounds.size.width) || !isfinite(bounds.size.height) || bounds.size.width <= 0 || bounds.size.height <= 0) return nil;
    const CGFloat maximumSide = 2200;
    CGFloat scale = MIN(2, maximumSide / MAX(bounds.size.width, bounds.size.height));
    NSImage *thumbnail = [page thumbnailOfSize:NSMakeSize(bounds.size.width * scale, bounds.size.height * scale) forBox:kPDFDisplayBoxMediaBox];
    CGImageRef image = [thumbnail CGImageForProposedRect:nil context:nil hints:nil];
    if (!image) return nil;
    CGImageRef bitmap = STCopyReadBitmap(image, (size_t)maximumSide);
    if (!bitmap) return nil;
    @try { return [[STDecodedImage alloc] initWithImage:bitmap]; }
    @finally { CGImageRelease(bitmap); }
}

@implementation STDocumentReader
+ (STExtractedDocument *)richData:(NSData *)data type:(NSAttributedStringDocumentType)type
    maxCharacters:(NSUInteger)limit error:(NSError **)error {
    @try {
        NSDictionary *attributes;
        NSAttributedString *string = [[NSAttributedString alloc] initWithData:data options:@{NSDocumentTypeDocumentAttribute: type}
            documentAttributes:&attributes error:error];
        return STRichText(string, attributes, limit);
    } @catch (NSException *exception) {
        if (error) *error = STNativeReadFailure(@"rich text extraction", exception);
        return nil;
    }
}

+ (STExtractedDocument *)richDirectory:(NSURL *)url type:(NSAttributedStringDocumentType)type
    maxCharacters:(NSUInteger)limit error:(NSError **)error {
    @try {
        NSDictionary *attributes;
        NSAttributedString *string = [[NSAttributedString alloc] initWithURL:url options:@{NSDocumentTypeDocumentAttribute: type}
            documentAttributes:&attributes error:error];
        return STRichText(string, attributes, limit);
    } @catch (NSException *exception) {
        if (error) *error = STNativeReadFailure(@"rich text package extraction", exception);
        return nil;
    }
}

@end

@implementation STPDFMarkup
@end

@implementation STPDFReader {
    PDFDocument *_document;
    NSError *_failure;
    NSInteger _pageCount;
    NSString *_title;
}

- (NSError *)failure { return _failure; }

+ (instancetype)openData:(NSData *)data error:(NSError **)error {
    @try {
        PDFDocument *document = [[PDFDocument alloc] initWithData:data];
        if (document) return [self openDocument:document error:error];
        if (error) *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadCorruptFileError userInfo:nil];
    } @catch (NSException *exception) {
        if (error) *error = STNativeReadFailure(@"PDF opening", exception);
    }
    return nil;
}

+ (instancetype)openDocument:(PDFDocument *)document error:(NSError **)error {
    @try {
        NSUInteger count = document.pageCount;
        if (document.isLocked || count > NSIntegerMax) {
            if (error) *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadCorruptFileError userInfo:nil];
            return nil;
        }
        STPDFReader *reader = [self new];
        reader->_document = document;
        reader->_pageCount = (NSInteger)count;
        id title = document.documentAttributes[PDFDocumentTitleAttribute];
        if ([title isKindOfClass:NSString.class]) reader->_title = [title copy];
        return reader;
    } @catch (NSException *exception) {
        if (error) *error = STNativeReadFailure(@"PDF metadata", exception);
        return nil;
    }
}

- (NSInteger)pageCount { return _pageCount; }
- (BOOL)allowsMarkup {
    @try { return _document && !_document.isEncrypted && _document.allowsCommenting; }
    @catch (NSException *exception) {
        [self stopWithError:STNativeReadFailure(@"PDF editing permission", exception)];
        return NO;
    }
}

typedef struct {
    CGRect display;
    CGAffineTransform pageCoordinates;
    int rotation;
} STPDFEditGeometry;

static BOOL STPageGeometry(PDFPage *page, STPDFEditGeometry *geometry) {
    CGPDFPageRef reference = page.pageRef;
    if (!reference) return NO;
    CGRect box = CGPDFPageGetBoxRect(reference, kCGPDFMediaBox);
    int angle = CGPDFPageGetRotationAngle(reference);
    BOOL sideways = (angle % 180) != 0;
    CGRect display = CGRectMake(0, 0, sideways ? box.size.height : box.size.width, sideways ? box.size.width : box.size.height);
    if (!isfinite(box.origin.x) || !isfinite(box.origin.y) || !isfinite(CGRectGetMaxX(box)) ||
        !isfinite(CGRectGetMaxY(box)) || CGRectIsEmpty(display) || angle % 90 ||
        MAX(display.size.width, display.size.height) > 14400) return NO;
    *geometry = (STPDFEditGeometry){display,
        CGAffineTransformInvert(CGPDFPageGetDrawingTransform(reference, kCGPDFMediaBox, display, 0, false)), angle};
    return YES;
}

static BOOL STUnitPoint(CGPoint p) {
    return isfinite(p.x) && isfinite(p.y) && p.x >= 0 && p.x <= 1 && p.y >= 0 && p.y <= 1;
}

static BOOL STRefuseMarkup(NSError **error) {
    if (error) *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileWriteUnknownError userInfo:nil];
    return NO;
}

static CGPoint STDisplayPoint(CGPoint point, STPDFEditGeometry geometry) {
    CGPoint p = CGPointApplyAffineTransform(point, CGAffineTransformInvert(geometry.pageCoordinates));
    return CGPointMake(MAX(0, MIN(1, p.x / geometry.display.size.width)), MAX(0, MIN(1, p.y / geometry.display.size.height)));
}

static CGPoint STPagePoint(CGPoint p, STPDFEditGeometry geometry, NSUInteger turns) {
    for (NSUInteger i = 0; i < turns; i++) p = CGPointMake(1 - p.y, p.x);
    return CGPointApplyAffineTransform(CGPointMake(p.x * geometry.display.size.width, p.y * geometry.display.size.height),
                                       geometry.pageCoordinates);
}

static NSString *const STMarkupVersionKey = @"/StrataMarkupVersion";
static NSString *const STMarkupNamePrefix = @"Strata-1-";

static BOOL STIsStrataMark(PDFAnnotation *annotation) {
    // PDFKit can reassign /NM when saving. Only older copies rely on the page-local name.
    id version = [annotation valueForAnnotationKey:STMarkupVersionKey];
    if (version) return [version isKindOfClass:NSNumber.class] && [version isEqualToNumber:@1];
    NSString *name = [annotation valueForAnnotationKey:PDFAnnotationKeyName];
    if (![name isKindOfClass:NSString.class] || name.length != STMarkupNamePrefix.length + 36 ||
        ![name hasPrefix:STMarkupNamePrefix]) return NO;
    return [[NSUUID alloc] initWithUUIDString:[name substringFromIndex:STMarkupNamePrefix.length]] != nil;
}

static STPDFMarkup *STReadMark(PDFAnnotation *annotation, STPDFEditGeometry geometry) {
    if (!STIsStrataMark(annotation)) return nil;
    STPDFMarkup *mark = [STPDFMarkup new];
    CGRect box = annotation.bounds;
    if (!isfinite(CGRectGetMaxX(box)) || !isfinite(CGRectGetMaxY(box)) || CGRectIsEmpty(box)) return nil;
    CGFloat unit = MIN(geometry.display.size.width, geometry.display.size.height);
    mark.color = annotation.color ?: NSColor.redColor;
    mark.width = MAX(0.0001, MIN(0.1, annotation.border.lineWidth / unit));
    NSMutableArray *points = [NSMutableArray new];
    NSString *type = annotation.type;
    if ([type isEqualToString:@"FreeText"]) {
        NSString *text = annotation.contents;
        if (![text isKindOfClass:NSString.class] || !text.length || text.length > 256 || !annotation.font) return nil;
        mark.kind = @"text";
        mark.text = text;
        mark.fontName = annotation.font.fontName;
        // PDFKit rounds fractional point sizes when parsing the default appearance.
        NSNumber *size = [annotation valueForAnnotationKey:@"/StrataFontSize"];
        CGFloat pointSize = annotation.font.pointSize;
        if ([size isKindOfClass:NSNumber.class] && fabs(size.doubleValue - pointSize) < 1) pointSize = size.doubleValue;
        mark.fontSize = pointSize / unit;
        mark.color = annotation.fontColor ?: NSColor.blackColor;
        NSInteger angle = [[annotation valueForAnnotationKey:@"/Rotate"] integerValue] % 360;
        mark.textTurns = ((geometry.rotation - angle + 720) % 360) / 90;
        CGRect display = CGRectApplyAffineTransform(box, CGAffineTransformInvert(geometry.pageCoordinates));
        CGFloat x = mark.textTurns >= 2 ? CGRectGetMaxX(display) : CGRectGetMinX(display);
        CGFloat y = (mark.textTurns == 1 || mark.textTurns == 2) ? CGRectGetMaxY(display) : CGRectGetMinY(display);
        CGPoint start = CGPointMake(x / geometry.display.size.width, y / geometry.display.size.height);
        [points addObject:[NSValue valueWithPoint:start]];
    } else if ([type isEqualToString:@"Square"] || [type isEqualToString:@"Circle"]) {
        mark.kind = [type isEqualToString:@"Square"] ? @"rectangle" : @"ellipse";
        mark.fill = annotation.interiorColor;
        [points addObject:[NSValue valueWithPoint:STDisplayPoint(box.origin, geometry)]];
        [points addObject:[NSValue valueWithPoint:STDisplayPoint(CGPointMake(CGRectGetMaxX(box), CGRectGetMaxY(box)), geometry)]];
    } else if ([type isEqualToString:@"Ink"] || [type isEqualToString:@"Line"]) {
        BOOL line = [type isEqualToString:@"Line"];
        NSBezierPath *path = line ? nil : annotation.paths.firstObject;
        NSInteger count = line ? 2 : path.elementCount;
        if ((!line && annotation.paths.count != 1) || count < 2 || count > 4096) return nil;
        mark.kind = line ? (annotation.endLineStyle == kPDFLineStyleNone ? @"line" : @"arrow") : @"draw";
        for (NSInteger i = 0; i < count; i++) {
            NSPoint vertices[3];
            if (line) vertices[0] = i ? annotation.endPoint : annotation.startPoint;
            else if ([path elementAtIndex:i associatedPoints:vertices] != (i ? NSBezierPathElementLineTo : NSBezierPathElementMoveTo)) return nil;
            CGPoint p = CGPointMake(vertices[0].x + box.origin.x, vertices[0].y + box.origin.y);
            if (!isfinite(p.x) || !isfinite(p.y)) return nil;
            [points addObject:[NSValue valueWithPoint:STDisplayPoint(p, geometry)]];
        }
    } else return nil;
    mark.points = points;
    return mark;
}

// Remove only marks we can restore. Other applications' annotations stay with the page.
- (NSArray<STPDFMarkup *> *)takeMarkup:(NSUInteger)index error:(NSError **)error {
    @try {
        if (!self.allowsMarkup || index >= _pageCount) { STRefuseMarkup(error); return nil; }
        PDFPage *page = [_document pageAtIndex:index];
        STPDFEditGeometry geometry;
        if (!STPageGeometry(page, &geometry)) { STRefuseMarkup(error); return nil; }
        NSMutableArray *result = [NSMutableArray new];
        NSArray *annotations = page.annotations;
        if (annotations.count > 4096) { STRefuseMarkup(error); return nil; }
        for (PDFAnnotation *annotation in annotations) {
            STPDFMarkup *mark = STReadMark(annotation, geometry);
            if (!mark) continue;
            if (result.count >= 256) { STRefuseMarkup(error); return nil; }
            [page removeAnnotation:annotation];
            [result addObject:mark];
        }
        return result;
    } @catch (NSException *exception) {
        [self stopWithError:STNativeReadFailure(@"PDF annotations", exception)];
        if (error) *error = _failure;
        return nil;
    }
}

static PDFAnnotation *STTextMark(STPDFMarkup *mark, CGPoint origin, CGFloat unit, NSInteger degrees) {
    if (!mark.text.length || mark.text.length > 256 || !(mark.fontSize >= 0.003 && mark.fontSize <= 0.5)) return nil;
    CGFloat size = unit * mark.fontSize;
    NSFont *font = [NSFont fontWithName:mark.fontName size:size] ?: [NSFont systemFontOfSize:size];
    CGFloat width = [mark.text sizeWithAttributes:@{NSFontAttributeName:font}].width;
    CGRect box = CGRectMake(0, 0, width + size * 0.6, size * 1.5);
    CGAffineTransform position = CGAffineTransformRotate(CGAffineTransformMakeTranslation(origin.x, origin.y), degrees * M_PI / 180);
    PDFAnnotation *label = [[PDFAnnotation alloc] initWithBounds:CGRectApplyAffineTransform(box, position)
                                                         forType:PDFAnnotationSubtypeFreeText withProperties:nil];
    label.contents = mark.text;
    label.color = NSColor.clearColor;
    NSColor *rgb = [mark.color colorUsingColorSpace:NSColorSpace.sRGBColorSpace] ?: NSColor.blackColor;
    label.fontColor = rgb;
    label.font = font;
    // A leading slash can make PDFKit write /DA as a PDF name instead of a string.
    NSString *style = [NSString stringWithFormat:@"%.6f %.6f %.6f rg /%@ %.6f Tf",
                       rgb.redComponent, rgb.greenComponent, rgb.blueComponent, font.fontName, size];
    [label setValue:style forAnnotationKey:@"/DA"];
    [label setValue:@(size) forAnnotationKey:@"/StrataFontSize"];
    [label setValue:@(degrees) forAnnotationKey:@"/Rotate"];
    return label;
}

- (BOOL)addMarkup:(STPDFMarkup *)mark page:(NSUInteger)index turns:(NSUInteger)turns error:(NSError **)error {
    if (![self canRead:error]) return NO;
    @try {
        if (!self.allowsMarkup || index >= _pageCount || turns > 3 || mark.points.count < 1 || mark.points.count > 4096)
            return STRefuseMarkup(error);
        PDFPage *page = [_document pageAtIndex:index];
        STPDFEditGeometry geometry;
        if (!STPageGeometry(page, &geometry)) return STRefuseMarkup(error);
        CGFloat unit = MIN(geometry.display.size.width, geometry.display.size.height);
        for (NSValue *point in mark.points) if (!STUnitPoint(point.pointValue)) return STRefuseMarkup(error);
        CGPoint a = STPagePoint(mark.points.firstObject.pointValue, geometry, turns);
        CGPoint b = STPagePoint(mark.points.lastObject.pointValue, geometry, turns);
        PDFAnnotation *item = nil;
        if ([mark.kind isEqualToString:@"text"]) {
            NSInteger angle = (geometry.rotation + (NSInteger)turns * 90 - mark.textTurns * 90 + 720) % 360;
            item = STTextMark(mark, a, unit, angle);
        } else {
            if (mark.points.count < 2 || !(mark.width >= 0.0001 && mark.width <= 0.1)) return STRefuseMarkup(error);
            CGFloat width = mark.width * unit;
            CGRect box = CGRectMake(MIN(a.x,b.x), MIN(a.y,b.y), fabs(a.x-b.x), fabs(a.y-b.y));
            if ([mark.kind isEqualToString:@"draw"]) {
                NSBezierPath *path = [NSBezierPath bezierPath];
                [path moveToPoint:a];
                for (NSUInteger i = 1; i < mark.points.count; i++) {
                    [path lineToPoint:STPagePoint(mark.points[i].pointValue, geometry, turns)];
                }
                box = CGRectInset(path.bounds, -width, -width);
                NSAffineTransform *relative = [NSAffineTransform transform];
                [relative translateXBy:-box.origin.x yBy:-box.origin.y];
                [path transformUsingAffineTransform:relative];
                item = [[PDFAnnotation alloc] initWithBounds:box forType:PDFAnnotationSubtypeInk withProperties:nil];
                [item addBezierPath:path];
            } else if ([mark.kind isEqualToString:@"line"] || [mark.kind isEqualToString:@"arrow"]) {
                box = CGRectInset(box, -width * 5, -width * 5);
                item = [[PDFAnnotation alloc] initWithBounds:box forType:PDFAnnotationSubtypeLine withProperties:nil];
                item.startPoint = CGPointMake(a.x - box.origin.x, a.y - box.origin.y);
                item.endPoint = CGPointMake(b.x - box.origin.x, b.y - box.origin.y);
                item.endLineStyle = [mark.kind isEqualToString:@"arrow"] ? kPDFLineStyleOpenArrow : kPDFLineStyleNone;
            } else if ([mark.kind isEqualToString:@"rectangle"] || [mark.kind isEqualToString:@"ellipse"]) {
                NSString *type = [mark.kind isEqualToString:@"rectangle"] ? PDFAnnotationSubtypeSquare : PDFAnnotationSubtypeCircle;
                item = [[PDFAnnotation alloc] initWithBounds:box forType:type withProperties:nil];
                item.interiorColor = mark.fill;
            }
            item.color = mark.color;
            PDFBorder *border = [PDFBorder new];
            border.lineWidth = width;
            item.border = border;
        }
        NSString *name = [STMarkupNamePrefix stringByAppendingString:NSUUID.UUID.UUIDString];
        if (!item || ![item setValue:name forAnnotationKey:PDFAnnotationKeyName] ||
            ![item setValue:@1 forAnnotationKey:STMarkupVersionKey])
            return STRefuseMarkup(error);
        [page addAnnotation:item];
        return YES;
    } @catch (NSException *exception) {
        [self stopWithError:STNativeReadFailure(@"PDF annotation", exception)];
        if (error) *error = _failure;
        return NO;
    }
}

- (BOOL)rotatePage:(NSUInteger)index turns:(NSUInteger)turns error:(NSError **)error {
    @try {
        if (index >= _pageCount || turns > 3 || !self.allowsMarkup || !_document.allowsDocumentAssembly) return STRefuseMarkup(error);
        PDFPage *page = [_document pageAtIndex:index];
        page.rotation = (page.rotation % 360 + (NSInteger)turns * 90 + 360) % 360;
        return YES;
    } @catch (NSException *exception) {
        [self stopWithError:STNativeReadFailure(@"PDF rotation", exception)];
        if (error) *error = _failure;
        return NO;
    }
}

- (BOOL)pageSize:(CGSize *)size page:(NSUInteger)index error:(NSError **)error {
    @try {
        STPDFEditGeometry geometry;
        if (index >= _pageCount || !self.allowsMarkup || !_document.allowsPrinting ||
            !STPageGeometry([_document pageAtIndex:index], &geometry)) return STRefuseMarkup(error);
        *size = geometry.display.size;
        return YES;
    } @catch (NSException *exception) {
        [self stopWithError:STNativeReadFailure(@"PDF page size", exception)];
        if (error) *error = _failure;
        return NO;
    }
}

- (STDecodedImage *)rasterForPage:(NSUInteger)index error:(NSError **)error {
    CGContextRef context = NULL;
    CGImageRef result = NULL;
    CGColorSpaceRef space = NULL;
    @try {
        CGSize size;
        if (![self pageSize:&size page:index error:error]) return nil;
        double scale = MIN(3, 4096 / MAX(size.width, size.height));
        double w = round(size.width * scale), h = round(size.height * scale);
        if (!(w >= 1 && h >= 1 && w <= 4096 && h <= 4096)) { STRefuseMarkup(error); return nil; }
        space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        if (!space) { STRefuseMarkup(error); return nil; }
        context = CGBitmapContextCreate(NULL, (size_t)w, (size_t)h, 8, 0, space, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
        if (!context) { STRefuseMarkup(error); return nil; }
        CGContextSetRGBFillColor(context, 1, 1, 1, 1);
        CGContextFillRect(context, CGRectMake(0, 0, w, h));
        CGContextScaleCTM(context, w / size.width, h / size.height);
        [[_document pageAtIndex:index] drawWithBox:kPDFDisplayBoxMediaBox toContext:context];
        result = CGBitmapContextCreateImage(context);
        if (!result) { STRefuseMarkup(error); return nil; }
        return [[STDecodedImage alloc] initWithImage:result];
    } @catch (NSException *exception) {
        [self stopWithError:STNativeReadFailure(@"PDF page rendering", exception)];
        if (error) *error = _failure;
        return nil;
    } @finally {
        if (result) CGImageRelease(result);
        if (context) CGContextRelease(context);
        if (space) CGColorSpaceRelease(space);
    }
}

- (NSData *)editedDataWithError:(NSError **)error {
    if (![self canRead:error]) return nil;
    @try {
        NSData *data = self.allowsMarkup ? _document.dataRepresentation : nil;
        if (data.length && data.length <= (128u << 20)) return data;
        if (error) *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileWriteUnknownError userInfo:nil];
    } @catch (NSException *exception) {
        [self stopWithError:STNativeReadFailure(@"PDF export", exception)];
        if (error) *error = _failure;
    }
    return nil;
}

- (void)stopWithError:(NSError *)failure {
    if (_failure) return;
    _failure = failure;
    _document = nil;
}

- (BOOL)canRead:(NSError **)error {
    if (!_failure) return YES;
    if (error) *error = _failure;
    return NO;
}

- (BOOL)cancelled:(BOOL (^)(void))cancelled error:(NSError **)error {
    if (!cancelled()) return NO;
    [self stopWithError:[NSError errorWithDomain:NSCocoaErrorDomain code:NSUserCancelledError userInfo:nil]];
    if (error) *error = _failure;
    return YES;
}

- (STExtractedDocument *)readWithMaxCharacters:(NSUInteger)limit maxPages:(NSUInteger)maxPages
    cancelled:(BOOL (^)(void))cancelled error:(NSError **)error {
    if (![self canRead:error]) return nil;
    @try {
        if ([self cancelled:cancelled error:error]) return nil;
        STExtractedDocument *result = [STExtractedDocument new];
        result.pageCount = _pageCount;
        result.title = _title;
        NSUInteger count = limit ? MIN(maxPages, (NSUInteger)_pageCount) : 0;
        NSMutableString *text = [NSMutableString new];
        NSMutableArray<NSNumber *> *starts = [NSMutableArray new], *scanned = [NSMutableArray new];
        for (NSUInteger index = 0; index < count; index++) {
            if ([self cancelled:cancelled error:error]) return nil;
            @autoreleasepool {
                PDFPage *page = [_document pageAtIndex:index];
                if (!page) continue;
                [starts addObject:@(text.length)];
                NSString *pageText = page.string ?: @"";
                if (![pageText stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length) [scanned addObject:@(index)];
                NSString *bounded = STBoundedText(pageText, limit - text.length);
                [text appendString:bounded];
                if (text.length < limit) [text appendString:STBoundedText(@"\n\n", limit - text.length)];
                if (bounded.length < pageText.length || text.length >= limit) {
                    result.truncated = bounded.length < pageText.length || index + 1 < _pageCount;
                    break;
                }
            }
        }
        if ([self cancelled:cancelled error:error]) return nil;
        result.text = text;
        result.pageStarts = starts;
        result.scannedPageIndexes = scanned;
        result.truncated |= count < _pageCount;
        return result;
    } @catch (NSException *exception) {
        [self stopWithError:STNativeReadFailure(@"PDF text extraction", exception)];
        if (error) *error = _failure;
        return nil;
    }
}

- (STDecodedImage *)imageForPage:(NSUInteger)index error:(NSError **)error {
    if (![self canRead:error]) return nil;
    @try {
        if (index >= _pageCount) {
            [self stopWithError:[NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadCorruptFileError userInfo:nil]];
            if (error) *error = _failure;
            return nil;
        }
        return STPDFThumbnail([_document pageAtIndex:index]);
    } @catch (NSException *exception) {
        [self stopWithError:STNativeReadFailure(@"PDF thumbnail", exception)];
        if (error) *error = _failure;
        return nil;
    }
}
@end
