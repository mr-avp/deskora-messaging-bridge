#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>

#include <algorithm>
#include <cerrno>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <vector>
#include <fcntl.h>
#include <sys/resource.h>
#include <unistd.h>
#include <zlib.h>
#include <rlottie.h>
#include <webp/demux.h>

namespace {
constexpr int inputLimit = 512 * 1024;
constexpr int jsonLimit = 1024 * 1024;
constexpr int gifLimit = 2 * 1024 * 1024;
constexpr int maxDimension = 512;
constexpr int gifDimension = 256;
constexpr int maxMilliseconds = 3000;
constexpr int maxFrames = 180;

bool restrictResource(int resource, rlim_t maximum) {
    const struct rlimit limit = {maximum, maximum};
    return setrlimit(resource, &limit) == 0;
}

bool addFrame(CGImageDestinationRef destination, const uint8_t *pixels, size_t width, size_t height,
              CGBitmapInfo bitmap, double seconds) {
    @autoreleasepool {
        NSData *bytes = [NSData dataWithBytes:pixels length:width * height * 4];
        CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)bytes);
        CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGImageRef image = CGImageCreate(width, height, 8, 32, width * 4, space, bitmap,
                                         provider, nullptr, false, kCGRenderingIntentDefault);
        CGColorSpaceRelease(space);
        CGDataProviderRelease(provider);
        if (!image) return false;
        NSDictionary *properties = @{
            (__bridge NSString *)kCGImagePropertyGIFDictionary: @{
                (__bridge NSString *)kCGImagePropertyGIFDelayTime: @(seconds),
                (__bridge NSString *)kCGImagePropertyGIFUnclampedDelayTime: @(seconds)
            }
        };
        if (std::max(width, height) > gifDimension) {
            const double scale = double(gifDimension) / std::max(width, height);
            width = std::max(1LL, std::llround(width * scale));
            height = std::max(1LL, std::llround(height * scale));
            CGColorSpaceRef rgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
            CGContextRef context = CGBitmapContextCreate(nullptr, width, height, 8, width * 4, rgb,
                                                         kCGImageAlphaPremultipliedLast);
            CGColorSpaceRelease(rgb);
            if (!context) { CGImageRelease(image); return false; }
            CGContextDrawImage(context, CGRectMake(0, 0, width, height), image);
            CGImageRelease(image);
            image = CGBitmapContextCreateImage(context);
            CGContextRelease(context);
            if (!image) return false;
        }
        CGImageDestinationAddImage(destination, image, (__bridge CFDictionaryRef)properties);
        CGImageRelease(image);
        return true;
    }
}

class GIF {
public:
    GIF(size_t count, unsigned loopCount)
        : data([NSMutableData data]),
          destination(CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data,
                                                       CFSTR("com.compuserve.gif"), count, nullptr)) {
        if (!destination) return;
        NSDictionary *properties = @{
            (__bridge NSString *)kCGImagePropertyGIFDictionary: @{
                (__bridge NSString *)kCGImagePropertyGIFLoopCount: @(loopCount)
            }
        };
        CGImageDestinationSetProperties(destination, (__bridge CFDictionaryRef)properties);
    }
    GIF(const GIF &) = delete;
    ~GIF() { if (destination) CFRelease(destination); }
    bool save(NSURL *url) {
        if (!CGImageDestinationFinalize(destination) || !data.length || data.length > gifLimit) return false;
        const int file = open(url.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
        if (file < 0) return false;
        const auto *bytes = static_cast<const uint8_t *>(data.bytes);
        size_t remaining = data.length;
        while (remaining) {
            const ssize_t written = write(file, bytes, remaining);
            if (written < 0 && errno == EINTR) continue;
            if (written <= 0) break;
            bytes += written;
            remaining -= written;
        }
        return close(file) == 0 && !remaining;
    }

private:
    NSMutableData *data;
public:
    CGImageDestinationRef destination;
};

