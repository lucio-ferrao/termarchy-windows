/*
 * Termarchy: o cliente RDP da janela "Desktop" (src/apprt/win32/rdp.zig), o núcleo do FreeRDP por
 * trás de umas poucas funções C, como a libtermarchy-rdp.so do Termarchy para Android. Uma ligação
 * por handle; termarchy_rdp_run liga e corre-a na thread que o chama até acabar, e entrega cada
 * quadro composto à callback `frame`. A entrada vem de qualquer outra thread. O certificado do
 * servidor só é aceite se o seu SHA-256 for o dado: o FreeRDP compara a impressão digital, recusa
 * qualquer outro certificado e não pergunta nada a ninguém.
 *
 * O H.264 é descodificado pelo FFmpeg, por software: o descodificador do Windows (Media
 * Foundation) só aceita até 4096×2304, e o ambiente de trabalho de vários monitores passa disso.
 */

#include <stdio.h>
#include <string.h>

#include <winpr/interlocked.h>
#include <winpr/synch.h>
#include <freerdp/freerdp.h>
#include <freerdp/client.h>
#include <freerdp/client/channels.h>
#include <freerdp/channels/channels.h>
#include <freerdp/codec/color.h>
#include <freerdp/gdi/gdi.h>
#include <freerdp/graphics.h>
#include <freerdp/settings.h>

#include "termarchy_rdp.h"

typedef struct
{
	rdpClientContext common;
	TermarchyRdpCallbacks callbacks;
	volatile LONG connected;
	char error[256]; /* uma razão nossa para o fim, antes da do FreeRDP */
} TermarchyContext;

typedef struct
{
	rdpPointer pointer;
	UINT32* pixels; /* BGRA */
} TermarchyPointer;

/* ---- desenho ---------------------------------------------------------------------------------------------- */

/* Entrega o retângulo (recortado ao quadro) à callback, com o quadro inteiro. */
static void deliver(TermarchyContext* ctx, INT32 x, INT32 y, INT32 w, INT32 h)
{
	rdpGdi* gdi = ctx->common.context.gdi;
	if (!ctx->callbacks.frame || !gdi || !gdi->primary_buffer)
		return;
	const INT32 right = MIN(x + w, gdi->width);
	const INT32 bottom = MIN(y + h, gdi->height);
	x = MAX(x, 0);
	y = MAX(y, 0);
	if (right <= x || bottom <= y)
		return;
	ctx->callbacks.frame(ctx->callbacks.user, gdi->primary_buffer, gdi->stride, gdi->width,
	                     gdi->height, x, y, right - x, bottom - y);
}

static BOOL begin_paint(rdpContext* context)
{
	HGDI_WND hwnd = context->gdi->primary->hdc->hwnd;
	hwnd->invalid->null = TRUE;
	hwnd->ninvalid = 0;
	return TRUE;
}

/* O quadro está composto: o retângulo à volta do que mudou vai para a callback. */
static BOOL end_paint(rdpContext* context)
{
	TermarchyContext* ctx = (TermarchyContext*)context;
	rdpGdi* gdi = context->gdi;
	if (!gdi || !gdi->primary || !gdi->primary->hdc || !gdi->primary->hdc->hwnd)
		return TRUE;
	HGDI_WND hwnd = gdi->primary->hdc->hwnd;
	if (hwnd->invalid->null || hwnd->ninvalid < 1 || !hwnd->cinvalid)
		return TRUE;
	INT32 x1 = hwnd->cinvalid[0].x;
	INT32 y1 = hwnd->cinvalid[0].y;
	INT32 x2 = x1 + hwnd->cinvalid[0].w;
	INT32 y2 = y1 + hwnd->cinvalid[0].h;
	for (INT32 i = 1; i < hwnd->ninvalid; i++)
	{
		x1 = MIN(x1, hwnd->cinvalid[i].x);
		y1 = MIN(y1, hwnd->cinvalid[i].y);
		x2 = MAX(x2, hwnd->cinvalid[i].x + hwnd->cinvalid[i].w);
		y2 = MAX(y2, hwnd->cinvalid[i].y + hwnd->cinvalid[i].h);
	}
	hwnd->invalid->null = TRUE;
	hwnd->ninvalid = 0;
	deliver(ctx, x1, y1, x2 - x1, y2 - y1);
	return TRUE;
}

