#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <math.h>
#import <stdint.h>
#import <string.h>

static const double kBwSynthDefaultPageW = 595.28;
static const double kBwSynthDefaultPageH = 841.89;

static const int32_t kBwSynthModeDigital = 0;
static const int32_t kBwSynthModeScan = 1;
static const int32_t kBwSynthModeScanCorruptOcr = 2;

@interface BwSynthBlock : NSObject
@property (nonatomic, assign) double x;
@property (nonatomic, assign) double y;
@property (nonatomic, assign) double w;
@property (nonatomic, assign) double h;
@property (nonatomic, copy) NSString *text;
@end

@implementation BwSynthBlock
@end

static double bw_clamp01(double v) {
    if (!isfinite(v) || v < 0.0) return 0.0;
    if (v > 1.0) return 1.0;
    return v;
}

static double bw_num_or(id obj, double fallback) {
    if ([obj isKindOfClass:[NSNumber class]]) {
        double v = [(NSNumber *)obj doubleValue];
        if (isfinite(v)) return v;
    }
    return fallback;
}

static NSArray<BwSynthBlock *> *parse_page_blocks(id rawBlocksObj) {
    if (![rawBlocksObj isKindOfClass:[NSArray class]]) {
        return @[];
    }
    NSArray *rawBlocks = (NSArray *)rawBlocksObj;
    NSMutableArray<BwSynthBlock *> *out = [NSMutableArray arrayWithCapacity:rawBlocks.count];
    for (id item in rawBlocks) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *d = (NSDictionary *)item;
        id textObj = d[@"text"];
        if (![textObj isKindOfClass:[NSString class]]) continue;
        NSString *trimmed = [(NSString *)textObj stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (trimmed.length == 0) continue;

        BwSynthBlock *blk = [[BwSynthBlock alloc] init];
        blk.x = bw_clamp01(bw_num_or(d[@"x"], 0.075));
        blk.y = bw_clamp01(bw_num_or(d[@"y"], 0.06));
        blk.w = bw_clamp01(bw_num_or(d[@"w"], 0.0));
        blk.h = bw_clamp01(bw_num_or(d[@"h"], 0.0135));
        blk.text = trimmed;
        [out addObject:blk];
    }
    return out;
}

static NSArray<BwSynthBlock *> *sort_blocks_reading_order(NSArray<BwSynthBlock *> *blocks) {
    return [blocks sortedArrayUsingComparator:^NSComparisonResult(BwSynthBlock *a, BwSynthBlock *b) {
        double aMidY = a.y + a.h * 0.5;
        double bMidY = b.y + b.h * 0.5;
        double rowTol = fmax(0.0065, fmax(a.h, b.h) * 0.50);
        if (fabs(aMidY - bMidY) > rowTol) {
            return (aMidY < bMidY) ? NSOrderedAscending : NSOrderedDescending;
        }
        if (a.x < b.x) return NSOrderedAscending;
        if (a.x > b.x) return NSOrderedDescending;
        return NSOrderedSame;
    }];
}

