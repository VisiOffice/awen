#+build windows
package main

import win32 "core:sys/windows"

// Launches an http(s) URL in the user's default Windows browser via ShellExecuteW.
// Unlike `rundll32 url.dll,FileProtocolHandler` (broken by argv comma quoting) or
// `cmd /c start` (splits query strings at '&'), ShellExecuteW passes the full URL
// directly to the shell without any command-line parsing or intermediate process.
open_external_url_windows :: proc(url: string) -> bool {
	url_w := win32.utf8_to_wstring(url, context.temp_allocator)
	if url_w == nil {
		return false
	}
	co_init := win32.COINIT(win32.DWORD(win32.COINIT.APARTMENTTHREADED) | win32.DWORD(win32.COINIT.DISABLE_OLE1DDE))
	hr := win32.CoInitializeEx(nil, co_init)
	if win32.SUCCEEDED(hr) {
		defer win32.CoUninitialize()
	}
	res := win32.ShellExecuteW(nil, win32.L("open"), url_w, nil, nil, win32.SW_SHOWNORMAL)
	return uintptr(res) > 32
}
