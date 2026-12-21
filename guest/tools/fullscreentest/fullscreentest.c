// Full-screen test program for game mode (WP7.1, docs/05 "Game mode").
// Windows ARM64, GDI only, no Microsoft CRT/SDK (LLVM-MinGW).
//
//   fullscreentest.exe [mode] [options]
//
// Modes (how real games go full screen):
//   borderless       WS_POPUP covering display 1 at the desktop's mode
//                    (Unity/Unreal "full screen window"). Default.
//   sdl              WS_POPUP | WS_MINIMIZEBOX | WS_SYSMENU (SDL2 keeps a
//                    minimise box on its full-screen windows).
//   exclusive WxH    Changes the display mode for itself first
//                    (ChangeDisplaySettings, CDS_FULLSCREEN: what DXGI's
//                    exclusive full screen does), then covers the display.
//
// Options:
//   --seconds N      Quit after N seconds (the display mode goes back).
//   --windowed-after N  After N seconds become an ordinary 640x480
//                    captioned window (leaves full screen while running).
//   --no-follow      Don't re-cover the display when its size changes
//                    (a game that ignores WM_DISPLAYCHANGE).
//   --no-activate    Cover the display on top of the z-order without taking
//                    the foreground (SW_SHOWNA, SWP_NOACTIVATE): what a game
//                    started by a launcher gets when Windows' foreground lock
//                    keeps the foreground elsewhere (Rainbow Six Extraction
//                    through FineWine's Play, 2026-12-20).
//
// The picture: a checkerboard, a coloured square in each corner (red top
// left, green top right, blue bottom left, white bottom right), the client
// size in large text in the middle, and a yellow bar moving across so every
// frame differs. Esc quits.

#define _WIN32_WINNT 0x0A00
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <wchar.h>

static int g_follow = 1;
static int g_noactivate = 0;
static int g_windowed = 0;
static int g_frame;
static HWND g_hwnd;
static DWORD g_style;

static void cover_display(HWND h) {
    int w = GetSystemMetrics(SM_CXSCREEN), hgt = GetSystemMetrics(SM_CYSCREEN);
    SetWindowPos(h, HWND_TOP, 0, 0, w, hgt,
                 SWP_NOOWNERZORDER | SWP_FRAMECHANGED | SWP_SHOWWINDOW | (g_noactivate ? SWP_NOACTIVATE : 0));
}

static void go_windowed(HWND h) {
    g_windowed = 1;
    SetWindowLongPtrW(h, GWL_STYLE, WS_OVERLAPPEDWINDOW | WS_VISIBLE);
    SetWindowLongPtrW(h, GWL_EXSTYLE, 0);
    SetWindowPos(h, HWND_NOTOPMOST, 80, 60, 640, 480, SWP_FRAMECHANGED | SWP_SHOWWINDOW);
}

static void paint(HWND h, HDC dc) {
    RECT rc;
    GetClientRect(h, &rc);
    int w = rc.right, hh = rc.bottom;
    HDC mem = CreateCompatibleDC(dc);
    HBITMAP bmp = CreateCompatibleBitmap(dc, w, hh);
    HGDIOBJ old = SelectObject(mem, bmp);
    HBRUSH grey = CreateSolidBrush(RGB(60, 60, 60)), dark = CreateSolidBrush(RGB(30, 30, 30));
    int cell = 40;
    for (int y = 0; y < hh; y += cell)
        for (int x = 0; x < w; x += cell) {
            RECT r = {x, y, x + cell, y + cell};
            FillRect(mem, &r, ((x / cell + y / cell) & 1) ? grey : dark);
        }
    DeleteObject(grey);
    DeleteObject(dark);
    int s = hh / 8 > 20 ? hh / 8 : 20;
    struct { int x, y; COLORREF c; } corners[4] = {
        {0, 0, RGB(255, 0, 0)}, {w - s, 0, RGB(0, 255, 0)}, {0, hh - s, RGB(0, 0, 255)}, {w - s, hh - s, RGB(255, 255, 255)}};
    for (int i = 0; i < 4; i++) {
        HBRUSH b = CreateSolidBrush(corners[i].c);
        RECT r = {corners[i].x, corners[i].y, corners[i].x + s, corners[i].y + s};
        FillRect(mem, &r, b);
        DeleteObject(b);
    }
    int bx = (g_frame * 8) % (w > 1 ? w : 1);
    HBRUSH yellow = CreateSolidBrush(RGB(255, 220, 0));
    RECT bar = {bx, hh / 2 + s, bx + 24, hh / 2 + 2 * s};
    FillRect(mem, &bar, yellow);
    DeleteObject(yellow);
    wchar_t text[64];
    swprintf(text, 64, L"%dx%d", w, hh);
    HFONT font = CreateFontW(-s, 0, 0, 0, FW_BOLD, 0, 0, 0, DEFAULT_CHARSET, 0, 0, 0, 0, L"Segoe UI");
    HGDIOBJ of = SelectObject(mem, font);
    SetBkMode(mem, TRANSPARENT);
    SetTextColor(mem, RGB(255, 255, 255));
    RECT tr = {0, hh / 2 - s, w, hh / 2 + s / 2};
    DrawTextW(mem, text, -1, &tr, DT_CENTER | DT_SINGLELINE | DT_VCENTER);
    SelectObject(mem, of);
    DeleteObject(font);
    BitBlt(dc, 0, 0, w, hh, mem, 0, 0, SRCCOPY);
    SelectObject(mem, old);
    DeleteObject(bmp);
    DeleteDC(mem);
}

