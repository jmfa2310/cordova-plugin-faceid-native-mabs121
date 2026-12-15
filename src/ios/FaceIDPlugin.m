#import "FaceIDPlugin.h"
#import "FaceNetEngineIOS.h"
#import "TemplateProtectorIOS.h"
#import "SecureProtectionStoreIOS.h"

#import <Vision/Vision.h>
#import <AVFoundation/AVFoundation.h>
#import <ImageIO/ImageIO.h>
#import <QuartzCore/QuartzCore.h>
#import <math.h>

static const double kDefaultThreshold = 0.55;
static const double kDefaultMinGap = 0.03;
static const double kMinFaceWidthFraction = 0.12;

static NSString * const kFaceIDPreferredCameraKey = @"FaceIDNativePreferredCamera";
static NSString * const kFaceIDCameraFront = @"front";
static NSString * const kFaceIDCameraRear = @"rear";

@interface FaceIDEmployeeTemplate : NSObject
@property(nonatomic, copy) NSString *employeeId;
@property(nonatomic, copy) NSString *name;
@property(nonatomic, strong) NSData *protectedTemplate;
@end

@implementation FaceIDEmployeeTemplate
@end

@interface FaceIDPlugin ()
@property(nonatomic, strong) FaceNetEngineIOS *engine;
@property(nonatomic, strong) TemplateProtectorIOS *protector;
@property(nonatomic, copy) NSArray<FaceIDEmployeeTemplate *> *employees;

@property(nonatomic, copy) NSString *pendingCaptureCallbackId;
@property(nonatomic) double pendingThreshold;
@property(nonatomic) double pendingMinGap;
@property(nonatomic) BOOL pendingCaptureTemplate;
@property(nonatomic) BOOL pendingCaptureContinuous;
@property(nonatomic, strong) UIImagePickerController *picker;
@property(nonatomic, strong) UIView *captureOverlayView;
@property(nonatomic, strong) UILabel *captureInstructionLabel;
@property(nonatomic, strong) UILabel *captureStatusLabel;
@property(nonatomic, strong) UIButton *captureCameraButton;
@property(nonatomic, strong) UIButton *captureShutterButton;
@property(nonatomic) BOOL captureProcessing;
@property(nonatomic) CFTimeInterval captureStartedAt;
@end

@implementation FaceIDPlugin

- (void)pluginInitialize {
    self.employees = @[];
}

#pragma mark - Cordova helpers

- (void)sendOK:(NSDictionary *)payload callbackId:(NSString *)callbackId {
    CDVPluginResult *result =
            [CDVPluginResult resultWithStatus:CDVCommandStatus_OK
                         messageAsDictionary:payload ?: @{}];
    [self.commandDelegate sendPluginResult:result callbackId:callbackId];
}

- (void)sendError:(NSString *)message callbackId:(NSString *)callbackId {
    CDVPluginResult *result =
            [CDVPluginResult resultWithStatus:CDVCommandStatus_ERROR
                              messageAsString:message ?: @"FaceID error."];
    [self.commandDelegate sendPluginResult:result callbackId:callbackId];
}

- (void)sendOK:(NSDictionary *)payload callbackId:(NSString *)callbackId keepCallback:(BOOL)keepCallback {
    CDVPluginResult *result =
            [CDVPluginResult resultWithStatus:CDVCommandStatus_OK
                         messageAsDictionary:payload ?: @{}];
    [result setKeepCallbackAsBool:keepCallback];
    [self.commandDelegate sendPluginResult:result callbackId:callbackId];
}

- (NSString *)messageWithPrefix:(NSString *)prefix error:(NSError *)error {
    NSString *detail = error.localizedDescription ?: @"Unknown error.";
    return [NSString stringWithFormat:@"%@: %@", prefix, detail];
}

- (NSString *)argString:(NSArray *)args index:(NSUInteger)index fallback:(NSString *)fallback {
    if (index >= args.count) return fallback;
    id value = args[index];
    if (!value || value == [NSNull null]) return fallback;
    return [NSString stringWithFormat:@"%@", value];
}

- (NSInteger)argInteger:(NSArray *)args index:(NSUInteger)index fallback:(NSInteger)fallback {
    if (index >= args.count) return fallback;
    id value = args[index];
    if ([value respondsToSelector:@selector(integerValue)]) {
        return [value integerValue];
    }
    return fallback;
}

- (double)argDouble:(NSArray *)args index:(NSUInteger)index fallback:(double)fallback {
    if (index >= args.count) return fallback;
    id value = args[index];
    if ([value respondsToSelector:@selector(doubleValue)]) {
        return [value doubleValue];
    }
    return fallback;
}

#pragma mark - Protection

- (BOOL)ensureProtector:(NSError **)error {
    if (self.protector) return YES;

    FaceIDSavedProtection *saved =
            [SecureProtectionStoreIOS loadActive:error];

    if (!saved || saved.masterKey.length < 32) {
        if (error && !*error) {
            *error = [NSError errorWithDomain:@"FaceIDNative.Protection"
                                         code:-10
                                     userInfo:@{
                NSLocalizedDescriptionKey:
                    @"PROTECTION_NOT_CONFIGURED: provision the company key once online or activate a stored company scope."
            }];
        }
        return NO;
    }

    TemplateProtectorIOS *protector =
            [[TemplateProtectorIOS alloc] initWithMasterKey:saved.masterKey
                                                   version:saved.version
                                                     scope:saved.scope
                                                     error:error];

    if (!protector) return NO;

    self.protector = protector;
    return YES;
}

- (void)wipeEmployees {
    self.employees = @[];
}

- (void)setProtectionKey:(CDVInvokedUrlCommand *)command {
    [self.commandDelegate runInBackground:^{
        NSString *key = [self argString:command.arguments index:0 fallback:@""];
        NSInteger version = MAX(1, [self argInteger:command.arguments index:1 fallback:1]);
        NSString *scope =
                [TemplateProtectorIOS normalizeScope:
                 [self argString:command.arguments index:2 fallback:@"default"]];

        NSError *error = nil;
        NSData *masterKey =
                [TemplateProtectorIOS deriveMasterKeyFromText:key
                                                       scope:scope
                                                       error:&error];

        if (!masterKey) {
            [self sendError:[self messageWithPrefix:@"PROTECTION_SETUP_FAILED" error:error]
                 callbackId:command.callbackId];
            return;
        }

        if (![SecureProtectionStoreIOS saveMasterKey:masterKey
                                              scope:scope
                                            version:version
                                              error:&error]) {
            [self sendError:[self messageWithPrefix:@"PROTECTION_SETUP_FAILED" error:error]
                 callbackId:command.callbackId];
            return;
        }

        TemplateProtectorIOS *replacement =
                [[TemplateProtectorIOS alloc] initWithMasterKey:masterKey
                                                       version:version
                                                         scope:scope
                                                         error:&error];

        if (!replacement) {
            [self sendError:[self messageWithPrefix:@"PROTECTION_SETUP_FAILED" error:error]
                 callbackId:command.callbackId];
            return;
        }

        [self.protector wipe];
        self.protector = replacement;
        [self wipeEmployees];

        [self sendOK:@{
            @"success": @YES,
            @"templateVersion": @(version),
            @"templateBits": @([TemplateProtectorIOS templateBits]),
            @"scheme": [TemplateProtectorIOS scheme],
            @"protectionScope": scope,
            @"keyId": replacement.keyId
        } callbackId:command.callbackId];
    }];
}