bool renderWebP(NSData *bytes, NSURL *output) {
    WebPData webp = {static_cast<const uint8_t *>(bytes.bytes), bytes.length};
    std::unique_ptr<WebPDemuxer, decltype(&WebPDemuxDelete)> demux(WebPDemux(&webp), WebPDemuxDelete);
    if (!demux) return false;
    const auto flags = WebPDemuxGetI(demux.get(), WEBP_FF_FORMAT_FLAGS);
    const auto width = WebPDemuxGetI(demux.get(), WEBP_FF_CANVAS_WIDTH);
    const auto height = WebPDemuxGetI(demux.get(), WEBP_FF_CANVAS_HEIGHT);
    const auto count = WebPDemuxGetI(demux.get(), WEBP_FF_FRAME_COUNT);
    if (!(flags & ANIMATION_FLAG) || !width || width > maxDimension || !height || height > maxDimension ||
        !count || count > maxFrames) return false;
    WebPIterator frame;
    if (!WebPDemuxGetFrame(demux.get(), 1, &frame)) return false;
    int total = 0;
    bool valid = true;
    do {
        if (!frame.complete || frame.duration <= 0 || frame.duration > maxMilliseconds - total) {
            valid = false;
            break;
        }
        total += frame.duration;
    } while (WebPDemuxNextFrame(&frame));
    WebPDemuxReleaseIterator(&frame);
    if (!valid) return false;

    const auto loops = WebPDemuxGetI(demux.get(), WEBP_FF_LOOP_COUNT);
    std::unique_ptr<WebPAnimDecoder, decltype(&WebPAnimDecoderDelete)> decoder(
        WebPAnimDecoderNew(&webp, nullptr), WebPAnimDecoderDelete);
    GIF gif(count, loops);
    if (!decoder || !gif.destination) return false;
    int previous = 0;
    for (unsigned index = 0; index < count; ++index) {
        uint8_t *pixels = nullptr;
        int timestamp = 0;
        if (!WebPAnimDecoderGetNext(decoder.get(), &pixels, &timestamp) ||
            !addFrame(gif.destination, pixels, width, height, kCGImageAlphaLast,
                      (timestamp - previous) / 1000.0)) return false;
        previous = timestamp;
    }
    return gif.save(output);
}

NSData *inflateTGS(NSData *bytes) {
    if (bytes.length < 2) return nil;
    const auto *header = static_cast<const uint8_t *>(bytes.bytes);
    if (header[0] != 0x1f || header[1] != 0x8b) return nil;
    NSMutableData *json = [NSMutableData dataWithLength:jsonLimit + 1];
    z_stream stream{};
    stream.next_in = const_cast<Bytef *>(header);
    stream.avail_in = static_cast<uInt>(bytes.length);
    stream.next_out = static_cast<Bytef *>(json.mutableBytes);
    stream.avail_out = static_cast<uInt>(json.length);
    if (inflateInit2(&stream, 16 + MAX_WBITS) != Z_OK) return nil;
    const int result = inflate(&stream, Z_FINISH);
    inflateEnd(&stream);
    if (result != Z_STREAM_END || stream.avail_in || stream.total_out > jsonLimit) return nil;
    json.length = stream.total_out;
    return json;
}

bool boundedVectorJSON(id value, int depth, int &nodes) {
    if (depth > 48 || ++nodes > 60000) return false;
    if ([value isKindOfClass:NSDictionary.class]) {
        NSDictionary *object = value;
        if ([object[@"x"] isKindOfClass:NSString.class]) return false; // expression
        for (NSString *key in object) {
            if (!boundedVectorJSON(object[key], depth + 1, nodes)) return false;
        }
    } else if ([value isKindOfClass:NSArray.class]) {
        for (id child in value) {
            if (!boundedVectorJSON(child, depth + 1, nodes)) return false;
        }
    } else if ([value isKindOfClass:NSNumber.class]) {
        const double number = [value doubleValue];
        if (!std::isfinite(number) || std::abs(number) > 1000000) return false;
    }
    return true;
}

bool vectorLayers(id layers) {
    if (![layers isKindOfClass:NSArray.class]) return false;
    for (id layer in layers) {
        if (![layer isKindOfClass:NSDictionary.class]) return false;
        id type = layer[@"ty"];
        if (![type isKindOfClass:NSNumber.class]) return false;
        switch ([type intValue]) {
            case 0: case 1: case 3: case 4: break; // precomp, solid, null, shape
            default: return false;
        }
    }
    return true;
}