static LRESULT CALLBACK proc(HWND h, UINT m, WPARAM wp, LPARAM lp) {
    switch (m) {
    case WM_PAINT: {
        PAINTSTRUCT ps;
        HDC dc = BeginPaint(h, &ps);
        paint(h, dc);
        EndPaint(h, &ps);
        return 0;
    }
    case WM_ERASEBKGND:
        return 1;
    case WM_TIMER:
        g_frame++;
        InvalidateRect(h, NULL, FALSE);
        return 0;
    case WM_DISPLAYCHANGE:
        if (g_follow && !g_windowed) cover_display(h);
        return 0;
    case WM_KEYDOWN:
        if (wp == VK_ESCAPE) DestroyWindow(h);
        return 0;
    case WM_DESTROY:
        PostQuitMessage(0);
        return 0;
    }
    return DefWindowProcW(h, m, wp, lp);
}

int WINAPI wWinMain(HINSTANCE inst, HINSTANCE prev, PWSTR cmd, int show) {
    (void)prev; (void)cmd; (void)show;
    int argc = 0;
    wchar_t **argv = CommandLineToArgvW(GetCommandLineW(), &argc);
    const wchar_t *mode = L"borderless";
    int ew = 0, eh = 0, seconds = 0, windowed_after = 0;
    for (int i = 1; i < argc; i++) {
        if (!wcscmp(argv[i], L"--seconds") && i + 1 < argc) seconds = _wtoi(argv[++i]);
        else if (!wcscmp(argv[i], L"--windowed-after") && i + 1 < argc) windowed_after = _wtoi(argv[++i]);
        else if (!wcscmp(argv[i], L"--no-follow")) g_follow = 0;
        else if (!wcscmp(argv[i], L"--no-activate")) g_noactivate = 1;
        else if (!wcscmp(argv[i], L"exclusive") && i + 1 < argc) { mode = argv[i]; swscanf(argv[++i], L"%dx%d", &ew, &eh); }
        else mode = argv[i];
    }
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    if (!wcscmp(mode, L"exclusive")) {
        DEVMODEW dm = {0};
        dm.dmSize = sizeof dm;
        dm.dmPelsWidth = (DWORD)ew;
        dm.dmPelsHeight = (DWORD)eh;
        dm.dmFields = DM_PELSWIDTH | DM_PELSHEIGHT;
        LONG r = ChangeDisplaySettingsW(&dm, CDS_FULLSCREEN);
        if (r != DISP_CHANGE_SUCCESSFUL) return 3;      // the driver has no such mode
    }
    g_style = WS_POPUP | WS_VISIBLE;
    if (!wcscmp(mode, L"sdl")) g_style |= WS_MINIMIZEBOX | WS_SYSMENU;
    WNDCLASSW wc = {0};
    wc.lpfnWndProc = proc;
    wc.hInstance = inst;
    wc.hCursor = LoadCursorW(NULL, (LPCWSTR)IDC_ARROW);
    wc.lpszClassName = L"SeemlessFullscreenTest";
    RegisterClassW(&wc);
    g_hwnd = CreateWindowExW(WS_EX_APPWINDOW, wc.lpszClassName, L"Seemless full-screen test",
                             g_noactivate ? (g_style & ~WS_VISIBLE) : g_style, 0, 0,
                             GetSystemMetrics(SM_CXSCREEN), GetSystemMetrics(SM_CYSCREEN), NULL, NULL, inst, NULL);
    if (!g_hwnd) return 2;
    if (g_noactivate) ShowWindow(g_hwnd, SW_SHOWNA);
    cover_display(g_hwnd);
    if (!g_noactivate) SetForegroundWindow(g_hwnd);
    SetTimer(g_hwnd, 1, 33, NULL);
    if (seconds > 0) SetTimer(g_hwnd, 2, (UINT)seconds * 1000, NULL);
    if (windowed_after > 0) SetTimer(g_hwnd, 3, (UINT)windowed_after * 1000, NULL);
    MSG msg;
    while (GetMessageW(&msg, NULL, 0, 0) > 0) {
        if (msg.message == WM_TIMER && msg.hwnd == g_hwnd && msg.wParam == 2) { DestroyWindow(g_hwnd); continue; }
        if (msg.message == WM_TIMER && msg.hwnd == g_hwnd && msg.wParam == 3) {
            KillTimer(g_hwnd, 3);
            if (!wcscmp(mode, L"exclusive")) ChangeDisplaySettingsW(NULL, 0);
            go_windowed(g_hwnd);
            continue;
        }
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }
    if (!wcscmp(mode, L"exclusive")) ChangeDisplaySettingsW(NULL, 0);
    return 0;
}