- (void)activateProtectionScope:(CDVInvokedUrlCommand *)command {
    [self.commandDelegate runInBackground:^{
        NSString *scope =
                [TemplateProtectorIOS normalizeScope:
                 [self argString:command.arguments index:0 fallback:@"default"]];

        NSError *error = nil;

        if (![SecureProtectionStoreIOS activateScope:scope error:&error]) {
            [self sendError:[self messageWithPrefix:@"PROTECTION_ACTIVATE_FAILED" error:error]
                 callbackId:command.callbackId];
            return;
        }

        FaceIDSavedProtection *saved =
                [SecureProtectionStoreIOS loadScope:scope error:&error];

        if (!saved) {
            [self sendError:[self messageWithPrefix:@"PROTECTION_ACTIVATE_FAILED" error:error]
                 callbackId:command.callbackId];
            return;
        }

        TemplateProtectorIOS *replacement =
                [[TemplateProtectorIOS alloc] initWithMasterKey:saved.masterKey
                                                       version:saved.version
                                                         scope:saved.scope
                                                         error:&error];

        if (!replacement) {
            [self sendError:[self messageWithPrefix:@"PROTECTION_ACTIVATE_FAILED" error:error]
                 callbackId:command.callbackId];
            return;
        }

        [self.protector wipe];
        self.protector = replacement;
        [self wipeEmployees];

        [self sendOK:@{
            @"success": @YES,
            @"templateVersion": @(saved.version),
            @"templateBits": @([TemplateProtectorIOS templateBits]),
            @"scheme": [TemplateProtectorIOS scheme],
            @"protectionScope": saved.scope,
            @"keyId": replacement.keyId
        } callbackId:command.callbackId];
    }];
}

- (void)clearProtectionKey:(CDVInvokedUrlCommand *)command {
    NSString *requested = [self argString:command.arguments index:0 fallback:@""];
    NSString *scope = requested.length > 0
        ? [TemplateProtectorIOS normalizeScope:requested]
        : [SecureProtectionStoreIOS activeScope];

    if (scope.length > 0) {
        [SecureProtectionStoreIOS clearScope:scope];
    }

    [self.protector wipe];
    self.protector = nil;
    [self wipeEmployees];

    [self sendOK:@{
        @"success": @YES,
        @"protectionScope": scope ?: @""
    } callbackId:command.callbackId];
}

#pragma mark - Availability

- (void)isAvailable:(CDVInvokedUrlCommand *)command {
    NSString *modelPath =
            [[NSBundle mainBundle] pathForResource:@"facenet"
                                           ofType:@"tflite"];

    [self sendOK:@{
        @"available": @(modelPath != nil),
        @"embeddingSize": @([FaceNetEngineIOS embeddingSize]),
        @"captureMode": @"IOS_MANUAL_CONTINUOUS",
        @"model": @"FACENET_128D_SLIM",
        @"preprocess": @"VISION_LANDMARK_ALIGN_5PT_TTA_160_V1",
        @"templateProtection": [TemplateProtectorIOS scheme],
        @"templateBits": @([TemplateProtectorIOS templateBits]),
        @"protectionConfigured": @([SecureProtectionStoreIOS existsActive]),
        @"protectionScope": [SecureProtectionStoreIOS activeScope] ?: @""
    } callbackId:command.callbackId];
}

#pragma mark - FaceNet / Vision

- (BOOL)ensureEngine:(NSError **)error {
    if (self.engine) return YES;
    FaceNetEngineIOS *engine = [[FaceNetEngineIOS alloc] initWithError:error];
    if (!engine) return NO;
    self.engine = engine;
    return YES;
}

- (UIImage *)normalizeOrientation:(UIImage *)image {
    if (image.imageOrientation == UIImageOrientationUp) {
        return image;
    }

    UIGraphicsBeginImageContextWithOptions(image.size, NO, image.scale);
    [image drawInRect:(CGRect){CGPointZero, image.size}];
    UIImage *normalized = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return normalized;
}

- (nullable UIImage *)imageFromBase64:(NSString *)imageBase64 error:(NSError **)error {
    NSString *text = [imageBase64 ?: @"" stringByTrimmingCharactersInSet:
                      [NSCharacterSet whitespaceAndNewlineCharacterSet]];

    NSRange comma = [text rangeOfString:@","];
    if ([text hasPrefix:@"data:"] && comma.location != NSNotFound) {
        text = [text substringFromIndex:comma.location + 1];
    }

    NSData *data = [[NSData alloc] initWithBase64EncodedString:text
                                                       options:NSDataBase64DecodingIgnoreUnknownCharacters];

    UIImage *image = data ? [UIImage imageWithData:data] : nil;

    if (!image) {
        if (error) {
            *error = [NSError errorWithDomain:@"FaceIDNative.Image"
                                         code:-20
                                     userInfo:@{
                NSLocalizedDescriptionKey: @"ImageBase64 is empty or invalid."
            }];
        }
        return nil;
    }

    return [self normalizeOrientation:image];
}

- (CGPoint)centroidForRegion:(VNFaceLandmarkRegion2D *)region
                 observation:(VNFaceObservation *)observation
                   imageSize:(CGSize)imageSize {

    const vector_float2 *points = region.normalizedPoints;
    NSUInteger count = region.pointCount;

    if (!points || count == 0) return CGPointMake(NAN, NAN);

    double sx = 0.0;
    double sy = 0.0;

    for (NSUInteger i = 0; i < count; i++) {
        double nx = observation.boundingBox.origin.x +
                points[i].x * observation.boundingBox.size.width;

        double ny = observation.boundingBox.origin.y +
                points[i].y * observation.boundingBox.size.height;

        sx += nx * imageSize.width;
        sy += (1.0 - ny) * imageSize.height;
    }

    return CGPointMake(sx / count, sy / count);
}

- (BOOL)mouthCornersForRegion:(VNFaceLandmarkRegion2D *)region
                  observation:(VNFaceObservation *)observation
                    imageSize:(CGSize)imageSize
                         left:(CGPoint *)left
                        right:(CGPoint *)right {

    const vector_float2 *points = region.normalizedPoints;
    NSUInteger count = region.pointCount;

    if (!points || count < 2) return NO;

    CGPoint minPoint = CGPointMake(CGFLOAT_MAX, 0);
    CGPoint maxPoint = CGPointMake(-CGFLOAT_MAX, 0);

    for (NSUInteger i = 0; i < count; i++) {
        double nx = observation.boundingBox.origin.x +
                points[i].x * observation.boundingBox.size.width;

        double ny = observation.boundingBox.origin.y +
                points[i].y * observation.boundingBox.size.height;

        CGPoint p = CGPointMake(
                nx * imageSize.width,
                (1.0 - ny) * imageSize.height
        );

        if (p.x < minPoint.x) minPoint = p;
        if (p.x > maxPoint.x) maxPoint = p;
    }

    if (left) *left = minPoint;
    if (right) *right = maxPoint;
    return YES;
}

