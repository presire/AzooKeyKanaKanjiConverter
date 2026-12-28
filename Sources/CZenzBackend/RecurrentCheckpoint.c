#include "AZKRecurrentCheckpoint.h"
#include <math.h>
#include <string.h>

// [Hazkey Community Patch]
// Apple / aarch64 限定をやめ、リトルエンディアンと _Float16 が使える環境で圧縮する
#if defined(__BYTE_ORDER__) && defined(__ORDER_LITTLE_ENDIAN__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__ \
    && defined(__FLT16_MANT_DIG__)
#define AZK_RWKV7_INT4_SUPPORTED 1
#else
#define AZK_RWKV7_INT4_SUPPORTED 0
#endif

// This is the recurrent memory layout of Nagamochi v1 in the pinned llama.cpp
// backend. Keep unknown layouts in their native format.
enum {
    INT4_MAGIC = 0x344b5a41, // AZK4
    INT4_VERSION = 1,
    STATE_MAGIC = 0xaf143cd8,
    STATE_HEADER_BYTES = 28,
    TENSOR_HEADER_BYTES = 12,
    LAYERS = 12,
    SHIFT_VALUES = 1536,
    STATE_VALUES = 49152,
    BLOCK_VALUES = 32,
    BLOCK_BYTES = 2 + BLOCK_VALUES / 2,
    NATIVE_BYTES = STATE_HEADER_BYTES + LAYERS * (2 * TENSOR_HEADER_BYTES + 4 * (SHIFT_VALUES + STATE_VALUES)),
    INT4_BYTES = 8 + STATE_HEADER_BYTES + LAYERS * (2 * TENSOR_HEADER_BYTES + (SHIFT_VALUES + STATE_VALUES) / BLOCK_VALUES * BLOCK_BYTES),
};

static uint32_t read_u32(const uint8_t *source) {
    uint32_t value;
    memcpy(&value, source, sizeof(value));
    return value;
}

size_t azk_rwkv7_int4_size(size_t native_size) {
#if AZK_RWKV7_INT4_SUPPORTED
    return native_size == NATIVE_BYTES ? INT4_BYTES : 0;
#else
    (void)native_size;
    return 0;
#endif
}

bool azk_rwkv7_is_int4(const uint8_t *input, size_t size) {
    return input && size >= 4 && read_u32(input) == INT4_MAGIC;
}

size_t azk_rwkv7_native_size(const uint8_t *input, size_t size) {
    return size == INT4_BYTES && azk_rwkv7_is_int4(input, size)
        && read_u32(input + 4) == INT4_VERSION ? NATIVE_BYTES : 0;
}

#if AZK_RWKV7_INT4_SUPPORTED
static bool valid_state_header(const uint8_t *input) {
    return read_u32(input) == STATE_MAGIC && read_u32(input + 8) == 1
        && read_u32(input + 16) == 0 && read_u32(input + 20) == 0
        && read_u32(input + 24) == LAYERS;
}

static bool valid_tensor_header(const uint8_t *input, size_t values) {
    uint64_t bytes;
    memcpy(&bytes, input + 4, sizeof(bytes));
    return read_u32(input) == 0 && bytes == values * sizeof(float);
}

static bool pack_block(const uint8_t *input, uint8_t *output) {
    float values[BLOCK_VALUES];
    memcpy(values, input, sizeof(values));
    float max = 0;
    for (size_t i = 0; i < BLOCK_VALUES; i++) {
        if (!isfinite(values[i])) return false;
        max = fmaxf(max, fabsf(values[i]));
    }
    const _Float16 packed_scale = (_Float16)(max / 7.0f);
    const float scale = (float)packed_scale;
    if (!isfinite(scale)) return false;
    memcpy(output, &packed_scale, sizeof(packed_scale));
    const float inverse_scale = scale > 0 ? 1.0f / scale : 0;
    for (size_t i = 0; i < BLOCK_VALUES; i += 2) {
        const int low = (int)roundf(fminf(7, fmaxf(-7, inverse_scale * values[i]))) + 8;
        const int high = (int)roundf(fminf(7, fmaxf(-7, inverse_scale * values[i + 1]))) + 8;
        output[2 + i / 2] = (uint8_t)(low | (high << 4));
    }
    return true;
}

static bool unpack_block(const uint8_t *input, uint8_t *output) {
    _Float16 packed_scale;
    memcpy(&packed_scale, input, sizeof(packed_scale));
    const float scale = (float)packed_scale;
    if (!isfinite(scale) || scale < 0) return false;
    float values[BLOCK_VALUES];
    for (size_t i = 0; i < BLOCK_VALUES; i += 2) {
        const uint8_t packed = input[2 + i / 2];
        values[i] = ((int)(packed & 15) - 8) * scale;
        values[i + 1] = ((int)(packed >> 4) - 8) * scale;
    }
    memcpy(output, values, sizeof(values));
    return true;
}
#endif

bool azk_rwkv7_pack_int4(const uint8_t *input, size_t size, uint8_t *output, size_t capacity) {
#if AZK_RWKV7_INT4_SUPPORTED
    if (!input || !output || size != NATIVE_BYTES || capacity != INT4_BYTES || !valid_state_header(input)) {
        return false;
    }
    const uint32_t header[] = { INT4_MAGIC, INT4_VERSION };
    memcpy(output, header, sizeof(header));
    output += sizeof(header);
    memcpy(output, input, STATE_HEADER_BYTES);
    input += STATE_HEADER_BYTES;
    output += STATE_HEADER_BYTES;
    for (size_t tensor = 0; tensor < 2 * LAYERS; tensor++) {
        const size_t values = tensor < LAYERS ? SHIFT_VALUES : STATE_VALUES;
        if (!valid_tensor_header(input, values)) return false;
        memcpy(output, input, TENSOR_HEADER_BYTES);
        input += TENSOR_HEADER_BYTES;
        output += TENSOR_HEADER_BYTES;
        for (size_t i = 0; i < values; i += BLOCK_VALUES) {
            if (!pack_block(input, output)) return false;
            input += BLOCK_VALUES * sizeof(float);
            output += BLOCK_BYTES;
        }
    }
    return true;
#else
    return false;
#endif
}

bool azk_rwkv7_unpack_int4(const uint8_t *input, size_t size, uint8_t *output, size_t capacity) {
#if AZK_RWKV7_INT4_SUPPORTED
    if (!output || capacity != NATIVE_BYTES || azk_rwkv7_native_size(input, size) != capacity) return false;
    input += 8;
    if (!valid_state_header(input)) return false;
    memcpy(output, input, STATE_HEADER_BYTES);
    input += STATE_HEADER_BYTES;
    output += STATE_HEADER_BYTES;
    for (size_t tensor = 0; tensor < 2 * LAYERS; tensor++) {
        const size_t values = tensor < LAYERS ? SHIFT_VALUES : STATE_VALUES;
        if (!valid_tensor_header(input, values)) return false;
        memcpy(output, input, TENSOR_HEADER_BYTES);
        input += TENSOR_HEADER_BYTES;
        output += TENSOR_HEADER_BYTES;
        for (size_t i = 0; i < values; i += BLOCK_VALUES) {
            if (!unpack_block(input, output)) return false;
            input += BLOCK_BYTES;
            output += BLOCK_VALUES * sizeof(float);
        }
    }
    return true;
#else
    return false;
#endif
}