static BOOL desktop_resize(rdpContext* context)
{
	rdpSettings* settings = context->settings;
	if (!gdi_resize(context->gdi, freerdp_settings_get_uint32(settings, FreeRDP_DesktopWidth),
	                freerdp_settings_get_uint32(settings, FreeRDP_DesktopHeight)))
		return FALSE;
	deliver((TermarchyContext*)context, 0, 0, context->gdi->width, context->gdi->height);
	return TRUE;
}

/* ---- o ponteiro do servidor ------------------------------------------------------------------------------- */

static BOOL pointer_new(rdpContext* context, rdpPointer* pointer)
{
	TermarchyPointer* ptr = (TermarchyPointer*)pointer;
	const size_t size = 4ull * pointer->width * pointer->height;
	ptr->pixels = winpr_aligned_malloc(size ? size : 4, 16);
	if (!ptr->pixels)
		return FALSE;
	if (!freerdp_image_copy_from_pointer_data((BYTE*)ptr->pixels, PIXEL_FORMAT_BGRA32, 0, 0, 0,
	                                          pointer->width, pointer->height, pointer->xorMaskData,
	                                          pointer->lengthXorMask, pointer->andMaskData,
	                                          pointer->lengthAndMask, pointer->xorBpp,
	                                          &context->gdi->palette))
	{
		winpr_aligned_free(ptr->pixels);
		ptr->pixels = NULL;
		return FALSE;
	}
	return TRUE;
}

static void pointer_free(rdpContext* context, rdpPointer* pointer)
{
	(void)context;
	TermarchyPointer* ptr = (TermarchyPointer*)pointer;
	winpr_aligned_free(ptr->pixels);
	ptr->pixels = NULL;
}

static BOOL pointer_set(rdpContext* context, rdpPointer* pointer)
{
	TermarchyContext* ctx = (TermarchyContext*)context;
	TermarchyPointer* ptr = (TermarchyPointer*)pointer;
	if (ctx->callbacks.pointer && ptr->pixels)
		ctx->callbacks.pointer(ctx->callbacks.user, ptr->pixels, (INT32)pointer->width,
		                       (INT32)pointer->height, (INT32)pointer->xPos, (INT32)pointer->yPos);
	return TRUE;
}

static BOOL pointer_set_null(rdpContext* context)
{
	TermarchyContext* ctx = (TermarchyContext*)context;
	if (ctx->callbacks.pointer)
		ctx->callbacks.pointer(ctx->callbacks.user, NULL, 0, 0, 0, 0);
	return TRUE;
}

static BOOL pointer_set_default(rdpContext* context)
{
	TermarchyContext* ctx = (TermarchyContext*)context;
	if (ctx->callbacks.pointer_default)
		ctx->callbacks.pointer_default(ctx->callbacks.user);
	return TRUE;
}

static BOOL pointer_set_position(rdpContext* context, UINT32 x, UINT32 y)
{
	(void)context;
	(void)x;
	(void)y;
	return TRUE;
}

/* ---- ligação ---------------------------------------------------------------------------------------------- */

static void on_channel_connected(void* context, const ChannelConnectedEventArgs* e)
{
	freerdp_client_OnChannelConnectedEventHandler(context, e);
}

static void on_channel_disconnected(void* context, const ChannelDisconnectedEventArgs* e)
{
	freerdp_client_OnChannelDisconnectedEventHandler(context, e);
}

