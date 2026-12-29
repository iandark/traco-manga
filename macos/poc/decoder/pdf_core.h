#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct Pdf Pdf;
Pdf *pdf_open(const uint8_t *data, size_t len);
size_t pdf_pages(const Pdf *pdf);
bool pdf_render(const Pdf *pdf, size_t index, float max_width, float max_height, void *context,
                void (*done)(void *context, const uint8_t *rgba, size_t width, size_t height));
void pdf_close(Pdf *pdf);