static CTLineRef create_ctline_for_text(NSString *text, CGFloat fontSize, BOOL isRasterScan, CTFontRef *outFont) {
    CTFontRef font = NULL;
    if (isRasterScan) {
        font = CTFontCreateWithName(CFSTR("PTMono-Regular"), fontSize, NULL);
        if (!font) {
            font = CTFontCreateWithName(CFSTR("Verdana"), fontSize, NULL);
        }
    }
    if (!font) {
        font = CTFontCreateWithName(CFSTR("Helvetica"), fontSize, NULL);
    }
    if (!font) {
        font = CTFontCreateWithName(CFSTR("HelveticaNeue"), fontSize, NULL);
    }
    if (!font) {
        font = CTFontCreateWithName(CFSTR("ArialMT"), fontSize, NULL);
    }
    if (!font) {
        font = CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, fontSize, NULL);
    }
    if (!font) {
        if (outFont) *outFont = NULL;
        return NULL;
    }

    NSDictionary *attrs = @{
        (__bridge NSString *)kCTFontAttributeName: (__bridge id)font,
        (__bridge NSString *)kCTForegroundColorFromContextAttributeName: (__bridge id)kCFBooleanTrue,
        (__bridge NSString *)kCTLigatureAttributeName: @(0),
    };
    NSMutableAttributedString *attrStr = [[NSMutableAttributedString alloc] initWithString:text attributes:attrs];
    if (isRasterScan && text.length > 0) {
        // PTMono-Regular has serifed 'I' and curved-tail 'l' (preventing l->1 and I->l Vision OCR misreads),
        // but a single-story 'g' that Vision OCR can confuse with '9' in isolated 'g/dl'; render 'g' with Georgia's double-story glyph.
        CTFontRef gFont = CTFontCreateWithName(CFSTR("Georgia"), fontSize, NULL);
        if (gFont) {
            for (NSUInteger idx = 0; idx < text.length; idx++) {
                if ([text characterAtIndex:idx] == 'g') {
                    [attrStr addAttribute:(__bridge NSString *)kCTFontAttributeName
                                    value:(__bridge id)gFont
                                    range:NSMakeRange(idx, 1)];
                }
            }
            CFRelease(gFont);
        }
    }
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)attrStr);
    if (outFont) {
        *outFont = font;
    } else {
        CFRelease(font);
    }
    return line;
}

