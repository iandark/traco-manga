// The C interface of PDFCore/src/lib.rs, which documents it.
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct Pdf Pdf;
Pdf *_Nullable pdf_open(int file, size_t size, bool *_Nonnull password);
size_t pdf_pages(const Pdf *_Nonnull pdf);
bool pdf_render(const Pdf *_Nonnull pdf, size_t index, float max_width, float max_height, void *_Nullable context,
                void (*_Nonnull done)(void *_Nullable context, const uint8_t *_Nonnull rgba, size_t width, size_t height));
void pdf_close(Pdf *_Nonnull pdf);
