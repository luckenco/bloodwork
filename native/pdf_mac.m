#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <PDFKit/PDFKit.h>
#import <Vision/Vision.h>

@interface BwTextBox : NSObject
@property (nonatomic, assign) CGFloat midY;
@property (nonatomic, assign) CGFloat minX;
@property (nonatomic, assign) CGFloat height;
@property (nonatomic, copy) NSString *text;
@end

@implementation BwTextBox
@end

static NSString *ocr_cgimage_rows(CGImageRef cgImg) {
    VNRecognizeTextRequest *req = [[VNRecognizeTextRequest alloc] init];
    req.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
    req.usesLanguageCorrection = NO;
    req.minimumTextHeight = 0.004f;
    req.recognitionLanguages = @[@"de-DE", @"en-US"];

    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:cgImg options:@{}];
    NSError *err = nil;
    if (![handler performRequests:@[req] error:&err] || err != nil) {
        return @"";
    }

    NSArray<VNRecognizedTextObservation *> *results = req.results;
    if (results.count == 0) {
        return @"";
    }

    NSMutableArray<BwTextBox *> *boxes = [NSMutableArray arrayWithCapacity:results.count];
    for (VNRecognizedTextObservation *obs in results) {
        VNRecognizedText *cand = [[obs topCandidates:1] firstObject];
        if (!cand || cand.string.length == 0) continue;
        CGRect bb = obs.boundingBox;
        // Skip vertical margin form numbers / stamps along extreme left & right edges
        if (CGRectGetMinX(bb) > 0.93 || CGRectGetMaxX(bb) < 0.065) continue;
        if (CGRectGetHeight(bb) > CGRectGetWidth(bb) * 1.6 && cand.string.length <= 8) continue;

        BwTextBox *b = [[BwTextBox alloc] init];
        b.midY = CGRectGetMidY(bb);
        b.minX = CGRectGetMinX(bb);
        b.height = CGRectGetHeight(bb);
        b.text = [cand.string stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (b.text.length > 0) {
            [boxes addObject:b];
        }
    }

    if (boxes.count == 0) return @"";

    // Vision normalized coordinates have (0,0) at bottom-left, so sort midY descending (top to bottom)
    [boxes sortUsingComparator:^NSComparisonResult(BwTextBox *a, BwTextBox *b) {
        if (a.midY > b.midY) return NSOrderedAscending;
        if (a.midY < b.midY) return NSOrderedDescending;
        if (a.minX < b.minX) return NSOrderedAscending;
        if (a.minX > b.minX) return NSOrderedDescending;
        return NSOrderedSame;
    }];

    // Group horizontally aligned boxes into table rows
    NSMutableString *pageText = [NSMutableString string];
    NSMutableArray<BwTextBox *> *currentRow = [NSMutableArray array];
    CGFloat rowAnchorY = boxes[0].midY;
    CGFloat rowTol = MAX(0.0065, boxes[0].height * 0.50);

    for (BwTextBox *b in boxes) {
        if (currentRow.count == 0) {
            [currentRow addObject:b];
            rowAnchorY = b.midY;
            rowTol = MAX(0.0065, b.height * 0.50);
        } else if (fabs(b.midY - rowAnchorY) <= rowTol) {
            [currentRow addObject:b];
        } else {
            [currentRow sortUsingComparator:^NSComparisonResult(BwTextBox *x, BwTextBox *y) {
                return (x.minX < y.minX) ? NSOrderedAscending : ((x.minX > y.minX) ? NSOrderedDescending : NSOrderedSame);
            }];
            for (NSUInteger idx = 0; idx < currentRow.count; idx++) {
                if (idx > 0) [pageText appendString:@"\t"];
                [pageText appendString:currentRow[idx].text];
            }
            [pageText appendString:@"\n"];
            [currentRow removeAllObjects];
            [currentRow addObject:b];
            rowAnchorY = b.midY;
            rowTol = MAX(0.0065, b.height * 0.50);
        }
    }

    if (currentRow.count > 0) {
        [currentRow sortUsingComparator:^NSComparisonResult(BwTextBox *x, BwTextBox *y) {
            return (x.minX < y.minX) ? NSOrderedAscending : ((x.minX > y.minX) ? NSOrderedDescending : NSOrderedSame);
        }];
        for (NSUInteger idx = 0; idx < currentRow.count; idx++) {
            if (idx > 0) [pageText appendString:@"\t"];
            [pageText appendString:currentRow[idx].text];
        }
        [pageText appendString:@"\n"];
    }

    return pageText;
}

