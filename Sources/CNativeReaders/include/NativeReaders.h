#import <AppKit/AppKit.h>
@class PDFDocument;

NS_ASSUME_NONNULL_BEGIN

@interface STXMLReader : NSObject
+ (BOOL)parse:(NSXMLParser *)parser error:(NSError **)error NS_SWIFT_NAME(parse(_:));
@end

@interface STDecodedImage : NSObject
- (instancetype)initWithImage:(CGImageRef)image;
@property(nonatomic, readonly) CGImageRef image;
- (nullable NSData *)encodedAsJPEG:(BOOL)jpeg maximumBytes:(NSUInteger)maximumBytes error:(NSError **)error
    NS_SWIFT_NAME(encoded(jpeg:maximumBytes:));
@end

NS_SWIFT_SENDABLE
@interface STImageMetadata : NSObject
@property(nonatomic, readonly) NSInteger width;
@property(nonatomic, readonly) NSInteger height;
@property(nonatomic, readonly) NSInteger orientation;
@property(nonatomic, readonly) NSInteger frameCount;
@property(nonatomic, readonly, copy) NSString *typeIdentifier;
@property(nonatomic, readonly, nullable, copy) NSString *profileName;
@property(nonatomic, readonly, nullable, copy) NSString *caption;
@property(nonatomic, readonly, nullable, copy) NSArray<NSString *> *keywords;
@property(nonatomic, readonly, nullable, copy) NSString *captureDate;
@property(nonatomic, readonly, nullable, copy) NSString *captureOffset;
@property(nonatomic, readonly, nullable, copy) NSString *cameraModel;
@property(nonatomic, readonly, nullable, copy) NSString *cameraMake;
@property(nonatomic, readonly, nullable, copy) NSString *lensModel;
@property(nonatomic, readonly, nullable, copy) NSNumber *exposureTime;
@property(nonatomic, readonly, nullable, copy) NSNumber *aperture;
@property(nonatomic, readonly, nullable, copy) NSNumber *iso;
@property(nonatomic, readonly, nullable, copy) NSNumber *focalLength;
@property(nonatomic, readonly, nullable, copy) NSNumber *focalLength35mm;
@property(nonatomic, readonly, nullable, copy) NSNumber *latitude;
@property(nonatomic, readonly, nullable, copy) NSNumber *longitude;
@end

@interface STImageReader : NSObject
@property(nonatomic, readonly) STImageMetadata *metadata;
@property(nonatomic, readonly, nullable) NSError *failure;
+ (nullable instancetype)openData:(NSData *)data byteLimit:(NSUInteger)byteLimit pixelLimit:(NSUInteger)pixelLimit
    frameLimit:(NSUInteger)frameLimit error:(NSError **)error NS_SWIFT_NAME(open(_:byteLimit:pixelLimit:frameLimit:));
// ImageIO tells a camera's RAW file from the TIFF it is built on (a Sony ARW, a Nikon NEF) only with its type.
+ (nullable STImageMetadata *)metadataFromData:(NSData *)data typeHint:(nullable NSString *)typeHint error:(NSError **)error
    NS_SWIFT_NAME(metadata(from:typeHint:));
- (nullable STDecodedImage *)thumbnailWithMaximumSide:(NSUInteger)maximumSide error:(NSError **)error
    NS_SWIFT_NAME(thumbnail(maximumSide:));
- (nullable NSData *)rotatedJPEG:(NSUInteger)turns error:(NSError **)error NS_SWIFT_NAME(rotatedJPEG(_:));
- (nullable STDecodedImage *)rotatedPNG:(NSUInteger)turns error:(NSError **)error NS_SWIFT_NAME(rotatedPNG(_:));
- (nullable STDecodedImage *)originalWithError:(NSError **)error NS_SWIFT_NAME(original());
@end

@interface STExtractedDocument : NSObject
@property(nonatomic, readonly, copy) NSString *text;
@property(nonatomic, readonly, nullable, copy) NSString *title;
@property(nonatomic, readonly, copy) NSArray<NSNumber *> *pageStarts;
@property(nonatomic, readonly) NSInteger pageCount;
@property(nonatomic, readonly) BOOL truncated;
@property(nonatomic, readonly, copy) NSArray<NSNumber *> *scannedPageIndexes;
@end

@interface STDocumentReader : NSObject
+ (nullable STExtractedDocument *)richData:(NSData *)data type:(NSAttributedStringDocumentType)type
    maxCharacters:(NSUInteger)maxCharacters error:(NSError **)error
    NS_SWIFT_NAME(richText(_:type:maxCharacters:));
+ (nullable STExtractedDocument *)richDirectory:(NSURL *)url type:(NSAttributedStringDocumentType)type
    maxCharacters:(NSUInteger)maxCharacters error:(NSError **)error
    NS_SWIFT_NAME(richText(_:type:maxCharacters:));
@end

@interface STPDFMarkup : NSObject
@property(nonatomic, copy) NSArray<NSValue *> *points;
@property(nonatomic, copy) NSString *kind;
@property(nonatomic, strong) NSColor *color;
@property(nonatomic, nullable, strong) NSColor *fill;
@property(nonatomic) CGFloat width;
@property(nonatomic, copy) NSString *text;
@property(nonatomic, copy) NSString *fontName;
@property(nonatomic) CGFloat fontSize;
@property(nonatomic) NSInteger textTurns;
@end

@interface STPDFReader : NSObject
@property(nonatomic, readonly) NSInteger pageCount;
@property(nonatomic, readonly) BOOL allowsMarkup;
- (nullable NSArray<STPDFMarkup *> *)takeMarkup:(NSUInteger)page error:(NSError **)error NS_SWIFT_NAME(takeMarkup(_:));
- (BOOL)addMarkup:(STPDFMarkup *)mark page:(NSUInteger)index turns:(NSUInteger)turns error:(NSError **)error NS_SWIFT_NAME(addMarkup(_:page:turns:));
- (BOOL)rotatePage:(NSUInteger)index turns:(NSUInteger)turns error:(NSError **)error NS_SWIFT_NAME(rotatePage(_:turns:));
- (BOOL)pageSize:(CGSize *)size page:(NSUInteger)index error:(NSError **)error NS_SWIFT_NAME(pageSize(_:page:));
- (nullable STDecodedImage *)rasterForPage:(NSUInteger)index error:(NSError **)error NS_SWIFT_NAME(raster(forPage:));
- (nullable NSData *)editedDataWithError:(NSError **)error NS_SWIFT_NAME(editedData());
@property(nonatomic, readonly, nullable) NSError *failure;
+ (nullable instancetype)openData:(NSData *)data error:(NSError **)error NS_SWIFT_NAME(open(_:));
+ (nullable instancetype)openDocument:(PDFDocument *)document error:(NSError **)error NS_SWIFT_NAME(open(_:));
- (nullable STExtractedDocument *)readWithMaxCharacters:(NSUInteger)limit maxPages:(NSUInteger)maxPages
    cancelled:(BOOL (^)(void))cancelled error:(NSError **)error NS_SWIFT_NAME(read(maxCharacters:maxPages:cancelled:));
- (nullable STDecodedImage *)imageForPage:(NSUInteger)index error:(NSError **)error NS_SWIFT_NAME(image(forPage:));
@end

NS_ASSUME_NONNULL_END
