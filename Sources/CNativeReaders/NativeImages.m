#import "NativeReadersInternal.h"
#import "NativeReadError.h"
#import "NativeBitmap.h"
#import <ImageIO/ImageIO.h>

@interface STImageMetadata ()
@property(nonatomic) NSInteger width, height, orientation, frameCount;
@property(nonatomic, copy) NSString *typeIdentifier;
@property(nonatomic, nullable, copy) NSString *profileName, *caption;
@property(nonatomic, nullable, copy) NSArray<NSString *> *keywords;
@property(nonatomic, nullable, copy) NSString *captureDate, *captureOffset, *cameraModel, *cameraMake, *lensModel;
@property(nonatomic, nullable, copy) NSNumber *exposureTime, *aperture, *iso, *focalLength, *focalLength35mm, *latitude, *longitude;
@end
@implementation STImageMetadata
@end

static NSInteger STImageDimension(id value) {
    if (![value isKindOfClass:NSNumber.class]) return 0;
    double number = [value doubleValue];
    return isfinite(number) && number > 0 && number < (double)NSIntegerMax && floor(number) == number ? (NSInteger)number : 0;
}

static NSString *STMetadataString(id value) {
    return [value isKindOfClass:NSString.class] && [value length] <= 1024 ? value : nil;
}

static NSArray<NSString *> *STMetadataKeywords(id value) {
    if ([value isKindOfClass:NSString.class]) {
        NSString *item = STMetadataString(value);
        return item.length ? @[item] : nil;
    }
    if (![value isKindOfClass:NSArray.class]) return nil;
    NSMutableArray<NSString *> *items = [NSMutableArray new];
    for (id element in (NSArray *)value) {
        if (items.count >= 32) break;
        NSString *item = STMetadataString(element);
        if (item.length) [items addObject:item];
    }
    return items.count ? items : nil;
}

static NSNumber *STPositiveMetadataNumber(id value) {
    if (![value isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)value) != CFNumberGetTypeID()) return nil;
    double number = [value doubleValue];
    return isfinite(number) && number > 0 ? value : nil;
}
static const NSUInteger STMaximumImageSide = 4096;

static NSNumber *STGPSCoordinate(id value, id reference, NSString *positive, NSString *negative, double maximum) {
    if (![value isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)value) != CFNumberGetTypeID() ||
        ![reference isKindOfClass:NSString.class]) return nil;
    double number = [value doubleValue];
    if (!isfinite(number) || number < 0 || number > maximum) return nil;
    if ([reference isEqualToString:negative]) return @(-number);
    return [reference isEqualToString:positive] ? @(number) : nil;
}