bool renderTGS(NSData *bytes, NSURL *output, bool &unsupported) {
    NSData *json = inflateTGS(bytes);
    if (!json) return false;
    id object = [NSJSONSerialization JSONObjectWithData:json options:0 error:nil];
    if (![object isKindOfClass:NSDictionary.class]) return false;
    NSDictionary *root = object;
    int nodes = 0;
    if (!boundedVectorJSON(root, 0, nodes) || !vectorLayers(root[@"layers"]) || root[@"fonts"] || root[@"chars"])
        { unsupported = true; return false; }
    id assets = root[@"assets"];
    if (assets && ![assets isKindOfClass:NSArray.class]) return false;
    for (id asset in assets) {
        if (![asset isKindOfClass:NSDictionary.class] || asset[@"p"] || asset[@"u"] || asset[@"e"] ||
            !vectorLayers(asset[@"layers"])) { unsupported = true; return false; }
    }
    for (NSString *key in @[@"w", @"h", @"ip", @"op", @"fr"]) {
        if (![root[key] isKindOfClass:NSNumber.class]) return false;
    }
    const double width = [root[@"w"] doubleValue], height = [root[@"h"] doubleValue];
    const double start = [root[@"ip"] doubleValue], end = [root[@"op"] doubleValue], fps = [root[@"fr"] doubleValue];
    if (width < 1 || width > maxDimension || height < 1 || height > maxDimension ||
        std::floor(width) != width || std::floor(height) != height ||
        start < 0 || end <= start || fps < 1 || fps > 60 || (end - start) / fps > 3) return false;

    auto animation = rlottie::Animation::loadFromData(std::string(static_cast<const char *>(json.bytes), json.length),
                                                      "sticker", "", false);
    if (!animation) return false;
    // rlottie includes the out-point in totalFrame(). Lottie displays [ip, op).
    const auto frames = static_cast<size_t>(std::ceil(end - start));
    const double decodedRate = animation->frameRate();
    // rlottie stores the JSON double as float. Exact double equality rejects
    // valid fractional rates (e.g. 29.97); accept only that precise narrowing.
    if (!frames || frames > maxFrames || frames > animation->totalFrame() ||
        !std::isfinite(decodedRate) || decodedRate != static_cast<double>(static_cast<float>(fps))) return false;
    const double rate = fps; // Preserve source timing rather than accumulating float error.
    const double scale = std::min(1.0, gifDimension / std::max(width, height));
    const size_t w = std::max(1LL, std::llround(width * scale)), h = std::max(1LL, std::llround(height * scale));
    const size_t stride = rate > 30 ? 2 : 1;
    GIF gif((frames + stride - 1) / stride, 0);
    if (!gif.destination) return false;
    std::vector<uint32_t> pixels(w * h);
    for (size_t index = 0; index < frames; index += stride) {
        std::fill(pixels.begin(), pixels.end(), 0);
        animation->renderSync(index, rlottie::Surface(pixels.data(), w, h, w * 4));
        // Quantize cumulative time so rounding errors do not build up at 30 fps.
        const auto begin = std::lround(index * 100 / rate);
        const auto finish = std::lround(std::min(end - start, double(index + stride)) * 100 / rate);
        if (!addFrame(gif.destination, reinterpret_cast<uint8_t *>(pixels.data()), w, h,
                      kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst, (finish - begin) / 100.0))
            return false;
    }
    return gif.save(output);
}

// High-detail VP9 stickers can exceed the 2 MiB GIF cap at 256px. Bound
// WebM raster size before palette expansion; retain timing and alpha.
void renderWebM(const char *ffmpeg, const char *input, const char *output) {
    const char *args[] = {
        ffmpeg, "-nostdin", "-v", "error", "-xerror", "-max_alloc", "33554432",
        "-filter_complex_threads", "1", "-threads", "1", "-max_pixels", "262144",
        "-protocol_whitelist", "file", "-f", "matroska", "-c:v", "libvpx-vp9", "-i", input,
        "-filter_complex", "[0:v:0]setpts=PTS-STARTPTS,trim=duration=3,fps=30,"
        "scale=w='min(128,iw)':h='min(128,ih)':force_original_aspect_ratio=decrease,format=rgba,"
        "split[a][b];[a]palettegen=stats_mode=single[p];[b][p]paletteuse=new=1:alpha_threshold=128[out]",
        "-map", "[out]", "-map_metadata", "-1", "-an", "-sn", "-dn", "-t", "3", "-frames:v", "90",
        "-threads", "1", "-c:v", "gif", "-loop", "0", "-f", "gif", "-n", output, nullptr
    };
    execv(ffmpeg, const_cast<char *const *>(args));
}
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 5 || !restrictResource(RLIMIT_FSIZE, gifLimit) ||
            !restrictResource(RLIMIT_CPU, 6) || !restrictResource(RLIMIT_CORE, 0)) return 1;
        NSURL *input = [NSURL fileURLWithFileSystemRepresentation:argv[2] isDirectory:NO relativeToURL:nil];
        NSURL *output = [NSURL fileURLWithFileSystemRepresentation:argv[3] isDirectory:NO relativeToURL:nil];
        NSFileHandle *handle = [NSFileHandle fileHandleForReadingFromURL:input error:nil];
        NSData *bytes = [handle readDataUpToLength:inputLimit + 1 error:nil];
        if (!bytes.length || bytes.length > inputLimit) return 1;
        if (std::strcmp(argv[1], "webm") == 0) {
            if (bytes.length < 4 || std::memcmp(bytes.bytes, "\x1a\x45\xdf\xa3", 4) != 0) return 1;
            renderWebM(argv[4], argv[2], argv[3]);
            return 1;
        }
        if (std::strcmp(argv[1], "webp") == 0) return renderWebP(bytes, output) ? 0 : 1;
        if (std::strcmp(argv[1], "tgs") == 0) {
            bool unsupported = false;
            const bool rendered = renderTGS(bytes, output, unsupported);
            return rendered ? 0 : (unsupported ? 2 : 1);
        }
        return 1;
    }
}