static BOOL pre_connect(freerdp* instance)
{
	rdpContext* context = instance->context;
	if (PubSub_SubscribeChannelConnected(context->pubSub, on_channel_connected) < 0)
		return FALSE;
	if (PubSub_SubscribeChannelDisconnected(context->pubSub, on_channel_disconnected) < 0)
		return FALSE;
	return TRUE;
}

static BOOL post_connect(freerdp* instance)
{
	rdpContext* context = instance->context;
	TermarchyContext* ctx = (TermarchyContext*)context;
	/* BGRA em memória, como uma DIB de 32 bits do Windows */
	if (!gdi_init(instance, PIXEL_FORMAT_BGRX32))
		return FALSE;
	rdpPointer pointer = { 0 };
	pointer.size = sizeof(TermarchyPointer);
	pointer.New = pointer_new;
	pointer.Free = pointer_free;
	pointer.Set = pointer_set;
	pointer.SetNull = pointer_set_null;
	pointer.SetDefault = pointer_set_default;
	pointer.SetPosition = pointer_set_position;
	graphics_register_pointer(context->graphics, &pointer);
	context->update->BeginPaint = begin_paint;
	context->update->EndPaint = end_paint;
	context->update->DesktopResize = desktop_resize;
	deliver(ctx, 0, 0, context->gdi->width, context->gdi->height);
	InterlockedExchange(&ctx->connected, 1);
	if (ctx->callbacks.connected)
		ctx->callbacks.connected(ctx->callbacks.user);
	return TRUE;
}

static void post_disconnect(freerdp* instance)
{
	rdpContext* context = instance->context;
	TermarchyContext* ctx = (TermarchyContext*)context;
	InterlockedExchange(&ctx->connected, 0);
	PubSub_UnsubscribeChannelConnected(context->pubSub, on_channel_connected);
	PubSub_UnsubscribeChannelDisconnected(context->pubSub, on_channel_disconnected);
	gdi_free(instance);
}

/* Um certificado cuja impressão digital não é a dada chega aqui: é recusado, sem perguntar a ninguém. */
static DWORD refuse_certificate(freerdp* instance, const char* host, UINT16 port, const char* common_name,
                                const char* subject, const char* issuer, const char* fingerprint,
                                DWORD flags)
{
	(void)port;
	(void)common_name;
	(void)subject;
	(void)issuer;
	(void)flags;
	TermarchyContext* ctx = (TermarchyContext*)instance->context;
	(void)snprintf(ctx->error, sizeof(ctx->error),
	                "The certificate of %s is not the one announced (SHA-256 %s)", host,
	                fingerprint ? fingerprint : "unknown");
	return 0;
}

static DWORD refuse_changed_certificate(freerdp* instance, const char* host, UINT16 port,
                                        const char* common_name, const char* subject,
                                        const char* issuer, const char* new_fingerprint,
                                        const char* old_subject, const char* old_issuer,
                                        const char* old_fingerprint, DWORD flags)
{
	(void)old_subject;
	(void)old_issuer;
	(void)old_fingerprint;
	return refuse_certificate(instance, host, port, common_name, subject, issuer, new_fingerprint,
	                          flags);
}

/* As credenciais são dadas antes de ligar; não se pergunta nada a ninguém. */
static BOOL no_prompt(freerdp* instance, char** username, char** password, char** domain,
                      rdp_auth_reason reason)
{
	(void)username;
	(void)password;
	(void)domain;
	(void)reason;
	TermarchyContext* ctx = (TermarchyContext*)instance->context;
	(void)snprintf(ctx->error, sizeof(ctx->error), "The server asked for other credentials");
	return FALSE;
}

static BOOL client_new(freerdp* instance, rdpContext* context)
{
	(void)context;
	instance->PreConnect = pre_connect;
	instance->PostConnect = post_connect;
	instance->PostDisconnect = post_disconnect;
	instance->VerifyCertificateEx = refuse_certificate;
	instance->VerifyChangedCertificateEx = refuse_changed_certificate;
	instance->AuthenticateEx = no_prompt;
	return TRUE;
}