static void draw_blocks_to_context(
    CGContextRef ctx,
    NSArray<BwSynthBlock *> *rawBlocks,
    double pageW,
    double pageH,
    BOOL invisible,
    BOOL preserveOrder,
    BOOL isRasterScan
) {
    if (rawBlocks.count == 0) return;
    NSArray<BwSynthBlock *> *blocks = preserveOrder ? rawBlocks : sort_blocks_reading_order(rawBlocks);

    for (NSUInteger i = 0; i < blocks.count; i++) {
        BwSynthBlock *b = blocks[i];
        double xPt = b.x * pageW;
        double hPt = b.h * pageH;
        double yPdf = pageH * (1.0 - (b.y + b.h));
        double bMidY = b.y + b.h * 0.5;

        // Locate nearest neighbor to the right on the same visual row AND nearest row below
        double nextXPt = pageW - 12.0;
        BOOL hasRightNeighbor = NO;
        double minRowStepPt = 28.0;
        for (NSUInteger j = 0; j < blocks.count; j++) {
            if (j == i) continue;
            BwSynthBlock *o = blocks[j];
            double oMidY = o.y + o.h * 0.5;
            double rowTol = fmax(0.0065, fmax(b.h, o.h) * 0.50);
            double dyMid = fabs(oMidY - bMidY);
            if (dyMid <= rowTol && o.x > b.x + 0.002) {
                double oxPt = o.x * pageW;
                if (!hasRightNeighbor || oxPt < nextXPt) {
                    nextXPt = oxPt;
                    hasRightNeighbor = YES;
                }
            } else if (dyMid > rowTol && dyMid * pageH < minRowStepPt) {
                // Only constrain vertical height by rows that actually overlap horizontally near this block
                double bEndX = b.x + fmax(b.w, 0.02);
                double oEndX = o.x + fmax(o.w, 0.02);
                if (o.x < bEndX + 0.008 && oEndX > b.x - 0.008) {
                    minRowStepPt = dyMid * pageH;
                }
            }
        }

        double fontSize = (hPt > 1.0) ? (hPt * 0.86) : 10.0;
        if (isRasterScan) {
            // Keep raster scan text crisp and legible for Vision OCR without colliding dense table columns
            double maxRowFs = fmax(8.0, minRowStepPt * 0.82);
            double scanFloor = fmin(9.0, maxRowFs);
            if (fontSize < scanFloor) fontSize = scanFloor;
            if (fontSize > maxRowFs && maxRowFs >= 8.5) fontSize = maxRowFs;
        }
        if (fontSize < 6.5) fontSize = 6.5;
        if (fontSize > 18.0) fontSize = 18.0;

        double reqGap = isRasterScan ? fmax(8.0, fontSize * 1.15) : fmax(9.5, fontSize * 1.25);
        double hardCapW = hasRightNeighbor ? (nextXPt - xPt - reqGap) : (pageW - xPt - 14.0);
        if (hardCapW < 10.0) {
            hardCapW = fmax(8.0, nextXPt - xPt - 5.0);
        }
        double boxW = (b.w > 0.001) ? (b.w * pageW) : hardCapW;
        // In raster scan mode, size against hardCapW (space to next column) so narrow proportional boxW never crushes tiny tokens!
        double desiredW = isRasterScan ? hardCapW : fmin(boxW, hardCapW);

        CTFontRef font = NULL;
        CTLineRef line = create_ctline_for_text(b.text, (CGFloat)fontSize, isRasterScan, &font);
        if (!line) {
            if (font) CFRelease(font);
            continue;
        }

        CGFloat ascent = 0.0, descent = 0.0, leading = 0.0;
        double lineW = CTLineGetTypographicBounds(line, &ascent, &descent, &leading);
        double scaleX = 1.0;

        if (lineW > desiredW && desiredW > 4.0) {
            double targetFs = fontSize * (desiredW / lineW);
            double minFs = isRasterScan ? 6.5 : ((desiredW < hardCapW && lineW <= hardCapW) ? 6.5 : 5.2);
            if (targetFs < minFs) targetFs = minFs;
            if (targetFs < fontSize - 0.1) {
                CFRelease(line);
                if (font) CFRelease(font);
                font = NULL;
                fontSize = targetFs;
                line = create_ctline_for_text(b.text, (CGFloat)fontSize, isRasterScan, &font);
                if (!line) {
                    if (font) CFRelease(font);
                    continue;
                }
                lineW = CTLineGetTypographicBounds(line, &ascent, &descent, &leading);
            }
            // Recompute required gap at the reduced font size
            reqGap = isRasterScan ? fmax(7.0, fontSize * 0.85) : fmax(9.0, fontSize * 1.20);
            hardCapW = hasRightNeighbor ? fmax(8.0, nextXPt - xPt - reqGap) : (pageW - xPt - 14.0);
            if (lineW > hardCapW && hardCapW > 4.0) {
                scaleX = fmax(isRasterScan ? 0.72 : 0.45, hardCapW / lineW);
            }
        }

        double glyphH = (double)ascent + (double)descent;
        double baselineY = (isRasterScan || hPt > glyphH)
            ? (yPdf + (hPt - glyphH) * 0.5 + (double)descent)
            : (yPdf + (double)descent);
        if (baselineY < 4.0) baselineY = 4.0;
        if (baselineY > pageH - 4.0) baselineY = pageH - 4.0;

        CGContextSaveGState(ctx);
        CGContextSetTextMatrix(ctx, CGAffineTransformIdentity);
        if (invisible) {
            CGContextSetTextDrawingMode(ctx, kCGTextInvisible);
        } else {
            CGContextSetTextDrawingMode(ctx, kCGTextFill);
            if (isRasterScan) {
                CGContextSetGrayFillColor(ctx, 0.0, 1.0);
            } else {
                CGContextSetRGBFillColor(ctx, 0.0, 0.0, 0.0, 1.0);
            }
        }

        if (scaleX < 0.999) {
            CGContextTranslateCTM(ctx, (CGFloat)xPt, (CGFloat)baselineY);
            CGContextScaleCTM(ctx, (CGFloat)scaleX, 1.0);
            CGContextSetTextPosition(ctx, 0.0, 0.0);
        } else {
            CGContextSetTextPosition(ctx, (CGFloat)xPt, (CGFloat)baselineY);
        }
        CTLineDraw(line, ctx);
        CGContextRestoreGState(ctx);

        CFRelease(line);
        if (font) CFRelease(font);
    }
}

