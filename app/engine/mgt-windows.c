/* mgt-windows.c: a small Windows program MGT Launcher runs inside a store launcher's open Wine session
   (launch.py --session-windows): it minimizes or reports
   the launcher's main window, and only that one. A Mac app cannot minimize another app's windows without special
   permission; inside the session it is one ordinary Windows call.

   mgt-windows.exe state|minimize-main|list <result file> <wait seconds> <title> <class> <part of a program path>...
   The main window: a visible top-level window (no owner, no tool window) of a program whose path holds any of the
   parts (compared without case), with exactly this title and this class (compared without case; "-" for any; at
   least one of the two is given). Every other window (a "Connecting" or sign-in window) is never touched.
   - state: one look; the result file gets "main minimized", "main shown" or "main none".
   - minimize-main: looks every half second for up to <wait> seconds; the first time the main window has been on
     screen for a second it is minimized, once, and the helper ends: "main minimized". A main window found already
     minimized is left: "main was-minimized". None in time, or the launcher's programs are gone: "main none".
   - list: every visible top-level window of those programs, one line each: "<class>|<title>|<width>x<height>|
     minimized 0/1" (to learn a launcher's main window; read-only).
   Build: x86_64-w64-mingw32-clang -O2 -o mgt-windows.exe mgt-windows.c -luser32 */
#include <windows.h>
#include <tlhelp32.h>
#include <stdio.h>
#include <string.h>

static char **parts;
static int part_count;
static const char *want_title, *want_class;
static HWND found;
static FILE *listing;

static BOOL ours(DWORD pid)
{
    char path[1024];
    DWORD size = sizeof(path);
    HANDLE process;
    BOOL match = FALSE;
    int i;

    if (!pid || !(process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid))) return FALSE;
    if (QueryFullProcessImageNameA(process, 0, path, &size))
    {
        CharLowerA(path);
        for (i = 0; i < part_count && !match; i++) match = strstr(path, parts[i]) != NULL;
    }
    CloseHandle(process);
    return match;
}

static BOOL CALLBACK each(HWND hwnd, LPARAM unused)
{
    char title[512] = "", class[256] = "";
    DWORD pid = 0;
    RECT rect = {0};

    if (!IsWindowVisible(hwnd) || GetWindow(hwnd, GW_OWNER)) return TRUE;
    if (GetWindowLongA(hwnd, GWL_EXSTYLE) & WS_EX_TOOLWINDOW) return TRUE;
    GetWindowThreadProcessId(hwnd, &pid);
    if (!ours(pid)) return TRUE;
    GetWindowTextA(hwnd, title, sizeof(title));
    GetClassNameA(hwnd, class, sizeof(class));
    if (listing)
    {
        GetWindowRect(hwnd, &rect);
        fprintf(listing, "%s|%s|%ldx%ld|minimized %d\n", class, title, rect.right - rect.left, rect.bottom - rect.top,
                IsIconic(hwnd) ? 1 : 0);
        return TRUE;
    }
    if (want_title && lstrcmpiA(title, want_title)) return TRUE;
    if (want_class && lstrcmpiA(class, want_class)) return TRUE;
    found = hwnd;
    return FALSE;
}

static HWND main_window(void)
{
    found = NULL;
    EnumWindows(each, 0);
    return found;
}

/* Whether any program of the launcher still runs (the helper must not outlive a launcher that was quit). */
static BOOL launcher_runs(void)
{
    PROCESSENTRY32 entry = { sizeof(entry) };
    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    BOOL any = FALSE;

    if (snap == INVALID_HANDLE_VALUE) return TRUE;
    if (Process32First(snap, &entry))
        do any = entry.th32ProcessID != GetCurrentProcessId() && ours(entry.th32ProcessID);
        while (!any && Process32Next(snap, &entry));
    CloseHandle(snap);
    return any;
}

static const char *minimize_main(int wait)
{
    DWORD end = GetTickCount() + (DWORD)wait * 1000;
    HWND seen = NULL;
    int steady = 0;

    for (;;)
    {
        HWND hwnd = main_window();
        if (hwnd && IsIconic(hwnd)) return "main was-minimized";
        if (hwnd && hwnd == seen && ++steady >= 2)
        {
            /* On screen for a second: the launcher has finished showing it, so its own show does not undo this. */
            ShowWindowAsync(hwnd, SW_SHOWMINNOACTIVE);
            return "main minimized";
        }
        if (hwnd != seen) { seen = hwnd; steady = 0; }
        if (!hwnd && !launcher_runs()) return "main none";
        if ((int)(end - GetTickCount()) <= 0) return "main none";
        Sleep(500);
    }
}

int main(int argc, char **argv)
{
    const char *answer = "main none";
    FILE *out;
    HWND hwnd;
    int i, wait;

    if (argc < 7) return 2;
    wait = atoi(argv[3]);
    want_title = strcmp(argv[4], "-") ? argv[4] : NULL;
    want_class = strcmp(argv[5], "-") ? argv[5] : NULL;
    parts = argv + 6;
    part_count = argc - 6;
    for (i = 0; i < part_count; i++) CharLowerA(parts[i]);
    if (!(out = fopen(argv[2], "w"))) return 1;
    if (!strcmp(argv[1], "list"))
    {
        listing = out;
        EnumWindows(each, 0);
        fclose(out);
        return 0;
    }
    if (want_title || want_class)
    {
        if (!strcmp(argv[1], "minimize-main")) answer = minimize_main(wait);
        else if ((hwnd = main_window())) answer = IsIconic(hwnd) ? "main minimized" : "main shown";
    }
    fprintf(out, "%s\n", answer);
    fclose(out);
    return 0;
}
