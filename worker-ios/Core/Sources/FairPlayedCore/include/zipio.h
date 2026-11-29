#pragma once
#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>

// 解包限制：由 Worker 按任务配置传入，防止 Zip Bomb 与资源耗尽。
typedef struct {
    uint32_t max_entries;        // 条目数量上限
    uint64_t max_total_bytes;    // 解压后总字节上限
    uint64_t max_entry_bytes;    // 单条目解压后字节上限
    uint32_t max_ratio;          // 单条目最大压缩比（解压后/压缩后）
    uint32_t max_path_len;       // 相对路径长度上限
} zip_limits_t;

zip_limits_t zip_default_limits(void);

int zip_extract_all_ex(const char *zip_path, const char *dest_dir,
                       const zip_limits_t *limits, char *err, size_t errlen);

int zip_extract_all(const char *zip_path, const char *dest_dir, char *err, size_t errlen);

int zip_create_from_dir(const char *src_dir, const char *zip_path, char *err, size_t errlen);