/// Applies deterministic OCR-like corruptions (matching broken embedded PDF OCR layers)
/// while leaving the underlying 250-DPI raster image 100% crisp for Apple Vision OCR fallback.
/// Keeps `/` inside corrupted units so parsers still detect the unit column and fail-over cleanly.
static NSString *corrupt_ocr_text(NSString *input) {
    NSMutableString *s = [input mutableCopy];
    NSArray<NSArray<NSString *> *> *subs = @[
        @[@"\u00b5", @"p"],
        @[@"\u03bc", @"p"],
        @[@"Hemoglobin A1c", @"Hernoglobin AIc"],
        @[@"HbA1c", @"HBAIc"],
        @[@"Glucose", @"G1uc0se"],
        @[@"Glukose", @"G1uk0se"],
        @[@"Cholesterol", @"Ch01ester01"],
        @[@"Cholesterin", @"Ch01ester1n"],
        @[@"Creatinine", @"Creat1n1ne"],
        @[@"Kreatinin", @"Kreat1n1n"],
        @[@"Ferritin", @"Ferr1t1n"],
        @[@"Insulin", @"Insu1in"],
        @[@"Triglycerides", @"Tr1g1ycer1des"],
        @[@"Apolipoprotein", @"Ap01ip0pr0tein"],
        @[@"Testosteron", @"Test0ster0n"],
        @[@"Albumin", @"A1burnin"],
        @[@"SHBG", @"5HBG"],
        @[@"Estradiol", @"Estrad101"],
        @[@"Östradiol", @"0strad101"],
        @[@"Prolaktin", @"Pr01aktin"],
        @[@"Cortisol", @"C0rt1s01"],
        @[@"nmol/L", @"nrno1/L"],
        @[@"nmol/l", @"nrno1/1"],
        @[@"pmol/L", @"prno1/L"],
        @[@"pmol/l", @"prno1/1"],
        @[@"mmol/L", @"rnrno1/L"],
        @[@"mmol/l", @"rnrno1/1"],
        @[@"uIU/mL", @"pIU/rn1"],
        @[@"uIU/ml", @"pIU/rn1"],
        @[@"mU/L", @"rnU/!"],
        @[@"mU/l", @"rnU/!"],
        @[@"IU/L", @"1U/!"],
        @[@"IU/l", @"1U/!"],
        @[@"iU/L", @"iU/!"],
        @[@"iU/l", @"iU/!"],
        @[@"IE/L", @"1E/!"],
        @[@"IE/l", @"1E/!"],
        @[@"mg/dL", @"rng/d1"],
        @[@"mg/dl", @"rng/d1"],
        @[@"mg/L", @"rng/!"],
        @[@"mg/l", @"rng/!"],
        @[@"ng/mL", @"ng/rn1"],
        @[@"ng/ml", @"ng/rn1"],
        @[@"ng/dL", @"ng/d!"],
        @[@"ng/dl", @"ng/d!"],
        @[@"ng/L", @"ng/!"],
        @[@"ng/l", @"ng/!"],
        @[@"pg/mL", @"pg/rn1"],
        @[@"pg/ml", @"pg/rn1"],
        @[@"10^3/uL", @"x103/g1"],
        @[@"10^3/ul", @"x103/g1"],
        @[@"g/dL", @"g/d!"],
        @[@"g/dl", @"g/d!"],
        @[@"U/L", @"U/!"],
        @[@"U/l", @"U/!"],
        @[@"\u25b2", @"A"],
        @[@"\u25bc", @"V"],
        @[@"\u2265", @">="],
    ];
    for (NSArray<NSString *> *pair in subs) {
        [s replaceOccurrencesOfString:pair[0]
                           withString:pair[1]
                              options:0
                                range:NSMakeRange(0, s.length)];
    }
    return s;
}