static STImageMetadata *STReadImageMetadata(CGImageSourceRef source) {
    CFStringRef type = CGImageSourceGetType(source);
    if (!type) return nil;
    NSDictionary *properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
    STImageMetadata *result = [STImageMetadata new];
    result.typeIdentifier = (__bridge NSString *)type;
    result.frameCount = 0;
    result.width = STImageDimension(properties[(__bridge NSString *)kCGImagePropertyPixelWidth]);
    result.height = STImageDimension(properties[(__bridge NSString *)kCGImagePropertyPixelHeight]);
    result.orientation = STImageDimension(properties[(__bridge NSString *)kCGImagePropertyOrientation]);
    result.profileName = STMetadataString(properties[(__bridge NSString *)kCGImagePropertyProfileName]);
    id exif = properties[(__bridge NSString *)kCGImagePropertyExifDictionary];
    id tiff = properties[(__bridge NSString *)kCGImagePropertyTIFFDictionary];
    id iptc = properties[(__bridge NSString *)kCGImagePropertyIPTCDictionary];
    if ([exif isKindOfClass:NSDictionary.class]) {
        result.captureDate = STMetadataString(exif[(__bridge NSString *)kCGImagePropertyExifDateTimeOriginal])
            ?: STMetadataString(exif[(__bridge NSString *)kCGImagePropertyExifDateTimeDigitized]);
        result.captureOffset = STMetadataString(exif[(__bridge NSString *)kCGImagePropertyExifOffsetTimeOriginal]);
        result.lensModel = STMetadataString(exif[(__bridge NSString *)kCGImagePropertyExifLensModel]);
        result.exposureTime = STPositiveMetadataNumber(exif[(__bridge NSString *)kCGImagePropertyExifExposureTime]);
        result.aperture = STPositiveMetadataNumber(exif[(__bridge NSString *)kCGImagePropertyExifFNumber]);
        id ratings = exif[(__bridge NSString *)kCGImagePropertyExifISOSpeedRatings];
        id rating = [ratings isKindOfClass:NSArray.class] ? ([ratings count] ? ratings[0] : nil) : ratings;
        result.iso = STPositiveMetadataNumber(rating);
        result.focalLength = STPositiveMetadataNumber(exif[(__bridge NSString *)kCGImagePropertyExifFocalLength]);
        result.focalLength35mm = STPositiveMetadataNumber(exif[(__bridge NSString *)kCGImagePropertyExifFocalLenIn35mmFilm]);
        result.caption = STMetadataString(exif[(__bridge NSString *)kCGImagePropertyExifUserComment]);
    }
    if ([tiff isKindOfClass:NSDictionary.class]) {
        result.cameraModel = STMetadataString(tiff[(__bridge NSString *)kCGImagePropertyTIFFModel]);
        result.cameraMake = STMetadataString(tiff[(__bridge NSString *)kCGImagePropertyTIFFMake]);
        if (!result.caption) result.caption = STMetadataString(tiff[(__bridge NSString *)kCGImagePropertyTIFFImageDescription]);
    }
    if ([iptc isKindOfClass:NSDictionary.class]) {
        NSString *iptcCaption = STMetadataString(iptc[(__bridge NSString *)kCGImagePropertyIPTCCaptionAbstract])
            ?: STMetadataString(iptc[(__bridge NSString *)kCGImagePropertyIPTCObjectName]);
        if (iptcCaption) result.caption = iptcCaption;
        result.keywords = STMetadataKeywords(iptc[(__bridge NSString *)kCGImagePropertyIPTCKeywords]);
    }
    id gps = properties[(__bridge NSString *)kCGImagePropertyGPSDictionary];
    if ([gps isKindOfClass:NSDictionary.class]) {
        result.latitude = STGPSCoordinate(gps[(__bridge NSString *)kCGImagePropertyGPSLatitude],
            gps[(__bridge NSString *)kCGImagePropertyGPSLatitudeRef], @"N", @"S", 90);
        result.longitude = STGPSCoordinate(gps[(__bridge NSString *)kCGImagePropertyGPSLongitude],
            gps[(__bridge NSString *)kCGImagePropertyGPSLongitudeRef], @"E", @"W", 180);
    }
    return result;
}

@implementation STImageReader {
    CGImageSourceRef _source;
    STImageMetadata *_metadata;
    NSError *_failure;
}
- (STImageMetadata *)metadata { return _metadata; }
- (NSError *)failure { return _failure; }
- (void)dealloc { if (_source) CFRelease(_source); }
- (void)stopWithError:(NSError *)error {
    if (_failure) return;
    _failure = error;
    if (_source) { CFRelease(_source); _source = NULL; }
}

+ (instancetype)openData:(NSData *)data byteLimit:(NSUInteger)bytes pixelLimit:(NSUInteger)pixels
    frameLimit:(NSUInteger)frames error:(NSError **)error {
    CGImageSourceRef source = NULL;
    @try {
        if (data.length > bytes || !pixels || !frames) { if (error) *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadTooLargeError userInfo:nil]; return nil; }
        source = CGImageSourceCreateWithData((__bridge CFDataRef)data, (__bridge CFDictionaryRef)@{(__bridge NSString *)kCGImageSourceShouldCache: @NO});
        if (!source) { if (error) *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadCorruptFileError userInfo:nil]; return nil; }
        STImageMetadata *metadata = STReadImageMetadata(source);
        size_t count = CGImageSourceGetCount(source);
        if (!metadata || !count || count > frames || metadata.width <= 0 || metadata.height <= 0 || (NSUInteger)metadata.width > pixels / (NSUInteger)metadata.height) {
            if (error) *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadCorruptFileError userInfo:nil];
            return nil;
        }
        metadata.frameCount = count <= (size_t)NSIntegerMax ? (NSInteger)count : 0;
        STImageReader *reader = [self new];
        reader->_metadata = metadata; reader->_source = source; source = NULL;
        return reader;
    } @catch (NSException *exception) {
        if (error) *error = STNativeReadFailure(@"image opening", exception);
        return nil;
    } @finally { if (source) CFRelease(source); }
}

