#ifndef REPOPROMPT_LINUX_ATTACHMENTS_H
#define REPOPROMPT_LINUX_ATTACHMENTS_H

#include <stddef.h>

enum rp_attachment_result {
    RP_ATTACHMENT_INVALID = 0,
    RP_ATTACHMENT_JPEG = 1,
    RP_ATTACHMENT_PNG = 2,
    RP_ATTACHMENT_TOO_LARGE = 3
};

enum rp_attachment_result rp_render_attachment(
    const char *path, const void *input, size_t input_size, int pdf,
    int source_dimension, size_t source_pixels, int output_dimension,
    int flatten_alpha, int quality, void **output, size_t *output_size
);

void rp_free_attachment(void *output);

#endif
