#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <PDFKit/PDFKit.h>
#import <Vision/Vision.h>
#import <math.h>
#import <stdint.h>
#import <string.h>

@interface BwSpatialBlock : NSObject
@property (nonatomic, assign) double x;
@property (nonatomic, assign) double y;
@property (nonatomic, assign) double w;
@property (nonatomic, assign) double h;
@property (nonatomic, assign) double confidence;
@property (nonatomic, copy) NSString *text;
@end

@implementation BwSpatialBlock
@end

static double clamp01(double v) {
    if (!isfinite(v) || v < 0.0) return 0.0;
    if (v > 1.0) return 1.0;
    return v;
}

static double safe_dim(double v) {
    return isfinite(v) ? v : 0.0;
}

static NSArray<NSString *> *parse_ocr_languages(const uint8_t *langs_utf8, size_t langs_len) {
    if (!langs_utf8 || langs_len == 0) {
        return @[@"en-US", @"de-DE"];
    }
    NSString *raw = [[NSString alloc] initWithBytes:langs_utf8 length:langs_len encoding:NSUTF8StringEncoding];
    if (!raw || raw.length == 0) {
        return @[@"en-US", @"de-DE"];
    }
    NSMutableArray<NSString *> *langs = [NSMutableArray array];
    for (NSString *part in [raw componentsSeparatedByString:@","]) {
        NSString *t = [part stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (t.length > 0) {
            [langs addObject:t];
        }
    }
    return (langs.count > 0) ? langs : @[@"en-US", @"de-DE"];
}

static int32_t write_data_to_outbuf(
    NSData *data,
    uint8_t *out_buf,
    size_t out_cap,
    uint64_t *out_len
) {
    if (!out_len) return -1;
    if (!data || data.length == 0) {
        *out_len = 0;
        return -1;
    }
    *out_len = (uint64_t)data.length;
    if (data.length > out_cap) {
        return 1;
    }
    if (!out_buf) {
        return -1;
    }
    memcpy(out_buf, data.bytes, data.length);
    return 0;
}

static void sort_spatial_blocks(NSMutableArray<BwSpatialBlock *> *blocks) {
    [blocks sortUsingComparator:^NSComparisonResult(BwSpatialBlock *a, BwSpatialBlock *b) {
        double aMidY = a.y + a.h * 0.5;
        double bMidY = b.y + b.h * 0.5;
        if (fabs(aMidY - bMidY) > fmax(0.0065, fmax(a.h, b.h) * 0.50)) {
            return (aMidY < bMidY) ? NSOrderedAscending : NSOrderedDescending;
        }
        if (a.x < b.x) return NSOrderedAscending;
        if (a.x > b.x) return NSOrderedDescending;
        return NSOrderedSame;
    }];
}

static NSString *reconstruct_plain_text(NSArray<BwSpatialBlock *> *rawBlocks) {
    if (rawBlocks.count == 0) return @"";

    NSArray<BwSpatialBlock *> *boxes = [rawBlocks sortedArrayUsingComparator:^NSComparisonResult(BwSpatialBlock *a, BwSpatialBlock *b) {
        double aMidY = a.y + a.h * 0.5;
        double bMidY = b.y + b.h * 0.5;
        if (aMidY < bMidY) return NSOrderedAscending;
        if (aMidY > bMidY) return NSOrderedDescending;
        if (a.x < b.x) return NSOrderedAscending;
        if (a.x > b.x) return NSOrderedDescending;
        return NSOrderedSame;
    }];

    NSMutableString *pageText = [NSMutableString string];
    NSMutableArray<BwSpatialBlock *> *currentRow = [NSMutableArray array];
    double rowAnchorY = boxes[0].y + boxes[0].h * 0.5;
    double rowTol = fmax(0.0065, boxes[0].h * 0.50);

    void (^flushRow)(void) = ^{
        if (currentRow.count == 0) return;
        [currentRow sortUsingComparator:^NSComparisonResult(BwSpatialBlock *x, BwSpatialBlock *y) {
            return (x.x < y.x) ? NSOrderedAscending : ((x.x > y.x) ? NSOrderedDescending : NSOrderedSame);
        }];
        for (NSUInteger idx = 0; idx < currentRow.count; idx++) {
            if (idx > 0) [pageText appendString:@"\t"];
            [pageText appendString:currentRow[idx].text];
        }
        [pageText appendString:@"\n"];
        [currentRow removeAllObjects];
    };

    for (BwSpatialBlock *b in boxes) {
        double midY = b.y + b.h * 0.5;
        if (currentRow.count == 0) {
            [currentRow addObject:b];
            rowAnchorY = midY;
            rowTol = fmax(0.0065, b.h * 0.50);
        } else if (fabs(midY - rowAnchorY) <= rowTol) {
            [currentRow addObject:b];
        } else {
            flushRow();
            [currentRow addObject:b];
            rowAnchorY = midY;
            rowTol = fmax(0.0065, b.h * 0.50);
        }
    }

    flushRow();
    return pageText;
}

/// Extracts selectable vector text with 2D bounding boxes from a PDFPage via PDFKit `selectionsByLine`
/// and synchronized per-glyph `PDFSelection` bounds, splitting table cells on newlines, tabs,
/// multi-space runs, or geometric horizontal column gaps (`dx > max(7.5pt, 1.05 * height)`).
static NSArray<BwSpatialBlock *> *extract_pdfkit_page_blocks(PDFPage *page, CGRect bounds) {
    if (bounds.size.width <= 1.0 || bounds.size.height <= 1.0) {
        return @[];
    }
    PDFSelection *fullSel = [page selectionForRect:bounds];
    if (!fullSel) return @[];
    NSArray<PDFSelection *> *lineSels = [fullSel selectionsByLine];
    if (!lineSels || lineSels.count == 0) {
        return @[];
    }

    NSMutableArray<BwSpatialBlock *> *blocks = [NSMutableArray array];

    for (PDFSelection *lineSel in lineSels) {
        NSUInteger nRanges = [lineSel numberOfTextRangesOnPage:page];
        for (NSUInteger r = 0; r < nRanges; r++) {
            NSRange rng = [lineSel rangeAtIndex:r onPage:page];
            if (rng.location == NSNotFound || rng.length == 0) continue;

            NSMutableString *curText = [NSMutableString string];
            __block BOOL hasCur = NO;
            __block CGRect curRect = CGRectZero;
            CGRect prevGlyphRect = CGRectZero;
            CGFloat curMidY = 0.0;
            CGFloat curMaxX = 0.0;
            CGFloat curMaxH = 0.0;
            NSUInteger spaceRun = 0;
            BOOL hardBreak = NO;

            void (^flushCur)(void) = ^{
                if (!hasCur) return;
                NSString *trimmed = [curText stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                if (trimmed.length > 0) {
                    BwSpatialBlock *blk = [[BwSpatialBlock alloc] init];
                    blk.x = clamp01((curRect.origin.x - bounds.origin.x) / bounds.size.width);
                    blk.y = clamp01(1.0 - ((curRect.origin.y + curRect.size.height - bounds.origin.y) / bounds.size.height));
                    blk.w = clamp01(curRect.size.width / bounds.size.width);
                    blk.h = clamp01(curRect.size.height / bounds.size.height);
                    blk.confidence = 1.0;
                    blk.text = trimmed;
                    [blocks addObject:blk];
                }
                [curText setString:@""];
                hasCur = NO;
            };

            for (NSUInteger k = 0; k < rng.length; k++) {
                PDFSelection *chSel = [page selectionForRange:NSMakeRange(rng.location + k, 1)];
                NSString *chStr = [chSel string];
                if (!chStr || chStr.length == 0) {
                    spaceRun += 1;
                    continue;
                }

                BOOL allWs = YES;
                BOOL hasBreakWs = NO;
                for (NSUInteger ci = 0; ci < chStr.length; ci++) {
                    unichar c = [chStr characterAtIndex:ci];
                    if (c == '\n' || c == '\r' || c == '\t') {
                        hasBreakWs = YES;
                    } else if (c != ' ' && c != 0x00A0) {
                        allWs = NO;
                        break;
                    }
                }
                if (allWs) {
                    if (hasBreakWs) {
                        hardBreak = YES;
                    } else {
                        spaceRun += chStr.length;
                        if (spaceRun >= 2) hardBreak = YES;
                    }
                    continue;
                }

                CGRect cb = [chSel boundsForPage:page];
                BOOL validBox = (cb.size.width > 0.0 || cb.size.height > 0.0);
                if (validBox && hasCur && CGRectEqualToRect(cb, prevGlyphRect)) {
                    // PDFKit clamps selectionForRange on trailing synthetic newlines back onto the last glyph.
                    continue;
                }
                if (!validBox) {
                    if (hasCur) {
                        if (spaceRun == 1 && !hardBreak) [curText appendString:@" "];
                        [curText appendString:chStr];
                    }
                    spaceRun = 0;
                    continue;
                }

                CGFloat cMidY = CGRectGetMidY(cb);
                CGFloat cMinX = CGRectGetMinX(cb);
                CGFloat cMaxX = CGRectGetMaxX(cb);
                CGFloat cH = fmax(cb.size.height, 6.0);

                if (hasCur) {
                    CGFloat dy = fabs(cMidY - curMidY);
                    CGFloat dx = cMinX - curMaxX;
                    CGFloat lineTol = fmax(3.0, curMaxH * 0.60);
                    CGFloat colGapTol = fmax(7.5, curMaxH * 1.05);
                    if (hardBreak || dy > lineTol || dx > colGapTol || dx < -curMaxH * 0.5) {
                        flushCur();
                    } else if (spaceRun >= 1 || dx > fmax(2.0, curMaxH * 0.25)) {
                        [curText appendString:@" "];
                    }
                }

                if (!hasCur) {
                    hasCur = YES;
                    curRect = cb;
                    curMidY = cMidY;
                    curMaxX = cMaxX;
                    curMaxH = cH;
                } else {
                    curRect = CGRectUnion(curRect, cb);
                    curMidY = (curMidY + cMidY) * 0.5;
                    if (cMaxX > curMaxX) curMaxX = cMaxX;
                    if (cH > curMaxH) curMaxH = cH;
                }
                [curText appendString:chStr];
                prevGlyphRect = cb;
                spaceRun = 0;
                hardBreak = NO;
            }

            flushCur();
        }
    }

    sort_spatial_blocks(blocks);
    return blocks;
}

/// Runs Apple Vision accurate OCR with configured BCP-47 languages on a rendered page image
/// and retains normalized top-left 2D bounding boxes and recognition confidences.
static NSArray<BwSpatialBlock *> *ocr_cgimage_blocks(
    CGImageRef cgImg,
    NSArray<NSString *> *languages
) {
    VNRecognizeTextRequest *req = [[VNRecognizeTextRequest alloc] init];
    req.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
    req.usesLanguageCorrection = NO;
    req.minimumTextHeight = 0.004f;
    req.recognitionLanguages = languages;

    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:cgImg options:@{}];
    NSError *err = nil;
    if (![handler performRequests:@[req] error:&err] || err != nil) {
        return @[];
    }

    NSArray<VNRecognizedTextObservation *> *results = req.results;
    if (results.count == 0) {
        return @[];
    }

    NSMutableArray<BwSpatialBlock *> *blocks = [NSMutableArray arrayWithCapacity:results.count];
    for (VNRecognizedTextObservation *obs in results) {
        VNRecognizedText *cand = [[obs topCandidates:1] firstObject];
        if (!cand || cand.string.length == 0) continue;
        CGRect bb = obs.boundingBox;
        // Skip vertical margin form numbers / stamps along extreme left & right edges
        if (CGRectGetMinX(bb) > 0.93 || CGRectGetMaxX(bb) < 0.065) continue;
        if (CGRectGetHeight(bb) > CGRectGetWidth(bb) * 1.6 && cand.string.length <= 8) continue;

        NSString *trimmed = [cand.string stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (trimmed.length == 0) continue;

        // Vision normalized coordinates have (0,0) at bottom-left -> convert to top-left (0,0)
        BwSpatialBlock *blk = [[BwSpatialBlock alloc] init];
        blk.x = clamp01((double)CGRectGetMinX(bb));
        blk.y = clamp01(1.0 - (double)CGRectGetMaxY(bb));
        blk.w = clamp01((double)CGRectGetWidth(bb));
        blk.h = clamp01((double)CGRectGetHeight(bb));
        blk.confidence = clamp01((double)cand.confidence);
        blk.text = trimmed;
        [blocks addObject:blk];
    }

    sort_spatial_blocks(blocks);
    return blocks;
}

static NSArray<BwSpatialBlock *> *render_and_ocr_page_blocks(
    PDFPage *page,
    CGRect bounds,
    CGColorSpaceRef cs,
    NSArray<NSString *> *languages
) {
    const CGFloat scale = 300.0 / 72.0;
    size_t widthPx = (size_t)ceil(bounds.size.width * scale);
    size_t heightPx = (size_t)ceil(bounds.size.height * scale);
    if (widthPx == 0 || heightPx == 0 || widthPx > 8000 || heightPx > 8000) {
        return @[];
    }

    CGContextRef ctx = CGBitmapContextCreate(
        NULL, widthPx, heightPx, 8, widthPx * 4, cs,
        (CGBitmapInfo)kCGImageAlphaPremultipliedLast
    );
    if (!ctx) return @[];

    CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 1.0);
    CGContextFillRect(ctx, CGRectMake(0, 0, (CGFloat)widthPx, (CGFloat)heightPx));
    CGContextSaveGState(ctx);
    CGContextScaleCTM(ctx, scale, scale);
    CGContextTranslateCTM(ctx, -bounds.origin.x, -bounds.origin.y);
    [page drawWithBox:kPDFDisplayBoxMediaBox toContext:ctx];
    CGContextRestoreGState(ctx);

    CGImageRef cgImg = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    if (!cgImg) return @[];

    NSArray<BwSpatialBlock *> *ocrBlocks = ocr_cgimage_blocks(cgImg, languages);
    CGImageRelease(cgImg);
    return ocrBlocks;
}

static NSArray<BwSpatialBlock *> *extract_page_blocks(
    PDFPage *page,
    CGRect bounds,
    CGColorSpaceRef cs,
    NSArray<NSString *> *languages,
    BOOL forceOcr,
    BOOL *usedPdfKit,
    BOOL *usedVision
) {
    if (!forceOcr) {
        NSArray<BwSpatialBlock *> *nativeBlocks = extract_pdfkit_page_blocks(page, bounds);
        if (nativeBlocks.count > 0) {
            *usedPdfKit = YES;
            return nativeBlocks;
        }
    }

    NSArray<BwSpatialBlock *> *ocrBlocks = render_and_ocr_page_blocks(page, bounds, cs, languages);
    if (ocrBlocks.count > 0) {
        *usedVision = YES;
    }
    return ocrBlocks;
}

/// Extracts a 2D spatial `DocumentIr` JSON payload from PDF bytes.
/// When `force_ocr == 0`, uses PDFKit `selectionsByLine` + synchronized 1-glyph horizontal-gap
/// column/block extraction per page and falls back per page to 300-DPI Apple Vision OCR
/// (with `langs_utf8`) only when selectable text is absent.
/// When `force_ocr != 0`, runs 300-DPI Apple Vision OCR (with `langs_utf8`) on every page.
/// Returns 0 on success, 1 when `out_buf` is too small (`*out_len` = needed bytes), -1 on error.
int32_t bw_mac_pdf_extract_ir(
    const uint8_t *pdf_bytes, size_t pdf_len,
    const uint8_t *langs_utf8, size_t langs_len,
    int32_t force_ocr,
    uint8_t *out_buf, size_t out_cap,
    uint64_t *out_len
) {
    @autoreleasepool {
        if (!pdf_bytes || pdf_len == 0 || !out_len) return -1;
        *out_len = 0;

        NSData *data = [NSData dataWithBytesNoCopy:(void *)pdf_bytes length:pdf_len freeWhenDone:NO];
        PDFDocument *doc = [[PDFDocument alloc] initWithData:data];
        if (!doc || doc.pageCount == 0) return -1;

        NSArray<NSString *> *languages = parse_ocr_languages(langs_utf8, langs_len);
        NSMutableArray<NSDictionary *> *pagesJson = [NSMutableArray arrayWithCapacity:doc.pageCount];
        NSMutableString *allText = [NSMutableString string];
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        BOOL usedPdfKit = NO;
        BOOL usedVision = NO;
        BOOL forceOcrBool = (force_ocr != 0);

        for (NSUInteger p = 0; p < doc.pageCount; p++) {
            @autoreleasepool {
                PDFPage *page = [doc pageAtIndex:p];
                if (!page) continue;
                CGRect bounds = [page boundsForBox:kPDFDisplayBoxMediaBox];
                if (bounds.size.width <= 1.0 || bounds.size.height <= 1.0) continue;

                NSArray<BwSpatialBlock *> *blocks = extract_page_blocks(
                    page, bounds, cs, languages, forceOcrBool, &usedPdfKit, &usedVision
                );

                NSMutableArray<NSDictionary *> *blocksJson = [NSMutableArray arrayWithCapacity:blocks.count];
                for (BwSpatialBlock *b in blocks) {
                    [blocksJson addObject:@{
                        @"x": @(b.x),
                        @"y": @(b.y),
                        @"w": @(b.w),
                        @"h": @(b.h),
                        @"text": b.text,
                        @"confidence": @(b.confidence),
                    }];
                }

                [pagesJson addObject:@{
                    @"page_num": @(p + 1),
                    @"width": @(safe_dim((double)bounds.size.width)),
                    @"height": @(safe_dim((double)bounds.size.height)),
                    @"blocks": blocksJson,
                }];

                NSString *rows = reconstruct_plain_text(blocks);
                if (rows.length > 0) {
                    [allText appendString:rows];
                    [allText appendString:@"\n"];
                }
            }
        }
        CGColorSpaceRelease(cs);

        if (allText.length == 0) return -1;

        NSString *extractor = @"macos-vision-ocr";
        if (usedPdfKit && usedVision) {
            extractor = @"macos-pdfkit+vision-ocr";
        } else if (usedPdfKit) {
            extractor = @"macos-pdfkit";
        }

        NSDictionary *docDict = @{
            @"source_path": @"",
            @"media_type": @"application/pdf",
            @"extractor": extractor,
            @"plain_text": allText,
            @"pages": pagesJson,
        };

        NSError *jsonErr = nil;
        NSData *utf8 = [NSJSONSerialization dataWithJSONObject:docDict options:0 error:&jsonErr];
        if (!utf8 || utf8.length == 0 || jsonErr != nil) return -1;

        return write_data_to_outbuf(utf8, out_buf, out_cap, out_len);
    }
}
