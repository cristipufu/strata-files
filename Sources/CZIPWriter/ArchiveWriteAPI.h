/* The macOS SDK ships libarchive.2 without headers. Only the writer belongs in the
 * app. Archive parsing stays in the sandboxed worker.
 * Public ABI from libarchive 3.7.4 archive.h and archive_entry.h, see THIRD_PARTY_NOTICES.md. */
#include <sys/types.h>
#include <sys/stat.h>

struct archive;
struct archive_entry;
struct archive *archive_write_new(void);
int archive_write_set_format_zip(struct archive *);
int archive_write_set_format_option(struct archive *, const char *, const char *, const char *);
int archive_write_set_passphrase(struct archive *, const char *);
int archive_write_open_fd(struct archive *, int);
int archive_write_header(struct archive *, struct archive_entry *);
ssize_t archive_write_data(struct archive *, const void *, size_t);
int archive_write_finish_entry(struct archive *);
int archive_write_close(struct archive *);
int archive_write_fail(struct archive *);
int archive_write_free(struct archive *);
int archive_errno(struct archive *);
struct archive_entry *archive_entry_new(void);
void archive_entry_free(struct archive_entry *);
void archive_entry_copy_pathname(struct archive_entry *, const char *);
void archive_entry_copy_stat(struct archive_entry *, const struct stat *);
void archive_entry_copy_symlink(struct archive_entry *, const char *);