static void client_free(freerdp* instance, rdpContext* context)
{
	(void)instance;
	(void)context;
}

TERMARCHY_RDP_API void* termarchy_rdp_new(const TermarchyRdpCallbacks* callbacks)
{
	RDP_CLIENT_ENTRY_POINTS entry = { 0 };
	entry.Version = RDP_CLIENT_INTERFACE_VERSION;
	entry.Size = sizeof(RDP_CLIENT_ENTRY_POINTS_V1);
	entry.ContextSize = sizeof(TermarchyContext);
	entry.ClientNew = client_new;
	entry.ClientFree = client_free;
	rdpContext* context = freerdp_client_context_new(&entry);
	if (!context)
		return NULL;
	TermarchyContext* ctx = (TermarchyContext*)context;
	ctx->callbacks = *callbacks;
	return ctx;
}

static BOOL configure(rdpSettings* settings, const char* host, UINT16 port, const char* user,
                      const char* password, const char* sha256, UINT32 width, UINT32 height)
{
	char fingerprints[96] = { 0 };
	(void)snprintf(fingerprints, sizeof(fingerprints), "sha256:%s", sha256);
	return freerdp_settings_set_string(settings, FreeRDP_ServerHostname, host) &&
	       freerdp_settings_set_uint32(settings, FreeRDP_ServerPort, port) &&
	       freerdp_settings_set_string(settings, FreeRDP_Username, user) &&
	       freerdp_settings_set_string(settings, FreeRDP_Password, password) &&
	       freerdp_settings_set_string(settings, FreeRDP_CertificateAcceptedFingerprints,
	                                   fingerprints) &&
	       freerdp_settings_set_bool(settings, FreeRDP_AutoDenyCertificate, TRUE) &&
	       freerdp_settings_set_bool(settings, FreeRDP_AutoAcceptCertificate, FALSE) &&
	       freerdp_settings_set_bool(settings, FreeRDP_IgnoreCertificate, FALSE) &&
	       freerdp_settings_set_uint32(settings, FreeRDP_DesktopWidth, width) &&
	       freerdp_settings_set_uint32(settings, FreeRDP_DesktopHeight, height) &&
	       freerdp_settings_set_uint32(settings, FreeRDP_ColorDepth, 32) &&
	       freerdp_settings_set_bool(settings, FreeRDP_SoftwareGdi, TRUE) &&
	       freerdp_settings_set_bool(settings, FreeRDP_SupportGraphicsPipeline, TRUE) &&
	       freerdp_settings_set_bool(settings, FreeRDP_GfxH264, TRUE) &&
	       freerdp_settings_set_bool(settings, FreeRDP_GfxAVC444, FALSE) &&
	       freerdp_settings_set_bool(settings, FreeRDP_GfxAVC444v2, FALSE) &&
	       freerdp_settings_set_bool(settings, FreeRDP_RemoteFxCodec, FALSE) &&
	       freerdp_settings_set_bool(settings, FreeRDP_AudioPlayback, FALSE) &&
	       freerdp_settings_set_bool(settings, FreeRDP_AudioCapture, FALSE) &&
	       freerdp_settings_set_bool(settings, FreeRDP_RedirectClipboard, FALSE) &&
	       freerdp_settings_set_bool(settings, FreeRDP_DeviceRedirection, FALSE) &&
	       /* O rdpdr vai compilado só porque a deteção automática da rede o exige (o KRdp manda
	        * mensagens pelo canal de controlo); nenhum dispositivo é partilhado com o servidor. */
	       freerdp_settings_set_string(settings, FreeRDP_DrivesToRedirect, NULL) &&
	       freerdp_settings_set_bool(settings, FreeRDP_RedirectDrives, FALSE) &&
	       freerdp_settings_set_bool(settings, FreeRDP_RedirectHomeDrive, FALSE) &&
	       freerdp_settings_set_bool(settings, FreeRDP_RedirectSerialPorts, FALSE) &&
	       freerdp_settings_set_bool(settings, FreeRDP_RedirectParallelPorts, FALSE) &&
	       freerdp_settings_set_bool(settings, FreeRDP_RedirectSmartCards, FALSE) &&
	       freerdp_settings_set_bool(settings, FreeRDP_RedirectPrinters, FALSE) &&
	       freerdp_settings_set_bool(settings, FreeRDP_AutoReconnectionEnabled, FALSE);
}

