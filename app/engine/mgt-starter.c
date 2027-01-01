/* mgt-starter.c: a small Windows program MGT Launcher (launch.py) puts above every game and store launcher it starts: it
 * starts the program, stays above it and says what it and everything it starts does (read by the app's StarterReport.swift).
 *   mgt-starter.exe <Unix or Windows path of the program> [the program's own arguments, passed on as they came]
 * MGT_STARTER_EVENTS: the file (Windows path) for its lines; the program does not get this variable.
 * MGT_STARTER_DESKTOP: the name of the small screen (Wine's virtual desktop) the program opens on, for a Test Run on a virtual
 * monitor; its size is in the setup's registry (launch.py, set_virtual_monitor). The program does not get this variable.
 *   began <number> | failed <Windows error> | done
 *   started <number> <number of the program that started it> <game|wine> <name>     wine: from Windows' folder
 *   file <number> <the program's file, as a Mac path>     to tell which game a program belongs to
 *   window <number> <width>x<height> | no-window <number>     its first visible window of a real size, and none any more
 *   ended <number> <code> <name> | main-ended <code>
 * Names and numbers only: a command line can hold a sign-in code and is never written.
 * It ends with the program's own code, once no program outside Windows' folder that belongs to it is left.
 * Build: x86_64-w64-mingw32-clang -O2 -o mgt-starter.exe mgt-starter.c -luser32 */
#define _WIN32_WINNT 0x0a00
#include <windows.h>
#include <stdio.h>

static HANDLE events;
static WCHAR desktop[64];   /* the small screen, empty: the normal one */
static void say(const char *format, ...)
{
    char line[4400]; DWORD done; int n; va_list args;
    if (events == INVALID_HANDLE_VALUE) return;
    va_start(args, format); n = vsnprintf(line, sizeof line - 2, format, args); va_end(args);
    if (n < 0) return;
    if (n > (int)sizeof line - 2) n = sizeof line - 2;
    line[n++] = '\n'; WriteFile(events, line, n, &done, 0);
}

/* the next word of a command line, as Windows splits the program's name: quotes count, backslashes do not */
static WCHAR *after_word(WCHAR *p)
{
    BOOL quoted = FALSE;
    for (; *p && (quoted || (*p != ' ' && *p != '\t')); p++) if (*p == '"') quoted = !quoted;
    while (*p == ' ' || *p == '\t') p++;
    return p;
}

struct one { DWORD id; HANDLE process; BOOL own, windows, named, shown; SIZE window; char name[128]; };
static struct one list[512]; static int count;

static DWORD parent_of(HANDLE process)
{
    static LONG (WINAPI *query)(HANDLE, int, void *, ULONG, ULONG *); ULONG_PTR info[6] = { 0 };
    if (!query) query = (void *)GetProcAddress(GetModuleHandleA("ntdll"), "NtQueryInformationProcess");
    return query && !query(process, 0, info, sizeof info, NULL) ? (DWORD)info[5] : 0;
}

/* The program's file as the Mac knows it, through the setup's drives. */
static void say_file(DWORD id, const WCHAR *path)
{
    static char *(CDECL *unix_name)(const WCHAR *); char *file;
    if (!unix_name) unix_name = (void *)GetProcAddress(GetModuleHandleA("kernel32"), "wine_get_unix_file_name");
    if (!unix_name || !(file = unix_name(path))) return;
    if (!strchr(file, '\n')) say("file %lu %s", id, file);
    HeapFree(GetProcessHeap(), 0, file);
}