+ (STImageMetadata *)metadataFromData:(NSData *)data typeHint:(NSString *)typeHint error:(NSError **)error {
    CGImageSourceRef source = NULL;
    @try {
        NSMutableDictionary *options = [@{(__bridge NSString *)kCGImageSourceShouldCache: @NO} mutableCopy];
        if (typeHint) options[(__bridge NSString *)kCGImageSourceTypeIdentifierHint] = typeHint;
        source = CGImageSourceCreateWithData((__bridge CFDataRef)data, (__bridge CFDictionaryRef)options);
        STImageMetadata *metadata = source ? STReadImageMetadata(source) : nil;
        if (metadata && data.length <= (2u << 20)) {
            size_t count = CGImageSourceGetCount(source);
            metadata.frameCount = count <= (size_t)NSIntegerMax ? (NSInteger)count : 0;
        }
        if (!metadata && error) *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadCorruptFileError userInfo:nil];
        return metadata;
    } @catch (NSException *exception) {
        if (error) *error = STNativeReadFailure(@"image metadata", exception);
        return nil;
    } @finally { if (source) CFRelease(source); }
}

- (CGImageRef)copyThumbnailWithMaximumSide:(NSUInteger)side {
    return CGImageSourceCreateThumbnailAtIndex(_source, 0, (__bridge CFDictionaryRef)@{
            (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
            (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
            (__bridge NSString *)kCGImageSourceShouldCacheImmediately: @YES,
            (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @(side)});
}

- (STDecodedImage *)decodeWithMaximumSide:(NSUInteger)side pixelLimit:(NSUInteger)pixels error:(NSError **)error {
    if (_failure) { if (error) *error = _failure; return nil; }
    @try {
        CGImageRef image = [self copyThumbnailWithMaximumSide:side];
        if (!image) { [self stopWithError:[NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadCorruptFileError userInfo:nil]]; if (error) *error = _failure; return nil; }
        @try {
            size_t width = CGImageGetWidth(image), height = CGImageGetHeight(image);
            if (!height || width > pixels / height) {
                [self stopWithError:[NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadTooLargeError userInfo:nil]];
                if (error) *error = _failure;
                return nil;
            }
            CGImageRef bitmap = STCopyReadBitmap(image, side);
            if (!bitmap) { [self stopWithError:[NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadCorruptFileError userInfo:nil]]; if (error) *error = _failure; return nil; }
            @try { return [[STDecodedImage alloc] initWithImage:bitmap]; }
            @finally { CGImageRelease(bitmap); }
        } @finally { CGImageRelease(image); }
    } @catch (NSException *exception) {
        [self stopWithError:STNativeReadFailure(@"image thumbnail", exception)];
        if (error) *error = _failure;
        return nil;
    }
}

- (STDecodedImage *)thumbnailWithMaximumSide:(NSUInteger)side error:(NSError **)error {
    return [self decodeWithMaximumSide:MIN(STMaximumImageSide, MAX(1, side))
                            pixelLimit:STMaximumImageSide * STMaximumImageSide error:error];
}

static unsigned STRotatedOrientation(NSInteger orientation, NSUInteger turns) {
    static const unsigned clockwise[] = {0, 6, 7, 8, 5, 2, 3, 4, 1};
    unsigned value = orientation >= 1 && orientation <= 8 ? (unsigned)orientation : 1;
    for (NSUInteger i = 0; i < turns % 4; i++) value = clockwise[value];
    return value;
}

- (NSData *)rotatedJPEG:(NSUInteger)turns error:(NSError **)error {
    CGImageDestinationRef writer = NULL;
    @try {
        NSMutableData *data = [NSMutableData new];
        writer = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, CFSTR("public.jpeg"), 1, NULL);
        NSDictionary *options = @{(__bridge NSString *)kCGImageDestinationOrientation: @(STRotatedOrientation(_metadata.orientation, turns))};
        if (writer && CGImageDestinationCopyImageSource(writer, _source, (__bridge CFDictionaryRef)options, NULL)
            && data.length && data.length <= (128u << 20)) return data;
        if (error) *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileWriteUnknownError userInfo:nil];
    } @catch (NSException *exception) {
        if (error) *error = STNativeReadFailure(@"JPEG orientation", exception);
    } @finally { if (writer) CFRelease(writer); }
    return nil;
}

// Permute complete samples before any premultiplication or color conversion, including RGB under transparent pixels.
- (STDecodedImage *)rotatedPNG:(NSUInteger)turns error:(NSError **)error {
    CGImageRef image = NULL, output = NULL;
    CGDataProviderRef provider = NULL;
    CFDataRef source = NULL;
    @try {
        image = CGImageSourceCreateImageAtIndex(_source, 0, NULL);
        if (!image) return nil;
        size_t w = CGImageGetWidth(image), h = CGImageGetHeight(image), row = CGImageGetBytesPerRow(image);
        size_t bits = CGImageGetBitsPerPixel(image), bytes = bits / 8;
        if (!w || !h || w > 32000000 / h || !bytes || bits > 64 || bits % 8 || row < w * bytes || row > (256u << 20) / h) return nil;
        source = CGDataProviderCopyData(CGImageGetDataProvider(image));
        if (!source || (size_t)CFDataGetLength(source) < row * h) return nil;
        const UInt8 *src = CFDataGetBytePtr(source);
        unsigned orientation = STRotatedOrientation(_metadata.orientation, turns);
        size_t width = orientation >= 5 ? h : w, height = orientation >= 5 ? w : h;
        NSMutableData *storage = [NSMutableData dataWithLength:w * h * bytes];
        UInt8 *dst = storage.mutableBytes;
        for (size_t y = 0; y < h; y++) {
            for (size_t x = 0; x < w; x++) {
                size_t u = orientation >= 5 ? y : x, v = orientation >= 5 ? x : y;
                if (orientation == 2 || orientation == 3 || orientation == 6 || orientation == 7) u = width - 1 - u;
                if (orientation == 3 || orientation == 4 || orientation == 7 || orientation == 8) v = height - 1 - v;
                memcpy(dst + (v * width + u) * bytes, src + y * row + x * bytes, bytes);
            }
        }
        provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)storage);
        if (!provider) return nil;
        output = CGImageCreate(width, height, CGImageGetBitsPerComponent(image), bits, width * bytes,
                               CGImageGetColorSpace(image), CGImageGetBitmapInfo(image), provider, NULL, false,
                               CGImageGetRenderingIntent(image));
        return output ? [[STDecodedImage alloc] initWithImage:output] : nil;
    } @catch (NSException *exception) {
        if (error) *error = STNativeReadFailure(@"PNG rotation", exception);
        return nil;
    } @finally {
        if (image) CGImageRelease(image);
        if (source) CFRelease(source);
        if (provider) CGDataProviderRelease(provider);
        if (output) CGImageRelease(output);
    }
}