- (nullable NSValue *)similarityTransformFromSource:(NSArray<NSValue *> *)src
                                             target:(NSArray<NSValue *> *)dst {

    if (src.count != dst.count || src.count < 2) return nil;

    double srcMeanX = 0, srcMeanY = 0, dstMeanX = 0, dstMeanY = 0;

    for (NSUInteger i = 0; i < src.count; i++) {
        CGPoint s = src[i].CGPointValue;
        CGPoint d = dst[i].CGPointValue;
        srcMeanX += s.x; srcMeanY += s.y;
        dstMeanX += d.x; dstMeanY += d.y;
    }

    srcMeanX /= src.count; srcMeanY /= src.count;
    dstMeanX /= dst.count; dstMeanY /= dst.count;

    double denom = 0, numA = 0, numB = 0;

    for (NSUInteger i = 0; i < src.count; i++) {
        CGPoint sp = src[i].CGPointValue;
        CGPoint dp = dst[i].CGPointValue;

        double sx = sp.x - srcMeanX;
        double sy = sp.y - srcMeanY;
        double dx = dp.x - dstMeanX;
        double dy = dp.y - dstMeanY;

        denom += sx * sx + sy * sy;
        numA += sx * dx + sy * dy;
        numB += sx * dy - sy * dx;
    }

    if (denom < 1e-9) return nil;

    double a = numA / denom;
    double b = numB / denom;

    double tx = dstMeanX - a * srcMeanX + b * srcMeanY;
    double ty = dstMeanY - b * srcMeanX - a * srcMeanY;

    CGAffineTransform t = CGAffineTransformMake(
            a,
            b,
            -b,
            a,
            tx,
            ty
    );

    return [NSValue valueWithCGAffineTransform:t];
}

- (UIImage *)cropFaceFallback:(UIImage *)image observation:(VNFaceObservation *)face {
    CGSize size = image.size;

    CGRect box = CGRectMake(
            face.boundingBox.origin.x * size.width,
            (1.0 - face.boundingBox.origin.y - face.boundingBox.size.height) * size.height,
            face.boundingBox.size.width * size.width,
            face.boundingBox.size.height * size.height
    );

    CGFloat side = MAX(box.size.width, box.size.height) * 1.45;
    CGPoint center = CGPointMake(CGRectGetMidX(box), CGRectGetMidY(box));

    CGRect square = CGRectMake(
            center.x - side / 2.0,
            center.y - side / 2.0,
            side,
            side
    );

    square = CGRectIntersection(
            square,
            CGRectMake(0, 0, size.width, size.height)
    );

    CGImageRef crop = CGImageCreateWithImageInRect(image.CGImage, square);
    if (!crop) return nil;

    UIImage *cropped = [UIImage imageWithCGImage:crop scale:1.0 orientation:UIImageOrientationUp];
    CGImageRelease(crop);

    UIGraphicsBeginImageContextWithOptions(CGSizeMake(160, 160), YES, 1.0);
    [cropped drawInRect:CGRectMake(0, 0, 160, 160)];
    UIImage *resized = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();

    return resized;
}

- (nullable UIImage *)detectAndAlignSingleFace:(UIImage *)source error:(NSError **)error {
    UIImage *image = [self normalizeOrientation:source];

    VNDetectFaceLandmarksRequest *request = [VNDetectFaceLandmarksRequest new];
    VNImageRequestHandler *handler =
            [[VNImageRequestHandler alloc] initWithCGImage:image.CGImage
                                               orientation:kCGImagePropertyOrientationUp
                                                   options:@{}];

    NSError *visionError = nil;

    if (![handler performRequests:@[request] error:&visionError]) {
        if (error) *error = visionError;
        return nil;
    }

    NSArray<VNFaceObservation *> *faces = (NSArray<VNFaceObservation *> *)request.results;

    if (faces.count == 0) {
        if (error) {
            *error = [NSError errorWithDomain:@"FaceIDNative.Vision"
                                         code:-21
                                     userInfo:@{NSLocalizedDescriptionKey: @"NO_FACE: No face detected."}];
        }
        return nil;
    }

    VNFaceObservation *face = nil;
    double bestScore = -1.0;

    for (VNFaceObservation *candidate in faces) {
        CGRect box = candidate.boundingBox;
        double cx = CGRectGetMidX(box);
        double cy = CGRectGetMidY(box);

        BOOL central =
                cx >= 0.14 && cx <= 0.86 &&
                cy >= 0.08 && cy <= 0.92;

        if (!central) {
            continue;
        }

        double area = box.size.width * box.size.height;
        double dx = cx - 0.5;
        double dy = cy - 0.5;
        double distance = sqrt(dx * dx + dy * dy);
        double score = area * MAX(0.25, 1.0 - distance);

        if (score > bestScore) {
            bestScore = score;
            face = candidate;
        }
    }

    if (!face) {
        if (error) {
            *error = [NSError errorWithDomain:@"FaceIDNative.Vision"
                                         code:-22
                                     userInfo:@{NSLocalizedDescriptionKey: @"NO_FACE: Position the main face near the centre."}];
        }
        return nil;
    }

    if (face.boundingBox.size.width < kMinFaceWidthFraction) {
        if (error) {
            *error = [NSError errorWithDomain:@"FaceIDNative.Vision"
                                         code:-23
                                     userInfo:@{NSLocalizedDescriptionKey: @"FACE_TOO_SMALL: Move closer to the camera."}];
        }
        return nil;
    }

    VNFaceLandmarks2D *landmarks = face.landmarks;

    if (!landmarks.leftEye || !landmarks.rightEye) {
        return [self cropFaceFallback:image observation:face];
    }

    CGPoint eyeA = [self centroidForRegion:landmarks.leftEye
                               observation:face
                                 imageSize:image.size];

    CGPoint eyeB = [self centroidForRegion:landmarks.rightEye
                               observation:face
                                 imageSize:image.size];

    CGPoint imageLeftEye = eyeA.x <= eyeB.x ? eyeA : eyeB;
    CGPoint imageRightEye = eyeA.x <= eyeB.x ? eyeB : eyeA;

    NSMutableArray<NSValue *> *src = [NSMutableArray array];
    NSMutableArray<NSValue *> *dst = [NSMutableArray array];

    if (landmarks.nose && landmarks.outerLips) {
        CGPoint nose = [self centroidForRegion:landmarks.nose
                                   observation:face
                                     imageSize:image.size];

        CGPoint mouthLeft, mouthRight;

        if ([self mouthCornersForRegion:landmarks.outerLips
                            observation:face
                              imageSize:image.size
                                   left:&mouthLeft
                                  right:&mouthRight]) {

            [src addObjectsFromArray:@[
                [NSValue valueWithCGPoint:imageLeftEye],
                [NSValue valueWithCGPoint:imageRightEye],
                [NSValue valueWithCGPoint:nose],
                [NSValue valueWithCGPoint:mouthLeft],
                [NSValue valueWithCGPoint:mouthRight]
            ]];

            [dst addObjectsFromArray:@[
                [NSValue valueWithCGPoint:CGPointMake(54.7066, 73.8519)],
                [NSValue valueWithCGPoint:CGPointMake(105.0454, 73.5734)],
                [NSValue valueWithCGPoint:CGPointMake(80.0360, 102.4809)],
                [NSValue valueWithCGPoint:CGPointMake(59.3561, 131.9507)],
                [NSValue valueWithCGPoint:CGPointMake(101.0427, 131.7201)]
            ]];
        }
    }

    if (src.count == 0 && landmarks.nose) {
        CGPoint nose = [self centroidForRegion:landmarks.nose
                                   observation:face
                                     imageSize:image.size];

        [src addObjectsFromArray:@[
            [NSValue valueWithCGPoint:imageLeftEye],
            [NSValue valueWithCGPoint:imageRightEye],
            [NSValue valueWithCGPoint:nose]
        ]];

        [dst addObjectsFromArray:@[
            [NSValue valueWithCGPoint:CGPointMake(54.7066, 73.8519)],
            [NSValue valueWithCGPoint:CGPointMake(105.0454, 73.5734)],
            [NSValue valueWithCGPoint:CGPointMake(80.0360, 102.4809)]
        ]];
    }

    if (src.count == 0) {
        [src addObjectsFromArray:@[
            [NSValue valueWithCGPoint:imageLeftEye],
            [NSValue valueWithCGPoint:imageRightEye]
        ]];

        [dst addObjectsFromArray:@[
            [NSValue valueWithCGPoint:CGPointMake(54.7066, 73.8519)],
            [NSValue valueWithCGPoint:CGPointMake(105.0454, 73.5734)]
        ]];
    }

    NSValue *transformValue =
            [self similarityTransformFromSource:src target:dst];

    if (!transformValue) {
        return [self cropFaceFallback:image observation:face];
    }

    CGAffineTransform transform = transformValue.CGAffineTransformValue;

    UIGraphicsBeginImageContextWithOptions(CGSizeMake(160, 160), YES, 1.0);
    CGContextRef context = UIGraphicsGetCurrentContext();

    [[UIColor blackColor] setFill];
    CGContextFillRect(context, CGRectMake(0, 0, 160, 160));
    CGContextConcatCTM(context, transform);
    [image drawAtPoint:CGPointZero];

    UIImage *aligned = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();

    return aligned;
}

