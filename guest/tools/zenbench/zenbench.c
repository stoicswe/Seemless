/*
 * Zen bench guest program (`seemlessctl bench zen`, docs/testing/zen-bench.md).
 *
 * Its file name says what to do, because `vm open` passes no arguments:
 *   zenbench-<windows>-<live>-<seconds>.exe
 * opens <windows> overlapping 640x400 windows ("ZenBench 1" ...), each a
 * flat colour. The first <live> repaint every 16 ms (a frame counter and a
 * moving bar); the rest paint once and stay still. It quits after
 * <seconds>. Defaults: 2 windows, all live, 60 s.
 */
#define WIN32_LEAN_AND_MEAN
#define _WIN32_WINNT 0x0A00
#ifndef UNICODE
#define UNICODE
#endif
#include <windows.h>
#include <wchar.h>
#include <stdio.h>

#define MAX_WINDOWS 16
#define WIDTH 640
#define HEIGHT 400

static unsigned counts[MAX_WINDOWS];
static const COLORREF colours[MAX_WINDOWS] = {
    RGB(192, 32, 32), RGB(32, 32, 192), RGB(32, 160, 32), RGB(192, 160, 32),
    RGB(160, 32, 160), RGB(32, 160, 160), RGB(224, 96, 32), RGB(96, 96, 96),
    RGB(128, 0, 0), RGB(0, 0, 128), RGB(0, 96, 0), RGB(128, 96, 0),
    RGB(96, 0, 96), RGB(0, 96, 96), RGB(160, 64, 0), RGB(48, 48, 48),
};

static LRESULT CALLBACK proc(HWND h, UINT msg, WPARAM wp, LPARAM lp)
{
    int i = (int)GetWindowLongPtrW(h, GWLP_USERDATA);
    switch (msg) {
    case WM_TIMER:
        if (wp == 2) {               /* lifetime over */
            PostQuitMessage(0);
            return 0;
        }
        counts[i]++;
        InvalidateRect(h, NULL, FALSE);
        return 0;
    case WM_ERASEBKGND:
        return 1;                    /* WM_PAINT fills everything */
    case WM_PAINT: {
        PAINTSTRUCT ps;
        HDC dc = BeginPaint(h, &ps);
        RECT rc, bar;
        HBRUSH b, w;
        wchar_t text[64];
        GetClientRect(h, &rc);
        b = CreateSolidBrush(colours[i]);
        FillRect(dc, &rc, b);
        DeleteObject(b);
        bar.left = (LONG)((counts[i] * 7) % (unsigned)(rc.right > 30 ? rc.right - 30 : 1));
        bar.right = bar.left + 30;
        bar.bottom = rc.bottom;
        bar.top = rc.bottom - 40;
        w = CreateSolidBrush(RGB(255, 255, 255));
        FillRect(dc, &bar, w);
        DeleteObject(w);
        SetBkMode(dc, TRANSPARENT);
        SetTextColor(dc, RGB(255, 255, 255));
        swprintf(text, 64, L"ZenBench %d  frame %u", i + 1, counts[i]);
        TextOutW(dc, 20, 20, text, (int)wcslen(text));
        EndPaint(h, &ps);
        return 0;
    }
    case WM_DESTROY:
        PostQuitMessage(0);
        return 0;
    }
    return DefWindowProcW(h, msg, wp, lp);
}

/* "zenbench-4-1-90.exe" -> 4, 1, 90; anything else keeps the defaults. */
static void parse_name(int *windows, int *live, int *seconds)
{
    wchar_t path[MAX_PATH];
    const wchar_t *name;
    int n, l, s;
    DWORD len = GetModuleFileNameW(NULL, path, MAX_PATH);
    if (len == 0 || len >= MAX_PATH)
        return;
    name = wcsrchr(path, L'\\');
    name = name ? name + 1 : path;
    if (swscanf(name, L"zenbench-%d-%d-%d", &n, &l, &s) == 3 && n >= 1 && n <= MAX_WINDOWS && l >= 0 && l <= n
        && s >= 1 && s <= 3600) {
        *windows = n;
        *live = l;
        *seconds = s;
    }
}

int WINAPI wWinMain(HINSTANCE inst, HINSTANCE prev, PWSTR cmd, int show)
{
    int windows = 2, live = 2, seconds = 60;
    WNDCLASSW wc = {0};
    MSG m;
    HWND first = NULL;
    (void)prev; (void)cmd; (void)show;
    parse_name(&windows, &live, &seconds);
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    wc.lpfnWndProc = proc;
    wc.hInstance = inst;
    wc.lpszClassName = L"SeemlessZenBench";
    wc.hCursor = LoadCursorW(NULL, (LPCWSTR)IDC_ARROW);
    RegisterClassW(&wc);
    for (int i = 0; i < windows; i++) {
        wchar_t title[32];
        HWND h;
        swprintf(title, 32, L"ZenBench %d", i + 1);
        h = CreateWindowExW(0, wc.lpszClassName, title, WS_OVERLAPPEDWINDOW | WS_VISIBLE,
                            40 + 60 * i, 40 + 50 * i, WIDTH, HEIGHT, NULL, NULL, inst, NULL);
        if (!h)
            return 1;
        SetWindowLongPtrW(h, GWLP_USERDATA, i);
        if (i < live)
            SetTimer(h, 1, 16, NULL);
        if (!first)
            first = h;
    }
    SetTimer(first, 2, (UINT)seconds * 1000, NULL);
    while (GetMessageW(&m, NULL, 0, 0) > 0) {
        TranslateMessage(&m);
        DispatchMessageW(&m);
    }
    return 0;
}