static NSArray<BwSynthBlock *> *make_corrupted_ocr_blocks(NSArray<BwSynthBlock *> *cleanBlocks) {
    NSArray<BwSynthBlock *> *sorted = sort_blocks_reading_order(cleanBlocks);
    NSMutableArray<BwSynthBlock *> *corrupt = [NSMutableArray arrayWithCapacity:sorted.count];
    for (NSUInteger i = 0; i < sorted.count; i++) {
        BwSynthBlock *src = sorted[i];
        BwSynthBlock *dst = [[BwSynthBlock alloc] init];
        double jitterX = ((i % 2) == 0) ? 0.0015 : -0.0015;
        dst.x = bw_clamp01(src.x + jitterX);
        dst.y = src.y;
        dst.w = src.w;
        dst.h = src.h;
        dst.text = corrupt_ocr_text(src.text);
        [corrupt addObject:dst];
    }
    // Mildly scramble adjacent block draw order to mirror noisy third-party OCR layers
    for (NSUInteger i = 0; i + 1 < corrupt.count; i += 2) {
        [corrupt exchangeObjectAtIndex:i withObjectAtIndex:(i + 1)];
    }
    return corrupt;
}

static BOOL render_scan_page_jpeg_into_pdf(
    CGContextRef pdfCtx,
    NSArray<BwSynthBlock *> *blocks,
    double pageW,
    double pageH,
    int32_t dpi,
    CGColorSpaceRef grayCs
) {
    int32_t effDpi = (dpi >= 72 && dpi <= 600) ? dpi : 300;
    double scale = (double)effDpi / 72.0;
    size_t widthPx = (size_t)llround(pageW * scale);
    size_t heightPx = (size_t)llround(pageH * scale);
    if (widthPx == 0 || heightPx == 0 || widthPx > 8000 || heightPx > 8000) {
        return NO;
    }

    // 8-bit grayscale bitmap: zero chroma subsampling in JPEG -> sharper black-on-white OCR edges
    CGContextRef bmpCtx = CGBitmapContextCreate(
        NULL, widthPx, heightPx, 8, widthPx, grayCs,
        (CGBitmapInfo)kCGImageAlphaNone
    );
    if (!bmpCtx) return NO;

    CGContextSetGrayFillColor(bmpCtx, 1.0, 1.0);
    CGContextFillRect(bmpCtx, CGRectMake(0.0, 0.0, (CGFloat)widthPx, (CGFloat)heightPx));
    CGContextSetAllowsAntialiasing(bmpCtx, true);
    CGContextSetShouldAntialias(bmpCtx, true);
    CGContextSetAllowsFontSmoothing(bmpCtx, false);
    CGContextSetShouldSmoothFonts(bmpCtx, false);

    CGContextSaveGState(bmpCtx);
    CGContextScaleCTM(bmpCtx, (CGFloat)scale, (CGFloat)scale);
    draw_blocks_to_context(bmpCtx, blocks, pageW, pageH, NO, NO, YES);
    CGContextRestoreGState(bmpCtx);

    CGImageRef rawImg = CGBitmapContextCreateImage(bmpCtx);
    CGContextRelease(bmpCtx);
    if (!rawImg) return NO;

    NSMutableData *jpegData = [NSMutableData data];
    CFStringRef jpegUti = (__bridge CFStringRef)UTTypeJPEG.identifier;
    CGImageDestinationRef dest = CGImageDestinationCreateWithData(
        (__bridge CFMutableDataRef)jpegData,
        jpegUti,
        1,
        NULL
    );
    if (!dest) {
        CGImageRelease(rawImg);
        return NO;
    }
    NSDictionary *jpegOpts = @{
        (__bridge NSString *)kCGImageDestinationLossyCompressionQuality: @(0.96),
    };
    CGImageDestinationAddImage(dest, rawImg, (__bridge CFDictionaryRef)jpegOpts);
    BOOL finalized = CGImageDestinationFinalize(dest);
    CFRelease(dest);
    CGImageRelease(rawImg);
    if (!finalized || jpegData.length == 0) {
        return NO;
    }

    // Pass raw JPEG stream straight through to CGPDFContext as /DCTDecode (zero recompression!)
    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)jpegData);
    if (!provider) return NO;
    CGImageRef jpegImg = CGImageCreateWithJPEGDataProvider(provider, NULL, true, kCGRenderingIntentDefault);
    CGDataProviderRelease(provider);
    if (!jpegImg) return NO;

    CGContextDrawImage(pdfCtx, CGRectMake(0.0, 0.0, (CGFloat)pageW, (CGFloat)pageH), jpegImg);
    CGImageRelease(jpegImg);
    return YES;
}