- (UIImage *)mirroredImage:(UIImage *)image {
    UIGraphicsBeginImageContextWithOptions(image.size, YES, 1.0);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGContextTranslateCTM(ctx, image.size.width, 0);
    CGContextScaleCTM(ctx, -1.0, 1.0);
    [image drawAtPoint:CGPointZero];
    UIImage *out = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return out;
}

- (BOOL)embeddingWithFlipTTAForAlignedFace:(UIImage *)face
                                   output:(float *)out
                                    error:(NSError **)error {

    float normal[128] = {0};
    float flipped[128] = {0};

    if (![self.engine embeddingForImage:face output:normal count:128 error:error]) {
        return NO;
    }

    UIImage *mirror = [self mirroredImage:face];

    if (![self.engine embeddingForImage:mirror output:flipped count:128 error:error]) {
        memset(normal, 0, sizeof(normal));
        return NO;
    }

    double sum = 0.0;

    for (int i = 0; i < 128; i++) {
        out[i] = (normal[i] + flipped[i]) * 0.5f;
        sum += out[i] * out[i];
    }

    double norm = sqrt(MAX(sum, 1e-12));

    for (int i = 0; i < 128; i++) {
        out[i] = (float)(out[i] / norm);
    }

    memset(normal, 0, sizeof(normal));
    memset(flipped, 0, sizeof(flipped));

    return YES;
}

#pragma mark - Descriptor / employee loading / matching

- (void)createDescriptor:(CDVInvokedUrlCommand *)command {
    [self.commandDelegate runInBackground:^{
        NSError *error = nil;

        if (![self ensureEngine:&error] || ![self ensureProtector:&error]) {
            [self sendError:[self messageWithPrefix:@"DESCRIPTOR_FAILED" error:error]
                 callbackId:command.callbackId];
            return;
        }

        NSString *base64 = [self argString:command.arguments index:0 fallback:@""];
        UIImage *image = [self imageFromBase64:base64 error:&error];
        UIImage *face = image ? [self detectAndAlignSingleFace:image error:&error] : nil;

        if (!face) {
            [self sendError:[self messageWithPrefix:@"DESCRIPTOR_FAILED" error:error]
                 callbackId:command.callbackId];
            return;
        }

        float embedding[128] = {0};

        if (![self embeddingWithFlipTTAForAlignedFace:face output:embedding error:&error]) {
            [self sendError:[self messageWithPrefix:@"DESCRIPTOR_FAILED" error:error]
                 callbackId:command.callbackId];
            memset(embedding, 0, sizeof(embedding));
            return;
        }

        NSData *code =
                [self.protector protectEmbedding:embedding
                                           count:128
                                           error:&error];

        memset(embedding, 0, sizeof(embedding));

        if (!code) {
            [self sendError:[self messageWithPrefix:@"DESCRIPTOR_FAILED" error:error]
                 callbackId:command.callbackId];
            return;
        }

        NSString *protectedTemplate = [self.protector encodeCode:code];

        [self sendOK:@{
            @"success": @YES,
            @"descriptor": protectedTemplate,
            @"embeddingSize": @128,
            @"templateBits": @([TemplateProtectorIOS templateBits]),
            @"templateVersion": @(self.protector.version),
            @"templateProtection": [TemplateProtectorIOS scheme],
            @"protectionScope": self.protector.scope,
            @"keyId": self.protector.keyId
        } callbackId:command.callbackId];
    }];
}

- (nullable NSDictionary *)protectedTemplateResultForImage:(UIImage *)image
                                                          error:(NSError **)error {

    if (![self ensureEngine:error] || ![self ensureProtector:error]) {
        return nil;
    }

    UIImage *face =
            [self detectAndAlignSingleFace:image
                                    error:error];

    if (!face) return nil;

    float embedding[128] = {0};

    if (![self embeddingWithFlipTTAForAlignedFace:face
                                           output:embedding
                                            error:error]) {
        memset(embedding, 0, sizeof(embedding));
        return nil;
    }

    NSData *code =
            [self.protector protectEmbedding:embedding
                                       count:128
                                       error:error];

    memset(embedding, 0, sizeof(embedding));

    if (!code) return nil;

    NSString *protectedTemplate =
            [self.protector encodeCode:code];

    return @{
        @"success": @YES,
        @"protectedTemplate": protectedTemplate,
        // Compatibility alias: PT2 protected value, never raw FaceNet floats.
        @"descriptor": protectedTemplate,
        @"embeddingSize": @128,
        @"templateBits": @([TemplateProtectorIOS templateBits]),
        @"templateVersion": @(self.protector.version),
        @"templateProtection": [TemplateProtectorIOS scheme],
        @"protectionScope": self.protector.scope,
        @"keyId": self.protector.keyId
    };
}

