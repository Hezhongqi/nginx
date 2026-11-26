#include <winsock2.h>
#include <windows.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>

typedef void (__cdecl *legacy_gettimeofday)(struct timeval *);

/* NGINX loads this probe through its normal Windows module loader. */
__declspec(dllexport) void *ngx_modules[] = { NULL };
__declspec(dllexport) char *ngx_module_names[] = { NULL };
__declspec(dllexport) char *ngx_module_order[] = { NULL };

BOOL WINAPI
DllMain(HINSTANCE instance, DWORD reason, LPVOID reserved)
{
    struct {
        DWORD           before;
        struct timeval  time;
        DWORD           after;
    } probe = { 0x11223344UL, { -1, -1 }, 0x55667788UL };
    char                input[32], *end;
    DWORD               length;
    uint64_t            ticks;
    FARPROC             symbol;
    legacy_gettimeofday read_clock;

    (void) instance;
    (void) reserved;

    if (reason != DLL_PROCESS_ATTACH) {
        return TRUE;
    }

    if (sizeof(struct timeval) != 8 || offsetof(struct timeval, tv_usec) != 4) {
        return FALSE;
    }

    length = GetEnvironmentVariableA("OPENRESTY_Y2038_TEST_FILETIME", input,
                                     sizeof(input));
    if (length == 0 || length >= sizeof(input)) {
        return FALSE;
    }

    ticks = strtoull(input, &end, 10);
    if (*end != '\0' || ticks < 116444736000000000ULL) {
        return FALSE;
    }
    ticks -= 116444736000000000ULL;

    symbol = GetProcAddress(GetModuleHandleW(NULL), "ngx_gettimeofday");
    if (symbol == NULL) {
        return FALSE;
    }

    read_clock = (legacy_gettimeofday) (void (*)(void)) symbol;
    read_clock(&probe.time);

    return probe.before == 0x11223344UL && probe.after == 0x55667788UL
           && probe.time.tv_sec == (long) (uint32_t) (ticks / 10000000)
           && probe.time.tv_usec == (long) ((ticks % 10000000) / 10);
}