/* A razão do fim em `reason`; vazia quando foi pedido (termarchy_rdp_stop) depois de ligar. */
static void end_reason(TermarchyContext* ctx, BOOL connected, char* reason, size_t reason_len)
{
	if (!reason || reason_len == 0)
		return;
	reason[0] = '\0';
	if (ctx->error[0])
	{
		(void)snprintf(reason, reason_len, "%s", ctx->error);
		return;
	}
	const UINT32 code = freerdp_get_last_error(&ctx->common.context);
	if (code == FREERDP_ERROR_SUCCESS || code == FREERDP_ERROR_CONNECT_CANCELLED)
	{
		if (!connected)
			(void)snprintf(reason, reason_len, "The connection failed");
		return;
	}
	(void)snprintf(reason, reason_len, "%s (%s)", freerdp_get_last_error_string(code),
	                freerdp_get_last_error_name(code));
}

TERMARCHY_RDP_API void termarchy_rdp_run(void* handle, const char* host, uint16_t port,
                                          const char* user, const char* password, const char* sha256,
                                          uint32_t width, uint32_t height, char* reason,
                                          size_t reason_len)
{
	TermarchyContext* ctx = handle;
	rdpContext* context = &ctx->common.context;
	freerdp* instance = context->instance;
	ctx->error[0] = '\0';
	if (!configure(context->settings, host, port, user, password, sha256, width, height))
	{
		(void)snprintf(reason, reason_len, "Could not set up the connection");
		return;
	}

	const BOOL connected = freerdp_connect(instance);
	if (connected)
	{
		HANDLE handles[MAXIMUM_WAIT_OBJECTS] = { 0 };
		while (!freerdp_shall_disconnect_context(context))
		{
			const DWORD count = freerdp_get_event_handles(context, handles, ARRAYSIZE(handles));
			if (count == 0)
				break;
			if (WaitForMultipleObjects(count, handles, FALSE, INFINITE) == WAIT_FAILED)
				break;
			if (!freerdp_check_event_handles(context))
				break;
		}
	}
	end_reason(ctx, connected, reason, reason_len);
	freerdp_disconnect(instance);
}

TERMARCHY_RDP_API void termarchy_rdp_stop(void* handle)
{
	TermarchyContext* ctx = handle;
	freerdp_abort_connect_context(&ctx->common.context);
}

TERMARCHY_RDP_API void termarchy_rdp_free(void* handle)
{
	TermarchyContext* ctx = handle;
	freerdp_client_context_free(&ctx->common.context);
}

/* ---- entrada ---------------------------------------------------------------------------------------------- */

static rdpInput* input_of(void* handle)
{
	TermarchyContext* ctx = handle;
	return InterlockedCompareExchange(&ctx->connected, 1, 1) ? ctx->common.context.input : NULL;
}

TERMARCHY_RDP_API void termarchy_rdp_mouse(void* handle, uint16_t flags, int32_t x, int32_t y)
{
	rdpInput* input = input_of(handle);
	if (input)
		(void)freerdp_input_send_mouse_event(input, flags, (UINT16)MAX(0, MIN(x, UINT16_MAX)),
		                                     (UINT16)MAX(0, MIN(y, UINT16_MAX)));
}

TERMARCHY_RDP_API void termarchy_rdp_key(void* handle, int down, uint32_t scancode)
{
	rdpInput* input = input_of(handle);
	if (input)
		(void)freerdp_input_send_keyboard_event_ex(input, down ? TRUE : FALSE, FALSE, scancode);
}