- (void)setEmployees:(CDVInvokedUrlCommand *)command {
    [self.commandDelegate runInBackground:^{
        NSError *error = nil;

        if (![self ensureProtector:&error]) {
            [self sendError:[self messageWithPrefix:@"SET_EMPLOYEES_FAILED" error:error]
                 callbackId:command.callbackId];
            return;
        }

        NSString *json = [self argString:command.arguments index:0 fallback:@""];
        NSData *data = [json dataUsingEncoding:NSUTF8StringEncoding];

        id parsedJSON =
                data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&error] : nil;

        if (![parsedJSON isKindOfClass:[NSArray class]]) {
            [self sendError:[self messageWithPrefix:@"SET_EMPLOYEES_FAILED"
                                              error:error ?: [NSError errorWithDomain:@"FaceIDNative.JSON"
                                                                                 code:-30
                                                                             userInfo:@{
                NSLocalizedDescriptionKey: @"EmployeesJson must be a JSON array."
            }]]
                 callbackId:command.callbackId];
            return;
        }

        NSMutableArray<FaceIDEmployeeTemplate *> *loaded = [NSMutableArray array];
        NSInteger skipped = 0;

        for (id raw in (NSArray *)parsedJSON) {
            if (![raw isKindOfClass:[NSDictionary class]]) {
                skipped++;
                continue;
            }

            NSDictionary *item = (NSDictionary *)raw;

            id activeValue = item[@"Active"] ?: item[@"active"];
            if (activeValue && [activeValue respondsToSelector:@selector(boolValue)] &&
                ![activeValue boolValue]) {
                continue;
            }

            NSString *employeeId = [NSString stringWithFormat:@"%@",
                item[@"EmployeeId"] ?: item[@"employeeId"] ?: @""];

            NSString *name = [NSString stringWithFormat:@"%@",
                item[@"Name"] ?: item[@"EmployeeName"] ?: item[@"name"] ?: @""];

            id templateValue =
                item[@"ProtectedTemplate"] ?:
                item[@"FaceTemplate"] ?:
                item[@"FaceDescriptorJson"] ?:
                item[@"DescriptorJson"] ?:
                item[@"descriptor"];

            NSString *templateText =
                templateValue ? [NSString stringWithFormat:@"%@", templateValue] : @"";

            NSData *protectedCode =
                    [self.protector decodeTemplate:templateText];

            if (employeeId.length == 0 || !protectedCode) {
                skipped++;
                continue;
            }

            FaceIDEmployeeTemplate *employee = [FaceIDEmployeeTemplate new];
            employee.employeeId = employeeId;
            employee.name = name;
            employee.protectedTemplate = protectedCode;
            [loaded addObject:employee];
        }

        self.employees = [loaded copy];

        [self sendOK:@{
            @"success": @YES,
            @"loaded": @(loaded.count),
            @"skipped": @(skipped),
            @"templateVersion": @(self.protector.version),
            @"templateProtection": [TemplateProtectorIOS scheme],
            @"protectionScope": self.protector.scope,
            @"keyId": self.protector.keyId
        } callbackId:command.callbackId];
    }];
}

- (nullable NSDictionary *)matchImage:(UIImage *)image
                           threshold:(double)threshold
                              minGap:(double)minGap
                               error:(NSError **)error {

    if (![self ensureEngine:error] || ![self ensureProtector:error]) {
        return nil;
    }

    if (self.employees.count == 0) {
        if (error) {
            *error = [NSError errorWithDomain:@"FaceIDNative.Match"
                                         code:-40
                                     userInfo:@{
                NSLocalizedDescriptionKey: @"NO_EMPLOYEES_LOADED: Call FaceID_SetEmployees first."
            }];
        }
        return nil;
    }

    UIImage *face = [self detectAndAlignSingleFace:image error:error];
    if (!face) return nil;

    float embedding[128] = {0};

    if (![self embeddingWithFlipTTAForAlignedFace:face
                                           output:embedding
                                            error:error]) {
        return nil;
    }

    NSData *current =
            [self.protector protectEmbedding:embedding
                                       count:128
                                       error:error];

    memset(embedding, 0, sizeof(embedding));

    if (!current) return nil;

    FaceIDEmployeeTemplate *best = nil;
    double bestSimilarity = -1.0;
    double secondSimilarity = -1.0;

    for (FaceIDEmployeeTemplate *employee in self.employees) {
        double similarity =
                [self.protector similarityBetween:current
                                              and:employee.protectedTemplate];

        if (similarity > bestSimilarity) {
            secondSimilarity = bestSimilarity;
            bestSimilarity = similarity;
            best = employee;
        } else if (similarity > secondSimilarity) {
            secondSimilarity = similarity;
        }
    }

    BOOL aboveThreshold = best && bestSimilarity >= threshold;
    BOOL unambiguous = secondSimilarity < 0.0 ||
            (bestSimilarity - secondSimilarity) >= minGap;
    BOOL found = aboveThreshold && unambiguous;

    return @{
        @"success": @YES,
        @"found": @(found),
        @"employeeId": found && best ? best.employeeId : @"",
        @"employeeName": found && best ? best.name : @"",
        @"similarity": @(bestSimilarity),
        @"secondSimilarity": @(secondSimilarity),
        @"threshold": @(threshold),
        @"minGap": @(minGap),
        @"reason": found ? @"MATCH" : (aboveThreshold ? @"AMBIGUOUS" : @"BELOW_THRESHOLD"),
        @"preprocess": @"VISION_LANDMARK_ALIGN_5PT_TTA_160_V1",
        @"model": @"FACENET_128D_SLIM",
        @"templateProtection": [TemplateProtectorIOS scheme],
        @"templateVersion": @(self.protector.version),
        @"protectionScope": self.protector.scope,
        @"keyId": self.protector.keyId,
        @"mirrorUsed": @YES
    };
}

- (void)findBestMatch:(CDVInvokedUrlCommand *)command {
    [self.commandDelegate runInBackground:^{
        NSError *error = nil;
        NSString *base64 = [self argString:command.arguments index:0 fallback:@""];
        double threshold = [self argDouble:command.arguments index:1 fallback:kDefaultThreshold];
        double minGap = [self argDouble:command.arguments index:2 fallback:kDefaultMinGap];

        UIImage *image = [self imageFromBase64:base64 error:&error];
        NSDictionary *result =
                image ? [self matchImage:image threshold:threshold minGap:minGap error:&error] : nil;

        if (!result) {
            [self sendError:[self messageWithPrefix:@"MATCH_FAILED" error:error]
                 callbackId:command.callbackId];
            return;
        }

        [self sendOK:result callbackId:command.callbackId];
    }];
}

#pragma mark - Native camera

