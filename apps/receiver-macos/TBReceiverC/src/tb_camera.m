#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <ImageIO/ImageIO.h>
#include "tb_camera.h"
#include "return_link.h"
#include "proto.h"

@interface TBCamera : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate>
@property(nonatomic) struct tb_return_link *link;
@property(nonatomic, strong) AVCaptureSession *session;
@property(nonatomic, strong) CIContext *context;
@property(nonatomic) NSTimeInterval lastFrame;
- (void)startOnQueue:(dispatch_queue_t)queue;
@end

@implementation TBCamera

- (void)startOnQueue:(dispatch_queue_t)queue {
    AVCaptureDevice *device = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo];
    if (!device) return;
    AVCaptureDeviceInput *input = [AVCaptureDeviceInput deviceInputWithDevice:device error:NULL];
    if (!input) return;

    AVCaptureSession *session = [AVCaptureSession new];
    AVCaptureVideoDataOutput *output = [AVCaptureVideoDataOutput new];
    output.alwaysDiscardsLateVideoFrames = YES;
    if (![session canAddInput:input] || ![session canAddOutput:output]) return;
    [session addInput:input];
    [session addOutput:output];
    if ([session canSetSessionPreset:AVCaptureSessionPreset640x480]) {
        session.sessionPreset = AVCaptureSessionPreset640x480;
    }
    [output setSampleBufferDelegate:self queue:queue];
    self.context = [CIContext context];
    self.session = session;
    [session startRunning];
}

- (void)captureOutput:(AVCaptureOutput *)output didOutputSampleBuffer:(CMSampleBufferRef)sample
       fromConnection:(AVCaptureConnection *)connection {
    (void)output;
    (void)connection;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (!self.link || now - self.lastFrame < 1.0 / 15.0) return;
    self.lastFrame = now;
    CVImageBufferRef buffer = CMSampleBufferGetImageBuffer(sample);
    if (!buffer) return;
    CIImage *image = [CIImage imageWithCVPixelBuffer:buffer];
    CGFloat scale = MAX(640 / CGRectGetWidth(image.extent), 480 / CGRectGetHeight(image.extent));
    image = [image imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];
    image = [image imageByCroppingToRect:CGRectMake(
        floor(CGRectGetMidX(image.extent) - 320), floor(CGRectGetMidY(image.extent) - 240), 640, 480)];
    CGColorSpaceRef colors = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    NSData *jpeg = [self.context JPEGRepresentationOfImage:image colorSpace:colors
                                                  options:@{ (id)kCGImageDestinationLossyCompressionQuality: @0.6 }];
    CGColorSpaceRelease(colors);
    if (jpeg.length <= TB_CAMERA_FRAME_MAX) tb_return_send_camera(self.link, jpeg.bytes, jpeg.length);
}

@end

void tb_camera_set_link(struct tb_return_link *link) {
    // All capture work and link access take place on one queue. Teardown drains
    // callbacks before the session frees the return link.
    static TBCamera *camera;
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    static struct tb_return_link *requested;
    if (requested == link) return;
    requested = link;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("com.mattiaippoliti.idisplay.receiver.camera", DISPATCH_QUEUE_SERIAL);
    });

    if (link) {
        TBCamera *next = [TBCamera new];
        camera = next;
        dispatch_async(queue, ^{
            next.link = link;
            AVAuthorizationStatus status = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
            if (status == AVAuthorizationStatusAuthorized) [next startOnQueue:queue];
            if (status == AVAuthorizationStatusNotDetermined) {
                [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL granted) {
                    dispatch_async(queue, ^{
                        if (granted && next.link) [next startOnQueue:queue];
                    });
                }];
            }
        });
    } else {
        TBCamera *current = camera;
        camera = nil;
        dispatch_sync(queue, ^{
            struct tb_return_link *outgoing = current.link;
            current.link = NULL;
            [current.session stopRunning];
            tb_return_clear_camera(outgoing);
        });
    }
}