- (STDecodedImage *)originalWithError:(NSError **)error {
    // The source was dimension-checked at open. Bound both the request and the resulting upright bitmap.
    NSUInteger width = _metadata.width, height = _metadata.height;
    return [self decodeWithMaximumSide:MAX(width, height) pixelLimit:width * height error:error];
}
@end

@implementation STDecodedImage {
    CGImageRef _image;
}
- (instancetype)initWithImage:(CGImageRef)image {
    if ((self = [super init])) _image = CGImageRetain(image);
    return self;
}
- (CGImageRef)image { return _image; }
- (void)dealloc { if (_image) CGImageRelease(_image); }

- (NSData *)encodedAsJPEG:(BOOL)jpeg maximumBytes:(NSUInteger)maximumBytes error:(NSError **)error {
    CGImageDestinationRef writer = NULL;
    @try {
        NSMutableData *data = [NSMutableData new];
        writer = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, jpeg ? CFSTR("public.jpeg") : CFSTR("public.png"), 1, NULL);
        if (!writer) { if (error) *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileWriteUnknownError userInfo:nil]; return nil; }
        CGImageDestinationAddImage(writer, self.image, (__bridge CFDictionaryRef)@{(__bridge NSString *)kCGImageDestinationLossyCompressionQuality: @0.85});
        if (!CGImageDestinationFinalize(writer) || data.length > maximumBytes) {
            if (error) *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadTooLargeError userInfo:nil];
            return nil;
        }
        return data;
    } @catch (NSException *exception) {
        if (error) *error = STNativeReadFailure(@"preview image encoding", exception);
        return nil;
    } @finally { if (writer) CFRelease(writer); }
}
@end