- (UIView *)buildManualCaptureOverlayForPicker:(UIImagePickerController *)picker {
    CGRect bounds = [UIScreen mainScreen].bounds;

    UIView *overlay = [[UIView alloc] initWithFrame:bounds];
    overlay.backgroundColor = [UIColor clearColor];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    UILabel *instruction = [[UILabel alloc] initWithFrame:CGRectMake(16.0, 70.0, CGRectGetWidth(bounds) - 32.0, 64.0)];
    instruction.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    instruction.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.55];
    instruction.textColor = [UIColor whiteColor];
    instruction.font = [UIFont boldSystemFontOfSize:22.0];
    instruction.textAlignment = NSTextAlignmentCenter;
    instruction.numberOfLines = 2;
    instruction.layer.cornerRadius = 10.0;
    instruction.clipsToBounds = YES;
    instruction.text = @"Posicione o rosto ao centro";
    [overlay addSubview:instruction];

    UILabel *status = [[UILabel alloc] initWithFrame:CGRectMake(16.0,
                                                                 CGRectGetHeight(bounds) - 240.0,
                                                                 CGRectGetWidth(bounds) - 32.0,
                                                                 58.0)];
    status.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin;
    status.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.55];
    status.textColor = [UIColor whiteColor];
    status.font = [UIFont boldSystemFontOfSize:18.0];
    status.textAlignment = NSTextAlignmentCenter;
    status.numberOfLines = 2;
    status.layer.cornerRadius = 10.0;
    status.clipsToBounds = YES;
    status.text = @"Carregue em Capturar quando estiver pronto";
    [overlay addSubview:status];

    UIButton *capture = [UIButton buttonWithType:UIButtonTypeSystem];
    capture.frame = CGRectMake((CGRectGetWidth(bounds) - 180.0) / 2.0,
                               CGRectGetHeight(bounds) - 165.0,
                               180.0,
                               62.0);
    capture.autoresizingMask = UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin;
    capture.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.72];
    capture.layer.cornerRadius = 12.0;
    [capture setTitle:@"Capturar" forState:UIControlStateNormal];
    [capture setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    capture.titleLabel.font = [UIFont boldSystemFontOfSize:20.0];
    [capture addTarget:self action:@selector(takeManualPicture) forControlEvents:UIControlEventTouchUpInside];
    [overlay addSubview:capture];

    UIButton *cancel = [UIButton buttonWithType:UIButtonTypeSystem];
    cancel.frame = CGRectMake(16.0, 18.0, 110.0, 44.0);
    cancel.autoresizingMask = UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleBottomMargin;
    cancel.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.60];
    cancel.layer.cornerRadius = 8.0;
    [cancel setTitle:@"Cancelar" forState:UIControlStateNormal];
    [cancel setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    cancel.titleLabel.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightSemibold];
    [cancel addTarget:self action:@selector(cancelManualCapture) forControlEvents:UIControlEventTouchUpInside];
    [overlay addSubview:cancel];

    UIButton *switchCamera = [UIButton buttonWithType:UIButtonTypeSystem];
    switchCamera.frame = CGRectMake(CGRectGetWidth(bounds) - 176.0, 18.0, 160.0, 44.0);
    switchCamera.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleBottomMargin;
    switchCamera.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.60];
    switchCamera.layer.cornerRadius = 8.0;
    [switchCamera setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    switchCamera.titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    [switchCamera addTarget:self action:@selector(toggleManualCamera) forControlEvents:UIControlEventTouchUpInside];
    [overlay addSubview:switchCamera];

    self.captureOverlayView = overlay;
    self.captureInstructionLabel = instruction;
    self.captureStatusLabel = status;
    self.captureCameraButton = switchCamera;
    self.captureShutterButton = capture;
    self.captureProcessing = NO;

    [self updateManualCameraButtonForPicker:picker];
    return overlay;
}

- (UIImagePickerControllerCameraDevice)preferredCameraDevice {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSString *saved = [defaults stringForKey:kFaceIDPreferredCameraKey];

    UIImagePickerControllerCameraDevice preferred =
            [saved isEqualToString:kFaceIDCameraRear]
                ? UIImagePickerControllerCameraDeviceRear
                : UIImagePickerControllerCameraDeviceFront;

    if ([UIImagePickerController isCameraDeviceAvailable:preferred]) {
        return preferred;
    }

    UIImagePickerControllerCameraDevice fallback =
            preferred == UIImagePickerControllerCameraDeviceFront
                ? UIImagePickerControllerCameraDeviceRear
                : UIImagePickerControllerCameraDeviceFront;

    return [UIImagePickerController isCameraDeviceAvailable:fallback]
        ? fallback
        : preferred;
}

- (void)savePreferredCameraDevice:(UIImagePickerControllerCameraDevice)device {
    NSString *value =
            device == UIImagePickerControllerCameraDeviceRear
                ? kFaceIDCameraRear
                : kFaceIDCameraFront;

    [[NSUserDefaults standardUserDefaults] setObject:value
                                             forKey:kFaceIDPreferredCameraKey];
}

- (void)updateManualCameraButtonForPicker:(UIImagePickerController *)picker {
    if (!self.captureCameraButton || !picker) return;

    NSString *title =
            picker.cameraDevice == UIImagePickerControllerCameraDeviceRear
                ? @"Câmara: Traseira"
                : @"Câmara: Frontal";

    [self.captureCameraButton setTitle:title forState:UIControlStateNormal];
}

- (void)toggleManualCamera {
    UIImagePickerController *picker = self.picker;

    if (!picker ||
        self.pendingCaptureCallbackId.length == 0 ||
        self.captureProcessing) {
        return;
    }

    UIImagePickerControllerCameraDevice target =
            picker.cameraDevice == UIImagePickerControllerCameraDeviceFront
                ? UIImagePickerControllerCameraDeviceRear
                : UIImagePickerControllerCameraDeviceFront;

    if (![UIImagePickerController isCameraDeviceAvailable:target]) {
        self.captureInstructionLabel.text =
                target == UIImagePickerControllerCameraDeviceRear
                    ? @"Câmara traseira não disponível"
                    : @"Câmara frontal não disponível";
        return;
    }

    @try {
        picker.cameraDevice = target;
    }
    @catch (NSException *exception) {
        self.captureInstructionLabel.text = @"Não foi possível trocar de câmara";
        return;
    }

    [self savePreferredCameraDevice:target];
    [self updateManualCameraButtonForPicker:picker];
    self.captureInstructionLabel.text = @"Posicione o rosto ao centro";
    self.captureStatusLabel.text = @"Carregue em Capturar quando estiver pronto";
}

- (void)takeManualPicture {
    UIImagePickerController *picker = self.picker;

    if (!picker ||
        self.pendingCaptureCallbackId.length == 0 ||
        self.captureProcessing) {
        return;
    }

    self.captureProcessing = YES;
    self.captureStartedAt = CACurrentMediaTime();
    self.captureShutterButton.enabled = NO;
    self.captureCameraButton.enabled = NO;
    self.captureInstructionLabel.text = @"Mantenha-se imóvel";
    self.captureStatusLabel.text = @"A capturar…";
    [picker takePicture];
}

- (void)rearmManualCaptureWithMessage:(NSString *)message {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.captureProcessing = NO;
        self.captureShutterButton.enabled = YES;
        self.captureCameraButton.enabled = YES;
        self.captureInstructionLabel.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.55];
        self.captureStatusLabel.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.55];
        self.captureInstructionLabel.textColor = [UIColor whiteColor];
        self.captureStatusLabel.textColor = [UIColor whiteColor];
        self.captureInstructionLabel.text = message.length > 0 ? message : @"Posicione o rosto ao centro";
        self.captureStatusLabel.text = @"Carregue em Capturar para a próxima pessoa";
    });
}

- (void)presentManualCameraForCallbackId:(NSString *)callbackId
                         captureTemplate:(BOOL)captureTemplate
                              continuous:(BOOL)continuous
                               threshold:(double)threshold
                                  minGap:(double)minGap {
    if (![UIImagePickerController isSourceTypeAvailable:UIImagePickerControllerSourceTypeCamera]) {
        [self sendError:@"CAMERA_NOT_AVAILABLE" callbackId:callbackId];
        return;
    }

    if (self.pendingCaptureCallbackId.length > 0 || self.picker) {
        [self sendError:@"CAPTURE_ALREADY_RUNNING" callbackId:callbackId];
        return;
    }

    self.pendingCaptureCallbackId = callbackId;
    self.pendingCaptureTemplate = captureTemplate;
    self.pendingCaptureContinuous = continuous;
    self.pendingThreshold = threshold;
    self.pendingMinGap = minGap;

    dispatch_async(dispatch_get_main_queue(), ^{
        UIImagePickerController *picker = [UIImagePickerController new];
        picker.sourceType = UIImagePickerControllerSourceTypeCamera;
        picker.cameraDevice = [self preferredCameraDevice];
        [self savePreferredCameraDevice:picker.cameraDevice];
        picker.cameraCaptureMode = UIImagePickerControllerCameraCaptureModePhoto;
        picker.allowsEditing = NO;
        picker.showsCameraControls = NO;
        picker.delegate = self;
        picker.cameraOverlayView = [self buildManualCaptureOverlayForPicker:picker];
        self.picker = picker;

        [self.viewController presentViewController:picker
                                         animated:YES
                                       completion:nil];
    });
}

