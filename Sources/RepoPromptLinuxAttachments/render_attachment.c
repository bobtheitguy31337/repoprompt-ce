#include "RepoPromptLinuxAttachments.h"

#include <pthread.h>
#include <stdint.h>
#include <string.h>
#include <vips/vips.h>

static pthread_once_t initialize_once = PTHREAD_ONCE_INIT;
static int initialized;

static void initialize_vips(void) {
    initialized = VIPS_INIT("RepoPromptServer") == 0;
    if (initialized) {
        // Buffer sources borrow their bytes for the duration of a render.
        vips_cache_set_max(0);
    }
}

static int is_raster_loader(const char *loader) {
    if (!loader) {
        return 0;
    }
    const char *const prefixes[] = {
        "VipsForeignLoadJpeg", "VipsForeignLoadPng", "VipsForeignLoadWebp",
        "VipsForeignLoadNsgif", "VipsForeignLoadTiff", "VipsForeignLoadHeif"
    };
    for (size_t i = 0; i < sizeof(prefixes) / sizeof(prefixes[0]); ++i) {
        if (strncmp(loader, prefixes[i], strlen(prefixes[i])) == 0) {
            return 1;
        }
    }
    return 0;
}

static uint32_t little_endian_32(const unsigned char *bytes) {
    return (uint32_t) bytes[0] | (uint32_t) bytes[1] << 8 |
           (uint32_t) bytes[2] << 16 | (uint32_t) bytes[3] << 24;
}

static int bmp_dimensions(const unsigned char *bytes, size_t count, int64_t *width, int64_t *height) {
    if (count < 26 || bytes[0] != 'B' || bytes[1] != 'M') {
        return 0;
    }
    const uint32_t header = little_endian_32(bytes + 14);
    if (header == 12) {
        *width = bytes[18] | bytes[19] << 8;
        *height = bytes[20] | bytes[21] << 8;
    } else {
        *width = (int32_t) little_endian_32(bytes + 18);
        *height = (int32_t) little_endian_32(bytes + 22);
        if (*height < 0) *height = -*height;
    }
    return *width > 0 && *height > 0;
}

enum rp_attachment_result rp_render_attachment(
    const char *path, const void *input, size_t input_size, int pdf,
    int source_dimension, size_t source_pixels, int output_dimension,
    int flatten_alpha, int quality, void **output, size_t *output_size
) {
    *output = NULL;
    *output_size = 0;
    pthread_once(&initialize_once, initialize_vips);
    if (!initialized) {
        return RP_ATTACHMENT_INVALID;
    }

    VipsSource *source = path
        ? vips_source_new_from_file(path)
        : vips_source_new_from_memory(input, input_size);
    VipsImage *image = NULL;
    VipsImage *thumbnail = NULL;
    VipsImage *opaque = NULL;
    VipsArrayDouble *white = NULL;
    enum rp_attachment_result result = RP_ATTACHMENT_INVALID;
    if (!source) {
        goto done;
    }

    const char *loader = vips_foreign_find_load_source(source);
    if (!path && !pdf && input) {
        int64_t bmp_width, bmp_height;
        if (bmp_dimensions(input, input_size, &bmp_width, &bmp_height)) {
            if (bmp_width > source_dimension || bmp_height > source_dimension ||
                (size_t) bmp_width > source_pixels / (size_t) bmp_height) {
                result = RP_ATTACHMENT_TOO_LARGE;
                goto done;
            }
            if (vips_magickload_buffer((void *) input, input_size, &image, NULL) != 0) {
                goto done;
            }
        }
    }
    if (!image) {
        if (!loader || (pdf
            ? strncmp(loader, "VipsForeignLoadPdf", strlen("VipsForeignLoadPdf")) != 0
            : !is_raster_loader(loader))) {
            goto done;
        }
        image = vips_image_new_from_source(source, "", "access", VIPS_ACCESS_SEQUENTIAL,
                                          "fail_on", VIPS_FAIL_ON_ERROR, NULL);
        if (!image) {
            goto done;
        }
    }
    const int width = vips_image_get_width(image);
    const int height = vips_image_get_height(image);
    if (width <= 0 || height <= 0) {
        goto done;
    }
    if (width > source_dimension || height > source_dimension ||
        (size_t) width > source_pixels / (size_t) height) {
        result = RP_ATTACHMENT_TOO_LARGE;
        goto done;
    }

    if (vips_thumbnail_image(image, &thumbnail, output_dimension,
                             "height", output_dimension, "size", VIPS_SIZE_DOWN, NULL) != 0) {
        goto done;
    }
    VipsImage *encoded = thumbnail;
    if (flatten_alpha && vips_image_hasalpha(thumbnail)) {
        const double background[] = {255.0};
        white = vips_array_double_new(background, 1);
        if (vips_flatten(thumbnail, &opaque, "background", white, NULL) != 0) {
            goto done;
        }
        encoded = opaque;
    }
    if (!flatten_alpha && vips_image_hasalpha(encoded)) {
        if (vips_pngsave_buffer(encoded, output, output_size, "strip", TRUE, NULL) == 0) {
            result = RP_ATTACHMENT_PNG;
        }
    } else if (vips_jpegsave_buffer(encoded, output, output_size, "Q", quality, "strip", TRUE, NULL) == 0) {
        result = RP_ATTACHMENT_JPEG;
    }

done:
    if (white) vips_area_unref(VIPS_AREA(white));
    VIPS_UNREF(opaque);
    VIPS_UNREF(thumbnail);
    VIPS_UNREF(image);
    VIPS_UNREF(source);
    if (result != RP_ATTACHMENT_PNG && result != RP_ATTACHMENT_JPEG) {
        g_free(*output);
        *output = NULL;
        *output_size = 0;
    }
    vips_error_clear();
    return result;
}

void rp_free_attachment(void *output) {
    g_free(output);
}
