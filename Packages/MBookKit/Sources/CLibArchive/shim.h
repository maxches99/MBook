// Системный libarchive: библиотека есть и в iOS, и в macOS SDK (usr/lib/libarchive.tbd),
// а заголовка archive.h в них нет. Объявляем ровно то подмножество, которым пользуемся, —
// сигнатуры как в archive.h / archive_entry.h libarchive 3.x.
#ifndef MBOOK_LIBARCHIVE_SHIM_H
#define MBOOK_LIBARCHIVE_SHIM_H

#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

struct archive;
struct archive_entry;

#define ARCHIVE_EOF 1
#define ARCHIVE_OK 0
#define ARCHIVE_RETRY (-10)
#define ARCHIVE_WARN (-20)
#define ARCHIVE_FAILED (-25)
#define ARCHIVE_FATAL (-30)

#define AE_IFREG 0100000
#define AE_IFDIR 0040000

// Чтение.
struct archive *archive_read_new(void);
int archive_read_support_filter_all(struct archive *);
int archive_read_support_format_rar(struct archive *);
int archive_read_support_format_rar5(struct archive *);
int archive_read_support_format_7zip(struct archive *);
int archive_read_support_format_tar(struct archive *);
// Словари (ADR-086): ZIP читается потоком с диска, как и остальные.
int archive_read_support_format_zip(struct archive *);
int archive_read_open_filename(struct archive *, const char *filename, size_t block_size);
int archive_read_open_memory(struct archive *, const void *buffer, size_t size);
int archive_read_next_header(struct archive *, struct archive_entry **);
ssize_t archive_read_data(struct archive *, void *buffer, size_t size);
int archive_read_data_skip(struct archive *);
int archive_read_free(struct archive *);
const char *archive_error_string(struct archive *);

const char *archive_entry_pathname(struct archive_entry *);
const char *archive_entry_pathname_utf8(struct archive_entry *);
int64_t archive_entry_size(struct archive_entry *);
mode_t archive_entry_filetype(struct archive_entry *);
int archive_entry_is_encrypted(struct archive_entry *);

// Запись — для тестов: 7z и tar libarchive собирает сам.
struct archive *archive_write_new(void);
int archive_write_set_format_7zip(struct archive *);
int archive_write_set_format_ustar(struct archive *);
int archive_write_open_memory(struct archive *, void *buffer, size_t size, size_t *used);
int archive_write_header(struct archive *, struct archive_entry *);
ssize_t archive_write_data(struct archive *, const void *buffer, size_t size);
int archive_write_close(struct archive *);
int archive_write_free(struct archive *);

struct archive_entry *archive_entry_new(void);
void archive_entry_free(struct archive_entry *);
void archive_entry_set_pathname_utf8(struct archive_entry *, const char *);
void archive_entry_set_size(struct archive_entry *, int64_t);
void archive_entry_set_filetype(struct archive_entry *, unsigned int);
void archive_entry_set_perm(struct archive_entry *, mode_t);

#endif