static BOOL render_docir_into_pdf_context(
    CGContextRef pdfCtx,
    NSDictionary *docDict,
    int32_t mode,
    int32_t dpi
) {
    id pagesObj = docDict[@"pages"];
    if (![pagesObj isKindOfClass:[NSArray class]]) return NO;
    NSArray *pages = (NSArray *)pagesObj;
    if (pages.count == 0) return NO;

    CGColorSpaceRef grayCs = CGColorSpaceCreateDeviceGray();
    if (!grayCs) return NO;

    BOOL ok = YES;
    for (id pageObj in pages) {
        @autoreleasepool {
            if (![pageObj isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *pDict = (NSDictionary *)pageObj;
            double pageW = bw_num_or(pDict[@"width"], kBwSynthDefaultPageW);
            double pageH = bw_num_or(pDict[@"height"], kBwSynthDefaultPageH);
            if (pageW < 50.0 || pageW > 5000.0) pageW = kBwSynthDefaultPageW;
            if (pageH < 50.0 || pageH > 5000.0) pageH = kBwSynthDefaultPageH;

            CGRect mediaBox = CGRectMake(0.0, 0.0, (CGFloat)pageW, (CGFloat)pageH);
            NSData *boxData = [NSData dataWithBytes:&mediaBox length:sizeof(CGRect)];
            NSDictionary *pageInfo = @{
                (__bridge NSString *)kCGPDFContextMediaBox: boxData,
            };

            NSArray<BwSynthBlock *> *blocks = parse_page_blocks(pDict[@"blocks"]);

            CGPDFContextBeginPage(pdfCtx, (__bridge CFDictionaryRef)pageInfo);
            if (mode == kBwSynthModeDigital) {
                CGContextSetRGBFillColor(pdfCtx, 1.0, 1.0, 1.0, 1.0);
                CGContextFillRect(pdfCtx, mediaBox);
                draw_blocks_to_context(pdfCtx, blocks, pageW, pageH, NO, NO, NO);
            } else if (mode == kBwSynthModeScan) {
                if (!render_scan_page_jpeg_into_pdf(pdfCtx, blocks, pageW, pageH, dpi, grayCs)) {
                    ok = NO;
                }
            } else if (mode == kBwSynthModeScanCorruptOcr) {
                if (!render_scan_page_jpeg_into_pdf(pdfCtx, blocks, pageW, pageH, dpi, grayCs)) {
                    ok = NO;
                } else {
                    NSArray<BwSynthBlock *> *corrupt = make_corrupted_ocr_blocks(blocks);
                    draw_blocks_to_context(pdfCtx, corrupt, pageW, pageH, YES, YES, NO);
                }
            } else {
                ok = NO;
            }
            CGPDFContextEndPage(pdfCtx);
            if (!ok) break;
        }
    }

    CGColorSpaceRelease(grayCs);
    return ok;
}

static NSDictionary *parse_docir_json(const uint8_t *ir_json, size_t ir_len) {
    if (!ir_json || ir_len == 0) return nil;
    NSData *data = [NSData dataWithBytesNoCopy:(void *)ir_json length:ir_len freeWhenDone:NO];
    NSError *err = nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
    if (err != nil || ![obj isKindOfClass:[NSDictionary class]]) {
        return nil;
    }
    return (NSDictionary *)obj;
}

/// Renders a sanitized `DocumentIr` JSON directly to a fresh PDF file via `CGPDFContextCreateWithURL`
/// with an empty auxiliary info dictionary (zero /Author, /Title, /Creator, XMP metadata).
/// `mode`: 0 = digital vector PDF, 1 = raster JPEG scan (zero text layer), 2 = raster JPEG + invisible corrupted OCR layer.
/// Returns 0 on success, -1 on error.
int32_t bw_synth_render_pdf_file(
    const uint8_t *ir_json, size_t ir_len,
    const uint8_t *out_path_utf8, size_t out_path_len,
    int32_t mode,
    int32_t dpi
) {
    @autoreleasepool {
        if (!ir_json || ir_len == 0 || !out_path_utf8 || out_path_len == 0) return -1;
        NSDictionary *docDict = parse_docir_json(ir_json, ir_len);
        if (!docDict) return -1;

        NSString *pathStr = [[NSString alloc] initWithBytes:out_path_utf8 length:out_path_len encoding:NSUTF8StringEncoding];
        if (!pathStr || pathStr.length == 0) return -1;

        NSURL *fileUrl = [NSURL fileURLWithPath:pathStr];
        if (!fileUrl) return -1;

        CGRect defaultBox = CGRectMake(0.0, 0.0, (CGFloat)kBwSynthDefaultPageW, (CGFloat)kBwSynthDefaultPageH);
        // Empty auxiliary info dictionary -> zero /Author, /Title, /Creator, /Subject, /Keywords, XMP!
        NSDictionary *emptyAuxInfo = @{};
        CGContextRef pdfCtx = CGPDFContextCreateWithURL(
            (__bridge CFURLRef)fileUrl,
            &defaultBox,
            (__bridge CFDictionaryRef)emptyAuxInfo
        );
        if (!pdfCtx) return -1;

        BOOL ok = render_docir_into_pdf_context(pdfCtx, docDict, mode, dpi);
        CGPDFContextClose(pdfCtx);
        CGContextRelease(pdfCtx);
        return ok ? 0 : -1;
    }
}

/// Renders a sanitized `DocumentIr` JSON to an in-memory PDF buffer (for `--out -` stdout streaming).
/// Returns 0 on success, 1 when `out_buf` is too small (`*out_len` = needed bytes), -1 on error.
int32_t bw_synth_render_pdf_bytes(
    const uint8_t *ir_json, size_t ir_len,
    int32_t mode,
    int32_t dpi,
    uint8_t *out_buf, size_t out_cap,
    uint64_t *out_len
) {
    @autoreleasepool {
        if (!ir_json || ir_len == 0 || !out_len) return -1;
        *out_len = 0;

        NSDictionary *docDict = parse_docir_json(ir_json, ir_len);
        if (!docDict) return -1;

        NSMutableData *pdfData = [NSMutableData data];
        CGDataConsumerRef consumer = CGDataConsumerCreateWithCFData((__bridge CFMutableDataRef)pdfData);
        if (!consumer) return -1;

        CGRect defaultBox = CGRectMake(0.0, 0.0, (CGFloat)kBwSynthDefaultPageW, (CGFloat)kBwSynthDefaultPageH);
        NSDictionary *emptyAuxInfo = @{};
        CGContextRef pdfCtx = CGPDFContextCreate(
            consumer,
            &defaultBox,
            (__bridge CFDictionaryRef)emptyAuxInfo
        );
        CGDataConsumerRelease(consumer);
        if (!pdfCtx) return -1;

        BOOL ok = render_docir_into_pdf_context(pdfCtx, docDict, mode, dpi);
        CGPDFContextClose(pdfCtx);
        CGContextRelease(pdfCtx);
        if (!ok || pdfData.length == 0) return -1;

        *out_len = (uint64_t)pdfData.length;
        if (pdfData.length > out_cap) {
            return 1;
        }
        if (!out_buf) return -1;
        memcpy(out_buf, pdfData.bytes, pdfData.length);
        return 0;
    }
}
