#+build windows
package main

import win32 "core:sys/windows"

// Launches an http(s) URL in the user's default Windows browser via ShellExecuteExW.
// Matches PowerShell Start-Process: keeps STA COM initialized across the entire call
// (function-scoped defer), uses the default verb (lpVerb = nil), and passes
// SEE_MASK_NOASYNC so Windows 11's Shell/Edge activation completes before returning.
open_external_url_windows :: proc(url: string) -> bool {
	url_w := win32.utf8_to_wstring(url, context.temp_allocator)
	if url_w == nil {
		return false
	}
	co_init := win32.COINIT(win32.DWORD(win32.COINIT.APARTMENTTHREADED) | win32.DWORD(win32.COINIT.DISABLE_OLE1DDE))
	hr := win32.CoInitializeEx(nil, co_init)
	need_uninit := win32.SUCCEEDED(hr)
	defer if need_uninit {
		win32.CoUninitialize()
	}

	sei := win32.SHELLEXECUTEINFOW{
		cbSize = size_of(win32.SHELLEXECUTEINFOW),
		fMask  = win32.SEE_MASK_NOASYNC | win32.SEE_MASK_FLAG_NO_UI,
		lpVerb = nil,
		lpFile = url_w,
		nShow  = win32.SW_SHOWNORMAL,
	}
	return bool(win32.ShellExecuteExW(&sei))
}