/* A program's name is known only a moment after it was announced: asked again until it is there. */
static void look_up(struct one *o)
{
    WCHAR path[1024] = L"", windir[MAX_PATH + 1]; DWORD size = 1024; WCHAR *base;
    if (o->named || !QueryFullProcessImageNameW(o->process, 0, path, &size) || !path[0]) return;
    for (base = path + lstrlenW(path); base > path && base[-1] != '\\'; base--) ;
    if (!WideCharToMultiByte(CP_UTF8, 0, base, -1, o->name, sizeof o->name, 0, 0) || !o->name[0]) return;
    GetWindowsDirectoryW(windir, MAX_PATH); lstrcatW(windir, L"\\");
    o->windows = CompareStringOrdinal(path, min(lstrlenW(path), lstrlenW(windir)), windir, lstrlenW(windir), TRUE) == CSTR_EQUAL;
    o->named = TRUE;
    say("started %lu %lu %s %s", o->id, parent_of(o->process), o->windows ? "wine" : "game", o->name);
    if (!o->windows) say_file(o->id, path);
}

/* Which of our programs have a window now: visible and not tiny, as the app itself judges it (over 100 x 100). */
static BOOL CALLBACK see(HWND window, LPARAM unused)
{
    DWORD id = 0; LONG style; RECT r;
    GetWindowThreadProcessId(window, &id);
    for (int i = 0; i < count; i++)
    {
        if (!list[i].process || list[i].windows || !list[i].named || list[i].id != id || list[i].window.cx) continue;
        /* the style, not IsWindowVisible or IsIconic: those load Wine's Mac driver, and macOS would list us as an app */
        style = GetWindowLongW(window, GWL_STYLE);
        if (!(style & WS_VISIBLE) || !GetWindowRect(window, &r)) return TRUE;
        if (style & WS_MINIMIZE) { list[i].window.cx = list[i].window.cy = 1; return TRUE; }   /* minimised is still open */
        if (r.right - r.left > 100 && r.bottom - r.top > 100) { list[i].window.cx = r.right - r.left; list[i].window.cy = r.bottom - r.top; }
        return TRUE;
    }
    return TRUE;
}

static void look_at_windows(void)
{
    for (int i = 0; i < count; i++) list[i].window.cx = 0;
    if (desktop[0])
    {
        /* EnumWindows sees our own screen only; the program makes the small one, so it can be missing at first */
        static HDESK small;
        if (!small) small = OpenDesktopW(desktop, 0, FALSE, DESKTOP_READOBJECTS | DESKTOP_ENUMERATE);
        if (small) EnumDesktopWindows(small, see, 0);
    }
    else EnumWindows(see, 0);
    for (int i = 0; i < count; i++)
    {
        BOOL now = list[i].process && list[i].window.cx;
        if (!list[i].process || now == list[i].shown) continue;
        list[i].shown = now;
        if (now) say("window %lu %ldx%ld", list[i].id, list[i].window.cx, list[i].window.cy); else say("no-window %lu", list[i].id);
    }
}

static struct one *add(DWORD id, HANDLE process)
{
    struct one *o; int i;
    for (i = 0; i < count; i++) if (!list[i].process) break;
    if (i == 512) { say("too many"); return NULL; }
    o = &list[i]; ZeroMemory(o, sizeof *o); o->id = id; strcpy(o->name, "?");
    o->process = process ? process : OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE, FALSE, id);
    if (!o->process) { say("gone %lu", id); return NULL; }   /* it has ended already */
    if (i == count) count++;
    look_up(o);
    return o;
}

static void take_ended(DWORD *code)   /* everything in the list that has ended */
{
    for (int i = 0; i < count; i++)
    {
        DWORD c = 0;
        if (!list[i].process) continue;
        look_up(&list[i]);
        if (WaitForSingleObject(list[i].process, 0) != WAIT_OBJECT_0) continue;
        GetExitCodeProcess(list[i].process, &c);
        say("ended %lu 0x%08lX %s", list[i].id, c, list[i].name);
        if (list[i].own) { *code = c; say("main-ended 0x%08lX", c); }
        CloseHandle(list[i].process); list[i].process = NULL;
    }
}

static BOOL any_left(void)
{
    for (int i = 0; i < count; i++) if (list[i].process && (list[i].own || !list[i].windows)) return TRUE;
    return FALSE;
}