/// Renders each PDF page at ~250 DPI via PDFKit and runs Apple Vision accurate OCR (`de-DE`, `en-US`)
/// reconstructing horizontal table lines by bounding-box Y/X coordinates.
/// Returns:
///   0 on success (`*out_len <= out_cap`, bytes written to `out_buf`),
///   1 when `out_buf` was too small (`*out_len` holds required byte length),
///  -1 on error.
int32_t bw_mac_pdf_extract(
    const uint8_t *pdf_bytes, size_t pdf_len,
    uint8_t *out_buf, size_t out_cap,
    uint64_t *out_len
) {
    @autoreleasepool {
        if (!pdf_bytes || pdf_len == 0 || !out_len) return -1;
        *out_len = 0;

        NSData *data = [NSData dataWithBytesNoCopy:(void *)pdf_bytes length:pdf_len freeWhenDone:NO];
        PDFDocument *doc = [[PDFDocument alloc] initWithData:data];
        if (!doc || doc.pageCount == 0) return -1;

        NSMutableString *allText = [NSMutableString string];
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        const CGFloat scale = 300.0 / 72.0;

        for (NSUInteger p = 0; p < doc.pageCount; p++) {
            @autoreleasepool {
                PDFPage *page = [doc pageAtIndex:p];
                if (!page) continue;
                CGRect bounds = [page boundsForBox:kPDFDisplayBoxMediaBox];
                if (bounds.size.width <= 1.0 || bounds.size.height <= 1.0) continue;

                size_t widthPx = (size_t)ceil(bounds.size.width * scale);
                size_t heightPx = (size_t)ceil(bounds.size.height * scale);
                if (widthPx > 8000 || heightPx > 8000) continue;

                CGContextRef ctx = CGBitmapContextCreate(
                    NULL, widthPx, heightPx, 8, widthPx * 4, cs,
                    (CGBitmapInfo)kCGImageAlphaPremultipliedLast
                );
                if (!ctx) continue;

                CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 1.0);
                CGContextFillRect(ctx, CGRectMake(0, 0, (CGFloat)widthPx, (CGFloat)heightPx));
                CGContextSaveGState(ctx);
                CGContextScaleCTM(ctx, scale, scale);
                CGContextTranslateCTM(ctx, -bounds.origin.x, -bounds.origin.y);
                [page drawWithBox:kPDFDisplayBoxMediaBox toContext:ctx];
                CGContextRestoreGState(ctx);

                CGImageRef cgImg = CGBitmapContextCreateImage(ctx);
                CGContextRelease(ctx);
                if (!cgImg) continue;

                NSString *rows = ocr_cgimage_rows(cgImg);
                CGImageRelease(cgImg);
                if (rows.length > 0) {
                    [allText appendString:rows];
                    [allText appendString:@"\n"];
                }
            }
        }
        CGColorSpaceRelease(cs);

        NSData *utf8 = [allText dataUsingEncoding:NSUTF8StringEncoding];
        if (!utf8 || utf8.length == 0) return -1;

        *out_len = (uint64_t)utf8.length;
        if (utf8.length > out_cap) {
            return 1;
        }
        if (out_buf && utf8.length > 0) {
            memcpy(out_buf, utf8.bytes, utf8.length);
        }
        return 0;
    }
}
