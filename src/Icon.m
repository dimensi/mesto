#import <Cocoa/Cocoa.h>
int main(int argc,char **argv){@autoreleasepool{
    for(int n=16;n<=512;n*=2)for(int m=1;m<=2;m++){
        int side=n*m;
        NSBitmapImageRep *bmp=[[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:side pixelsHigh:side bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSCalibratedRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
        [NSGraphicsContext saveGraphicsState];
        NSGraphicsContext.currentContext=[NSGraphicsContext graphicsContextWithBitmapImageRep:bmp];
        NSAffineTransform *t=NSAffineTransform.transform;[t scaleBy:side/1024.];[t concat];
        NSBezierPath *s=[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(96,96,832,832) xRadius:190 yRadius:190];
        NSGradient *fill=[[NSGradient alloc] initWithStartingColor:[NSColor colorWithSRGBRed:.08 green:.58 blue:.49 alpha:1] endingColor:[NSColor colorWithSRGBRed:.006 green:.23 blue:.245 alpha:1]];
        [fill drawInBezierPath:s angle:-75];
        for(int i=0;i<3;i++){
            [[NSColor colorWithSRGBRed:.66+i*.15 green:.98 blue:.84+i*.06 alpha:1] setFill];
            [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(267+i*179,277,132,206+i*132) xRadius:61 yRadius:61] fill];
        }
        [NSGraphicsContext restoreGraphicsState];
        NSString *f=[NSString stringWithFormat:@"%s/icon_%dx%d%@.png",argv[1],n,n,m==2?@"@2x":@""];
        if(![[bmp representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:f atomically:YES])return 1;
    }
    return 0;
}}