- (void)captureTemplate:(CDVInvokedUrlCommand *)command {
    [self presentManualCameraForCallbackId:command.callbackId
                           captureTemplate:YES
                                continuous:NO
                                 threshold:kDefaultThreshold
                                    minGap:kDefaultMinGap];
}

- (void)captureAndMatch:(CDVInvokedUrlCommand *)command {
    double threshold = [self argDouble:command.arguments index:0 fallback:kDefaultThreshold];
    double minGap = [self argDouble:command.arguments index:1 fallback:kDefaultMinGap];

    [self presentManualCameraForCallbackId:command.callbackId
                           captureTemplate:NO
                                continuous:NO
                                 threshold:threshold
                                    minGap:minGap];
}

- (void)captureAndMatchContinuous:(CDVInvokedUrlCommand *)command {
    double threshold = [self argDouble:command.arguments index:0 fallback:kDefaultThreshold];
    double minGap = [self argDouble:command.arguments index:1 fallback:kDefaultMinGap];

    [self presentManualCameraForCallbackId:command.callbackId
                           captureTemplate:NO
                                continuous:YES
                                 threshold:threshold
                                    minGap:minGap];
}

- (void)showFeedback:(CDVInvokedUrlCommand *)command {
    NSString *message =
            [self argString:command.arguments index:0 fallback:@""];
    BOOL registrationSuccess = NO;

    if (command.arguments.count > 1) {
        id value = command.arguments[1];
        if ([value respondsToSelector:@selector(boolValue)]) {
            registrationSuccess = [value boolValue];
        }
    }

    double delayMs =
            MAX(0.0, [self argDouble:command.arguments index:2 fallback:2000.0]);

    UIImagePickerController *picker = self.picker;

    if (!picker ||
        self.pendingCaptureCallbackId.length == 0 ||
        !self.pendingCaptureContinuous) {
        [self sendError:@"CAMERA_NOT_OPEN"
             callbackId:command.callbackId];
        return;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        UIColor *feedbackColor = registrationSuccess
                ? [UIColor colorWithRed:46.0/255.0
                                  green:125.0/255.0
                                   blue:50.0/255.0
                                  alpha:0.95]
                : [UIColor colorWithRed:198.0/255.0
                                  green:40.0/255.0
                                   blue:40.0/255.0
                                  alpha:0.95];

        self.captureInstructionLabel.backgroundColor = feedbackColor;
        self.captureStatusLabel.backgroundColor = feedbackColor;
        self.captureInstructionLabel.textColor = [UIColor whiteColor];
        self.captureStatusLabel.textColor = [UIColor whiteColor];

        self.captureInstructionLabel.text =
                message.length > 0
                    ? message
                    : (registrationSuccess
                        ? @"Ponto registado com sucesso"
                        : @"Registo não efetuado");

        self.captureStatusLabel.text = registrationSuccess
                ? @"Ponto registado com sucesso"
                : @"Tente novamente";

        dispatch_after(
                dispatch_time(
                        DISPATCH_TIME_NOW,
                        (int64_t)((delayMs / 1000.0) * NSEC_PER_SEC)
                ),
                dispatch_get_main_queue(),
                ^{
                    if (self.picker == picker &&
                        self.pendingCaptureCallbackId.length > 0) {
                        [self rearmManualCaptureWithMessage:
                              @"Posicione o rosto ao centro"];
                    }
                }
        );
    });

    [self sendOK:@{@"success": @YES}
      callbackId:command.callbackId];
}

- (void)closeCamera:(CDVInvokedUrlCommand *)command {
    UIImagePickerController *picker = self.picker;

    self.pendingCaptureCallbackId = nil;
    self.pendingCaptureTemplate = NO;
    self.pendingCaptureContinuous = NO;

    if (!picker) {
        [self clearManualCaptureState];
        [self sendOK:@{@"success": @YES}
          callbackId:command.callbackId];
        return;
    }

    [self finishAndDismissPicker:picker completion:^{
        [self sendOK:@{@"success": @YES}
          callbackId:command.callbackId];
    }];
}

- (void)confirmRegistration:(CDVInvokedUrlCommand *)command {
    NSString *message =
            [self argString:
                    command.arguments
                    index:0
                    fallback:@"Já existe um registo há menos de uma hora. Pretende registar novo ponto na mesma?"];

    UIImagePickerController *picker = self.picker;

    if (!picker ||
        self.pendingCaptureCallbackId.length == 0 ||
        !self.pendingCaptureContinuous) {
        [self sendError:@"CAMERA_NOT_OPEN"
             callbackId:command.callbackId];
        return;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        UIAlertController *alert =
                [UIAlertController
                    alertControllerWithTitle:@"Confirmar registo"
                    message:message
                    preferredStyle:UIAlertControllerStyleAlert];

        [alert addAction:
            [UIAlertAction
                actionWithTitle:@"Não"
                style:UIAlertActionStyleCancel
                handler:^(UIAlertAction *action) {
                    [self sendOK:@{@"confirmed": @NO}
                      callbackId:command.callbackId];
                }]];

        [alert addAction:
            [UIAlertAction
                actionWithTitle:@"Sim"
                style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *action) {
                    [self sendOK:@{@"confirmed": @YES}
                      callbackId:command.callbackId];
                }]];

        [picker presentViewController:alert
                             animated:YES
                           completion:nil];
    });
}

- (void)clearManualCaptureState {
    self.captureOverlayView = nil;
    self.captureInstructionLabel = nil;
    self.captureStatusLabel = nil;
    self.captureCameraButton = nil;
    self.captureShutterButton = nil;
    self.captureProcessing = NO;
}

- (void)finishAndDismissPicker:(UIImagePickerController *)picker
                    completion:(void (^)(void))completion {
    self.picker = nil;
    [self clearManualCaptureState];
    [picker dismissViewControllerAnimated:YES completion:completion];
}

- (void)cancelManualCapture {
    NSString *callbackId = self.pendingCaptureCallbackId;
    BOOL continuous = self.pendingCaptureContinuous;
    BOOL captureTemplate = self.pendingCaptureTemplate;

    self.pendingCaptureCallbackId = nil;
    self.pendingCaptureTemplate = NO;
    self.pendingCaptureContinuous = NO;

    UIImagePickerController *picker = self.picker;

    if (!picker) {
        [self clearManualCaptureState];
        if (callbackId.length > 0) {
            [self sendError:@"CAPTURE_CANCELLED" callbackId:callbackId];
        }
        return;
    }

    [self finishAndDismissPicker:picker completion:^{
        if (callbackId.length == 0) return;

        if (continuous) {
            [self sendOK:@{
                @"success": @YES,
                @"found": @NO,
                @"reason": @"SESSION_CLOSED",
                @"sessionEnded": @YES
            } callbackId:callbackId keepCallback:NO];
        } else if (captureTemplate) {
            [self sendError:@"CAPTURE_CANCELLED" callbackId:callbackId];
        } else {
            [self sendOK:@{
                @"success": @YES,
                @"found": @NO,
                @"reason": @"CANCELLED",
                @"sessionEnded": @NO
            } callbackId:callbackId];
        }
    }];
}

