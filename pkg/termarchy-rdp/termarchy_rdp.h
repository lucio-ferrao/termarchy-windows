/*
 * Termarchy: a interface da termarchy-rdp.dll (termarchy_rdp.c), que src/apprt/win32/rdp.zig carrega
 * com LoadLibraryW e declara de novo do seu lado. Mudar uma assinatura aqui é mudá-la lá também.
 */
#ifndef TERMARCHY_RDP_H
#define TERMARCHY_RDP_H

#include <stddef.h>
#include <stdint.h>

#ifdef _WIN32
#define TERMARCHY_RDP_API __declspec(dllexport)
#else
#define TERMARCHY_RDP_API __attribute__((visibility("default")))
#endif

typedef struct
{
	void* user;
	/* Ligado: a partir daqui a entrada segue para o servidor. */
	void (*connected)(void* user);
	/* O quadro inteiro (BGRA, de cima para baixo, `stride` bytes por linha) e o retângulo que
	 * mudou. Na thread de termarchy_rdp_run; os píxeis só valem durante a chamada. */
	void (*frame)(void* user, const uint8_t* pixels, uint32_t stride, int32_t width, int32_t height,
	              int32_t x, int32_t y, int32_t w, int32_t h);
	/* O ponteiro do servidor (BGRA, `width`×`height`, ponto ativo em `hot_x`,`hot_y`), ou
	 * `pixels` nulo para o esconder. */
	void (*pointer)(void* user, const uint32_t* pixels, int32_t width, int32_t height, int32_t hot_x,
	                int32_t hot_y);
	/* O ponteiro normal do sistema. */
	void (*pointer_default)(void* user);
} TermarchyRdpCallbacks;

TERMARCHY_RDP_API void* termarchy_rdp_new(const TermarchyRdpCallbacks* callbacks);

/* Liga e corre a ligação nesta thread até acabar; `reason` fica com a razão do fim, vazia quando
 * acabou por termarchy_rdp_stop depois de ligar. `sha256`: 64 algarismos hexadecimais minúsculos. */
TERMARCHY_RDP_API void termarchy_rdp_run(void* handle, const char* host, uint16_t port,
                                          const char* user, const char* password, const char* sha256,
                                          uint32_t width, uint32_t height, char* reason,
                                          size_t reason_len);

/* De outra thread: termarchy_rdp_run volta pouco depois. */
TERMARCHY_RDP_API void termarchy_rdp_stop(void* handle);

/* Depois de termarchy_rdp_run ter voltado. */
TERMARCHY_RDP_API void termarchy_rdp_free(void* handle);

/* Os PTR_FLAGS_* do RDP, com a posição no ambiente de trabalho do servidor. */
TERMARCHY_RDP_API void termarchy_rdp_mouse(void* handle, uint16_t flags, int32_t x, int32_t y);

/* Um scancode como o RDP_SCANCODE do FreeRDP: o código, com 0x100 numa tecla estendida. */
TERMARCHY_RDP_API void termarchy_rdp_key(void* handle, int down, uint32_t scancode);

#endif