/* A console program, so that a game with a text window keeps the one it has today (none of its own when the app starts it). */
int main(void)
{
    WCHAR *(CDECL *dos_name)(const char *) = (void *)GetProcAddress(GetModuleHandleA("kernel32"), "wine_get_dos_file_name");
    WCHAR *first = after_word(GetCommandLineW()), *rest = after_word(first), *exe, *line, word[4096], file[1024]; char unix_path[8192];
    STARTUPINFOW si = { sizeof si }; PROCESS_INFORMATION pi; JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits = { 0 };
    JOBOBJECT_ASSOCIATE_COMPLETION_PORT to; HANDLE job, port; DWORD code = 0, n = 0, message, looked = GetTickCount(); ULONG_PTR key; OVERLAPPED *value; BOOL quoted = FALSE, tracked;
    struct one *own;

    events = INVALID_HANDLE_VALUE;
    if (GetEnvironmentVariableW(L"MGT_STARTER_EVENTS", file, 1024) - 1 < 1022)
        events = CreateFileW(file, FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_ALWAYS, 0, NULL);
    if (events == INVALID_HANDLE_VALUE) return 253;   /* nobody would hear us: launch.py starts the program without us */
    SetEnvironmentVariableW(L"MGT_STARTER_EVENTS", NULL);
    if (GetEnvironmentVariableW(L"MGT_STARTER_DESKTOP", desktop, 64) - 1 < 63) si.lpDesktop = desktop; else desktop[0] = 0;
    SetEnvironmentVariableW(L"MGT_STARTER_DESKTOP", NULL);
    say("began %lu", GetCurrentProcessId());

    for (WCHAR *p = first; *p && p < rest && n < 4095; p++)
    {
        if (*p == '"') { quoted = !quoted; continue; }
        if (!quoted && (*p == ' ' || *p == '\t')) break;
        word[n++] = *p;
    }
    word[n] = 0; exe = word;
    if (word[0] == '/')
    {
        WideCharToMultiByte(65010 /* CP_UNIXCP */, 0, word, -1, unix_path, sizeof unix_path, 0, 0);
        if (!dos_name || !(exe = dos_name(unix_path))) { say("failed %lu", GetLastError()); return 254; }
    }
    if (!(line = HeapAlloc(GetProcessHeap(), 0, (lstrlenW(exe) + lstrlenW(rest) + 4) * sizeof(WCHAR)))) return 254;
    lstrcpyW(line, L"\""); lstrcatW(line, exe); lstrcatW(line, *rest ? L"\" " : L"\""); lstrcatW(line, rest);

    port = CreateIoCompletionPort(INVALID_HANDLE_VALUE, NULL, 0, 1); job = CreateJobObjectW(NULL, NULL);
    limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_BREAKAWAY_OK;   /* a program may still leave, as without us */
    SetInformationJobObject(job, JobObjectExtendedLimitInformation, &limits, sizeof limits);
    to.CompletionKey = job; to.CompletionPort = port;
    SetInformationJobObject(job, JobObjectAssociateCompletionPortInformation, &to, sizeof to);

    if (!CreateProcessW(exe, line, NULL, NULL, TRUE, CREATE_SUSPENDED, NULL, NULL, &si, &pi)) { say("failed %lu", GetLastError()); return 254; }
    tracked = AssignProcessToJobObject(job, pi.hProcess);
    if (!tracked) say("untracked %lu", GetLastError());
    if ((own = add(pi.dwProcessId, pi.hProcess))) own->own = TRUE;
    ResumeThread(pi.hThread); CloseHandle(pi.hThread);

    for (;;)
    {
        DWORD wait = 250;
        /* A child is announced before its parent can end: look who has ended first, then read every announcement, then decide. */
        take_ended(&code);
        while (GetQueuedCompletionStatus(port, &message, &key, &value, wait))
        {
            DWORD id = (DWORD)(ULONG_PTR)value;
            wait = 0;
            if (message != JOB_OBJECT_MSG_NEW_PROCESS || id == pi.dwProcessId) continue;
            add(id, NULL);
        }
        if (!any_left()) break;
        if (GetTickCount() - looked >= 500) { look_at_windows(); looked = GetTickCount(); }
    }
    say("done");
    return code;
}