- (void)imagePickerController:(UIImagePickerController *)picker
 didFinishPickingMediaWithInfo:(NSDictionary<UIImagePickerControllerInfoKey,id> *)info {

    UIImage *image = info[UIImagePickerControllerOriginalImage];
    NSString *callbackId = self.pendingCaptureCallbackId;
    double threshold = self.pendingThreshold;
    double minGap = self.pendingMinGap;
    BOOL captureTemplate = self.pendingCaptureTemplate;
    BOOL continuous = self.pendingCaptureContinuous;

    if (callbackId.length == 0) {
        [self rearmManualCaptureWithMessage:@"Tente novamente"];
        return;
    }

    self.captureStatusLabel.text = @"A processar…";

    [self.commandDelegate runInBackground:^{
        NSError *error = nil;
        UIImage *normalized = image ? [self normalizeOrientation:image] : nil;
        NSDictionary *result = nil;

        if (normalized) {
            if (captureTemplate) {
                result = [self protectedTemplateResultForImage:normalized error:&error];
            } else {
                result = [self matchImage:normalized threshold:threshold minGap:minGap error:&error];
            }
        }

        if (!result) {
            NSString *detail = error.localizedDescription ?: @"Unknown error.";
            BOOL recoverable =
                    [detail containsString:@"FACE_TOO_SMALL"] ||
                    [detail containsString:@"NO_FACE"] ||
                    [detail containsString:@"MULTIPLE_FACES"];

            if (recoverable) {
                NSString *friendly =
                        [detail containsString:@"FACE_TOO_SMALL"]
                            ? @"Aproxime-se da câmara"
                            : [detail containsString:@"NO_FACE"]
                                ? @"Rosto não detetado. Tente novamente"
                                : @"Posicione a pessoa principal ao centro";

                if (continuous && !captureTemplate) {
                    NSString *reason =
                            [detail containsString:@"FACE_TOO_SMALL"]
                                ? @"FACE_TOO_SMALL"
                                : [detail containsString:@"NO_FACE"]
                                    ? @"NO_FACE"
                                    : @"MULTIPLE_FACES";

                    [self sendOK:@{
                        @"success": @YES,
                        @"found": @NO,
                        @"employeeId": @"",
                        @"employeeName": @"",
                        @"similarity": @(-1),
                        @"secondSimilarity": @(-1),
                        @"reason": reason,
                        @"captureMode": @"MANUAL_CONTINUOUS",
                        @"sessionEnded": @NO,
                        @"durationMs": @((NSInteger)MAX(0.0, (CACurrentMediaTime() - self.captureStartedAt) * 1000.0))
                    } callbackId:callbackId keepCallback:YES];
                }

                [self rearmManualCaptureWithMessage:friendly];
                return;
            }

            NSString *prefix = captureTemplate
                    ? @"CAPTURE_TEMPLATE_FAILED"
                    : @"CAPTURE_MATCH_FAILED";

            dispatch_async(dispatch_get_main_queue(), ^{
                self.pendingCaptureCallbackId = nil;
                self.pendingCaptureTemplate = NO;
                self.pendingCaptureContinuous = NO;
                [self finishAndDismissPicker:picker completion:^{
                    [self sendError:[self messageWithPrefix:prefix error:error]
                         callbackId:callbackId];
                }];
            });
            return;
        }

        NSMutableDictionary *manualResult = [result mutableCopy];
        manualResult[@"livenessSuccess"] = @NO;
        manualResult[@"livenessMethod"] = @"NONE";
        manualResult[@"livenessSequence"] = @"";
        manualResult[@"livenessReason"] = @"DISABLED";
        manualResult[@"captureMode"] = continuous ? @"MANUAL_CONTINUOUS" : @"MANUAL";
        manualResult[@"sessionEnded"] = @NO;
        manualResult[@"durationMs"] = @((NSInteger)MAX(0.0, (CACurrentMediaTime() - self.captureStartedAt) * 1000.0));

        if (continuous && !captureTemplate) {
            BOOL found = [manualResult[@"found"] boolValue];
            NSString *name = manualResult[@"employeeName"] ?: @"";
            NSString *feedback = found
                    ? (name.length > 0
                        ? [NSString stringWithFormat:@"%@ reconhecido", name]
                        : @"Reconhecido")
                    : @"Não reconhecido";

            [self sendOK:manualResult callbackId:callbackId keepCallback:YES];

            dispatch_async(dispatch_get_main_queue(), ^{
                if (found) {
                    UIColor *waitingColor =
                            [UIColor colorWithRed:21.0/255.0
                                          green:101.0/255.0
                                           blue:192.0/255.0
                                          alpha:0.95];

                    self.captureInstructionLabel.backgroundColor = waitingColor;
                    self.captureStatusLabel.backgroundColor = waitingColor;
                    self.captureInstructionLabel.textColor = [UIColor whiteColor];
                    self.captureStatusLabel.textColor = [UIColor whiteColor];
                    self.captureInstructionLabel.text = feedback;
                    self.captureStatusLabel.text = @"A validar registo…";
                } else {
                    UIColor *feedbackColor =
                            [UIColor colorWithRed:198.0/255.0
                                          green:40.0/255.0
                                           blue:40.0/255.0
                                          alpha:0.95];

                    self.captureInstructionLabel.backgroundColor = feedbackColor;
                    self.captureStatusLabel.backgroundColor = feedbackColor;
                    self.captureInstructionLabel.textColor = [UIColor whiteColor];
                    self.captureStatusLabel.textColor = [UIColor whiteColor];
                    self.captureInstructionLabel.text = feedback;
                    self.captureStatusLabel.text = @"Tente novamente";

                    dispatch_after(
                            dispatch_time(
                                    DISPATCH_TIME_NOW,
                                    (int64_t)(2.0 * NSEC_PER_SEC)
                            ),
                            dispatch_get_main_queue(),
                            ^{
                                if (self.picker == picker &&
                                    self.pendingCaptureCallbackId.length > 0) {
                                    [self rearmManualCaptureWithMessage:
                                          @"Posicione o rosto ao centro"];
                                }
                            }
                    );
                }
            });
            return;
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            self.pendingCaptureCallbackId = nil;
            self.pendingCaptureTemplate = NO;
            self.pendingCaptureContinuous = NO;

            [self finishAndDismissPicker:picker completion:^{
                [self sendOK:manualResult callbackId:callbackId];
            }];
        });
    }];
}

- (void)imagePickerControllerDidCancel:(UIImagePickerController *)picker {
    [self cancelManualCapture];
}

#pragma mark - Cleanup

- (void)clearEmployees:(CDVInvokedUrlCommand *)command {
    [self wipeEmployees];
    [self sendOK:@{@"success": @YES, @"count": @0}
      callbackId:command.callbackId];
}

- (void)dispose:(CDVInvokedUrlCommand *)command {
    [self wipeEmployees];
    [self.protector wipe];
    self.protector = nil;
    self.engine = nil;

    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.picker.presentingViewController) {
            [self.picker dismissViewControllerAnimated:NO completion:nil];
        }
        self.picker = nil;
        self.pendingCaptureCallbackId = nil;
        self.pendingCaptureTemplate = NO;
        self.pendingCaptureContinuous = NO;
        [self clearManualCaptureState];
    });

    [self sendOK:@{@"success": @YES}
      callbackId:command.callbackId];
}

@end
